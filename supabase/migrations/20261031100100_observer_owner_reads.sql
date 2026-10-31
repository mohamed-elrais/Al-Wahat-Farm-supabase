-- Observer-owner reads (app repo OBSERVER_OWNER_PLAN.md).
--
-- Only read checks change. Every add or edit still checks for owner,
-- agricultural_engineer or worker, so the server refuses the observer's
-- writes without any change to a write function.

create or replace function private.can_read_as_manager(p_farm_id uuid)
 returns boolean
 language sql
 stable security definer
 set search_path to ''
as $function$
  select exists (
    select 1
    from public.farm_memberships fm
    where fm.farm_id = p_farm_id
      and fm.profile_id = (select auth.uid())
      and fm.is_active = true
      and fm.role = any (
        array[
          'owner',
          'agricultural_engineer',
          'observer_owner'
        ]::public.farm_role[]
      )
  );
$function$;

comment on function private.can_read_as_manager(uuid) is
  'Reads what managers read: owner, agricultural engineer, observer-owner. Never use it for a write.';

create or replace function private.can_read_as_owner(p_farm_id uuid)
 returns boolean
 language sql
 stable security definer
 set search_path to ''
as $function$
  select exists (
    select 1
    from public.farm_memberships fm
    where fm.farm_id = p_farm_id
      and fm.profile_id = (select auth.uid())
      and fm.is_active = true
      and fm.role = any (
        array['owner', 'observer_owner']::public.farm_role[]
      )
  );
$function$;

comment on function private.can_read_as_owner(uuid) is
  'Reads the owner''s private data (offshoots): owner, observer-owner. Never use it for a write.';

revoke all on function private.can_read_as_manager(uuid) from public;
revoke all on function private.can_read_as_owner(uuid) from public;
grant execute on function private.can_read_as_manager(uuid) to authenticated;
grant execute on function private.can_read_as_owner(uuid) to authenticated;


-- Working on a task (start, finish, photos, resolving its issues) used to
-- be "can view the task". Viewing now includes the observer, so the work
-- check keeps today's rule on its own: managers and the task's assignees.
CREATE OR REPLACE FUNCTION private.can_operate_task(p_task_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.tasks t
    where t.id = p_task_id
      and (
        private.is_operational_manager(t.farm_id)
        or private.is_active_task_assignee(t.id)
      )
  );
$function$;

-- Shared visibility checks used by the table rules.

CREATE OR REPLACE FUNCTION private.can_view_task(p_task_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.tasks t
    where t.id = p_task_id
      and (
        private.can_read_as_manager(t.farm_id)
        or private.is_active_task_assignee(t.id)
      )
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_tree_issue(p_tree_issue_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.tree_issues ti
    where ti.id = p_tree_issue_id
      and (
        private.can_read_as_manager(ti.farm_id)
        or ti.reported_by_profile_id = (select auth.uid())
        or exists (
          select 1
          from public.tasks t
          join public.task_assignments ta on ta.task_id = t.id
          where t.related_tree_issue_id = ti.id
            and ta.assignee_profile_id = (select auth.uid())
            and ta.is_active = true
        )
        or exists (
          select 1
          from public.task_tree_issues tti
          join public.task_assignments ta on ta.task_id = tti.task_id
          where tti.tree_issue_id = ti.id
            and ta.assignee_profile_id = (select auth.uid())
            and ta.is_active = true
        )
      )
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_inspection_session(p_session_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.inspection_sessions ins
    where ins.id = p_session_id
      and (
        private.can_read_as_manager(ins.farm_id)
        or ins.inspector_profile_id = (select auth.uid())
        or private.can_view_task(ins.task_id)
      )
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_tree_issue_claim(p_claim_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.tree_issue_claims c
    where c.id = p_claim_id
      and (
        private.can_read_as_manager(c.farm_id)
        or c.claimed_by_profile_id = (select auth.uid())
        or private.can_view_task(c.task_id)
      )
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_operation_plan(p_operation_plan_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.operation_plans op
    where op.id = p_operation_plan_id
      and private.can_read_as_manager(op.farm_id)
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_operation_plan_run(p_operation_plan_run_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.operation_plan_runs opr
    join public.operation_plans op
      on op.id = opr.operation_plan_id
    where opr.id = p_operation_plan_run_id
      and private.can_read_as_manager(op.farm_id)
  );
$function$;

CREATE OR REPLACE FUNCTION private.can_view_operation_task_generation_log(p_log_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1
    from public.operation_task_generation_logs log
    where log.id = p_log_id
      and log.farm_id is not null
      and private.can_read_as_manager(log.farm_id)
  );
$function$;

-- Inventory pictures.

CREATE OR REPLACE FUNCTION private.can_view_inventory_image_path(p_name text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_parts text[] := storage.foldername(p_name);
  v_farm uuid;
begin
  if array_length(v_parts, 1) < 3 or v_parts[3] <> 'inventory' then
    return false;
  end if;

  begin
    v_farm := v_parts[2]::uuid;
  exception
    when invalid_text_representation then
      return false;
  end;

  return private.is_operational_farm_member(v_farm)
    or private.can_read_as_manager(v_farm);
end;
$function$;

-- Read functions.

CREATE OR REPLACE FUNCTION public.get_owner_dashboard(p_farm_id uuid, p_section_id uuid DEFAULT NULL::uuid, p_period_days integer DEFAULT 7)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  -- Priority score weights (FARM_INSIGHTS_PLAN.md, "Where to focus").
  c_urgent constant integer := 4;
  c_high constant integer := 3;
  c_medium constant integer := 2;
  c_low constant integer := 1;
  c_old_issue constant integer := 2;     -- per issue open > 14 days
  c_line_problem constant integer := 3;  -- water issues on >= 20% of trees
  c_unchecked constant integer := 2;     -- zone not inspected in 14 days
  c_check_days constant integer := 14;
  c_stale_days constant integer := 3;
  c_no_activity_hour constant integer := 10;

  v_tz text;
  v_now timestamptz := now();
  v_local timestamp;
  v_today date;
  v_period integer := greatest(1, least(coalesce(p_period_days, 7), 90));
  v_from timestamptz;
  v_prev_from timestamptz;
  v_check_from timestamptz;
  v_day_start timestamptz;
  v_attention jsonb;
  v_today_json jsonb;
  v_coverage jsonb;
  v_issues jsonb;
  v_focus jsonb;
  v_period_json jsonb;
  v_coming jsonb;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select f.timezone into v_tz
  from public.farms f
  where f.id = p_farm_id;

  if not found then
    raise exception 'Farm not found'
      using errcode = 'P0002';
  end if;

  if not private.can_read_as_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can view the dashboard'
      using errcode = '42501';
  end if;

  if p_section_id is not null and not exists (
    select 1 from public.farm_sections s
    where s.id = p_section_id and s.farm_id = p_farm_id
  ) then
    raise exception 'Section not found'
      using errcode = 'P0002';
  end if;

  v_local := v_now at time zone v_tz;
  v_today := v_local::date;
  v_day_start := v_today::timestamp at time zone v_tz;
  v_from := (v_today - (v_period - 1))::timestamp at time zone v_tz;
  v_prev_from := (v_today - (2 * v_period - 1))::timestamp at time zone v_tz;
  v_check_from := v_now - make_interval(days => c_check_days);

  -- Scoped working sets, reused below.
  create temporary table if not exists dash_tasks (
    id uuid primary key,
    task_type public.task_type,
    title text,
    status public.task_status,
    priority public.task_priority,
    day date,
    completed_at timestamptz,
    created_at timestamptz
  ) on commit drop;
  truncate dash_tasks;

  insert into dash_tasks
  select t.id, t.task_type, t.title, t.status, t.priority,
         coalesce(t.scheduled_for, (t.due_at at time zone v_tz)::date),
         t.completed_at, t.created_at
  from public.tasks t
  where t.farm_id = p_farm_id
    and t.status <> 'cancelled'
    and (p_section_id is null or private.task_in_section(t.id, p_section_id));

  create temporary table if not exists dash_issues (
    id uuid primary key,
    tree_id uuid,
    section_id uuid,
    zone_id uuid,
    issue_type public.tree_issue_type,
    severity public.issue_severity,
    status public.tree_issue_status,
    reported_at timestamptz,
    resolved_at timestamptz,
    dismissed_at timestamptz,
    claimed boolean
  ) on commit drop;
  truncate dash_issues;

  insert into dash_issues
  select i.id, i.tree_id, tr.section_id, tr.irrigation_zone_id,
         i.issue_type, i.severity, i.status, i.reported_at, i.resolved_at,
         case when i.status = 'dismissed' then coalesce(
           (select min(e.created_at) from public.tree_issue_events e
             where e.tree_issue_id = i.id and e.event_type = 'dismissed'),
           i.updated_at
         ) end,
         exists (
           select 1 from public.tree_issue_claims c
           where c.tree_issue_id = i.id and c.is_active
         )
  from public.tree_issues i
  join public.trees tr on tr.id = i.tree_id
  where i.farm_id = p_farm_id
    and (p_section_id is null or tr.section_id = p_section_id);

  -- Last time each active tree was inspected.
  create temporary table if not exists dash_trees (
    id uuid primary key,
    section_id uuid,
    zone_id uuid,
    last_checked_at timestamptz
  ) on commit drop;
  truncate dash_trees;

  insert into dash_trees
  select tr.id, tr.section_id, tr.irrigation_zone_id,
         (select max(it.observed_at)
            from public.inspection_session_items it
           where it.tree_id = tr.id and it.status = 'inspected')
  from public.trees tr
  where tr.farm_id = p_farm_id
    and tr.is_active
    and (p_section_id is null or tr.section_id = p_section_id);

  -- ---------------------------------------------------------------
  -- Needs your attention
  -- ---------------------------------------------------------------
  select jsonb_build_object(
    'urgent_issues', (select count(*) from dash_issues
      where status in ('open', 'in_review') and severity = 'urgent'),
    'high_issues', (select count(*) from dash_issues
      where status in ('open', 'in_review') and severity = 'high'),
    'urgent_high_unassigned', (select count(*) from dash_issues
      where status in ('open', 'in_review')
        and severity in ('urgent', 'high') and not claimed),
    'issues_to_confirm', (select count(*) from dash_issues
      where status = 'in_review'),
    'issues_without_task', (select count(*) from dash_issues
      where status = 'open' and not claimed
        and reported_at < v_now - interval '7 days'),
    'tasks_to_review', (select count(*) from dash_tasks
      where status = 'needs_engineer_review'),
    'overdue_tasks', (select count(*) from dash_tasks
      where status in ('draft', 'assigned', 'in_progress', 'returned')
        and day < v_today),
    'unassigned_tasks', (select count(*) from dash_tasks dt
      where dt.status in ('draft', 'assigned', 'in_progress', 'returned')
        and not exists (
          select 1 from public.task_assignments ta
          where ta.task_id = dt.id and ta.is_active
        )),
    'stuck_tasks', (select count(*) from dash_tasks dt
      where dt.status = 'in_progress'
        and dt.task_type <> 'tree_inspection'
        and coalesce((select max(l.created_at) from public.task_activity_log l
                       where l.task_id = dt.id), dt.created_at)
            < v_now - make_interval(days => c_stale_days)),
    'unfinished_inspections', coalesce((
      select jsonb_agg(x order by x.last_activity_at)
      from (
        select ses.id as session_id,
               ses.task_id,
               ses.section_id,
               s.code as section_code,
               ses.status,
               ses.inspected_trees,
               ses.total_trees,
               p.full_name as inspector_name,
               greatest(
                 ses.created_at,
                 coalesce(ses.started_at, ses.created_at),
                 coalesce(ses.paused_at, ses.created_at),
                 coalesce((select max(it.observed_at)
                             from public.inspection_session_items it
                            where it.session_id = ses.id), ses.created_at)
               ) as last_activity_at
        from public.inspection_sessions ses
        join public.farm_sections s on s.id = ses.section_id
        left join public.profiles p on p.id = ses.inspector_profile_id
        where ses.farm_id = p_farm_id
          and ses.status in ('not_started', 'in_progress', 'paused')
          and (p_section_id is null or ses.section_id = p_section_id)
      ) x
      where x.last_activity_at < v_now - make_interval(days => c_stale_days)
    ), '[]'::jsonb),
    'low_stock', coalesce((
      select jsonb_agg(jsonb_build_object(
        'item_id', ii.id,
        'name', ii.name,
        'unit', ii.unit,
        'quantity', ii.quantity,
        'minimum_stock', ii.minimum_stock
      ) order by ii.quantity / nullif(ii.minimum_stock, 0), ii.name)
      from public.inventory_items ii
      where ii.farm_id = p_farm_id
        and ii.is_active
        and ii.minimum_stock is not null
        and ii.quantity <= ii.minimum_stock
    ), '[]'::jsonb),
    'items_without_minimum', (select count(*) from public.inventory_items ii
      where ii.farm_id = p_farm_id and ii.is_active
        and ii.minimum_stock is null),
    'blocked_runs', coalesce((
      select jsonb_agg(jsonb_build_object(
        'operation_plan_id', op.id,
        'title', op.title,
        'operation_type', op.operation_type,
        'operation_date', r.operation_date,
        'reason', r.blocked_reason
      ) order by r.operation_date desc)
      from public.operation_plan_runs r
      join public.operation_plans op on op.id = r.operation_plan_id
      where op.farm_id = p_farm_id
        and r.blocked_reason is not null
        and r.operation_date >= v_today - 7
    ), '[]'::jsonb)
  ) into v_attention;

  -- ---------------------------------------------------------------
  -- Today's work, overall and per person
  -- ---------------------------------------------------------------
  select jsonb_build_object(
    'date', v_today,
    'local_time', to_char(v_local, 'HH24:MI'),
    'after_no_activity_cutoff',
      extract(hour from v_local)::integer >= c_no_activity_hour,
    'total', count(*),
    'done', count(*) filter (where status in
      ('completed', 'approved', 'needs_engineer_review')),
    'in_progress', count(*) filter (where status = 'in_progress'),
    'not_started', count(*) filter (where status in
      ('draft', 'assigned', 'returned'))
  )
  into v_today_json
  from dash_tasks
  where day = v_today;

  v_today_json := v_today_json || jsonb_build_object('people', coalesce((
    select jsonb_agg(row_to_json(x)::jsonb
      order by x.today_total desc, x.open_total desc, x.full_name)
    from (
      select p.id as profile_id,
             p.full_name,
             p.phone_number,
             (array_agg(fm.role::text order by fm.role))[1] as role,
             count(distinct dt.id) filter (where dt.day = v_today)
               as today_total,
             count(distinct dt.id) filter (where dt.day = v_today
               and dt.status in ('completed', 'approved',
                                 'needs_engineer_review')) as today_done,
             count(distinct dt.id) filter (where dt.status = 'in_progress')
               as in_progress,
             count(distinct dt.id) filter (where dt.status in
               ('draft', 'assigned', 'in_progress', 'returned'))
               as open_total,
             count(distinct dt.id) filter (where dt.status in
               ('draft', 'assigned', 'in_progress', 'returned')
               and dt.day < v_today) as overdue,
             (select max(l.created_at) from public.task_activity_log l
               join public.tasks t2 on t2.id = l.task_id
              where l.actor_profile_id = p.id
                and t2.farm_id = p_farm_id
                and l.action in ('started', 'completed', 'photo_added',
                                 'commented')
                and l.created_at >= v_day_start) as last_activity_today,
             (select max(it.observed_at)
                from public.inspection_session_items it
                join public.inspection_sessions ses on ses.id = it.session_id
               where it.observed_by_profile_id = p.id
                 and ses.farm_id = p_farm_id
                 and it.observed_at >= v_day_start) as last_inspection_today
      from public.farm_memberships fm
      join public.profiles p on p.id = fm.profile_id and p.is_active
      left join public.task_assignments ta
        on ta.assignee_profile_id = p.id and ta.is_active
      left join dash_tasks dt on dt.id = ta.task_id
      where fm.farm_id = p_farm_id
        and fm.is_active
        and fm.role in ('owner', 'agricultural_engineer', 'worker')
      group by p.id, p.full_name, p.phone_number
      having count(distinct dt.id) filter (where dt.day = v_today
               or dt.status in ('draft', 'assigned', 'in_progress',
                                'returned')) > 0
    ) x
  ), '[]'::jsonb));

  -- ---------------------------------------------------------------
  -- Inspection coverage, per section with trees
  -- ---------------------------------------------------------------
  select jsonb_build_object(
    'check_days', c_check_days,
    'total_trees', (select count(*) from dash_trees),
    'checked_recently', (select count(*) from dash_trees
      where last_checked_at >= v_check_from),
    'ever_checked', (select count(*) from dash_trees
      where last_checked_at is not null),
    'sections', coalesce(jsonb_agg(row_to_json(x)::jsonb
      order by x.sort_order), '[]'::jsonb),
    'next_section_id', (
      select y.id from (
        select s.id, s.sort_order, max(dtr.last_checked_at) as last_checked,
               count(*) as trees
        from public.farm_sections s
        join dash_trees dtr on dtr.section_id = s.id
        group by s.id, s.sort_order
      ) y
      where not exists (
        select 1 from public.inspection_sessions ses
        where ses.section_id = y.id
          and ses.status in ('not_started', 'in_progress', 'paused')
          and ses.created_at >= v_now - make_interval(days => c_stale_days)
      )
      order by y.last_checked nulls first, y.trees desc, y.sort_order
      limit 1
    )
  )
  into v_coverage
  from (
    select s.id as section_id,
           s.code,
           s.name,
           s.sort_order,
           count(dtr.id) as trees,
           count(dtr.id) filter (where dtr.last_checked_at >= v_check_from)
             as checked_recently,
           count(dtr.id) filter (where dtr.last_checked_at is not null)
             as ever_checked,
           max(dtr.last_checked_at) as last_checked_at,
           (select max(ses.submitted_at) from public.inspection_sessions ses
             where ses.section_id = s.id and ses.status = 'submitted')
             as last_full_inspection_at,
           (select count(distinct di.tree_id) from dash_issues di
             where di.section_id = s.id
               and di.status in ('open', 'in_review')) as trees_with_issues,
           (select count(*) from dash_issues di
             where di.section_id = s.id
               and di.status in ('open', 'in_review')) as open_issues
    from public.farm_sections s
    join dash_trees dtr on dtr.section_id = s.id
    group by s.id, s.code, s.name, s.sort_order
  ) x;

  -- ---------------------------------------------------------------
  -- Open issues by severity and type
  -- ---------------------------------------------------------------
  select jsonb_build_object(
    'open_total', count(*),
    'trees_with_issues', count(distinct tree_id),
    'in_review', count(*) filter (where status = 'in_review'),
    'by_severity', jsonb_build_object(
      'urgent', count(*) filter (where severity = 'urgent'),
      'high', count(*) filter (where severity = 'high'),
      'medium', count(*) filter (where severity = 'medium'),
      'low', count(*) filter (where severity = 'low')
    ),
    'by_type', coalesce((
      select jsonb_object_agg(t.issue_type, t.n)
      from (
        select issue_type, count(*) as n
        from dash_issues
        where status in ('open', 'in_review')
        group by issue_type
      ) t
    ), '{}'::jsonb)
  )
  into v_issues
  from dash_issues
  where status in ('open', 'in_review');

  -- ---------------------------------------------------------------
  -- Where to focus: zones ranked by the priority score
  -- ---------------------------------------------------------------
  select coalesce(jsonb_agg(row_to_json(z)::jsonb
    order by z.score desc, z.open_issues desc, z.zone_code), '[]'::jsonb)
  into v_focus
  from (
    select q.*,
           c_urgent * q.urgent + c_high * q.high + c_medium * q.medium
             + c_low * q.low
             + c_old_issue * q.old_issues
             + case when q.line_problem then c_line_problem else 0 end
             + case when q.last_checked_at is null
                      or q.last_checked_at < v_check_from
                    then c_unchecked else 0 end as score
    from (
      select zn.id as zone_id,
             zn.code as zone_code,
             s.id as section_id,
             s.code as section_code,
             (select count(*) from dash_trees dtr where dtr.zone_id = zn.id)
               as trees,
             count(*) as open_issues,
             count(distinct di.tree_id) as trees_with_issues,
             count(distinct di.tree_id)
               filter (where private.is_water_issue(di.issue_type))
               as water_trees,
             count(*) filter (where di.severity = 'urgent') as urgent,
             count(*) filter (where di.severity = 'high') as high,
             count(*) filter (where di.severity = 'medium') as medium,
             count(*) filter (where di.severity = 'low') as low,
             count(*) filter (where di.reported_at
               < v_now - make_interval(days => c_check_days)) as old_issues,
             (select max(dtr.last_checked_at) from dash_trees dtr
               where dtr.zone_id = zn.id) as last_checked_at,
             mode() within group (order by di.issue_type) as main_type,
             coalesce(jsonb_agg(di.id) filter (where di.status = 'open'
               and not di.claimed), '[]'::jsonb) as assignable_issue_ids,
             count(distinct di.tree_id) filter
               (where private.is_water_issue(di.issue_type)) >= 2
             and count(distinct di.tree_id) filter
               (where private.is_water_issue(di.issue_type)) * 5
               >= greatest((select count(*) from dash_trees dtr
                             where dtr.zone_id = zn.id), 1) as line_problem
      from dash_issues di
      join public.irrigation_zones zn on zn.id = di.zone_id
      join public.farm_sections s on s.id = zn.section_id
      where di.status in ('open', 'in_review')
      group by zn.id, zn.code, s.id, s.code
    ) q
    order by score desc, q.open_issues desc, q.zone_code
    limit 8
  ) z;

  -- ---------------------------------------------------------------
  -- The period: found vs fixed, on time, weekly series
  -- ---------------------------------------------------------------
  select jsonb_build_object(
    'days', v_period,
    'found', (select count(*) from dash_issues where reported_at >= v_from),
    'fixed', (select count(*) from dash_issues where resolved_at >= v_from),
    'dismissed', (select count(*) from dash_issues
      where dismissed_at >= v_from),
    'found_before', (select count(*) from dash_issues
      where reported_at >= v_prev_from and reported_at < v_from),
    'fixed_before', (select count(*) from dash_issues
      where resolved_at >= v_prev_from and resolved_at < v_from),
    'avg_days_to_fix', (select round(avg(extract(epoch from
        resolved_at - reported_at) / 86400)::numeric, 1)
      from dash_issues where resolved_at >= v_from),
    'tasks_done', (select count(*) from dash_tasks
      where completed_at >= v_from),
    'tasks_done_on_time', (select count(*) from dash_tasks
      where completed_at >= v_from and day is not null
        and (completed_at at time zone v_tz)::date <= day),
    'tasks_done_with_date', (select count(*) from dash_tasks
      where completed_at >= v_from and day is not null),
    'tasks_returned', (select count(*) from public.engineer_reviews er
      join dash_tasks dt on dt.id = er.task_id
      where er.decision = 'returned_for_correction'
        and er.reviewed_at >= v_from),
    'tasks_reviewed', (select count(*) from public.engineer_reviews er
      join dash_tasks dt on dt.id = er.task_id
      where er.reviewed_at >= v_from),
    'weeks', (
      select jsonb_agg(jsonb_build_object(
        'ends_on', (w.week_end at time zone v_tz)::date,
        'open', (select count(*) from dash_issues di
          where di.reported_at <= w.week_end
            and (di.resolved_at is null or di.resolved_at > w.week_end)
            and (di.dismissed_at is null or di.dismissed_at > w.week_end)),
        'found', (select count(*) from dash_issues di
          where di.reported_at > w.week_end - interval '7 days'
            and di.reported_at <= w.week_end),
        'fixed', (select count(*) from dash_issues di
          where di.resolved_at > w.week_end - interval '7 days'
            and di.resolved_at <= w.week_end)
      ) order by w.week_end)
      from (
        select v_now - make_interval(days => 7 * k) as week_end
        from generate_series(0, 3) as k
      ) w
    )
  ) into v_period_json;

  -- ---------------------------------------------------------------
  -- Coming up: scheduled runs for the next 7 days
  -- ---------------------------------------------------------------
  select coalesce(jsonb_agg(jsonb_build_object(
    'operation_plan_id', c.operation_plan_id,
    'title', c.title,
    'operation_type', c.operation_type,
    'operation_date', c.operation_date,
    'targets', c.targets,
    'farm_wide', c.farm_wide,
    'generated', c.generated,
    'assignee_count', coalesce(cardinality(op.default_assignee_profile_ids), 0),
    'inventory_item_id', op.inventory_item_id,
    'stock_short', exists (
      select 1 from public.check_operation_plan_inventory(op.id, 7) chk
      where chk.operation_date = c.operation_date and not chk.sufficient
    )
  ) order by c.operation_date, c.title), '[]'::jsonb)
  into v_coming
  from (
    select cal.operation_plan_id, cal.title, cal.operation_type,
           cal.operation_date,
           count(*) as targets,
           bool_or((cal.target ->> 'is_farm_wide')::boolean) as farm_wide,
           count(cal.generated_task_id) as generated
    from public.get_operation_plan_calendar(
      p_farm_id, v_today, v_today + 6) cal
    where cal.status = 'active'
      and (
        p_section_id is null
        or (cal.target ->> 'is_farm_wide')::boolean
        or (cal.target ->> 'section_id')::uuid = p_section_id
        or exists (select 1 from public.irrigation_zones z
          where z.id = (cal.target ->> 'irrigation_zone_id')::uuid
            and z.section_id = p_section_id)
        or exists (select 1 from public.trees tr
          where tr.id = (cal.target ->> 'tree_id')::uuid
            and tr.section_id = p_section_id)
      )
    group by cal.operation_plan_id, cal.title, cal.operation_type,
             cal.operation_date
  ) c
  join public.operation_plans op on op.id = c.operation_plan_id;

  return jsonb_build_object(
    'generated_at', v_now,
    'section_id', p_section_id,
    'attention', v_attention,
    'today', v_today_json,
    'coverage', v_coverage,
    'issues', v_issues,
    'focus', v_focus,
    'period', v_period_json,
    'coming', v_coming
  );
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_tree_offshoots(p_farm_id uuid)
 RETURNS TABLE(tree_id uuid, offshoot_count integer, counted_at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null
     or not private.can_read_as_owner(p_farm_id) then
    raise exception 'Only the owner sees offshoots.' using errcode = '42501';
  end if;

  return query
  select distinct on (c.tree_id) c.tree_id, c.offshoot_count, c.counted_at
  from public.tree_offshoot_counts c
  join public.trees t on t.id = c.tree_id and t.is_active
  where c.farm_id = p_farm_id
  order by c.tree_id, c.counted_at desc;
end;
$function$;

CREATE OR REPLACE FUNCTION public.get_operation_plan_calendar(p_farm_id uuid, p_start_date date, p_end_date date)
 RETURNS TABLE(operation_plan_id uuid, operation_plan_target_id uuid, operation_date date, generated_task_id uuid, generated_task_status task_status, operation_type operation_plan_type, title text, status operation_plan_status, schedule_type operation_schedule_type, target jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select
    op.id as operation_plan_id,
    opt.id as operation_plan_target_id,
    calendar.operation_date::date,
    opr.generated_task_id,
    t.status as generated_task_status,
    op.operation_type,
    op.title,
    op.status,
    op.schedule_type,
    jsonb_build_object(
      'section_id',
      opt.section_id,
      'irrigation_zone_id',
      opt.irrigation_zone_id,
      'tree_id',
      opt.tree_id,
      'is_farm_wide',
      opt.section_id is null
        and opt.irrigation_zone_id is null
        and opt.tree_id is null
    ) as target
  from public.operation_plans op
  join public.operation_plan_targets opt
    on opt.operation_plan_id = op.id
   and opt.is_active = true
  cross join lateral generate_series(
    p_start_date,
    p_end_date,
    interval '1 day'
  ) as calendar(operation_date)
  left join public.operation_plan_runs opr
    on opr.operation_plan_id = op.id
   and opr.operation_plan_target_id = opt.id
   and opr.operation_date = calendar.operation_date::date
  left join public.tasks t
    on t.id = opr.generated_task_id
  where op.farm_id = p_farm_id
    and private.can_read_as_manager(op.farm_id)
    and op.status <> 'archived'
    and p_end_date >= p_start_date
    and private.plan_runs_on(op.schedule_type, op.starts_on, op.ends_on, op.days_of_week, op.repeat_every, calendar.operation_date::date);
$function$;

CREATE OR REPLACE FUNCTION public.list_manager_tree_issues(p_farm_id uuid)
 RETURNS TABLE(tree_issue_id uuid, farm_id uuid, tree_id uuid, tree_code text, section_id uuid, section_code text, issue_type tree_issue_type, severity issue_severity, status tree_issue_status, reported_at timestamp with time zone, resolved_at timestamp with time zone, active_issue_count integer, is_claimed boolean, assigned_profile_id uuid, assigned_name text, issue_source text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.can_read_as_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can view the manager issue register'
      using errcode = '42501';
  end if;

  return query
  select
    ti.id,
    ti.farm_id,
    ti.tree_id,
    tr.tree_code,
    tr.section_id,
    fs.code,
    ti.issue_type,
    ti.severity,
    ti.status,
    ti.reported_at,
    ti.resolved_at,
    (
      select count(*)::integer
      from public.tree_issues active_issue
      where active_issue.farm_id = ti.farm_id
        and active_issue.tree_id = ti.tree_id
        and active_issue.status in ('open', 'in_review')
    ),
    coalesce(latest_claim.is_active, false),
    latest_claim.claimed_by_profile_id,
    assignee.full_name,
    case when exists (
      select 1
      from public.tree_issue_events event
      where event.tree_issue_id = ti.id
        and event.event_type = 'detected'
        and event.inspection_session_id is not null
    ) then 'inspection' else 'quick_report' end
  from public.tree_issues ti
  join public.trees tr on tr.id = ti.tree_id
  join public.farm_sections fs on fs.id = tr.section_id
  left join lateral (
    select c.claimed_by_profile_id, c.is_active
    from public.tree_issue_claims c
    where c.tree_issue_id = ti.id
    order by c.is_active desc, c.claimed_at desc, c.id
    limit 1
  ) latest_claim on true
  left join public.profiles assignee
    on assignee.id = latest_claim.claimed_by_profile_id
  where ti.farm_id = p_farm_id
  order by
    case when ti.status in ('open', 'in_review') then 0 else 1 end,
    case ti.severity
      when 'urgent' then 1
      when 'high' then 2
      when 'medium' then 3
      else 4
    end,
    ti.reported_at desc;
end;
$function$;

CREATE OR REPLACE FUNCTION public.list_tree_issue_summaries(p_farm_id uuid, p_issue_type tree_issue_type DEFAULT NULL::tree_issue_type, p_severity issue_severity DEFAULT NULL::issue_severity, p_only_unclaimed boolean DEFAULT false)
 RETURNS TABLE(tree_issue_id uuid, farm_id uuid, tree_id uuid, tree_code text, section_id uuid, section_code text, issue_type tree_issue_type, severity issue_severity, status tree_issue_status, reported_at timestamp with time zone, active_issue_count integer, is_claimed boolean, claimed_by_current_user boolean, can_view_details boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not (private.is_operational_farm_member(p_farm_id)
      or private.can_read_as_manager(p_farm_id)) then
    raise exception 'Operational farm membership is required'
      using errcode = '42501';
  end if;

  return query
  select
    ti.id,
    ti.farm_id,
    ti.tree_id,
    tr.tree_code,
    tr.section_id,
    fs.code,
    ti.issue_type,
    ti.severity,
    ti.status,
    ti.reported_at,
    (
      select count(*)::integer
      from public.tree_issues active_issue
      where active_issue.farm_id = ti.farm_id
        and active_issue.tree_id = ti.tree_id
        and active_issue.status in ('open', 'in_review')
    ),
    (c.id is not null),
    (c.claimed_by_profile_id = auth.uid()),
    private.can_view_tree_issue(ti.id)
  from public.tree_issues ti
  join public.trees tr on tr.id = ti.tree_id
  join public.farm_sections fs on fs.id = tr.section_id
  left join public.tree_issue_claims c
    on c.tree_issue_id = ti.id
   and c.is_active = true
  where ti.farm_id = p_farm_id
    and ti.status in ('open', 'in_review')
    and (p_issue_type is null or ti.issue_type = p_issue_type)
    and (p_severity is null or ti.severity = p_severity)
    and (not p_only_unclaimed or c.id is null)
  order by
    case ti.severity
      when 'urgent' then 1
      when 'high' then 2
      when 'medium' then 3
      else 4
    end,
    ti.reported_at;
end;
$function$;

CREATE OR REPLACE FUNCTION public.check_operation_plan_inventory(p_operation_plan_id uuid, p_horizon_days integer DEFAULT 30)
 RETURNS TABLE(operation_date date, required_total numeric, available numeric, sufficient boolean, applications_covered integer)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_plan record;
  v_available numeric;
  v_per_occurrence numeric;
  v_from date;
  v_to date;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select op.*, f.timezone into v_plan
  from public.operation_plans op
  join public.farms f on f.id = op.farm_id
  where op.id = p_operation_plan_id;

  if not found then
    raise exception 'Operation plan not found'
      using errcode = 'P0002';
  end if;

  if not private.can_read_as_manager(v_plan.farm_id) then
    raise exception 'Only the owner or agricultural engineer can view plan inventory'
      using errcode = '42501';
  end if;

  if v_plan.inventory_item_id is null then
    return;
  end if;

  select quantity into v_available
  from public.inventory_items
  where id = v_plan.inventory_item_id;

  -- Pieces are used whole, as each generated task rounds its amount up:
  -- one task per target rounds each target, a combined task rounds the sum.
  select coalesce(
    case
      when v_plan.rate_unit::text <> 'piece' then sum(q.amount)
      when v_plan.task_grouping = 'combined' then ceil(sum(q.amount))
      else sum(ceil(q.amount))
    end,
    0
  ) into v_per_occurrence
  from (
    select private.operation_target_required_quantity(v_plan.id, opt.id)
      as amount
    from public.operation_plan_targets opt
    where opt.operation_plan_id = v_plan.id
      and opt.is_active = true
  ) as q;

  v_from := greatest(
    v_plan.starts_on,
    (now() at time zone coalesce(v_plan.timezone, 'Africa/Cairo'))::date
  );
  v_to := least(
    coalesce(v_plan.ends_on, v_from + greatest(p_horizon_days, 1)),
    v_from + greatest(p_horizon_days, 1)
  );

  return query
  select
    d::date,
    v_per_occurrence,
    coalesce(v_available, 0),
    coalesce(v_available, 0) >= v_per_occurrence,
    case
      when v_per_occurrence > 0
        then floor(coalesce(v_available, 0) / v_per_occurrence)::integer
      else null
    end
  from generate_series(v_from, v_to, interval '1 day') as d
  where private.plan_runs_on(
    v_plan.schedule_type, v_plan.starts_on, v_plan.ends_on,
    v_plan.days_of_week, v_plan.repeat_every, d::date
  )
  order by d;
end;
$function$;

-- Alerts: the observer gets the owner's alerts (owner decision). Every
-- caller of farm_manager_ids sends notifications and nothing else.
CREATE OR REPLACE FUNCTION private.farm_manager_ids(p_farm_id uuid)
 RETURNS uuid[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select coalesce(array_agg(distinct fm.profile_id), '{}')
  from public.farm_memberships fm
  join public.profiles p on p.id = fm.profile_id
  where fm.farm_id = p_farm_id
    and fm.is_active
    and p.is_active
    and fm.role::text in ('owner', 'agricultural_engineer', 'observer_owner');
$function$;

-- Table rules.
alter policy farm_memberships_select_own_or_management on public.farm_memberships
  using (
    (profile_id = (select auth.uid()))
    or (select private.can_read_as_manager(farm_memberships.farm_id))
  );

alter policy "inventory categories readable by operational members"
  on public.inventory_categories
  using (
    (select private.is_operational_farm_member(inventory_categories.farm_id))
    or (select private.can_read_as_manager(inventory_categories.farm_id))
  );

alter policy "inventory items readable by operational members"
  on public.inventory_items
  using (
    (select private.is_operational_farm_member(inventory_items.farm_id))
    or (select private.can_read_as_manager(inventory_items.farm_id))
  );

alter policy "inventory transactions readable by managers"
  on public.inventory_transactions
  using ((select private.can_read_as_manager(inventory_transactions.farm_id)));

alter policy operation_plans_select_managers on public.operation_plans
  using (private.can_read_as_manager(farm_id));

alter policy tree_offshoot_counts_select_owner on public.tree_offshoot_counts
  using (private.can_read_as_owner(farm_id));

alter policy tree_qr_codes_select_owner_or_engineer on public.tree_qr_codes
  using (
    (select private.has_tree_role(
      tree_qr_codes.tree_id,
      array['owner', 'agricultural_engineer', 'observer_owner']::public.farm_role[]
    ))
  );
