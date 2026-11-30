import { ArrowRight, FlaskConical, Radio, Timer } from 'lucide-react'
import type { Locale } from '../contract'
import { Provenance, tr } from './shared'
import './guide-refinement.css'

export default function GettingStarted({ locale }: { locale: Locale }) {
  const t = tr(locale)
  const docs = import.meta.env.BASE_URL + 'docs/'
  const ways = [
    {
      id: 'management',
      title: t('Manage your own infrastructure', 'Управляйте своей инфраструктурой'),
      description: t('Start here. In browser simulation, changes last until the page is reloaded.', 'Начните отсюда. В режиме симуляции изменения сохраняются до перезагрузки страницы.'),
      steps: [
        ['#nodes/new', t('Add a compute node', 'Добавьте вычислительный узел'), t('Try 16 vCPU, 32 GiB of RAM and 512 GiB of disk.', 'Например, 16 vCPU, 32 ГиБ памяти и 512 ГиБ на диске.')],
        ['#reservations/new', t('Reserve and release resources', 'Зарезервируйте и освободите ресурсы'), t('Reserve 2 vCPU, 4 GiB of RAM and 32 GiB of disk, then release the reserve in Reservations.', 'Зарезервируйте 2 vCPU, 4 ГиБ памяти и 32 ГиБ на диске, затем освободите резерв в списке.')],
        ['#instances/new', t('Create your first instance', 'Создайте первый экземпляр'), t('Choose a node, request 2 vCPU, 4 GiB of RAM and 32 GiB of disk, and wait for creation to finish.', 'Выберите узел, укажите 2 vCPU, 4 ГиБ памяти и 32 ГиБ на диске и дождитесь создания.')],
        ['#instances', t('Start, stop and delete it', 'Запустите, остановите и удалите экземпляр'), t('Use the actions beside the instance. Confirm each change and check its result.', 'Выберите действие рядом с экземпляром, подтвердите его и проверьте результат.')],
        ['#nodes', t('Verify that the resources returned', 'Проверьте возврат ресурсов'), t('Open the node and compare its available resources with the starting values.', 'Откройте узел и сравните доступные ресурсы с исходными значениями.')],
        ['#operations', t('Inspect the operation if needed', 'При желании откройте подробности'), t('The operations list shows the outcome. Open details for the HTTP exchanges.', 'В списке операций виден результат. HTTP-запросы и ответы доступны в подробностях.')],
      ],
    },
    {
      id: 'verification',
      title: t('Explore engineering behavior', 'Проверьте поведение системы'),
      description: t('Scenarios use their own demonstration data, separate from the resources you manage.', 'У сценариев свой набор демонстрационных данных, отдельный от ваших ресурсов.'),
      steps: [
        ['#scenarios', t('Choose a scenario', 'Выберите сценарий'), t('Compare retries, contention, overload or recovery.', 'Выберите повтор запроса, конкуренцию за ресурсы, перегрузку или восстановление после сбоя.')],
        ['#scenarios/full-lifecycle', t('Run a scenario', 'Запустите сценарий'), t('Run all steps automatically or advance one step at a time.', 'Запустите все шаги сразу или выполняйте их по одному.')],
        ['#scenarios/full-lifecycle', t('Read the outcome', 'Изучите результат'), t('Check the verdict and compare what happened with the expected result.', 'Прочитайте итог и сравните фактический результат с ожидаемым.')],
        ['#scenarios/full-lifecycle', t('Open technical details', 'Откройте технические подробности'), t('Inspect the operation history and HTTP exchanges after a run.', 'После запуска можно открыть хронологию операции и посмотреть HTTP-запросы и ответы.')],
      ],
    },
  ]
  const routes = [
    {
      id: 'overview',
      title: t('Quick Overview', 'Быстрый обзор'),
      time: t('2 minutes', '2 минуты'),
      description: t('See the capacity model and one complete operation.', 'Разберитесь, как распределяются ресурсы и как запрос превращается в завершённую операцию.'),
      steps: [
        ['#dashboard', t('Check the fleet dashboard', 'Откройте обзор узлов'), t('Compare allocated and free CPU, RAM and disk.', 'Сравните выделенные и свободные CPU, память и диск.')],
        ['#scenarios/full-lifecycle', t('Run Full lifecycle', 'Откройте сценарий управления экземпляром'), t('Choose Run scenario. Compare the starting and ending capacity.', 'Нажмите «Запустить сценарий» и сравните доступные ресурсы до и после выполнения.')],
        ['#performance', t('Review measured results', 'Посмотрите измеренные результаты'), t('Review the test workload and configured service ceilings.', 'Посмотрите условия испытания и настроенные лимиты сервисов.')],
      ],
    },
    {
      id: 'technical',
      title: t('Technical Demo', 'Техническое демо'),
      time: t('5–10 minutes', '5–10 минут'),
      description: t('Inspect how retries, competing requests and faults change the system.', 'Проверьте, как система обрабатывает повторы, конкурирующие запросы и сбои.'),
      steps: [
        ['#scenarios/full-lifecycle', t('Complete an asynchronous operation', 'Проследите асинхронную операцию'), t('Step through HTTP 202, operation state and capacity release.', 'Проследите HTTP 202, состояние операции и освобождение ресурсов.')],
        ['#scenarios/idempotency', t('Repeat an accepted request', 'Повторите принятый запрос'), t('Compare IDs and allocation before and after the replay.', 'Сравните ID и выделение ресурсов до и после повтора.')],
        ['#scenarios/contention', t('Compete for the same capacity', 'Проверьте конкуренцию за ресурсы'), t('Observe a capacity conflict and confirm no overbooking.', 'Найдите запрос, который отклонён из-за нехватки ресурсов и убедитесь, что узел не выделил лишние ресурсы.')],
        ['#scenarios/backpressure', t('Fill the admission limit', 'Заполните очередь запросов'), t('Observe HTTP 503 and see how the next eligible request proceeds.', 'Посмотрите HTTP 503 и выполнение следующего запроса после освобождения слота.')],
        ['#scenarios/worker-recovery', t('Replace an interrupted worker', 'Замените обработчик задач после сбоя'), t('Follow the receipt and confirm a single settled effect.', 'Убедитесь, что обработчик завершил задачу, не повторяя уже выполненное действие.')],
        ['#scenarios/database-liveness', t('Interrupt database availability', 'Проверьте недоступность БД'), t('Compare liveness and readiness before, during and after the fault.', 'Сравните проверки работоспособности и готовности до, во время и после сбоя.')],
      ],
    },
    {
      id: 'developer',
      title: t('Developer Review', 'Проверка разработчиком'),
      time: t('At your own pace', 'В своём темпе'),
      description: t('Trace the design through the contract, source and reproducible tests.', 'Сопоставьте архитектурные решения с контрактом, исходниками и воспроизводимыми тестами.'),
      steps: [
        [__COMPUTEHUB_REPOSITORY_URL__ || docs + 'ARCHITECTURE.md', __COMPUTEHUB_REPOSITORY_URL__ ? t('Review the source on GitHub', 'Откройте исходный код на GitHub') : t('Review the source map', 'Откройте карту исходных файлов'), t('Trace the resource transaction, outbox and worker.', 'Найдите транзакцию выделения ресурсов, Transactional Outbox и обработчик задач.')],
        ['#explorer', t('Inspect the REST contract', 'Проверьте REST-контракт'), t('Start with a read, examine an operation response and compare it with OpenAPI.', 'Начните с чтения, изучите ответ операции и сверьте его с OpenAPI.')],
        [docs + 'DEMO.md', t('Run an isolated backend walkthrough', 'Запустите серверную часть в изолированной среде'), t('Use PostgreSQL with verified TLS and follow the exact lifecycle commands.', 'Используйте PostgreSQL с проверяемым TLS и команды полного жизненного цикла.')],
        [docs + 'TESTING.md', t('Reproduce the checks', 'Воспроизведите проверки'), t('Run the unit, HTTP and PostgreSQL suites and review load and fault boundaries.', 'Запустите unit-, HTTP- и PostgreSQL-тесты и изучите границы нагрузочных испытаний.')],
      ],
    },
  ]

  return <div className="guide">
    <div className="guide-entry">{ways.map(way => <section key={way.id} className="guide-route">
      <header><div><h2>{way.title}</h2><p>{way.description}</p></div></header>
      <ol>{way.steps.map(([href, title, description]) => <li key={title}>
        <a href={href}><div><strong>{title}</strong><p>{description}</p></div><ArrowRight size={16} /></a>
      </li>)}</ol>
    </section>)}</div>
    <nav className="guide-jumps" aria-label={t('Review routes', 'Маршруты проверки')}>
      {routes.map(route => <button type="button" key={route.id} onClick={() => {
        const section = document.getElementById('guide-' + route.id)
        section?.scrollIntoView({ block: 'start' })
        section?.focus({ preventScroll: true })
      }}><strong>{route.title}</strong><span>{route.time}</span></button>)}
    </nav>
    <div className="guide-sources" aria-label={t('Data sources', 'Источники данных')}>
      <div><Provenance source="simulation" t={t} /><p>{t('Browser scenarios use seeded data.', 'Сценарии работают на демонстрационных данных.')}</p></div>
      <div><Provenance source="live" t={t} /><p>{t('Local Live mode shows real REST responses. Its provider simulates instance effects.', 'В локальном режиме Live отображаются реальные ответы REST API. Действия с экземплярами выполняет симулятор.')}</p></div>
      <div><Provenance source="historical" t={t} /><p>{t('Performance charts show recorded measurements from a test fixture.', 'Графики показывают результаты измерений на тестовом стенде.')}</p></div>
    </div>
    <div className="guide-routes">{routes.map(route => <section key={route.id} id={'guide-' + route.id} tabIndex={-1} className="guide-route">
      <header><div><h2>{route.title}</h2><p>{route.description}</p></div><span><Timer size={16} />{route.time}</span></header>
      <ol>{route.steps.map(([href, title, description]) => <li key={title}>
        <a href={href}><div><strong>{title}</strong><p>{description}</p></div><ArrowRight size={16} /></a>
      </li>)}</ol>
    </section>)}</div>
    <div className="guide-reference">
      <a className="portfolio-inline-link" href={docs + 'openapi.yaml'}><FlaskConical size={17} />{t('OpenAPI reference', 'Спецификация OpenAPI')}</a>
      <a className="portfolio-inline-link" href={docs + 'CONSOLE.md'}><Radio size={17} />{t('Local and Live setup', 'Локальный запуск и режим Live')}</a>
    </div>
  </div>
}
