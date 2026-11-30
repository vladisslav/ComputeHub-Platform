import type { operations } from './openapi.generated.ts'
import type { Method } from './contract.ts'
import { UUID } from './contract.ts'

type Endpoint = { id: keyof operations; method: Method; path: string; query?: readonly string[]; key?: boolean }
const page = ['limit', 'after'] as const
const filtered = [...page, 'node_id', 'name'] as const

export const ENDPOINTS = [
  { id: 'getLiveness', method: 'GET', path: '/health/live' },
  { id: 'getReadiness', method: 'GET', path: '/health/ready' },
  { id: 'getMetrics', method: 'GET', path: '/metrics' },
  { id: 'listNodes', method: 'GET', path: '/v1/nodes', query: page },
  { id: 'registerNode', method: 'POST', path: '/v1/nodes' },
  { id: 'getNode', method: 'GET', path: '/v1/nodes/{id}' },
  { id: 'setNodeAvailability', method: 'PATCH', path: '/v1/nodes/{id}' },
  { id: 'listReservations', method: 'GET', path: '/v1/reservations', query: filtered },
  { id: 'createReservation', method: 'POST', path: '/v1/reservations' },
  { id: 'getReservation', method: 'GET', path: '/v1/reservations/{id}' },
  { id: 'releaseReservation', method: 'DELETE', path: '/v1/reservations/{id}' },
  { id: 'listInstances', method: 'GET', path: '/v1/instances', query: filtered },
  { id: 'provisionInstance', method: 'POST', path: '/v1/instances', key: true },
  { id: 'getInstance', method: 'GET', path: '/v1/instances/{id}' },
  { id: 'instanceAction', method: 'POST', path: '/v1/instances/{id}/actions', key: true },
  { id: 'deleteInstance', method: 'DELETE', path: '/v1/instances/{id}', key: true },
  { id: 'getOperation', method: 'GET', path: '/v1/operations/{id}' },
] as const satisfies readonly Endpoint[]

export function matchEndpoint(method: string, path: string): Endpoint | undefined {
  const incoming = path.split('/')
  return ENDPOINTS.find(endpoint => {
    if (method !== endpoint.method) return false
    const parts = endpoint.path.split('/')
    return parts.length === incoming.length && parts.every((part, i) => part === '{id}' ? UUID.test(incoming[i]) : part === incoming[i])
  })
}

export function validQuery(endpoint: Endpoint, params: URLSearchParams): boolean {
  const seen = new Set<string>()
  for (const [key, val] of params) {
    if (!endpoint.query?.includes(key) || seen.has(key)) return false
    seen.add(key)
    if ((key === 'after' || key === 'node_id') && !UUID.test(val)) return false
    if (key === 'limit' && !/^(?:[1-9]|[1-9][0-9]|100)$/.test(val)) return false
    if (key === 'name' && (/^ *$/.test(val) || [...val].length > 100 || val.includes('\0'))) return false
  }
  return true
}
