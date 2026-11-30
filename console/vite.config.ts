import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwind from '@tailwindcss/vite'
import { docsAssets } from './server/docs-assets.ts'
import { createProxy } from './server/proxy.ts'

const host = '127.0.0.1'
const port = Number(process.env.CONSOLE_PORT || 5173)
if (!Number.isInteger(port) || port < 1024 || port > 65535) throw new Error('Console requires a valid loopback port')
const base = process.env.CONSOLE_BASE || '/'
const repositoryUrl = process.env.CONSOLE_REPOSITORY_URL || ''
if (repositoryUrl && !/^https:\/\/github\.com\/[a-zA-Z0-9-]+\/[a-zA-Z0-9_.-]+$/.test(repositoryUrl)) {
  throw new Error('Console repository URL must be a GitHub owner/repository URL')
}
if (!/^\/(?:[a-zA-Z0-9_-]+\/)*$/.test(base)) throw new Error('Expected a relative Console base path')

export default defineConfig(({ mode, command }) => {
  const live = mode === 'live'
  if (live && base !== '/') throw new Error('Live Console uses the root of the local origin')
  return {
    base,
    envDir: false,
    define: { __COMPUTEHUB_REPOSITORY_URL__: JSON.stringify(repositoryUrl) },
    plugins: [
      react(),
      tailwind(),
      docsAssets(base),
      {
        name: 'computehub-entry',
        transformIndexHtml: {
          order: 'pre',
          handler(html) {
            if (live) return html.replace('/src/entry-demo.tsx', '/src/entry-local.tsx')
            if (command !== 'build') return html
            return html.replace('<head>', '<head>\n    <meta http-equiv="Content-Security-Policy" content="default-src \'self\'; script-src \'self\'; style-src \'self\' \'unsafe-inline\'; img-src \'self\' data:; connect-src \'none\'; form-action \'none\'; object-src \'none\'; base-uri \'none\'" />')
          },
        },
        configureServer(server) {
          if (!live) return
          server.middlewares.use(createProxy({
            origin: `http://${host}:${port}`,
            upstream: process.env.COMPUTEHUB_CONSOLE_UPSTREAM,
            token: process.env.COMPUTEHUB_CONSOLE_TOKEN,
          }))
        },
      },
    ],
    server: {
      host, port, strictPort: true, cors: false, allowedHosts: [host],
      fs: { strict: true, allow: [process.cwd()] },
    },
    preview: { host, port, strictPort: true, cors: false },
    build: { outDir: live ? 'dist/local' : 'dist/demo', sourcemap: false },
  }
})
