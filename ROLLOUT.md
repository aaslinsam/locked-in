# Rollout: social study upgrade (friends, invites, shared rooms, challenges)

Nothing here has touched production yet. Do the steps in order. Each database step is safe to re-run.

## 0. Before you start
- Supabase dashboard → Database → Backups: confirm a recent backup exists (or take one now).
- No new dashboard settings are needed. Sign-in still lands on `app.html` (already allowed), and
  `app.html` sends people on to the saved friend/invite link afterwards.

## 1. Database: new tables and functions (old site keeps working)
Supabase → SQL Editor → paste and run each file, one at a time, in this order:
1. `supabase/migrations/20261211000000_baseline.sql`: the old `supabase.sql`, `couple.sql` and `leaderboard.sql`
   combined. Already applied in production, so this should change nothing.
2. `supabase/migrations/20261211000100_social_core.sql`: profiles, usernames, friends, server sessions and rankings.
   At the end it imports everyone's existing sessions as *legacy* sessions (these count toward rank, not toward weekly standings).
   Check the result: `select source, count(*) from focus_sessions group by 1;`
3. `supabase/migrations/20261211000200_invites_rooms_challenges.sql`: invites, shared timer, group rooms, challenges, Realtime.
4. `supabase/migrations/20261211000250_progress.sql`: streak freezes, best streak, XP, levels and achievements (all computed from server sessions).

Then check:
```sql
select focus_seconds, break_seconds, legacy_cutoff from app_config;          -- expect 1800, 600, about now
select count(*) from pg_policies where tablename = 'study_data';               -- still 2 (old partner policy kept for now)
```
The live site is still the old version and keeps working: `leaderboard()` keeps its old columns, and the old Study together page can still read partner data.

## 2. Frontend (GitHub Pages)
```
git add -A && git commit -m "Social study: friends, invites, shared rooms, challenges"
git push
```
Wait for the Pages build (Actions tab, about 1 min). Then open https://aaslinsam.github.io/locked-in/app.html, hard-refresh, and check:
Friends page loads, username saves, Ranking shows Friends/World tabs, Study together shows the shared timer.

## 3. About 30 minutes later: catch sessions saved by old open tabs
Old tabs open from before the push could still have saved sessions only to the old data. Fold them in as legacy:
```sql
update app_config set legacy_cutoff = now();
select backfill_legacy();   -- number of sessions added; 0 or small is normal
```

## 4. Privacy lockdown (only after step 2 is live)
Run `supabase/migrations/20261211000300_privacy_lockdown.sql`. This removes the old "partner can read my raw data" rule
and the old Realtime feed of raw study data. From now on people see each other only through summaries that check permissions.
Check: `select count(*) from pg_policies where tablename = 'study_data';` → 1.
(Any old tab still open shows an empty partner card on Study together until it is refreshed.)

## 5. Smoke test with two real accounts
Add each other via friend link → Invite to study (Study now) → accept → both in the same room → both ready → timer runs → the block completes → 🌸 count and Ranking minutes update.

## Rollback
- **Frontend:** `git revert <the commit>` and push. The old pages keep working as long as step 4 hasn't run.
- **After step 4:** to let the old Study together page read partner data again, re-run the
  `is_partner` function and the "partner reads" policy from `20261211000000_baseline.sql` (both are dropped in step 4).
- **Database:** steps 1–3 only add tables, columns and functions, so there's no need to undo them for a frontend rollback.
  `study_data` is never modified by these migrations.

## Local testing (for later changes)
```
cd dev && npm install
node supabase.mjs start            # local Supabase in Docker (ports 55321–55324)
node supabase.mjs db reset         # rebuild from supabase/migrations
npm test                           # 8 multi-account backend tests
node serve.mjs                     # site on http://localhost:5500 using the local Supabase
node ui-accounts.mjs kiran "Kiran Rao" http://localhost:5500   # local test account + one-time sign-in link
```
For quick shared-timer checks: `update app_config set focus_seconds=20, break_seconds=8;` (local only; put it back to 1800/600).
