// End-to-end backend checks with real accounts against local Supabase: node --test dev/test/
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { user, sql, sleep } from './helpers.mjs';

const FOCUS = 10, BREAK = 5;  // seconds, local only: the real values are 1800 / 600
let A, B, C, D;

before(async () => {
  sql(`update app_config set focus_seconds = ${FOCUS}, break_seconds = ${BREAK}`);
  [A, B, C, D] = await Promise.all([user('alice', 'Alice Ray'), user('bob', 'Bob Kim'), user('carol', 'Carol Diaz'), user('dave', 'Dave Lee')]);
  for (const u of [A, B, C, D]) await u.rpc('set_username', { p_username: u.uname.toUpperCase() });  // stored lower-case
});
after(() => sql(`update app_config set focus_seconds = 1800, break_seconds = 600`));

const card = (ov, id) => ov.friends.find(f => f.user_id === id);

test('1. usernames, friend requests, accept/decline/cancel/remove, simultaneous requests, third-party denial', async () => {
  assert.equal((await A.rpc('my_profile')).username, A.uname);
  assert.match(await C.rpcErr('set_username', { p_username: A.uname.toUpperCase() }), /taken/);
  assert.match(await A.rpcErr('set_username', { p_username: 'no spaces!' }), /3 to 20/);
  assert.match(await A.rpcErr('send_friend_request', { p_username: A.uname }), /That's you/);
  assert.match(await A.rpcErr('send_friend_request', { p_username: 'nobody_here_xyz' }), /No one has that username/);
  assert.equal(await A.rpc('send_friend_request', { p_username: '@' + B.uname.toUpperCase() }), 'sent');
  assert.equal(await A.rpc('send_friend_request', { p_username: B.uname }), 'already_sent');       // no duplicates
  let ob = await B.rpc('friends_overview');
  assert.equal(ob.incoming.length, 1);
  assert.equal(ob.incoming[0].name, 'Alice Ray');
  assert.ok(!JSON.stringify(ob).includes(A.email), 'no emails exposed');
  assert.equal((await B.rpc('inbox_counts')).requests, 1);
  // decline, then A asks again and cancels, then asks again and B accepts
  assert.equal(await B.rpc('respond_friend_request', { p_id: ob.incoming[0].id, p_accept: false }), 'declined');
  await A.rpc('send_friend_request', { p_username: B.uname });
  const out = (await A.rpc('friends_overview')).outgoing[0];
  await A.rpc('cancel_friend_request', { p_id: out.id });
  assert.match(await B.rpcErr('respond_friend_request', { p_id: out.id, p_accept: true }), /no longer pending/);
  await A.rpc('send_friend_request', { p_username: B.uname });
  ob = await B.rpc('friends_overview');
  assert.equal(await B.rpc('respond_friend_request', { p_id: ob.incoming[0].id, p_accept: true }), 'accepted');
  assert.equal((await A.rpc('friends_overview')).friends.length, 1);
  // remove and re-add with both sending at the same moment
  await A.rpc('remove_friend', { p_user: B.id });
  assert.equal((await A.rpc('friends_overview')).friends.length, 0);
  const both = await Promise.all([A.rpc('send_friend_request', { p_username: B.uname }), B.rpc('send_friend_request', { p_username: A.uname })]);
  assert.deepEqual(both.slice().sort(), ['accepted', 'sent']);
  assert.equal(card(await A.rpc('friends_overview'), B.id).name, 'Bob Kim');
  // C (not a friend) can read nothing about A or B
  for (const t of ['friendships', 'profiles', 'focus_sessions', 'study_data', 'study_invites', 'messages', 'room_members', 'shared_flowers', 'challenges', 'ready_topics', 'friend_links']) {
    const r = await C.sb.from(t).select('*');
    assert.ok(!r.error || /permission/.test(r.error.message), t + ': ' + (r.error && r.error.message));
    assert.ok(!(r.data || []).some(x => [x.user_id, x.requester, x.addressee, x.from_user, x.to_user, x.owner].some(v => v === A.id || v === B.id)), 'C sees ' + t);
  }
  assert.equal((await C.rpc('friends_leaderboard')).length, 1, 'C ranks only against itself');
  assert.match(await C.rpcErr('stats_card', { p_user: A.id }) || '', /permission denied|Could not find/);
  assert.match(await C.rpcErr('backfill_legacy') || '', /permission denied|Could not find/);
});

test('2. revocable friend link', async () => {
  const tok = await A.rpc('my_friend_link');
  assert.ok(tok.length >= 32);
  assert.equal(await A.rpc('my_friend_link'), tok, 'stable until reset');
  const peek = await C.rpc('peek_friend_link', { p_token: tok });
  assert.equal(peek.name, 'Alice Ray'); assert.equal(peek.already_friends, false);
  assert.equal(await C.rpc('use_friend_link', { p_token: tok }), 'accepted');
  assert.equal(await C.rpc('use_friend_link', { p_token: tok }), 'already_friends');
  const fresh = await A.rpc('my_friend_link', { p_reset: true });
  assert.notEqual(fresh, tok);
  assert.match(await D.rpcErr('use_friend_link', { p_token: tok }), /reset or doesn't exist/);
  assert.equal(await D.rpc('peek_friend_link', { p_token: tok }), null);
  await A.rpc('revoke_friend_link');
  assert.match(await D.rpcErr('use_friend_link', { p_token: fresh }), /reset or doesn't exist/);
  assert.match(await A.rpcErr('use_friend_link', { p_token: await A.rpc('my_friend_link') }), /That's you/);
});

test('3. study invites: decline, cancel, expiry, retry-safe accept, same room, room conflict', async () => {
  assert.match(await A.rpcErr('send_invite', { p_to: D.id }), /only invite friends/);
  let id = await A.rpc('send_invite', { p_to: B.id });
  assert.match(await C.rpcErr('respond_invite', { p_id: id, p_accept: true }), /not found/);   // not C's invite
  assert.equal((await B.rpc('inbox_counts')).invites, 1);
  assert.equal(await B.rpc('respond_invite', { p_id: id, p_accept: false }), 'declined');
  id = await A.rpc('send_invite', { p_to: B.id });
  await A.rpc('cancel_invite', { p_id: id });
  assert.match(await B.rpcErr('respond_invite', { p_id: id, p_accept: true }), /cancelled/);
  id = await A.rpc('send_invite', { p_to: B.id });
  sql(`update study_invites set expires_at = now() - interval '1 second' where id = '${id}'`);
  assert.match(await B.rpcErr('respond_invite', { p_id: id, p_accept: true }), /expired/);
  assert.equal((await B.rpc('my_invites')).find(i => i.id === id).status, 'expired');
  // accept twice (retry), join twice, sender joins the same room
  id = await A.rpc('send_invite', { p_to: B.id, p_note: 'chapter 4' });
  assert.equal(await B.rpc('respond_invite', { p_id: id, p_accept: true }), 'accepted');
  assert.equal(await B.rpc('respond_invite', { p_id: id, p_accept: true }), 'accepted');
  const [r1, r2] = await Promise.all([B.rpc('join_invite', { p_id: id }), B.rpc('join_invite', { p_id: id }).catch(e => e.message)]);
  const room = r1;
  assert.match(room, /^[A-Z0-9]{6}$/);
  assert.ok(r2 === room || /already in a room|duplicate/.test(r2), 'concurrent join: ' + r2);
  assert.equal(await B.rpc('join_invite', { p_id: id }), room);
  assert.equal(await A.rpc('join_invite', { p_id: id }), room);
  assert.equal((await A.rpc('room_state')).members.length, 2);
  assert.match(await C.rpcErr('join_invite', { p_id: id }), /not found/);
  // conflict: C invites B while B is in A's room
  await C.rpc('send_friend_request', { p_username: B.uname }); await B.rpc('respond_friend_request', { p_id: (await B.rpc('friends_overview')).incoming[0].id, p_accept: true });
  const id2 = await C.rpc('send_invite', { p_to: B.id });
  await B.rpc('respond_invite', { p_id: id2, p_accept: true });
  assert.equal(await B.rpcErr('join_invite', { p_id: id2 }), 'ROOM_CONFLICT:' + room);
  assert.equal((await B.rpc('room_state')).code, room, 'membership untouched until B chooses');
  const room2 = await B.rpc('join_invite', { p_id: id2, p_leave_current: true });
  assert.notEqual(room2, room);
  assert.equal((await A.rpc('room_state')).members.length, 1);
  await C.rpc('join_invite', { p_id: id2 });
  for (const u of [A, B, C]) await u.rpc('leave_room');
});

test('4. scheduled invite: stored in UTC, join window, shows in both time zones', async () => {
  const start = new Date(Date.now() + 30 * 60000); start.setSeconds(0, 0);
  const id = await A.rpc('send_invite', { p_to: B.id, p_starts_at: start.toISOString() });
  assert.match(await A.rpcErr('send_invite', { p_to: B.id, p_starts_at: new Date(Date.now() - 60000).toISOString() }), /future/);
  const inv = (await B.rpc('my_invites')).find(i => i.id === id);
  assert.equal(new Date(inv.starts_at).getTime(), start.getTime());
  const fmt = tz => new Intl.DateTimeFormat('en-GB', { timeZone: tz, hour: '2-digit', minute: '2-digit', hour12: false }).format(new Date(inv.starts_at));
  const ist = fmt('Asia/Kolkata'), ny = fmt('America/New_York');
  assert.notEqual(ist, ny);  // the same instant, different wall clocks
  const diff = (Date.UTC(2000, 0, 1, ...ist.split(':').map(Number)) - Date.UTC(2000, 0, 1, ...ny.split(':').map(Number))) / 3600000;
  assert.ok([10.5, 9.5, -13.5, -14.5].includes(diff), 'IST vs New York offset ' + diff);
  await B.rpc('respond_invite', { p_id: id, p_accept: true });
  assert.match(await B.rpcErr('join_invite', { p_id: id }), /10 minutes before/);
  sql(`update study_invites set starts_at = now() + interval '5 minutes', expires_at = now() + interval '65 minutes' where id = '${id}'`);
  assert.equal((await A.rpc('inbox_counts')).starting, 1, 'reminder window open');
  const room = await B.rpc('join_invite', { p_id: id });
  assert.equal(await A.rpc('join_invite', { p_id: id }), room);
  await B.rpc('cancel_invite', { p_id: id });   // either side can cancel an accepted session
  for (const u of [A, B]) await u.rpc('leave_room');
});

test('5. shared timer: authoritative, refresh-safe, one completion each, one flower, abandon and disconnect', async () => {
  const id = await A.rpc('send_invite', { p_to: B.id });
  await B.rpc('respond_invite', { p_id: id, p_accept: true });
  await B.rpc('join_invite', { p_id: id }); await A.rpc('join_invite', { p_id: id });
  let st = await A.rpc('set_ready', { p_ready: true, p_topic: 4242 });
  assert.equal(st.phase, 'idle');
  st = await B.rpc('set_ready', { p_ready: true, p_topic: 777 });
  assert.equal(st.phase, 'focus');
  const again = await A.rpc('room_state');   // "refresh" or another device: same server deadline
  assert.equal(again.focus_ends_at, st.focus_ends_at);
  assert.ok(!JSON.stringify(again).includes('4242') && !JSON.stringify(await B.rpc('room_summary')).includes('4242'), 'topic stays private');
  assert.equal((await B.sb.from('focus_sessions').select('*').eq('user_id', A.id)).data.length, 0);
  assert.equal((await A.rpc('finish_block')).status, 'not_yet');
  assert.equal(await A.rpc('room_ping'), 'ok');
  await sleep(FOCUS * 1000 + 300);
  let a = await A.rpc('finish_block');
  assert.deepEqual([a.status, a.flower], ['completed', false]);
  a = await A.rpc('finish_block');                                       // retry: same result, no double count
  const [b1, b2] = await Promise.all([B.rpc('finish_block'), B.rpc('finish_block')]);
  assert.equal(b1.status, 'completed'); assert.equal(b2.status, 'completed');
  assert.ok(b1.flower && b2.flower);
  const blk = b1.block_id;
  assert.equal(sql(`select count(*) from focus_sessions where block_id = '${blk}' and status = 'completed'`), '2');
  assert.equal(sql(`select count(*) from shared_flowers where block_id = '${blk}'`), '1');
  assert.equal(sql(`select topic_id from focus_sessions where block_id = '${blk}' and user_id = '${A.id}'`), '4242');
  assert.equal((await A.rpc('room_state')).flowers, 1);
  // next block can't start during the break; ready now, it starts when the break ends
  st = await A.rpc('set_ready', { p_ready: true }); await B.rpc('set_ready', { p_ready: true });
  assert.equal((await A.rpc('room_state')).phase, 'break');
  await sleep(BREAK * 1000 + 300);
  st = await B.rpc('tick_room');
  assert.equal(st.phase, 'focus');
  // A gives up mid-block: zero credit, no flower even though B completes
  await A.rpc('set_ready', { p_ready: false });
  await sleep(FOCUS * 1000 + 300);
  assert.equal((await A.rpc('finish_block')).status, 'abandoned');
  const b = await B.rpc('finish_block');
  assert.deepEqual([b.status, b.flower], ['completed', false]);
  assert.equal(sql(`select status from focus_sessions where block_id = '${b.block_id}' and user_id = '${A.id}'`), 'abandoned');
  // disconnect: B's last check-in was 6 minutes before the end -> abandoned; late joiner can't get into a running block
  await sleep(BREAK * 1000 + 300);
  await A.rpc('set_ready', { p_ready: true }); st = await B.rpc('set_ready', { p_ready: true });
  assert.equal(st.phase, 'focus');
  sql(`update focus_sessions set last_seen = started_at - interval '6 minutes', started_at = started_at where block_id = '${st.block_id}' and user_id = '${B.id}'`);
  await sleep(FOCUS * 1000 + 300);
  assert.equal((await B.rpc('finish_block')).status, 'abandoned');
  assert.equal((await A.rpc('finish_block')).status, 'completed');
  assert.equal((await A.rpc('room_state')).flowers, 1, 'still exactly one flower');
  for (const u of [A, B]) await u.rpc('leave_room');
  assert.equal(sql(`select count(*) from focus_sessions where user_id in ('${A.id}','${B.id}') and block_id is not null and status = 'completed'`), '4', 'block 1: both, block 2: B, block 3: A');
});

test('6. solo sessions: server timestamps, idempotent finish, no overlap from two devices', async () => {
  const s1 = crypto.randomUUID(), s2 = crypto.randomUUID();
  await D.rpc('start_focus', { p_id: s1, p_topic: 1 });
  assert.match(await D.rpcErr('finish_focus', { p_id: s1 }), /not finished/);
  await D.rpc('start_focus', { p_id: s2, p_topic: 2 });                  // second device, same time
  await sleep(FOCUS * 1000 + 200);
  const f = await D.rpc('finish_focus', { p_id: s1 });
  assert.equal(f.repeat, false);
  assert.equal((await D.rpc('finish_focus', { p_id: s1 })).repeat, true);
  assert.match(await D.rpcErr('finish_focus', { p_id: s2 }), /Overlaps/);
  assert.match(await C.rpcErr('finish_focus', { p_id: s1 }), /Unknown session/);
  assert.match(await C.rpcErr('start_focus', { p_id: s1 }), /already in use/);
  const s3 = crypto.randomUUID();
  await D.rpc('start_focus', { p_id: s3 }); await D.rpc('abandon_focus', { p_id: s3 });
  assert.match(await D.rpcErr('finish_focus', { p_id: s3 }), /abandoned/);
  assert.equal(sql(`select count(*) from focus_sessions where user_id = '${D.id}' and status = 'completed'`), '1');
});

test('7. rankings: ties share a place, Monday IST reset, own-time-zone streaks, backfill, imports never compete', async () => {
  // fresh pair so earlier tests don't skew totals
  const [E, F] = await Promise.all([user('erin', 'Erin'), user('finn', 'Finn')]);
  await E.rpc('set_username', { p_username: E.uname }); await F.rpc('set_username', { p_username: F.uname });
  await E.rpc('send_friend_request', { p_username: F.uname }); await F.rpc('send_friend_request', { p_username: E.uname });
  const ins = (u, ago, src = 'live') => sql(`insert into focus_sessions (id,user_id,source,status,started_at,ended_at) values (gen_random_uuid(),'${u.id}','${src}','completed', now() - interval '${ago}' - interval '30 minutes', now() - interval '${ago}')`);
  const wk = sql(`select extract(epoch from now() - week_start())`);
  const inWeek = Math.max(1, Math.floor(Number(wk) / 2)) + ' seconds';
  ins(E, inWeek); ins(F, inWeek);
  let lb = await E.rpc('friends_leaderboard');
  assert.deepEqual(lb.map(r => r.place), [1, 1], 'tie shares first place');
  ins(F, '8 days');                       // last week: lifetime yes, this week no
  lb = await E.rpc('friends_leaderboard');
  assert.deepEqual(lb.map(r => [r.place, r.week_minutes]), [[1, 30], [1, 30]]);
  assert.equal(lb.find(r => r.user_id === F.id).tier_minutes, 60);
  assert.equal(sql(`select week_start('2026-12-13 18:29:00+00')`), '2026-12-06 18:30:00+00', 'Sunday 23:59 IST is still last week');
  assert.equal(sql(`select week_start('2026-12-13 18:30:00+00')`), '2026-12-13 18:30:00+00', 'Monday 00:00 IST starts a new week');
  // imports: personal only
  await E.rpc('import_sessions', { p_items: [{ topic: 9, s: Date.now() - 3 * 3600e3, e: Date.now() - 3 * 3600e3 + 1800e3 }, { topic: 9, s: Date.now() - 3 * 3600e3, e: Date.now() - 3 * 3600e3 + 1800e3 }] });
  await E.rpc('import_sessions', { p_items: [{ topic: 9, s: Date.now() - 3 * 3600e3, e: Date.now() - 3 * 3600e3 + 1800e3 }] });
  assert.equal(sql(`select count(*) from focus_sessions where user_id = '${E.id}' and source = 'import'`), '1', 'import is idempotent');
  lb = await F.rpc('friends_leaderboard');
  assert.equal(lb.find(r => r.user_id === E.id).week_minutes, 30, 'imported sessions add no competitive minutes');
  assert.equal(lb.find(r => r.user_id === E.id).tier_minutes, 30, 'or ranked lifetime minutes');
  // streak in the person's own zone; yesterday-only keeps the streak alive until their day ends
  await F.rpc('update_profile', { p_tz: 'Pacific/Kiritimati' });
  sql(`delete from focus_sessions where user_id = '${F.id}'`);
  const day = n => `((now() at time zone 'Pacific/Kiritimati')::date - ${n} + time '12:00') at time zone 'Pacific/Kiritimati'`;
  sql(`insert into focus_sessions (id,user_id,source,status,started_at,ended_at) select gen_random_uuid(),'${F.id}','live','completed',${day('d')} - interval '30 minutes',${day('d')} from (values (1),(2),(4)) v(d)`);
  assert.equal((await F.rpc('friends_overview')).me.streak, 3, 'yesterday + day before, the missed day 3 is covered by the weekly freeze, today still open');
  sql(`insert into focus_sessions (id,user_id,source,status,started_at,ended_at) values (gen_random_uuid(),'${F.id}','live','completed',${day(0)} - interval '30 minutes',${day(0)})`);
  assert.equal((await F.rpc('friends_overview')).me.streak, 4);
  // legacy backfill: old formats, run twice, no duplicates; ranks but doesn't count for this week
  const t0 = Date.UTC(2026, 0, 5, 10);
  sql(`insert into study_data (user_id, name, topics) values ('${E.id}', 'E', '[{"id":11,"name":"Nets","sessions":[${t0},{"s":${t0 + 3600e3},"e":${t0 + 5400e3}},"${t0 + 9e6}",{"s":1,"e":2},{"s":${t0},"e":${t0 + 10e6},"id":"x"}]},{"id":"bad","sessions":"nope"}]')
       on conflict (user_id) do update set topics = excluded.topics`);
  const n1 = sql(`select backfill_legacy()`), n2 = sql(`select backfill_legacy()`);
  assert.equal(n1, '3'); assert.equal(n2, '0');
  assert.equal(sql(`select count(*) from focus_sessions where user_id = '${E.id}' and source = 'legacy'`), '3');
  lb = await F.rpc('friends_leaderboard');
  assert.equal(lb.find(r => r.user_id === E.id).tier_minutes, 120);
  assert.equal(lb.find(r => r.user_id === E.id).week_minutes, 30);
  // sharing off: friend sees name only, no stats; F still ranks only people who share
  await E.rpc('update_profile', { p_share_stats: false });
  assert.equal(card(await F.rpc('friends_overview'), E.id).shares, false);
  assert.equal(card(await F.rpc('friends_overview'), E.id).week_minutes, undefined);
  assert.ok(!(await F.rpc('friends_leaderboard')).some(r => r.user_id === E.id));
  // world ranking: opt-in, server minutes
  await E.sb.from('study_data').update({ board_name: 'Erin' }).eq('user_id', E.id);
  const w = await F.rpc('leaderboard', { p_limit: 100 });
  assert.equal(w.find(r => r.name === 'Erin').minutes, 120);
  // god account: 9999 h on top in the world ranking, every badge, admin tools; nobody else gets admin
  sql(`update app_config set god_user = '${E.id}'`);
  try {
    assert.equal((await F.rpc('leaderboard', { p_limit: 100 }))[0].name, 'Erin');
    assert.equal((await F.rpc('leaderboard', { p_limit: 100 }))[0].minutes, 120 + 599940);
    const gp = await E.rpc('my_progress');
    assert.deepEqual([gp.god, gp.level, gp.achievements.every(a => a.done)], [true, 99, true]);
    assert.ok((await E.rpc('admin_users')).some(u => u.user_id === F.id && !('email' in u)));
    assert.match(await F.rpcErr('admin_users'), /Not allowed/);
    assert.match(await F.rpcErr('admin_act', { p_user: E.id, p_action: 'hide_board' }), /Not allowed/);
    assert.equal((await F.rpc('my_progress')).god, false);
  } finally { sql("update app_config set god_user = null"); }
  assert.match(await E.rpcErr('admin_users'), /Not allowed/);
});

test('8. challenges, group room, room codes', async () => {
  const s = new Date(Date.now() - 1000).toISOString(), e = new Date(Date.now() + 7 * 864e5).toISOString();
  assert.match(await A.rpcErr('create_challenge', { p_title: 'x', p_metric: 'sessions', p_target: 5, p_starts_at: s, p_ends_at: e, p_friends: [D.id] }), /only invite friends/);
  const cid = await A.rpc('create_challenge', { p_title: 'Exam week', p_metric: 'sessions', p_target: 5, p_starts_at: s, p_ends_at: e, p_friends: [B.id, C.id] });
  assert.equal((await B.rpc('inbox_counts')).challenges, 1);
  await B.rpc('respond_challenge', { p_id: cid, p_accept: true });
  await C.rpc('respond_challenge', { p_id: cid, p_accept: false });
  assert.equal((await D.rpc('my_challenges')).length, 0);
  assert.equal((await D.sb.from('challenge_members').select('*').eq('challenge_id', cid)).data.length, 0);
  // group room: A hosts (max 3), invites B and C; D can't use the code
  const code = await A.rpc('create_group_room', { p_name: 'Alice', p_max: 3 });
  assert.match(await D.rpcErr('join_room', { p_code: code, p_name: 'D' }), /invite-only/);
  const ib = await A.rpc('send_invite', { p_to: B.id }), ic = await A.rpc('send_invite', { p_to: C.id });
  assert.ok((await B.rpc('my_invites')).find(i => i.id === ib).group);
  await B.rpc('respond_invite', { p_id: ib, p_accept: true }); await C.rpc('respond_invite', { p_id: ic, p_accept: true });
  assert.equal(await B.rpc('join_invite', { p_id: ib }), code);
  assert.equal(await C.rpc('join_invite', { p_id: ic }), code);
  await A.rpc('set_ready', { p_ready: true }); await B.rpc('set_ready', { p_ready: true });
  assert.match(await B.rpcErr('host_start'), /Only the host/);
  let st = await A.rpc('host_start');
  assert.equal(st.phase, 'focus');
  assert.equal(st.members.find(m => m.user_id === C.id).block, null, 'C was not ready: not in this block');
  assert.match(await C.rpcErr('set_ready', { p_ready: true }), /already running/);
  await sleep(FOCUS * 1000 + 300);
  await A.rpc('finish_block');
  const fb = await B.rpc('finish_block');
  assert.equal(fb.flower, true, 'flower when every eligible person finished');
  assert.equal((await C.rpc('finish_block')).status, 'none');
  const ch = (await B.rpc('my_challenges')).find(x => x.id === cid);
  assert.deepEqual(ch.members.filter(m => m.status === 'joined').map(m => m.progress).sort(), [1, 1]);
  await B.rpc('set_challenge_visibility', { p_id: cid, p_show: false });
  assert.equal((await A.rpc('my_challenges')).find(x => x.id === cid).members.find(m => m.user_id === B.id).progress, null);
  // host leaves: host passes on, room survives
  await A.rpc('leave_room');
  assert.equal((await B.rpc('room_state')).host, B.id);
  for (const u of [B, C]) await u.rpc('leave_room');
  // classic create / join by code still works, and a third person is turned away
  const c2 = await A.rpc('create_room', { p_name: 'A' });
  assert.equal(await D.rpc('join_room', { p_code: c2.toLowerCase(), p_name: 'D' }), c2);
  assert.match(await C.rpcErr('join_room', { p_code: c2, p_name: 'C' }), /full/);
  await A.sb.from('messages').insert({ room_code: c2, user_id: A.id, body: 'hi' });
  assert.equal((await C.sb.from('messages').select('*').eq('room_code', c2)).data.length, 0);
  assert.equal((await D.sb.from('messages').select('*').eq('room_code', c2)).data.length, 1);
  assert.equal((await D.sb.from('study_data').select('*').eq('user_id', A.id)).data.length, 0, 'partner no longer reads raw study data');
  const sum = await D.rpc('room_summary');
  assert.ok(sum.find(m => m.user_id === A.id).days !== undefined && !JSON.stringify(sum).includes('topics'));
  for (const u of [A, D]) await u.rpc('leave_room');
});

test('9. streak freezes, XP, levels and achievements come from server sessions', async () => {
  const G = await user('gwen', 'Gwen');
  const at = (n, hm = '12:00') => `((now() at time zone 'Asia/Kolkata')::date - ${n} + time '${hm}') at time zone 'Asia/Kolkata'`;
  const put = (n, hm) => sql(`insert into focus_sessions (id,user_id,source,status,started_at,ended_at) values (gen_random_uuid(),'${G.id}','live','completed',${at(n, hm)} - interval '30 minutes',${at(n, hm)})`);
  // one missed day is frozen; two missed days in a row break the streak
  put(1); put(3);
  let p = await G.rpc('my_progress');
  assert.equal(p.streak.streak, 2, 'day 2 missed, covered by the freeze');
  assert.equal(p.streak.frozen.length, 1);
  sql(`delete from focus_sessions where user_id = '${G.id}'`);
  put(1); put(4);
  p = await G.rpc('my_progress');
  assert.equal(p.streak.streak, 1, 'two missed days in a row break it');
  assert.equal(p.streak.best, 1);
  // XP: 4 sessions on one night at 02:00 = 40 + First lock-in 20 + Power day 40 + Night owl 25 = 125 -> level 2
  sql(`delete from focus_sessions where user_id = '${G.id}'`);
  for (const hm of ['02:00', '02:31', '03:02', '03:33']) put(1, hm);
  p = await G.rpc('my_progress');
  const done = p.achievements.filter(a => a.done).map(a => a.id).sort();
  assert.deepEqual(done, ['day4', 'first', 'owl']);
  assert.equal(p.xp, 125);
  assert.deepEqual([p.level, p.level_xp, p.next_xp], [2, 100, 300]);
  assert.equal((await G.rpc('friends_overview')).me.level, 2, 'level is part of the stats card');
  // imports are personal history: no XP
  await G.rpc('import_sessions', { p_items: [{ topic: 1, s: Date.now() - 9 * 3600e3, e: Date.now() - 9 * 3600e3 + 1800e3 }] });
  assert.equal((await G.rpc('my_progress')).xp, 125);
  assert.equal(await G.rpcErr('progress_of', { p_user: G.id }) !== null, true, 'internal function is not callable');
});

test('10. custom session lengths, room timer, chat replies', async () => {
  const [H, J, K] = await Promise.all([user('hana', 'Hana Ito'), user('jo', 'Jo Park'), user('kai', 'Kai Lund')]);
  // personal length: 90 min focus, 20 min break; checked on the server
  assert.match(await H.rpcErr('set_session_length', { p_focus: 60, p_break: 300 }), /15 minutes and 3 hours/);
  assert.match(await H.rpcErr('set_session_length', { p_focus: 5400, p_break: 7200 }), /1 and 60 minutes/);
  const p = await H.rpc('set_session_length', { p_focus: 5400, p_break: 1200 });
  assert.deepEqual([p.focus_seconds, p.break_seconds], [5400, 1200]);
  assert.deepEqual([(await H.rpc('public_config')).focus_seconds, (await J.rpc('public_config')).focus_seconds], [5400, FOCUS]);
  const id = crypto.randomUUID();
  await H.rpc('start_focus', { p_id: id });
  await H.rpc('set_session_length', { p_reset: true });  // changing the setting never changes a running session
  assert.match(await H.rpcErr('finish_focus', { p_id: id }), /not finished yet/);
  sql(`update focus_sessions set started_at = now() - interval '90 minutes 1 second' where id = '${id}'`);
  assert.equal((await H.rpc('finish_focus', { p_id: id })).status, 'completed');
  assert.equal(sql(`select minutes from focus_sessions where id = '${id}'`), '90');
  assert.equal((await H.rpc('my_progress')).xp, 30 + 20, '10 XP per 30 minutes + first-session badge');
  assert.equal((await H.rpc('public_config')).focus_seconds, FOCUS, 'reset goes back to the default');
  // room timer: host only in a group, only between blocks
  const code = await H.rpc('create_group_room', { p_name: 'Hana', p_max: 3 });
  await J.rpc('set_username', { p_username: J.uname });
  await H.rpc('send_friend_request', { p_username: J.uname });
  await J.rpc('respond_friend_request', { p_id: (await J.rpc('friends_overview')).incoming[0].id, p_accept: true });
  const inv = await H.rpc('send_invite', { p_to: J.id });
  await J.rpc('respond_invite', { p_id: inv, p_accept: true });
  assert.equal(await J.rpc('join_invite', { p_id: inv }), code);
  assert.match(await J.rpcErr('set_room_timer', { p_focus: 3000, p_break: 600 }), /Only the host/);
  const st = await H.rpc('set_room_timer', { p_focus: 3000, p_break: 600 });
  assert.deepEqual([st.focus_seconds, st.break_seconds, st.custom_timer], [3000, 600, true]);
  await H.rpc('set_ready', { p_ready: true }); await J.rpc('set_ready', { p_ready: true });  // everyone ready: starts by itself
  assert.equal(sql(`select string_agg(distinct planned_seconds::text, ',') from focus_sessions where room_code = '${code}'`), '3000');
  assert.match(await H.rpcErr('set_room_timer', { p_reset: true }), /between blocks/);
  // replies: only to a message in the same room
  const m = await H.sb.from('messages').insert({ room_code: code, user_id: H.id, body: 'hi 👋' }).select('id').single();
  const r = await J.sb.from('messages').insert({ room_code: code, user_id: J.id, body: 'hey 😄', reply_to: m.data.id }).select('reply_to').single();
  assert.equal(r.data.reply_to, m.data.id);
  const other = await K.rpc('create_room', { p_name: 'Kai' });
  const bad = await K.sb.from('messages').insert({ room_code: other, user_id: K.id, body: 'x', reply_to: m.data.id });
  assert.ok(bad.error, 'cannot reply to a message from another room');
  for (const u of [H, J, K]) await u.rpc('leave_room');
});

test('11. chat images: room members only, gone with the message', async () => {
  const [H, J, K] = await Promise.all([user('hal', 'Hal Moss'), user('jan', 'Jan Roe'), user('kim', 'Kim Vo')]);
  const code = await H.rpc('create_room', { p_name: 'Hal' });
  await J.rpc('join_room', { p_code: code, p_name: 'Jan' });
  const kroom = await K.rpc('create_room', { p_name: 'Kim' });
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', 'base64');
  const path = `${code}/${crypto.randomUUID()}.png`, bucket = u => u.sb.storage.from('chat-images');
  assert.equal((await bucket(H).upload(path, png, { contentType: 'image/png' })).error, null);
  assert.ok((await bucket(K).upload(`${code}/${crypto.randomUUID()}.png`, png, { contentType: 'image/png' })).error, 'outsider cannot upload into the room');
  assert.ok((await bucket(H).createSignedUrl(path, 60)).error, 'not visible before a message points at it');
  const msg = await H.sb.from('messages').insert({ room_code: code, user_id: H.id, body: '', image_path: path }).select('id').single();
  assert.equal(msg.error, null);
  assert.ok((await J.sb.from('messages').insert({ room_code: code, user_id: J.id, body: '' })).error, 'empty text needs an image');
  assert.ok((await K.sb.from('messages').insert({ room_code: kroom, user_id: K.id, body: 'x', image_path: path })).error, 'cannot point at another room\'s image');
  const url = await bucket(J).createSignedUrl(path, 60);
  assert.equal(url.error, null);
  assert.equal((await fetch(url.data.signedUrl)).status, 200);
  assert.ok((await bucket(K).createSignedUrl(path, 60)).error, 'outsider cannot open it');
  for (const u of [H, J, K]) await u.rpc('leave_room');  // last one out deletes the room and its messages
  assert.ok((await bucket(H).createSignedUrl(path, 60)).error, 'gone with the room');
});

test('12. special rank shows wherever a rank does', async () => {
  const [P, Q] = await Promise.all([user('pia', 'Pia Lane'), user('quin', 'Quin Ash')]);
  await P.rpc('set_username', { p_username: P.uname });
  await Q.rpc('send_friend_request', { p_username: P.uname });
  await P.rpc('respond_friend_request', { p_id: (await P.rpc('friends_overview')).incoming[0].id, p_accept: true });
  await P.sb.from('study_data').upsert({ user_id: P.id, board_name: 'Pia' });
  sql(`update profiles set special_rank = 'cutie' where user_id = '${P.id}'`);
  assert.equal((await Q.rpc('friends_overview')).friends.find(f => f.user_id === P.id).special, 'cutie');
  assert.equal((await Q.rpc('friends_leaderboard')).find(r => r.user_id === P.id).special, 'cutie');
  assert.equal((await Q.rpc('leaderboard', { p_limit: 200 })).find(r => r.name === 'Pia').special, 'cutie');
  assert.equal((await P.rpc('my_progress')).special, 'cutie');
  assert.equal((await Q.rpc('my_progress')).special, null);
  assert.equal(sql(`select count(*) from profiles where special_rank is not null and user_id <> '${P.id}'`), '0');
  assert.ok((await P.rpcErr('special_of', { p_user: P.id })) !== null, 'internal function is not callable');
});
