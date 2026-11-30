import * as Tabs from '@radix-ui/react-tabs'
import { Activity, ArrowDownRight, Braces, ChevronRight, CircleDot, RefreshCw, Route, X } from 'lucide-react'
import type { Locale, SimulationControl, Trace } from '../contract'
import { operationLabel, operationMessage } from './action-feedback'
import { UUID } from '../contract'
import { useSession } from './data'
import { CopyId, Empty, failure, Notice, number, Panel, Provenance, stamp, Status, stateLabel, tr } from './shared'
import { useState, type FormEvent } from 'react'

export function TracePayload({ trace, locale }: { trace: Trace; locale: Locale }) {
  const t = tr(locale)
  const query = trace.request.query ? new URLSearchParams(trace.request.query).toString() : ''
  return <div className="payload">
    <div className="payload-head"><span className="method">{trace.request.method}</span><code>{trace.request.path}{query && '?' + query}</code></div>
    <div className="payload-meta"><span>{trace.reply.status ? 'HTTP ' + trace.reply.status : failure(trace.reply, t)}</span><span>{number(trace.reply.elapsedMs, locale)} ms</span><Provenance source={trace.reply.source} t={t} /></div>
    {(trace.request.body || trace.request.key) ? <><div className="payload-label">{t('Request', 'Запрос')}</div>
      <pre>{trace.request.key && 'Idempotency-Key: ' + trace.request.key + '\n'}{trace.request.body ? JSON.stringify(trace.request.body, null, 2) : ''}</pre></> : null}
    {Object.keys(trace.reply.headers).length > 0 && <><div className="payload-label">{t('Response headers', 'Заголовки ответа')}</div><pre>{Object.entries(trace.reply.headers).map(([key, value]) => key + ': ' + value).join('\n')}</pre></>}
    <div className="payload-label">{t('Response body', 'Тело ответа')}</div>
    <pre>{typeof trace.reply.body === 'string' ? trace.reply.body : trace.reply.body == null ? t('No response body', 'Тело отсутствует') : JSON.stringify(trace.reply.body, null, 2)}</pre>
  </div>
}
export function TraceList({ entries, locale, onSelect }: { entries: Trace[]; locale: Locale; onSelect: (trace: Trace) => void }) {
  const t = tr(locale)
  return entries.length ? <div className="trace-list">{entries.map(trace => <button className="trace-item" key={trace.id} onClick={() => onSelect(trace)}>
    <span className="trace-seq">#{String(trace.id).padStart(3, '0')}</span><div><code><b>{trace.request.method}</b> {trace.request.path}</code>
      <small>{stamp(trace.observedAt, locale)} · {number(trace.reply.elapsedMs, locale)} ms</small></div>
    <span className={'trace-status ' + (trace.reply.status >= 400 || trace.reply.transport ? 'error' : '')}>{trace.reply.status || '—'}</span><ChevronRight size={13} />
  </button>)}</div> : <Empty>{t('No exchanges observed', 'Нет данных о запросах')}</Empty>
}
export default function Inspector({ locale, close }: { locale: Locale; close?: () => void }) {
  const t = tr(locale)
  const { selected, history, traces, adapter, timedOut, recheck } = useSession()
  const records = history[selected] ?? []
  const latest = records.at(-1)
  const [tab, setTab] = useState('timeline')
  const [trace, setTrace] = useState<Trace>()
  const events = adapter.source === 'simulation' ? (adapter as SimulationControl).events().filter(event => event.operationId === selected && selected) : []
  const entries = selected ? traces.filter(item => item.request.path === '/v1/operations/' + selected || (typeof item.reply.body === 'object' && item.reply.body && 'operation_id' in item.reply.body && item.reply.body.operation_id === selected)) : traces
  const currentTrace = trace?.reply.source === adapter.source && entries.some(item => item.id === trace.id) ? trace : entries[0]
  function inspect(item: Trace) { setTrace(item); setTab('http') }
  return <aside className="inspector" aria-label={t('Operation inspector', 'Инспектор операций')}>
    <header className="inspector-head"><span className="inspector-icon"><Route size={18} /></span><div><strong>{t('Trace inspector', 'Подробности операции')}</strong><small>{t('Current session', 'Текущая сессия')}</small></div>
      {close ? <button className="icon-button" onClick={close} aria-label={t('Close inspector', 'Закрыть подробности')}><X size={18} /></button> : <span className="trace-indicator" />}
    </header>
    <Tabs.Root value={tab} onValueChange={setTab}>
      <Tabs.List className="trace-tabs" aria-label={t('Trace view', 'Вид трассировки')}>
        <Tabs.Trigger value="timeline"><Activity size={14} />{t('Timeline', 'Хронология операций')}</Tabs.Trigger>
        <Tabs.Trigger value="http"><Braces size={14} />HTTP / JSON</Tabs.Trigger>
      </Tabs.List>
      <Tabs.Content value="timeline" className="inspector-body">
        {selected ? <>
          <div className="trace-section-title">{t('Selected operation', 'Выбранная операция')}<button className="icon-button" title={t('Refresh operation', 'Обновить операцию')} aria-label={t('Refresh operation', 'Обновить операцию')} onClick={() => { recheck(selected) }}><RefreshCw size={14} /></button></div>
          <CopyId id={selected} t={t} />
          {timedOut.includes(selected) && <Notice>{t('Automatic updates paused. Check again for the latest state.', 'Автообновление приостановлено. Запросите актуальное состояние.')}</Notice>}
          {latest && <div className="operation-summary"><Status state={latest.status} locale={locale} /><code>{latest.action}</code><span>{t('Attempts', 'Попытки')} <b>{latest.attempts}</b></span></div>}
          {latest?.error_code && <div className="trace-error"><code>{latest.error_code}</code></div>}
          {records.length || events.length ? <ol className="waterfall">
            {[
              ...records.map(item => ({ at: item.updated_at, label: stateLabel(item.status, locale), detail: t('API observation', 'Наблюдение API'), color: item.status })),
              ...events.map(item => ({ at: item.at, label: item.label[locale], detail: item.kind, color: 'event' })),
            ].sort((a, b) => a.at.localeCompare(b.at)).map((item, index) =>
              <li key={index} className={item.color}><i /><div><small>#{String(index + 1).padStart(2, '0')} · {stamp(item.at, locale)}</small><strong>{item.label}</strong><code>{item.detail}</code></div></li>)}
          </ol> : <Empty>{t('Awaiting an operation observation', 'Состояние операции ещё не получено')}</Empty>}
        </> : <div className="inspector-idle">
          <div className="idle-graphic"><i /><span><Route size={27} strokeWidth={1.4} /></span><i /></div>
          <h3>{t('No operation selected', 'Операция не выбрана')}</h3>
          <p>{t('Select a known operation or run a scenario to follow state transitions here.', 'Выберите известную операцию или запустите сценарий, чтобы проследить переходы состояния.')}</p>
        </div>}
        <div className="trace-section-title trace-recent">{selected ? t('Operation exchanges', 'Запросы операции') : t('Recent exchanges', 'Недавние запросы')} <Provenance source={adapter.source} t={t} /></div>
        <TraceList entries={entries.slice(0, 5)} locale={locale} onSelect={inspect} />
      </Tabs.Content>
      <Tabs.Content value="http" className="inspector-body">
        <div className="trace-section-title">{t('HTTP exchange', 'HTTP-запрос')}<Provenance source={adapter.source} t={t} /></div>
        {currentTrace ? <><TracePayload trace={currentTrace} locale={locale} /><div className="trace-section-title trace-recent">{t('Exchange history', 'История запросов')}</div><TraceList entries={entries.slice(0, 10)} locale={locale} onSelect={inspect} /></> : <Empty>{t('Choose an exchange', 'Выберите запрос')}</Empty>}
      </Tabs.Content>
    </Tabs.Root>
  </aside>
}

export function Operations({ locale, openInspector }: { locale: Locale; openInspector: () => void }) {
  const t = tr(locale)
  const { adapter, select, known, selected, history, acknowledged, timedOut, recheck } = useSession()
  const [id, setId] = useState('')
  function lookup(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    if (!UUID.test(id.trim())) return
    select(id.trim()); recheck(id.trim()); openInspector()
  }
  return <Panel title={t('Session operations', 'Операции в этой вкладке')} side={<Provenance source={adapter.source} t={t} />}
    description={t('Follow each request from acceptance to completion.', 'Следите за каждым запросом от приёма до завершения.')}>
    {known.length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>{t('Action', 'Действие')}</th><th>{t('Last state', 'Последнее состояние')}</th><th>{t('Details', 'Подробности')}</th></tr></thead>
      <tbody>{known.map(id => {
        const last = history[id]?.at(-1)
        const intent = acknowledged[id]
        const action = last?.action ?? intent?.action
        const expired = timedOut.includes(id)
        return <tr key={id} className={selected === id ? 'selected-row' : ''}>
          <td>{action ? <strong>{operationLabel(action, t)}</strong> : t('Recorded operation', 'Сохранённая операция')}{intent?.name && <p>{intent.name}</p>}</td>
          <td>{action ? operationMessage(action, last, expired, t) : <Status state={last?.status ?? 'unknown'} locale={locale} />}</td>
          <td><div className="inline">
            <button className="text-button" onClick={() => { select(id); if (!last && !intent && !expired) recheck(id); openInspector() }}><CircleDot size={14} />{t('Operation details', 'Подробности операции')}</button>
            {expired && <button className="button secondary small" onClick={() => recheck(id)}>{t('Check again', 'Проверить снова')}</button>}
          </div></td>
        </tr>
      })}</tbody></table></div> : <Empty>{t('No operations in this session.', 'В этой вкладке пока нет операций.')}</Empty>}
    <details className="operations-lookup technical-details"><summary>{t('Look up by operation ID', 'Найти по ID операции')}</summary>
      <form className="lookup" onSubmit={lookup}><label>{t('Operation UUID', 'UUID операции')}<input required pattern="[0-9a-fA-F-]{36}" value={id} onChange={event => setId(event.target.value)} /></label>
        <button className="button primary" type="submit" disabled={!UUID.test(id.trim())}>{t('Look up', 'Найти')}<ArrowDownRight size={15} /></button></form>
    </details>
  </Panel>
}
