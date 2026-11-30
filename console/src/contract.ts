export type Source = 'simulation' | 'live'
export type Locale = 'en' | 'ru'
export type Localized = Readonly<Record<Locale, string>>
export type Capacity = { vcpu: number; memory_mib: number; disk_mib: number }
export type Availability = 'active' | 'disabled'
export type Node = { id: string; name: string; availability: Availability; total: Capacity; allocated: Capacity; available: Capacity; created_at: string }
export type InstanceState = 'provisioning' | 'stopped' | 'starting' | 'running' | 'stopping' | 'rebooting' | 'deleting' | 'error' | 'released'
export type Instance = { id: string; node_id: string; name: string; state: InstanceState; resources: Capacity; created_at: string; released_at: string | null }
export type Reservation = { id: string; node_id: string; name: string; state: 'reserved' | 'released'; resources: Capacity; created_at: string; released_at: string | null }
export type Action = 'provision' | 'start' | 'stop' | 'reboot' | 'delete'
export type OperationStatus = 'pending' | 'running' | 'succeeded' | 'failed'
export type Operation = { id: string; instance_id: string; action: Action; status: OperationStatus; attempts: number; error_code: string | null; created_at: string; updated_at: string; completed_at: string | null }
export type Page<T> = { items: T[]; next_cursor: string | null }
export type Acknowledgement = { instance_id: string; operation_id: string }
export type Method = 'GET' | 'POST' | 'PATCH' | 'DELETE'
export type ApiRequest = { method: Method; path: string; query?: Record<string, string>; body?: unknown; key?: string }
export type ApiReply = { source: Source; status: number; headers: Record<string, string>; body: unknown; elapsedMs: number; transport?: 'unavailable' | 'invalid_response' | 'uncertain' }
export interface Adapter {
  readonly source: Source
  exchange(request: ApiRequest, signal?: AbortSignal): Promise<ApiReply>
}
export type Trace = { id: number; request: ApiRequest; reply: ApiReply; observedAt: number }
export type ScenarioStepResult = { actual: Localized; pass: boolean }
export type ScenarioStep = { title: Localized; explanation: Localized; expected: Localized; run: (context: ScenarioContext, signal?: AbortSignal) => Promise<ScenarioStepResult> }
export type ScenarioContext = { adapter: SimulationControl; state: Record<string, unknown>; exchange: Adapter['exchange'] }
export type Scenario = { id: string; title: Localized; summary: Localized; steps: ScenarioStep[] }
export type SimulationEvent = { at: string; operationId?: string; kind: string; label: Localized }
export interface SimulationControl extends Adapter {
  readonly source: 'simulation'
  reset(): void
  tick(): void
  setFault(fault: 'healthy' | 'postgres' | 'worker' | 'saturated'): void
  events(): readonly SimulationEvent[]
}
export function isTerminal(status: OperationStatus): boolean { return status === 'succeeded' || status === 'failed' }
export function succeeded(reply: ApiReply): boolean { return reply.status >= 200 && reply.status < 300 }
export function errorCode(body: unknown): string | undefined {
  if (!body || typeof body !== 'object' || !('error' in body)) return
  const error = body.error
  if (typeof error === 'string') return error
  if (error && typeof error === 'object' && 'code' in error && typeof error.code === 'string') return error.code
}
export function isAck(body: unknown): body is Acknowledgement {
  return !!body && typeof body === 'object' && 'instance_id' in body && typeof body.instance_id === 'string'
    && 'operation_id' in body && typeof body.operation_id === 'string'
}
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
