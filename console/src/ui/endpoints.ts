import type { ApiRequest, Method } from '../contract'
import { UUID } from '../contract'
import { ENDPOINTS, matchEndpoint, validQuery } from '../endpoints'

export type BodyKind = 'node' | 'availability' | 'reservation' | 'instance' | 'action'
export type Endpoint = { method: Method; path: string; query?: 'page' | 'scoped'; body?: BodyKind; lifecycle?: boolean }
const bodyKinds: Partial<Record<(typeof ENDPOINTS)[number]['id'], BodyKind>> = {
  registerNode: 'node', setNodeAvailability: 'availability', createReservation: 'reservation',
  provisionInstance: 'instance', instanceAction: 'action',
}
export const endpoints: Endpoint[] = ENDPOINTS.map(endpoint => ({
  method: endpoint.method, path: endpoint.path,
  query: 'query' in endpoint ? endpoint.query.length > 2 ? 'scoped' : 'page' : undefined,
  lifecycle: 'key' in endpoint,
  body: bodyKinds[endpoint.id],
}))

export const uuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
export function requestFromForm(endpoint: Endpoint, fields: FormData): ApiRequest | undefined {
  const value = (name: string) => String(fields.get(name) ?? '').trim()
  const resourceId = value('path_id')
  if (endpoint.path.includes('{id}') && !UUID.test(resourceId)) return
  const request: ApiRequest = { method: endpoint.method, path: endpoint.path.replace('{id}', resourceId) }
  if (endpoint.lifecycle) request.key = crypto.randomUUID()
  if (endpoint.query) {
    request.query = {}
    for (const key of endpoint.query === 'page' ? ['limit', 'after'] : ['limit', 'after', 'node_id', 'name']) {
      if (value(key)) request.query[key] = value(key)
    }
  }
  const shared = matchEndpoint(request.method, request.path)
  if (!shared || !validQuery(shared, new URLSearchParams(request.query))) return
  if (!endpoint.body) return request
  if (endpoint.body === 'availability') request.body = { availability: value('availability') }
  if (endpoint.body === 'action') request.body = { action: value('action') }
  if (['node', 'reservation', 'instance'].includes(endpoint.body)) {
    const name = value('name')
    const quantities = { vcpu: Number(value('vcpu')), memory_mib: Number(value('memory_mib')), disk_mib: Number(value('disk_mib')) }
    if (!name || !Object.values(quantities).every(qty => Number.isSafeInteger(qty) && qty > 0 && qty <= 2147483647)) return
    if (endpoint.body === 'node') request.body = { name, total: quantities }
    else {
      const node_id = value('node_id')
      if (!UUID.test(node_id)) return
      const data = { node_id, name, resources: quantities }
      const id = value('reservation_id') || crypto.randomUUID()
      if (endpoint.body === 'reservation' && !UUID.test(id)) return
      request.body = endpoint.body === 'reservation' ? { ...data, id } : data
    }
  }
  return request
}
