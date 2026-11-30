import { displayGiB } from './ui/resource-quantities.ts'
import { errorCode, isAck } from './contract.ts'
import type {
  Acknowledgement, Action, ApiReply, Instance, InstanceState, Localized, Node, Operation,
  Page, Scenario, ScenarioContext, ScenarioStep, ScenarioStepResult,
} from './contract.ts'

type Run = ScenarioStep['run']
const l = (en: string, ru: string): Localized => ({ en, ru })
const result = (pass: boolean, en: string, ru: string): ScenarioStepResult => ({ pass, actual: l(en, ru) })
const step = (title: Localized, explanation: Localized, expected: Localized, run: Run): ScenarioStep =>
  ({ title, explanation, expected, run })

const size = { vcpu: 2, memory_mib: 4096, disk_mib: 32768 }
const describe = (reply: ApiReply): string => [reply.status, errorCode(reply.body)].filter(Boolean).join(' ')
const operationPath = (ack: Acknowledgement): string => '/v1/operations/' + ack.operation_id
const instancePath = (ack: Acknowledgement): string => '/v1/instances/' + ack.instance_id
const nodePath = (node: Node): string => '/v1/nodes/' + node.id
const same = (a: Node['available'], b: Node['available']): boolean =>
  a.vcpu === b.vcpu && a.memory_mib === b.memory_mib && a.disk_mib === b.disk_mib

function advance(context: ScenarioContext, signal?: AbortSignal, ticks = 1): void {
  for (let index = 0; index < ticks; index++) {
    signal?.throwIfAborted()
    context.adapter.tick()
  }
}

function setFault(context: ScenarioContext, fault: Parameters<ScenarioContext['adapter']['setFault']>[0], signal?: AbortSignal): void {
  signal?.throwIfAborted()
  context.adapter.setFault(fault)
}

function nodeFrom(context: ScenarioContext): Node {
  return context.state.node as Node
}

function ackFrom(context: ScenarioContext): Acknowledgement {
  return context.state.ack as Acknowledgement
}

function readNode(title = l('Record starting capacity', 'Зафиксировать исходную ёмкость')): ScenarioStep {
  return step(title,
    l('Read an active fixture node and save its available CPU, memory and disk.', 'Прочитайте данные активного узла и сохраните доступные CPU, память и диск.'),
    l('An active node has spare capacity in each dimension.', 'У активного узла есть свободная ёмкость по каждому ресурсу.'),
    async (context, signal) => {
      const reply = await context.exchange({ method: 'GET', path: '/v1/nodes' }, signal)
      const node = reply.status === 200 && (reply.body as Page<Node>).items.find(item =>
        item.availability === 'active' && item.available.vcpu >= size.vcpu
        && item.available.memory_mib >= size.memory_mib && item.available.disk_mib >= size.disk_mib)
      if (!node) return result(false, 'No eligible node · ' + describe(reply), 'Нет подходящего узла · ' + describe(reply))
      context.state.node = node
      return result(true, node.name + ' · ' + displayGiB(node.available, 'en'), node.name + ' · ' + displayGiB(node.available, 'ru'))
    })
}

function provision(scenario: string, name: string): ScenarioStep {
  return step(l('Submit provision request', 'Отправить запрос создания'),
    l('Request a managed instance with two virtual CPUs, 4 GiB memory and 32 GiB disk.', 'Запросите управляемый экземпляр с двумя vCPU, 4 ГиБ памяти и 32 ГиБ диска.'),
    l('HTTP 202 returns instance and operation UUIDs while provision is pending.', 'HTTP 202 возвращает UUID экземпляра и операции до выполнения создания.'),
    async (context, signal) => {
      const request = {
        method: 'POST', path: '/v1/instances', key: scenario + '-provision',
        body: { node_id: nodeFrom(context).id, name, resources: size },
      } as const
      const reply = await context.exchange(request, signal)
      if (reply.status !== 202 || !isAck(reply.body)) return result(false, describe(reply), describe(reply))
      context.state.ack = reply.body
      context.state.request = request
      const poll = await context.exchange({ method: 'GET', path: operationPath(reply.body) }, signal)
      const status = (poll.body as Operation).status
      return result(poll.status === 200 && status === 'pending',
        '202 · ' + reply.body.operation_id + ' · ' + status, '202 · ' + reply.body.operation_id + ' · ' + status)
    })
}

async function settle(context: ScenarioContext, expected: InstanceState, signal?: AbortSignal): Promise<ScenarioStepResult> {
  const ack = ackFrom(context)
  let operation: Operation | undefined
  for (let tick = 0; tick < 6; tick++) {
    advance(context, signal)
    const poll = await context.exchange({ method: 'GET', path: operationPath(ack) }, signal)
    if (poll.status !== 200) return result(false, describe(poll), describe(poll))
    operation = poll.body as Operation
    if (operation.status === 'succeeded' || operation.status === 'failed') break
  }
  const instanceReply = await context.exchange({ method: 'GET', path: instancePath(ack) }, signal)
  const instance = instanceReply.body as Instance
  const summary = operation?.status + ' → ' + (instance.state ?? describe(instanceReply))
  const releaseConfirmed = expected !== 'released' || Boolean(instance.released_at)
  return result(operation?.status === 'succeeded' && instanceReply.status === 200 && instance.state === expected && releaseConfirmed,
    ack.operation_id + ' · ' + summary, ack.operation_id + ' · ' + summary)
}

function action(actionName: Exclude<Action, 'provision'>, expected: InstanceState, title: Localized): ScenarioStep {
  return step(title,
    l('Submit the lifecycle action, then advance the clock and poll its operation.', 'Отправьте действие жизненного цикла, продвиньте часы и опросите операцию.'),
    l('HTTP 202 is followed by a successful operation and instance state ' + expected + '.', 'После HTTP 202 операция завершается, экземпляр переходит в состояние ' + expected + '.'),
    async (context, signal) => {
      const idPath = instancePath(ackFrom(context))
      const key = 'lifecycle-' + actionName
      const request = actionName === 'delete'
        ? { method: 'DELETE' as const, path: idPath, key }
        : { method: 'POST' as const, path: idPath + '/actions', body: { action: actionName }, key }
      const reply = await context.exchange(request, signal)
      if (reply.status !== 202 || !isAck(reply.body)) return result(false, describe(reply), describe(reply))
      context.state.ack = reply.body
      const settled = await settle(context, expected, signal)
      return result(settled.pass, '202 · ' + settled.actual.en, '202 · ' + settled.actual.ru)
    })
}

function remaining(context: ScenarioContext, signal?: AbortSignal) {
  return context.exchange({ method: 'GET', path: nodePath(nodeFrom(context)) }, signal)
}

const fullLifecycle: Scenario = {
  id: 'full-lifecycle',
  title: l('Full lifecycle', 'Полный жизненный цикл'),
  summary: l('Provision, start, reboot, stop and delete an instance. Compare capacity before and after release.', 'Создайте, запустите, перезагрузите, остановите и удалите экземпляр. Сравните ёмкость до создания и после освобождения.'),
  steps: [
    readNode(),
    provision('lifecycle', 'lifecycle-lab'),
    step(l('Settle provisioning', 'Завершить создание'),
      l('Advance the clock through claim, provider receipt and completion.', 'Продвиньте часы через получение задания, запись квитанции и завершение.'),
      l('The instance becomes stopped and capacity reflects the new allocation.', 'Экземпляр переходит в stopped, свободная ёмкость уменьшается на выделенный объём.'),
      async (context, signal) => {
        const done = await settle(context, 'stopped', signal)
        const reply = await remaining(context, signal)
        if (reply.status !== 200) return result(false, describe(reply), describe(reply))
        const before = nodeFrom(context).available
        const after = (reply.body as Node).available
        const delta = { vcpu: before.vcpu - after.vcpu, memory_mib: before.memory_mib - after.memory_mib, disk_mib: before.disk_mib - after.disk_mib }
        const detail = (locale: 'en' | 'ru') => ' · ' + displayGiB(before, locale) + ' → ' + displayGiB(after, locale)
        return result(done.pass && same(delta, size), done.actual.en + detail('en'), done.actual.ru + detail('ru'))
      }),
    action('start', 'running', l('Start the instance', 'Запустить экземпляр')),
    action('reboot', 'running', l('Reboot the instance', 'Перезагрузить экземпляр')),
    action('stop', 'stopped', l('Stop the instance', 'Остановить экземпляр')),
    action('delete', 'released', l('Delete and confirm release', 'Удалить и подтвердить освобождение ресурсов')),
    step(l('Compare all three dimensions', 'Сравнить три ресурса'),
      l('Read the node again after delete settles.', 'После завершения удаления снова прочитайте данные узла.'),
      l('Available CPU, memory and disk match their initial values.', 'Доступные CPU, память и диск совпадают с исходными значениями.'),
      async (context, signal) => {
        const initial = nodeFrom(context).available
        const reply = await remaining(context, signal)
        if (reply.status !== 200) return result(false, describe(reply), describe(reply))
        const after = (reply.body as Node).available
        return result(same(initial, after), displayGiB(initial, 'en') + ' → ' + displayGiB(after, 'en'), displayGiB(initial, 'ru') + ' → ' + displayGiB(after, 'ru'))
      }),
  ],
}

const idempotency: Scenario = {
  id: 'idempotency',
  title: l('Idempotent replay', 'Идемпотентный повтор'),
  summary: l('Recover the original acknowledgement by replaying the request and observe a conflict for a changed intent.', 'Восстановите исходное подтверждение повтором запроса и проверьте конфликт при изменении параметров.'),
  steps: [
    readNode(),
    provision('idempotency', 'replay-lab'),
    step(l('Replay the same request', 'Повторить тот же запрос'),
      l('Submit the original body and Idempotency-Key a second time.', 'Отправьте исходное тело и Idempotency-Key повторно.'),
      l('HTTP 202 returns the same instance and operation UUIDs.', 'HTTP 202 возвращает те же UUID экземпляра и операции.'),
      async (context, signal) => {
        const reply = await context.exchange(context.state.request as Parameters<ScenarioContext['exchange']>[0], signal)
        const ack = ackFrom(context)
        const pass = reply.status === 202 && isAck(reply.body)
          && reply.body.instance_id === ack.instance_id && reply.body.operation_id === ack.operation_id
        const detail = isAck(reply.body) ? ' · ' + reply.body.instance_id + ' / ' + reply.body.operation_id : ''
        return result(pass, describe(reply) + detail, describe(reply) + detail)
      }),
    step(l('Change the intent', 'Изменить параметры'),
      l('Keep the Idempotency-Key and change the instance name.', 'Сохраните Idempotency-Key и измените имя экземпляра.'),
      l('HTTP 409 idempotency_conflict protects the original operation.', 'HTTP 409 idempotency_conflict защищает исходную операцию.'),
      async (context, signal) => {
        const request = context.state.request as { method: 'POST'; path: string; key: string; body: { node_id: string; name: string; resources: typeof size } }
        const reply = await context.exchange({ ...request, body: { ...request.body, name: 'changed-lab' } }, signal)
        return result(reply.status === 409 && errorCode(reply.body) === 'idempotency_conflict', describe(reply), describe(reply))
      }),
    step(l('Verify one effect and allocation', 'Подтвердить один эффект и одно выделение'),
      l('Settle the original operation, count its provider receipt and compare available capacity.', 'Завершите исходную операцию, проверьте число квитанций и сравните доступную ёмкость.'),
      l('Exactly one receipt exists and the node is charged once in each dimension.', 'Есть ровно одна квитанция, каждый ресурс выделен один раз.'),
      async (context, signal) => {
        const done = await settle(context, 'stopped', signal)
        const reply = await remaining(context, signal)
        if (reply.status !== 200) return result(false, describe(reply), describe(reply))
        const before = nodeFrom(context).available
        const after = (reply.body as Node).available
        const charge = { vcpu: before.vcpu - after.vcpu, memory_mib: before.memory_mib - after.memory_mib, disk_mib: before.disk_mib - after.disk_mib }
        const receipts = context.adapter.events().filter(event => event.operationId === ackFrom(context).operation_id && event.kind === 'receipt').length
        return result(done.pass && receipts === 1 && same(charge, size), receipts + ' receipt(s) · ' + displayGiB(charge, 'en'), 'Квитанций: ' + receipts + ' · ' + displayGiB(charge, 'ru'))
      }),
  ],
}

const contention: Scenario = {
  id: 'contention',
  title: l('Capacity contention', 'Конкуренция за ёмкость'),
  summary: l('Two independent reservations compete for one node. Check each capacity dimension after the race.', 'Две независимые резервации конкурируют за один узел. Проверьте остаток каждого ресурса после гонки.'),
  steps: [
    readNode(),
    step(l('Submit competing reservations', 'Отправить конкурирующие резервации'),
      l('Submit two UUIDs concurrently, each requesting the entire remaining capacity.', 'Параллельно отправьте запросы с двумя UUID, каждый на всю свободную ёмкость.'),
      l('One request returns HTTP 201 and the other returns HTTP 409 insufficient_capacity.', 'Один запрос возвращает HTTP 201, второй — HTTP 409 insufficient_capacity.'),
      async (context, signal) => {
        const node = nodeFrom(context)
        const [first, second] = await Promise.all([1, 2].map(index => context.exchange({
          method: 'POST', path: '/v1/reservations', body: {
            id: '70000000-0000-4000-8000-00000000000' + index,
            name: 'contender-' + index, node_id: node.id, resources: node.available,
          },
        }, signal)))
        const replies = [first, second]
        const pass = replies.filter(reply => reply.status === 201).length === 1
          && replies.filter(reply => reply.status === 409 && errorCode(reply.body) === 'insufficient_capacity').length === 1
        return result(pass, replies.map(describe).join(' / '), replies.map(describe).join(' / '))
      }),
    step(l('Verify the winning allocation', 'Проверить итоговое выделение'),
      l('Read the node after both responses and compare available and allocated totals.', 'После обоих ответов прочитайте состояние узла, сравните остаток и общий объём выделенных ресурсов.'),
      l('All three allocations equal their totals and their available capacity is zero.', 'Каждый ресурс выделен полностью, доступная ёмкость по всем трём ресурсам равна нулю.'),
      async (context, signal) => {
        const reply = await remaining(context, signal)
        if (reply.status !== 200) return result(false, describe(reply), describe(reply))
        const node = reply.body as Node
        const pass = same(node.available, { vcpu: 0, memory_mib: 0, disk_mib: 0 }) && same(node.total, node.allocated)
        return result(pass, 'Available · ' + displayGiB(node.available, 'en'), 'Доступно · ' + displayGiB(node.available, 'ru'))
      }),
  ],
}

const backpressure: Scenario = {
  id: 'backpressure',
  title: l('Executor backpressure', 'Ограничение очереди исполнителей'),
  summary: l('In a one-worker model, occupy both executor slots and the waiting position, then watch admission recover.', 'В модели с одним воркером займите оба слота исполнителей и одно место ожидания, затем проверьте восстановление.'),
  steps: [
    step(l('Occupy the executor and queue', 'Занять исполнителей и очередь'),
      l('Fill the two executor slots and the single waiting position in the synthetic model.', 'Заполните два слота исполнителей и единственное место ожидания в синтетической модели.'),
      l('The timeline records full occupancy. HTTP liveness remains available.', 'В журнале отмечено заполнение всех мест. Проверка жизнеспособности отвечает.'),
      async (context, signal) => {
        setFault(context, 'saturated', signal)
        const reply = await context.exchange({ method: 'GET', path: '/health/live' }, signal)
        return result(reply.status === 200, '2 executing + 1 waiting · liveness ' + describe(reply), '2 выполняются + 1 ожидает · жизнеспособность ' + describe(reply))
      }),
    step(l('Submit one more request', 'Отправить ещё один запрос'),
      l('Read the node list while all three positions are occupied.', 'Запросите список узлов, пока все три места заняты.'),
      l('HTTP 503 db_busy rejects the read within the simulated latency bound.', 'HTTP 503 db_busy отклоняет запрос в пределах синтетической задержки.'),
      async (context, signal) => {
        const reply = await context.exchange({ method: 'GET', path: '/v1/nodes' }, signal)
        const actual = describe(reply) + ' · ' + reply.elapsedMs
        return result(reply.status === 503 && errorCode(reply.body) === 'db_busy' && reply.elapsedMs <= 10, actual + ' ms', actual + ' мс')
      }),
    step(l('Free a slot and retry', 'Освободить слот и повторить запрос'),
      l('Advance one tick so one executor completes, then read the node list again.', 'Продвиньте часы на один такт, чтобы исполнитель завершил работу, и повторите чтение.'),
      l('HTTP 200 confirms that a new read can proceed.', 'HTTP 200 подтверждает, что новый запрос принят.'),
      async (context, signal) => {
        advance(context, signal)
        const reply = await context.exchange({ method: 'GET', path: '/v1/nodes' }, signal)
        return result(reply.status === 200, describe(reply), describe(reply))
      }),
  ],
}

const workerRecovery: Scenario = {
  id: 'worker-recovery',
  title: l('Recovery after worker crash', 'Восстановление после сбоя воркера'),
  summary: l('Interrupt a worker after it commits a provider receipt. A replacement completes the same operation with a fresh fence.', 'Прервите работу воркера после записи квитанции провайдера. Новый воркер завершит ту же операцию с новым токеном.'),
  steps: [
    readNode(),
    provision('recovery', 'recovery-lab'),
    step(l('Commit the provider receipt', 'Записать квитанцию провайдера'),
      l('Advance two ticks to claim the operation and commit its provider receipt. Settlement stays pending.', 'Продвиньте часы на два такта для получения задания и записи квитанции. Завершение ещё не подтверждено.'),
      l('The operation is running with one attempt and one durable receipt.', 'Операция в состоянии running с одной попыткой и одной записанной квитанцией.'),
      async (context, signal) => {
        advance(context, signal, 2)
        const ack = ackFrom(context)
        const reply = await context.exchange({ method: 'GET', path: operationPath(ack) }, signal)
        const row = reply.body as Operation
        const receipt = context.adapter.events().some(event => event.operationId === ack.operation_id && event.kind === 'receipt')
        return result(reply.status === 200 && row.status === 'running' && row.attempts === 1 && receipt,
          row.status + ' · attempts ' + row.attempts + ' · receipt ' + Number(receipt),
          row.status + ' · попыток ' + row.attempts + ' · квитанций ' + Number(receipt))
      }),
    step(l('Interrupt the worker', 'Прервать работу воркера'),
      l('Inject a synthetic worker crash and advance the clock past the claim lease.', 'Вызовите синтетический сбой воркера и дождитесь истечения срока его аренды.'),
      l('The same operation returns to pending after the claim expires.', 'После истечения аренды та же операция возвращается в pending.'),
      async (context, signal) => {
        setFault(context, 'worker', signal)
        advance(context, signal, 3)
        const ack = ackFrom(context)
        const reply = await context.exchange({ method: 'GET', path: operationPath(ack) }, signal)
        const operation = reply.body as Operation
        const expired = context.adapter.events().some(event => event.operationId === ack.operation_id && event.kind === 'lease_expired')
        const detail = ack.operation_id + ' · ' + (operation.status ?? describe(reply))
        return result(reply.status === 200 && operation.status === 'pending' && expired, detail, detail)
      }),
    step(l('Reclaim and reconcile', 'Повторно взять задание и сверить квитанцию'),
      l('Restart the worker. Advance through a second claim, receipt reconciliation and settlement.', 'Перезапустите воркер. Продвиньте часы через повторное получение задания, сверку квитанции и завершение.'),
      l('The original operation succeeds on attempt two with one provider effect.', 'Исходная операция завершается на второй попытке с одним эффектом провайдера.'),
      async (context, signal) => {
        setFault(context, 'healthy', signal)
        const done = await settle(context, 'stopped', signal)
        const ack = ackFrom(context)
        const reply = await context.exchange({ method: 'GET', path: operationPath(ack) }, signal)
        const operation = reply.body as Operation
        const events = context.adapter.events().filter(event => event.operationId === ack.operation_id)
        const receipts = events.filter(event => event.kind === 'receipt').length
        const pass = done.pass && reply.status === 200 && operation.id === ack.operation_id && operation.attempts === 2
          && receipts === 1 && events.some(event => event.kind === 'reconciled')
        return result(pass, done.actual.en + ' · ' + operation.attempts + ' attempts / ' + receipts + ' receipt',
          done.actual.ru + ' · попыток ' + operation.attempts + ' / квитанций ' + receipts)
      }),
  ],
}

async function observeHealth(context: ScenarioContext, healthy: boolean, signal?: AbortSignal): Promise<ScenarioStepResult> {
  const [live, ready, metrics] = await Promise.all([
    context.exchange({ method: 'GET', path: '/health/live' }, signal),
    context.exchange({ method: 'GET', path: '/health/ready' }, signal),
    context.exchange({ method: 'GET', path: '/metrics' }, signal),
  ])
  const expected = healthy ? 200 : 503
  const gauge = 'computehub_metrics_snapshot_available ' + Number(healthy)
  const statuses = [live.status, ready.status, metrics.status].join(' / ')
  return result(live.status === 200 && ready.status === expected && metrics.status === expected && String(metrics.body).includes(gauge),
    'Liveness / readiness / diagnostics · ' + statuses, 'Жизнеспособность / готовность / диагностика · ' + statuses)
}

const databaseLiveness: Scenario = {
  id: 'database-liveness',
  title: l('Liveness during PostgreSQL failure', 'Жизнеспособность при сбое PostgreSQL'),
  summary: l('Compare the HTTP server’s liveness with database readiness and diagnostics across a synthetic outage.', 'Сравните жизнеспособность HTTP-сервера с готовностью базы и диагностикой во время синтетического сбоя.'),
  steps: [
    step(l('Observe healthy baseline', 'Проверить исходное состояние'),
      l('Read liveness, readiness and the Prometheus snapshot.', 'Запросите жизнеспособность, готовность и снимок Prometheus.'),
      l('All three endpoints return HTTP 200.', 'Все три эндпоинта возвращают HTTP 200.'),
      (context, signal) => observeHealth(context, true, signal)),
    step(l('Interrupt PostgreSQL', 'Прервать связь с PostgreSQL'),
      l('Inject a synthetic database outage and repeat the same three reads.', 'Вызовите синтетический сбой базы и повторите те же три запроса.'),
      l('Liveness stays 200. Readiness and the metrics snapshot return 503.', 'Жизнеспособность остаётся 200. Готовность и снимок метрик возвращают 503.'),
      (context, signal) => {
        setFault(context, 'postgres', signal)
        return observeHealth(context, false, signal)
      }),
    step(l('Restore PostgreSQL', 'Восстановить связь с PostgreSQL'),
      l('Clear the synthetic fault and rerun the probes.', 'Снимите синтетический сбой и повторите проверки.'),
      l('Readiness and diagnostics recover to HTTP 200.', 'Готовность и диагностика снова возвращают HTTP 200.'),
      (context, signal) => {
        setFault(context, 'healthy', signal)
        return observeHealth(context, true, signal)
      }),
  ],
}

export const scenarios: Scenario[] = [fullLifecycle, idempotency, contention, backpressure, workerRecovery, databaseLiveness]
