import { useState, type ReactNode } from 'react'
import { Check, CircleAlert, Copy, Cpu, HardDrive, MemoryStick } from 'lucide-react'
import type { ApiReply, Capacity, Locale, Node, Source } from '../contract'
import { errorCode } from '../contract'

export type Translate = (en: string, ru: string) => string
export const tr = (locale: Locale): Translate => (en, ru) => locale === 'ru' ? ru : en
export const resources = [
  { id: 'vcpu', label: 'CPU', unit: 'vCPU', icon: Cpu, tone: 'cpu' },
  { id: 'memory_mib', label: 'RAM', unit: 'MiB', icon: MemoryStick, tone: 'ram' },
  { id: 'disk_mib', label: 'DISK', unit: 'MiB', icon: HardDrive, tone: 'disk' },
] as const
export const emptyCapacity = (): Capacity => ({ vcpu: 0, memory_mib: 0, disk_mib: 0 })
export const number = (value: number, locale: Locale) => new Intl.NumberFormat(locale).format(value)
export const stamp = (value: number | string, locale: Locale) => new Date(value).toLocaleTimeString(locale, { hour12: false, timeZone: 'UTC' })
export function totals(nodes: Node[], key: 'total' | 'allocated' | 'available') {
  return nodes.reduce((sum, node) => {
    for (const { id } of resources) sum[id] += node[key][id]
    return sum
  }, emptyCapacity())
}
const states: Record<string, string> = {
  active: 'активен', disabled: 'отключён', pending: 'ожидание', running: 'в работе', succeeded: 'выполнено', failed: 'ошибка',
  stopped: 'остановлен', starting: 'запуск', stopping: 'остановка', provisioning: 'создание', rebooting: 'перезапуск',
  deleting: 'удаление', error: 'ошибка', released: 'освобождён', reserved: 'активен', unknown: 'неизвестно',
  ready: 'готов', degraded: 'деградация', unavailable: 'недоступен', healthy: 'доступен',
  provision: 'создать', start: 'запустить', stop: 'остановить', reboot: 'перезапустить', delete: 'удалить',
}
export function stateLabel(state: string, locale: Locale) {
  return locale === 'ru' ? states[state] ?? state : state
}
export function Status({ state, locale }: { state: string; locale: Locale }) {
  const tone = ['active', 'healthy', 'ready', 'succeeded', 'running', 'reserved'].includes(state) ? 'green'
    : ['failed', 'error', 'unavailable'].includes(state) ? 'red'
      : ['pending', 'degraded', 'provisioning', 'starting', 'stopping', 'rebooting', 'deleting'].includes(state) ? 'amber' : 'quiet'
  return <span className={'status ' + tone}><i />{stateLabel(state, locale)}</span>
}
export function Provenance({ source, t }: { source: Source | 'historical'; t: Translate }) {
  return <span className={'provenance ' + source}><i />{source === 'simulation' ? t('Synthetic', 'Демонстрационные данные') : source === 'live' ? t('Live API', 'Live API') : t('Measured', 'Измерено')}</span>
}
export function Panel({ title, side, children, className = '', description }: {
  title: string; side?: ReactNode; description?: string; children: ReactNode; className?: string
}) {
  return <section className={'panel ' + className}>
    <header className="panel-head"><div><h2>{title}</h2>{description && <p>{description}</p>}</div>{side}</header>
    {children}
  </section>
}
export function Empty({ children }: { children: ReactNode }) {
  return <div className="empty">{children}</div>
}
export function CopyId({ id, t }: { id: string; t: Translate }) {
  const [copied, setCopied] = useState(false)
  return <div className="copy-id"><code>{id}</code><button className="icon-button" type="button" aria-label={t('Copy ID', 'Копировать ID')} title={t('Copy ID', 'Копировать ID')}
    onClick={() => { navigator.clipboard?.writeText(id).then(() => setCopied(true)).catch(() => setCopied(false)) }}>{copied ? <Check size={13} /> : <Copy size={13} />}</button>
    <span className="sr-only" role="status">{copied ? t('Copied', 'Скопировано') : ''}</span></div>
}
export function Rail({ used, max, label, tone }: { used: number; max: number; label: string; tone: string }) {
  const percent = max > 0 ? Math.min(100, Math.max(0, used * 100 / max)) : 0
  return <div className={'rail ' + tone} role="meter" aria-label={label} aria-valuenow={used} aria-valuemin={0} aria-valuemax={max > 0 ? max : 1}>
    <span style={{ width: `${percent}%` }} />
  </div>
}
export function failure(reply: ApiReply, t: Translate) {
  if (reply.transport === 'uncertain') return t('Write outcome unknown', 'Результат записи неизвестен')
  if (reply.transport) return t('Connection or response failure', 'Ошибка соединения или ответа')
  const detail = errorCode(reply.body)
  return `HTTP ${reply.status}${detail ? ' · ' + detail : ''}`
}
export function Notice({ children }: { children: ReactNode }) {
  return <div className="notice" role="status"><CircleAlert size={16} />{children}</div>
}
