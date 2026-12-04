-- Keep tenant isolation and restrict evaluation access by user role.
drop policy if exists coach_select_evaluations on public.training_evaluations;
drop policy if exists coach_insert_evaluations on public.training_evaluations;
drop policy if exists coach_update_evaluations on public.training_evaluations;
drop policy if exists coach_delete_evaluations on public.training_evaluations;

create policy coach_select_evaluations on public.training_evaluations
  for select to authenticated
  using (
    athlete_id = (select auth.uid())
    or (coach_id = (select auth.uid()) and (select public.is_olympus_admin_or_coach()))
    or public.can_admin_tenant_v1(organization_id)
  );

create policy coach_insert_evaluations on public.training_evaluations
  for insert to authenticated
  with check (
    (coach_id = (select auth.uid()) and (select public.is_olympus_admin_or_coach()))
    or public.can_admin_tenant_v1(organization_id)
  );

create policy coach_update_evaluations on public.training_evaluations
  for update to authenticated
  using (
    (coach_id = (select auth.uid()) and (select public.is_olympus_admin_or_coach()))
    or public.can_admin_tenant_v1(organization_id)
  )
  with check (
    (coach_id = (select auth.uid()) and (select public.is_olympus_admin_or_coach()))
    or public.can_admin_tenant_v1(organization_id)
  );

create policy coach_delete_evaluations on public.training_evaluations
  for delete to authenticated
  using (
    (coach_id = (select auth.uid()) and (select public.is_olympus_admin_or_coach()))
    or public.can_admin_tenant_v1(organization_id)
  );

-- A function call is one transaction: a failed insert rolls back the delete.
create or replace function public.replace_coach_monthly_evaluation_v1(
  p_athlete_id uuid,
  p_rows jsonb
) returns integer
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_coach_id uuid := auth.uid();
  v_organization_id uuid;
  v_month_start timestamptz;
  v_count integer;
begin
  if v_coach_id is null or not public.is_olympus_admin_or_coach() then
    raise exception 'Only an authenticated coach can save a monthly evaluation';
  end if;

  if p_athlete_id is null or jsonb_typeof(p_rows) is distinct from 'array' then
    raise exception 'Invalid monthly evaluation payload';
  end if;
  if jsonb_array_length(p_rows) < 1 or jsonb_array_length(p_rows) > 20 then
    raise exception 'Invalid monthly evaluation row count';
  end if;

  select p.organization_id into v_organization_id
  from public.profiles p where p.id = p_athlete_id;
  if v_organization_id is null
     or not public.can_access_tenant_v1(v_organization_id) then
    raise exception 'Athlete is outside the current organization';
  end if;

  if exists (
    select 1 from jsonb_array_elements(p_rows) as row_data
    where coalesce(row_data->>'slot', '') !~ '^(resumo_mensal|completa_.+)$'
       or nullif(row_data->>'event_id', '') is null
  ) or (select count(distinct row_data->>'slot')
        from jsonb_array_elements(p_rows) as row_data) <> jsonb_array_length(p_rows)
    or (select count(*) from jsonb_array_elements(p_rows) as row_data
        where row_data->>'slot' = 'resumo_mensal') <> 1 then
    raise exception 'Invalid monthly evaluation slots';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_rows) as row_data
    left join public.events e on e.id = (row_data->>'event_id')::uuid
    where e.id is null or e.organization_id <> v_organization_id
  ) then
    raise exception 'Evaluation event is outside the athlete organization';
  end if;

  v_month_start := date_trunc('month', now() at time zone 'America/Sao_Paulo')
                   at time zone 'America/Sao_Paulo';

  delete from public.training_evaluations
  where athlete_id = p_athlete_id
    and coach_id = v_coach_id
    and tipo = 'mensal_completa'
    and (slot = 'resumo_mensal' or slot like 'completa_%')
    and created_at >= v_month_start
    and created_at < v_month_start + interval '1 month';

  insert into public.training_evaluations (
    event_id, event_name, event_date, coach_id, athlete_id,
    tipo, slot, motivo, fundamento, observacao, score
  )
  select r.event_id, r.event_name, r.event_date, v_coach_id, p_athlete_id,
         'mensal_completa', r.slot, r.motivo, r.fundamento, r.observacao, r.score
  from jsonb_to_recordset(p_rows) as r(
    event_id uuid, event_name text, event_date text, slot text,
    motivo text, fundamento text, observacao text, score integer
  );

  get diagnostics v_count = row_count;
  return v_count;
end;
$function$;

revoke all on function public.replace_coach_monthly_evaluation_v1(uuid, jsonb) from public, anon;
grant execute on function public.replace_coach_monthly_evaluation_v1(uuid, jsonb) to authenticated;
