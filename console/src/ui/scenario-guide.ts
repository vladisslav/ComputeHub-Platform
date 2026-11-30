import type { Localized } from '../contract'

type ScenarioGuide = {
  title: Localized
  problem: Localized
  setup: Localized
  action: Localized
  outcome: Localized
  importance: Localized
  technical: Localized
  success: Localized
}
const enRu = (en: string, ru: string): Localized => ({ en, ru })

export const scenarioGuide: Readonly<Record<string, ScenarioGuide>> = {
  'full-lifecycle': {
    title: enRu('Create and manage an instance', 'Создание и управление экземпляром'),
    problem: enRu('Accepting a request and completing it are separate events.', 'Принять запрос и выполнить его — разные задачи.'),
    setup: enRu('One active compute node has enough free CPU, memory and disk.', 'На активном вычислительном узле достаточно свободных ресурсов.'),
    action: enRu('Create an instance, start it, reboot it, stop it and delete it.', 'Создадим экземпляр, запустим, перезагрузим, остановим и удалим его.'),
    outcome: enRu('Each action completes. All three resources return to their original values after deletion.', 'Все операции завершатся. После удаления свободные ресурсы вернутся к исходным значениям.'),
    importance: enRu('You can track each action to completion and account for resources throughout.', 'Можно подтвердить выполнение каждой операции и проверить учёт ресурсов.'),
    technical: enRu('The simulator records an operation and outbox entry, then observes the task handler and its result.', 'Симулятор регистрирует операцию и запись в Transactional Outbox. Обработчик задач выполняет работу, а API сообщает её итог.'),
    success: enRu('All actions completed. Free CPU, memory and disk returned to their original values.', 'Все операции завершились. Свободные CPU, память и диск вернулись к исходным значениям.'),
  },
  idempotency: {
    title: enRu('Retry a request safely', 'Безопасный повтор запроса'),
    problem: enRu('A reply can be lost after the API accepts a request.', 'Ответ может потеряться после того, как API уже принял запрос.'),
    setup: enRu('A node can host a new instance. The first request has a stable retry key.', 'На узле есть ресурсы для экземпляра. У первого запроса есть ключ безопасного повтора.'),
    action: enRu('Repeat the same request, then change the name and try again with the same key.', 'Повторим запрос без изменений, затем изменим имя экземпляра и снова отправим запрос с прежним ключом.'),
    outcome: enRu('The exact retry returns the same operation and instance. The modified request is rejected.', 'Точный повтор вернёт ту же операцию и тот же экземпляр. Изменённый запрос будет отклонён.'),
    importance: enRu('A client can recover a lost reply without allocating resources twice.', 'Если ответ потерялся, клиент может безопасно получить его повторно. Ресурсы будут выделены один раз.'),
    technical: enRu('The simulator compares the Idempotency-Key and request content and counts the resulting receipts.', 'Симулятор сравнивает Idempotency-Key и содержимое запроса, затем проверяет число сохранённых подтверждений выполнения.'),
    success: enRu('The exact retry kept the original IDs and allocated resources once. The modified request was rejected.', 'Точный повтор сохранил исходные идентификаторы. Ресурсы выделены один раз, изменённый запрос отклонён.'),
  },
  contention: {
    title: enRu('Allocate resources concurrently', 'Конкурентное распределение ресурсов'),
    problem: enRu('Two clients can ask for the same free resources at the same time.', 'Два клиента могут одновременно запросить одни и те же свободные ресурсы.'),
    setup: enRu('A node has enough resources to satisfy just one of two identical reservations.', 'Свободных ресурсов узла хватит только на один из двух одинаковых резервов.'),
    action: enRu('Submit both reservations together and compare the final node totals.', 'Отправим оба запроса одновременно и проверим, сколько ресурсов осталось на узле.'),
    outcome: enRu('One reservation succeeds. The other reports insufficient resources.', 'Первый принятый запрос получит ресурсы. Второй получит сообщение об их нехватке.'),
    importance: enRu('Concurrent requests cannot allocate more resources than the node has.', 'Параллельные запросы не смогут выделить больше ресурсов, чем есть на узле.'),
    technical: enRu('The simulator models serialized updates under a transactional node lock.', 'В модели транзакционная блокировка узла заставляет обработать изменения по очереди.'),
    success: enRu('One reservation succeeded. One was rejected. The node allocated exactly its available resources.', 'Один резерв создан, второй запрос отклонён. Узел выделил ровно тот объём ресурсов, который был доступен.'),
  },
  backpressure: {
    title: enRu('Protect the API from overload', 'Защита от перегрузки'),
    problem: enRu('When database work piles up, new requests need a clear answer.', 'При накоплении обращений к базе данных новые запросы должны получать понятный ответ.'),
    setup: enRu('The scenario fills both database execution slots and one waiting position.', 'В сценарии заняты два места для выполнения запросов к базе и одно место в очереди.'),
    action: enRu('Request the node list with all slots occupied. Free a slot and retry.', 'Запросим список узлов, когда все места заняты. Затем освободим место и повторим запрос.'),
    outcome: enRu('The new request is rejected while the system is busy. A retry succeeds when capacity returns.', 'Пока очередь заполнена, запрос будет отклонён. Когда место освободится, повторный запрос пройдёт.'),
    importance: enRu('A bounded queue lets clients retry deliberately while the API remains responsive.', 'Ограничение очереди помогает API отвечать во время перегрузки. Клиент может сам решить, когда повторить запрос.'),
    technical: enRu('The extra request returns HTTP 503 with db_busy. The work slots are modeled in the browser.', 'Лишний запрос получает HTTP 503 с кодом db_busy. Заполнение очереди моделируется в браузере.'),
    success: enRu('The full queue rejected the extra request. The retry succeeded after a slot freed.', 'При полной очереди лишний запрос был отклонён. После освобождения места повторный запрос прошёл.'),
  },
  'worker-recovery': {
    title: enRu('Recover a task after a failure', 'Восстановление задачи после сбоя'),
    problem: enRu('A task handler can stop after doing the work but before reporting completion.', 'Обработчик может выполнить задачу и остановиться, не успев сообщить о завершении.'),
    setup: enRu('An accepted operation has started in the demonstration environment.', 'Принятая операция уже запущена в демонстрационной среде.'),
    action: enRu('Interrupt the task handler and let its replacement finish the operation.', 'Прервём обработчик и передадим завершение операции другому обработчику.'),
    outcome: enRu('The replacement completes the original operation. It does not apply the change again.', 'Новый обработчик завершит исходную операцию. Уже внесённое изменение не будет повторено.'),
    importance: enRu('A failure after the change is made does not have to duplicate work.', 'После такого сбоя систему можно восстановить без повторного выполнения уже сделанной работы.'),
    technical: enRu('The replacement checks the saved provider receipt and finalizes with a new fencing token.', 'Новый обработчик проверяет сохранённое подтверждение провайдера и завершает операцию с новым fencing token.'),
    success: enRu('The original operation completed with a single recorded provider effect.', 'Исходная операция завершилась. Изменение у провайдера подтверждено один раз.'),
  },
  'database-liveness': {
    title: enRu('Keep the API responsive during a database outage', 'Работоспособность API при отказе базы данных'),
    problem: enRu('The API can still be running when its database is unreachable.', 'Процесс API может продолжать работу, даже если база данных недоступна.'),
    setup: enRu('Both service checks initially return a healthy result.', 'Перед началом обе проверки показывают, что сервис в норме.'),
    action: enRu('Interrupt the connection to the database and then restore it. Compare both checks.', 'Отключим и восстановим связь с базой данных. Сравним результаты двух проверок.'),
    outcome: enRu('Liveness still answers. Readiness reports the outage and recovers when the connection returns.', 'Проверка работоспособности продолжит отвечать. Проверка готовности покажет отказ и восстановится вместе со связью.'),
    importance: enRu('An operator can distinguish a healthy API process from an unavailable dependency.', 'Администратор может отличить сбой процесса API от отказа базы данных.'),
    technical: enRu('The example reads /health/live and /health/ready and uses a browser-only missing-database fault.', 'Сценарий обращается к /health/live и /health/ready. Отказ базы моделируется в браузере.'),
    success: enRu('Liveness stayed available. Readiness reported the outage and recovered when the connection returned.', 'Проверка работоспособности продолжила отвечать. Проверка готовности показала отказ, а затем восстановление.'),
  },
}
