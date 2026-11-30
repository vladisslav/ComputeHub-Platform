import * as Dialog from '@radix-ui/react-dialog'
import { ArrowRight, LockKeyhole, ShieldCheck, X } from 'lucide-react'
import { useRef, useState } from 'react'
import { succeeded, UUID, type ApiReply, type ApiRequest, type Capacity, type Locale } from '../contract'
import { displayGiB } from './resource-quantities'
import { acceptedOperation } from './operation-watch'
import { actionFromRequest, operationMessage, writeMessage } from './action-feedback'
import { useSession } from './data'
import { uuidPattern, type Endpoint } from './endpoints'
import { failure, resources, tr } from './shared'

export function RequestFields({ endpoint, locale, defaults }: { endpoint: Endpoint; locale: Locale; defaults?: Record<string, string> }) {
  const t = tr(locale)
  const makesResource = endpoint.body === 'node' || endpoint.body === 'reservation' || endpoint.body === 'instance'
  const scope = endpoint.query === 'scoped'
  return <div className="form-grid">
    {endpoint.path.includes('{id}') && <label>id · UUID<input name="path_id" required pattern={uuidPattern} defaultValue={defaults?.path_id} /></label>}
    {endpoint.query && <><label>limit<input name="limit" type="number" min={1} max={100} defaultValue={20} /></label><label>after · UUID<input name="after" pattern={uuidPattern} /></label></>}
    {(scope || (makesResource && endpoint.body !== 'node')) && <label>node_id · UUID<input name="node_id" required={!scope} pattern={uuidPattern} defaultValue={defaults?.node_id} /></label>}
    {endpoint.body === 'reservation' && <label>id · UUID<input name="reservation_id" pattern={uuidPattern} defaultValue={defaults?.reservation_id} placeholder={t('Generated if blank', 'Генерируется, если пусто')} /></label>}
    {(scope || makesResource) && <label>name<input name="name" required={makesResource} maxLength={100} defaultValue={defaults?.name} /></label>}
    {makesResource && resources.map(({ id, unit }) => <label key={id}>{id} · {unit}<input name={id} type="number" min={1} max={2147483647} step={1} required defaultValue={id === 'vcpu' ? 1 : id === 'memory_mib' ? 256 : 1024} /></label>)}
    {endpoint.body === 'availability' && <label>availability<select name="availability"><option>active</option><option>disabled</option></select></label>}
    {endpoint.body === 'action' && <label>action<select name="action"><option>start</option><option>stop</option><option>reboot</option></select></label>}
  </div>
}

export type Intent = { request: ApiRequest; title: string; name?: string; nodeName?: string; quantities?: Capacity; reconciliation?: string }
export type Pending = { intent: Intent; reply: ApiReply; origin?: string }
export function useCommands(locale: Locale, openInspector: () => void, screen: string, retained?: { current: Pending | undefined }) {
  const { adapter, exchange, history, timedOut, select, recheck } = useSession()
  const t = tr(locale)
  const [writes, setWrites] = useState(false)
  const [intent, setIntent] = useState<Intent>()
  const [last, setLast] = useState<Pending | undefined>(() => retained?.current)
  const [busy, setBusy] = useState(false)
  const busyRef = useRef(false)
  const [reconciled, setReconciled] = useState(false)
  const [readReply, setReadReply] = useState<ApiReply>()
  const [lookedUp, setLookedUp] = useState(false)
  const allowed = adapter.source === 'simulation' || writes
  const commit = async (action: Intent) => {
    if (!allowed || busyRef.current) return
    busyRef.current = true
    setBusy(true)
    setReconciled(false)
    setReadReply(undefined)
    setLookedUp(false)
    setIntent(undefined)
    try {
      const reply = await exchange(action.request)
      const reported = { intent: action, reply, origin: screen }
      // Carry only an unresolved Live intent across mode changes. Its response is never rendered in Simulation.
      if (retained) retained.current = reply.transport === 'uncertain' ? reported : undefined
      setLast(reported)
    } finally {
      busyRef.current = false
      setBusy(false)
    }
  }
  const requestWrite = (action: Intent) => {
    if (allowed && !busyRef.current && !unknown) setIntent(action)
  }
  const unknown = last?.reply.transport === 'uncertain'
  const reservationReplay = last?.intent.request.method === 'POST' && last.intent.request.path === '/v1/reservations'
  const replayable = Boolean(last?.intent.request.key || reservationReplay)
  const inspect = async () => {
    if (!last || busyRef.current) return
    const path = last.intent.reconciliation
    if (!path) return
    busyRef.current = true
    setBusy(true)
    try {
      const reply = await exchange({ method: 'GET', path })
      setReadReply(reply)
      setLookedUp(!reply.transport && (succeeded(reply) || reply.status === 404))
      // A successful lookup is evidence to inspect. Never infer an effect from a missing record.
      setReconciled(!reply.transport && (succeeded(reply) || reply.status === 404))
    } finally {
      busyRef.current = false
      setBusy(false)
    }
  }
  const ack = last && acceptedOperation(last.reply)
  const operation = ack ? history[ack.operation_id]?.at(-1) : undefined
  const expired = Boolean(ack && timedOut.includes(ack.operation_id))
  const resourceId = last && !last.reply.transport && succeeded(last.reply) && last.reply.body && typeof last.reply.body === 'object' && 'id' in last.reply.body
    && typeof last.reply.body.id === 'string' && UUID.test(last.reply.body.id) ? last.reply.body.id : undefined
  const resourceLink = last?.intent.request.path === '/v1/nodes' && resourceId ? '#nodes/' + resourceId :
    last?.intent.request.path === '/v1/reservations' && resourceId ? '#reservations/' + resourceId :
      ack && operation?.status === 'succeeded' && operation.action !== 'delete' ? '#instances/' + ack.instance_id : undefined
  const requestSection = last?.intent.request.path.split('/')[2]
  const success = Boolean(last && !last.reply.transport && (ack ? operation?.status === 'succeeded'
    : last.reply.status !== 202 && succeeded(last.reply)))
  const showResult = !success || screen === requestSection || (screen === 'explorer' && last?.origin === 'explorer')
  const banner = <>
    {adapter.source === 'live' && <div className="write-bar"><div>{writes ? <ShieldCheck size={17} /> : <LockKeyhole size={17} />}{writes ? t('Changes enabled for this session', 'Изменения разрешены в этой сессии') : t('Live session is read-only', 'Подключение только для чтения')}</div>
      <button className="button secondary small" disabled={busy} onClick={() => setWrites(value => !value)}>{writes ? t('Disable writes', 'Запретить изменения') : t('Enable writes for this session', 'Разрешить изменения в этой сессии')}</button></div>}
    {last && showResult && <div className="command-result">
      <div className="management-result-head">
        <div role="status"><strong>{ack ? operationMessage(operation?.action ?? actionFromRequest(last.intent.request), operation, expired, t) : writeMessage(last.intent.request, last.reply, t)}</strong>
          {last.intent.name && <span> · {last.intent.name}</span>}</div>
        <div className="inline">
          {expired && ack && <button className="button secondary small" onClick={() => recheck(ack.operation_id)}>{t('Check again', 'Проверить снова')}</button>}
          {resourceLink && <a className="button secondary small" href={resourceLink}>{t('Open resource', 'Открыть ресурс')}</a>}
          {ack && <button className="button secondary small" onClick={() => { select(ack.operation_id); openInspector() }}>{t('Operation details', 'Подробности операции')}</button>}
          <button className="icon-button" type="button" aria-label={t('Dismiss notification', 'Закрыть уведомление')} disabled={unknown || (Boolean(ack) && !expired && operation?.status !== 'succeeded' && operation?.status !== 'failed')} onClick={() => setLast(undefined)}><X size={14} /></button>
        </div>
      </div>
      <details className="technical-details"><summary>{t('Technical details', 'Технические подробности')}</summary>
        <p><code>{last.intent.request.method} {last.intent.request.path}</code> · HTTP {last.reply.status || '—'}</p>
        {last.reply.headers['x-request-id'] && <p>{t('Request ID', 'ID запроса')}: <code>{last.reply.headers['x-request-id']}</code></p>}
        {ack && <p>{t('Operation ID', 'ID операции')}: <code>{ack.operation_id}</code></p>}
        <pre>{JSON.stringify(last.reply.body ?? null, null, 2)}</pre>
      </details>
      {unknown && <div className="command-tools">
        {last.intent.reconciliation && <button className="button secondary small" onClick={() => { void inspect() }} disabled={busy}>{t('Reconcile with a read', 'Сверить через чтение')}</button>}
        {replayable && <button className="button secondary small" onClick={() => { void commit(last.intent) }} disabled={busy || !allowed || (reservationReplay && !lookedUp)}>{t('Replay original request', 'Повторить исходный запрос')}</button>}
        {!replayable && reconciled && <button className="button secondary small" onClick={() => { if (retained) retained.current = undefined; setLast(undefined) }}>{t('Dismiss after reconciliation', 'Закрыть после сверки')}</button>}
        {readReply && <span>{readReply.transport ? failure(readReply, t) : `HTTP ${readReply.status}`}</span>}
      </div>}
    </div>}
  </>
  const modal = <Dialog.Root open={Boolean(intent)} onOpenChange={open => { if (!open) setIntent(undefined) }}>
    <Dialog.Portal><Dialog.Overlay className="overlay" /><Dialog.Content className="dialog">
      <Dialog.Title>{intent?.title}</Dialog.Title><Dialog.Description>{t('Confirm the affected resource and the requested change.', 'Проверьте ресурс и подтвердите изменение.')}</Dialog.Description>
      <Dialog.Close className="icon-button dialog-close" aria-label={t('Close', 'Закрыть')}><X size={18} /></Dialog.Close>
      {intent && <div className="intent">{intent.name && <strong>{intent.name}</strong>}{intent.nodeName && <span>{t('Node', 'Узел')}: {intent.nodeName}</span>}{intent.quantities && <span>{displayGiB(intent.quantities, locale)}</span>}
        <details className="technical-details"><summary>{t('Technical details', 'Технические подробности')}</summary><code>{intent.request.method} {intent.request.path}</code>{intent.request.body != null && <pre>{JSON.stringify(intent.request.body, null, 2)}</pre>}</details></div>}
      <div className="dialog-actions"><Dialog.Close className="button secondary">{t('Cancel', 'Отмена')}</Dialog.Close><button className="button primary" onClick={() => { if (intent) void commit(intent) }} disabled={busy || !allowed}>{t('Confirm action', 'Подтвердить')}<ArrowRight size={14} /></button></div>
    </Dialog.Content></Dialog.Portal>
  </Dialog.Root>
  return { allowed: allowed && !unknown && !busy, modeLocked: adapter.source === 'live' && busy, uncertain: Boolean(unknown), requestWrite, banner, modal }
}
export type Commands = ReturnType<typeof useCommands>
