// Build the presentation and serve its bundled dashboard replay.

import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { defineConfig, searchForWorkspaceRoot, type Plugin } from 'vite';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';

const terminalDirectory = new URL('../projects/dashboard/static/', import.meta.url);
const terminalAssets = new Map([
  ['index.html', 'text/html; charset=utf-8'],
  ['style.css', 'text/css; charset=utf-8'],
  ['app.js', 'text/javascript; charset=utf-8'],
  ['d3.v7.min.js', 'text/javascript; charset=utf-8'],
  ['avatar.jpg', 'image/jpeg'],
  ['goog-replay.json', 'application/json'],
]);

// Serve the dashboard's own assets in development and copy them into the production deck.
function terminalReplay(): Plugin {
  return {
    name: 'terminal-replay',
    configureServer(server) {
      server.middlewares.use(`${server.config.base}terminal`, (request, response, next) => {
        const asset = (request.url ?? '').split('?')[0].slice(1);
        const contentType = terminalAssets.get(asset);
        if (!contentType) return next();
        response.setHeader('Content-Type', contentType);
        response.end(readFileSync(new URL(asset, terminalDirectory)));
      });
    },
    generateBundle() {
      for (const asset of terminalAssets.keys()) {
        this.emitFile({ type: 'asset', fileName: `terminal/${asset}`, source: readFileSync(new URL(asset, terminalDirectory)) });
      }
    },
  };
}

export default defineConfig({
  plugins: [react(), tailwindcss(), terminalReplay()],
  server: {
    fs: {
      allow: [
        searchForWorkspaceRoot(fileURLToPath(new URL('.', import.meta.url))),
        fileURLToPath(new URL('../master-prompt/first-iteration.svg', import.meta.url)),
      ],
    },
  },
});
