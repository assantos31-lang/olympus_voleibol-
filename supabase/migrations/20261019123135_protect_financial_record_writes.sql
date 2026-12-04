-- Athlete clients only upload a receipt to an existing unpaid charge.
create or replace function public.guard_financial_record_update_v1()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  actor_id uuid := auth.uid();
  is_club_admin boolean;
begin
  -- Internal service operations have no end-user identity.
  if actor_id is null then
    return new;
  end if;

  select exists (
    select 1 from public.organization_members om
    where om.user_id = actor_id
      and om.organization_id = old.organization_id
      and om.status = 'active'
      and om.role in ('admin', 'owner')
  ) into is_club_admin;

  if is_club_admin then
    return new;
  end if;

  if old.athlete_id is distinct from actor_id
     or new.status is distinct from 'pending'
     or lower(btrim(coalesce(old.status, ''))) = 'approved'
     or nullif(btrim(coalesce(new.receipt_url, '')), '') is null
     or (to_jsonb(new) - 'receipt_url' - 'status' - 'updated_at')
        is distinct from
        (to_jsonb(old) - 'receipt_url' - 'status' - 'updated_at') then
    raise exception 'Only the receipt of an unpaid own charge may be updated'
      using errcode = '42501';
  end if;
  return new;
end
$function$;

revoke all on function public.guard_financial_record_update_v1() from public, anon, authenticated;

create or replace trigger guard_financial_record_update_v1
before update on public.financial_records
for each row execute function public.guard_financial_record_update_v1();

alter policy "Athletes can insert own receipts"
  on public.financial_records with check (false);
alter policy "Athletes can insert receipts"
  on public.financial_records with check (false);
