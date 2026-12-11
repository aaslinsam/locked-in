// Test helpers for the local Supabase stack (node dev/supabase.mjs start). Never points at production.
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { createClient } from '@supabase/supabase-js';

const root = path.resolve(import.meta.dirname, '../..');
const envText = execFileSync('node', [path.join(root, 'dev/supabase.mjs'), 'status', '-o', 'env'], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
const env = Object.fromEntries(envText.split('\n').map(l => l.match(/^([A-Z_]+)="?(.*?)"?$/)).filter(Boolean).map(m => [m[1], m[2]]));
export const URL = env.API_URL, ANON = env.ANON_KEY;
if (!/^http:\/\/(127\.0\.0\.1|localhost):/.test(URL)) throw new Error('Refusing to run tests against a non-local Supabase: ' + URL);
const admin = createClient(URL, env.SERVICE_ROLE_KEY, { auth: { persistSession: false } });

export function sql(q) {
  return execFileSync('docker', ['exec', '-i', 'supabase_db_locked-in', 'psql', '-U', 'postgres', '-v', 'ON_ERROR_STOP=1', '-tAq'], { input: q, encoding: 'utf8' }).trim();
}

const run = Date.now().toString(36);
export async function user(label, fullName) {
  const email = `${label}-${run}@test.local`, password = 'pw-' + run + '-' + label;
  const c = await admin.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { full_name: fullName } });
  if (c.error) throw c.error;
  const sb = createClient(URL, ANON, { auth: { persistSession: false } });
  const s = await sb.auth.signInWithPassword({ email, password });
  if (s.error) throw s.error;
  const rpc = async (fn, args) => { const r = await sb.rpc(fn, args); if (r.error) throw new Error(r.error.message); return r.data; };
  const rpcErr = async (fn, args) => { const r = await sb.rpc(fn, args); return r.error ? r.error.message : null; };
  return { id: c.data.user.id, email, sb, rpc, rpcErr, name: fullName, uname: (label + run).slice(0, 20).toLowerCase() };
}
export const sleep = ms => new Promise(r => setTimeout(r, ms));
