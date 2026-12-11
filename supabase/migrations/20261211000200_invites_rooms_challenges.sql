-- 0003 study invites, shared room timer, shared garden, group rooms, challenges, inbox counts.
-- Additive: create-room / join-by-code keep the same function signatures. Idempotent.

-- ---------- rooms: kind, size, authoritative timer ----------
alter table public.rooms add column if not exists kind text not null default 'code';
alter table public.rooms add column if not exists max_members int not null default 2;
alter table public.rooms add column if not exists block_id uuid;
alter table public.rooms add column if not exists focus_started_at timestamptz;
alter table public.rooms add column if not exists focus_ends_at timestamptz;
alter table public.rooms add column if not exists break_ends_at timestamptz;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'rooms_kind_ok') then
    alter table public.rooms add constraint rooms_kind_ok check (kind in ('code', 'invite', 'group'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'rooms_size_ok') then
    alter table public.rooms add constraint rooms_size_ok check (max_members between 2 and 6);
  end if;
end $$;
alter table public.room_members add column if not exists ready boolean not null default false;

-- the topic you study in a shared block stays private: kept here, readable by nobody but functions
create table if not exists public.ready_topics (
  user_id  uuid primary key references auth.users (id) on delete cascade,
  topic_id bigint
);
alter table public.ready_topics enable row level security;

create or replace function public.new_room_code() returns text
language plpgsql volatile security definer set search_path = public as $$
declare c text;
begin
  loop
    c := '';
    for i in 1..6 loop c := c || substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1); end loop;
    exit when not exists (select 1 from rooms where code = c);
  end loop;
  return c;
end $$;

create or replace function public.room_name(p_name text) returns text
language sql stable security definer set search_path = public as $$
  select left(coalesce(nullif(trim(p_name), ''), name_of(auth.uid())), 40)
$$;

create or replace function public.create_room(p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if exists (select 1 from room_members where user_id = auth.uid()) then raise exception 'You are already in a room'; end if;
  c := new_room_code();
  insert into rooms (code, created_by) values (c, auth.uid());
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), room_name(p_name));
  return c;
end $$;

create or replace function public.create_group_room(p_name text, p_max int default 4) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if p_max not between 3 and 6 then raise exception 'Group rooms hold 3 to 6 people'; end if;
  if exists (select 1 from room_members where user_id = auth.uid()) then raise exception 'You are already in a room'; end if;
  c := new_room_code();
  insert into rooms (code, created_by, kind, max_members) values (c, auth.uid(), 'group', p_max);
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), room_name(p_name));
  return c;
end $$;

create or replace function public.join_room(p_code text, p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare c text := upper(trim(p_code)); r rooms;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if exists (select 1 from room_members where user_id = auth.uid()) then raise exception 'You are already in a room'; end if;
  select * into r from rooms where code = c for update;  -- lock so two people can't both take the last seat
  if not found then raise exception 'No room with that code'; end if;
  if r.kind = 'group' then raise exception 'Group rooms are invite-only'; end if;
  if (select count(*) from room_members where room_code = c) >= r.max_members then raise exception 'That room is already full'; end if;
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), room_name(p_name));
  return c;
end $$;

-- leaving during a focus block abandons your attempt (zero credit). Host passes to the longest-standing member.
create or replace function public.leave_room_for(p_user uuid) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  select room_code into c from room_members where user_id = p_user;
  if c is null then return null; end if;
  perform 1 from rooms where code = c for update;
  update focus_sessions set status = 'abandoned', ended_at = now() where user_id = p_user and status = 'running' and block_id is not null;
  delete from room_members where user_id = p_user;
  delete from ready_topics where user_id = p_user;
  if not exists (select 1 from room_members where room_code = c) then
    delete from rooms where code = c;  -- last one out removes the room and its chat
  else
    update rooms set created_by = (select user_id from room_members where room_code = c order by joined_at limit 1)
    where code = c and created_by = p_user;
  end if;
  return c;
end $$;
revoke all on function public.leave_room_for(uuid) from public, anon, authenticated;

create or replace function public.leave_room() returns void
language plpgsql security definer set search_path = public as $$
begin perform leave_room_for(auth.uid()); end $$;

-- ---------- shared garden ----------
create table if not exists public.shared_flowers (
  block_id   uuid primary key,              -- one flower per block, so retries can't duplicate it
  room_code  text not null,
  members    uuid[] not null,               -- everyone who completed the block, sorted
  created_at timestamptz not null default now()
);
create index if not exists shared_flowers_members on public.shared_flowers using gin (members);
alter table public.shared_flowers enable row level security;
drop policy if exists "own flowers" on public.shared_flowers;
create policy "own flowers" on public.shared_flowers for select to authenticated using (auth.uid() = any (members));

-- ---------- timer ----------
create or replace function public.room_phase(r rooms) returns text
language sql stable set search_path = public as $$
  select case when r.focus_ends_at is not null and now() < r.focus_ends_at then 'focus'
              when r.break_ends_at is not null and now() < r.break_ends_at then 'break' else 'idle' end
$$;

-- room blocks: a missed check-in of more than 5 minutes, or no claim within 10 minutes after the end, means abandoned
create or replace function public.sweep_room_sessions(p_user uuid default null) returns void
language sql security definer set search_path = public as $$
  update focus_sessions set status = 'abandoned', ended_at = now()
  where status = 'running' and block_id is not null and (p_user is null or user_id = p_user)
    and now() > started_at + focus_len() + interval '10 minutes'
$$;

create or replace function public.start_block(p_code text) returns void
language plpgsql security definer set search_path = public as $$
declare b uuid := gen_random_uuid(); cfg app_config;
begin
  select * into cfg from app_config;
  update rooms set block_id = b, focus_started_at = now(), focus_ends_at = now() + make_interval(secs => cfg.focus_seconds),
                   break_ends_at = now() + make_interval(secs => cfg.focus_seconds + cfg.break_seconds)
  where code = p_code;
  insert into focus_sessions (id, user_id, topic_id, source, status, started_at, room_code, block_id, last_seen)
  select gen_random_uuid(), m.user_id, t.topic_id, 'live', 'running', now(), p_code, b, now()
  from room_members m left join ready_topics t on t.user_id = m.user_id
  where m.room_code = p_code and m.ready;
  update room_members set ready = false where room_code = p_code;
end $$;
revoke all on function public.start_block(text) from public, anon, authenticated;

-- auto-start: everyone in the room (2 or more) is ready and no block or break is running
create or replace function public.maybe_start(p_code text) returns boolean
language plpgsql security definer set search_path = public as $$
declare r rooms; n int; ready_n int;
begin
  select * into r from rooms where code = p_code;
  if room_phase(r) <> 'idle' then return false; end if;
  select count(*), count(*) filter (where ready) into n, ready_n from room_members where room_code = p_code;
  if n >= 2 and ready_n = n then perform start_block(p_code); return true; end if;
  return false;
end $$;
revoke all on function public.maybe_start(text) from public, anon, authenticated;

create or replace function public.my_room() returns text
language sql stable security definer set search_path = public as $$ select room_code from room_members where user_id = auth.uid() $$;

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
    'break_ends_at', r.break_ends_at, 'focus_seconds', cfg.focus_seconds, 'break_seconds', cfg.break_seconds,
    'members', (select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', m.display_name, 'ready', m.ready, 'is_me', m.user_id = auth.uid(),
                  'block', (select status from focus_sessions f where f.block_id = r.block_id and f.user_id = m.user_id)) order by m.joined_at)
                from room_members m where m.room_code = c),
    'flowers', (select count(*) from shared_flowers f
                where f.members @> (select array_agg(user_id) from room_members where room_code = c) and auth.uid() = any (f.members)));
end $$;

create or replace function public.set_ready(p_ready boolean, p_topic bigint default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text := my_room(); r rooms;
begin
  if c is null then raise exception 'You are not in a room'; end if;
  select * into r from rooms where code = c for update;
  if room_phase(r) = 'focus' then
    if p_ready then
      if exists (select 1 from focus_sessions where block_id = r.block_id and user_id = auth.uid()) then return room_state(); end if;
      raise exception 'A focus block is already running. You can join the next one.';
    end if;
    -- giving up mid-block: zero credit
    update focus_sessions set status = 'abandoned', ended_at = now() where block_id = r.block_id and user_id = auth.uid() and status = 'running';
  end if;
  update room_members set ready = p_ready where user_id = auth.uid();
  insert into ready_topics (user_id, topic_id) values (auth.uid(), p_topic)
  on conflict (user_id) do update set topic_id = excluded.topic_id;
  perform maybe_start(c);
  return room_state();
end $$;

-- group host can start once at least two people (host included) are ready; latecomers wait for the next block
create or replace function public.host_start() returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text := my_room(); r rooms;
begin
  if c is null then raise exception 'You are not in a room'; end if;
  select * into r from rooms where code = c for update;
  if r.created_by <> auth.uid() then raise exception 'Only the host can start the group timer'; end if;
  if room_phase(r) <> 'idle' then raise exception 'Wait for the current block or break to end'; end if;
  if not exists (select 1 from room_members where room_code = c and user_id = auth.uid() and ready) then raise exception 'Mark yourself ready first'; end if;
  if (select count(*) from room_members where room_code = c and ready) < 2 then raise exception 'At least two people need to be ready'; end if;
  perform start_block(c);
  return room_state();
end $$;

-- called by any client when a break ends: starts the next block if everyone is ready
create or replace function public.tick_room() returns jsonb
language plpgsql security definer set search_path = public as $$
declare c text := my_room();
begin
  if c is null then return null; end if;
  perform 1 from rooms where code = c for update;
  perform maybe_start(c);
  return room_state();
end $$;

-- heartbeat during a block. A gap of more than 5 minutes abandons the attempt.
create or replace function public.room_ping() returns text
language plpgsql security definer set search_path = public as $$
declare f focus_sessions;
begin
  select * into f from focus_sessions where user_id = auth.uid() and status = 'running' and block_id is not null for update;
  if not found then return 'none'; end if;
  if now() >= f.started_at + focus_len() then return 'ended'; end if;
  if now() - coalesce(f.last_seen, f.started_at) > interval '5 minutes' then
    update focus_sessions set status = 'abandoned', ended_at = now() where id = f.id;
    return 'abandoned';
  end if;
  update focus_sessions set last_seen = now() where id = f.id;
  return 'ok';
end $$;

-- claim completion of my block (idempotent). Awards the shared flower once everyone in the block completed.
create or replace function public.finish_block() returns jsonb
language plpgsql security definer set search_path = public as $$
declare f focus_sessions; ends timestamptz; out_status text := 'none'; blk uuid; n int; done_n int;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  for f in select * from focus_sessions where user_id = auth.uid() and block_id is not null and status = 'running' order by started_at loop
    perform pg_advisory_xact_lock(hashtextextended(f.block_id::text, 0));  -- serialise finishers of one block
    select * into f from focus_sessions where id = f.id;
    blk := f.block_id; ends := f.started_at + focus_len();
    if f.status = 'running' then
      if now() < ends - interval '2 seconds' then out_status := 'not_yet'; continue; end if;
      if least(now(), ends) - coalesce(f.last_seen, f.started_at) > interval '5 minutes' or now() > ends + interval '10 minutes' then
        update focus_sessions set status = 'abandoned', ended_at = now() where id = f.id; out_status := 'abandoned'; continue;
      end if;
      update focus_sessions set status = 'completed', ended_at = ends, minutes = round(extract(epoch from focus_len()) / 60)::int where id = f.id;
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
      and started_at > now() - focus_len() - interval '15 minutes' order by started_at desc limit 1;
    if found then blk := f.block_id; out_status := f.status; end if;
  end if;
  return jsonb_build_object('status', out_status, 'block_id', blk,
                            'flower', blk is not null and exists (select 1 from shared_flowers where block_id = blk));
end $$;

-- partner/group stats without raw study data: counts per day, streak, week, tier. Respects share_stats.
create or replace function public.room_summary() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', m.display_name, 'is_me', m.user_id = auth.uid())
         || case when m.user_id = auth.uid() or coalesce(p.share_stats, true) then
              jsonb_build_object('shares', true, 'tier_minutes', ranked_minutes(m.user_id), 'streak', streak_of(m.user_id),
                'week_minutes', live_minutes(m.user_id, week_start()),
                'sessions', (select count(*) from focus_sessions f where f.user_id = m.user_id and f.status = 'completed' and f.source in ('live', 'legacy')),
                'today', (select count(*) from focus_sessions f where f.user_id = m.user_id and f.status = 'completed' and f.source in ('live', 'legacy')
                          and (f.ended_at at time zone coalesce(p.tz, 'Asia/Kolkata'))::date = (now() at time zone coalesce(p.tz, 'Asia/Kolkata'))::date),
                'days', (select coalesce(jsonb_object_agg(d, n), '{}') from (
                          select (f.ended_at at time zone coalesce(p.tz, 'Asia/Kolkata'))::date::text d, count(*) n from focus_sessions f
                          where f.user_id = m.user_id and f.status = 'completed' and f.source in ('live', 'legacy') and f.ended_at > now() - interval '400 days'
                          group by 1) x))
            else jsonb_build_object('shares', false) end
         order by m.joined_at)
  from room_members m left join profiles p on p.user_id = m.user_id
  where m.room_code = my_room()
$$;

-- ---------- study invites ----------
create table if not exists public.study_invites (
  id           uuid primary key default gen_random_uuid(),
  from_user    uuid not null references auth.users (id) on delete cascade,
  to_user      uuid not null references auth.users (id) on delete cascade,
  kind         text not null check (kind in ('now', 'scheduled')),
  starts_at    timestamptz not null,       -- stored in UTC; shown in each person's local time
  expires_at   timestamptz not null,
  status       text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'cancelled')),
  room_code    text,
  note         text check (char_length(note) <= 140),
  group_room   boolean not null default false,  -- invite into an existing group room (room_code set when sent)
  created_at   timestamptz not null default now(),
  responded_at timestamptz,
  check (from_user <> to_user)
);
create index if not exists study_invites_to on public.study_invites (to_user, status, expires_at);
create index if not exists study_invites_from on public.study_invites (from_user, status, expires_at);
alter table public.study_invites enable row level security;
drop policy if exists "own invites" on public.study_invites;
create policy "own invites" on public.study_invites for select to authenticated using (auth.uid() in (from_user, to_user));

create or replace function public.send_invite(p_to uuid, p_starts_at timestamptz default null, p_note text default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare id uuid; c text := my_room(); grp boolean;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if not is_friend(auth.uid(), p_to) then raise exception 'You can only invite friends'; end if;
  if (select count(*) from study_invites where from_user = auth.uid() and status = 'pending' and expires_at > now()) >= 30 then
    raise exception 'You have too many open invites'; end if;
  grp := c is not null and (select kind from rooms where code = c) = 'group';
  if p_starts_at is null then
    -- a new "study now" replaces my earlier open one to the same friend
    update study_invites set status = 'cancelled', responded_at = now()
    where from_user = auth.uid() and to_user = p_to and kind = 'now' and status in ('pending', 'accepted') and expires_at > now();
    insert into study_invites (from_user, to_user, kind, starts_at, expires_at, room_code, group_room, note)
    values (auth.uid(), p_to, 'now', now(), now() + interval '15 minutes', case when grp then c end, grp, left(p_note, 140)) returning study_invites.id into id;
  else
    if p_starts_at < now() + interval '1 minute' then raise exception 'Pick a time in the future'; end if;
    if p_starts_at > now() + interval '60 days' then raise exception 'Pick a time within the next 60 days'; end if;
    insert into study_invites (from_user, to_user, kind, starts_at, expires_at, note)
    values (auth.uid(), p_to, 'scheduled', p_starts_at, p_starts_at + interval '1 hour', left(p_note, 140)) returning study_invites.id into id;
  end if;
  return id;
end $$;

create or replace function public.respond_invite(p_id uuid, p_accept boolean) returns text
language plpgsql security definer set search_path = public as $$
declare i study_invites;
begin
  select * into i from study_invites where id = p_id and to_user = auth.uid() for update;
  if not found then raise exception 'Invite not found'; end if;
  if i.status = 'accepted' and p_accept then return 'accepted'; end if;  -- retry-safe
  if i.status <> 'pending' then raise exception 'This invite was %', i.status; end if;
  if i.expires_at <= now() then raise exception 'This invite has expired'; end if;
  update study_invites set status = case when p_accept then 'accepted' else 'declined' end, responded_at = now() where id = p_id;
  return case when p_accept then 'accepted' else 'declined' end;
end $$;

create or replace function public.cancel_invite(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update study_invites set status = 'cancelled', responded_at = now()
  where id = p_id and status in ('pending', 'accepted') and expires_at > now()
    and (from_user = auth.uid() or (to_user = auth.uid() and status = 'accepted'));
  if not found then raise exception 'That invite can''t be cancelled any more'; end if;
end $$;

-- join the room for an accepted invite. Idempotent. If you're in another room, raises ROOM_CONFLICT:<code>
-- unless p_leave_current is true; your current membership is untouched until you choose.
create or replace function public.join_invite(p_id uuid, p_leave_current boolean default false) returns text
language plpgsql security definer set search_path = public as $$
declare i study_invites; cur text; r rooms; c text;
begin
  select * into i from study_invites where id = p_id and auth.uid() in (from_user, to_user) for update;
  if not found then raise exception 'Invite not found'; end if;
  if i.status = 'pending' and i.to_user = auth.uid() then raise exception 'Accept the invite first'; end if;
  if i.status = 'pending' then raise exception 'Your friend hasn''t accepted yet'; end if;
  if i.status <> 'accepted' then raise exception 'This invite was %', i.status; end if;
  if now() >= i.expires_at then raise exception 'This session has ended'; end if;
  if i.kind = 'scheduled' and now() < i.starts_at - interval '10 minutes' then raise exception 'You can join from 10 minutes before the start'; end if;
  cur := my_room();
  if i.room_code is not null and cur = i.room_code then return cur; end if;
  if cur is not null then
    if not p_leave_current then raise exception 'ROOM_CONFLICT:%', cur; end if;
    perform leave_room_for(auth.uid());
  end if;
  if i.room_code is not null then select * into r from rooms where code = i.room_code for update; end if;
  if r.code is null then
    if i.group_room then raise exception 'That group room has closed'; end if;
    c := new_room_code();
    insert into rooms (code, created_by, kind, max_members) values (c, i.from_user, 'invite', 2);
    update study_invites set room_code = c where id = p_id;
  else
    c := r.code;
    if (select count(*) from room_members where room_code = c) >= r.max_members then raise exception 'That room is already full'; end if;
  end if;
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), name_of(auth.uid()));
  return c;
end $$;

create or replace function public.my_invites() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'kind', i.kind, 'starts_at', i.starts_at, 'expires_at', i.expires_at,
           'status', case when i.status in ('pending', 'accepted') and i.expires_at <= now() then 'expired' else i.status end,
           'room_code', i.room_code, 'note', i.note, 'created_at', i.created_at, 'incoming', i.to_user = auth.uid(),
           'from_name', name_of(i.from_user), 'to_name', name_of(i.to_user), 'other', case when i.to_user = auth.uid() then i.from_user else i.to_user end,
           'group', i.group_room,
           'joined', exists (select 1 from room_members m where m.room_code = i.room_code and m.user_id = auth.uid()))
         order by i.starts_at), '[]')
  from study_invites i
  where auth.uid() in (i.from_user, i.to_user) and (i.expires_at > now() - interval '1 day')
$$;

create or replace function public.remove_friend(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from friendships where status = 'accepted'
    and least(requester, addressee) = least(auth.uid(), p_user) and greatest(requester, addressee) = greatest(auth.uid(), p_user);
  if not found then raise exception 'You are not friends'; end if;
  update study_invites set status = 'cancelled', responded_at = now()
  where status in ('pending', 'accepted') and expires_at > now()
    and ((from_user = auth.uid() and to_user = p_user) or (from_user = p_user and to_user = auth.uid()));
end $$;

-- ---------- challenges ----------
create table if not exists public.challenges (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid not null references auth.users (id) on delete cascade,
  title      text not null check (char_length(title) between 1 and 60),
  metric     text not null check (metric in ('sessions', 'minutes')),
  target     int not null check (target between 1 and 100000),
  starts_at  timestamptz not null,
  ends_at    timestamptz not null,
  created_at timestamptz not null default now(),
  check (ends_at > starts_at)
);
create table if not exists public.challenge_members (
  challenge_id  uuid not null references public.challenges (id) on delete cascade,
  user_id       uuid not null references auth.users (id) on delete cascade,
  status        text not null check (status in ('invited', 'joined', 'declined', 'left')),
  show_progress boolean not null default true,
  joined_at     timestamptz,
  primary key (challenge_id, user_id)
);
alter table public.challenges enable row level security;
alter table public.challenge_members enable row level security;

create or replace function public.in_challenge(p_id uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from challenge_members where challenge_id = p_id and user_id = auth.uid() and status in ('invited', 'joined'))
$$;
drop policy if exists "members read challenge" on public.challenges;
create policy "members read challenge" on public.challenges for select to authenticated using (public.in_challenge(id));
drop policy if exists "members read members" on public.challenge_members;
create policy "members read members" on public.challenge_members for select to authenticated using (public.in_challenge(challenge_id));

create or replace function public.create_challenge(p_title text, p_metric text, p_target int, p_starts_at timestamptz, p_ends_at timestamptz, p_friends uuid[])
returns uuid language plpgsql security definer set search_path = public as $$
declare id uuid; f uuid;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if p_ends_at <= greatest(p_starts_at, now()) then raise exception 'The end must be after the start and in the future'; end if;
  if p_ends_at - p_starts_at > interval '92 days' then raise exception 'Challenges can last up to 3 months'; end if;
  if p_starts_at < now() - interval '1 day' then raise exception 'The start can''t be in the past'; end if;
  if coalesce(array_length(p_friends, 1), 0) > 11 then raise exception 'Up to 12 people per challenge'; end if;
  insert into challenges (owner, title, metric, target, starts_at, ends_at)
  values (auth.uid(), trim(p_title), p_metric, p_target, p_starts_at, p_ends_at) returning challenges.id into id;
  insert into challenge_members (challenge_id, user_id, status, joined_at) values (id, auth.uid(), 'joined', now());
  foreach f in array coalesce(p_friends, '{}') loop
    if not is_friend(auth.uid(), f) then raise exception 'You can only invite friends'; end if;
    insert into challenge_members (challenge_id, user_id, status) values (id, f, 'invited') on conflict do nothing;
  end loop;
  return id;
end $$;

create or replace function public.respond_challenge(p_id uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  update challenge_members set status = case when p_accept then 'joined' else 'declined' end, joined_at = case when p_accept then now() end
  where challenge_id = p_id and user_id = auth.uid() and status = 'invited';
  if not found then raise exception 'No pending invite for that challenge'; end if;
end $$;

create or replace function public.leave_challenge(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from challenges where id = p_id and owner = auth.uid()) then delete from challenges where id = p_id; return; end if;
  update challenge_members set status = 'left' where challenge_id = p_id and user_id = auth.uid() and status = 'joined';
  if not found then raise exception 'You are not in that challenge'; end if;
end $$;

create or replace function public.set_challenge_visibility(p_id uuid, p_show boolean) returns void
language sql security definer set search_path = public as $$
  update challenge_members set show_progress = p_show where challenge_id = p_id and user_id = auth.uid()
$$;

-- qualifying = live server-recorded sessions that started and finished inside the challenge window
create or replace function public.my_challenges() returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'title', c.title, 'metric', c.metric, 'target', c.target,
           'starts_at', c.starts_at, 'ends_at', c.ends_at, 'owner', c.owner = auth.uid(), 'owner_name', name_of(c.owner),
           'my_status', me.status, 'show_progress', me.show_progress,
           'members', (select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'name', name_of(m.user_id), 'status', m.status, 'is_me', m.user_id = auth.uid(),
                         'progress', case when m.status = 'joined' and (m.show_progress or m.user_id = auth.uid()) then
                            (select case when c.metric = 'sessions' then count(*) else coalesce(sum(minutes), 0) end from focus_sessions f
                             where f.user_id = m.user_id and f.status = 'completed' and f.source = 'live'
                               and f.started_at >= c.starts_at and f.ended_at <= c.ends_at) end)
                       order by m.status, name_of(m.user_id))
                       from challenge_members m where m.challenge_id = c.id and m.status in ('invited', 'joined')))
         order by c.ends_at), '[]')
  from challenges c join challenge_members me on me.challenge_id = c.id and me.user_id = auth.uid()
  where me.status in ('invited', 'joined') and c.ends_at > now() - interval '14 days'
$$;

-- ---------- inbox badge ----------
create or replace function public.inbox_counts() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'requests', (select count(*) from friendships where addressee = auth.uid() and status = 'pending'),
    'invites', (select count(*) from study_invites where to_user = auth.uid() and status = 'pending' and expires_at > now()),
    'challenges', (select count(*) from challenge_members where user_id = auth.uid() and status = 'invited'),
    'starting', (select count(*) from study_invites where auth.uid() in (from_user, to_user) and status = 'accepted' and kind = 'scheduled'
                 and now() between starts_at - interval '10 minutes' and expires_at))
$$;

-- ---------- grants ----------
do $$
declare f text;
begin
  foreach f in array array[
    'create_room(text)', 'join_room(text,text)', 'leave_room()', 'create_group_room(text,integer)', 'room_state()', 'set_ready(boolean,bigint)',
    'host_start()', 'tick_room()', 'room_ping()', 'finish_block()', 'room_summary()', 'send_invite(uuid,timestamptz,text)',
    'respond_invite(uuid,boolean)', 'cancel_invite(uuid)', 'join_invite(uuid,boolean)', 'my_invites()', 'remove_friend(uuid)',
    'create_challenge(text,text,integer,timestamptz,timestamptz,uuid[])', 'respond_challenge(uuid,boolean)', 'leave_challenge(uuid)',
    'set_challenge_visibility(uuid,boolean)', 'my_challenges()', 'inbox_counts()', 'my_room()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
  foreach f in array array['new_room_code()', 'room_name(text)', 'room_phase(rooms)', 'sweep_room_sessions(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
end $$;

-- ---------- realtime (RLS decides who receives each change; no private columns in these tables) ----------
do $$
declare t text;
begin
  foreach t in array array['rooms', 'study_invites', 'friendships', 'challenge_members'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
