-- God user: one account (app_config.god_user) gets the God rank (9999 h on top of real time), every badge,
-- level 99, #1 in the world ranking under its own name, and moderation tools (admin_users / admin_act).
-- Who it is is set outside this file:  update app_config set god_user = '<user id>';
alter table public.app_config add column if not exists god_user uuid references auth.users (id) on delete set null;

create or replace function public.is_god(p_user uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(p_user = (select god_user from app_config), false)  -- never null: callers use "if not is_god"
$$;

-- lifetime ranked minutes (rank tier, world ranking); weekly and challenge scores stay real
create or replace function public.ranked_minutes(p_user uuid, p_from timestamptz default '-infinity', p_to timestamptz default 'infinity') returns int
language sql stable security definer set search_path = public as $$
  select (coalesce(sum(minutes), 0)
          + case when p_from = '-infinity' and p_to = 'infinity' and is_god(p_user) then 9999 * 60 else 0 end)::int
  from focus_sessions
  where user_id = p_user and status = 'completed' and source in ('live', 'legacy') and ended_at >= p_from and ended_at < p_to
$$;

-- world ranking without the pinned display row: the god account is #1 by its own minutes
create or replace function public.leaderboard(p_limit int default 100)
returns table (rank bigint, name text, minutes int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with t as (select user_id, board_name, ranked_minutes(user_id) minutes from study_data where board_name is not null),
  r as (select rank() over (order by minutes desc) rk, board_name, minutes, user_id from t)
  select rk, board_name, minutes, user_id = auth.uid() from r
  where rk <= greatest(1, least(p_limit, 200)) or user_id = auth.uid()
  order by rk, board_name
$$;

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
  with s as (select ended_at at time zone tz loc, block_id from focus_sessions
             where user_id = p_user and status = 'completed' and source in ('live', 'legacy'))
  select jsonb_build_object(
    'sessions', (select count(*) from s),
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

  xp := xp + 10 * (m ->> 'sessions')::int + 5 * (m ->> 'duo')::int;
  if is_god(p_user) then  -- god user: every badge unlocked, level 99
    select jsonb_agg(e || jsonb_build_object('have', e -> 'need', 'done', true)) into ach from jsonb_array_elements(ach) e;
    xp := greatest(xp, 485100);
  end if;
  lvl := floor((1 + sqrt(1 + xp / 12.5)) / 2)::int;
  return jsonb_build_object('xp', xp, 'level', lvl, 'level_xp', 50 * lvl * (lvl - 1), 'next_xp', 50 * (lvl + 1) * lvl,
                            'achievements', ach, 'streak', st, 'god', is_god(p_user));
end $$;


-- moderation: list everyone (no emails, notes or study records) and act on one person
create or replace function public.admin_users() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_god(auth.uid()) then raise exception 'Not allowed'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'user_id', u.id, 'name', name_of(u.id), 'username', p.username, 'joined', u.created_at, 'last_seen', u.last_sign_in_at,
      'sessions', (select count(*) from focus_sessions f where f.user_id = u.id and f.status = 'completed'),
      'in_room', exists (select 1 from room_members m where m.user_id = u.id),
      'board_name', (select board_name from study_data d where d.user_id = u.id),
      'messages', (select count(*) from messages g where g.user_id = u.id),
      'god', is_god(u.id)) order by u.created_at desc)
    from auth.users u left join profiles p on p.user_id = u.id), '[]'::jsonb);
end $$;

create or replace function public.admin_act(p_user uuid, p_action text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_god(auth.uid()) then raise exception 'Not allowed'; end if;
  if is_god(p_user) then raise exception 'Not on the god account'; end if;
  case p_action
    when 'hide_board' then update study_data set board_name = null where user_id = p_user;
    when 'kick_room' then perform leave_room_for(p_user);
    when 'clear_messages' then delete from messages where user_id = p_user;
    when 'reset_name' then update profiles set username = null, display_name = '' where user_id = p_user;
    else raise exception 'Unknown action';
  end case;
end $$;

do $$
begin
  revoke all on function public.is_god(uuid) from public, anon, authenticated;
  revoke all on function public.ranked_minutes(uuid, timestamptz, timestamptz), public.progress_of(uuid) from public, anon, authenticated;
  revoke all on function public.admin_users(), public.admin_act(uuid, text) from public, anon;
  grant execute on function public.admin_users(), public.admin_act(uuid, text) to authenticated;
end $$;
