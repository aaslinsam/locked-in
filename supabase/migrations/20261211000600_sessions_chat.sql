-- Custom session lengths (per person in Settings, per room in Study together), chat replies, XP by focus time.
-- Lengths: focus 15 min to 3 h, break 1 to 60 min. Each session stores the length it started with, so changing
-- the setting never changes a running session. Empty (null) means the app default from app_config.
alter table public.profiles add column if not exists focus_seconds int check (focus_seconds between 900 and 10800);
alter table public.profiles add column if not exists break_seconds int check (break_seconds between 60 and 3600);
alter table public.rooms add column if not exists focus_seconds int check (focus_seconds between 900 and 10800);
alter table public.rooms add column if not exists break_seconds int check (break_seconds between 60 and 3600);
alter table public.focus_sessions add column if not exists planned_seconds int check (planned_seconds between 10 and 10800);

create or replace function public.plan_len(p_seconds int) returns interval
language sql stable security definer set search_path = public as $$
  select make_interval(secs => coalesce(p_seconds, (select focus_seconds from app_config)))
$$;

create or replace function public.my_lengths(p_user uuid, out f int, out b int)
language sql stable security definer set search_path = public as $$
  select coalesce(p.focus_seconds, c.focus_seconds), coalesce(p.break_seconds, c.break_seconds)
  from app_config c left join profiles p on p.user_id = p_user
$$;

-- the timer lengths this person's solo timer should use
create or replace function public.public_config() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('focus_seconds', l.f, 'break_seconds', l.b, 'server_now', now()) from my_lengths(auth.uid()) l
$$;

create or replace function public.set_session_length(p_focus int default null, p_break int default null, p_reset boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform ensure_profile();
  if not p_reset and (p_focus is null or p_focus not between 900 and 10800) then raise exception 'Focus time must be between 15 minutes and 3 hours'; end if;
  if not p_reset and (p_break is null or p_break not between 60 and 3600) then raise exception 'Break must be between 1 and 60 minutes'; end if;
  update profiles set focus_seconds = case when p_reset then null else p_focus end,
                      break_seconds = case when p_reset then null else p_break end
  where user_id = auth.uid();
  return my_profile();
end $$;

-- room timer: anyone in a pair room, only the host in a group room; only between blocks
create or replace function public.set_room_timer(p_focus int default null, p_break int default null, p_reset boolean default false) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text := my_room(); r rooms;
begin
  if c is null then raise exception 'You are not in a room'; end if;
  select * into r from rooms where code = c for update;
  if r.kind = 'group' and r.created_by <> auth.uid() then raise exception 'Only the host can change the group timer'; end if;
  if room_phase(r) <> 'idle' then raise exception 'Change the timer between blocks'; end if;
  if not p_reset and (p_focus is null or p_focus not between 900 and 10800) then raise exception 'Focus time must be between 15 minutes and 3 hours'; end if;
  if not p_reset and (p_break is null or p_break not between 60 and 3600) then raise exception 'Break must be between 1 and 60 minutes'; end if;
  update rooms set focus_seconds = case when p_reset then null else p_focus end,
                   break_seconds = case when p_reset then null else p_break end
  where code = c;
  return room_state();
end $$;

create or replace function public.my_profile() returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles;
begin
  perform ensure_profile();
  select * into p from profiles where user_id = auth.uid();
  return jsonb_build_object('user_id', p.user_id, 'username', p.username, 'display_name', name_of(p.user_id),
    'tz', p.tz, 'share_stats', p.share_stats, 'goal_kind', p.goal_kind, 'goal_target', p.goal_target,
    'focus_seconds', p.focus_seconds, 'break_seconds', p.break_seconds,
    'default_focus', (select focus_seconds from app_config), 'default_break', (select break_seconds from app_config));
end $$;

create or replace function public.start_focus(p_id uuid, p_topic bigint default null) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare r focus_sessions;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  insert into focus_sessions (id, user_id, topic_id, source, status, started_at, planned_seconds)
  values (p_id, auth.uid(), p_topic, 'live', 'running', now(), (select (my_lengths(auth.uid())).f)) on conflict (id) do nothing;
  select * into r from focus_sessions where id = p_id;
  if r.user_id <> auth.uid() then raise exception 'Session id already in use'; end if;
  return r.started_at;
end $$;

create or replace function public.finish_focus(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r focus_sessions;
begin
  select * into r from focus_sessions where id = p_id and user_id = auth.uid() for update;
  if not found then raise exception 'Unknown session'; end if;
  if r.status = 'completed' then return jsonb_build_object('status', r.status, 'started_at', r.started_at, 'ended_at', r.ended_at, 'repeat', true); end if;
  if r.status = 'abandoned' then raise exception 'This session was abandoned'; end if;
  if r.block_id is not null then raise exception 'Shared sessions finish through the room timer'; end if;
  if now() < r.started_at + plan_len(r.planned_seconds) - interval '5 seconds' then raise exception 'This session is not finished yet'; end if;
  -- the same person can't earn two overlapping blocks (two devices at once)
  if exists (select 1 from focus_sessions where user_id = r.user_id and id <> r.id and status = 'completed' and source = 'live'
             and ended_at > r.started_at and started_at < now()) then
    update focus_sessions set status = 'abandoned', ended_at = now() where id = r.id;
    raise exception 'Overlaps a session you already finished on another device';
  end if;
  update focus_sessions set status = 'completed', ended_at = now(), minutes = round(extract(epoch from plan_len(r.planned_seconds)) / 60)::int where id = r.id returning * into r;
  return jsonb_build_object('status', r.status, 'started_at', r.started_at, 'ended_at', r.ended_at, 'repeat', false);
end $$;

create or replace function public.sweep_room_sessions(p_user uuid default null) returns void
language sql security definer set search_path = public as $$
  update focus_sessions set status = 'abandoned', ended_at = now()
  where status = 'running' and block_id is not null and (p_user is null or user_id = p_user)
    and now() > started_at + plan_len(planned_seconds) + interval '10 minutes'
$$;

create or replace function public.start_block(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare b uuid := gen_random_uuid(); cfg app_config; fs int; bs int;
begin
  select * into cfg from app_config;
  select coalesce(focus_seconds, cfg.focus_seconds), coalesce(break_seconds, cfg.break_seconds) into fs, bs from rooms where code = p_code;
  update rooms set block_id = b, focus_started_at = now(), focus_ends_at = now() + make_interval(secs => fs),
                   break_ends_at = now() + make_interval(secs => fs + bs)
  where code = p_code;
  insert into focus_sessions (id, user_id, topic_id, source, status, started_at, room_code, block_id, last_seen, planned_seconds)
  select gen_random_uuid(), m.user_id, t.topic_id, 'live', 'running', now(), p_code, b, now(), fs
  from room_members m left join ready_topics t on t.user_id = m.user_id
  where m.room_code = p_code and m.ready;
  update room_members set ready = false where room_code = p_code;
end $$;

create or replace function public.room_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text := my_room(); r rooms; cfg app_config;
begin
  if c is null then return null; end if;
  perform sweep_room_sessions(auth.uid());
  select * into r from rooms where code = c;
  select * into cfg from app_config;
  return jsonb_build_object(
    'server_now', now(), 'code', r.code, 'kind', r.kind, 'max_members', r.max_members, 'host', r.created_by,
    'phase', room_phase(r), 'block_id', r.block_id, 'focus_started_at', r.focus_started_at, 'focus_ends_at', r.focus_ends_at,
    'break_ends_at', r.break_ends_at, 'focus_seconds', coalesce(r.focus_seconds, cfg.focus_seconds), 'break_seconds', coalesce(r.break_seconds, cfg.break_seconds), 'custom_timer', r.focus_seconds is not null,
    'members', (select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', m.display_name, 'ready', m.ready, 'is_me', m.user_id = auth.uid(),
                  'block', (select status from focus_sessions f where f.block_id = r.block_id and f.user_id = m.user_id)) order by m.joined_at)
                from room_members m where m.room_code = c),
    'flowers', (select count(*) from shared_flowers f
                where f.members @> (select array_agg(user_id) from room_members where room_code = c) and auth.uid() = any (f.members)));
end $$;

create or replace function public.room_ping() returns text
language plpgsql security definer set search_path = public as $$
declare f focus_sessions;
begin
  select * into f from focus_sessions where user_id = auth.uid() and status = 'running' and block_id is not null for update;
  if not found then return 'none'; end if;
  if now() >= f.started_at + plan_len(f.planned_seconds) then return 'ended'; end if;
  if now() - coalesce(f.last_seen, f.started_at) > interval '5 minutes' then
    update focus_sessions set status = 'abandoned', ended_at = now() where id = f.id;
    return 'abandoned';
  end if;
  update focus_sessions set last_seen = now() where id = f.id;
  return 'ok';
end $$;

create or replace function public.finish_block() returns jsonb
language plpgsql security definer set search_path = public as $$
declare f focus_sessions; ends timestamptz; out_status text := 'none'; blk uuid; n int; done_n int;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  for f in select * from focus_sessions where user_id = auth.uid() and block_id is not null and status = 'running' order by started_at loop
    perform pg_advisory_xact_lock(hashtextextended(f.block_id::text, 0));  -- serialise finishers of one block
    select * into f from focus_sessions where id = f.id;
    blk := f.block_id; ends := f.started_at + plan_len(f.planned_seconds);
    if f.status = 'running' then
      if now() < ends - interval '2 seconds' then out_status := 'not_yet'; continue; end if;
      if least(now(), ends) - coalesce(f.last_seen, f.started_at) > interval '5 minutes' or now() > ends + interval '10 minutes' then
        update focus_sessions set status = 'abandoned', ended_at = now() where id = f.id; out_status := 'abandoned'; continue;
      end if;
      update focus_sessions set status = 'completed', ended_at = ends, minutes = round(extract(epoch from plan_len(f.planned_seconds)) / 60)::int where id = f.id;
    end if;
    out_status := 'completed';
    select count(*), count(*) filter (where status = 'completed') into n, done_n from focus_sessions where block_id = blk;
    if n >= 2 and done_n = n then
      insert into shared_flowers (block_id, room_code, members)
      select blk, f.room_code, array_agg(user_id order by user_id) from focus_sessions where block_id = blk
      on conflict (block_id) do nothing;
    end if;
  end loop;
  if blk is null then  -- nothing running: report my latest block (retry after completion, or after giving up)
    select * into f from focus_sessions where user_id = auth.uid() and block_id is not null
      and started_at > now() - interval '3 hours 15 minutes' order by started_at desc limit 1;
    if found then blk := f.block_id; out_status := f.status; end if;
  end if;
  return jsonb_build_object('status', out_status, 'block_id', blk,
                            'flower', blk is not null and exists (select 1 from shared_flowers where block_id = blk));
end $$;

create or replace function public.progress_of(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  tz  text := coalesce((select tz from profiles where user_id = p_user), 'Asia/Kolkata');
  st  jsonb := streak_info(p_user);
  m   jsonb;
  ach jsonb;
  xp  int;
  lvl int;
begin
  with s as (select ended_at at time zone tz loc, block_id, coalesce(minutes, 30) mins from focus_sessions
             where user_id = p_user and status = 'completed' and source in ('live', 'legacy'))
  select jsonb_build_object(
    'sessions', (select count(*) from s),
    'focus_min', (select coalesce(sum(mins), 0) from s),
    'day_max',  (select coalesce(max(c), 0) from (select count(*) c from s group by loc::date) q),
    'owl',      (select count(*) from s where extract(hour from loc) < 4),
    'bird',     (select count(*) from s where extract(hour from loc) between 5 and 7),
    'duo',      (select count(*) from s where block_id is not null),
    'best',     (st ->> 'best')::int,
    'friends',  (select count(*) from friendships where status = 'accepted' and p_user in (requester, addressee)),
    'flowers',  (select count(*) from shared_flowers where p_user = any (members)),
    'challenges', (select count(*) from challenge_members where user_id = p_user and status in ('joined', 'left'))) into m;

  select jsonb_agg(jsonb_build_object('id', a.id, 'icon', a.icon, 'name', a.name, 'desc', a.descr, 'xp', a.xp, 'need', a.need,
                                      'have', least((m ->> a.metric)::int, a.need), 'done', (m ->> a.metric)::int >= a.need) order by a.ord),
         coalesce(sum(a.xp) filter (where (m ->> a.metric)::int >= a.need), 0)
    into ach, xp
  from (values
    (1,  'first',    '🌱', 'First lock-in',    'Finish your first session',               'sessions',   1,   20),
    (2,  's10',      '🔟', 'Getting serious',  'Finish 10 sessions',                      'sessions',   10,  50),
    (3,  's50',      '📚', 'Bookworm',         'Finish 50 sessions',                      'sessions',   50,  100),
    (4,  's100',     '💯', 'Centurion',        'Finish 100 sessions',                     'sessions',   100, 200),
    (5,  's500',     '🏛️', 'Scholar',          'Finish 500 sessions',                     'sessions',   500, 500),
    (6,  'st3',      '🔥', 'On fire',          'Reach a 3-day streak',                    'best',       3,   30),
    (7,  'st7',      '🗓️', 'Week warrior',     'Reach a 7-day streak',                    'best',       7,   75),
    (8,  'st30',     '🌋', 'Unstoppable',      'Reach a 30-day streak',                   'best',       30,  300),
    (9,  'day4',     '⚡', 'Power day',        'Finish 4 sessions in one day',            'day_max',    4,   40),
    (10, 'day8',     '🚀', 'Marathon',         'Finish 8 sessions in one day',            'day_max',    8,   120),
    (11, 'owl',      '🦉', 'Night owl',        'Finish a session between midnight and 4 am', 'owl',     1,   25),
    (12, 'bird',     '🐣', 'Early bird',       'Finish a session between 5 and 8 am',     'bird',       1,   25),
    (13, 'friend1',  '👋', 'Squad up',         'Add your first friend',                   'friends',    1,   20),
    (14, 'friend5',  '👯', 'Study crew',       'Have 5 friends',                          'friends',    5,   60),
    (15, 'duo',      '🤝', 'Better together',  'Finish a shared block in a room',         'duo',        1,   30),
    (16, 'garden',   '🌸', 'Garden party',     'Grow 10 shared flowers',                  'flowers',    10,  100),
    (17, 'challenge','🏁', 'Challenger',       'Join a challenge',                        'challenges', 1,   20)
  ) a(ord, id, icon, name, descr, metric, need, xp);

  xp := xp + (m ->> 'focus_min')::int / 3 + 5 * (m ->> 'duo')::int;  -- 10 XP per 30 focus minutes, whatever the session length
  if is_god(p_user) then  -- god user: every badge unlocked, level 99
    select jsonb_agg(e || jsonb_build_object('have', e -> 'need', 'done', true)) into ach from jsonb_array_elements(ach) e;
    xp := greatest(xp, 485100);
  end if;
  lvl := floor((1 + sqrt(1 + xp / 12.5)) / 2)::int;
  return jsonb_build_object('xp', xp, 'level', lvl, 'level_xp', 50 * lvl * (lvl - 1), 'next_xp', 50 * (lvl + 1) * lvl,
                            'achievements', ach, 'streak', st, 'god', is_god(p_user));
end $$;

-- chat replies: a reply must point at a message in the same room
alter table public.messages add column if not exists reply_to bigint references public.messages (id) on delete set null;
-- yes/no only (callable by users through the policy): never reveals which room a message is in
create or replace function public.reply_in_room(p_id bigint, p_room text) returns boolean
language sql stable security definer set search_path = public as $$ select exists (select 1 from messages where id = p_id and room_code = p_room) $$;
drop policy if exists "members write chat" on public.messages;
create policy "members write chat" on public.messages for insert to authenticated
  with check (user_id = auth.uid() and public.is_room_member(room_code)
              and (reply_to is null or public.reply_in_room(reply_to, room_code)));

do $$
begin
  revoke all on function public.plan_len(int), public.my_lengths(uuid) from public, anon, authenticated;
  revoke all on function public.set_session_length(int, int, boolean), public.set_room_timer(int, int, boolean) from public, anon;
  revoke all on function public.reply_in_room(bigint, text) from public, anon;
  grant execute on function public.set_session_length(int, int, boolean), public.set_room_timer(int, int, boolean), public.reply_in_room(bigint, text) to authenticated;
end $$;
