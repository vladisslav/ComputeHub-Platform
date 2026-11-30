import type { Adapter, ApiReply, ApiRequest } from './contract.ts'
import { errorCode, isAck, UUID } from './contract.ts'
import { matchEndpoint, validQuery } from './endpoints.ts'

/** Client-side REST adapter with a fixed same-origin gateway and no credential inputs. */
export class RestAdapter implements Adapter {
  readonly source = 'live'
  private readonly fetcher: typeof fetch
  constructor(fetcher: typeof fetch = globalThis.fetch.bind(globalThis)) { this.fetcher = fetcher }

  async exchange(request: ApiRequest, signal?: AbortSignal): Promise<ApiReply> {
    const started = performance.now()
    const fallback = (transport: NonNullable<ApiReply['transport']>): ApiReply => ({
      source: 'live', status: 0, headers: {}, body: null, elapsedMs: performance.now() - started, transport,
    })
    const endpoint = matchEndpoint(request.method, request.path)
    const query = new URLSearchParams(request.query)
    if (!endpoint || !validQuery(endpoint, query)) return fallback('invalid_response')
    const headers = new Headers({ 'X-ComputeHub-Console': '1' })
    if (request.body !== undefined) headers.set('Content-Type', 'application/json')
    if (request.key) headers.set('Idempotency-Key', request.key)
    const isWrite = request.method !== 'GET'
    try {
      const response = await this.fetcher('/console-api' + request.path + (query.size ? '?' + query.toString() : ''), {
        method: request.method, headers, signal, redirect: 'error', credentials: 'omit', cache: 'no-store',
        body: request.body === undefined ? undefined : JSON.stringify(request.body),
      })
      const body: unknown = response.status === 204 ? null
        : /^application\/json(?:\s*;|$)/i.test(response.headers.get('content-type') ?? '') ? await response.json() : await response.text()
      const safe: Record<string, string> = {}
      for (const name of ['location', 'x-request-id', 'content-type', 'www-authenticate']) {
        const value = response.headers.get(name)
        if (value) safe[name] = value
      }
      const invalidAck = response.status === 202 && (!isAck(body) || !UUID.test(body.operation_id) || !UUID.test(body.instance_id)
        || safe.location !== '/v1/operations/' + body.operation_id)
      if (invalidAck) delete safe.location
      const gatewayFailure = response.headers.has('x-computehub-gateway') && response.status >= 500
      const code = errorCode(body)
      const refusedBeforeDispatch = code === 'gateway_busy' || code === 'upstream_not_configured'
      const ambiguous = isWrite && (invalidAck || code === 'write_outcome_unknown' || (gatewayFailure && !refusedBeforeDispatch))
      return {
        source: 'live', status: response.status, body, headers: safe, elapsedMs: performance.now() - started,
        transport: ambiguous ? 'uncertain' : gatewayFailure ? 'unavailable' : undefined,
      }
    } catch (err) {
      if (signal?.aborted) throw err
      return fallback(isWrite ? 'uncertain' : 'unavailable')
    }
  }
}
