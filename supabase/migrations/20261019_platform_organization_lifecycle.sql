-- The Master can archive a tenant, restore it, or permanently remove its
-- tenant-scoped database rows. No existing organization is changed here.
create table if not exists public.platform_organization_archive_state (
  organization_id uuid primary key references public.organizations(id) on delete cascade,
  previous_status text not null,
  previous_subscription_status text,
  archived_at timestamptz not null default now(),
  archived_by uuid
);

alter table public.platform_organization_archive_state enable row level security;
revoke all on public.platform_organization_archive_state from anon, authenticated;

create or replace function public.is_organization_member(target_organization uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.organization_members om
    join public.organizations o on o.id = om.organization_id
    where om.organization_id = target_organization
      and om.user_id = auth.uid()
      and om.status = 'active'
      and o.status = 'active'
      and o.is_active = true
  );
$$;

create or replace function public.is_organization_admin(target_organization uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.organization_members om
    join public.organizations o on o.id = om.organization_id
    where om.organization_id = target_organization
      and om.user_id = auth.uid()
      and om.status = 'active'
      and om.role in ('owner', 'admin')
      and o.status = 'active'
      and o.is_active = true
  );
$$;

create or replace function public.platform_archive_organization_v1(
  p_organization_id uuid, p_name text
) returns void language plpgsql security definer set search_path = '' as $$
declare v_org public.organizations%rowtype; v_subscription_status text;
begin
  if not public.is_platform_admin_v1() then
    raise exception 'Acesso restrito ao Admin Master' using errcode = '42501';
  end if;
  select * into v_org from public.organizations
    where id = p_organization_id for update;
  if not found then raise exception 'Clube nao encontrado'; end if;
  if v_org.id = '00000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'O Olympus nao pode ser excluido';
  end if;
  if v_org.name is distinct from p_name then
    raise exception 'O nome de confirmacao nao corresponde ao clube';
  end if;
  if v_org.status = 'archived' then
    raise exception 'Clube ja arquivado';
  end if;
  select status into v_subscription_status
    from public.organization_subscriptions
    where organization_id = p_organization_id;
  insert into public.platform_organization_archive_state
    (organization_id, previous_status, previous_subscription_status, archived_by)
  values (p_organization_id, v_org.status, v_subscription_status, auth.uid())
  on conflict (organization_id) do update set
    previous_status = excluded.previous_status,
    previous_subscription_status = excluded.previous_subscription_status,
    archived_at = now(), archived_by = excluded.archived_by;
  update public.organizations set status = 'archived', is_active = false,
    updated_at = now() where id = p_organization_id;
  update public.organization_subscriptions set status = 'suspended',
    updated_at = now() where organization_id = p_organization_id;
end;
$$;

create or replace function public.platform_restore_organization_v1(
  p_organization_id uuid
) returns void language plpgsql security definer set search_path = '' as $$
declare v_previous_status text; v_previous_subscription_status text;
begin
  if not public.is_platform_admin_v1() then
    raise exception 'Acesso restrito ao Admin Master' using errcode = '42501';
  end if;
  if p_organization_id = '00000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'O Olympus nao pode ser alterado';
  end if;
  perform 1 from public.organizations where id = p_organization_id
    and status = 'archived' for update;
  if not found then raise exception 'O clube nao esta arquivado'; end if;
  select previous_status, previous_subscription_status
    into v_previous_status, v_previous_subscription_status
    from public.platform_organization_archive_state
    where organization_id = p_organization_id;
  if not found then
    raise exception 'Nao existe estado anterior para restaurar este clube';
  end if;
  update public.organizations set status = v_previous_status,
    is_active = v_previous_status = 'active', updated_at = now()
    where id = p_organization_id;
  if v_previous_subscription_status is not null then
    update public.organization_subscriptions
      set status = v_previous_subscription_status, updated_at = now()
      where organization_id = p_organization_id;
  end if;
end;
$$;

create or replace function public.platform_delete_organization_v1(
  p_organization_id uuid, p_name text
) returns void language plpgsql security definer set search_path = '' as $$
declare
  v_org public.organizations%rowtype;
  v_table record;
  v_rows bigint;
  v_remaining bigint;
  v_pass integer;
  v_progress boolean;
begin
  if not public.is_platform_admin_v1() then
    raise exception 'Acesso restrito ao Admin Master' using errcode = '42501';
  end if;
  select * into v_org from public.organizations
    where id = p_organization_id for update;
  if not found then raise exception 'Clube nao encontrado'; end if;
  if v_org.id = '00000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'O Olympus nao pode ser excluido';
  end if;
  if v_org.status <> 'archived' then
    raise exception 'Arquive o clube antes da exclusao definitiva';
  end if;
  if v_org.name is distinct from p_name then
    raise exception 'O nome de confirmacao nao corresponde ao clube';
  end if;

  -- Delete child tables first. A FK violation skips a parent until the next
  -- pass; any unresolved relation aborts and rolls back the entire call.
  for v_pass in 1..80 loop
    v_progress := false;
    v_remaining := 0;
    for v_table in
      select c.relname
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
      join pg_catalog.pg_attribute a on a.attrelid = c.oid
      where n.nspname = 'public' and c.relkind = 'r'
        and a.attname = 'organization_id' and a.attnum > 0
        and not a.attisdropped and c.relname <> 'organizations'
      order by c.relname
    loop
      execute format('select count(*) from public.%I where organization_id = $1',
        v_table.relname) into v_rows using p_organization_id;
      if v_rows = 0 then continue; end if;
      begin
        execute format('delete from public.%I where organization_id = $1',
          v_table.relname) using p_organization_id;
        v_progress := true;
      exception when foreign_key_violation then
        v_remaining := v_remaining + 1;
      end;
    end loop;
    exit when v_remaining = 0;
    if not v_progress then
      raise exception 'Exclusao interrompida: % tabelas ainda possuem vinculos',
        v_remaining;
    end if;
  end loop;
  if v_remaining > 0 then
    raise exception 'Exclusao interrompida: dependencias nao resolvidas';
  end if;
  delete from public.organizations where id = p_organization_id;
end;
$$;

revoke all on function public.platform_archive_organization_v1(uuid, text) from public, anon;
revoke all on function public.platform_restore_organization_v1(uuid) from public, anon;
revoke all on function public.platform_delete_organization_v1(uuid, text) from public, anon;
grant execute on function public.platform_archive_organization_v1(uuid, text) to authenticated;
grant execute on function public.platform_restore_organization_v1(uuid) to authenticated;
grant execute on function public.platform_delete_organization_v1(uuid, text) to authenticated;
