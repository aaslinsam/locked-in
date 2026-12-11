// Local preview: serves the site on http://localhost:5500 with config.js pointed at the local Supabase
// (node dev/supabase.mjs start). Production config.js is never changed.
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import { execFileSync } from 'node:child_process';

const root = path.resolve(import.meta.dirname, '..');
const env = Object.fromEntries(execFileSync('node', [path.join(root, 'dev/supabase.mjs'), 'status', '-o', 'env'], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
  .split('\n').map(l => l.match(/^([A-Z_]+)="?(.*?)"?$/)).filter(Boolean).map(m => [m[1], m[2]]));
const config = `window.SUPABASE_URL=${JSON.stringify(env.API_URL)};window.SUPABASE_ANON_KEY=${JSON.stringify(env.ANON_KEY)};`;
const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.svg': 'image/svg+xml', '.png': 'image/png', '.ico': 'image/x-icon' };

http.createServer((req, res) => {
  const p = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (p === '/config.js') { res.writeHead(200, { 'content-type': 'text/javascript', 'cache-control': 'no-store' }); return res.end(config) }
  const f = path.join(root, p === '/' ? 'index.html' : p);
  if (!f.startsWith(root + path.sep) || /[\\/](dev|supabase|\.git)[\\/]/.test(f.slice(root.length)) || !fs.existsSync(f) || fs.statSync(f).isDirectory()) { res.writeHead(404); return res.end('not found') }
  res.writeHead(200, { 'content-type': types[path.extname(f)] || 'application/octet-stream', 'cache-control': 'no-store' });
  fs.createReadStream(f).pipe(res);
}).listen(5500, () => console.log('Locked In local preview: http://localhost:5500/app.html  (Supabase: ' + env.API_URL + ')'));
