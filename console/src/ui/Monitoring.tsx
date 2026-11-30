import { Activity, Database, RefreshCw } from 'lucide-react'
import { CartesianGrid, Line, LineChart, ResponsiveContainer, Tooltip, XAxis, YAxis } from 'recharts'
import type { ApiReply, Locale } from '../contract'
import { HealthBadge } from './Dashboard'
import { parseMetrics, useSession, type Sample } from './data'
import { Empty, failure, Notice, number, Panel, Provenance, stamp, Status, tr } from './shared'

const prefix = 'computehub_lifecycle_'
const trends = [
  { key: prefix + 'pending_deliveries', en: 'Pending deliveries', ru: 'Ожидающие доставки', color: 'var(--cpu)' },
  { key: prefix + 'blocked_deliveries', en: 'Blocked deliveries', ru: 'Заблокированные доставки', color: 'var(--disk)' },
  { key: prefix + 'expired_worker_leases', en: 'Expired leases', ru: 'Истекшие аренды', color: 'var(--ram)' },
]
export default function Monitoring({ locale, health, samples, refresh }: { locale: Locale; health: { live?: ApiReply; ready?: ApiReply; metrics?: ApiReply }; samples: Sample[]; refresh: () => void }) {
  const t = tr(locale)
  const { adapter } = useSession()
  const source = <Provenance source={adapter.source} t={t} />
  const parsed = parseMetrics(health.metrics?.body)
  const snapshot = parsed.computehub_metrics_snapshot_available
  const rows = [
    ...trends.map(({ key, en, ru }) => ({ key, label: t(en, ru) })),
    { key: prefix + 'oldest_due_seconds', label: t('Oldest due delivery · s', 'Старейшая ожидающая доставка · с') },
    { key: prefix + 'worker_registrations{state="recent"}', label: t('Recent worker registrations', 'Активные обработчики задач') },
    { key: prefix + 'worker_registrations{state="stale"}', label: t('Stale worker registrations', 'Обработчики без недавнего отклика') },
  ]
  const categorical = Object.entries(parsed).filter(([key]) => key.startsWith(prefix + 'queue_jobs{') || key.startsWith(prefix + 'worker_state{'))
  const chart = samples.map(sample => ({ time: stamp(sample.at, locale), ...Object.fromEntries(trends.map(({ key }) => [key, sample.values[key] ?? null])) }))
  return <>
    <Panel title={t('Service health', 'Состояние сервисов')} side={<div className="inline">{source}<button className="button secondary small" onClick={refresh}><RefreshCw size={14} />{t('Refresh', 'Обновить')}</button></div>}
      description={t('Independent HTTP and PostgreSQL checks.', 'Независимые проверки HTTP и PostgreSQL.')}>
      <div className="health-row"><Activity size={17} /><div><strong>{t('HTTP liveness', 'Проверка работоспособности HTTP')}</strong><small>/health/live</small></div><HealthBadge reply={health.live} check="live" locale={locale} /></div>
      <div className="health-row"><Database size={17} /><div><strong>{t('PostgreSQL readiness', 'Проверка готовности PostgreSQL')}</strong><small>/health/ready</small></div><HealthBadge reply={health.ready} check="ready" locale={locale} /></div>
    </Panel>
    <Panel title={t('Prometheus snapshot', 'Снимок Prometheus')} side={source} description={t('Protected lifecycle diagnostics · GET /metrics', 'Защищённая диагностика жизненного цикла · GET /metrics')}>
      <div className="detail-content"><div className="inline"><Status state={health.metrics?.transport ? 'unavailable' : snapshot === 1 ? 'ready' : snapshot === 0 ? 'degraded' : 'unknown'} locale={locale} />
      {health.metrics && <code>{health.metrics.transport ? failure(health.metrics, t) : 'HTTP ' + health.metrics.status}</code>}</div></div>
      {health.metrics && !health.metrics.transport && typeof health.metrics.body !== 'string' && <Notice>{failure(health.metrics, t)}</Notice>}
      <div className="table-scroll"><table className="data-table"><thead><tr><th>{t('Series', 'Метрика')}</th><th>{t('Latest', 'Значение')}</th></tr></thead><tbody>
        {rows.map(({ key, label }) => <tr key={key}><th>{label}</th><td>{parsed[key] == null ? '—' : number(parsed[key], locale)}</td></tr>)}
        {categorical.map(([key, value]) => <tr key={key}><td><code>{key}</code></td><td>{number(value, locale)}</td></tr>)}
        {categorical.length === 0 && <tr><th>{t('Queue jobs / worker state', 'Задачи / состояние обработчика')}</th><td>—</td></tr>}
      </tbody></table></div>
      {typeof health.metrics?.body === 'string' && <details className="create-form"><summary>{t('Raw Prometheus text', 'Исходный текст Prometheus')}</summary><pre className="raw-metrics">{health.metrics.body}</pre></details>}
    </Panel>
    <Panel title={t('Session trend', 'Динамика сессии')} side={source} description={t('Latest 60 observations. Missing series are gaps. Timestamps use UTC.', 'Последние 60 наблюдений. Пропуски означают отсутствие метрик. Время указано в UTC.')}>
      {chart.length ? <><div className="plot-legend">{trends.map(item => <span key={item.key}><i style={{ background: item.color }} />{t(item.en, item.ru)}</span>)}</div>
        <div className="chart"><ResponsiveContainer width="100%" height={210}><LineChart data={chart}>
          <CartesianGrid vertical={false} stroke="var(--line)" /><XAxis dataKey="time" stroke="var(--muted)" fontSize={11} minTickGap={35} /><YAxis stroke="var(--muted)" allowDecimals={false} fontSize={11} /><Tooltip />
          {trends.map(item => <Line key={item.key} type="linear" dataKey={item.key} name={t(item.en, item.ru)} stroke={item.color} strokeWidth={2} connectNulls={false} isAnimationActive={false} />)}
        </LineChart></ResponsiveContainer></div>
        <details className="create-form"><summary>{t('Sample data', 'Таблица наблюдений')}</summary><div className="table-scroll"><table className="data-table"><thead><tr><th>{t('Time', 'Время')}</th>{trends.map(item => <th key={item.key}>{t(item.en, item.ru)}</th>)}</tr></thead><tbody>
          {samples.map((sample, index) => <tr key={index}><td>{stamp(sample.at, locale)}</td>{trends.map(item => <td key={item.key}>{sample.values[item.key] ?? '—'}</td>)}</tr>)}
        </tbody></table></div></details></> : <Empty>{t('Waiting for the first metrics observation', 'Ожидание первого снимка метрик')}</Empty>}
    </Panel>
  </>
}
