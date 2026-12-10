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
