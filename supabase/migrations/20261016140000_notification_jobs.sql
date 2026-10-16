-- Notifications N4 (NOTIFICATIONS_PLAN.md in the app repo): summaries and
-- reminders, run hourly by pg_cron five minutes after task generation.
--
-- Cairo time:
--   06:00  each person with tasks today gets one "your tasks today: N"
--   12:00  tasks for today that were never started -> their assignees
--   18:00  owners and engineer get the day's summary (tasks done, new
--          issues, waiting for review) when anything happened
-- Every run also sends pushes held back by quiet hours (21:00-06:00) and
-- deletes subscriptions the push services reported as gone.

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
        ) as review
      from public.farms f
    loop
      if rec.completed + rec.issues + rec.review > 0 then
        v_summaries := v_summaries + private.notify(
          private.farm_manager_ids(rec.farm_id),
          rec.farm_id,
          'daily_summary',
          jsonb_build_object(
            'completed', rec.completed,
            'issues', rec.issues,
            'review', rec.review,
            'date', v_today
          ),
          p_dedupe_key => 'daily_summary:' || v_today
        );
      end if;
    end loop;
  end if;

  v_pushed := private.dispatch_pushes();

  return jsonb_build_object(
    'cairo_hour', v_hour,
    'daily_tasks', v_daily,
    'reminders', v_reminders,
    'summaries', v_summaries,
    'pruned_subscriptions', v_pruned,
    'pushed', v_pushed
  );
end;
$$;

revoke all on function private.run_notification_jobs(timestamptz)
  from public, anon, authenticated;

-- Five minutes after the hourly task generation, so 06:00 counts the tasks
-- it made.
select cron.schedule(
  'al_wahat_notifications_hourly',
  '5 * * * *',
  'select private.run_notification_jobs()'
);
