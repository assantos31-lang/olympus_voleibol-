-- Aggregate the admin badge in Postgres, avoiding PostgREST row limits.
create or replace function public.get_admin_financial_counts(p_organization_id uuid)
returns table (
  pending_count bigint,
  overdue_count bigint,
  pending_receipt_count bigint
)
language sql
stable
security invoker
set search_path = ''
as $function$
  select
    count(*) filter (where coalesce(lower(btrim(f.status)), '') <> 'approved'),
    count(*) filter (
      where coalesce(lower(btrim(f.status)), '') <> 'approved'
        and (
          make_date(coalesce(f.year, extract(year from now() at time zone 'America/Sao_Paulo')::int),
                    coalesce(f.month, extract(month from now() at time zone 'America/Sao_Paulo')::int), 1)
          + (coalesce(f.day, 1) - 1)
        ) < (now() at time zone 'America/Sao_Paulo')::date
    ),
    count(*) filter (
      where lower(btrim(f.status)) = 'pending'
        and nullif(btrim(f.receipt_url), '') is not null
    )
  from public.financial_records f
  where f.organization_id = p_organization_id
    and exists (
      select 1 from public.organization_members om
      where om.organization_id = p_organization_id
        and om.user_id = auth.uid()
        and om.status = 'active'
        and om.role in ('admin', 'owner')
    );
$function$;

revoke all on function public.get_admin_financial_counts(uuid) from public, anon;
grant execute on function public.get_admin_financial_counts(uuid) to authenticated;

-- This legacy permissive policy allowed every logged-in club member to delete
-- that club's financial records despite the admin-specific policies.
alter policy "Enable delete for authenticated users"
  on public.financial_records using (false);
