-- An independent head coach with permission to create training can plan a
-- training event as soon as an administrator assigns them as its coach.
-- Coordinator-managed assignments keep their existing approval workflow.
create or replace function public.auto_enable_autonomous_head_coach_planning_v1()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_event_organization uuid;
  v_event_type text;
begin
  if lower(trim(coalesce(new.event_role, ''))) <> 'coach' then
    return new;
  end if;

  select e.organization_id, lower(trim(e.event_type))
    into v_event_organization, v_event_type
    from public.events e where e.id = new.event_id;

  if v_event_type <> 'treino'
     or v_event_organization is distinct from new.organization_id
     or not exists (
       select 1 from public.technical_staff_assignments tsa
       where tsa.organization_id = new.organization_id
         and tsa.user_id = new.user_id
         and tsa.status = 'active'
         and tsa.technical_role = 'head_coach'
         and tsa.supervisor_user_id is null
         and tsa.can_create_training = true
     ) then
    return new;
  end if;

  insert into public.training_planning_workflows
    (event_id, organization_id, assigned_coach_id, status, enabled_at, updated_at)
  values (new.event_id, new.organization_id, new.user_id, 'enabled', now(), now())
  on conflict (event_id) do update set
    assigned_coach_id = excluded.assigned_coach_id,
    status = 'enabled',
    enabled_at = coalesce(public.training_planning_workflows.enabled_at, now()),
    updated_at = now()
  where public.training_planning_workflows.status = 'pending'
    and public.training_planning_workflows.assigned_coach_id is null;

  return new;
end;
$$;

create trigger convocations_auto_enable_autonomous_head_coach_v1
  after insert on public.convocations
  for each row execute function public.auto_enable_autonomous_head_coach_planning_v1();

revoke all on function public.auto_enable_autonomous_head_coach_planning_v1()
  from public, anon, authenticated;
