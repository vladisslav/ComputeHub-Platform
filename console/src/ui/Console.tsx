import { lazy, Suspense, useEffect, useRef, useState } from 'react'
import type { Adapter, Locale, SimulationControl, Source } from '../contract'
import { SimulationAdapter } from '../simulation'
import type { Pending } from './Commands'
import Landing from './Landing'
import './console.css'
import './portfolio.css'

const Workspace = lazy(() => import('./Workspace'))
const Session = lazy(() => import('./data').then(module => ({ default: module.SessionProvider })))

const readPreference = (key: string) => { try { return localStorage.getItem('computehub-' + key) } catch { return null } }
const writePreference = (key: string, value: string) => { try { localStorage.setItem('computehub-' + key, value) } catch { /* Preference persistence is optional. */ } }
export default function Console({ simulation, live }: { simulation: SimulationControl; live?: Adapter }) {
  const [hash, setHash] = useState(() => window.location.hash)
  useEffect(() => {
    const onHashChange = () => setHash(window.location.hash)
    window.addEventListener('hashchange', onHashChange)
    return () => window.removeEventListener('hashchange', onHashChange)
  }, [])
  const [mode, setMode] = useState<Source>('simulation')
  const [locale, setLocale] = useState<Locale>(() => readPreference('locale') === 'ru' ? 'ru' : 'en')
  const [theme, setTheme] = useState<'light' | 'dark'>(() => {
    const preference = readPreference('theme')
    return preference === 'dark' || preference === 'light' ? preference : matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light'
  })
  const [scenarioAdapter] = useState(() => new SimulationAdapter())
  const [generation, setGeneration] = useState(0)
  const pendingLiveWrite = useRef<Pending | undefined>(undefined)
  const switchMode = (target: Source) => {
    if (target === mode || (target === 'live' && !live)) return
    setMode(target)
    setGeneration(value => value + 1)
  }
  const [workspaceOpened, setWorkspaceOpened] = useState(false)
  const portfolio = /^(?:#home|#(?:overview|portfolio)(?:-(?:features|architecture|results|console|resources))?)$/.test(hash) || !hash
  useEffect(() => { if (!portfolio) setWorkspaceOpened(true) }, [portfolio])
  useEffect(() => { document.documentElement.lang = locale }, [locale])
  useEffect(() => { document.documentElement.dataset.theme = theme }, [theme])
  const toggleLocale = () => {
    const next = locale === 'en' ? 'ru' : 'en'
    setLocale(next)
    writePreference('locale', next)
  }
  const toggleTheme = () => {
    const next = theme === 'dark' ? 'light' : 'dark'
    setTheme(next)
    writePreference('theme', next)
  }
  const adapter = mode === 'live' && live ? live : simulation
  return <>
    {portfolio && <Landing hash={hash} locale={locale} theme={theme} toggleLocale={toggleLocale} toggleTheme={toggleTheme} />}
    {(!portfolio || workspaceOpened) && <Suspense fallback={portfolio ? null : <p className="portfolio-loading" role="status">{locale === 'en' ? 'Opening Console…' : 'Открывается Console…'}</p>}>
      <Session key={mode + generation} adapter={adapter}>
        {!portfolio && <Workspace locale={locale} theme={theme} toggleLocale={toggleLocale} toggleTheme={toggleTheme}
          scenarioAdapter={scenarioAdapter} liveAvailable={Boolean(live)} switchMode={switchMode} pendingLiveWrite={pendingLiveWrite}
          resetFixture={() => { simulation.reset(); setGeneration(value => value + 1) }} />}
      </Session>
    </Suspense>}
  </>
}
