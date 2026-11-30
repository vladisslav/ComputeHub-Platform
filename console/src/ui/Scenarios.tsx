import { ArrowRight, Check, Circle, CircleX, FlaskConical, Play, RotateCcw, SkipForward, Square } from 'lucide-react'
import { useEffect, useRef, useState } from 'react'
import type { Locale, ScenarioContext, ScenarioStepResult, SimulationControl } from '../contract'
import { scenarios } from '../scenarios'
import { useSession } from './data'
import { Panel, Provenance, tr } from './shared'
import { scenarioGuide } from './scenario-guide'
import './guide-refinement.css'

export default function Scenarios({ locale, switchToDemo, inspect, initialScenario }: {
  locale: Locale; switchToDemo?: () => void; inspect: () => void; initialScenario?: string
}) {
  const t = tr(locale)
  const { adapter, exchange, resetSimulation, selected: operation, traces } = useSession()
  const selected = Math.max(0, scenarios.findIndex(scenario => scenario.id === initialScenario))
  const [results, setResults] = useState<ScenarioStepResult[]>([])
  const [working, setWorking] = useState(false)
  const [cancelled, setCancelled] = useState(false)
  const [runningStep, setRunningStep] = useState<number>()
  const controller = useRef<AbortController | undefined>(undefined)
  const data = useRef<ScenarioContext['state']>({})
  const scenario = scenarios[selected]
  const guide = scenarioGuide[scenario.id]
  const simulation = adapter.source === 'simulation'
  const failed = results.some(result => !result.pass)
  const complete = !failed && !cancelled && results.length === scenario.steps.length
  const checksPassed = results.filter(result => result.pass).length
  useEffect(() => () => controller.current?.abort(), [])
  function cancel() {
    controller.current?.abort()
    controller.current = undefined
    setWorking(false)
    setRunningStep(undefined)
  }
  function reset() {
    cancel()
    data.current = {}
    setResults([])
    setCancelled(false)
    resetSimulation()
  }
  async function run(auto: boolean) {
    if (!simulation || controller.current || (!auto && cancelled)) return
    let index = results.length
    if (auto || index === 0) {
      reset()
      index = 0
    }
    const next = new AbortController()
    controller.current = next
    const context = { adapter: adapter as SimulationControl, state: data.current, exchange }
    setWorking(true)
    try {
      while (index < scenario.steps.length && !next.signal.aborted) {
        setRunningStep(index)
        const step = scenario.steps[index]
        let result: ScenarioStepResult
        try { result = await step.run(context, next.signal) }
        catch {
          result = { actual: { en: 'The step was interrupted or the simulation did not respond.', ru: 'Шаг прерван или симулятор не ответил.' }, pass: false }
        }
        if (next.signal.aborted) return
        setResults(current => [...current, result])
        index++
        if (!auto || !result.pass || index === scenario.steps.length) break
        // Let the operator cancel before the next simulated mutation.
        await new Promise<void>(resolve => window.setTimeout(resolve, 180))
      }
    } finally {
      if (controller.current === next) cancel()
    }
  }
  return <>
    <div className="tour-strip"><FlaskConical size={18} /><div><strong>{t('Engineering scenarios', 'Инженерные сценарии')}</strong>
      <span>{t('Scenarios use their own demonstration data.', 'У сценариев отдельный набор демонстрационных данных.')}</span></div>
      <a className="text-button" href="#getting-started">{t('Getting Started', 'С чего начать')}<ArrowRight size={14} /></a></div>
    <div className="scenario-grid">
      <Panel title={t('Scenario library', 'Библиотека сценариев')} side={<Provenance source="simulation" t={t} />}>
        <div className="scenario-list">{scenarios.map((item, index) => <button key={item.id} data-testid={'select-scenario-' + item.id} aria-pressed={index === selected} onClick={() => {
          if (index === selected) return
          if (simulation) reset()
          window.location.hash = 'scenarios/' + item.id
        }}><span className="scenario-index">{String(index + 1).padStart(2, '0')}</span><span>{scenarioGuide[item.id].title[locale]}</span><ArrowRight size={14} /></button>)}</div>
      </Panel>
      <Panel title={guide.title[locale]} side={<Provenance source="simulation" t={t} />}>
        <dl className="scenario-guide">
          <div><dt>{t('Problem', 'Практическая задача')}</dt><dd>{guide.problem[locale]}</dd></div>
          <div><dt>{t('Starting conditions', 'Исходные условия')}</dt><dd>{guide.setup[locale]}</dd></div>
          <div><dt>{t('What happens', 'Что сделаем')}</dt><dd>{guide.action[locale]}</dd></div>
          <div><dt>{t('Expected outcome', 'Ожидаемый результат')}</dt><dd>{guide.outcome[locale]}</dd></div>
          <div><dt>{t('Why it matters', 'Почему это важно')}</dt><dd>{guide.importance[locale]}</dd></div>
          {simulation && <div><dt>{t('Try it', 'Как запустить')}</dt><dd>{t('Run everything at once or use Next step. Reset affects this scenario only.', 'Запустите всё сразу или нажимайте «Следующий шаг». Сброс затронет только этот сценарий.')}</dd></div>}
        </dl>
        <details className="scenario-technical"><summary>{t('How the system works', 'Как это устроено')}</summary><p>{guide.technical[locale]}</p></details>
        <div className="scenario-controls">
          {simulation ? <><button className="button primary" onClick={() => { void run(true) }} disabled={working}><Play size={15} />{t('Run scenario', 'Запустить сценарий')}</button>
            <button className="button secondary" onClick={() => { void run(false) }} disabled={working || complete || failed || cancelled}><SkipForward size={15} />{t('Next step', 'Следующий шаг')}</button>
            {working && <button className="button secondary" onClick={() => { cancel(); setCancelled(true) }}><Square size={14} />{t('Cancel', 'Отменить выполнение')}</button>}
            <button className="button secondary" onClick={reset}><RotateCcw size={15} />{t('Reset', 'Сбросить')}</button>
            {!!traces.length && <button className="button secondary" onClick={inspect}>{operation ? t('Operation details', 'Подробности операции') : t('Technical details', 'Технические подробности')}<ArrowRight size={14} /></button>}
          </> : <button className="button secondary" onClick={switchToDemo}>{t('Switch to browser simulation', 'Перейти к симуляции в браузере')}<ArrowRight size={14} /></button>}
        </div>
        <div className={'scenario-conclusion' + (failed ? ' failed' : complete ? ' passed' : '')}>
          <div className="panel-foot" role="status"><strong>{checksPassed}/{scenario.steps.length} {t('checks passed', 'проверок пройдено')}</strong>
            {complete && <span>{t('Scenario complete', 'Сценарий завершён')}</span>}
            {failed && <span>{t('Check failed', 'Проверка не пройдена')}</span>}
            {cancelled && <span>{t('Cancelled', 'Выполнение отменено')}</span>}
          </div>
          {complete && <p>{guide.success[locale]}</p>}
          {failed && <p>{t('The observed outcome differed from the expected result. Review the failed step.', 'Фактический результат отличается от ожидаемого. Откройте подробности непройденного шага.')}</p>}
          {cancelled && <p>{t('Partial results are shown. Run or reset the scenario to start over.', 'Показаны результаты выполненных шагов. Запустите или сбросьте сценарий, чтобы начать заново.')}</p>}
        </div>
        <ol className="scenario-steps" aria-label={t('Scenario steps', 'Шаги сценария')}>
          {scenario.steps.map((step, index) => {
            const result = results[index]
            const Icon = result ? result.pass ? Check : CircleX : runningStep === index ? Play : Circle
            return <li key={index} data-testid={'scenario-step-' + index} className={result ? result.pass ? 'passed' : 'failed' : runningStep === index ? 'working' : ''}>
              <div className="step-marker"><Icon size={15} /></div><div><h3>{stepTitle(step.title[locale], locale)}
                {result && <span className="sr-only"> — {result.pass ? t('Passed', 'Проверка пройдена') : t('Failed', 'Проверка не пройдена')}</span>}</h3>
                <details className="scenario-step-details"><summary>{t('Expected and observed details', 'Ожидаемый и фактический результат')}</summary>
                  <p>{step.explanation[locale]}</p>
                  <dl><div><dt>{t('Expected', 'Ожидается')}</dt><dd>{step.expected[locale]}</dd></div>
                    {result && <div className="step-actual"><dt>{t('Actual', 'Получено')}</dt><dd>{result.actual[locale]}</dd></div>}</dl>
                </details>
              </div>
            </li>
          })}
        </ol>
      </Panel>
    </div>
  </>
}

function stepTitle(value: string, locale: Locale) {
  if (locale !== 'ru') return value
  const labels: Record<string, string> = {
    'Записать квитанцию провайдера': 'Сохранить подтверждение выполнения',
    'Прервать работу воркера': 'Прервать работу обработчика задач',
    'Повторно взять задание и сверить квитанцию': 'Завершить задачу после сбоя',
    'Отправить конкурирующие резервации': 'Отправить два запроса на резерв',
    'Подтвердить один эффект и одно выделение': 'Проверить, что ресурсы выделены один раз',
    'Зафиксировать исходную ёмкость': 'Проверить доступные ресурсы',
  }
  return labels[value] ?? value
}
