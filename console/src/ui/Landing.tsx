import { Activity, ArrowDown, ArrowRight, BookOpen, Box, Braces, Database, ExternalLink, GitBranch, Layers, Moon, Server, ShieldCheck, Sun } from 'lucide-react'
import { useEffect } from 'react'
import type { Locale } from '../contract'
import { tr } from './shared'
import './guide-refinement.css'

const asset = (path: string) => import.meta.env.BASE_URL + path
const release = 'https://github.com/users/vladisslav/packages/container/package/computehub'

type Props = {
  hash: string
  locale: Locale
  theme: 'light' | 'dark'
  toggleLocale: () => void
  toggleTheme: () => void
}

export default function Landing({ hash, locale, theme, toggleLocale, toggleTheme }: Props) {
  const t = tr(locale)
  const github = __COMPUTEHUB_REPOSITORY_URL__ || release

  useEffect(() => {
    if (hash.startsWith('#portfolio-') || hash.startsWith('#overview-')) {
      document.getElementById(hash.slice(1).replace(/^overview-/, 'portfolio-'))?.scrollIntoView()
    }
    else window.scrollTo(0, 0)
  }, [hash])

  const features = [
    { icon: Server, title: t('Capacity and inventory', 'Узлы и вычислительные ресурсы'), body: t('Register compute nodes and track free vCPU, memory and disk. PostgreSQL serializes competing allocations on each node.', 'Регистрируйте узлы и отслеживайте свободные vCPU, память и диск. PostgreSQL обрабатывает конкурирующие запросы к одному узлу последовательно.') },
    { icon: Layers, title: t('Asynchronous lifecycle', 'Асинхронный жизненный цикл'), body: t('Provision, start, reboot, stop and remove instances. Follow each accepted request to its terminal operation state.', 'Создавайте, запускайте, перезагружайте, останавливайте и удаляйте экземпляры. Отслеживайте результат каждого принятого запроса.') },
    { icon: ShieldCheck, title: t('Retries and fault recovery', 'Повторы и восстановление'), body: t('Stable operation IDs, a transactional outbox and durable simulator receipts let workers reconcile interrupted work.', 'Стабильные идентификаторы операций, Transactional Outbox и сохранённые подтверждения позволяют обработчикам продолжать прерванную работу.') },
    { icon: Activity, title: t('Bounded work and visibility', 'Контроль нагрузки и наблюдаемость'), body: t('Bounded database admission protects HTTP responsiveness. Separate health checks and protected metrics expose service and database behavior.', 'Ограниченный допуск к БД помогает сохранять отзывчивость HTTP. Раздельные health checks и защищённые метрики показывают состояние сервиса и БД.') },
  ]
  const nav = [[t('Architecture', 'Архитектура'), 'architecture'], [t('Results', 'Результаты'), 'results'], [t('Resources', 'Документация'), 'resources']]
  return <div id="portfolio" className="portfolio console">
    <a className="skip" href="#portfolio-main" onClick={event => { event.preventDefault(); document.getElementById('portfolio-main')?.focus() }}>{t('Skip to content', 'Перейти к содержимому')}</a>
    <header className="portfolio-header">
      <div className="portfolio-header-inner">
        <a className="brand" href="#home"><span className="brand-mark"><Box size={23} strokeWidth={1.8} /></span><span className="brand-name">ComputeHub</span></a>
        <nav aria-label={t('Project navigation', 'Разделы проекта')}>
          {nav.map(([label, id]) => <a key={id} href={'#overview-' + id}>{label}</a>)}
        </nav>
        <div className="portfolio-controls">
          <button className="icon-button language" onClick={toggleLocale} aria-label={t('Switch to Russian', 'Переключить на английский')}>{locale.toUpperCase()}</button>
          <button className="icon-button" onClick={toggleTheme} aria-label={theme === 'dark' ? t('Light theme', 'Светлая тема') : t('Dark theme', 'Тёмная тема')} title={theme === 'dark' ? t('Light theme', 'Светлая тема') : t('Dark theme', 'Тёмная тема')}>{theme === 'dark' ? <Sun size={18} /> : <Moon size={18} />}</button>
          <a className="portfolio-github" aria-label={__COMPUTEHUB_REPOSITORY_URL__ ? t('Source on GitHub', 'Исходный код на GitHub') : t('Container image on GHCR', 'Контейнерный образ в GHCR')} href={github} target="_blank" rel="noreferrer"><GitBranch size={16} /><span>{__COMPUTEHUB_REPOSITORY_URL__ ? 'GitHub' : 'GHCR'}</span><ExternalLink size={13} /></a>
        </div>
      </div>
    </header>
    <main id="portfolio-main" tabIndex={-1}>
      <section className="portfolio-hero" aria-labelledby="portfolio-title">
        <div className="portfolio-width portfolio-hero-layout">
          <div className="portfolio-intro">
            <h1 id="portfolio-title">ComputeHub</h1>
            <p className="portfolio-tagline">Compute Infrastructure<br className="portfolio-break" /> Management Platform</p>
            <p className="portfolio-hint"><strong>{t('Current version: v0.1.0', 'Текущая версия: v0.1.0')}</strong> · {t('Project status: Active development', 'Статус проекта: активная разработка')}</p>
            <p className="portfolio-lede">{t('ComputeHub allocates compute resources and tracks instance operations. Built with Perl, Mojolicious and PostgreSQL, it keeps resource accounting consistent under contention and recovers interrupted work.', 'ComputeHub распределяет вычислительные ресурсы и отслеживает операции с экземплярами. Платформа на Perl, Mojolicious и PostgreSQL ведёт согласованный учёт ресурсов при одновременных запросах и восстанавливает прерванные задачи.')}</p>
            <div className="portfolio-actions">
              <a className="button primary" href="#getting-started">{t('Open Interactive Demo', 'Открыть интерактивное демо')}<ArrowRight size={18} /></a>
              <a className="portfolio-inline-link" href="#overview-architecture">{t('See the architecture', 'Смотреть архитектуру')}<ArrowDown size={16} /></a>
            </div>
            <p className="portfolio-hint">{t('Manage demo infrastructure or run six guided scenarios.', 'Управляйте демонстрационной инфраструктурой или пройдите шесть сценариев.')}</p>
          </div>
          <figure className="portfolio-console-preview">
            <div className="portfolio-preview-title"><span><Box size={15} />ComputeHub Console</span><span className="portfolio-preview-source"><i />{t('Browser simulation', 'Симуляция в браузере')}</span></div>
            <img src={asset("docs/screenshots/" + locale + "/dashboard.png")} width={1920} height={1080} alt={t('Console dashboard with quick actions and resource allocations', 'Панель Console с быстрыми действиями и распределением ресурсов')} fetchPriority="high" />
            <figcaption>{t('Dashboard · actual interface with seeded data', 'Обзор с демонстрационными данными')}</figcaption>
          </figure>
        </div>
      </section>
      <section className="portfolio-evidence" id="portfolio-results" aria-labelledby="portfolio-results-title">
        <div className="portfolio-width">
          <div className="portfolio-section-lead"><h2 id="portfolio-results-title">{t('Verification at a glance', 'Результаты проверок')}</h2><a className="portfolio-inline-link" href={asset('docs/TESTING.md')}>{t('Read the test results', 'Открыть результаты испытаний')}<ArrowRight size={16} /></a></div>
          <dl className="portfolio-stats">
            <div><dt>{t('Unit and HTTP tests', 'Модульные и HTTP-тесты')}</dt><dd>445</dd></div>
            <div><dt>{t('PostgreSQL integration checks', 'Интеграционные проверки PostgreSQL')}</dt><dd>125</dd></div>
            <div><dt>{t('VPS reliability checks', 'Проверки надёжности на VPS')}</dt><dd>220</dd><dd className="portfolio-stat-note">{t('Top-level checks across four suites', 'Проверки верхнего уровня в четырёх наборах')}</dd></div>
            <div><dt>{t('Liveness check p95', 'Проверка работоспособности, p95')}</dt><dd>{t('9.9 ms', '9,9 мс')}</dd><dd className="portfolio-stat-note">{t('75 probes in the mixed workload', '75 проб при смешанной нагрузке')}</dd></div>
          </dl>
          <p className="portfolio-evidence-note">{t('In a mixed workload at 5 offered requests/s, 300 of 300 API requests met their route targets. Measurements come from a co-located Linux test environment with PostgreSQL 19.0 and TLS.', 'При смешанной нагрузке в 5 запросов/с все 300 запросов уложились в нормативы своих маршрутов. Измерения получены на изолированном Linux-хосте с PostgreSQL 19.0 и TLS.')}</p>
          <dl className="portfolio-container-limits"><dt>{t('Configured container limits', 'Настроенные лимиты контейнеров')}</dt>
            <dd><strong>{t('512 MiB + 1 vCPU', '512 МиБ и 1 vCPU')}</strong>{t('Three services, excluding PostgreSQL', 'Три сервиса без PostgreSQL')}</dd></dl>
        </div>
      </section>
      <section className="portfolio-width portfolio-section" id="portfolio-features">
        <h2>{t('Engineering capabilities', 'Инженерные возможности')}</h2>
        <div className="portfolio-feature-list">{features.map(({ icon: Icon, title, body }) => <article key={title}><Icon size={24} /><div><h3>{title}</h3><p>{body}</p></div></article>)}</div>
      </section>
      <section className="portfolio-width portfolio-section portfolio-architecture" id="portfolio-architecture">
        <div className="portfolio-architecture-copy"><h2>{t('Durable state and delivery', 'Надёжное состояние и доставка')}</h2>
          <p>{t('The API commits the operation and its delivery intent together. Dispatcher hands work to Minion. The worker checks its lease and fencing token, then reconciles the simulated provider effect before finalization.', 'API фиксирует операцию и намерение доставки одной транзакцией. Dispatcher передаёт задачу Minion. Обработчик проверяет право на выполнение и сверяет результат симулятора перед завершением.')}</p>
          <a className="portfolio-inline-link" href={asset('docs/ARCHITECTURE.md')}>{t('Read the architecture', 'Читать об архитектуре')}<ArrowRight size={16} /></a>
        </div>
        <div className="portfolio-diagram" aria-label={t('API, state and delivery sequence', 'Цепочка API, состояния и доставки')}>
          <div><Braces size={20} /><strong>Console / REST</strong><span>{t('Request and operation ID', 'Запрос и ID операции')}</span></div>
          <ArrowDown size={20} className="portfolio-diagram-arrow" aria-hidden="true" />
          <div><Database size={20} /><strong>PostgreSQL</strong><span>{t('Transaction + outbox', 'Транзакция и outbox')}</span></div>
          <ArrowDown size={20} className="portfolio-diagram-arrow" aria-hidden="true" />
          <div><Layers size={20} /><strong>Dispatcher / Minion</strong><span>{t('Delivery and fenced execution', 'Доставка и исполнение с fencing')}</span></div>
        </div>
      </section>
      <section className="portfolio-width portfolio-section" id="portfolio-console">
        <div className="portfolio-section-lead"><h2>ComputeHub Console</h2><a className="portfolio-inline-link" href="#getting-started">{t('Choose a demo route', 'Выбрать маршрут демонстрации')}<ArrowRight size={16} /></a></div>
        <p className="portfolio-console-text">{t('Interactive Demo runs on synthetic data. Live Console connects locally to the existing REST API, whose provider simulates instance effects. Performance & Reliability displays historical measurements.', 'Interactive Demo работает на синтетических данных. Live Console подключается локально к REST API, провайдер которого симулирует действия над экземплярами. Раздел Performance & Reliability показывает исторические измерения.')}</p>
        <div className="portfolio-gallery">{([
          ['demo-scenarios', '#scenarios', t('Guided scenarios', 'Пошаговые сценарии')],
          ['performance-reliability', '#performance', t('Performance and reliability', 'Производительность и надёжность')],
        ] as const).map(([name, href, label]) => <a key={name} href={href}>
          <figure><img src={asset(`docs/screenshots/${locale}/${name}.png`)} width={1920} height={1080} alt="" loading="lazy" /><figcaption>{label}<ArrowRight size={17} /></figcaption></figure>
        </a>)}</div>
      </section>
      <footer id="portfolio-resources" className="portfolio-footer">
        <div className="portfolio-width">
          <h2>{t('Technical resources', 'Техническая документация')}</h2>
          <nav aria-label={t('Technical resources', 'Техническая документация')}>
            <a href={github} target="_blank" rel="noreferrer"><GitBranch size={17} />{__COMPUTEHUB_REPOSITORY_URL__ ? t('Source on GitHub', 'Исходный код на GitHub') : t('Container image on GHCR', 'Контейнерный образ в GHCR')}<ExternalLink size={14} /></a>
            <a href={asset('docs/ARCHITECTURE.md')}><BookOpen size={17} />{t('Architecture', 'Архитектура')}</a>
            <a href={asset('docs/TESTING.md')}><Activity size={17} />{t('Test results', 'Результаты испытаний')}</a>
            <a href={asset('docs/CASE-STUDY.md')}><ShieldCheck size={17} />{t('Case study', 'Инженерный разбор')}</a>
            <a href={asset('docs/openapi.yaml')}><Braces size={17} />{t('API reference', 'Справочник API')}</a>
          </nav>
        </div>
      </footer>
    </main>
  </div>
}
