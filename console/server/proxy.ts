import type { IncomingMessage, ServerResponse } from 'node:http'
import { matchEndpoint, validQuery } from '../src/endpoints.ts'
import { UUID } from '../src/contract.ts'

type Options = { origin: string; upstream?: string; token?: string; timeoutMs?: number }
const prefix = '/console-api'
const maxRequest = 32 * 1024
const maxResponse = 1024 * 1024
const methods = new Set(['GET', 'POST', 'PATCH', 'DELETE'])
class GatewayError extends Error {
  readonly status: number
  readonly code: string
  constructor(status: number, code: string) {
    super(code)
    this.status = status
    this.code = code
  }
}

/** Configured upstreams are limited to a workstation loopback port or an existing loopback SSH forward. */
function loopback(value: string): URL {
  if (!/^http:\/\/127\.0\.0\.1:[1-9][0-9]{0,4}$/.test(value)) throw new TypeError('Expected an explicit HTTP loopback port')
  return new URL(value)
}

function reject(res: ServerResponse, status: number, code: string) {
  if (res.destroyed) return
  res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', 'X-ComputeHub-Gateway': '1' })
  res.end(JSON.stringify({ error: { code } }))
}

function requestBytes(req: IncomingMessage, signal: AbortSignal): Promise<string> {
  return new Promise((resolve, reject) => {
    const chunks: Buffer[] = []
    let size = 0
    function clear() {
      req.removeListener('data', data)
      req.removeListener('end', end)
      req.removeListener('error', fail)
      signal.removeEventListener('abort', fail)
    }
    function fail() { clear(); reject(new GatewayError(408, 'request_interrupted')) }
    function end() { clear(); resolve(Buffer.concat(chunks).toString('utf8')) }
    function data(chunk: Buffer) {
      size += chunk.length
      if (size > maxRequest) {
        clear()
        req.resume()
        reject(new GatewayError(413, 'request_too_large'))
      } else chunks.push(chunk)
    }
    req.on('data', data).once('end', end).once('error', fail)
    signal.addEventListener('abort', fail, { once: true })
  })
}

async function responseBytes(response: Response): Promise<string> {
  if (!response.body) return ''
  const reader = response.body.getReader()
  const chunks: Uint8Array[] = []
  let size = 0
  try {
    while (true) {
      const { value, done } = await reader.read()
      if (done) break
      size += value.byteLength
      if (size > maxResponse) throw new GatewayError(502, 'upstream_response_too_large')
      chunks.push(value)
    }
    return Buffer.concat(chunks).toString('utf8')
  } finally {
    await reader.cancel().catch(() => {})
  }
}

function containsCredential(value: unknown, token: string): boolean {
  const remaining = [value]
  while (remaining.length) {
    const item = remaining.pop()
    if (typeof item === 'string') {
      if (item.includes(token)) return true
    } else if (item && typeof item === 'object') {
      for (const [key, val] of Object.entries(item)) {
        if (key.includes(token)) return true
        remaining.push(val)
      }
    }
  }
  return false
}

/** A single-operator gateway. The browser marker and origin checks defend against other web origins. */
export function createProxy(options: Options) {
  const origin = loopback(options.origin)
  const upstream = options.upstream ? loopback(options.upstream) : undefined
  const token = options.token
  if (upstream?.origin === origin.origin) throw new TypeError('Loopback upstream conflicts with the Console port')
  if (token && !/^[\x21-\x7e]{1,512}$/.test(token)) throw new TypeError('Invalid Console credential format')
  let active = 0

  return async (req: IncomingMessage, res: ServerResponse, next: () => void) => {
    const raw = req.url || ''
    if (!raw.startsWith(prefix)) return next()
    if (req.headers.host !== origin.host || req.headers['x-computehub-console'] !== '1'
      || (req.headers.origin && req.headers.origin !== origin.origin)
      || (req.headers['sec-fetch-site'] && req.headers['sec-fetch-site'] !== 'same-origin')) {
      return reject(res, 403, 'origin_denied')
    }
    const method = req.method || ''
    if (!methods.has(method)) return reject(res, 405, 'method_denied')
    if (method !== 'GET' && req.headers.origin !== origin.origin) return reject(res, 403, 'origin_denied')
    const target = raw.slice(prefix.length)
    const delimiter = target.indexOf('?')
    const path = delimiter === -1 ? target : target.slice(0, delimiter)
    const query = delimiter === -1 ? '' : target.slice(delimiter + 1)
    if (raw.length > 2048 || raw.includes('#') || !/^\/[A-Za-z0-9/-]+$/.test(path) || path.includes('//'))
      return reject(res, 400, 'path_denied')
    if (path === '/status' && method === 'GET' && !query) {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' })
      return res.end(JSON.stringify({ available: !!upstream && !!token }))
    }
    const endpoint = matchEndpoint(method, path)
    if (!endpoint) return reject(res, 404, 'endpoint_denied')
    const params = new URLSearchParams(query)
    if (!validQuery(endpoint, params)) return reject(res, 400, 'query_denied')
    if (!upstream || !token) return reject(res, 503, 'upstream_not_configured')
    const count = Number(req.headers['content-length'] || 0)
    if (!Number.isSafeInteger(count) || count < 0 || count > maxRequest) return reject(res, 413, 'request_too_large')
    const json = method === 'POST' || method === 'PATCH'
    if (json && !/^application\/json(?:\s*;.*)?$/i.test(req.headers['content-type'] ?? ''))
      return reject(res, 415, 'unsupported_media_type')
    if (!json && (count > 0 || req.headers['transfer-encoding'])) return reject(res, 400, 'unexpected_body')
    const key = req.headers['idempotency-key']
    if (endpoint.key && (typeof key !== 'string' || !/^[\x21-\x7e]{1,128}$/.test(key)))
      return reject(res, 400, 'invalid_idempotency_key')
    if (active >= 8) return reject(res, 503, 'gateway_busy')

    active++
    const controller = new AbortController()
    const timeout = setTimeout(() => controller.abort(), options.timeoutMs ?? 5500)
    function close() { if (!res.writableEnded) controller.abort() }
    res.once('close', close)
    try {
      const body = json ? await requestBytes(req, controller.signal) : undefined
      if (body !== undefined) {
        try {
          const parsed = JSON.parse(body)
          if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) throw new Error()
        } catch { throw new GatewayError(400, 'invalid_json') }
      }
      const headers = new Headers({ Accept: path === '/metrics' ? 'text/plain, application/json' : 'application/json' })
      if (path.startsWith('/v1/') || path === '/metrics') headers.set('Authorization', 'Bearer ' + token)
      if (json) headers.set('Content-Type', 'application/json')
      if (endpoint.key) headers.set('Idempotency-Key', key as string)
      const suffix = params.size ? '?' + params.toString() : ''
      const upstreamResponse = await fetch(upstream.origin + path + suffix, {
        method, headers, body, redirect: 'manual', signal: controller.signal,
      })
      if (upstreamResponse.status >= 300 && upstreamResponse.status < 400) {
        await upstreamResponse.body?.cancel()
        throw new GatewayError(502, 'upstream_redirect_denied')
      }
      const output = await responseBytes(upstreamResponse)
      if (output.includes(token)) throw new GatewayError(502, 'upstream_response_rejected')
      const result: Record<string, string> = { 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' }
      const contentType = upstreamResponse.headers.get('content-type')
      if (output && /^application\/json(?:\s*;|$)/i.test(contentType ?? '')) {
        let parsed: unknown
        try { parsed = JSON.parse(output) } catch { throw new GatewayError(502, 'upstream_invalid_json') }
        if (containsCredential(parsed, token)) throw new GatewayError(502, 'upstream_response_rejected')
      }
      if (contentType && /^(application\/json|text\/plain)(?:\s*;[^\r\n]*)?$/i.test(contentType) && !contentType.includes(token))
        result['Content-Type'] = contentType
      else if (output) throw new GatewayError(502, 'upstream_media_type_denied')
      const requestId = upstreamResponse.headers.get('x-request-id')
      if (requestId && /^[\w.-]{1,128}$/.test(requestId) && !requestId.includes(token)) result['X-Request-ID'] = requestId
      if (upstreamResponse.status === 401 && upstreamResponse.headers.get('www-authenticate') === 'Bearer')
        result['WWW-Authenticate'] = 'Bearer'
      const location = upstreamResponse.headers.get('location')
      if (location && !location.includes(token)) {
        const relative = /^\/v1\/(?:operations|nodes|reservations)\/([^/]+)$/.exec(location)
        if (relative && UUID.test(relative[1])) result.Location = location
      }
      if (!res.destroyed) res.writeHead(upstreamResponse.status, result).end(output)
    } catch (err) {
      if (err instanceof GatewayError) reject(res, err.status, err.code)
      else reject(res, controller.signal.aborted ? 504 : 502, 'upstream_unavailable')
    } finally {
      active--
      clearTimeout(timeout)
      res.removeListener('close', close)
    }
  }
}
