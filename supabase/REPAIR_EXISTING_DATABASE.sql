-- TALENDRO ROP — SAFE REPAIR PATCH FOR AN EXISTING DATABASE
-- Run this file ONCE in Supabase Dashboard > SQL Editor.
-- It is additive/idempotent: it does not drop tables or delete application data.
-- Assumes the base Talendro ROP schema and migrations 001–009 have already
-- been applied. If this is a brand-new Supabase project, follow README.md
-- and run migrations 001–009 in numeric order instead.

begin;

-- 1) Ensure requirement assignment/deadline fields exist (safe if already present).
alter table public.requirements
  add column if not exists deadline_date date,
  add column if not exists assigned_to uuid references public.profiles(id) on delete set null;

create index if not exists idx_requirements_assigned_to
  on public.requirements(assigned_to);
create index if not exists idx_requirements_deadline
  on public.requirements(deadline_date);
create index if not exists idx_requirements_status_created
  on public.requirements(status, created_at desc);

-- 2) Normalize legacy role value and constraint to the current role model.
update public.profiles set role = 'leadership' where role = 'business_head';
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check
  check (role in ('admin', 'recruiter', 'leadership'));

-- 3) Ensure the role helper matches the current Admin / Leadership / Recruiter model.
create or replace function public.is_leadership()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid()
      and role in ('admin', 'leadership')
      and status = 'approved'
  );
$$;

-- 4) Requirements: everyone approved can read; only Admin/Leadership can manage.
alter table public.requirements enable row level security;
drop policy if exists requirements_select on public.requirements;
create policy requirements_select on public.requirements
  for select to authenticated
  using (public.is_approved_user());

drop policy if exists requirements_insert on public.requirements;
create policy requirements_insert on public.requirements
  for insert to authenticated
  with check (public.is_leadership());

drop policy if exists requirements_update on public.requirements;
create policy requirements_update on public.requirements
  for update to authenticated
  using (public.is_leadership())
  with check (public.is_leadership());

drop policy if exists requirements_delete on public.requirements;
create policy requirements_delete on public.requirements
  for delete to authenticated
  using (public.is_leadership());

-- 5) Ensure the private JD bucket exists. Existing files are not touched.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'jd-files', 'jd-files', false, 10485760,
  array[
    'application/pdf',
    'application/msword',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document'
  ]
)
on conflict (id) do update set
  public = false,
  file_size_limit = 10485760,
  allowed_mime_types = excluded.allowed_mime_types;

-- 6) Storage policies. UPDATE is required for the frontend's upload(..., upsert: true).
drop policy if exists jd_files_select on storage.objects;
create policy jd_files_select on storage.objects
  for select to authenticated
  using (bucket_id = 'jd-files' and public.is_approved_user());

drop policy if exists jd_files_insert on storage.objects;
create policy jd_files_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'jd-files' and public.is_approved_user());

drop policy if exists jd_files_update on storage.objects;
create policy jd_files_update on storage.objects
  for update to authenticated
  using (bucket_id = 'jd-files' and public.is_approved_user())
  with check (bucket_id = 'jd-files' and public.is_approved_user());

drop policy if exists jd_files_delete on storage.objects;
create policy jd_files_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'jd-files' and public.is_approved_user());

commit;

-- Verification (read-only):
select id, name, public, file_size_limit
from storage.buckets
where id = 'jd-files';

select column_name, data_type
from information_schema.columns
where table_schema = 'public'
  and table_name = 'requirements'
  and column_name in ('deadline_date', 'assigned_to')
order by column_name;
