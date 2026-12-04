-- Preserve the original incident records outside exposed schemas, then redact
-- the wrongly addressed alerts. This migration intentionally deletes no rows.
create schema if not exists incident_archive;
revoke all on schema incident_archive from public, anon, authenticated;

create table if not exists incident_archive.presence_cross_org_rows (
  source_table text not null,
  source_id uuid not null,
  original_row jsonb not null,
  archived_at timestamptz not null default now(),
  primary key (source_table, source_id)
);
revoke all on incident_archive.presence_cross_org_rows from public, anon, authenticated;

create temporary table incident_bad_threads on commit drop as
select distinct t.id
from public.app_message_threads t
join public.app_messages m on m.thread_id = t.id
join public.profiles athlete
  on m.body like athlete.full_name || ' está com frequência de %'
where t.subject = 'Atleta com baixa frequência'
  and athlete.organization_id <> t.organization_id;

create temporary table incident_bad_schedules on commit drop as
select distinct s.id
from public.app_message_schedules s
join public.profiles athlete
  on s.message_body like athlete.full_name || ' está com frequência de %'
where s.title = 'Atleta com baixa frequência'
  and athlete.organization_id <> s.organization_id;

do $$
begin
  if (select count(*) from incident_bad_threads) <> 225
     or (select count(*) from incident_bad_schedules) <> 225 then
    raise exception 'Incident record count changed; review before redaction';
  end if;
end $$;

insert into incident_archive.presence_cross_org_rows (source_table, source_id, original_row)
select 'app_message_threads', t.id, to_jsonb(t)
from public.app_message_threads t join incident_bad_threads b on b.id = t.id
on conflict do nothing;

insert into incident_archive.presence_cross_org_rows (source_table, source_id, original_row)
select 'app_messages', m.id, to_jsonb(m)
from public.app_messages m join incident_bad_threads b on b.id = m.thread_id
on conflict do nothing;

insert into incident_archive.presence_cross_org_rows (source_table, source_id, original_row)
select 'app_message_participants', p.id, to_jsonb(p)
from public.app_message_participants p join incident_bad_threads b on b.id = p.thread_id
on conflict do nothing;

insert into incident_archive.presence_cross_org_rows (source_table, source_id, original_row)
select 'app_message_schedules', s.id, to_jsonb(s)
from public.app_message_schedules s join incident_bad_schedules b on b.id = s.id
on conflict do nothing;

do $$
begin
  if (select count(*) from incident_archive.presence_cross_org_rows
      where source_table = 'app_message_threads') <> 225
     or (select count(*) from incident_archive.presence_cross_org_rows
      where source_table = 'app_messages') <> 225
     or (select count(*) from incident_archive.presence_cross_org_rows
      where source_table = 'app_message_participants') <> 225
     or (select count(*) from incident_archive.presence_cross_org_rows
      where source_table = 'app_message_schedules') <> 225 then
    raise exception 'Incident archive incomplete; no redaction applied';
  end if;
end $$;

update public.app_message_threads t
set subject = 'Aviso cancelado',
    preview = 'Aviso cancelado por erro de direcionamento',
    allow_reply = false
from incident_bad_threads b
where t.id = b.id;

update public.app_messages m
set body = 'Este aviso foi cancelado por erro de direcionamento.'
from incident_bad_threads b
where m.thread_id = b.id;

update public.app_message_participants p
set unread_count = 0, is_read = true, viewed_at = coalesce(p.viewed_at, now())
from incident_bad_threads b
where p.thread_id = b.id;

update public.app_message_schedules s
set title = 'Aviso cancelado',
    message_body = 'Este aviso foi cancelado por erro de direcionamento.',
    is_active = false
from incident_bad_schedules b
where s.id = b.id;
