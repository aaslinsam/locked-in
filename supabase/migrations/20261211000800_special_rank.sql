-- Special ranks: a profile can carry a one-off rank (for now only 'cutie') that replaces the metal tier wherever a
-- rank badge is shown: friend cards, rooms, both rankings, home and settings. Real study time is unchanged.
-- Who has one is set outside this file:  update profiles set special_rank = 'cutie' where user_id = '<user id>';
alter table public.profiles add column if not exists special_rank text check (special_rank in ('cutie'));

create or replace function public.special_of(p_user uuid) returns text
language sql stable security definer set search_path = public as $$ select special_rank from profiles where user_id = p_user $$;

create or replace function public.stats_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when p_user = auth.uid() or coalesce((select share_stats from profiles where user_id = p_user), true) then
    jsonb_build_object('shares', true, 'tier_minutes', ranked_minutes(p_user), 'streak', streak_of(p_user),
                       'week_minutes', live_minutes(p_user, week_start()), 'level', (progress_of(p_user) ->> 'level')::int, 'special', special_of(p_user))
  else jsonb_build_object('shares', false) end
$$;

create or replace function public.room_summary() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'display_name', m.display_name, 'is_me', m.user_id = auth.uid())
         || case when m.user_id = auth.uid() or coalesce(p.share_stats, true) then
              jsonb_build_object('shares', true, 'tier_minutes', ranked_minutes(m.user_id), 'special', special_of(m.user_id), 'streak', streak_of(m.user_id),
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
                            'achievements', ach, 'streak', st, 'god', is_god(p_user), 'special', special_of(p_user));
end $$;

drop function if exists public.friends_leaderboard();
create function public.friends_leaderboard() returns table (place bigint, user_id uuid, name text, username text, week_minutes int, tier_minutes int, is_me boolean, special text)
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
  select rank() over (order by wm desc), u, name_of(u), (select username from profiles where profiles.user_id = u), wm, ranked_minutes(u), u = auth.uid(), special_of(u)
  from s where auth.uid() is not null order by 1, 3
$$;

drop function if exists public.leaderboard(int);
create function public.leaderboard(p_limit int default 100)
returns table (rank bigint, name text, minutes int, is_me boolean, special text)
language sql stable security definer set search_path = public as $$
  with t as (select user_id, board_name, ranked_minutes(user_id) minutes from study_data where board_name is not null),
  r as (select rank() over (order by minutes desc) rk, board_name, minutes, user_id from t)
  select rk, board_name, minutes, user_id = auth.uid(), special_of(user_id) from r
  where rk <= greatest(1, least(p_limit, 200)) or user_id = auth.uid()
  order by rk, board_name
$$;

do $$
begin
  revoke all on function public.special_of(uuid), public.stats_card(uuid), public.progress_of(uuid) from public, anon, authenticated;
  revoke all on function public.friends_leaderboard(), public.leaderboard(int) from public, anon;
  grant execute on function public.friends_leaderboard(), public.leaderboard(int) to authenticated;
end $$;
