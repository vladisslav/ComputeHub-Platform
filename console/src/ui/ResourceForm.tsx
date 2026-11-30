import * as Dialog from '@radix-ui/react-dialog'
import { ArrowRight, X } from 'lucide-react'
import { useState, type FormEvent } from 'react'
import { UUID, type Locale, type Node } from '../contract'
import type { Commands } from './Commands'
import { usePage, useResource } from './data'
import { requestFromForm, type Endpoint } from './endpoints'
import { API_QUANTITY_MAX, capacityAfter, displayGiB, GIB_FIELD_MAX, resourceQuantities } from './resource-quantities'
import { Notice, tr } from './shared'

type Kind = 'node' | 'reservation' | 'instance'
const endpoints: Record<Kind, Endpoint> = {
  node: { method: 'POST', path: '/v1/nodes', body: 'node' },
  reservation: { method: 'POST', path: '/v1/reservations', body: 'reservation' },
  instance: { method: 'POST', path: '/v1/instances', body: 'instance', lifecycle: true },
}

export function ResourceForm({ kind, locale, initialNode, commands, close }: {
  kind: Kind; locale: Locale; initialNode?: string; commands: Commands; close: () => void
}) {
  const t = tr(locale)
  const standalone = kind === 'reservation'
  const onNode = kind !== 'node'
  const title = kind === 'node' ? t('Add node', 'Добавить узел') : standalone ? t('Reserve resources', 'Зарезервировать ресурсы') : t('Create instance', 'Создать экземпляр')
  const [nodeId, setNode] = useState(initialNode && UUID.test(initialNode) ? initialNode : '')
  const [name, setName] = useState('')
  const [values, setValues] = useState(onNode ? ['2', '4', '32'] : ['16', '32', '512'])
  const [error, setError] = useState('')
  const nodes = usePage<Node>('/v1/nodes', {}, onNode)
  const listedNode = nodes.items.find(item => item.id === nodeId)
  const detail = useResource<Node>('/v1/nodes/' + nodeId, onNode && Boolean(nodeId) && !listedNode)
  const node = listedNode ?? detail.data?.record
  const choices = node && !listedNode ? [node, ...nodes.items] : nodes.items
  const usable = choices.filter(item => item.availability === 'active')
  const quantities = resourceQuantities(values[0], values[1], values[2])
  const remaining = node && quantities ? capacityAfter(node.available, quantities) : undefined
  const shortage = remaining && Object.values(remaining).some(value => value < 0)
  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault()
    const properName = name.trim()
    if (!properName || Array.from(properName).length > 100) {
      setError(t('Enter a name of 1 to 100 characters.', 'Введите имя длиной от 1 до 100 символов.'))
      return
    }
    if (!quantities) {
      setError(t('Use positive whole numbers within the supported range.', 'Укажите положительные целые числа в допустимом диапазоне.'))
      return
    }
    if (onNode && node?.availability !== 'active') {
      setError(t('Choose an active compute node.', 'Выберите включённый вычислительный узел.'))
      return
    }
    const fields = new FormData()
    fields.set('name', properName)
    fields.set('node_id', nodeId)
    for (const [field, value] of Object.entries(quantities)) fields.set(field, String(value))
    const request = requestFromForm(endpoints[kind], fields)
    if (!request) {
      setError(t('Check the name and selected node.', 'Проверьте имя и выбранный узел.'))
      return
    }
    const body = request.body as { id?: string }
    commands.requestWrite({
      title, name: properName, quantities, request, nodeName: node?.name,
      reconciliation: standalone ? '/v1/reservations/' + body.id : kind === 'node' ? '/v1/nodes' : undefined,
    })
    close()
  }

  return <Dialog.Root open onOpenChange={open => { if (!open) close() }}>
    <Dialog.Portal><Dialog.Overlay className="overlay" /><Dialog.Content className="dialog resource-dialog">
      <Dialog.Title>{title}</Dialog.Title>
      <Dialog.Description>{kind === 'node' ? t('Set the total resources this node can allocate.', 'Укажите, сколько ресурсов может выделять этот узел.')
        : standalone ? t('Set aside resources on one node. A standalone reservation does not create an instance.', 'Выделите ресурсы на одном узле. Самостоятельный резерв не создаёт экземпляр.')
          : t('Choose a node and set the resources for the new instance.', 'Выберите узел и укажите ресурсы для нового экземпляра.')}</Dialog.Description>
      <Dialog.Close className="icon-button dialog-close" aria-label={t('Close', 'Закрыть')}><X size={18} /></Dialog.Close>
      <form aria-label={title} onSubmit={submit} noValidate>
        <div className="form-grid">
          <label>{kind === 'node' ? t('Compute node name', 'Имя вычислительного узла') : standalone ? t('Reservation name', 'Имя резерва') : t('Instance name', 'Имя экземпляра')}
            <input name="name" required value={name} onChange={event => setName(event.target.value)} /></label>
          {onNode && <label>{t('Compute node', 'Вычислительный узел')}<select name="node_id" value={nodeId} onChange={event => setNode(event.target.value)} required>
            <option value="">{nodes.isPending ? t('Loading nodes…', 'Загрузка узлов…') : t('Choose an active node', 'Выберите включённый узел')}</option>
            {node?.availability === 'disabled' && <option value={node.id} disabled>{node.name} ({t('disabled', 'отключён')})</option>}
            {usable.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
          </select></label>}
          {[
            ['vcpu', t('CPU (vCPU)', 'Процессоры (vCPU)'), API_QUANTITY_MAX],
            ['memory_gib', t('Memory (GiB)', 'Оперативная память (ГиБ)'), GIB_FIELD_MAX],
            ['disk_gib', t('Disk (GiB)', 'Диск (ГиБ)'), GIB_FIELD_MAX],
          ].map(([field, label, maximum], index) => <label key={field}>{label}
            <input name={String(field)} type="number" min={1} max={maximum} step={1} required value={values[index]}
              onChange={event => setValues(previous => previous.map((value, position) => index === position ? event.target.value : value))} />
          </label>)}
        </div>
        {onNode && nodes.hasNextPage && <button type="button" className="button secondary small" disabled={nodes.isFetching} onClick={() => void nodes.fetchNextPage()}>{t('Load more nodes', 'Загрузить ещё узлы')}</button>}
        {onNode && node && <div className="detail-content resource-forecast">
          <p><strong>{t('Available now', 'Доступно сейчас')}</strong> {displayGiB(node.available, locale)}</p>
          {remaining && <p><strong>{shortage ? t('Estimated balance after allocation', 'Расчётный остаток после выделения') : t('Estimated remaining', 'Предполагаемый остаток')}</strong> {displayGiB(remaining, locale)}</p>}
          {shortage && <Notice>{t('The request exceeds the currently available resources. The system checks again when you confirm.', 'Запрошено больше ресурсов, чем сейчас доступно. При подтверждении система ещё раз проверит остаток.')}</Notice>}
        </div>}
        {!commands.allowed && <Notice>{t('Changes are unavailable. Close this form and check the workspace status.', 'Изменения недоступны. Закройте форму и проверьте состояние рабочей области.')}</Notice>}
        {error && <div role="alert"><Notice>{error}</Notice></div>}
        <div className="dialog-actions"><Dialog.Close className="button secondary">{t('Cancel', 'Отмена')}</Dialog.Close>
          <button type="submit" className="button primary" disabled={!commands.allowed}>{t('Review action', 'Проверить и продолжить')}<ArrowRight size={14} /></button></div>
      </form>
    </Dialog.Content></Dialog.Portal>
  </Dialog.Root>
}
export default ResourceForm
