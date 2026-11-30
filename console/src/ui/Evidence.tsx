import { ArrowUpRight, Braces, Container, Cpu, Database, GitBranch, MemoryStick, Server, ShieldCheck, Workflow } from 'lucide-react'
import { Bar, BarChart, CartesianGrid, Cell, ResponsiveContainer, Tooltip, XAxis, YAxis } from 'recharts'
import type { Locale } from '../contract'
import { Panel, Provenance, tr } from './shared'

export function Performance({ locale }: { locale: Locale }) {
  const t = tr(locale)
  const measured = <Provenance source="historical" t={t} />
  const services = [
    { name: t('Hypnotoad (HTTP API)', 'Hypnotoad (HTTP API)'), memory: 256, cpu: .55, color: 'var(--cpu)' },
    { name: t('Dispatcher', 'Диспетчер'), memory: 96, cpu: .15, color: 'var(--ram)' },
    { name: t('Minion (worker)', 'Minion (обработчик задач)'), memory: 160, cpu: .30, color: 'var(--disk)' },
  ]
  const checkout = [
    { name: t('Reused connection', 'Повторное использование соединения'), value: .840, n: 186 },
    { name: t('New connection', 'Установка нового соединения'), value: 18.815, n: 2 },
  ]
  const format = (value: number, digits = 2) => value.toLocaleString(locale, { minimumFractionDigits: digits, maximumFractionDigits: digits })
  const ms = t('ms', 'мс')
  const sec = t('s', 'с')
  const overview = [
    [t('Requests within target', 'Запросы в пределах норматива'), '300 / 300', t('Every response met the target for its route.', 'Все ответы уложились в норматив своего маршрута.')],
    [t('Offered workload', 'Заданная нагрузка'), t('5 requests/s', '5 запросов/с'), t('Input rate in the mixed test. Maximum throughput was not measured.', 'Интенсивность смешанного теста. Максимальная пропускная способность не измерялась.')],
    [t('Test duration', 'Длительность испытания'), t('About 60 s', 'Около 60 с'), t('The mixed workload ran for one minute.', 'Смешанная нагрузка подавалась в течение минуты.')],
    [t('Liveness p95', 'Проверка работоспособности, p95'), format(9.923) + ' ' + ms, t('Measured across 75 checks during the mixed workload.', 'Измерено по 75 проверкам при смешанной нагрузке.')],
    [t('Maximum liveness time with busy DB executors', 'Максимальное время проверки при занятых обработчиках БД'), format(14.044) + ' ' + ms, t('Slowest of five checks. HTTP still answered while the database stalled.', 'Самая долгая из пяти проверок. HTTP продолжал отвечать при зависании БД.')],
    [t('Background operation recovery', 'Восстановление фоновой операции'), format(5.618) + ' ' + sec, t('One observed recovery after replacing the interrupted worker.', 'Одно измерение после замены прерванного обработчика задач.')],
  ]
  const findings = [
    [t('Paced mixed workload', 'Равномерная смешанная нагрузка'), '300/300',
      t('Expected responses within route targets over 60.003 s at 5 attempts/s. Client cap 10, observed peak 1. Liveness 75/75 within 250 ms, client p95 9.923 ms.', 'Ожидаемые ответы в пределах целей маршрутов за 60,003 с при 5 запросах/с. Лимит клиента 10, наблюдаемый максимум 1. Liveness 75/75 до 250 мс, клиентский p95 9,923 мс.')],
    [t('Contention burst', 'Всплеск конкуренции'), '4 × 202 · 2 × 409 · 14 × 503',
      t('20 burst attempts. 202 means accepted for processing, 409 a conflict, and 503 temporary overload. No transport failures across the paced or burst traffic.', '20 попыток при всплеске. 202 — запрос принят в обработку, 409 — конфликт, 503 — временная перегрузка. Транспортных ошибок в обоих режимах нагрузки не было.')],
    [t('PostgreSQL stall', 'Зависание PostgreSQL'), format(14.044, 3) + ' ' + ms,
      t('Maximum across five liveness probes with four DB executors occupied. Idle readiness returned HTTP 503 in 2.016 s, occupied readiness in 2.021 s.', 'Наибольшее время из пяти проверок работоспособности при четырёх занятых исполнителях БД. Проверка готовности вернула HTTP 503 за 2,016 с без нагрузки и за 2,021 с при занятых исполнителях.')],
    [t('Worker replacement', 'Замена обработчика задач'), format(5.618, 3) + ' ' + sec,
      t('Recovered an interrupted operation with one simulator receipt. Across 41 observed leases there were zero expiries, with claim-to-finalization p99 of 35.688 ms.', 'Восстановлена прерванная операция с одной квитанцией симулятора. В 41 наблюдении не было истечений аренды, p99 от захвата до финализации — 35,688 мс.')],
    [t('Late preclaim recovery', 'Восстановление задачи до начала обработки'), format(60.117, 3) + ' ' + sec,
      t('An acknowledged job stalled before claim exceeded its 60 s target by 0.117 s. Timing includes dispatcher startup. Timing from both background services ready remains unverified.', 'Принятая задача зависла до захвата и превысила цель 60 с на 0,117 с. Время включает запуск диспетчера. Отсчёт от готовности обоих фоновых сервисов не проверен.')],
    [t('Reload limits', 'Ограничения перезагрузки'), '8 × 200 / 12',
      t('Four transport failures across combined startup and reload probes. Phase attribution, lossless reload and reload in the production app cgroup remain unverified.', 'Четыре транспортных сбоя в общей выборке запуска и перезагрузки. Разбивка по фазам, перезагрузка без потерь и работа в production cgroup не подтверждены.')],
  ]
  return <>
    <Panel title={t('Test results at a glance', 'Ключевые результаты испытаний')} side={measured}>
      <dl className="verification-grid">{overview.map(([label, value, meaning]) => <div key={label}><dt>{label}</dt><dd>{value}</dd><dd>{meaning}</dd></div>)}</dl>
      <p className="verification-note">{t('p95 is the time at or below which 95% of observations fall. Liveness checks if the HTTP service responds. Readiness checks if the service can reach its database.', 'p95 — время, в которое укладывается 95% измерений. Проверка работоспособности показывает, отвечает ли HTTP-сервис. Проверка готовности показывает, может ли сервис обратиться к базе данных.')}</p>
    </Panel>
    <Panel title={t('Resource Efficiency', 'Эффективность использования ресурсов')} side={<span className="provenance configured"><i />{t('Configured limits', 'Заданные лимиты')}</span>} description={t('Combined configured limits for three ComputeHub services. PostgreSQL is excluded. The figures describe configuration only.', 'Суммарные настроенные лимиты трёх сервисов ComputeHub. PostgreSQL не входит в расчёт. Фактическое потребление измеряется отдельно.')}>
      <div className="efficiency"><div className="efficiency-numbers"><div><MemoryStick size={22} /><strong>512 <small>MiB</small></strong><span>{t('Configured memory', 'Лимит памяти')}</span></div><div><Cpu size={22} /><strong>1 <small>vCPU</small></strong><span>{t('Configured CPU', 'Лимит CPU')}</span></div></div>
        {(['memory', 'cpu'] as const).map(metric => <div className="stacked-row" key={metric}><span>{metric === 'memory' ? 'RAM' : 'CPU'}</span><div className="stacked" aria-hidden="true">{services.map(service => <i key={service.name} style={{ flex: service[metric], background: service.color }} />)}</div></div>)}
        <div className="table-scroll"><table className="data-table evidence-table"><thead><tr><th>{t('Service', 'Сервис')}</th><th>RAM · MiB</th><th>CPU · vCPU</th></tr></thead>
          <tbody>{services.map(service => <tr key={service.name}><th><i style={{ background: service.color }} />{service.name}</th><td>{service.memory}</td><td>{new Intl.NumberFormat(locale, { minimumFractionDigits: 2 }).format(service.cpu)}</td></tr>)}</tbody></table></div>
      </div>
    </Panel>
    <div className="below-grid">
      <Panel title={t('PostgreSQL connection checkout latency', 'Время получения соединения с PostgreSQL')} side={measured}
        description={t('Measures time to obtain a connection. SQL execution is measured separately. Two new-connection observations are insufficient for a reliable p95.', 'Измерено время получения соединения. Выполнение SQL измеряется отдельно. Двух наблюдений для новых соединений недостаточно для надёжной оценки p95.')}>
        <div className="chart" role="img" aria-label={t('Reused connection 0.840 milliseconds, 186 observations. New connection 18.815 milliseconds, two observations.', 'Повторное использование соединения: 0,840 мс, 186 наблюдений. Установка нового соединения: 18,815 мс, два наблюдения.')}>
          <ResponsiveContainer width="100%" height={190}><BarChart data={checkout} margin={{ top: 7, right: 15, left: 0, bottom: 0 }}>
            <CartesianGrid vertical={false} stroke="var(--line)" /><XAxis dataKey="name" tick={false} /><YAxis unit={" " + ms} stroke="var(--muted)" fontSize={11} />
            <Tooltip cursor={{ fill: 'var(--raised)' }} formatter={value => format(Number(value), 3) + ' ' + ms} /><Bar dataKey="value" radius={[4, 4, 0, 0]} maxBarSize={58} isAnimationActive={false}>{checkout.map((item, i) => <Cell key={item.name} fill={i ? 'var(--disk)' : 'var(--cpu)'} />)}</Bar>
          </BarChart></ResponsiveContainer>
        </div>
        <div className="table-scroll"><table className="data-table evidence-table"><thead><tr><th>{t('Checkout', 'Получение')}</th><th>{t("Observed p95", "Наблюдаемый p95")} · {ms}</th><th>n</th></tr></thead><tbody>{checkout.map(item => <tr key={item.name}><th>{item.name}</th><td>{format(item.value, 3)}</td><td>{item.n}</td></tr>)}</tbody></table></div>
      </Panel>
      <Panel title={t('PostgreSQL connection budgets', 'Расчётные бюджеты соединений PostgreSQL')} side={measured} description={t('Observed peak connection counts compared with planning budgets. PostgreSQL enforcement of those budgets was not verified.', 'Наблюдаемые максимумы сопоставлены с расчётными бюджетами. Жёсткие ограничения PostgreSQL на этих значениях не подтверждены.')}>
        <div className="budget">{[[t('Tagged workload', 'Соединения тестовой нагрузки'), 7, 19], [t('Same role', 'Все соединения той же роли'), 10, 24]].map(([label, used, max]) => <div key={label} className="budget-row"><div><span>{label}</span><strong>{used} / {max}</strong></div><div className="rail cpu" role="meter" aria-label={String(label)} aria-valuemin={0} aria-valuenow={Number(used)} aria-valuemax={Number(max)}><span style={{ width: Number(used) * 100 / Number(max) + '%' }} /></div></div>)}</div>
      </Panel>
    </div>
    <Panel title={t('Load and recovery evidence', 'Данные нагрузочных испытаний и восстановления')} side={measured}
      description={t('220 top-level checks in a dedicated TLS PostgreSQL 19.0 fixture, with a separate exact-release smoke test.', '220 проверок верхнего уровня в выделенном окружении PostgreSQL 19.0 с TLS и отдельная проверка точного релиза.')}>
      <div className="table-scroll"><table className="data-table findings"><thead><tr><th>{t('Measure', 'Показатель')}</th><th>{t('Observed', 'Наблюдение')}</th><th>{t('Scope', 'Условия')}</th></tr></thead>
        <tbody>{findings.slice(0, 4).map(([label, value, scope]) => <tr key={label}><th>{label}</th><td className="mono">{value}</td><td>{scope}</td></tr>)}</tbody></table></div>
      <div className="verification-limits"><h3>{t('Known deviations and unverified behavior', 'Известные отклонения и непроверенное поведение')}</h3>
        {findings.slice(4).map(([label, value, scope]) => <p key={label}><strong>{label} · {value}</strong><br />{scope}</p>)}</div>
      <div className="panel-foot"><a className="text-button" href="./docs/TESTING.md">{t('Testing guide', 'Руководство по тестированию')}<ArrowUpRight size={14} /></a></div>
    </Panel>
  </>
}

export function About({ locale }: { locale: Locale }) {
  const t = tr(locale)
  const boxes = [
    { icon: Braces, title: t('Console', 'Консоль'), desc: t('Shared views, bounded observation and explicit write intent.', 'Общие экраны, ограниченные наблюдения и явные запросы на запись.') },
    { icon: Server, title: t('HTTP API', 'HTTP API'), desc: t('Transactional allocation, queue admission and operation identity.', 'Транзакционное выделение, допуск в очередь и идентичность операций.') },
    { icon: Database, title: 'PostgreSQL', desc: t('Capacity ledger, lifecycle state and durable simulator receipts.', 'Реестр ресурсов, состояние и сохранённые квитанции симулятора.') },
    { icon: Workflow, title: t('Dispatcher + worker', 'Диспетчер и обработчик задач'), desc: t('Durable handoff and fenced asynchronous delivery.', 'Устойчивая передача работы и асинхронное выполнение с токенами владения.') },
  ]
  return <>
    <Panel title={t('Compute Infrastructure Management Platform', 'Платформа управления вычислительной инфраструктурой')}
      description={t('Transactional capacity and asynchronous lifecycle operations for compute instances.', 'Транзакционное управление ресурсами и асинхронный жизненный цикл экземпляров.')}>
      <div className="architecture">{boxes.map(({ icon: Icon, title, desc }) => <div key={title}><Icon size={23} /><h3>{title}</h3><p>{desc}</p></div>)}</div>
    </Panel>
    <div className="below-grid">
      <Panel title={t('Browser simulation', 'Симуляция в браузере')} side={<Provenance source="simulation" t={t} />}><div className="about-body"><Container size={23} /><p>{t('A seeded fixture runs entirely in the tab. Requests, fault switches, virtual time and provider receipts are synthetic. Reset restores the original fixture.', 'Детерминированное окружение работает внутри вкладки. Запросы, сбои, виртуальное время и квитанции провайдера синтетические. Сброс восстанавливает исходные данные.')}</p></div></Panel>
      <Panel title={t('Local Live Console', 'Локальная консоль Live')} side={<Provenance source="live" t={t} />}><div className="about-body"><ShieldCheck size={23} /><p>{t('The local entry uses a fixed loopback proxy. API credentials remain in the local server process. Live begins read-only.', 'Локальная сборка использует фиксированный loopback-прокси. Учётные данные API хранятся в процессе локального сервера. Live начинается в режиме чтения.')}</p><a href="./docs/CONSOLE.md" className="text-button">{t('Local setup', 'Локальный запуск')}<ArrowUpRight size={14} /></a></div></Panel>
    </div>
    <Panel title={t('Reference', 'Справка')}><div className="reference">
      {[['REST API', './docs/openapi.yaml'], [t('Testing', 'Тестирование'), './docs/TESTING.md'], [t('Case study', 'О проекте'), './docs/CASE-STUDY.md'], [t('Architecture', 'Архитектура'), './docs/ARCHITECTURE.md']].map(([label, href]) => <a className="text-button" href={href} key={href}><GitBranch size={14} />{label}<ArrowUpRight size={14} /></a>)}
    </div><div className="detail-content"><dl className="glossary">
      <dt>{t('Reservation', 'Резерв')}</dt><dd>{t('A hold on CPU, memory and storage attached to an explicit node.', 'Удержание CPU, памяти и диска на конкретном узле.')}</dd>
      <dt>{t('Operation', 'Операция')}</dt><dd>{t('A durable identity assigned when a lifecycle request is accepted.', 'Устойчивый идентификатор принятого запроса жизненного цикла.')}</dd>
      <dt>{t('Fence', 'Токен владения')}</dt><dd>{t('A claim generation that prevents stale workers from finalizing an operation.', 'Поколение захвата, которое запрещает заменённым обработчикам завершать операцию.')}</dd>
    </dl></div></Panel>
  </>
}
