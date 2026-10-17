-- Owner dashboard D5 (FARM_INSIGHTS_PLAN.md in the app repo): alerts.
--
-- - The 18:00 managers' summary also counts overdue tasks.
-- - New hourly alerts to managers (private.run_dashboard_alerts):
--   sections not checked (Saturday 08:00), urgent/high issues nobody is on
--   (09:00, one message a day), irrigation line problems (09:00, once a
--   month per zone, only when the water problems are recent) and workers
--   who have not started (10:00).
-- - Push text for the new kinds.

alter table public.notifications
  drop constraint notifications_kind_check;

alter table public.notifications
  add constraint notifications_kind_check check (kind in (
    'task_assigned',
    'task_returned',
    'task_needs_review',
    'issue_reported',
    'stock_skipped',
    'stock_low',
    'task_reminder',
    'daily_tasks',
    'daily_summary',
    'people_not_started',
    'issues_unhandled',
    'line_problem',
    'sections_not_checked'
  ));

create or replace function private.notification_text(
  p_kind text,
  p_data jsonb,
  p_language text
)
returns table (title text, body text)
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_ar boolean := p_language = 'ar';
  v_title text := coalesce(p_data ->> 'title', '');
  v_emoji text := case p_data ->> 'task_type'
    when 'irrigation' then '💧'
    when 'fertilization' then '🌱'
    when 'harmful_weed_control' then '🌿'
    when 'dripper_maintenance' then '🔧'
    when 'tree_inspection' then '🔍'
    when 'engineer_review' then '📋'
    when 'pest_control' then '🐛'
    when 'disease_control' then '🩺'
    else '📌'
  end;
  v_issue text := case p_data ->> 'issue_type'
    when 'insufficient_irrigation' then
      case when v_ar then 'ري غير كافٍ' else 'Insufficient irrigation' end
    when 'excess_irrigation' then
      case when v_ar then 'مياه زائدة' else 'Too much water' end
    when 'clogged_dripper' then
      case when v_ar then 'مشكلة في النقّاط' else 'Dripper problem' end
    when 'leak_or_dripper_damage' then
      case when v_ar then 'مشكلة في النقّاط' else 'Dripper problem' end
    when 'harmful_weed' then
      case when v_ar then 'أعشاب ضارة' else 'Harmful weed' end
    when 'pest_or_disease' then
      case when v_ar then 'آفة أو مرض' else 'Pest or disease' end
    when 'tree_damage' then
      case when v_ar then 'تلف في الشجرة' else 'Tree damage' end
    else case when v_ar then 'مشكلة أخرى' else 'Other issue' end
  end;
begin
  case p_kind
    when 'task_assigned' then
      title := v_emoji || ' ' || case when v_ar
        then 'مهمة جديدة: ' else 'New task: ' end || v_title;
      body := case when v_ar
        then 'اضغط لمعرفة المطلوب.' else 'Tap to see what to do.' end;
    when 'task_returned' then
      title := '↩️ ' || case when v_ar
        then 'أُعيدت المهمة: ' else 'Task returned: ' end || v_title;
      body := coalesce(nullif(p_data ->> 'note', ''), case when v_ar
        then 'راجعها وأعد تنفيذها.' else 'Please check and redo it.' end);
    when 'task_needs_review' then
      title := '📋 ' || case when v_ar
        then 'بانتظار المراجعة: ' else 'Needs review: ' end || v_title;
      body := case when v_ar
        then 'مهمة منتهية تنتظر مراجعتك.'
        else 'A finished task is waiting for your review.' end;
    when 'issue_reported' then
      title := case p_data ->> 'severity'
          when 'urgent' then '🔴 ' when 'high' then '🟠 ' else '🟡 ' end
        || case when v_ar then 'مشكلة جديدة: ' else 'New issue: ' end
        || v_issue;
      body := case when v_ar then 'الشجرة ' else 'Tree ' end
        || coalesce(p_data ->> 'tree_code', '');
    when 'stock_skipped' then
      title := '⚠️ ' || case when v_ar
        then 'لم يُنفَّذ الجدول: ' else 'Schedule skipped: ' end
        || coalesce(p_data ->> 'plan_title', '');
      body := case when v_ar
        then 'لا يوجد مخزون كافٍ من ' else 'Not enough in stock: ' end
        || coalesce(p_data ->> 'item_name', '');
    when 'stock_low' then
      title := '📦 ' || case when v_ar
        then 'مخزون منخفض: ' else 'Low stock: ' end
        || coalesce(p_data ->> 'item_name', '');
      body := case when v_ar then 'المتبقي ' else 'Left: ' end
        || coalesce(p_data ->> 'quantity', '')
        || case when v_ar then ' (الحد الأدنى ' else ' (minimum ' end
        || coalesce(p_data ->> 'minimum', '') || ')';
    when 'task_reminder' then
      title := '⏰ ' || case when v_ar
        then 'لم تبدأ بعد: ' else 'Not started yet: ' end || v_title;
      body := case when v_ar
        then 'هذه المهمة لليوم.' else 'This task is for today.' end;
    when 'daily_tasks' then
      title := '☀️ ' || case when v_ar
        then 'مهامك اليوم: ' else 'Your tasks today: ' end
        || coalesce(p_data ->> 'count', '0');
      body := case when v_ar
        then 'اضغط لعرضها.' else 'Tap to see them.' end;
    when 'daily_summary' then
      title := '📊 ' || case when v_ar
        then 'اليوم في المزرعة' else 'Today on the farm' end;
      body := case when v_ar
        then coalesce(p_data ->> 'completed', '0') || ' مهام منجزة · '
          || coalesce(p_data ->> 'issues', '0') || ' مشاكل جديدة · '
          || coalesce(p_data ->> 'review', '0') || ' بانتظار المراجعة'
          || case when coalesce((p_data ->> 'overdue')::int, 0) > 0
               then ' · ' || (p_data ->> 'overdue') || ' متأخرة' else '' end
        else coalesce(p_data ->> 'completed', '0') || ' tasks done · '
          || coalesce(p_data ->> 'issues', '0') || ' new issues · '
          || coalesce(p_data ->> 'review', '0') || ' waiting for review'
          || case when coalesce((p_data ->> 'overdue')::int, 0) > 0
               then ' · ' || (p_data ->> 'overdue') || ' overdue' else '' end
      end;
    when 'people_not_started' then
      title := '⏳ ' || case when v_ar
        then 'لم يبدأ العمل بعد' else 'Not started yet' end;
      body := coalesce(p_data ->> 'names', '') || case when v_ar
        then ' · لديهم مهام اليوم ولم يُسجَّل أي نشاط.'
        else ' · tasks today and nothing recorded.' end;
    when 'issues_unhandled' then
      title := '🔴 ' || case when v_ar
        then 'مشكلات عاجلة بلا مسؤول: ' else 'Urgent issues nobody is on: ' end
        || coalesce(p_data ->> 'count', '0');
      body := case when v_ar
        then 'تنتظر أكثر من يوم. اضغط لإسنادها.'
        else 'Waiting more than a day. Tap to assign them.' end;
    when 'line_problem' then
      title := '💧 ' || case when v_ar
        then 'مشكلة في خط الري: ' else 'Irrigation line problem: ' end
        || coalesce(p_data ->> 'zone', '');
      body := coalesce(p_data ->> 'water_trees', '0') || case when v_ar
        then ' أشجار بها مشكلات مياه من ' else ' trees with water problems of ' end
        || coalesce(p_data ->> 'trees', '0') || case when v_ar
        then '. افحص المحبس والخط.' else '. Check the valve and line.' end;
    when 'sections_not_checked' then
      title := '🔍 ' || case when v_ar
        then 'أقسام لم تُفحص منذ 14 يومًا' else 'Sections not checked in 14 days' end;
      body := case when v_ar then 'الأقسام: ' else 'Sections: ' end
        || coalesce(p_data ->> 'codes', '');
    else
      title := case when v_ar then 'الواحات' else 'Al Wahat' end;
      body := '';
  end case;
  return next;
end;
$$;

-- The owner dashboard's alerts, run by run_notification_jobs every hour
-- (Cairo time). Each goes to the farm's managers, at most once per key.
--   08:00 Saturday  sections not inspected in 14 days
--   09:00           urgent and high issues waiting over a day, nobody on them
--   09:00           a zone whose recent water problems hit >= 20% of its
--                   trees (once a month per zone)
--   10:00           workers with tasks today and nothing recorded
create or replace function private.run_dashboard_alerts(
  p_local timestamp
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_hour integer := extract(hour from p_local)::integer;
  v_today date := p_local::date;
  v_now timestamptz := p_local at time zone 'Africa/Cairo';
  v_day_start timestamptz := v_today::timestamp at time zone 'Africa/Cairo';
  v_count integer := 0;
  rec record;
begin
  if v_hour = 8 and extract(isodow from v_today) = 6 then
    for rec in
      select s.farm_id,
             string_agg(s.code, ', ' order by s.sort_order) as codes,
             count(*) as n
      from public.farm_sections s
      where s.is_active
        and exists (
          select 1 from public.trees tr
          where tr.section_id = s.id and tr.is_active
        )
        and not exists (
          select 1
          from public.inspection_session_items it
          join public.trees tr on tr.id = it.tree_id
          where tr.section_id = s.id
            and it.status = 'inspected'
            and it.observed_at >= v_now - interval '14 days'
        )
      group by s.farm_id
    loop
      v_count := v_count + private.notify(
        private.farm_manager_ids(rec.farm_id),
        rec.farm_id,
        'sections_not_checked',
        jsonb_build_object('codes', rec.codes, 'count', rec.n),
        p_dedupe_key => 'sections_not_checked:' || v_today
      );
    end loop;
  end if;

  if v_hour = 9 then
    for rec in
      select i.farm_id,
             count(*) as n,
             count(*) filter (where i.severity = 'urgent') as urgent
      from public.tree_issues i
      where i.status in ('open', 'in_review')
        and i.severity in ('high', 'urgent')
        and i.reported_at < v_now - interval '24 hours'
        and not exists (
          select 1 from public.tree_issue_claims c
          where c.tree_issue_id = i.id and c.is_active
        )
      group by i.farm_id
    loop
      v_count := v_count + private.notify(
        private.farm_manager_ids(rec.farm_id),
        rec.farm_id,
        'issues_unhandled',
        jsonb_build_object('count', rec.n, 'urgent', rec.urgent),
        p_urgent => rec.urgent > 0,
        p_dedupe_key => 'issues_unhandled:' || v_today
      );
    end loop;

    for rec in
      select z.id as zone_id, s.farm_id, s.code as section_code,
             z.code as zone_code,
             (select count(*) from public.trees tr
               where tr.irrigation_zone_id = z.id and tr.is_active) as trees,
             count(distinct i.tree_id) as water_trees
      from public.tree_issues i
      join public.trees tr on tr.id = i.tree_id
      join public.irrigation_zones z on z.id = tr.irrigation_zone_id
      join public.farm_sections s on s.id = z.section_id
      where i.status in ('open', 'in_review')
        and private.is_water_issue(i.issue_type)
      group by z.id, s.farm_id, s.code, z.code
      having count(distinct i.tree_id) >= 2
        and max(i.reported_at) >= v_now - interval '7 days'
    loop
      if rec.water_trees * 5 >= greatest(rec.trees, 1) then
        v_count := v_count + private.notify(
          private.farm_manager_ids(rec.farm_id),
          rec.farm_id,
          'line_problem',
          jsonb_build_object(
            'zone_id', rec.zone_id,
            'zone', rec.section_code || ' · '
              || coalesce(substring(rec.zone_code from 'SM[0-9]+-[0-9]+$'),
                          rec.zone_code),
            'water_trees', rec.water_trees,
            'trees', rec.trees
          ),
          p_dedupe_key => 'line_problem:' || rec.zone_id || ':'
            || to_char(v_today, 'YYYY-MM')
        );
      end if;
    end loop;
  end if;

  if v_hour = 10 then
    for rec in
      select x.farm_id,
             string_agg(x.full_name, ', ' order by x.full_name) as names,
             count(*) as n
      from (
        select t.farm_id, p.id, p.full_name
        from public.tasks t
        join public.task_assignments ta on ta.task_id = t.id and ta.is_active
        join public.profiles p on p.id = ta.assignee_profile_id and p.is_active
        join public.farm_memberships fm
          on fm.profile_id = p.id and fm.farm_id = t.farm_id
         and fm.is_active and fm.role = 'worker'
        where t.status::text <> 'cancelled'
          and coalesce(
            t.scheduled_for,
            (t.due_at at time zone 'Africa/Cairo')::date
          ) = v_today
        group by t.farm_id, p.id, p.full_name
        having count(*) filter (where t.status::text in
                 ('completed', 'approved', 'needs_engineer_review')) = 0
          and not exists (
            select 1 from public.task_activity_log l
            where l.actor_profile_id = p.id
              and l.created_at >= v_day_start
          )
          and not exists (
            select 1 from public.inspection_session_items it
            where it.observed_by_profile_id = p.id
              and it.observed_at >= v_day_start
          )
      ) x
      group by x.farm_id
    loop
      v_count := v_count + private.notify(
        private.farm_manager_ids(rec.farm_id),
        rec.farm_id,
        'people_not_started',
        jsonb_build_object('names', rec.names, 'count', rec.n),
        p_dedupe_key => 'people_not_started:' || v_today
      );
    end loop;
  end if;

  return v_count;
end;
$$;

revoke all on function private.run_dashboard_alerts(timestamp)
  from public, anon, authenticated;

create or replace function private.run_notification_jobs(
  p_now timestamptz default now()
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_local timestamp := p_now at time zone 'Africa/Cairo';
  v_hour integer := extract(hour from v_local)::integer;
  v_today date := v_local::date;
  v_daily integer := 0;
  v_reminders integer := 0;
  v_summaries integer := 0;
  v_alerts integer := 0;
  v_pruned integer;
  v_pushed integer;
  rec record;
begin
  v_pruned := private.prune_push_subscriptions();

  if v_hour = 6 then
    for rec in
      select ta.assignee_profile_id as person, t.farm_id,
             count(distinct t.id) as task_count
      from public.tasks t
      join public.task_assignments ta
        on ta.task_id = t.id and ta.is_active
      join public.profiles p
        on p.id = ta.assignee_profile_id and p.is_active
      where t.status::text in ('assigned', 'in_progress', 'returned')
        and coalesce(
          t.scheduled_for,
          (t.due_at at time zone 'Africa/Cairo')::date
        ) = v_today
      group by ta.assignee_profile_id, t.farm_id
    loop
      v_daily := v_daily + private.notify(
        array[rec.person],
        rec.farm_id,
        'daily_tasks',
        jsonb_build_object('count', rec.task_count, 'date', v_today),
        p_dedupe_key => 'daily_tasks:' || v_today
      );
    end loop;
  end if;

  if v_hour = 12 then
    for rec in
      select t.id, t.farm_id, t.title, t.task_type
      from public.tasks t
      where t.status::text = 'assigned'
        and coalesce(
          t.scheduled_for,
          (t.due_at at time zone 'Africa/Cairo')::date
        ) = v_today
    loop
      v_reminders := v_reminders + private.notify(
        private.task_assignee_ids(rec.id),
        rec.farm_id,
        'task_reminder',
        jsonb_build_object('title', rec.title, 'task_type', rec.task_type),
        p_task_id => rec.id,
        p_dedupe_key => 'task_reminder:' || rec.id
      );
    end loop;
  end if;

  if v_hour = 18 then
    for rec in
      select f.id as farm_id,
        (select count(*) from public.tasks t
          where t.farm_id = f.id
            and t.completed_at is not null
            and (t.completed_at at time zone 'Africa/Cairo')::date = v_today
        ) as completed,
        (select count(*) from public.tree_issues i
          where i.farm_id = f.id
            and (i.created_at at time zone 'Africa/Cairo')::date = v_today
        ) as issues,
        (select count(*) from public.tasks t
          where t.farm_id = f.id
            and t.status::text = 'needs_engineer_review'
        ) as review,
        (select count(*) from public.tasks t
          where t.farm_id = f.id
            and t.status::text in ('draft', 'assigned', 'in_progress', 'returned')
            and coalesce(
              t.scheduled_for,
              (t.due_at at time zone 'Africa/Cairo')::date
            ) < v_today
        ) as overdue
      from public.farms f
    loop
      if rec.completed + rec.issues + rec.review + rec.overdue > 0 then
        v_summaries := v_summaries + private.notify(
          private.farm_manager_ids(rec.farm_id),
          rec.farm_id,
          'daily_summary',
          jsonb_build_object(
            'completed', rec.completed,
            'issues', rec.issues,
            'review', rec.review,
            'overdue', rec.overdue,
            'date', v_today
          ),
          p_dedupe_key => 'daily_summary:' || v_today
        );
      end if;
    end loop;
  end if;

  -- Owner dashboard alerts (FARM_INSIGHTS_PLAN.md, D5), to managers.
  v_alerts := private.run_dashboard_alerts(v_local);

  v_pushed := private.dispatch_pushes();

  return jsonb_build_object(
    'cairo_hour', v_hour,
    'daily_tasks', v_daily,
    'reminders', v_reminders,
    'summaries', v_summaries,
    'dashboard_alerts', v_alerts,
    'pruned_subscriptions', v_pruned,
    'pushed', v_pushed
  );
end;
$$;
