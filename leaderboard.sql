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
