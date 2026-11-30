import type { Plugin } from 'vite'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'

const documents = ['CONSOLE.md', 'TESTING.md', 'CASE-STUDY.md', 'ARCHITECTURE.md', 'DEPLOYMENT.md', 'ROADMAP.md', 'DEMO.md', 'openapi.yaml']
const diagrams = ['architecture', 'instance-lifecycle', 'outbox-minion', 'api-p95', 'postgresql-budget', 'fault-tolerance']
const screenshots = ['dashboard', 'demo-scenarios', 'performance-reliability', 'add-node', 'reserve-resources', 'create-instance']
const localizedScreenshots = [...screenshots, 'portfolio', 'portfolio-full', 'instances', 'operation-details',
  'demo-scenarios-full', 'performance-reliability-full']
const decisions = ['0001-reservation-identity-and-lifecycle', '0002-durable-lifecycle-job-delivery', '0003-postgresql-connection-budget']

/** Use a fixed public allowlist. This plugin never traverses the repository or reads local configuration. */
export function docsAssets(base: string): Plugin {
  const files = new Map<string, string>([
    ['console/README.md', resolve('README.md')],
    ['README.md', resolve('../README.md')],
    ['compose.yaml', resolve('../compose.yaml')],
    ...documents.map(name => [`docs/${name}`, resolve('../docs', name)] as const),
    ...diagrams.map(name => [`docs/diagrams/${name}.svg`, resolve('../docs/diagrams', name + '.svg')] as const),
    ...['en', 'ru'].flatMap(locale => localizedScreenshots.map(name => [
      `docs/screenshots/${locale}/${name}.png`, resolve('../docs/screenshots', locale, name + '.png'),
    ] as const)),
    ...decisions.map(name => [`docs/adr/${name}.md`, resolve('../docs/adr', name + '.md')] as const),
  ])
  return {
    name: 'computehub-docs',
    generateBundle() {
      for (const [fileName, path] of files) this.emitFile({ type: 'asset', fileName, source: readFileSync(path) })
    },
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const path = req.url?.split('?')[0]
        const source = path?.startsWith(base) ? files.get(path.slice(base.length)) : undefined
        if (!source || req.method !== 'GET') return next()
        res.writeHead(200, {
          'Content-Type': source.endsWith('.svg') ? 'image/svg+xml'
            : source.endsWith('.png') ? 'image/png' : 'text/plain; charset=utf-8',
          'X-Content-Type-Options': 'nosniff',
        }).end(readFileSync(source))
      })
    },
  }
}
