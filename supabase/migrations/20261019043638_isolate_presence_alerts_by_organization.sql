-- Isolate presence notifications by organization.
-- Existing per-athlete logs remain scoped to their athlete and organization.
alter table public.athlete_presence_admin_alert_log
  drop constraint athlete_presence_admin_alert_log_period_start_key;
alter table public.athlete_presence_admin_alert_log
  add constraint athlete_presence_admin_alert_log_organization_period_key
  unique (organization_id, period_start);

CREATE OR REPLACE FUNCTION public.enqueue_athlete_presence_alerts()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_run_started timestamptz := now();
  local_now timestamp := timezone('America/Sao_Paulo', now());
  v_period_start date := date_trunc('month', timezone('America/Sao_Paulo', now()))::date;
  v_period_end date := (date_trunc('month', timezone('America/Sao_Paulo', now())) + interval '1 month - 1 day')::date;
  item record;
  admin_item record;
  org_item record;
  log_id bigint;
  already_athlete_notified timestamptz;
  previous_alerts integer;
  alert_level integer;
  percent integer;
  athlete_message text;
  admin_message text;
  admin_preview text;
  admin_alert_count integer;
  admin_summary text;
  created_thread_id uuid;
  admin_log_notified_at timestamptz;
begin
  for item in
    with training_events as (
      select
        c.user_id as athlete_id,
        e.id as event_id,
        e.organization_id,
        pr.full_name,
        coalesce(
          e.event_start_at,
          case
            when coalesce(e.event_date, '') ~ '^\d{2}/\d{2}/\d{4}$'
             and coalesce(e.event_time, '') <> ''
            then (to_date(e.event_date, 'DD/MM/YYYY') + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            when coalesce(e.event_date, '') ~ '^\d{4}-\d{2}-\d{2}'
             and coalesce(e.event_time, '') <> ''
            then (e.event_date::date + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            else null
          end
        ) as starts_at
      from public.convocations c
      join public.events e on e.id = c.event_id
      join public.profiles pr on pr.id = c.user_id
      where c.organization_id = e.organization_id
        and pr.organization_id = e.organization_id
        and coalesce(c.event_role, 'athlete') = 'athlete'
        and coalesce(pr.is_active, true) = true
        and lower(coalesce(e.event_type, '')) like '%treino%'
    ),
    consolidated as (
      select *
      from training_events
      where starts_at is not null
        and timezone('America/Sao_Paulo', starts_at)::date between v_period_start and v_period_end
        and now() > starts_at + interval '30 minutes'
    ),
    valid_checkins as (
      select distinct
        c.athlete_id,
        c.event_id
      from consolidated c
      join public.checkins ck
        on ck.event_id = c.event_id
       and ck.user_id = c.athlete_id
       and ck.organization_id = c.organization_id
      where lower(coalesce(ck.check_in_status, '')) not in (
        'cancelado',
        'canceled',
        'cancelled',
        'erro',
        'error',
        'failed',
        'falhou',
        'ausente',
        'absence',
        'absent',
        'faltou',
        'falta',
        'no_show',
        'nao_compareceu',
        'não_compareceu',
        'nao compareceu',
        'não compareceu'
      )
    ),
    valid_month_checkins as (
      select
        ck.user_id as athlete_id,
        count(distinct ck.event_id)::integer as month_checkins
      from public.checkins ck
      join public.profiles checkin_profile on checkin_profile.id = ck.user_id
        and checkin_profile.organization_id = ck.organization_id
      where ck.user_id is not null
        and timezone(
          'America/Sao_Paulo',
          coalesce(ck.checked_in_at, ck.created_at)
        )::date between v_period_start and v_period_end
        and lower(coalesce(ck.check_in_status, '')) not in (
          'cancelado',
          'canceled',
          'cancelled',
          'erro',
          'error',
          'failed',
          'falhou',
          'ausente',
          'absence',
          'absent',
          'faltou',
          'falta',
          'no_show',
          'nao_compareceu',
          'não_compareceu',
          'nao compareceu',
          'não compareceu'
        )
      group by ck.user_id
    ),
    monthly_stats as (
      select
        c.athlete_id,
        c.organization_id,
        max(c.full_name) as full_name,
        count(distinct c.event_id)::integer as consolidated_trainings,
        count(distinct v.event_id)::integer as presences,
        coalesce(max(vmc.month_checkins), 0)::integer as month_checkins
      from consolidated c
      left join valid_checkins v
        on v.athlete_id = c.athlete_id
       and v.event_id = c.event_id
      left join valid_month_checkins vmc
        on vmc.athlete_id = c.athlete_id
      group by c.athlete_id, c.organization_id
    )
    select
      s.athlete_id,
      s.organization_id,
      s.full_name,
      s.consolidated_trainings,
      s.presences,
      s.month_checkins,
      round((s.presences::numeric / nullif(s.consolidated_trainings, 0)) * 100, 2) as presence_percent
    from monthly_stats s
    where s.consolidated_trainings > 0
      and (s.consolidated_trainings - s.presences) > 0
      -- Trava anti-falso-positivo:
      -- se a junção por event_id falhou e o atleta tem check-ins válidos no mês,
      -- não enviamos alerta automático de 0%. Isso impede casos como atleta com
      -- presença no Admin aparecer como 0% nesta rotina.
      and not (s.presences = 0 and s.month_checkins > 0)
      and (s.presences::numeric / nullif(s.consolidated_trainings, 0)) <= 0.75
  loop
    select count(*)
      into previous_alerts
    from public.athlete_presence_alert_log log
    where log.athlete_id = item.athlete_id
      and log.organization_id = item.organization_id
      and log.period_start < v_period_start;

    alert_level := case when previous_alerts <= 0 then 1 else 2 end;
    percent := round(item.presence_percent)::integer;

    insert into public.athlete_presence_alert_log (
      athlete_id,
      period_start,
      period_end,
      presence_rate,
      presences,
      consolidated_trainings,
      alert_level,
      last_checked_at
    ) values (
      item.athlete_id,
      v_period_start,
      v_period_end,
      item.presence_percent,
      item.presences,
      item.consolidated_trainings,
      alert_level,
      v_run_started
    )
    on conflict (athlete_id, period_start)
    do update set
      period_end = excluded.period_end,
      presence_rate = excluded.presence_rate,
      presences = excluded.presences,
      consolidated_trainings = excluded.consolidated_trainings,
      alert_level = excluded.alert_level,
      last_checked_at = v_run_started
    returning id, athlete_notified_at
      into log_id, already_athlete_notified;

    if alert_level = 1 then
      athlete_message :=
        'Sua presença nos treinos chegou a ' || percent || '%. Quando você falta, o coletivo sente: ritmo, entrosamento e evolução ficam comprometidos. Os administradores também serão avisados para acompanharem de perto. Vamos virar essa chave no próximo treino? 🏐';
    else
      athlete_message :=
        'Mais um mês com frequência abaixo de 75% nos treinos. Os administradores serão notificados e poderão avaliar sua permanência no time. Ainda dá tempo de mudar essa história: sua presença faz diferença para todo o grupo. 🏐';
    end if;

    if already_athlete_notified is null then
      created_thread_id := null;

      insert into public.app_message_threads (
        subject,
        created_by,
        created_by_name,
        created_by_type,
        allow_reply,
        created_at,
        last_message_at,
        target_mode,
        target_user_type,
        preview
      ) values (
        'Alerta de presença nos treinos',
        item.athlete_id,
        'Olympus',
        'system',
        false,
        now(),
        now(),
        'selected_users',
        null,
        athlete_message
      )
      returning id into created_thread_id;

      insert into public.app_message_participants (
        thread_id,
        user_id,
        is_admin_sender,
        unread_count,
        is_read,
        viewed_at,
        created_at
      ) values (
        created_thread_id,
        item.athlete_id,
        false,
        1,
        false,
        null,
        now()
      );

      insert into public.app_messages (
        thread_id,
        sender_id,
        sender_name,
        sender_type,
        body,
        created_at
      ) values (
        created_thread_id,
        item.athlete_id,
        'Olympus',
        'system',
        athlete_message,
        now()
      );

      insert into public.app_message_schedules (
        title,
        message_body,
        target_mode,
        target_user_id,
        frequency,
        timezone,
        is_active,
        next_run_at,
        created_by,
        created_at,
        updated_at,
        delivery_channel,
        is_urgent,
        scheduled_for,
        time_of_day,
        status
      ) values (
        'Alerta de presença nos treinos',
        athlete_message,
        'single_user',
        item.athlete_id,
        'once',
        'America/Sao_Paulo',
        true,
        now(),
        item.athlete_id,
        now(),
        now(),
        'push',
        true,
        now(),
        local_now::time,
        'pending'
      );

      update public.athlete_presence_alert_log
      set athlete_notified_at = now()
      where id = log_id;
    end if;
  end loop;

  for org_item in
    select distinct log.organization_id
    from public.athlete_presence_alert_log log
    where log.period_start = v_period_start
      and log.last_checked_at = v_run_started
      and log.admins_notified_at is null
      and log.presence_rate <= 75
  loop
  select
    count(*)::integer,
    string_agg(
      coalesce(p.full_name, 'Atleta') || ': ' ||
      round(log.presence_rate)::integer || '% (' ||
      log.presences || '/' || log.consolidated_trainings || ')',
      E'\n'
      order by log.presence_rate asc, p.full_name asc
    )
    into admin_alert_count, admin_summary
  from public.athlete_presence_alert_log log
  left join public.profiles p on p.id = log.athlete_id
  where log.organization_id = org_item.organization_id
    and log.period_start = v_period_start
    and log.last_checked_at = v_run_started
    and log.admins_notified_at is null
    and log.presence_rate <= 75;

  if coalesce(admin_alert_count, 0) > 0 then
    insert into public.athlete_presence_admin_alert_log (
      organization_id,
      period_start,
      period_end,
      alert_count,
      updated_at
    ) values (
      org_item.organization_id,
      v_period_start,
      v_period_end,
      admin_alert_count,
      now()
    )
    on conflict (organization_id, period_start)
    do update set
      period_end = excluded.period_end,
      alert_count = excluded.alert_count,
      updated_at = now()
    returning notified_at into admin_log_notified_at;

    if admin_log_notified_at is null then
      admin_preview :=
        admin_alert_count || ' atleta(s) com presença em 75% ou menos nos treinos deste mês.';

      admin_message :=
        'Resumo de presença baixa nos treinos' || E'\n\n' ||
        admin_preview || E'\n\n' ||
        coalesce(admin_summary, '') || E'\n\n' ||
        'Os atletas listados receberam apenas a própria notificação individual.';

      for admin_item in
        select distinct p.id as admin_id
        from public.profiles p
        join public.organization_members om
          on om.user_id = p.id
         and om.organization_id = org_item.organization_id
         and om.status = 'active'
         and om.role in ('admin', 'owner')
        where p.organization_id = org_item.organization_id
          and coalesce(p.is_active, true) = true
      loop
        created_thread_id := null;

        insert into public.app_message_threads (
          subject,
          created_by,
          created_by_name,
          created_by_type,
          allow_reply,
          created_at,
          last_message_at,
          target_mode,
          target_user_type,
          preview
        ) values (
          'Resumo de presença baixa',
          admin_item.admin_id,
          'Olympus',
          'system',
          false,
          now(),
          now(),
          'selected_users',
          null,
          admin_preview
        )
        returning id into created_thread_id;

        insert into public.app_message_participants (
          thread_id,
          user_id,
          is_admin_sender,
          unread_count,
          is_read,
          viewed_at,
          created_at
        ) values (
          created_thread_id,
          admin_item.admin_id,
          false,
          1,
          false,
          null,
          now()
        );

        insert into public.app_messages (
          thread_id,
          sender_id,
          sender_name,
          sender_type,
          body,
          created_at
        ) values (
          created_thread_id,
          admin_item.admin_id,
          'Olympus',
          'system',
          admin_message,
          now()
        );

        insert into public.app_message_schedules (
          title,
          message_body,
          target_mode,
          target_user_id,
          frequency,
          timezone,
          is_active,
          next_run_at,
          created_by,
          created_at,
          updated_at,
          delivery_channel,
          is_urgent,
          scheduled_for,
          time_of_day,
          status
        ) values (
          'Resumo de presença baixa',
          admin_preview,
          'single_user',
          admin_item.admin_id,
          'once',
          'America/Sao_Paulo',
          true,
          now(),
          admin_item.admin_id,
          now(),
          now(),
          'push',
          true,
          now(),
          local_now::time,
          'pending'
        );
      end loop;

      update public.athlete_presence_alert_log
      set admins_notified_at = now()
      where period_start = v_period_start
        and organization_id = org_item.organization_id
        and last_checked_at = v_run_started
        and admins_notified_at is null
        and presence_rate <= 75;

      update public.athlete_presence_admin_alert_log
      set notified_at = now(), updated_at = now()
      where period_start = v_period_start
        and organization_id = org_item.organization_id;
    end if;
  end if;
  end loop;
end;
$function$;

CREATE OR REPLACE FUNCTION public.enqueue_training_presence_alerts_6h()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  item record;
  admin_item record;
  inserted_log_id bigint;
  created_thread_id uuid;
  athlete_message text;
  admin_message text;
  percent integer;
  local_now timestamp := timezone('America/Sao_Paulo', now());
begin
  for item in
    with upcoming_trainings as (
      select
        e.id as event_id,
        e.organization_id,
        coalesce(nullif(trim(e.event_name), ''), 'Treino Olympus') as event_name,
        coalesce(
          e.event_start_at,
          case
            when coalesce(e.event_date, '') ~ '^\d{2}/\d{2}/\d{4}$'
             and coalesce(e.event_time, '') <> ''
            then (to_date(e.event_date, 'DD/MM/YYYY') + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            when coalesce(e.event_date, '') ~ '^\d{4}-\d{2}-\d{2}'
             and coalesce(e.event_time, '') <> ''
            then (e.event_date::date + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            else null
          end
        ) as starts_at
      from public.events e
      where lower(coalesce(e.event_type, '')) like '%treino%'
    ),
    eligible_upcoming as (
      select *
      from upcoming_trainings
      where starts_at > now()
        and starts_at <= now() + interval '6 hours'
    ),
    month_training_events as (
      select
        c.user_id as athlete_id,
        e.id as event_id,
        e.organization_id,
        coalesce(
          e.event_start_at,
          case
            when coalesce(e.event_date, '') ~ '^\d{2}/\d{2}/\d{4}$'
             and coalesce(e.event_time, '') <> ''
            then (to_date(e.event_date, 'DD/MM/YYYY') + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            when coalesce(e.event_date, '') ~ '^\d{4}-\d{2}-\d{2}'
             and coalesce(e.event_time, '') <> ''
            then (e.event_date::date + e.event_time::time)
              at time zone 'America/Sao_Paulo'
            else null
          end
        ) as starts_at
      from public.convocations c
      join public.events e on e.id = c.event_id
      join public.profiles p on p.id = c.user_id
      where c.organization_id = e.organization_id
        and p.organization_id = e.organization_id
        and coalesce(c.event_role, 'athlete') = 'athlete'
        and coalesce(p.is_active, true) = true
        and lower(coalesce(e.event_type, '')) like '%treino%'
    ),
    consolidated as (
      select *
      from month_training_events
      where starts_at is not null
        and timezone('America/Sao_Paulo', starts_at)::date
          between date_trunc('month', local_now)::date
              and (date_trunc('month', local_now) + interval '1 month - 1 day')::date
        and now() > starts_at + interval '30 minutes'
    ),
    valid_checkins as (
      select distinct c.athlete_id, c.event_id
      from consolidated c
      join public.checkins ck
        on ck.event_id = c.event_id
       and ck.user_id = c.athlete_id
       and ck.organization_id = c.organization_id
      where lower(coalesce(ck.check_in_status, '')) not in (
        'cancelado', 'canceled', 'cancelled', 'erro', 'error', 'failed',
        'falhou', 'ausente', 'absence', 'absent', 'faltou', 'falta',
        'no_show', 'nao_compareceu', 'não_compareceu',
        'nao compareceu', 'não compareceu'
      )
    ),
    monthly_stats as (
      select
        c.athlete_id,
        c.organization_id,
        count(distinct c.event_id)::integer as consolidated_trainings,
        count(distinct v.event_id)::integer as presences
      from consolidated c
      left join valid_checkins v
        on v.athlete_id = c.athlete_id
       and v.event_id = c.event_id
      group by c.athlete_id, c.organization_id
    )
    select
      u.organization_id,
      u.event_id,
      u.event_name,
      u.starts_at,
      c.user_id as athlete_id,
      coalesce(p.full_name, 'Atleta') as athlete_name,
      s.presences,
      s.consolidated_trainings,
      round(
        (s.presences::numeric / nullif(s.consolidated_trainings, 0)) * 100,
        2
      ) as presence_rate
    from eligible_upcoming u
    join public.convocations c on c.event_id = u.event_id
      and c.organization_id = u.organization_id
    join public.profiles p on p.id = c.user_id
      and p.organization_id = u.organization_id
    join monthly_stats s on s.athlete_id = c.user_id
      and s.organization_id = u.organization_id
    where coalesce(c.event_role, 'athlete') = 'athlete'
      and coalesce(p.is_active, true) = true
      and s.consolidated_trainings > 0
      and (s.consolidated_trainings - s.presences) > 0
      and (s.presences::numeric / nullif(s.consolidated_trainings, 0)) <= 0.75
  loop
    inserted_log_id := null;

    insert into public.athlete_training_presence_alert_log (
      event_id,
      athlete_id,
      presence_rate,
      presences,
      consolidated_trainings
    ) values (
      item.event_id,
      item.athlete_id,
      item.presence_rate,
      item.presences,
      item.consolidated_trainings
    )
    on conflict (event_id, athlete_id) do nothing
    returning id into inserted_log_id;

    if inserted_log_id is null then
      continue;
    end if;

    percent := round(item.presence_rate)::integer;
    athlete_message :=
      'Seu treino começa em aproximadamente 6 horas. Sua frequência neste mês está em ' ||
      percent || '% (' || item.presences || '/' || item.consolidated_trainings ||
      '). Sua presença hoje é importante para você e para o time. 🏐';

    insert into public.app_message_threads (
      subject, created_by, created_by_name, created_by_type, allow_reply,
      created_at, last_message_at, target_mode, target_user_type, preview
    ) values (
      'Lembrete de baixa frequência', item.athlete_id, 'Olympus', 'system', false,
      now(), now(), 'selected_users', null, athlete_message
    ) returning id into created_thread_id;

    insert into public.app_message_participants (
      thread_id, user_id, is_admin_sender, unread_count, is_read,
      viewed_at, created_at
    ) values (
      created_thread_id, item.athlete_id, false, 1, false, null, now()
    );

    insert into public.app_messages (
      thread_id, sender_id, sender_name, sender_type, body, created_at
    ) values (
      created_thread_id, item.athlete_id, 'Olympus', 'system', athlete_message, now()
    );

    insert into public.app_message_schedules (
      title, message_body, target_mode, target_user_id, frequency, timezone,
      is_active, next_run_at, created_by, created_at, updated_at,
      delivery_channel, is_urgent, scheduled_for, time_of_day, status
    ) values (
      'Lembrete de baixa frequência', athlete_message, 'single_user',
      item.athlete_id, 'once', 'America/Sao_Paulo', true, now(),
      item.athlete_id, now(), now(), 'push', true, now(), local_now::time, 'pending'
    );

    update public.athlete_training_presence_alert_log
    set athlete_notified_at = now()
    where id = inserted_log_id;

    admin_message :=
      item.athlete_name || ' está com frequência de ' || percent || '% (' ||
      item.presences || '/' || item.consolidated_trainings || ') e foi convocado(a) para ' ||
      item.event_name || ', que começa em aproximadamente 6 horas.';

    for admin_item in
      select distinct p.id as admin_id
      from public.profiles p
      join public.organization_members om
        on om.user_id = p.id
       and om.organization_id = item.organization_id
       and om.status = 'active'
       and om.role in ('admin', 'owner')
      where p.organization_id = item.organization_id
        and coalesce(p.is_active, true) = true
    loop
      insert into public.app_message_threads (
        subject, created_by, created_by_name, created_by_type, allow_reply,
        created_at, last_message_at, target_mode, target_user_type, preview
      ) values (
        'Atleta com baixa frequência', admin_item.admin_id, 'Olympus', 'system', false,
        now(), now(), 'selected_users', null, admin_message
      ) returning id into created_thread_id;

      insert into public.app_message_participants (
        thread_id, user_id, is_admin_sender, unread_count, is_read,
        viewed_at, created_at
      ) values (
        created_thread_id, admin_item.admin_id, false, 1, false, null, now()
      );

      insert into public.app_messages (
        thread_id, sender_id, sender_name, sender_type, body, created_at
      ) values (
        created_thread_id, admin_item.admin_id, 'Olympus', 'system', admin_message, now()
      );

      insert into public.app_message_schedules (
        title, message_body, target_mode, target_user_id, frequency, timezone,
        is_active, next_run_at, created_by, created_at, updated_at,
        delivery_channel, is_urgent, scheduled_for, time_of_day, status
      ) values (
        'Atleta com baixa frequência', admin_message, 'single_user',
        admin_item.admin_id, 'once', 'America/Sao_Paulo', true, now(),
        admin_item.admin_id, now(), now(), 'push', true, now(), local_now::time, 'pending'
      );
    end loop;

    update public.athlete_training_presence_alert_log
    set admins_notified_at = now()
    where id = inserted_log_id;
  end loop;
end;
$function$;

-- Cron runs as postgres. Clients must not invoke these security-definer jobs.
revoke execute on function public.enqueue_athlete_presence_alerts() from public, anon, authenticated;
revoke execute on function public.enqueue_training_presence_alerts_6h() from public, anon, authenticated;

