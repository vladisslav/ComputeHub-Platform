import { UUID, isTerminal } from './contract.ts'
import type {
  Acknowledgement, Action, ApiReply, ApiRequest, Capacity, Instance, InstanceState,
  Node, Operation, Page, Reservation, SimulationControl, SimulationEvent,
} from './contract.ts'

const fields = ['vcpu', 'memory_mib', 'disk_mib'] as const
const baseline = Date.parse('2026-10-15T09:42:00Z')
const capacity = (vcpu: number, memory_mib: number, disk_mib: number): Capacity => ({ vcpu, memory_mib, disk_mib })
const fixedId = (kind: string, sequence: number): string =>
  kind + '0000000-0000-4000-8000-' + sequence.toString(16).padStart(12, '0')
const time = (offset: number): string => new Date(baseline + offset * 1000).toISOString()

const errors = {
  invalid_input: [400, 'The request is invalid.'],
  not_found: [404, 'The resource was not found.'],
  name_conflict: [409, 'The name is already in use.'],
  node_disabled: [409, 'The node is disabled.'],
  insufficient_capacity: [409, 'The node has insufficient capacity.'],
  reservation_id_conflict: [409, 'This reservation ID is associated with different request parameters.'],
  reservation_released: [409, 'This reservation ID has already been released. Use a new ID for a new reservation.'],
  idempotency_conflict: [409, 'This Idempotency-Key is already associated with a different request.'],
  operation_in_progress: [409, 'This instance already has an active operation.'],
  invalid_transition: [409, 'The action is invalid for the current instance state.'],
  db_busy: [503, 'The database is busy.'],
  db_unavailable: [503, 'The database is unavailable.'],
} as const

class RequestError extends Error {
  readonly code: keyof typeof errors

  constructor(code: keyof typeof errors) {
    super(code)
    this.code = code
  }
}

function reject(code: keyof typeof errors): never {
  throw new RequestError(code)
}

function exact(value: unknown, ...keys: string[]): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)
    || Object.keys(value).length !== keys.length || keys.some(key => !Object.hasOwn(value, key))) reject('invalid_input')
  return value as Record<string, unknown>
}

function quantities(value: unknown): Capacity {
  const { vcpu, memory_mib, disk_mib } = exact(value, ...fields)
  if (typeof vcpu !== 'number' || typeof memory_mib !== 'number' || typeof disk_mib !== 'number'
    || [vcpu, memory_mib, disk_mib].some(amount => !Number.isInteger(amount) || amount < 1 || amount > 2147483647)) {
    reject('invalid_input')
  }
  return capacity(vcpu, memory_mib, disk_mib)
}

function uuid(value: unknown): string {
  if (typeof value !== 'string' || !UUID.test(value)) reject('invalid_input')
  return value.toLowerCase()
}

function nameOf(value: unknown): string {
  if (typeof value !== 'string' || value.includes('\0') || [...value].length > 100) reject('invalid_input')
  const name = value.replace(/^ +| +$/g, '')
  if (!name) reject('invalid_input')
  return name
}

function requireResource<T>(item: T | undefined): T {
  if (item === undefined) reject('not_found')
  return item
}

type Fault = Parameters<SimulationControl['setFault']>[0]
type StoredNode = Omit<Node, 'allocated' | 'available'>
type Allocation = Pick<Instance, 'node_id' | 'name' | 'resources'>
type Claim = { fence: number; expiresAt: number }
const transitions: Record<Exclude<Action, 'provision'>, Partial<Record<InstanceState, InstanceState>>> = {
  start: { stopped: 'starting' }, stop: { running: 'stopping' }, reboot: { running: 'rebooting' },
  delete: { stopped: 'deleting', running: 'deleting', error: 'deleting' },
}
const settledState: Record<Action, InstanceState> = {
  provision: 'stopped', start: 'running', stop: 'stopped', reboot: 'running', delete: 'released',
}

/** Deterministic, in-memory implementation of the console's synthetic HTTP exchanges. */
export class SimulationAdapter implements SimulationControl {
  readonly source = 'simulation'
  private generation = 0
  private clock = 0
  private sequence = 16
  private requestSequence = 0
  private postgresDown = false
  private saturatedSlots = 0
  private workerDown = false
  private readonly nodes = new Map<string, StoredNode>()
  private readonly reservations = new Map<string, Reservation>()
  private readonly instances = new Map<string, Instance>()
  private readonly operations = new Map<string, Operation>()
  private readonly accepted = new Map<string, { fingerprint: string; ack: Acknowledgement }>()
  private readonly claims = new Map<string, Claim>()
  private readonly receipts = new Map<string, InstanceState>()
  private readonly reconciled = new Set<string>()
  private readonly timeline: SimulationEvent[] = []

  constructor() {
    this.reset()
  }

  /** Restore the fixture and invalidate queued exchanges from the old generation. */
  reset(): void {
    this.generation++
    this.clock = 0
    this.sequence = 16
    this.requestSequence = 0
    this.postgresDown = false
    this.saturatedSlots = 0
    this.workerDown = false
    for (const collection of [this.nodes, this.reservations, this.instances, this.operations, this.accepted, this.claims, this.receipts, this.reconciled]) collection.clear()
    this.timeline.length = 0

    const fixture = [
      { name: 'edge-fra-01', total: capacity(32, 65536, 524288), availability: 'active' },
      { name: 'edge-ams-02', total: capacity(24, 49152, 393216), availability: 'active' },
      { name: 'core-hel-03', total: capacity(48, 98304, 786432), availability: 'active' },
      { name: 'backup-fra-04', total: capacity(16, 32768, 262144), availability: 'disabled' },
    ] satisfies Pick<StoredNode, 'name' | 'total' | 'availability'>[]
    fixture.forEach((entry, index) => {
      const id = fixedId('a', index + 1)
      this.nodes.set(id, { ...entry, id, created_at: time(-3600 + index * 60) })
    })

    const workloads = [
      { name: 'api-primary', node: 1, resources: capacity(8, 16384, 131072), state: 'running', action: 'start', status: 'succeeded' },
      { name: 'queue-worker', node: 1, resources: capacity(4, 8192, 65536), state: 'running', action: 'start', status: 'succeeded' },
      { name: 'reporting-db', node: 2, resources: capacity(12, 24576, 196608), state: 'running', action: 'start', status: 'succeeded' },
      { name: 'canary-preview', node: 3, resources: capacity(6, 12288, 98304), state: 'provisioning', action: 'provision', status: 'running' },
      { name: 'batch-sandbox', node: 3, resources: capacity(4, 8192, 65536), state: 'stopped', action: 'stop', status: 'succeeded' },
    ] as const
    workloads.forEach((entry, index) => {
      const id = fixedId('b', index + 1)
      const operationId = fixedId('c', index + 1)
      const created_at = time(-240 + index * 40)
      const completedAt = entry.status === 'succeeded' ? time(-230 + index * 40) : null
      this.instances.set(id, { id, node_id: fixedId('a', entry.node), name: entry.name, resources: entry.resources, state: entry.state, created_at, released_at: null })
      this.operations.set(operationId, {
        id: operationId, instance_id: id, action: entry.action, status: entry.status,
        attempts: 1, error_code: null, created_at, updated_at: completedAt ?? time(-4), completed_at: completedAt,
      })
      this.event('accepted', 'Lifecycle request accepted', 'Запрос жизненного цикла принят', operationId, created_at)
      if (completedAt) {
        this.event('settled', 'Operation succeeded', 'Операция завершена', operationId, completedAt)
      } else {
        this.claims.set(operationId, { fence: 1, expiresAt: 3 })
        this.event('claim', 'Worker claimed operation · fence 1', 'Воркер взял операцию · токен 1', operationId, time(-4))
      }
    })

    const reservationId = fixedId('d', 1)
    this.reservations.set(reservationId, {
      id: reservationId, node_id: fixedId('a', 1), name: 'backup-window', state: 'reserved',
      resources: capacity(2, 4096, 32768), created_at: time(-900), released_at: null,
    })
    this.timeline.sort((a, b) => a.at.localeCompare(b.at))
  }

  /** Advance one synthetic second. Claims, receipts, and settlement occupy separate ticks. */
  tick(): void {
    this.clock++
    if (this.saturatedSlots > 0) {
      this.saturatedSlots--
      this.event('slot_freed', 'A synthetic executor slot became available', 'Освободился слот синтетического исполнителя')
    }
    if (this.postgresDown) return
    for (const operation of this.operations.values()) {
      if (isTerminal(operation.status)) continue
      const claim = this.claims.get(operation.id)
      if (claim && claim.expiresAt <= this.clock) {
        this.claims.delete(operation.id)
        this.reconciled.delete(operation.id)
        operation.status = 'pending'
        operation.updated_at = time(this.clock)
        this.event('lease_expired', 'Worker lease expired; operation ready for another claim', 'Аренда воркера истекла; операцию можно взять повторно', operation.id)
        continue
      }
      if (this.workerDown) continue
      if (!claim) {
        const fence = ++operation.attempts
        this.claims.set(operation.id, { fence, expiresAt: this.clock + 4 })
        operation.status = 'running'
        operation.updated_at = time(this.clock)
        this.event('claim', 'Worker claimed operation · fence ' + fence, 'Воркер взял операцию · токен ' + fence, operation.id)
      } else {
        this.deliver(operation, claim)
      }
    }
  }

  /** Inject a worker crash, unavailable PostgreSQL, or an occupied 2+1 executor fixture. */
  setFault(fault: Fault): void {
    this.postgresDown = fault === 'postgres'
    this.workerDown = fault === 'worker'
    this.saturatedSlots = fault === 'saturated' ? 3 : 0
    const descriptions = {
      healthy: ['Synthetic fault cleared', 'Синтетический сбой снят'],
      postgres: ['Synthetic PostgreSQL connection interrupted', 'Связь с синтетическим PostgreSQL прервана'],
      worker: ['Synthetic worker interrupted', 'Работа синтетического воркера прервана'],
      saturated: ['Two synthetic executors and one waiting position occupied', 'Заняты два синтетических исполнителя и одно место ожидания'],
    } as const
    const [en, ru] = descriptions[fault]
    this.event('fault', en, ru)
  }

  /** Read a snapshot of scheduler events without exposing mutable simulator state. */
  events(): readonly SimulationEvent[] {
    return structuredClone(this.timeline)
  }

  /** Validate and execute one exchange without a backend request. */
  async exchange(request: ApiRequest, signal?: AbortSignal): Promise<ApiReply> {
    signal?.throwIfAborted()
    const generation = this.generation
    await Promise.resolve()
    signal?.throwIfAborted()
    if (this.generation !== generation) throw new DOMException('Simulation reset', 'AbortError')

    // No await between validation and commit. Competing calls see the capacity left
    // by the preceding call, mirroring the node lock in the PostgreSQL service.
    const id = 'sim-' + (++this.requestSequence).toString().padStart(6, '0')
    const reply = (status: number, body: unknown, headers: Record<string, string> = {}): ApiReply => ({
      source: this.source, status, body: structuredClone(body), elapsedMs: 2,
      headers: { 'x-request-id': id, ...(body === null ? {} : { 'content-type': 'application/json; charset=utf-8' }), ...headers },
    })
    try {
      const { path, method } = request
      if (path === '/health/live' && method === 'GET') return reply(200, { status: 'ok' })
      if (path === '/health/ready' && method === 'GET') {
        return reply(this.postgresDown ? 503 : 200, { status: this.postgresDown ? 'unavailable' : 'ok' })
      }
      if ((path === '/metrics' || path === '/metrics/') && method === 'GET') {
        const available = !this.postgresDown && this.saturatedSlots < 3
        return reply(available ? 200 : 503, this.metrics(available), {
          'content-type': 'text/plain; version=0.0.4; charset=utf-8', 'cache-control': 'no-store',
        })
      }
      const route = /^\/v1\/(nodes|reservations|instances|operations)(?:\/([^/]+)(\/actions)?)?$/.exec(path)
      if (!route) reject('not_found')
      const [, collection, rawId, actionPath] = route
      const itemId = rawId ? uuid(rawId) : undefined
      if (this.postgresDown) reject('db_unavailable')
      if (this.saturatedSlots === 3) {
        this.event('db_busy', 'Executor limit reached · 503 db_busy', 'Достигнут лимит исполнителей · 503 db_busy')
        reject('db_busy')
      }

      switch (collection) {
        case 'nodes': {
          if (actionPath) break
          if (method === 'GET' && !itemId) return reply(200, this.page([...this.nodes.values()].map(node => this.nodeView(node)), request.query))
          if (method === 'GET' && itemId) return reply(200, this.nodeView(requireResource(this.nodes.get(itemId))))
          if (method === 'POST' && !itemId) {
            const body = exact(request.body, 'name', 'total')
            const name = nameOf(body.name)
            const total = quantities(body.total)
            if ([...this.nodes.values()].some(node => node.name === name)) reject('name_conflict')
            const node: StoredNode = { id: this.newId('a'), name, total, availability: 'active', created_at: time(this.clock) }
            this.nodes.set(node.id, node)
            return reply(201, this.nodeView(node), { location: '/v1/nodes/' + node.id })
          }
          if (method === 'PATCH' && itemId) {
            const { availability } = exact(request.body, 'availability')
            if (availability !== 'active' && availability !== 'disabled') reject('invalid_input')
            const node = requireResource(this.nodes.get(itemId))
            node.availability = availability
            return reply(200, this.nodeView(node))
          }
          break
        }
        case 'reservations': {
          if (actionPath) break
          if (method === 'GET' && !itemId) return reply(200, this.page([...this.reservations.values()], request.query, true))
          if (method === 'GET' && itemId) return reply(200, requireResource(this.reservations.get(itemId)))
          if (method === 'POST' && !itemId) {
            const body = exact(request.body, 'id', 'node_id', 'name', 'resources')
            const reservationId = uuid(body.id)
            const input = this.allocation(body)
            const prior = this.reservations.get(reservationId)
            if (this.instances.has(reservationId)) reject('not_found')
            if (prior) {
              if (prior.node_id !== input.node_id || prior.name !== input.name
                || fields.some(field => prior.resources[field] !== input.resources[field])) reject('reservation_id_conflict')
              if (prior.released_at) reject('reservation_released')
              return reply(200, prior)
            }
            this.validateAllocation(input)
            const reservation: Reservation = { ...input, id: reservationId, state: 'reserved', created_at: time(this.clock), released_at: null }
            this.reservations.set(reservationId, reservation)
            return reply(201, reservation, { location: '/v1/reservations/' + reservationId })
          }
          if (method === 'DELETE' && itemId) {
            const reservation = requireResource(this.reservations.get(itemId))
            reservation.state = 'released'
            reservation.released_at ??= time(this.clock)
            return reply(204, null)
          }
          break
        }
        case 'instances': {
          if (method === 'GET' && !itemId) return reply(200, this.page([...this.instances.values()], request.query, true))
          if (method === 'GET' && itemId && !actionPath) return reply(200, requireResource(this.instances.get(itemId)))
          let ack: Acknowledgement | undefined
          if (method === 'POST' && !itemId) {
            ack = this.submit(request.key, 'provision', undefined, this.allocation(exact(request.body, 'node_id', 'name', 'resources')))
          }
          if (method === 'POST' && itemId && actionPath) {
            const { action } = exact(request.body, 'action')
            if (action !== 'start' && action !== 'stop' && action !== 'reboot') reject('invalid_input')
            ack = this.submit(request.key, action, itemId)
          }
          if (method === 'DELETE' && itemId && !actionPath) ack = this.submit(request.key, 'delete', itemId)
          if (ack) return reply(202, ack, { location: '/v1/operations/' + ack.operation_id })
          break
        }
        case 'operations':
          if (method === 'GET' && itemId && !actionPath) return reply(200, requireResource(this.operations.get(itemId)))
      }
      return reply(404, { error: 'not_found' })
    } catch (error) {
      if (error instanceof RequestError) {
        const [status, message] = errors[error.code]
        return reply(status, { error: { code: error.code, message }, request_id: id })
      }
      throw error
    }
  }

  private newId(kind: string): string {
    let id: string
    do { id = fixedId(kind, this.sequence++) } while (this.reservations.has(id) || this.instances.has(id))
    return id
  }

  private event(kind: string, en: string, ru: string, operationId?: string, at = time(this.clock)): void {
    this.timeline.push({ at, operationId, kind, label: { en, ru } })
  }

  private allocation(body: Record<string, unknown>): Allocation {
    return { node_id: uuid(body.node_id), name: nameOf(body.name), resources: quantities(body.resources) }
  }

  private held(nodeId: string): (Reservation | Instance)[] {
    return [...this.instances.values(), ...this.reservations.values()]
      .filter(resource => resource.node_id === nodeId && resource.released_at === null)
  }

  private nodeView(node: StoredNode): Node {
    const allocated = capacity(0, 0, 0)
    for (const resource of this.held(node.id)) {
      for (const field of fields) allocated[field] += resource.resources[field]
    }
    const available = capacity(
      node.total.vcpu - allocated.vcpu, node.total.memory_mib - allocated.memory_mib, node.total.disk_mib - allocated.disk_mib,
    )
    return { ...node, allocated, available }
  }

  private validateAllocation(input: Allocation): void {
    const node = requireResource(this.nodes.get(input.node_id))
    if (this.held(node.id).some(resource => resource.name === input.name)) reject('name_conflict')
    if (node.availability !== 'active') reject('node_disabled')
    const { available } = this.nodeView(node)
    if (fields.some(field => input.resources[field] > available[field])) reject('insufficient_capacity')
  }

  private page<T extends { id: string; name: string; node_id?: string }>(items: T[], query: ApiRequest['query'] = {}, filterResources = false): Page<T> {
    const allowed = filterResources ? ['limit', 'after', 'node_id', 'name'] : ['limit', 'after']
    if (Object.keys(query).some(key => !allowed.includes(key))) reject('invalid_input')
    const limit = query.limit ?? '50'
    if (!/^[1-9][0-9]{0,2}$/.test(limit) || Number(limit) > 100) reject('invalid_input')
    const after = query.after === undefined ? undefined : uuid(query.after)
    const nodeId = query.node_id === undefined ? undefined : uuid(query.node_id)
    const name = query.name === undefined ? undefined : nameOf(query.name)
    const match = items.filter(item => (!after || item.id > after)
      && (!nodeId || item.node_id === nodeId) && (!name || item.name === name))
      .sort((a, b) => a.id.localeCompare(b.id))
    const count = Number(limit)
    return { items: match.slice(0, count), next_cursor: match.length > count ? match[count - 1].id : null }
  }

  private submit(key: string | undefined, action: Action, id?: string, input?: Allocation): Acknowledgement {
    if (!key || !/^[!-~]{1,128}$/.test(key)) reject('invalid_input')
    // Only normalized fields participate. Replay precedes capacity and state checks,
    // so it recovers an accepted operation even after its instance was released.
    const fingerprint = JSON.stringify([action, id, input])
    const accepted = this.accepted.get(key)
    if (accepted) {
      if (fingerprint !== accepted.fingerprint) reject('idempotency_conflict')
      return accepted.ack
    }
    const now = time(this.clock)
    let instance: Instance
    if (action === 'provision' && input) {
      this.validateAllocation(input)
      instance = { ...input, id: this.newId('b'), state: 'provisioning', created_at: now, released_at: null }
      this.instances.set(instance.id, instance)
    } else {
      if (action === 'provision' || !id) reject('invalid_input')
      instance = requireResource(this.instances.get(id))
      if ([...this.operations.values()].some(operation => operation.instance_id === id && !isTerminal(operation.status))) reject('operation_in_progress')
      const state = transitions[action][instance.state]
      if (!state) reject('invalid_transition')
      instance.state = state
    }

    const operationId = this.newId('c')
    const ack = { instance_id: instance.id, operation_id: operationId }
    this.accepted.set(key, { ack, fingerprint })
    this.operations.set(operationId, {
      id: operationId, instance_id: instance.id, action, status: 'pending', attempts: 0,
      error_code: null, created_at: now, updated_at: now, completed_at: null,
    })
    this.event('accepted', 'Lifecycle request accepted', 'Запрос жизненного цикла принят', operationId)
    return ack
  }

  private deliver(operation: Operation, claim: Claim): void {
    // The fence belongs to the current claim. Receipts use the stable operation
    // ID and outlive leases, so replacement workers never repeat the effect.
    if (this.claims.get(operation.id)?.fence !== claim.fence) return
    const receipt = this.receipts.get(operation.id)
    if (!receipt) {
      this.receipts.set(operation.id, settledState[operation.action])
      this.event('receipt', 'Provider effect committed with durable receipt', 'Эффект провайдера сохранён вместе с квитанцией', operation.id)
      return
    }
    if (claim.fence > 1 && !this.reconciled.has(operation.id)) {
      this.reconciled.add(operation.id)
      this.event('reconciled', 'Replacement worker recovered existing receipt', 'Новый воркер восстановил сохранённую квитанцию', operation.id)
      return
    }
    const now = time(this.clock)
    const instance = requireResource(this.instances.get(operation.instance_id))
    instance.state = receipt
    if (receipt === 'released') instance.released_at = now
    operation.status = 'succeeded'
    operation.updated_at = now
    operation.completed_at = now
    this.claims.delete(operation.id)
    this.reconciled.delete(operation.id)
    this.event('settled', 'Operation succeeded', 'Операция завершена', operation.id)
  }

  private metrics(available: boolean): string {
    const lines: string[] = []
    const gauge = (name: string, values: [string, number][]) => {
      const prefix = 'computehub_' + name
      lines.push('# TYPE ' + prefix + ' gauge')
      values.forEach(([labels, value]) => lines.push(prefix + labels + ' ' + value))
    }
    gauge('metrics_snapshot_available', [['', Number(available)]])
    if (available) {
      const operations = [...this.operations.values()]
      const pending = operations.filter(operation => operation.status === 'pending')
      const running = operations.filter(operation => operation.status === 'running')
      gauge('lifecycle_pending_deliveries', [['', pending.length]])
      gauge('lifecycle_blocked_deliveries', [['', 0]])
      const age = pending.length ? (Date.parse(time(this.clock)) - Date.parse(pending[0].created_at)) / 1000 : 0
      gauge('lifecycle_oldest_due_seconds', [['', age]])
      gauge('lifecycle_expired_worker_leases', [['', [...this.claims.values()].filter(claim => claim.expiresAt <= this.clock).length]])
      gauge('lifecycle_worker_registrations', [['{state="recent"}', Number(!this.workerDown)], ['{state="stale"}', Number(this.workerDown)]])
      const counts = new Map<string, number>()
      operations.forEach(operation => {
        const label = '{action="' + operation.action + '",status="' + operation.status + '",code="' + (operation.error_code ?? 'none') + '"}'
        counts.set(label, (counts.get(label) ?? 0) + 1)
      })
      gauge('lifecycle_operations', [...counts])
      gauge('lifecycle_queue_jobs', [['{state="inactive"}', pending.length], ['{state="active"}', running.length],
        ['{state="finished"}', operations.length - pending.length - running.length]])
    }
    const state = available ? (this.workerDown ? 'unavailable' : 'available') : 'unknown'
    gauge('lifecycle_worker_state', [['{state="' + state + '"}', 1]])
    return lines.join('\n') + '\n'
  }
}
