-- 0001 baseline: the schema already live in production (supabase.sql + couple.sql + leaderboard.sql).
-- Idempotent: safe to run on production, where it changes nothing.

-- Run once in Supabase: SQL Editor > New query > paste > Run.
create table if not exists public.study_data (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  name       text not null default '',
  topics     jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default now()
);

alter table public.study_data enable row level security;

-- Each signed-in user can only see and change their own row.
drop policy if exists "own row" on public.study_data;
create policy "own row" on public.study_data
  for all to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- Study together rooms. Run once in Supabase: SQL Editor > New query > paste > Run.
-- Safe to run again.

create table if not exists public.rooms (
  code       text primary key,
  created_by uuid not null references auth.users (id) on delete cascade,
  created_at timestamptz not null default now()
);

create table if not exists public.room_members (
  room_code    text not null references public.rooms (code) on delete cascade,
  user_id      uuid not null unique references auth.users (id) on delete cascade, -- one room per person
  display_name text not null default 'Partner',
  joined_at    timestamptz not null default now(),
  primary key (room_code, user_id)
);

create table if not exists public.messages (
  id         bigint generated always as identity primary key,
  room_code  text not null references public.rooms (code) on delete cascade,
  user_id    uuid not null references auth.users (id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 500),
  created_at timestamptz not null default now()
);
create index if not exists messages_room_time on public.messages (room_code, created_at);

-- helpers (security definer so policies don't recurse into room_members' own policy)
create or replace function public.is_room_member(p_code text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from room_members where room_code = p_code and user_id = auth.uid())
$$;

create or replace function public.is_partner(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from room_members a join room_members b on a.room_code = b.room_code
                 where a.user_id = auth.uid() and b.user_id = p_user and b.user_id <> a.user_id)
$$;

-- shortcut: codes use random(), 31^6 combinations and rooms close at 2 people; switch to gen_random_bytes if codes ever guard anything more
create or replace function public.create_room(p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if exists (select 1 from room_members where user_id = auth.uid()) then raise exception 'You are already in a room'; end if;
  loop
    c := '';
    for i in 1..6 loop c := c || substr('ABCDEFGHJKMNPQRSTUVWXYZ23456789', 1 + floor(random() * 31)::int, 1); end loop;
    exit when not exists (select 1 from rooms where code = c);
  end loop;
  insert into rooms (code, created_by) values (c, auth.uid());
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), left(coalesce(nullif(trim(p_name), ''), 'Partner'), 40));
  return c;
end $$;

create or replace function public.join_room(p_code text, p_name text) returns text
language plpgsql security definer set search_path = public as $$
declare c text := upper(trim(p_code));
begin
  if auth.uid() is null then raise exception 'Please sign in first'; end if;
  if exists (select 1 from room_members where user_id = auth.uid()) then raise exception 'You are already in a room'; end if;
  perform 1 from rooms where code = c for update;  -- lock so two people can't both take the last seat
  if not found then raise exception 'No room with that code'; end if;
  if (select count(*) from room_members where room_code = c) >= 2 then raise exception 'That room is already full'; end if;
  insert into room_members (room_code, user_id, display_name) values (c, auth.uid(), left(coalesce(nullif(trim(p_name), ''), 'Partner'), 40));
  return c;
end $$;

create or replace function public.leave_room() returns void
language plpgsql security definer set search_path = public as $$
declare c text;
begin
  delete from room_members where user_id = auth.uid() returning room_code into c;
  if c is not null and not exists (select 1 from room_members where room_code = c) then
    delete from rooms where code = c;  -- last one out removes the room and its chat
  end if;
end $$;

revoke all on function public.create_room(text), public.join_room(text, text), public.leave_room() from public, anon;
grant execute on function public.create_room(text), public.join_room(text, text), public.leave_room() to authenticated;

-- row level security: you only ever see your own room
alter table public.rooms enable row level security;
alter table public.room_members enable row level security;
alter table public.messages enable row level security;

drop policy if exists "members read room" on public.rooms;
create policy "members read room" on public.rooms for select to authenticated using (public.is_room_member(code));

drop policy if exists "members read members" on public.room_members;
create policy "members read members" on public.room_members for select to authenticated using (public.is_room_member(room_code));

drop policy if exists "members read chat" on public.messages;
create policy "members read chat" on public.messages for select to authenticated using (public.is_room_member(room_code));

drop policy if exists "members write chat" on public.messages;
create policy "members write chat" on public.messages for insert to authenticated
  with check (user_id = auth.uid() and public.is_room_member(room_code));

-- your room partner can read (not change) your study data
drop policy if exists "partner reads" on public.study_data;
create policy "partner reads" on public.study_data for select to authenticated using (public.is_partner(user_id));

-- live updates for chat, progress and "partner joined"
do $$
declare t text;
begin
  foreach t in array array['messages', 'study_data', 'room_members'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- World ranking. Run once in Supabase: SQL Editor > New query > paste > Run. Safe to run again.
-- People appear only after they pick a nickname (board_name); clearing it removes them.

alter table public.study_data add column if not exists board_name text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'board_name_len') then
    alter table public.study_data add constraint board_name_len check (board_name is null or char_length(board_name) between 2 and 24);
  end if;
end $$;

-- shortcut: minutes are counted from the sessions each app saves, so a determined user could fake them; record sessions server-side if the ranking ever matters
create or replace function public.leaderboard(p_limit int default 100)
returns table (rank bigint, name text, minutes int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with t as (
    select user_id, board_name,
           30 * coalesce((select sum(case when jsonb_typeof(x -> 'sessions') = 'array' then jsonb_array_length(x -> 'sessions') else 0 end)
                          from jsonb_array_elements(case when jsonb_typeof(topics) = 'array' then topics else '[]'::jsonb end) x), 0)::int as minutes
    from study_data
    where board_name is not null
  ), r as (
    select rank() over (order by minutes desc) as rk, board_name, minutes, user_id from t
  )
  select rk, board_name, minutes, user_id = auth.uid()
  from r
  where rk <= greatest(1, least(p_limit, 200)) or user_id = auth.uid()
  order by rk, board_name
$$;

revoke all on function public.leaderboard(int) from public, anon;
grant execute on function public.leaderboard(int) to authenticated;
