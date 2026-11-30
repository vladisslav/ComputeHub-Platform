import assert from 'node:assert/strict'
import { test } from 'node:test'
import { errorCode, isAck } from '../src/contract.ts'
import type { ApiRequest, Instance, Node, Operation, Page } from '../src/contract.ts'
import { SimulationAdapter } from '../src/simulation.ts'
import { scenarios } from '../src/scenarios.ts'

test('reset reproduces the fixture and aborts exchanges that have not committed', async () => {
  const adapter = new SimulationAdapter()
  const request = { method: 'GET', path: '/v1/nodes' } as const
  const first = await adapter.exchange(request)
  const nodes = (first.body as Page<Node>).items
  assert.ok(nodes.length >= 3)
  assert.ok(nodes.some(node => node.allocated.vcpu > 0))
  const seedEvents = adapter.events()
  const uncommitted = adapter.exchange({ method: 'POST', path: '/v1/nodes', body: { name: 'aborted', total: nodes[0].total } })
  adapter.reset()
  await assert.rejects(uncommitted, { name: 'AbortError' })
  assert.deepEqual(await adapter.exchange(request), first)
  assert.deepEqual(adapter.events(), seedEvents)
})

test('lifecycle replay canonicalizes accepted input and charges each dimension once', async () => {
  const adapter = new SimulationAdapter()
  const { items: [node] } = (await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).body as Page<Node>
  const resources = { vcpu: 1, memory_mib: 512, disk_mib: 2048 }
  const request: ApiRequest = { method: 'POST', path: '/v1/instances', key: 'replay-test', body: { node_id: node.id, name: 'alpha', resources } }
  const accepted = await adapter.exchange(request)
  assert.equal(accepted.status, 202)
  assert.ok(isAck(accepted.body))
  const { instance_id, operation_id } = accepted.body
  const replay = await adapter.exchange({ ...request, body: { resources: { disk_mib: 2048, vcpu: 1, memory_mib: 512 }, name: '  alpha  ', node_id: node.id.toUpperCase() } })
  assert.deepEqual(replay.body, accepted.body)
  assert.equal(errorCode((await adapter.exchange({ ...request, body: { node_id: node.id, name: 'beta', resources } })).body), 'idempotency_conflict')

  const current = (await adapter.exchange({ method: 'GET', path: '/v1/nodes/' + node.id })).body as Node
  assert.deepEqual(current.available, { vcpu: node.available.vcpu - 1, memory_mib: node.available.memory_mib - 512, disk_mib: node.available.disk_mib - 2048 })
  adapter.tick()
  adapter.tick()
  adapter.setFault('worker')
  adapter.tick()
  const leased = (await adapter.exchange({ method: 'GET', path: '/v1/operations/' + operation_id })).body as Operation
  assert.equal(leased.status, 'running')
  adapter.tick()
  adapter.tick()
  adapter.setFault('healthy')
  adapter.tick()
  adapter.tick()
  adapter.tick()
  const operation = (await adapter.exchange({ method: 'GET', path: '/v1/operations/' + operation_id })).body as Operation
  assert.equal(operation.attempts, 2)
  assert.equal(operation.status, 'succeeded')
  assert.equal(adapter.events().filter(event => event.operationId === operation_id && event.kind === 'receipt').length, 1)
  const instance = (await adapter.exchange({ method: 'GET', path: '/v1/instances/' + instance_id })).body as Instance
  assert.equal(instance.state, 'stopped')
})

test('standalone contention stays atomic and release restores capacity', async () => {
  const adapter = new SimulationAdapter()
  const { items: [node] } = (await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).body as Page<Node>
  const request = (index: number): ApiRequest => ({
    method: 'POST', path: '/v1/reservations',
    body: { id: '70000000-0000-4000-8000-00000000000' + index, name: 'request-' + index, node_id: node.id, resources: node.available },
  })
  const [first, second] = await Promise.all([adapter.exchange(request(1)), adapter.exchange(request(2))])
  assert.equal(first.status, 201)
  assert.equal(second.status, 409)
  assert.equal(errorCode(second.body), 'insufficient_capacity')
  assert.equal((await adapter.exchange(request(1))).status, 200)
  const path = first.headers.location
  assert.equal((await adapter.exchange({ method: 'DELETE', path })).status, 204)
  assert.equal((await adapter.exchange({ method: 'DELETE', path })).status, 204)
  assert.equal(errorCode((await adapter.exchange(request(1))).body), 'reservation_released')
  const current = (await adapter.exchange({ method: 'GET', path: '/v1/nodes/' + node.id })).body as Node
  assert.deepEqual(current.available, node.available)
})

test('managed delete keeps capacity held through the receipt and releases only on settlement', async () => {
  const adapter = new SimulationAdapter()
  const { items: [node] } = (await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).body as Page<Node>
  const readAvailable = async () => {
    const reply = await adapter.exchange({ method: 'GET', path: '/v1/nodes/' + node.id })
    assert.equal(reply.status, 200)
    return (reply.body as Node).available
  }
  const provisioned = await adapter.exchange({
    method: 'POST', path: '/v1/instances', key: 'delete-test-provision',
    body: { node_id: node.id, name: 'temporary', resources: { vcpu: 1, memory_mib: 512, disk_mib: 2048 } },
  })
  assert.ok(isAck(provisioned.body))
  for (let tick = 0; tick < 3; tick++) adapter.tick()
  const held = await readAvailable()
  assert.notDeepEqual(held, node.available)

  const deleteRequest = {
    method: 'DELETE', path: '/v1/instances/' + provisioned.body.instance_id, key: 'delete-test-release',
  } as const
  const deleted = await adapter.exchange(deleteRequest)
  assert.equal(deleted.status, 202)
  assert.ok(isAck(deleted.body))
  const operationId = deleted.body.operation_id
  adapter.tick()
  adapter.tick()
  assert.ok(adapter.events().some(event => event.operationId === operationId && event.kind === 'receipt'))
  assert.deepEqual(await readAvailable(), held)
  adapter.tick()
  assert.deepEqual(await readAvailable(), node.available)
  assert.deepEqual((await adapter.exchange(deleteRequest)).body, deleted.body)
})

test('all six guided scenarios pass with traced requests on a fresh fixture', async () => {
  assert.equal(new Set(scenarios.map(scenario => scenario.id)).size, 6)
  for (const scenario of scenarios) {
    const adapter = new SimulationAdapter()
    const state = {}
    const exchanges: ApiRequest[] = []
    const exchange = (request: ApiRequest, signal?: AbortSignal) => {
      exchanges.push(request)
      return adapter.exchange(request, signal)
    }
    assert.ok(scenario.steps.length >= 3, scenario.id)
    for (const step of scenario.steps) {
      const result = await step.run({ adapter, state, exchange })
      assert.ok(result.pass, scenario.id + ' / ' + step.title.en + ' / ' + result.actual.en)
      assert.ok(result.actual.ru)
    }
    assert.ok(exchanges.length >= 3, scenario.id)
  }
})

test('an aborted scenario step cannot advance the clock or inject a fault', async () => {
  const adapter = new SimulationAdapter()
  const controller = new AbortController()
  const context = { adapter, state: {}, exchange: adapter.exchange.bind(adapter) }
  const backpressure = scenarios.find(scenario => scenario.id === 'backpressure')
  assert.ok(backpressure)
  const before = adapter.events()
  controller.abort()
  await assert.rejects(backpressure.steps[0].run(context, controller.signal), { name: 'AbortError' })
  assert.deepEqual(adapter.events(), before)
  assert.equal((await adapter.exchange({ method: 'GET', path: '/v1/nodes' })).status, 200)
})
