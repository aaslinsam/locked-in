-- 0002 social core: server-recorded focus sessions (+ history backfill), profiles/usernames, friends,
-- friend links, privacy-safe stats summaries. Additive only: old clients keep working.
-- Idempotent: safe to run again.

-- ---------- config (read only through functions) ----------
create table if not exists public.app_config (
  id              int primary key default 1 check (id = 1),
  focus_seconds   int not null default 1800 check (focus_seconds between 10 and 7200),
  break_seconds   int not null default 600  check (break_seconds between 5 and 3600),
  legacy_cutoff   timestamptz not null default now()  -- sessions ending before this, found in study_data, count as legacy (ranked)
);
insert into public.app_config (id) values (1) on conflict do nothing;
alter table public.app_config enable row level security;  -- no policies: functions only

create or replace function public.public_config() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('focus_seconds', focus_seconds, 'break_seconds', break_seconds, 'server_now', now()) from app_config
$$;

-- shared weekly reset: Monday 00:00 Asia/Kolkata
create or replace function public.week_start(p timestamptz default now()) returns timestamptz
language sql stable set search_path = public as $$
  select date_trunc('week', p at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata'
$$;

-- ---------- profiles ----------
create table if not exists public.profiles (
  user_id      uuid primary key references auth.users (id) on delete cascade,
  username     text unique check (username ~ '^[a-z0-9_]{3,20}$'),  -- stored lower-case: uniqueness is case-insensitive
  display_name text not null default '' check (char_length(display_name) <= 40),
  tz           text not null default 'Asia/Kolkata',
  share_stats  boolean not null default true,
  goal_kind    text check (goal_kind in ('sessions', 'minutes')),
  goal_target  int check (goal_target between 1 and 100000),
  created_at   timestamptz not null default now()
);
alter table public.profiles enable row level security;
drop policy if exists "own profile" on public.profiles;
create policy "own profile" on public.profiles for select to authenticated using (user_id = auth.uid());

-- display name without ever falling back to the email address
create or replace function public.name_of(p_user uuid) returns text
language sql stable security definer set search_path = public as $$
  select left(coalesce(
    nullif(trim((select display_name from profiles where user_id = p_user)), ''),
    nullif(trim((select coalesce(raw_user_meta_data ->> 'full_name', raw_user_meta_data ->> 'name') from auth.users where id = p_user)), ''),
    (select '@' || username from profiles where user_id = p_user),
    'Friend'), 40)
$$;

create or replace function public.ensure_profile() returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  insert into profiles (user_id, display_name)
  select auth.uid(), left(coalesce(nullif(trim(coalesce(raw_user_meta_data ->> 'full_name', raw_user_meta_data ->> 'name')), ''), ''), 40)
  from auth.users where id = auth.uid()
  on conflict (user_id) do nothing;
end $$;

create or replace function public.my_profile() returns jsonb
language plpgsql security definer set search_path = public as $$
declare p profiles;
begin
  perform ensure_profile();
  select * into p from profiles where user_id = auth.uid();
  return jsonb_build_object('user_id', p.user_id, 'username', p.username, 'display_name', name_of(p.user_id),
    'tz', p.tz, 'share_stats', p.share_stats, 'goal_kind', p.goal_kind, 'goal_target', p.goal_target);
end $$;

create or replace function public.set_username(p_username text) returns text
language plpgsql security definer set search_path = public as $$
declare u text := lower(trim(leading '@' from trim(coalesce(p_username, ''))));
begin
  perform ensure_profile();
  if u !~ '^[a-z0-9_]{3,20}$' then raise exception 'Usernames are 3 to 20 letters, numbers or underscores'; end if;
  if exists (select 1 from profiles where username = u and user_id <> auth.uid()) then raise exception 'That username is taken'; end if;
  update profiles set username = u where user_id = auth.uid();
  return u;
exception when unique_violation then raise exception 'That username is taken';
end $$;

create or replace function public.update_profile(p_display_name text default null, p_tz text default null, p_share_stats boolean default null,
                                                 p_goal_kind text default null, p_goal_target int default null, p_clear_goal boolean default false)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform ensure_profile();
  if p_tz is not null and not exists (select 1 from pg_timezone_names where name = p_tz) then raise exception 'Unknown time zone'; end if;
  if p_goal_kind is not null and p_goal_kind not in ('sessions', 'minutes') then raise exception 'Goal must be sessions or minutes'; end if;
  update profiles set
    display_name = coalesce(left(trim(p_display_name), 40), display_name),
    tz           = coalesce(p_tz, tz),
    share_stats  = coalesce(p_share_stats, share_stats),
    goal_kind    = case when p_clear_goal then null else coalesce(p_goal_kind, goal_kind) end,
    goal_target  = case when p_clear_goal then null else coalesce(p_goal_target, goal_target) end
  where user_id = auth.uid();
  return my_profile();
end $$;

-- ---------- focus sessions: one row per block, written only by functions ----------
create table if not exists public.focus_sessions (
  id          uuid primary key,
  user_id     uuid not null references auth.users (id) on delete cascade,
  topic_id    bigint,                         -- private: only the owner can read this table
  source      text not null check (source in ('live', 'legacy', 'import')),
  status      text not null check (status in ('running', 'completed', 'abandoned')),
  started_at  timestamptz not null,
  ended_at    timestamptz,
  minutes     int not null default 30 check (minutes between 0 and 600),
  room_code   text,
  block_id    uuid,
  last_seen   timestamptz,
  created_at  timestamptz not null default now()
);
create index if not exists focus_sessions_user_done on public.focus_sessions (user_id, status, ended_at);
create unique index if not exists focus_sessions_block_user on public.focus_sessions (block_id, user_id) where block_id is not null;
alter table public.focus_sessions enable row level security;
drop policy if exists "own sessions" on public.focus_sessions;
create policy "own sessions" on public.focus_sessions for select to authenticated using (user_id = auth.uid());

-- ranked minutes: completed live sessions plus history that existed on the server at migration time
create or replace function public.ranked_minutes(p_user uuid, p_from timestamptz default '-infinity', p_to timestamptz default 'infinity') returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(minutes), 0)::int from focus_sessions
  where user_id = p_user and status = 'completed' and source in ('live', 'legacy') and ended_at >= p_from and ended_at < p_to
$$;
-- competitive minutes (weekly standings, challenges): server-recorded live sessions only
create or replace function public.live_minutes(p_user uuid, p_from timestamptz, p_to timestamptz default 'infinity') returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(minutes), 0)::int from focus_sessions
  where user_id = p_user and status = 'completed' and source = 'live' and started_at >= p_from and ended_at <= p_to
$$;

-- streak in the person's own time zone; today counts as "not yet broken" until their day ends
create or replace function public.streak_of(p_user uuid) returns int
language sql stable security definer set search_path = public as $$
  with z as (select coalesce((select tz from profiles where user_id = p_user), 'Asia/Kolkata') tz),
  days as (select distinct (ended_at at time zone z.tz)::date d from focus_sessions, z
           where user_id = p_user and status = 'completed' and source in ('live', 'legacy')),
  t as (select (now() at time zone z.tz)::date today from z),
  a as (select case when exists (select 1 from days, t where d = t.today) then t.today else t.today - 1 end anchor from t),
  q as (select d, a.anchor - d off, row_number() over (order by d desc) rn from days, a where d <= a.anchor)
  select count(*)::int from q where off = rn - 1
$$;

create or replace function public.focus_len() returns interval
language sql stable security definer set search_path = public as $$ select make_interval(secs => focus_seconds) from app_config $$;

create or replace function public.start_focus(p_id uuid, p_topic bigint default null) returns timestamptz
language plpgsql security definer set search_path = public as $$
declare r focus_sessions;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  insert into focus_sessions (id, user_id, topic_id, source, status, started_at)
  values (p_id, auth.uid(), p_topic, 'live', 'running', now()) on conflict (id) do nothing;
  select * into r from focus_sessions where id = p_id;
  if r.user_id <> auth.uid() then raise exception 'Session id already in use'; end if;
  return r.started_at;
end $$;

-- atomic + idempotent: a retry returns the same completed row, never a second one
create or replace function public.finish_focus(p_id uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r focus_sessions;
begin
  select * into r from focus_sessions where id = p_id and user_id = auth.uid() for update;
  if not found then raise exception 'Unknown session'; end if;
  if r.status = 'completed' then return jsonb_build_object('status', r.status, 'started_at', r.started_at, 'ended_at', r.ended_at, 'repeat', true); end if;
  if r.status = 'abandoned' then raise exception 'This session was abandoned'; end if;
  if r.block_id is not null then raise exception 'Shared sessions finish through the room timer'; end if;
  if now() < r.started_at + focus_len() - interval '5 seconds' then raise exception 'This session is not finished yet'; end if;
  -- the same person can't earn two overlapping blocks (two devices at once)
  if exists (select 1 from focus_sessions where user_id = r.user_id and id <> r.id and status = 'completed' and source = 'live'
             and ended_at > r.started_at and started_at < now()) then
    update focus_sessions set status = 'abandoned', ended_at = now() where id = r.id;
    raise exception 'Overlaps a session you already finished on another device';
  end if;
  update focus_sessions set status = 'completed', ended_at = now(), minutes = round(extract(epoch from focus_len()) / 60)::int where id = r.id returning * into r;
  return jsonb_build_object('status', r.status, 'started_at', r.started_at, 'ended_at', r.ended_at, 'repeat', false);
end $$;

create or replace function public.abandon_focus(p_id uuid) returns void
language sql security definer set search_path = public as $$
  update focus_sessions set status = 'abandoned', ended_at = now()
  where id = p_id and user_id = auth.uid() and status = 'running' and block_id is null
$$;

-- personal history uploaded from a device (offline sessions, backup imports): never ranked
create or replace function public.import_sessions(p_items jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) > 5000 then raise exception 'Send at most 5000 sessions at a time'; end if;
  with x as (
    select (i ->> 'topic')::bigint topic, (i ->> 's')::numeric s, (i ->> 'e')::numeric e
    from jsonb_array_elements(p_items) i
    where jsonb_typeof(i -> 's') = 'number' and jsonb_typeof(i -> 'e') = 'number' and jsonb_typeof(i -> 'topic') in ('number', 'null')
  ), ok as (
    select * from x where e > s and e - s < 86400000 and e > 946684800000 and to_timestamp(e / 1000) <= now() + interval '2 minutes'
  ), ins as (
    insert into focus_sessions (id, user_id, topic_id, source, status, started_at, ended_at)
    select md5(auth.uid()::text || ':' || coalesce(topic, 0) || ':' || e::bigint)::uuid, auth.uid(), topic, 'import', 'completed', to_timestamp(s / 1000), to_timestamp(e / 1000)
    from ok
    where not exists (select 1 from focus_sessions f where f.user_id = auth.uid() and f.status = 'completed'
                      and f.ended_at between to_timestamp(e / 1000) - interval '2 seconds' and to_timestamp(e / 1000) + interval '2 seconds')
    on conflict (id) do nothing returning 1
  ) select count(*) into n from ins;
  return n;
end $$;

-- deleting a topic (or all data) in the app also deletes its server rows, so they don't come back on the next sync
create or replace function public.forget_sessions(p_topic bigint default null) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  delete from focus_sessions where user_id = auth.uid() and (p_topic is null or topic_id = p_topic) and status <> 'running';
  get diagnostics n = row_count;
  return n;
end $$;

-- legacy backfill from the server copy of study_data. Run from the SQL editor only (not granted to users).
-- Formats handled: a bare end timestamp in ms (oldest app), {s,e} in ms, and numeric strings of either.
create or replace function public.backfill_legacy() returns int
language plpgsql security definer set search_path = public as $$
declare n int; cut timestamptz := (select legacy_cutoff from app_config);
begin
  with x as (
    select d.user_id,
           case when jsonb_typeof(t -> 'id') = 'number' then (t ->> 'id')::numeric::bigint
                when jsonb_typeof(t -> 'id') = 'string' and t ->> 'id' ~ '^\d{1,18}$' then (t ->> 'id')::bigint end topic,
           case when jsonb_typeof(s) = 'number' then (s #>> '{}')::numeric
                when jsonb_typeof(s) = 'string' and s #>> '{}' ~ '^\d{10,15}(\.\d+)?$' then (s #>> '{}')::numeric
                when jsonb_typeof(s) = 'object' and (s ->> 'e') ~ '^\d{10,15}(\.\d+)?$' then (s ->> 'e')::numeric end e,
           case when jsonb_typeof(s) = 'object' and (s ->> 's') ~ '^\d{10,15}(\.\d+)?$' then (s ->> 's')::numeric end st,
           jsonb_typeof(s) = 'object' and s ? 'id' has_id
    from study_data d,
         jsonb_array_elements(case when jsonb_typeof(d.topics) = 'array' then d.topics else '[]'::jsonb end) t,
         jsonb_array_elements(case when jsonb_typeof(t -> 'sessions') = 'array' then t -> 'sessions' else '[]'::jsonb end) s
  ), ok as (
    select user_id, topic, e, coalesce(st, e - 1800000) st from x
    where not has_id and e is not null and e > 946684800000 and to_timestamp(e / 1000) <= cut
      and coalesce(st, e - 1800000) < e
  ), ins as (
    insert into focus_sessions (id, user_id, topic_id, source, status, started_at, ended_at)
    select distinct on (user_id, topic, e::bigint)
           md5(user_id::text || ':' || coalesce(topic, 0) || ':' || e::bigint)::uuid, user_id, topic, 'legacy', 'completed', to_timestamp(st / 1000), to_timestamp(e / 1000)
    from ok
    on conflict (id) do update set source = 'legacy' where focus_sessions.source = 'import'
    returning 1
  ) select count(*) into n from ins;
  return n;
end $$;

select public.backfill_legacy();

-- ---------- friends ----------
create table if not exists public.friendships (
  id           uuid primary key default gen_random_uuid(),
  requester    uuid not null references auth.users (id) on delete cascade,
  addressee    uuid not null references auth.users (id) on delete cascade,
  status       text not null check (status in ('pending', 'accepted')),
  created_at   timestamptz not null default now(),
  responded_at timestamptz,
  check (requester <> addressee)
);
create unique index if not exists friendships_pair on public.friendships (least(requester, addressee), greatest(requester, addressee));
alter table public.friendships enable row level security;
drop policy if exists "own friendships" on public.friendships;
create policy "own friendships" on public.friendships for select to authenticated using (auth.uid() in (requester, addressee));

create or replace function public.is_friend(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from friendships where status = 'accepted'
                 and least(requester, addressee) = least(a, b) and greatest(requester, addressee) = greatest(a, b))
$$;

-- shared by username requests and friend links. Serialised per pair so two people adding each other at once end up friends.
create or replace function public.befriend(p_target uuid, p_auto_accept boolean) returns text
language plpgsql security definer set search_path = public as $$
declare f friendships; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'Please sign in first'; end if;
  if p_target = uid then raise exception 'That''s you! Share your link with a friend instead.'; end if;
  perform pg_advisory_xact_lock(hashtextextended(least(uid, p_target)::text || greatest(uid, p_target)::text, 0));
  select * into f from friendships where least(requester, addressee) = least(uid, p_target) and greatest(requester, addressee) = greatest(uid, p_target);
  if found then
    if f.status = 'accepted' then return 'already_friends'; end if;
    if f.requester = uid and not p_auto_accept then return 'already_sent'; end if;
    update friendships set status = 'accepted', responded_at = now() where id = f.id;  -- they asked me too, or I used their link
    return 'accepted';
  end if;
  if (select count(*) from friendships where requester = uid and status = 'pending') >= 50 then raise exception 'You have too many pending requests'; end if;
  insert into friendships (requester, addressee, status, responded_at)
  values (uid, p_target, case when p_auto_accept then 'accepted' else 'pending' end, case when p_auto_accept then now() end);
  return case when p_auto_accept then 'accepted' else 'sent' end;
end $$;
revoke all on function public.befriend(uuid, boolean) from public, anon, authenticated;

create or replace function public.send_friend_request(p_username text) returns text
language plpgsql security definer set search_path = public as $$
declare target uuid;
begin
  perform ensure_profile();
  select user_id into target from profiles where username = lower(trim(leading '@' from trim(coalesce(p_username, ''))));
  if target is null then raise exception 'No one has that username'; end if;
  return befriend(target, false);
end $$;

create or replace function public.respond_friend_request(p_id uuid, p_accept boolean) returns text
language plpgsql security definer set search_path = public as $$
begin
  if p_accept then
    update friendships set status = 'accepted', responded_at = now() where id = p_id and addressee = auth.uid() and status = 'pending';
  else
    delete from friendships where id = p_id and addressee = auth.uid() and status = 'pending';
  end if;
  if not found then
    if exists (select 1 from friendships where id = p_id and auth.uid() in (requester, addressee) and status = 'accepted') then return 'already_friends'; end if;
    raise exception 'That request is no longer pending';
  end if;
  return case when p_accept then 'accepted' else 'declined' end;
end $$;

create or replace function public.cancel_friend_request(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from friendships where id = p_id and requester = auth.uid() and status = 'pending';
  if not found then raise exception 'That request is no longer pending'; end if;
end $$;

-- ---------- friend links (revocable, high-entropy) ----------
create table if not exists public.friend_links (
  token      text primary key check (char_length(token) >= 32),
  user_id    uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now(),
  revoked_at timestamptz
);
create unique index if not exists friend_links_one_active on public.friend_links (user_id) where revoked_at is null;
alter table public.friend_links enable row level security;
drop policy if exists "own links" on public.friend_links;
create policy "own links" on public.friend_links for select to authenticated using (user_id = auth.uid());

create or replace function public.my_friend_link(p_reset boolean default false) returns text
language plpgsql security definer set search_path = public as $$
declare t text;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if p_reset then update friend_links set revoked_at = now() where user_id = auth.uid() and revoked_at is null; end if;
  select token into t from friend_links where user_id = auth.uid() and revoked_at is null;
  if t is null then
    t := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');  -- 244 random bits
    insert into friend_links (token, user_id) values (t, auth.uid());
  end if;
  return t;
end $$;

create or replace function public.revoke_friend_link() returns void
language sql security definer set search_path = public as $$
  update friend_links set revoked_at = now() where user_id = auth.uid() and revoked_at is null
$$;

create or replace function public.peek_friend_link(p_token text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('name', name_of(l.user_id), 'username', (select username from profiles where user_id = l.user_id),
                            'is_me', l.user_id = auth.uid(), 'already_friends', is_friend(l.user_id, auth.uid()))
  from friend_links l where l.token = p_token and l.revoked_at is null and auth.uid() is not null
$$;

create or replace function public.use_friend_link(p_token text) returns text
language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  perform ensure_profile();
  select user_id into owner from friend_links where token = p_token and revoked_at is null;
  if owner is null then raise exception 'This friend link was reset or doesn''t exist. Ask for a new one.'; end if;
  return befriend(owner, true);
end $$;

-- ---------- privacy-safe stats ----------
-- stats card for one person, or null fields when they don't share (always full for yourself)
create or replace function public.stats_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when p_user = auth.uid() or coalesce((select share_stats from profiles where user_id = p_user), true) then
    jsonb_build_object('shares', true, 'tier_minutes', ranked_minutes(p_user), 'streak', streak_of(p_user),
                       'week_minutes', live_minutes(p_user, week_start()))
  else jsonb_build_object('shares', false) end
$$;
revoke all on function public.stats_card(uuid) from public, anon, authenticated;

create or replace function public.friends_overview() returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid();
begin
  perform ensure_profile();
  return jsonb_build_object(
    'me', my_profile() || stats_card(uid),
    'week_start', week_start(), 'week_end', week_start() + interval '7 days',
    'friends', coalesce((select jsonb_agg(jsonb_build_object('user_id', o, 'name', name_of(o), 'username', (select username from profiles where user_id = o),
                                                            'since', f.responded_at) || stats_card(o) order by name_of(o))
                         from friendships f, lateral (select case when f.requester = uid then f.addressee else f.requester end o) x
                         where f.status = 'accepted' and uid in (f.requester, f.addressee)), '[]'),
    'incoming', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'user_id', f.requester, 'name', name_of(f.requester),
                                                             'username', (select username from profiles where user_id = f.requester), 'at', f.created_at) order by f.created_at desc)
                          from friendships f where f.addressee = uid and f.status = 'pending'), '[]'),
    'outgoing', coalesce((select jsonb_agg(jsonb_build_object('id', f.id, 'user_id', f.addressee, 'name', name_of(f.addressee),
                                                             'username', (select username from profiles where user_id = f.addressee), 'at', f.created_at) order by f.created_at desc)
                          from friendships f where f.requester = uid and f.status = 'pending'), '[]'));
end $$;

-- weekly standings: you plus accepted friends who share stats. rank() gives equal totals the same place.
create or replace function public.friends_leaderboard() returns table (place bigint, user_id uuid, name text, username text, week_minutes int, tier_minutes int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with people as (
    select auth.uid() u
    union
    select case when f.requester = auth.uid() then f.addressee else f.requester end
    from friendships f where f.status = 'accepted' and auth.uid() in (f.requester, f.addressee)
  ), s as (
    select u, live_minutes(u, week_start()) wm from people
    where u = auth.uid() or coalesce((select share_stats from profiles where profiles.user_id = u), true)
  )
  select rank() over (order by wm desc), u, name_of(u), (select username from profiles where profiles.user_id = u), wm, ranked_minutes(u), u = auth.uid()
  from s where auth.uid() is not null order by 1, 3
$$;

-- world ranking now reads server-recorded sessions (same columns as before, so old pages keep working)
drop function if exists public.leaderboard(int);
create function public.leaderboard(p_limit int default 100)
returns table (rank bigint, name text, minutes int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with t as (select user_id, board_name, ranked_minutes(user_id) minutes from study_data where board_name is not null),
  r as (select rank() over (order by minutes desc) rk, board_name, minutes, user_id from t)
  select rk, board_name, minutes, user_id = auth.uid() from r
  where rk <= greatest(1, least(p_limit, 200)) or user_id = auth.uid()
  order by rk, board_name
$$;

-- ---------- grants ----------
do $$
declare f text;
begin
  foreach f in array array[
    'public_config()', 'my_profile()', 'set_username(text)', 'update_profile(text,text,boolean,text,integer,boolean)',
    'start_focus(uuid,bigint)', 'finish_focus(uuid)', 'abandon_focus(uuid)', 'import_sessions(jsonb)', 'forget_sessions(bigint)',
    'send_friend_request(text)', 'respond_friend_request(uuid,boolean)', 'cancel_friend_request(uuid)',
    'my_friend_link(boolean)', 'revoke_friend_link()', 'peek_friend_link(text)', 'use_friend_link(text)',
    'friends_overview()', 'friends_leaderboard()', 'leaderboard(integer)', 'ensure_profile()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['backfill_legacy()', 'name_of(uuid)', 'ranked_minutes(uuid,timestamptz,timestamptz)', 'live_minutes(uuid,timestamptz,timestamptz)',
                           'streak_of(uuid)', 'is_friend(uuid,uuid)', 'focus_len()'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;
