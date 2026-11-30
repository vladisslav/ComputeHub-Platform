import * as Dialog from '@radix-ui/react-dialog'
import { Activity, ArrowRight, BarChart3, BookOpen, Box, Braces, ChevronRight, CircleHelp, Command, FlaskConical, LayoutDashboard, Menu, Moon, PackageCheck, Radio, RotateCcw, Route, Server, Signpost, Sun, Workflow, X } from 'lucide-react'
import { lazy, Suspense, useEffect, useState } from 'react'
import { UUID, type Locale, type SimulationControl, type Source } from '../contract'
import { SessionProvider, useHealth, useSession } from './data'
import Dashboard from './Dashboard'
import Inspector, { Operations } from './Inspector'
import { Instances, Nodes, Reservations } from './Resources'
import Explorer from './Explorer'
import Scenarios from './Scenarios'
import { useCommands, type Pending } from './Commands'
import { Notice, tr } from './shared'
import { ResourceForm } from './ResourceForm'
import GettingStarted from './GettingStarted'

// Chart-heavy screens are loaded on navigation to keep the Dashboard entry lean.
const Monitoring = lazy(() => import('./Monitoring'))
const Performance = lazy(() => import('./Evidence').then(module => ({ default: module.Performance })))
const About = lazy(() => import('./Evidence').then(module => ({ default: module.About })))

const navItems = [
  { id: 'dashboard', en: 'Dashboard', ru: 'Обзор', icon: LayoutDashboard, desc: ['Fleet capacity and service health', 'Ресурсы и состояние сервисов'] },
  { id: 'nodes', en: 'Nodes', ru: 'Узлы', icon: Server, desc: ['Node inventory, allocations, and reservations.', 'Узлы, выделенные ресурсы и резервы.'] },
  { id: 'reservations', en: 'Reservations', ru: 'Резервирование ресурсов', icon: PackageCheck, desc: ['Reserve and release resources independently of instances.', 'Создавайте и освобождайте резервы независимо от экземпляров.'] },
  { id: 'instances', en: 'Instances', ru: 'Экземпляры', icon: Box, desc: ['Provisioning and instance lifecycle controls.', 'Создание и управление жизненным циклом экземпляров.'] },
  { id: 'operations', en: 'Operations', ru: 'Операции', icon: Workflow, desc: ['Observe the state of asynchronous changes.', 'Наблюдайте за состоянием асинхронных изменений.'] },
  { id: 'monitoring', en: 'Monitoring', ru: 'Мониторинг', icon: Activity, desc: ['Liveness, readiness, and lifecycle telemetry.', 'Проверки работоспособности и готовности, метрики операций.'] },
  { id: 'getting-started', en: 'Getting Started', ru: 'С чего начать', icon: Signpost, desc: ['Choose a route through the demo and engineering evidence.', 'Выберите маршрут по демо и техническим материалам.'] },
  { id: 'scenarios', en: 'Demo Scenarios', ru: 'Демо-сценарии', icon: FlaskConical, desc: ['Exercise lifecycle guarantees in a deterministic fixture.', 'Проверьте гарантии жизненного цикла в детерминированном окружении.'] },
  { id: 'performance', en: 'Performance & Reliability', ru: 'Производительность', icon: BarChart3, desc: ['Resource ceilings and observed results from recorded test fixtures.', 'Лимиты ресурсов и результаты зафиксированных испытаний.'] },
  { id: 'explorer', en: 'API Explorer', ru: 'Проводник API', icon: Braces, desc: ['Compose typed requests and inspect raw responses.', 'Составляйте типизированные запросы и изучайте ответы.'] },
  { id: 'about', en: 'About & Architecture', ru: 'О проекте', icon: BookOpen, desc: ['System boundaries, terminology, and operator resources.', 'Границы системы, термины и документация.'] },
] as const
export default function Workspace({ locale, theme, toggleLocale, toggleTheme, liveAvailable, switchMode, resetFixture, pendingLiveWrite, scenarioAdapter }: {
  locale: Locale; theme: 'dark' | 'light'; toggleLocale: () => void; toggleTheme: () => void; liveAvailable: boolean; switchMode: (source: Source) => void; resetFixture: () => void; pendingLiveWrite: { current: Pending | undefined }; scenarioAdapter: SimulationControl
}) {
  const t = tr(locale)
  const { adapter, exchange } = useSession()
  const [location, setLocation] = useState(() => window.location.hash)
  const [screenId, scenarioId, routeNode] = location.slice(1).replace(/^\//, '').split('/')
  const detailId = scenarioId && UUID.test(scenarioId) ? scenarioId : undefined
  const initialNode = routeNode && UUID.test(routeNode) ? routeNode : undefined
  const current = navItems.find(item => item.id === screenId) ?? navItems.find(item => item.id === 'dashboard')!
  const screen = current.id
  const [drawer, setDrawer] = useState(false)
  const [resetOpen, setResetOpen] = useState(false)
  const [menu, setMenu] = useState(false)
  const [connected, setConnected] = useState(adapter.source === 'simulation')
  const [checking, setChecking] = useState(adapter.source === 'live')
  const [retry, setRetry] = useState(0)
  const listening = screen === 'dashboard' || screen === 'monitoring'
  const { health, samples, refreshHealth, clearHealth } = useHealth(listening && connected, screen === 'monitoring')
  const openInspector = () => setDrawer(true)
  const commands = useCommands(locale, openInspector, screen, adapter.source === 'live' ? pendingLiveWrite : undefined)
  useEffect(() => {
    const changed = () => { setLocation(window.location.hash); setMenu(false); setDrawer(false); window.scrollTo(0, 0) }
    window.addEventListener('hashchange', changed)
    return () => window.removeEventListener('hashchange', changed)
  }, [])
  useEffect(() => {
    if (!menu) return
    const dismiss = (event: KeyboardEvent) => { if (event.key === 'Escape') setMenu(false) }
    document.addEventListener('keydown', dismiss)
    return () => document.removeEventListener('keydown', dismiss)
  }, [menu])
  useEffect(() => {
    if (adapter.source !== 'live') return
    const control = new AbortController()
    void exchange({ method: 'GET', path: '/health/live' }, control.signal).then(result => {
      if (!control.signal.aborted) { setConnected(!result.transport && result.status === 200 && !!result.body && typeof result.body === 'object' && 'status' in result.body && result.body.status === 'ok'); setChecking(false) }
    }).catch(() => { if (!control.signal.aborted) setChecking(false) })
    return () => control.abort()
  }, [adapter.source, exchange, retry])
  useEffect(() => {
    if (adapter.source === 'live' && connected && health.live?.transport) setConnected(false)
  }, [adapter.source, connected, health.live, retry])
  function navigate(destination: string) {
    window.location.hash = destination
    setLocation(window.location.hash)
  }
  const action = scenarioId === 'new' && (screen === 'nodes' ? 'node' : screen === 'reservations' ? 'reservation' : screen === 'instances' ? 'instance' : undefined)
  const sourceClass = adapter.source === 'simulation' ? 'mode-simulation' : 'mode-live'
  return <div className={'console ' + sourceClass}>
    <a className="skip" href="#main" onClick={event => { event.preventDefault(); document.getElementById('main')?.focus() }}>{t('Skip to content', 'Перейти к содержимому')}</a>
    <header className="topbar">
      <button className="icon-button menu-toggle" onClick={() => setMenu(value => !value)} aria-expanded={menu} aria-label={t('Navigation menu', 'Меню навигации')}><Menu size={20} /></button>
      <a className="brand" href="#portfolio" aria-disabled={commands.modeLocked} onClick={event => { if (commands.modeLocked) event.preventDefault() }}><span className="brand-mark"><Box size={24} strokeWidth={1.8} /></span><span className="brand-name">ComputeHub<small>{t('Infrastructure Console', 'Консоль инфраструктуры')}</small></span></a>
      <div className="topbar-workspace"><Command size={14} /><span>{t('Workspace', 'Пространство')}</span><ChevronRight size={13} /><strong>{current[locale]}</strong></div>
      <div className="topbar-actions">
        {screen === 'scenarios' ? <span className="mode-pill"><span />{t('Guided simulation', 'Демонстрационный сценарий')}</span> : liveAvailable ? <div className="mode-switch" aria-label={t('Data source', 'Источник данных')}>
          <button aria-pressed={adapter.source === 'simulation'} disabled={commands.modeLocked} onClick={() => switchMode('simulation')}><FlaskConical size={14} />{t('Simulation', 'Симуляция')}</button>
          <button aria-pressed={adapter.source === 'live'} disabled={commands.modeLocked} onClick={() => switchMode('live')}><Radio size={14} />Live</button></div>
          : <span className="mode-pill"><span />{t('Browser simulation', 'Симуляция в браузере')}</span>}
        <span className="top-divider" />
        <button className="icon-button language" onClick={toggleLocale} aria-label={t('Switch to Russian', 'Переключить на английский')}>{locale.toUpperCase()}</button>
        <button className="icon-button" onClick={toggleTheme} aria-label={theme === 'dark' ? t('Light theme', 'Светлая тема') : t('Dark theme', 'Тёмная тема')} title={theme === 'dark' ? t('Light theme', 'Светлая тема') : t('Dark theme', 'Тёмная тема')}>{theme === 'dark' ? <Sun size={18} /> : <Moon size={17} />}</button>
        {<button className="icon-button" onClick={openInspector} aria-label={t('Operation details', 'Подробности операции')}><Route size={18} /></button>}
      </div>
    </header>
    <div className="app-layout management-layout">
      <aside className={'rail-nav ' + (menu ? 'open' : '')}>
        <nav aria-label={t('Main navigation', 'Основная навигация')}>
          <div className="nav-title">{t('Infrastructure management', 'Управление инфраструктурой')}</div>
          {navItems.map(({ id, icon: Icon, en, ru }, index) => <div key={id}>
            {index === 6 && <div className="nav-title secondary-title">{t('Engineering & demonstration', 'Инженерия и демонстрация')}</div>}
            <a href={'#' + id} aria-current={id === screen ? 'page' : undefined} onClick={() => setMenu(false)}><Icon size={17} /><span>{locale === 'en' ? en : ru}</span>{id === screen && <ChevronRight size={14} className="nav-caret" />}</a>
          </div>)}
        </nav>
        <div className="nav-bottom">
          <div className="connection-mark"><i className={connected ? 'connected' : ''} /><div><b>{adapter.source === 'simulation' ? t('Browser session', 'Данные этой вкладки') : connected ? t('Live connected', 'Live подключён') : t('Live disconnected', 'Live отключён')}</b><small>{adapter.source === 'simulation' ? t('Cleared on reload', 'Удаляются при перезагрузке') : t('Loopback transport', 'Loopback-транспорт')}</small></div></div>
          {adapter.source === 'simulation' && screen !== 'scenarios' && <button className="text-button quit-reset" onClick={() => setResetOpen(true)}><RotateCcw size={13} />{t('Reset management data', 'Сбросить данные управления')}</button>}
        </div>
      </aside>
      <main id="main" className="workspace" tabIndex={-1}>
        {adapter.source === 'live' && !connected && screen !== 'scenarios' && <Notice>{checking ? t('Checking Live connection…', 'Проверка подключения Live…') : t('The Live backend is unavailable.', 'Сервер Live недоступен.')}
          {!checking && <button className="button secondary small" onClick={() => { clearHealth(); setChecking(true); setRetry(value => value + 1) }}>{t('Reconnect', 'Повторить подключение')}<ArrowRight size={14} /></button>}</Notice>}
        {screen !== 'dashboard' && <div className="workspace-head"><div><div className="overline"><span />{['getting-started', 'scenarios', 'performance', 'about'].includes(screen) ? t('PROJECT', 'ПРОЕКТ') : t('INFRASTRUCTURE', 'ИНФРАСТРУКТУРА')}</div><h1>{current[locale]}</h1><p>{current.desc[locale === 'en' ? 0 : 1]}</p></div></div>}
        {screen !== 'scenarios' && commands.banner}
        {screen === 'dashboard' && <Dashboard enabled={connected} locale={locale} health={health} navigate={navigate} refreshHealth={refreshHealth} node={id => navigate('nodes/' + id)} canWrite={commands.allowed && connected} />}
        {screen === 'nodes' && connected && <Nodes locale={locale} selected={detailId ?? ''} select={id => navigate('nodes/' + id)} commands={commands} />}
        {screen === 'reservations' && connected && <Reservations locale={locale} commands={commands} initialNode={initialNode} initialReservation={detailId} />}
        {screen === 'instances' && connected && <Instances initialInstance={detailId} locale={locale} commands={commands} openInspector={openInspector} />}
        {screen === 'operations' && <Operations locale={locale} openInspector={openInspector} />}
        {screen === 'explorer' && connected && <Explorer locale={locale} commands={commands} />}
        {screen === 'getting-started' && <GettingStarted locale={locale} />}
        {screen === 'scenarios' && <SessionProvider key={scenarioId} adapter={scenarioAdapter} guided>
          <Scenarios initialScenario={scenarioId} locale={locale} switchToDemo={() => {}} inspect={openInspector} />
          <OperationDrawer locale={locale} open={drawer} onOpenChange={setDrawer} />
        </SessionProvider>}
        <Suspense fallback={<p role="status">{t('Loading screen…', 'Загрузка экрана…')}</p>}>
          {screen === 'monitoring' && <Monitoring locale={locale} health={health} samples={samples} refresh={refreshHealth} />}
          {screen === 'performance' && <Performance locale={locale} />}
          {screen === 'about' && <About locale={locale} />}
        </Suspense>
        <footer className="workspace-footer"><span>ComputeHub Console</span><a href="#about"><CircleHelp size={14} />{t('Architecture & reference', 'Архитектура и справка')}</a></footer>
      </main>
    </div>
    {screen !== 'scenarios' && <OperationDrawer locale={locale} open={drawer} onOpenChange={setDrawer} />}
    <Dialog.Root open={resetOpen} onOpenChange={setResetOpen}>
      <Dialog.Portal><Dialog.Overlay className="overlay" /><Dialog.Content className="dialog">
        <Dialog.Title>{t('Reset management data?', 'Сбросить данные управления?')}</Dialog.Title>
        <Dialog.Description>{t('This restores the starting nodes, reserves and instances in your management workspace. Guided scenarios are separate.', 'Узлы, резервы и экземпляры в рабочей области вернутся к исходному состоянию. Демонстрационные сценарии хранят данные отдельно.')}</Dialog.Description>
        <div className="dialog-actions"><Dialog.Close className="button secondary">{t('Cancel', 'Отмена')}</Dialog.Close>
          <button className="button primary" onClick={resetFixture}>{t('Reset management data', 'Сбросить данные управления')}</button></div>
      </Dialog.Content></Dialog.Portal>
    </Dialog.Root>
    {action && connected && commands.allowed && <ResourceForm key={location} kind={action} locale={locale} commands={commands} initialNode={initialNode} close={() => navigate(screen)} />}
    {commands.modal}
    {menu && <button className="mobile-scrim" aria-label={t('Close navigation', 'Закрыть меню')} onClick={() => setMenu(false)}><X size={1} /></button>}
  </div>
}


function OperationDrawer({ locale, open, onOpenChange }: { locale: Locale; open: boolean; onOpenChange: (open: boolean) => void }) {
  const t = tr(locale)
  return <Dialog.Root open={open} onOpenChange={onOpenChange}>
    <Dialog.Portal><Dialog.Overlay className="overlay" /><Dialog.Content className="inspector-sheet">
      <Dialog.Title className="sr-only">{t('Operation details', 'Подробности операции')}</Dialog.Title>
      <Dialog.Description className="sr-only">{t('Review operation history and exchanges.', 'Хронология операции и данные запросов.')}</Dialog.Description>
      <Inspector locale={locale} close={() => onOpenChange(false)} />
    </Dialog.Content></Dialog.Portal>
  </Dialog.Root>
}
