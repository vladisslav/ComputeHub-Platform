import { ArrowRight, FileJson, Send } from 'lucide-react'
import { useEffect, useRef, useState, type FormEvent } from 'react'
import { succeeded, type ApiReply, type ApiRequest, type Capacity, type Locale, type Node, type Reservation, type Instance, type Trace } from '../contract'
import { type Commands, RequestFields } from './Commands'
import { useSession } from './data'
import { endpoints, requestFromForm } from './endpoints'
import { TraceList, TracePayload } from './Inspector'
import { Empty, failure, Notice, Panel, Provenance, tr } from './shared'

export default function Explorer({ locale, commands }: { locale: Locale; commands: Commands }) {
  const t = tr(locale)
  const { adapter, exchange, traces } = useSession()
  const [index, setIndex] = useState(3)
  const [busy, setBusy] = useState(false)
  const [message, setMessage] = useState('')
  const [selected, setSelected] = useState<Trace>()
  const [submitted, setSubmitted] = useState<ApiRequest>()
  const [lastRead, setLastRead] = useState<ApiReply>()
  const controller = useRef<AbortController | undefined>(undefined)
  useEffect(() => () => controller.current?.abort(), [])
  const target = endpoints[index]
  const display = selected ?? traces.find(trace => trace.request === submitted)
  async function send(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const form = new FormData(event.currentTarget)
    const request = requestFromForm(target, form)
    if (!request) { setMessage(t('Check the endpoint fields.', 'Проверьте поля запроса.')); return }
    setBusy(true); setMessage(''); setSelected(undefined); setLastRead(undefined); setSubmitted(request)
    controller.current?.abort()
    const next = new AbortController()
    controller.current = next
    try {
      if (request.method === 'GET') {
        const reply = await exchange(request, next.signal)
        if (!next.signal.aborted) setLastRead(reply)
      } else {
        const data = request.body as { id?: string; name?: string; total?: Capacity; resources?: Capacity } | undefined
        let reconciliation: string | undefined
        let quantities = data?.resources ?? data?.total
        let name = data?.name
        if (target.path.includes('{id}')) {
          reconciliation = request.path.replace(/\/actions$/, '')
          const reply = await exchange({ method: 'GET', path: reconciliation }, next.signal)
          if (next.signal.aborted) return
          if (!succeeded(reply)) { setMessage(failure(reply, t)); return }
          const record = reply.body as Node | Reservation | Instance
          quantities = 'allocated' in record ? record.allocated : record.resources
          name = record.name
        } else if (target.body === 'reservation') reconciliation = '/v1/reservations/' + data?.id
        else if (target.body === 'node') reconciliation = '/v1/nodes'
        commands.requestWrite({ title: t('Review API write', 'Проверить запрос записи'), request, reconciliation, quantities, name })
      }
    } finally {
      if (!next.signal.aborted) setBusy(false)
    }
  }
  return <div className="explorer-grid">
    <Panel title={t('REST contract', 'Контракт REST')} side={<Provenance source={adapter.source} t={t} />}>
      <div className="endpoint-list">{endpoints.map((entry, i) => <button key={entry.method + entry.path} aria-pressed={i === index} onClick={() => {
        controller.current?.abort(); setIndex(i); setBusy(false); setMessage('')
      }}><span className={'method ' + entry.method.toLowerCase()}>{entry.method}</span><code>{entry.path}</code></button>)}</div>
    </Panel>
    <div className="column"><Panel title={t('Compose request', 'Составить запрос')}>
      <form className="explorer-form" key={target.method + target.path} onSubmit={event => { void send(event) }}>
        <div className="endpoint-label"><FileJson size={16} /><span className="method">{target.method}</span><code>{target.path}</code></div>
        <RequestFields locale={locale} endpoint={target} />
        {message && <Notice>{message}</Notice>}
        <button className="button primary" type="submit" disabled={busy || (target.method !== 'GET' && !commands.allowed)}>{target.method === 'GET' ? t('Send request', 'Отправить запрос') : t('Review write', 'Проверить запись')}{target.method === 'GET' ? <Send size={14} /> : <ArrowRight size={14} />}</button>
      </form>
    </Panel>
    <Panel title={t('HTTP response', 'Ответ HTTP')} side={<Provenance source={adapter.source} t={t} />}>
      {lastRead && !succeeded(lastRead) && <Notice>{failure(lastRead, t)}</Notice>}
      {display ? <TracePayload trace={display} locale={locale} /> : <Empty>{t('Send a request to see its response.', 'Отправьте запрос, чтобы увидеть ответ.')}</Empty>}
    </Panel>
    <Panel title={t('Recent exchanges', 'Недавние запросы')}><TraceList entries={traces.slice(0, 15)} locale={locale} onSelect={setSelected} /></Panel></div>
  </div>
}
