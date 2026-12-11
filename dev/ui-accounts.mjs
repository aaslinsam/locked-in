// Makes local-only UI test accounts and prints one-time sign-in links for them (no passwords typed anywhere).
// Usage: node dev/ui-accounts.mjs <label> <Full Name> <origin>   e.g. kiran "Kiran Rao" http://localhost:5500
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { createClient } from '@supabase/supabase-js';
const root = path.resolve(import.meta.dirname, '..');
const env = Object.fromEntries(execFileSync('node', [path.join(root, 'dev/supabase.mjs'), 'status', '-o', 'env'], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] })
  .split('\n').map(l => l.match(/^([A-Z_]+)="?(.*?)"?$/)).filter(Boolean).map(m => [m[1], m[2]]));
if (!/^http:\/\/(127\.0\.0\.1|localhost):/.test(env.API_URL)) throw new Error('local only');
const admin = createClient(env.API_URL, env.SERVICE_ROLE_KEY, { auth: { persistSession: false } });
const [label, name, origin] = process.argv.slice(2);
const email = `${label}@ui.test`;
const ex = (await admin.auth.admin.listUsers()).data.users.find(u => u.email === email);
if (!ex) { const c = await admin.auth.admin.createUser({ email, email_confirm: true, user_metadata: { full_name: name } }); if (c.error) throw c.error }
const l = await admin.auth.admin.generateLink({ type: 'magiclink', email, options: { redirectTo: origin + '/app.html' } });
if (l.error) throw l.error;
console.log(l.data.properties.action_link);
