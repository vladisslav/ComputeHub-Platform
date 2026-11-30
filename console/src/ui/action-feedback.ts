import { errorCode, type Action, type ApiReply, type ApiRequest, type Operation } from '../contract'
import type { Translate } from './shared'

const actions = {
  provision: ['Create instance', 'Создать экземпляр', 'Creating instance', 'Экземпляр создаётся', 'Instance created', 'Экземпляр создан'],
  start: ['Start instance', 'Запустить экземпляр', 'Starting instance', 'Экземпляр запускается', 'Instance started', 'Экземпляр запущен'],
  stop: ['Stop instance', 'Остановить экземпляр', 'Stopping instance', 'Экземпляр останавливается', 'Instance stopped', 'Экземпляр остановлен'],
  reboot: ['Restart instance', 'Перезапустить экземпляр', 'Restarting instance', 'Экземпляр перезапускается', 'Instance restarted', 'Экземпляр перезапущен'],
  delete: ['Delete instance', 'Удалить экземпляр', 'Deleting instance', 'Экземпляр удаляется', 'Instance deleted and resources released', 'Экземпляр удалён, ресурсы освобождены'],
} as const

export function operationLabel(action: Action, t: Translate) {
  return t(actions[action][0], actions[action][1])
}

export function operationMessage(action: Action, operation: Operation | undefined, expired: boolean, t: Translate) {
  const labels = actions[action]
  if (operation?.status === 'succeeded') return t(labels[4], labels[5])
  if (operation?.status === 'failed') return t('The operation failed. Open its details for the last reported result.', 'Операция завершилась ошибкой. Откройте подробности, чтобы увидеть последний результат.')
  if (expired) {
    const last = operation?.status === 'running' ? t(labels[2], labels[3]) : operation?.status === 'pending' ? t('Request queued', 'Запрос ожидает выполнения') : undefined
    return (last ? t('Last observed: ', 'Последнее состояние: ') + last + '. ' : '') + t('The result is still unknown. Check again.', 'Результат пока неизвестен. Проверьте снова.')
  }
  if (operation?.status === 'running') return t(labels[2], labels[3])
  if (operation?.status === 'pending') return t('The request is queued', 'Запрос ожидает выполнения')
  return action === 'provision' ? t('Instance creation request accepted', 'Запрос на создание экземпляра принят') : t('Request accepted', 'Запрос принят')
}

export function actionFromRequest(request: ApiRequest): Action {
  if (request.method === 'DELETE') return 'delete'
  if (request.body && typeof request.body === 'object' && 'action' in request.body) {
    const action = request.body.action
    if (action === 'start' || action === 'stop' || action === 'reboot') return action
  }
  return 'provision'
}

export function writeMessage(request: ApiRequest, reply: ApiReply, t: Translate) {
  if (reply.transport === 'uncertain') return t('The result is still unknown. Check the resource or replay the original request.', 'Результат операции пока неизвестен. Проверьте ресурс или повторите исходный запрос.')
  const code = errorCode(reply.body)
  if (code === 'insufficient_capacity') return t('Not enough resources on this node. Adjust the request or choose another node.', 'На узле недостаточно доступных ресурсов. Уменьшите объём или выберите другой узел.')
  if (reply.status === 503 || code === 'db_busy') return t('The service is temporarily busy. Try again after a short wait.', 'Система временно перегружена. Повторите попытку чуть позже.')
  if (code === 'node_disabled') return t('This node is disabled. Choose an active node.', 'Этот узел отключён. Выберите активный узел.')
  if (reply.status === 409) return t('This change conflicts with the current state. Refresh and review the resource.', 'Изменение конфликтует с текущим состоянием. Обновите данные и проверьте ресурс.')
  if (reply.status === 401 || reply.status === 403) return t('You do not have permission for this action.', 'Нет доступа для выполнения этого действия.')
  if (reply.transport || reply.status < 200 || reply.status >= 300) return t('The service could not complete this request. Review the details.', 'Сервис не смог выполнить запрос. Проверьте подробности.')
  if (reply.status === 202) return t('The service did not return a verifiable operation reference.', 'Сервис не вернул проверяемую ссылку на операцию.')
  if (request.path === '/v1/nodes' && reply.status === 201) return t('Node registered', 'Узел успешно зарегистрирован')
  if (request.path === '/v1/reservations' && reply.status === 201) return t('Resources reserved', 'Ресурсы зарезервированы')
  if (request.path.startsWith('/v1/reservations/') && reply.status === 204) return t('Reservation released', 'Резерв освобождён')
  if (request.method === 'PATCH' && request.body && typeof request.body === 'object' && 'availability' in request.body) return request.body.availability === 'active' ? t('Node enabled', 'Узел включён') : t('Node disabled', 'Узел отключён')
  return t('Change confirmed', 'Изменение подтверждено')
}
