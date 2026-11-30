import { Activity, ArrowDownRight, ArrowRight, Binary, Box, Database, Layers3, PackageCheck, Plus, RefreshCw, Server, Workflow } from 'lucide-react'
import type { ApiReply, Instance, Locale, Node, Reservation } from '../contract'
import { quantity, resourceUnit } from './resource-quantities'
import { operationLabel } from './action-feedback'
import { usePage, useSession } from './data'
import { Empty, failure, Notice, number, Panel, Provenance, Rail, resources, stamp, Status, totals, tr } from './shared'

export function HealthBadge({ reply, check, locale }: { reply?: ApiReply; check: 'live' | 'ready'; locale: Locale }) {
  const state = !reply ? 'unknown' : reply.transport ? 'unavailable' : reply.status === 200 ? check === 'live' ? 'healthy' : 'ready' : reply.status === 503 ? 'degraded' : 'unavailable'
  const t = tr(locale)
  return <div className="health-value"><Status state={state} locale={locale} /><small>{reply ? reply.transport ? failure(reply, t) : `HTTP ${reply.status} · ${number(reply.elapsedMs, locale)} ms` : t('Awaiting observation', 'Ожидание ответа')}</small></div>
}

export function CapacityGrid({ nodes, locale, compact = false, open }: { nodes: Node[]; locale: Locale; compact?: boolean; open?: (node: Node) => void }) {
  const t = tr(locale)
  return <div className="table-scroll"><table className={'capacity-table ' + (compact ? 'compact' : '')}>
    <thead><tr><th>{t('Node / availability', 'Узел / доступность')}</th>{resources.map(({ id, label, icon: Icon }) =>
      <th key={id}><Icon size={14} />{label}<small>{resourceUnit(id, locale)}</small></th>)}</tr></thead>
    <tbody>{nodes.map(node => <tr key={node.id}>
      <td><div className="node-cell"><span className="node-icon"><Server size={17} /></span><div>
        {open ? <button className="text-button node-link" onClick={() => open(node)}>{node.name}</button> : <strong>{node.name}</strong>}
        <Status state={node.availability} locale={locale} />
      </div></div></td>
      {resources.map(({ id, label, tone }) => <td key={id}>
        <div className="capacity-values"><b>{quantity(node.allocated[id], id, locale)}</b><span> / {quantity(node.total[id], id, locale)}</span></div>
        <Rail used={node.allocated[id]} max={node.total[id]} label={`${node.name} ${label} ${resourceUnit(id, locale)}`} tone={tone} />
        <div className="capacity-remaining">{quantity(node.available[id], id, locale)} {t('free', 'свободно')}</div>
      </td>)}
    </tr>)}</tbody>
  </table></div>
}

export default function Dashboard({ enabled, locale, health, navigate, node, refreshHealth, canWrite }: {
  enabled: boolean; locale: Locale; health: { live?: ApiReply; ready?: ApiReply }; navigate: (screen: string) => void
  node: (id: string) => void; refreshHealth: () => void; canWrite: boolean
}) {
  const t = tr(locale)
  const { adapter, known, select, history, acknowledged } = useSession()
  const limit = adapter.source === 'simulation' ? 100 : 20
  const page = usePage<Node>('/v1/nodes', {}, enabled, limit)
  const instances = usePage<Instance>('/v1/instances', {}, enabled, limit)
  const reserves = usePage<Reservation>('/v1/reservations', {}, enabled, limit)
  const pages = [page, instances, reserves]
  const complete = pages.every(item => item.reply?.status === 200 && !item.reply.transport && !item.hasNextPage)
  const total = totals(page.items, 'total')
  const allocated = totals(page.items, 'allocated')
  const active = page.items.filter(item => item.availability === 'active').length
  const free = totals(page.items, 'available')
  const source = <Provenance source={adapter.source} t={t} />
  return <>
    <div className="workspace-head">
      <div><div className="overline"><span />{t('INFRASTRUCTURE / OVERVIEW', 'ИНФРАСТРУКТУРА / ОБЗОР')}</div>
        <h1>{t('Fleet overview', 'Обзор инфраструктуры')}</h1>
        <p>{t('Track allocated capacity, node availability, and asynchronous operations.', 'Следите за распределением ресурсов, доступностью узлов и асинхронными операциями.')}</p></div>
      <div className="heading-actions"><button className="button secondary" disabled={!enabled} onClick={() => { pages.forEach(item => { void item.refetch() }); refreshHealth() }}><RefreshCw size={15} />{t('Refresh', 'Обновить')}</button>
        </div>
    </div>
    <section className="management-launcher" aria-label={t('Quick actions', 'Быстрые действия')}>
      <div><h2>{t('Quick actions', 'Быстрые действия')}</h2><p>{t('Configure your infrastructure and allocate resources.', 'Настройте инфраструктуру и распределите ресурсы.')}</p></div>
      <div className="management-action-buttons">
        <button className="button primary" disabled={!canWrite} onClick={() => navigate('nodes/new')}><Plus size={16} />{t('Add node', 'Добавить узел')}</button>
        <button className="button secondary" disabled={!canWrite} onClick={() => navigate('reservations/new')}><PackageCheck size={16} />{t('Reserve resources', 'Зарезервировать ресурсы')}</button>
        <button className="button secondary" disabled={!canWrite} onClick={() => navigate('instances/new')}><Box size={16} />{t('Create instance', 'Создать экземпляр')}</button>
      </div>
    </section>
    <dl className="inventory-summary" aria-label={t('Inventory counts', 'Количество ресурсов')}>
      <div><dt>{t('Nodes', 'Вычислительные узлы')}</dt><dd>{page.reply?.status === 200 ? page.items.length : '—'}</dd></div>
      <div><dt>{t('Instances', 'Экземпляры')}</dt><dd>{instances.reply?.status === 200 ? instances.items.filter(item => item.state !== 'released').length : '—'}</dd></div>
      <div><dt>{t('Active reservations', 'Активные резервы')}</dt><dd>{reserves.reply?.status === 200 ? reserves.items.filter(item => item.state === 'reserved').length : '—'}</dd></div>
    </dl>
    {!complete && <p className="management-scope">{t('Counts and allocations cover loaded records only. Open an inventory screen to load more.', 'Количество и выделенные ресурсы рассчитаны только по загруженным записям. Остальные записи можно загрузить в соответствующем разделе.')}</p>}
    <div className="snapshot-strip">
      <span>{source}<span className="tiny-divider" /><span>{page.dataUpdatedAt && page.reply?.status === 200 ? t('Observed at ', 'Наблюдение в ') + stamp(page.dataUpdatedAt, locale) + ' UTC' : t('Awaiting a capacity snapshot', 'Ожидание снимка ресурсов')}</span></span>
      <span><Layers3 size={14} />{page.items.length ? `${active}/${page.items.length} ` + t('loaded nodes active', 'загруженных узлов активны') : t('Loaded node scope', 'Область загруженных узлов')}</span>
    </div>
    {page.reply && page.reply.status !== 200 && <Notice>{failure(page.reply, t)}</Notice>}
    <div className="stat-grid">
      {resources.map(({ id, label, tone, icon: Icon }) => <div key={id} className={'resource-card ' + tone}>
        <div className="stat-label"><span className="resource-icon"><Icon size={17} /></span>{label}<span className="mono unit">{resourceUnit(id, locale)}</span></div>
        <div className="stat-number">{page.items.length ? quantity(allocated[id], id, locale) : '—'}<span> / {page.items.length ? quantity(total[id], id, locale) : '—'}</span></div>
        <Rail tone={tone} used={allocated[id]} max={total[id]} label={t('Allocated resources for loaded nodes: ', 'Выделенные ресурсы загруженных узлов: ') + label} />
        <div className="stat-foot"><span><ArrowDownRight size={13} />{page.items.length ? quantity(free[id], id, locale) : '—'} {t('available', 'доступно')}</span><strong>{total[id] ? `${Math.round(100 * allocated[id] / total[id])}%` : '—'}</strong></div>
      </div>)}
    </div>
    <Panel title={t('Resource allocation by node', 'Распределение ресурсов по узлам')} side={source} description={t('Allocated resources are assigned capacity. The available balance appears below each bar.', 'Шкалы показывают выделенные ресурсы, подписи под ними — доступный остаток.')}>
      {page.items.length ? <CapacityGrid nodes={page.items} locale={locale} compact open={item => node(item.id)} /> : <Empty>{page.isPending ? t('Loading nodes…', 'Загрузка узлов…') : t('No nodes observed', 'Нет наблюдаемых узлов')}</Empty>}
      {page.items.length > 0 && <details className="technical-details operations-lookup"><summary>{t('Exact API quantities', 'Точные значения API')}</summary>
        <pre>{JSON.stringify({ total, allocated, available: free }, null, 2)}</pre></details>}
      <div className="panel-foot"><span><i />{page.items.length} {t('loaded', 'загружено')}{page.hasNextPage && ' · ' + t('more available', 'есть ещё')}</span>
        <button className="text-button" onClick={() => navigate('nodes')}>{t('Inspect nodes', 'Открыть узлы')}<ArrowRight size={14} /></button></div>
    </Panel>
    <div className="below-grid">
      <Panel title={t('Service health', 'Состояние сервисов')} side={source}>
        <div className="health-row"><Activity size={17} /><div><strong>{t('HTTP liveness', 'Проверка работоспособности HTTP')}</strong><small>/health/live</small></div><HealthBadge reply={health.live} check="live" locale={locale} /></div>
        <div className="health-row"><Database size={17} /><div><strong>{t('PostgreSQL readiness', 'Проверка готовности PostgreSQL')}</strong><small>/health/ready</small></div><HealthBadge reply={health.ready} check="ready" locale={locale} /></div>
        <div className="panel-foot"><button className="text-button" onClick={() => navigate('monitoring')}>{t('Monitoring', 'Мониторинг')}<ArrowRight size={14} /></button></div>
      </Panel>
      <Panel title={t('Recent operations', 'Недавние операции')} side={source}>
        {known.length ? known.slice(0, 4).map(id => <button className="operation-link" key={id} onClick={() => { select(id); navigate('operations') }}><Workflow size={16} /><span>{acknowledged[id]?.name ?? (history[id]?.at(-1)?.action ? operationLabel(history[id].at(-1)!.action, t) : t('Recorded operation', 'Сохранённая операция'))}</span><Status state={history[id]?.at(-1)?.status ?? 'unknown'} locale={locale} /></button>) :
          <div className="empty operation-empty"><Binary size={22} /><span>{t('No operations observed in this session.', 'В этой сессии ещё нет наблюдаемых операций.')}</span></div>}
        <div className="panel-foot"><button className="text-button" onClick={() => navigate('operations')}>{t('Open operation log', 'Открыть журнал операций')}<ArrowRight size={14} /></button></div>
      </Panel>
    </div>
  </>
}
