import { isAck, isTerminal, UUID, type ApiReply, type Operation } from '../contract.ts'

export function acceptedOperation(reply: ApiReply) {
  if (reply.status !== 202 || reply.transport || !isAck(reply.body)) return undefined
  const { operation_id, instance_id } = reply.body
  return UUID.test(operation_id) && UUID.test(instance_id) && reply.headers.location === '/v1/operations/' + operation_id
    ? reply.body : undefined
}

const INITIAL_INTERVAL = 1000
const SLOW_INTERVAL = 5000
const WINDOW = 90000

/** Gives one due operation to the transport at a time, in earliest-due order. */
export class OperationWatch {
  private readonly rows = new Map<string, { until: number; due: number; started: number }>()
  private intervalUntil = 0

  track(id: string, now: number, recheck = false) {
    if (recheck || !this.rows.has(id)) this.rows.set(id, { started: now, until: now + WINDOW, due: now })
  }

  take(now: number) {
    if (now < this.intervalUntil) return undefined
    let due = Infinity
    let selected: string | undefined
    for (const [id, row] of this.rows) {
      if (row.until <= now || row.due > now || row.due >= due) continue
      selected = id
      due = row.due
    }
    if (selected) {
      const row = this.rows.get(selected)!
      row.due = now + (now - row.started < 12000 ? INITIAL_INTERVAL : SLOW_INTERVAL)
      this.intervalUntil = now + INITIAL_INTERVAL
    }
    return selected
  }

  observe(record: Operation) {
    if (isTerminal(record.status)) this.rows.delete(record.id)
  }

  hasActive(now: number) {
    return Array.from(this.rows.values()).some(row => row.until > now)
  }

  expired(now: number) {
    return Array.from(this.rows).filter(([, row]) => row.until <= now).map(([id]) => id)
  }

  clear() {
    this.rows.clear()
    this.intervalUntil = 0
  }
}
