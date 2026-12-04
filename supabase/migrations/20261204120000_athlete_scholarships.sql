-- Bolsa de atletas: Integral (100%) ou Parcial (valor proprio de mensalidade).
-- Visivel e editavel somente por administradores do clube.

create table if not exists public.athlete_scholarships (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  athlete_id uuid not null references public.profiles(id) on delete cascade,
  scholarship_type text not null check (scholarship_type in ('full', 'partial')),
  monthly_value numeric(10, 2),
  notes text,
  updated_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint athlete_scholarships_unique_athlete unique (organization_id, athlete_id),
  constraint athlete_scholarships_partial_value check (
    (scholarship_type = 'full' and monthly_value is null)
    or (scholarship_type = 'partial' and monthly_value is not null and monthly_value > 0)
  )
);

comment on table public.athlete_scholarships is
  'Bolsa do atleta. full = Bolsa Integral (100%, sem mensalidade); partial = Bolsa Parcial (mensalidade = monthly_value). Somente admin.';

create index if not exists athlete_scholarships_athlete_idx
  on public.athlete_scholarships (athlete_id);

alter table public.athlete_scholarships enable row level security;

drop policy if exists athlete_scholarships_admin_select on public.athlete_scholarships;
create policy athlete_scholarships_admin_select on public.athlete_scholarships
  for select to authenticated
  using (public.can_admin_tenant_v1(organization_id));

drop policy if exists athlete_scholarships_admin_insert on public.athlete_scholarships;
create policy athlete_scholarships_admin_insert on public.athlete_scholarships
  for insert to authenticated
  with check (public.can_admin_tenant_v1(organization_id));

drop policy if exists athlete_scholarships_admin_update on public.athlete_scholarships;
create policy athlete_scholarships_admin_update on public.athlete_scholarships
  for update to authenticated
  using (public.can_admin_tenant_v1(organization_id))
  with check (public.can_admin_tenant_v1(organization_id));

drop policy if exists athlete_scholarships_admin_delete on public.athlete_scholarships;
create policy athlete_scholarships_admin_delete on public.athlete_scholarships
  for delete to authenticated
  using (public.can_admin_tenant_v1(organization_id));

revoke all on public.athlete_scholarships from anon;
grant select, insert, update, delete on public.athlete_scholarships to authenticated;

drop trigger if exists tenant_assign_organization_v1 on public.athlete_scholarships;
create trigger tenant_assign_organization_v1
  before insert or update on public.athlete_scholarships
  for each row execute function public.assign_tenant_organization_v1();

drop trigger if exists update_athlete_scholarships_updated_at on public.athlete_scholarships;
create trigger update_athlete_scholarships_updated_at
  before update on public.athlete_scholarships
  for each row execute function public.update_updated_at_column();
