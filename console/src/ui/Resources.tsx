import { ArrowRight, ChevronDown, Plus, RefreshCw } from 'lucide-react'
import { useEffect, useState } from 'react'
import { type Action, type Instance, type Locale, type Node, type Reservation } from '../contract'
import { CopyId, Empty, failure, Notice, number, Panel, Provenance, resources, stateLabel, Status, tr } from './shared'
import { usePage, useResource, useSession } from './data'
import { CapacityGrid } from './Dashboard'
import type { Commands } from './Commands'
import { displayGiB, quantity, resourceUnit } from './resource-quantities'
import { acceptedOperation } from './operation-watch'

type Paged = {
  reply?: Parameters<typeof failure>[0]
  isFetching: boolean
  hasNextPage: boolean
  refetch: () => unknown
  fetchNextPage: () => unknown
}

function PageControls({ page, locale, loaded }: { page: Paged; locale: Locale; loaded: number }) {
  const t = tr(locale)
  return <><div className="panel-foot"><span>{loaded} {t('loaded', 'загружено')}</span><div className="inline">
    <button className="button secondary small" disabled={page.isFetching} onClick={() => void page.refetch()}><RefreshCw size={13} />{t('Refresh', 'Обновить')}</button>
    {page.hasNextPage && <button className="button secondary small" disabled={page.isFetching} onClick={() => void page.fetchNextPage()}>{t('Load more', 'Загрузить ещё')}<ChevronDown size={13} /></button>}</div></div>
    {page.reply && page.reply.status !== 200 && <Notice>{failure(page.reply, t)}</Notice>}</>
}

function TechnicalId({ id, locale, values }: { id: string; locale: Locale; values?: unknown }) {
  const t = tr(locale)
  return <details className="resource-technical"><summary>{t('Technical details', 'Технические подробности')}</summary><CopyId id={id} t={t} />{values != null && <pre>{JSON.stringify(values, null, 2)}</pre>}</details>
}

export function Nodes({ locale, selected, select, commands }: { locale: Locale; selected: string; select: (id: string) => void; commands: Commands }) {
  const t = tr(locale)
  const { adapter } = useSession()
  const page = usePage<Node>('/v1/nodes')
  const detail = useResource<Node>('/v1/nodes/' + selected, !!selected)
  const node = detail.data?.record
  const source = <Provenance source={adapter.source} t={t} />
  return <>
    <Panel title={t('Registered nodes', 'Вычислительные узлы')} side={source}>
      <div className="panel-foot"><a className="button primary" aria-disabled={!commands.allowed} onClick={event => { if (!commands.allowed) event.preventDefault() }} href="#nodes/new"><Plus size={15} />{t('Add node', 'Добавить узел')}</a></div>
      {page.items.length ? <CapacityGrid nodes={page.items} locale={locale} compact open={row => select(row.id)} /> : <Empty>{page.isPending ? t('Loading…', 'Загрузка…') : t('No nodes found', 'Нет вычислительных узлов')}</Empty>}
      <PageControls page={page} loaded={page.items.length} locale={locale} />
    </Panel>
    {selected && <Panel title={node?.name ?? t('Node details', 'Сведения об узле')} side={source}>
      <div className="detail-content">
        {detail.data && !node && <Notice>{failure(detail.data.reply, t)}</Notice>}
        {node && <>
          <div className="detail-summary"><Status state={node.availability} locale={locale} /><span>{t('Registered', 'Зарегистрирован')} <time dateTime={node.created_at}>{new Date(node.created_at).toLocaleDateString(locale)}</time></span></div>
          <div className="inline action-set">
            {node.availability === 'active' && <a className="button primary small" aria-disabled={!commands.allowed} onClick={event => { if (!commands.allowed) event.preventDefault() }} href={'#reservations/new/' + node.id}>{t('Reserve resources', 'Зарезервировать ресурсы')}</a>}
            <a className="button secondary small" href={'#reservations/node/' + node.id}>{t('View reservations', 'Посмотреть резервы')}</a>
            <button className="button secondary small" disabled={!commands.allowed} onClick={() => {
              const availability = node.availability === 'active' ? 'disabled' : 'active'
              commands.requestWrite({
                title: availability === 'disabled' ? t('Disable node', 'Отключить узел') : t('Enable node', 'Включить узел'), name: node.name,
                request: { method: 'PATCH', path: '/v1/nodes/' + node.id, body: { availability } }, reconciliation: '/v1/nodes/' + node.id,
              })
            }}>{node.availability === 'active' ? t('Disable node', 'Отключить узел') : t('Enable node', 'Включить узел')}</button>
          </div>
          <div className="table-scroll"><table className="data-table"><thead><tr><th>{t('Resource', 'Ресурс')}</th><th>{t('Total', 'Всего')}</th><th>{t('Allocated', 'Выделено')}</th><th>{t('Available', 'Доступно')}</th></tr></thead>
            <tbody>{resources.map(({ id, label }) => <tr key={id}>
              <th>{label} · {resourceUnit(id, locale)}</th>
              {(['total', 'allocated', 'available'] as const).map(group => <td key={group}>{quantity(node[group][id], id, locale)}</td>)}
            </tr>)}</tbody></table></div>
          <TechnicalId id={node.id} locale={locale} values={{ total: node.total, allocated: node.allocated, available: node.available }} />
        </>}
      </div>
    </Panel>}
  </>
}

function NodeFilter({ value, select, locale }: { value: string; select: (id: string) => void; locale: Locale }) {
  const t = tr(locale)
  const page = usePage<Node>('/v1/nodes')
  const selected = page.items.find(row => row.id === value)
  const detail = useResource<Node>('/v1/nodes/' + value, !!value && !selected)
  return <div className="inline"><label>{t('Compute node', 'Вычислительный узел')}
    <select value={value} onChange={event => select(event.target.value)}>
      <option value="">{t('All nodes', 'Все узлы')}</option>
      {value && !selected && <option value={value}>{detail.data?.record?.name ?? t('Selected node', 'Выбранный узел')}</option>}
      {page.items.map(row => <option key={row.id} value={row.id}>{row.name}</option>)}
    </select></label>
    {page.hasNextPage && <button className="button secondary small" disabled={page.isFetching} onClick={() => void page.fetchNextPage()}>{t('Load more nodes', 'Загрузить ещё узлы')}</button>}
  </div>
}

export function Reservations({ locale, commands, initialNode, initialReservation }: {
  locale: Locale; commands: Commands; initialNode?: string; initialReservation?: string
}) {
  const t = tr(locale)
  const { adapter } = useSession()
  const [node, setNode] = useState(initialNode ?? '')
  const [selection, setSelection] = useState(initialReservation ?? '')
  const [filter, setFilter] = useState('')
  useEffect(() => setSelection(initialReservation ?? ''), [initialReservation])
  useEffect(() => setNode(initialNode ?? ''), [initialNode])
  const nodes = usePage<Node>('/v1/nodes')
  const page = usePage<Reservation>('/v1/reservations', node ? { node_id: node } : {})
  const detail = useResource<Reservation>('/v1/reservations/' + selection, Boolean(selection))
  const item = detail.data?.record
  const itemNode = useResource<Node>('/v1/nodes/' + item?.node_id, Boolean(item))
  const visible = page.items.filter(row => !filter || row.state === filter)
  const release = (row: Reservation) => commands.requestWrite({
    title: t('Release reservation', 'Освободить резерв'), name: row.name, quantities: row.resources,
    request: { method: 'DELETE', path: '/v1/reservations/' + row.id }, reconciliation: '/v1/reservations/' + row.id,
  })
  return <>
    <Panel title={t('Standalone reservations', 'Самостоятельные резервы')} side={<Provenance source={adapter.source} t={t} />}
      description={t('A standalone reservation holds resources without creating an instance. Instances allocate their own resources at creation.', 'Самостоятельный резерв выделяет ресурсы без создания экземпляра. При создании экземпляра система выделяет отдельные ресурсы.')}>
      <div className="panel-foot">
        <a className="button primary" aria-disabled={!commands.allowed} onClick={event => { if (!commands.allowed) event.preventDefault() }} href={'#reservations/new' + (node ? '/' + node : '')}><Plus size={15} />{t('Reserve resources', 'Зарезервировать ресурсы')}</a>
      </div>
      <div className="loaded-filter form-grid">
        <NodeFilter value={node} select={id => { setNode(id); setSelection('') }} locale={locale} />
        <label>{t('Reservation status', 'Состояние резерва')}<select value={filter} onChange={event => setFilter(event.target.value)}>
          <option value="">{t('Active and released', 'Активные и освобождённые')}</option>
          <option value="reserved">{t('Active only', 'Только активные')}</option>
          <option value="released">{t('Released history', 'История освобождённых')}</option>
        </select></label>
      </div>
      {visible.length ? <div className="table-scroll"><table className="data-table"><thead><tr><th>{t('Reservation', 'Резерв')}</th><th>{t('Compute node', 'Вычислительный узел')}</th><th>{t('State', 'Состояние')}</th><th>{t('Resources', 'Ресурсы')}</th><th>{t('Actions', 'Действия')}</th></tr></thead><tbody>{visible.map(row => <tr key={row.id} className={selection === row.id ? 'selected-row' : ''}>
        <td><button className="text-button" onClick={() => setSelection(row.id)}>{row.name}<ArrowRight size={13} /></button></td>
        <td>{nodes.items.find(candidate => candidate.id === row.node_id)?.name ?? t('Open reservation for node', 'Узел в сведениях о резерве')}</td>
        <td><Status state={row.state} locale={locale} /></td><td>{displayGiB(row.resources, locale)}</td>
        <td>{row.state === 'reserved' && <button className="button secondary small" disabled={!commands.allowed} onClick={() => release(row)}>{t('Release reservation', 'Освободить резерв')}</button>}</td>
      </tr>)}</tbody></table></div> : <Empty>{page.isPending ? t('Loading…', 'Загрузка…') : t('No reservations match the current view', 'В выбранном списке нет резервов')}</Empty>}
      <PageControls page={page} locale={locale} loaded={page.items.length} />
    </Panel>
    {selection && <Panel title={item?.name ?? t('Reservation details', 'Сведения о резерве')}>
      <div className="detail-content">{detail.data && !item && <Notice>{failure(detail.data.reply, t)}</Notice>}
        {item && <><div className="detail-summary"><Status state={item.state} locale={locale} /><span>{displayGiB(item.resources, locale)}</span>
          {itemNode.data?.record && <a className="text-button" href={'#nodes/' + item.node_id}>{itemNode.data.record.name}</a>}</div>
          {itemNode.data?.record && <p>{t('Available on node:', 'Доступно на узле:')} {displayGiB(itemNode.data.record.available, locale)}</p>}
          <p>{t('Created:', 'Создан:')} {new Date(item.created_at).toLocaleString(locale)}</p>
          {item.released_at && <p>{t('Released:', 'Освобождён:')} {new Date(item.released_at).toLocaleString(locale)}</p>}
          <TechnicalId id={item.id} locale={locale} values={item.resources} /></>}
      </div>
    </Panel>}
  </>
}

function InstanceActions({ instance, commands, locale }: { instance: Instance; commands: Commands; locale: Locale }) {
  const t = tr(locale)
  const names = {
    start: [t('Start', 'Запустить'), t('Start instance', 'Запустить экземпляр')],
    stop: [t('Stop', 'Остановить'), t('Stop instance', 'Остановить экземпляр')],
    reboot: [t('Reboot', 'Перезагрузить'), t('Reboot instance', 'Перезагрузить экземпляр')],
    delete: [t('Delete', 'Удалить'), t('Delete instance', 'Удалить экземпляр')],
  }
  const valid: Array<Exclude<Action, 'provision'>> = instance.state === 'running' ? ['stop', 'reboot', 'delete']
    : instance.state === 'stopped' ? ['start', 'delete'] : instance.state === 'error' ? ['delete'] : []
  return <div className="inline action-set">{valid.map(action => <button className="button secondary small" key={action} disabled={!commands.allowed}
    onClick={() => {
      const path = '/v1/instances/' + instance.id
      const request = action === 'delete' ? { path, method: 'DELETE' as const, key: crypto.randomUUID() }
        : { path: path + '/actions', method: 'POST' as const, body: { action }, key: crypto.randomUUID() }
      commands.requestWrite({ request, title: names[action][1], name: instance.name, quantities: instance.resources, reconciliation: path })
    }}>{names[action][0]}</button>)}</div>
}

export function Instances({ locale, commands, openInspector, initialInstance }: {
  locale: Locale; commands: Commands; openInspector: () => void; initialInstance?: string
}) {
  const t = tr(locale)
  const { adapter, history, select, traces, recheck } = useSession()
  const [node, setNode] = useState('')
  const [filter, setFilter] = useState('')
  const [selection, setSelection] = useState(initialInstance ?? '')
  useEffect(() => setSelection(initialInstance ?? ''), [initialInstance])
  const page = usePage<Instance>('/v1/instances', node ? { node_id: node } : {})
  const detail = useResource<Instance>('/v1/instances/' + selection, !!selection)
  const instance = detail.data?.record
  const detailNode = useResource<Node>('/v1/nodes/' + instance?.node_id, Boolean(instance))
  const operationIds = Object.keys(history).filter(id => history[id].at(-1)?.instance_id === selection)
  for (const { reply } of traces) {
    const ack = acceptedOperation(reply)
    if (ack?.instance_id === selection && !operationIds.includes(ack.operation_id)) operationIds.unshift(ack.operation_id)
  }
  const visible = page.items.filter(row => !filter || row.state === filter)
  return <>
    <Panel title={t('Managed instances', 'Управляемые экземпляры')} side={<Provenance source={adapter.source} t={t} />}>
      <div className="panel-foot"><a className="button primary" aria-disabled={!commands.allowed} onClick={event => { if (!commands.allowed) event.preventDefault() }} href="#instances/new"><Plus size={15} />{t('Create instance', 'Создать экземпляр')}</a></div>
      <div className="loaded-filter form-grid">
        <NodeFilter value={node} select={setNode} locale={locale} />
        <label>{t('Instance status', 'Состояние экземпляра')}<select value={filter} onChange={event => setFilter(event.target.value)}>
          <option value="">{t('All states', 'Все состояния')}</option>
          {[...new Set(page.items.map(row => row.state))].sort().map(state => <option key={state} value={state}>{stateLabel(state, locale)}</option>)}
        </select></label>
      </div>
      {visible.length ? <div className="table-scroll"><table className="data-table"><thead><tr>
        <th>{t('Instance', 'Экземпляр')}</th><th>{t('State', 'Состояние')}</th><th>{t('Resources', 'Ресурсы')}</th><th>{t('Actions', 'Действия')}</th>
      </tr></thead><tbody>{visible.map(row => <tr key={row.id} className={selection === row.id ? 'selected-row' : ''}>
        <td><button className="text-button" onClick={() => setSelection(row.id)}>{row.name}<ArrowRight size={13} /></button></td>
        <td><Status state={row.state} locale={locale} /></td><td>{displayGiB(row.resources, locale)}</td>
        <td><InstanceActions instance={row} commands={commands} locale={locale} /></td>
      </tr>)}</tbody></table></div> : <Empty>{page.isPending ? t('Loading…', 'Загрузка…') : t('No instances match the current view', 'В выбранном списке нет экземпляров')}</Empty>}
      <PageControls page={page} locale={locale} loaded={page.items.length} />
    </Panel>
    {selection && <Panel title={instance?.name ?? t('Instance details', 'Сведения об экземпляре')}>
      <div className="detail-content">
        {detail.data && !instance && <Notice>{failure(detail.data.reply, t)}</Notice>}
        {instance && <><div className="detail-summary"><Status state={instance.state} locale={locale} /><span>{displayGiB(instance.resources, locale)}</span>
          {detailNode.data?.record && <a className="text-button" href={'#nodes/' + instance.node_id}>{detailNode.data.record.name}</a>}</div>
          <TechnicalId id={instance.id} locale={locale} values={instance.resources} /></>}
        {operationIds.map(id => <button key={id} className="operation-link" onClick={() => { select(id); if (!history[id]?.length) recheck(id); openInspector() }}>
          <span>{t('Operation details', 'Подробности операции')}</span>
          <Status state={history[id]?.at(-1)?.status ?? 'pending'} locale={locale} /><ArrowRight size={14} /></button>)}
      </div>
    </Panel>}
  </>
}
