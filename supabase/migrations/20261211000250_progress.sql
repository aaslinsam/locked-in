-- 0250 progress: streak freezes, best streak, XP, levels and achievements.
-- Everything is computed from server-recorded sessions, so it can't be edited from a browser. Idempotent.

-- Streak in the person's own time zone. One "freeze" per week (Monday-based, their local days) covers a single
-- missed day, so one off day doesn't wipe a long streak. Frozen days keep the chain but don't add to the count.
create or replace function public.streak_info(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  tz     text := coalesce((select tz from profiles where user_id = p_user), 'Asia/Kolkata');
  today  date := (now() at time zone tz)::date;
  days   date[];
  frozen date[] := '{}';
  d      date;
  n      int := 0;
  best   int;
begin
  select coalesce(array_agg(distinct (ended_at at time zone tz)::date), '{}') into days
  from focus_sessions where user_id = p_user and status = 'completed' and source in ('live', 'legacy');
  d := case when today = any (days) then today else today - 1 end;  -- today stays "not yet broken" until it ends
  for i in 1..3700 loop
    if d = any (days) then
      n := n + 1;
    elsif (d - 1) = any (days)
          and not exists (select 1 from unnest(frozen) f where date_trunc('week', f) = date_trunc('week', d)) then
      frozen := frozen || d;   -- a single missed day, and this week's freeze is still unused
    else
      exit;
    end if;
    d := d - 1;
  end loop;
  select coalesce(max(c), 0) into best from (
    select count(*) c from (select x, x - (row_number() over (order by x))::int g from unnest(days) x) s group by g) q;
  return jsonb_build_object(
    'streak', n, 'best', greatest(best, n), 'today_done', today = any (days), 'today', today,
    'frozen', to_jsonb(frozen),
    'freeze_left', not exists (select 1 from unnest(frozen) f where date_trunc('week', f) = date_trunc('week', today)),
    'recent', (select coalesce(jsonb_agg(x order by x), '[]') from unnest(days) x where x > today - 14));
end $$;

create or replace function public.streak_of(p_user uuid) returns int
language sql stable security definer set search_path = public as $$ select (streak_info(p_user) ->> 'streak')::int $$;

-- XP: 10 per ranked session, +5 for each shared block finished together, plus achievement rewards.
-- Level L starts at 50 * L * (L - 1) XP: 0, 100, 300, 600, 1000, ...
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
  lvl := floor((1 + sqrt(1 + xp / 12.5)) / 2)::int;
  return jsonb_build_object('xp', xp, 'level', lvl, 'level_xp', 50 * lvl * (lvl - 1), 'next_xp', 50 * (lvl + 1) * lvl,
                            'achievements', ach, 'streak', st);
end $$;

create or replace function public.my_progress() returns jsonb
language sql stable security definer set search_path = public as $$ select progress_of(auth.uid()) where auth.uid() is not null $$;

-- friends and roommates see your level next to your rank (only if you share stats)
create or replace function public.stats_card(p_user uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when p_user = auth.uid() or coalesce((select share_stats from profiles where user_id = p_user), true) then
    jsonb_build_object('shares', true, 'tier_minutes', ranked_minutes(p_user), 'streak', streak_of(p_user),
                       'week_minutes', live_minutes(p_user, week_start()), 'level', (progress_of(p_user) ->> 'level')::int)
  else jsonb_build_object('shares', false) end
$$;

do $$
begin
  revoke all on function public.my_progress() from public, anon;
  grant execute on function public.my_progress() to authenticated;
  revoke all on function public.streak_info(uuid), public.progress_of(uuid), public.stats_card(uuid) from public, anon, authenticated;
end $$;
