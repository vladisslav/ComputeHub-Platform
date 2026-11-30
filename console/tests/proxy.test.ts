import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import { once } from 'node:events'
import test from 'node:test'
import { createProxy } from '../server/proxy.ts'
import { RestAdapter } from '../src/rest.ts'

test('loopback proxy forwards only contract requests and keeps the bearer server-side', async t => {
  const canary = 'isolated-test-bearer-"-not-a-deployment-secret'
  const seen: { url: string; auth?: string; cookie?: string }[] = []
  const upstream = createServer((req, res) => {
    seen.push({ url: req.url ?? '', auth: req.headers.authorization, cookie: req.headers.cookie })
    if (req.url === '/health/ready') {
      res.writeHead(302, { Location: 'http://127.0.0.1:1/' }).end()
    } else if (req.url === '/metrics') {
      res.writeHead(503, { 'Content-Type': 'text/plain' }).end('computehub_metrics_snapshot_available 0\n')
    } else if (req.url === '/v1/nodes' && req.method === 'POST') {
      res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ value: canary }))
    } else {
      res.writeHead(200, { 'Content-Type': 'application/json', 'X-Request-ID': 'sample-req' })
        .end(JSON.stringify({ items: [], next_cursor: null }))
    }
  }).listen(0, '127.0.0.1')
  t.after(() => upstream.close())
  await once(upstream, 'listening')
  const address = upstream.address()
  assert.ok(address && typeof address === 'object')

  let handler: ReturnType<typeof createProxy>
  const gateway = createServer((req, res) => handler(req, res, () => res.writeHead(404).end())).listen(0, '127.0.0.1')
  t.after(() => gateway.close())
  await once(gateway, 'listening')
  const bound = gateway.address()
  assert.ok(bound && typeof bound === 'object')
  const origin = `http://127.0.0.1:${bound.port}`
  handler = createProxy({ origin, upstream: `http://127.0.0.1:${address.port}`, token: canary })
  const get = (path: string, init?: RequestInit) => fetch(origin + '/console-api' + path, init)
  const headers = { 'X-ComputeHub-Console': '1' }

  const list = await get('/v1/nodes?limit=12', { headers: { ...headers, Authorization: 'forget-this', Cookie: 'forget=this' } })
  assert.equal(list.status, 200)
  assert.equal(list.headers.get('x-request-id'), 'sample-req')
  assert.equal(list.headers.get('cache-control'), 'no-store')
  assert.deepEqual(seen.shift(), { url: '/v1/nodes?limit=12', auth: 'Bearer ' + canary, cookie: undefined })
  for (const [path, init, code] of [
    ['/v1/nodes', {}, 403],
    ['/v1/nodes', { headers: { ...headers, Origin: 'https://elsewhere.example' } }, 403],
    ['/v1/nodes', { headers: { ...headers, 'Sec-Fetch-Site': 'cross-site' } }, 403],
    ['/v1/nodes', { method: 'POST', headers, body: '{}' }, 403],
    ['/v1/nodes', { method: 'OPTIONS', headers }, 405],
    ['/v1/nodes?target=http://127.0.0.1', { headers }, 400],
    ['/v1/nodes?limit=1&limit=2', { headers }, 400],
    ['/v1/nodes/%2F', { headers }, 400],
    ['/v1/operations', { headers }, 404],
  ] as [string, RequestInit, number][]) {
    const r = await get(path, init)
    assert.equal(r.status, code, path)
    assert.ok(!(await r.text()).includes(canary))
  }
  assert.equal(seen.length, 0)
  const scoped = await get('/v1/instances?name=' + encodeURIComponent('🌐'.repeat(100)), { headers })
  assert.equal(scoped.status, 200)
  const cursor = '00000000-0000-4000-8000-000000000001'
  assert.equal((await get('/v1/instances?limit=20&after=' + cursor + '&node_id=' + cursor + '&name=console', { headers })).status, 200)
  assert.equal(seen.at(-1)?.url, '/v1/instances?limit=20&after=' + cursor + '&node_id=' + cursor + '&name=console')
  assert.equal((await get('/v1/instances?name=%20%20', { headers })).status, 400)

  const metrics = await get('/metrics', { headers })
  assert.equal(metrics.status, 503)
  assert.match(await metrics.text(), /snapshot_available 0/)
  const redirect = await get('/health/ready', { headers })
  assert.equal(redirect.status, 502)
  assert.equal(seen.at(-1)?.auth, undefined)
  const leaked = await get('/v1/nodes', { method: 'POST', headers: { ...headers, Origin: origin, 'Content-Type': 'application/json' }, body: '{"name":"audit","total":{"vcpu":1,"memory_mib":256,"disk_mib":512}}' })
  assert.equal(leaked.status, 502)
  assert.ok(!(await leaked.text()).includes(canary))
})

test('REST adapter preserves genuine 204, JSON errors, text and operation Location', async () => {
  const id = '00000000-0000-4000-8000-000000000001'
  const responses = [
    new Response(null, { status: 204 }),
    new Response(JSON.stringify({ error: { code: 'unauthorized' } }), { status: 401, headers: { 'Content-Type': 'application/json', 'WWW-Authenticate': 'Bearer' } }),
    new Response(JSON.stringify({ error: { code: 'capacity_exceeded' } }), { status: 409, headers: { 'Content-Type': 'application/json' } }),
    new Response(JSON.stringify({ error: { code: 'db_busy' } }), { status: 503, headers: { 'Content-Type': 'application/json' } }),
    new Response('computehub_metrics_snapshot_available 0\n', { status: 503, headers: { 'Content-Type': 'text/plain' } }),
    new Response(JSON.stringify({ instance_id: id, operation_id: id }), { status: 202, headers: { 'Content-Type': 'application/json', Location: '/v1/operations/' + id } }),
    new Response(JSON.stringify({ instance_id: id, operation_id: id }), { status: 202, headers: { 'Content-Type': 'application/json', Location: 'https://other.example/anything' } }),
  ]
  const adapter = new RestAdapter(async () => responses.shift()!)
  assert.equal((await adapter.exchange({ method: 'DELETE', path: '/v1/reservations/' + id })).body, null)
  const unauthorized = await adapter.exchange({ method: 'GET', path: '/v1/nodes' })
  assert.equal(unauthorized.status, 401)
  assert.equal(unauthorized.headers['www-authenticate'], 'Bearer')
  assert.equal((await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).status, 409)
  assert.equal((await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).status, 503)
  assert.match(String((await adapter.exchange({ method: 'GET', path: '/metrics' })).body), /snapshot_available/)
  assert.equal((await adapter.exchange({ method: 'DELETE', path: '/v1/instances/' + id, key: 'demo' })).headers.location, '/v1/operations/' + id)
  assert.equal((await adapter.exchange({ method: 'DELETE', path: '/v1/instances/' + id, key: 'demo' })).transport, 'uncertain')
})
