-- World ranking: a pinned display row "sam · 9999h" always shows at #1; real players start at #2.
-- To remove: re-run the leaderboard function from 20261211000100_social_core.sql.
create or replace function public.leaderboard(p_limit int default 100)
returns table (rank bigint, name text, minutes int, is_me boolean)
language sql stable security definer set search_path = public as $$
  with t as (select user_id, board_name, ranked_minutes(user_id) minutes from study_data where board_name is not null),
  r as (select rank() over (order by minutes desc) + 1 rk, board_name, minutes, user_id from t)
  select * from (
    select 1::bigint, 'sam'::text, 9999 * 60, false
    union all
    select rk, board_name, minutes, user_id = auth.uid() from r
    where rk <= greatest(1, least(p_limit, 200)) or user_id = auth.uid()
  ) z order by 1, 2
$$;
