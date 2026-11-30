import { createContext, useCallback, useContext, useEffect, useRef, useState, type ReactNode } from 'react'
import { QueryClient, QueryClientProvider, useInfiniteQuery, useQuery } from '@tanstack/react-query'
import { isTerminal, succeeded, UUID, type Action, type Adapter, type ApiReply, type ApiRequest, type Operation, type Page, type Trace, type SimulationControl } from '../contract'
import { actionFromRequest } from './action-feedback'
import { acceptedOperation, OperationWatch } from './operation-watch'

type Session = {
  adapter: Adapter
  exchange: Adapter['exchange']
  traces: Trace[]
  known: string[]
  selected: string
  select: (id: string) => void
  history: Record<string, Operation[]>
  acknowledged: Record<string, { action: Action; name?: string }>
  timedOut: string[]
  recheck: (id: string) => void
  refresh: () => Promise<void>
  resetSimulation: () => void
}
const Context = createContext<Session | null>(null)
export const useSession = () => {
  const session = useContext(Context)
  if (!session) throw new Error('A console session is required')
  return session
}
export function SessionProvider({ adapter, children, guided = false }: { adapter: Adapter; children: ReactNode; guided?: boolean }) {
  // A fresh query client owns all observations for one adapter generation.
  const [client] = useState(() => new QueryClient({ defaultOptions: { queries: { retry: false, refetchOnWindowFocus: false, staleTime: 1500 } } }))
  const [traces, setTraces] = useState<Trace[]>([])
  const [fixtureIds] = useState(() => adapter.source === 'simulation' && !guided
    ? [...new Set((adapter as SimulationControl).events().slice().reverse().flatMap(event => event.operationId ? [event.operationId] : []))].slice(0, 5) : [])
  const [known, setKnown] = useState<string[]>(fixtureIds)
  const [selected, setSelected] = useState(fixtureIds[0] ?? '')
  const [history, setHistory] = useState<Record<string, Operation[]>>({})
  const [acknowledged, setAcknowledged] = useState<Session['acknowledged']>({})
  const [timedOut, setTimedOut] = useState<string[]>([])
  const [watch] = useState(() => new OperationWatch())
  const sequence = useRef(0)
  const epoch = useRef(0)
  const mounted = useRef(true)
  useEffect(() => { mounted.current = true; return () => { mounted.current = false; void client.cancelQueries() } }, [client])
  const refresh = useCallback(async () => {
    await client.invalidateQueries({ predicate: query => ['nodes', 'instances', 'reservations'].some(part => String(query.queryKey[0]).startsWith('/v1/' + part)) })
  }, [client])
  const select = useCallback((id: string) => {
    setSelected(id)
    setKnown(current => current.includes(id) ? current : [id, ...current])
  }, [])
  const resetSimulation = useCallback(() => {
    if (adapter.source !== 'simulation') return
    epoch.current++
    void client.cancelQueries()
    watch.clear()
    setTimedOut([])
    const simulation = adapter as SimulationControl
    simulation.reset()
    setTraces([]); setHistory({}); setAcknowledged({}); setKnown([]); setSelected('')
    void client.resetQueries()
  }, [adapter, client, watch])
  const exchange = useCallback<Adapter['exchange']>(async (request, signal) => {
    const startedAt = epoch.current
    const result = await adapter.exchange(request, signal)
    if (!mounted.current || startedAt !== epoch.current || signal?.aborted) return result
    const trace = { id: ++sequence.current, request, reply: result, observedAt: Date.now() }
    setTraces(current => [trace, ...current].slice(0, 100))
    if (request.method !== 'GET' && !result.transport && succeeded(result)) void refresh()
    const accepted = acceptedOperation(result)
    if (accepted) {
      const name = request.body && typeof request.body === 'object' && 'name' in request.body && typeof request.body.name === 'string' ? request.body.name : undefined
      setAcknowledged(current => current[accepted.operation_id] ? current : { ...current, [accepted.operation_id]: { action: actionFromRequest(request), name } })
      if (!guided) watch.track(accepted.operation_id, Date.now())
      select(accepted.operation_id)
    }
    if (request.path.startsWith('/v1/operations/') && succeeded(result)) {
      const next = result.body as Operation
      if (next?.id && next.id === request.path.split('/').at(-1)) {
        setHistory(current => {
          const previous = current[next.id] ?? []
          const last = previous.at(-1)
          if (last?.status === next.status && last.attempts === next.attempts && last.error_code === next.error_code) return current
          return { ...current, [next.id]: [...previous, next].slice(-40) }
        })
        watch.observe(next)
        if (isTerminal(next.status)) void refresh()
      }
    }
    return result
  }, [adapter, select, refresh, guided, watch])
  const recheck = useCallback((id: string) => {
    if (!UUID.test(id)) return
    if (guided) {
      void exchange({ method: 'GET', path: '/v1/operations/' + id })
      return
    }
    watch.track(id, Date.now(), true)
    setTimedOut(current => current.filter(value => value !== id))
  }, [watch, guided, exchange])
  useEffect(() => {
    if (guided) return
    let request: AbortController | undefined
    const pulse = async () => {
      if (document.hidden || request) return
      const now = Date.now()
      const expired = watch.expired(now)
      setTimedOut(current => current.length === expired.length && current.every((id, i) => id === expired[i]) ? current : expired)
      if (adapter.source === 'simulation' && watch.hasActive(now)) (adapter as SimulationControl).tick()
      const id = watch.take(now)
      if (!id) return
      const controller = new AbortController()
      request = controller
      try { await exchange({ method: 'GET', path: '/v1/operations/' + id }, controller.signal) }
      catch { /* The last observation remains valid when a read fails. */ }
      finally { if (request === controller) request = undefined }
    }
    const timer = window.setInterval(() => void pulse(), 1000)
    const visibility = () => { if (document.hidden) request?.abort(); else void pulse() }
    document.addEventListener('visibilitychange', visibility)
    return () => {
      window.clearInterval(timer)
      document.removeEventListener('visibilitychange', visibility)
      request?.abort()
    }
  }, [adapter, exchange, guided, watch])
  return <QueryClientProvider client={client}><Context.Provider value={{ adapter, exchange, traces, known, selected, select, history, acknowledged, timedOut, recheck, refresh, resetSimulation }}>
    {children}
  </Context.Provider></QueryClientProvider>
}
export function usePage<T>(path: string, filters: Record<string, string> = {}, enabled = true, limit = 20) {
  const { exchange } = useSession()
  const query = useInfiniteQuery({
    queryKey: [path, filters, limit], enabled, initialPageParam: '',
    queryFn: async ({ pageParam, signal }) => {
      const reply = await exchange({ method: 'GET', path, query: { limit: String(limit), ...filters, ...(pageParam ? { after: pageParam } : {}) } }, signal)
      const page = succeeded(reply) ? reply.body as Page<T> : undefined
      return { page: page && Array.isArray(page.items) ? page : undefined, reply }
    },
    getNextPageParam: result => result.page?.next_cursor || undefined,
  })
  return { ...query, items: query.data?.pages.flatMap(result => result.page?.items ?? []) ?? [], reply: query.data?.pages.at(-1)?.reply }
}
export function useResource<T>(path: string, enabled = true) {
  const { exchange } = useSession()
  return useQuery({
    queryKey: [path], enabled,
    queryFn: async ({ signal }) => {
      const reply = await exchange({ method: 'GET', path }, signal)
      return { reply, record: succeeded(reply) ? reply.body as T : undefined }
    },
  })
}
type Health = { live?: ApiReply; ready?: ApiReply; metrics?: ApiReply }
export type Sample = { at: number; values: Record<string, number | undefined> }
export function parseMetrics(body: unknown): Record<string, number> {
  if (typeof body !== 'string') return {}
  const values: Record<string, number> = {}
  for (const line of body.split('\n')) {
    const entry = /^([a-zA-Z_:][a-zA-Z0-9_:]*(?:\{[^}]*\})?)\s+([^\s]+)(?:\s+\d+)?$/.exec(line)
    if (entry && Number.isFinite(Number(entry[2]))) values[entry[1]] = Number(entry[2])
  }
  return values
}
export function useHealth(active: boolean, diagnostics: boolean) {
  const { exchange } = useSession()
  const [health, setHealth] = useState<Health>({})
  const [samples, setSamples] = useState<Sample[]>([])
  const refresh = useRef<() => void>(() => {})
  useEffect(() => {
    if (!active) return
    let obsolete = false
    let diagnosticBusy = false
    let livenessBusy = false
    const controller = new AbortController()
    const observe = async (key: keyof Health, path: string) => {
      const isDiagnostic = key !== 'live'
      if (obsolete || document.hidden || (isDiagnostic ? diagnosticBusy : livenessBusy)) return
      if (isDiagnostic) diagnosticBusy = true
      else livenessBusy = true
      try {
        const reply = await exchange({ method: 'GET', path }, controller.signal)
        if (obsolete) return
        setHealth(current => ({ ...current, [key]: reply }))
        if (key === 'metrics') setSamples(current => [...current, { at: Date.now(), values: parseMetrics(reply.body) }].slice(-60))
      } catch {
        // An aborted or thrown exchange supplies no observed HTTP status.
      } finally {
        if (isDiagnostic) diagnosticBusy = false
        else livenessBusy = false
      }
    }
    refresh.current = () => {
      void observe('live', '/health/live')
      void observe('ready', '/health/ready').then(() => { if (diagnostics) return observe('metrics', '/metrics') })
    }
    void observe('live', '/health/live')
    void observe('ready', '/health/ready')
    const live = window.setInterval(() => void observe('live', '/health/live'), 5000)
    const ready = window.setInterval(() => void observe('ready', '/health/ready'), 10000)
    const metric = diagnostics ? window.setTimeout(() => {
      void observe('metrics', '/metrics')
    }, 1500) : 0
    const metrics = diagnostics ? window.setInterval(() => void observe('metrics', '/metrics'), 15000) : 0
    const wake = () => { if (!document.hidden) refresh.current() }
    document.addEventListener('visibilitychange', wake)
    return () => {
      obsolete = true
      controller.abort()
      document.removeEventListener('visibilitychange', wake)
      window.clearInterval(live)
      window.clearInterval(ready)
      window.clearTimeout(metric)
      window.clearInterval(metrics)
      refresh.current = () => {}
    }
  }, [active, diagnostics, exchange])
  return { health, samples, refreshHealth: () => refresh.current(), clearHealth: () => setHealth({}) }
}
