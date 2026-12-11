-- 0004 privacy lockdown. Apply ONLY after the new frontend is live (old Study together pages read
-- partner rows from study_data directly and would show empty cards after this).
-- After this, study_data (topics, notes, Obsidian links, raw sessions) is readable by its owner only,
-- and its changes are no longer broadcast over Realtime. Partners see room_summary() instead.

drop policy if exists "partner reads" on public.study_data;
drop function if exists public.is_partner(uuid);

do $$
begin
  if exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'study_data') then
    alter publication supabase_realtime drop table public.study_data;
  end if;
end $$;
