-- ============================================================
-- Al-Wahat Farm
-- Schedules: repeat every N days/weeks, longer schedules, all workers
-- (SCHEDULES_PLAN.md, S1; owner answers 2026-10-15)
--
-- 1. operation_plans.repeat_every (1-12): daily = every N days, weekly =
--    every N weeks on the chosen days. The "on" week is the week of the
--    first run on or after the start date. One shared rule,
--    private.plan_runs_on, now decides every run date (generation, the
--    stock check and the calendar each repeated the old matching).
-- 2. Date rules: the one-month cap becomes one year (typo guard); the
--    end date stays required.
-- 3. create/update_operation_plan take p_repeat_every.
-- 4. A schedule with no default workers assigns its tasks to every active
--    worker at generation time (a farm with no workers still gets drafts).
-- 5. The hourly job completes active schedules whose end date has passed
--    and skips farms with no active schedule (no more empty log rows).
-- ============================================================

alter table public.operation_plans
  add column repeat_every smallint not null default 1
    constraint operation_plans_repeat_every_check
      check (
        repeat_every between 1 and 12
        and (schedule_type <> 'once' or repeat_every = 1)
      );

comment on column public.operation_plans.repeat_every is
  'daily: every N days from the start date. weekly: every N weeks on '
  'days_of_week, counting from the week of the first run. once: 1.';

-- ------------------------------------------------------------
-- The one run-date rule
-- ------------------------------------------------------------

create or replace function private.plan_runs_on(
  p_schedule_type public.operation_schedule_type,
  p_starts_on date,
  p_ends_on date,
  p_days_of_week smallint[],
  p_repeat_every smallint,
  p_date date
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    p_date >= p_starts_on
    and (p_ends_on is null or p_date <= p_ends_on)
    and case p_schedule_type
      when 'once' then p_date = p_starts_on
      when 'daily' then
        (p_date - p_starts_on) % greatest(coalesce(p_repeat_every, 1), 1) = 0
      when 'weekly' then
        extract(isodow from p_date)::smallint = any (p_days_of_week)
        and (
          (
            -- Monday of p_date's week minus Monday of the first run's week.
            (p_date - (extract(isodow from p_date)::integer - 1))
            - (
              first_run.day
              - (extract(isodow from first_run.day)::integer - 1)
            )
          ) / 7
        ) % greatest(coalesce(p_repeat_every, 1), 1) = 0
      else false
    end
  from (
    select p_starts_on + coalesce(min(
      ((day::integer - extract(isodow from p_starts_on)::integer) + 7) % 7
    ), 0) as day
    from unnest(coalesce(p_days_of_week, '{}'::smallint[])) as days(day)
  ) as first_run;
$$;

revoke all on function private.plan_runs_on(
  public.operation_schedule_type, date, date, smallint[], smallint, date
) from public, anon;

grant execute on function private.plan_runs_on(
  public.operation_schedule_type, date, date, smallint[], smallint, date
) to authenticated, service_role;

-- Date rules: one year instead of one month.
CREATE OR REPLACE FUNCTION private.assert_plan_schedule_dates(p_starts_on date, p_ends_on date, p_require_future boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if p_ends_on is null then
    raise exception 'Schedules need an end date'
      using errcode = '23514';
  end if;

  if p_require_future and p_starts_on < current_date then
    raise exception 'The start date cannot be in the past'
      using errcode = '23514';
  end if;

  if p_ends_on < p_starts_on then
    raise exception 'The end date cannot be before the start date'
      using errcode = '23514';
  end if;

  if p_ends_on > p_starts_on + interval '1 year' then
    raise exception 'The end date cannot be more than one year after the start date'
      using errcode = '23514';
  end if;
end;
$function$
;

-- create_operation_plan: p_repeat_every.
drop function public.create_operation_plan(uuid, operation_plan_type, text, operation_schedule_type, date, text, operation_plan_status, date, time without time zone, integer, smallint[], jsonb, jsonb, uuid, fertilizer_application_method, numeric, application_rate_basis, inventory_unit, uuid[], text);

CREATE OR REPLACE FUNCTION public.create_operation_plan(p_farm_id uuid, p_operation_type operation_plan_type, p_title text, p_schedule_type operation_schedule_type, p_starts_on date, p_description text DEFAULT NULL::text, p_status operation_plan_status DEFAULT 'draft'::operation_plan_status, p_ends_on date DEFAULT NULL::date, p_scheduled_start_time time without time zone DEFAULT NULL::time without time zone, p_planned_duration_minutes integer DEFAULT NULL::integer, p_days_of_week smallint[] DEFAULT NULL::smallint[], p_instructions jsonb DEFAULT '{}'::jsonb, p_targets jsonb DEFAULT '[{}]'::jsonb, p_inventory_item_id uuid DEFAULT NULL::uuid, p_application_method fertilizer_application_method DEFAULT NULL::fertilizer_application_method, p_application_rate numeric DEFAULT NULL::numeric, p_rate_basis application_rate_basis DEFAULT NULL::application_rate_basis, p_rate_unit inventory_unit DEFAULT NULL::inventory_unit, p_default_assignee_profile_ids uuid[] DEFAULT '{}'::uuid[], p_task_grouping text DEFAULT 'per_target'::text, p_repeat_every smallint DEFAULT 1)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_plan_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.is_operational_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can create operation plans'
      using errcode = '42501';
  end if;

  perform private.assert_plan_schedule_dates(p_starts_on, p_ends_on, true);

  if coalesce(p_task_grouping, 'per_target')
    not in ('per_target', 'combined') then
    raise exception 'Unknown task grouping'
      using errcode = '23514';
  end if;

  if coalesce(p_repeat_every, 1) not between 1 and 12 then
    raise exception 'A schedule repeats every 1 to 12 days or weeks'
      using errcode = '23514';
  end if;

  perform private.assert_plan_product(
    p_farm_id, p_operation_type, p_inventory_item_id,
    p_application_rate, p_rate_basis, p_rate_unit
  );

  if p_operation_type <> 'irrigation'
    and p_inventory_item_id is null
    and (p_application_rate is not null
      or p_rate_basis is not null
      or p_rate_unit is not null) then
    raise exception 'An application rate needs a product from the inventory'
      using errcode = '23514';
  end if;

  if coalesce(cardinality(p_default_assignee_profile_ids), 0) > 0 then
    perform private.assert_assignable_profiles(
      p_farm_id, p_default_assignee_profile_ids
    );
  end if;

  insert into public.operation_plans (
    farm_id, operation_type, title, description, status, schedule_type,
    starts_on, ends_on, scheduled_start_time, planned_duration_minutes,
    days_of_week, instructions, created_by_profile_id,
    inventory_item_id, application_method, application_rate,
    rate_basis, rate_unit, default_assignee_profile_ids, task_grouping,
    repeat_every
  )
  values (
    p_farm_id, p_operation_type, trim(p_title), p_description,
    coalesce(p_status, 'draft'::public.operation_plan_status),
    p_schedule_type, p_starts_on, p_ends_on, p_scheduled_start_time,
    p_planned_duration_minutes,
    case when p_schedule_type = 'weekly' then p_days_of_week else null end,
    coalesce(p_instructions, '{}'::jsonb),
    v_actor_id,
    p_inventory_item_id, p_application_method, p_application_rate,
    p_rate_basis, p_rate_unit,
    coalesce(p_default_assignee_profile_ids, '{}'),
    coalesce(p_task_grouping, 'per_target'),
    case when p_schedule_type = 'once' then 1
      else coalesce(p_repeat_every, 1) end
  )
  returning id into v_plan_id;

  perform private.replace_operation_plan_targets(v_plan_id, p_targets);

  if coalesce(p_task_grouping, 'per_target') = 'combined' then
    perform private.assert_combined_plan_targets(v_plan_id);
  end if;

  return v_plan_id;
end;
$function$
;

-- update_operation_plan: p_repeat_every.
drop function public.update_operation_plan(uuid, text, text, operation_plan_status, operation_schedule_type, date, date, time without time zone, integer, smallint[], jsonb, boolean, jsonb, boolean, boolean, boolean, boolean, boolean, uuid, fertilizer_application_method, numeric, application_rate_basis, inventory_unit, boolean, uuid[], text);

CREATE OR REPLACE FUNCTION public.update_operation_plan(p_operation_plan_id uuid, p_title text DEFAULT NULL::text, p_description text DEFAULT NULL::text, p_status operation_plan_status DEFAULT NULL::operation_plan_status, p_schedule_type operation_schedule_type DEFAULT NULL::operation_schedule_type, p_starts_on date DEFAULT NULL::date, p_ends_on date DEFAULT NULL::date, p_scheduled_start_time time without time zone DEFAULT NULL::time without time zone, p_planned_duration_minutes integer DEFAULT NULL::integer, p_days_of_week smallint[] DEFAULT NULL::smallint[], p_instructions jsonb DEFAULT NULL::jsonb, p_replace_targets boolean DEFAULT false, p_targets jsonb DEFAULT NULL::jsonb, p_clear_description boolean DEFAULT false, p_clear_ends_on boolean DEFAULT false, p_clear_scheduled_start_time boolean DEFAULT false, p_clear_planned_duration_minutes boolean DEFAULT false, p_clear_days_of_week boolean DEFAULT false, p_inventory_item_id uuid DEFAULT NULL::uuid, p_application_method fertilizer_application_method DEFAULT NULL::fertilizer_application_method, p_application_rate numeric DEFAULT NULL::numeric, p_rate_basis application_rate_basis DEFAULT NULL::application_rate_basis, p_rate_unit inventory_unit DEFAULT NULL::inventory_unit, p_clear_product boolean DEFAULT false, p_default_assignee_profile_ids uuid[] DEFAULT NULL::uuid[], p_task_grouping text DEFAULT NULL::text, p_repeat_every smallint DEFAULT NULL::smallint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_plan record;
  v_schedule public.operation_schedule_type;
  v_days smallint[];
  v_item uuid;
  v_rate numeric;
  v_basis public.application_rate_basis;
  v_unit public.inventory_unit;
  v_method public.fertilizer_application_method;
  v_assignees uuid[];
  v_grouping text;
  v_repeat smallint;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select * into v_plan
  from public.operation_plans
  where id = p_operation_plan_id
  for update;

  if not found then
    raise exception 'Operation plan not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_plan.farm_id) then
    raise exception 'Only the owner or agricultural engineer can update operation plans'
      using errcode = '42501';
  end if;

  if p_clear_ends_on then
    raise exception 'Schedules need an end date'
      using errcode = '23514';
  end if;

  -- Date rules apply only when a date is actually being changed, so
  -- legacy plans (from before the rules) can still be paused/archived.
  if p_starts_on is not null or p_ends_on is not null then
    perform private.assert_plan_schedule_dates(
      coalesce(p_starts_on, v_plan.starts_on),
      coalesce(p_ends_on, v_plan.ends_on),
      p_starts_on is not null
    );
  end if;

  v_grouping := coalesce(p_task_grouping, v_plan.task_grouping);
  if v_grouping not in ('per_target', 'combined') then
    raise exception 'Unknown task grouping'
      using errcode = '23514';
  end if;

  v_schedule := coalesce(p_schedule_type, v_plan.schedule_type);
  v_days := case
    when p_clear_days_of_week then null
    when p_days_of_week is not null then p_days_of_week
    else v_plan.days_of_week
  end;

  if v_schedule = 'weekly' then
    if v_days is null
      or cardinality(v_days) = 0
      or not (v_days <@ array[1, 2, 3, 4, 5, 6, 7]::smallint[]) then
      raise exception 'Weekly plans need valid days of the week'
        using errcode = '23514';
    end if;
  else
    v_days := null;
  end if;

  v_repeat := case
    when v_schedule = 'once' then 1
    else coalesce(p_repeat_every, v_plan.repeat_every, 1)
  end;
  if v_repeat not between 1 and 12 then
    raise exception 'A schedule repeats every 1 to 12 days or weeks'
      using errcode = '23514';
  end if;

  if p_clear_product then
    v_item := null;
    v_rate := null;
    v_basis := null;
    v_unit := null;
    v_method := null;
  else
    v_item := coalesce(p_inventory_item_id, v_plan.inventory_item_id);
    v_rate := coalesce(p_application_rate, v_plan.application_rate);
    v_basis := coalesce(p_rate_basis, v_plan.rate_basis);
    v_unit := coalesce(p_rate_unit, v_plan.rate_unit);
    v_method := coalesce(p_application_method, v_plan.application_method);
  end if;

  perform private.assert_plan_product(
    v_plan.farm_id, v_plan.operation_type, v_item, v_rate, v_basis, v_unit
  );

  if v_item is null and (v_rate is not null or v_basis is not null
    or v_unit is not null) then
    raise exception 'An application rate needs a product from the inventory'
      using errcode = '23514';
  end if;

  v_assignees := coalesce(
    p_default_assignee_profile_ids, v_plan.default_assignee_profile_ids
  );
  if p_default_assignee_profile_ids is not null
    and cardinality(p_default_assignee_profile_ids) > 0 then
    perform private.assert_assignable_profiles(
      v_plan.farm_id, p_default_assignee_profile_ids
    );
  end if;

  update public.operation_plans
  set
    title = coalesce(nullif(trim(coalesce(p_title, '')), ''), title),
    description = case
      when p_clear_description then null
      else coalesce(p_description, description)
    end,
    status = coalesce(p_status, status),
    schedule_type = v_schedule,
    starts_on = coalesce(p_starts_on, starts_on),
    ends_on = coalesce(p_ends_on, ends_on),
    scheduled_start_time = case
      when p_clear_scheduled_start_time then null
      else coalesce(p_scheduled_start_time, scheduled_start_time)
    end,
    planned_duration_minutes = case
      when p_clear_planned_duration_minutes then null
      else coalesce(p_planned_duration_minutes, planned_duration_minutes)
    end,
    days_of_week = v_days,
    instructions = coalesce(p_instructions, instructions),
    inventory_item_id = v_item,
    application_method = v_method,
    application_rate = v_rate,
    rate_basis = v_basis,
    rate_unit = v_unit,
    default_assignee_profile_ids = v_assignees,
    task_grouping = v_grouping,
    repeat_every = v_repeat
  where id = p_operation_plan_id;

  if p_replace_targets then
    perform private.replace_operation_plan_targets(
      p_operation_plan_id, coalesce(p_targets, '[{}]'::jsonb)
    );
  end if;

  if v_grouping = 'combined'
    and (p_task_grouping is not null or p_replace_targets) then
    perform private.assert_combined_plan_targets(p_operation_plan_id);
  end if;
end;
$function$
;

-- Generation: the shared run-date rule.
CREATE OR REPLACE FUNCTION public.generate_operation_tasks_for_date(p_farm_id uuid, p_operation_date date)
 RETURNS TABLE(operation_plan_run_id uuid, generated_task_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_plan record;
  v_target_ids uuid[];
  v_combinable boolean;
begin
  if v_actor_id is not null
    and not private.is_operational_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can generate operation tasks'
      using errcode = '42501';
  end if;

  for v_plan in
    select op.*
    from public.operation_plans op
    where op.farm_id = p_farm_id
      and op.status = 'active'
      and private.plan_runs_on(op.schedule_type, op.starts_on, op.ends_on, op.days_of_week, op.repeat_every, p_operation_date)
  loop
    select coalesce(array_agg(opt.id order by opt.created_at, opt.id), '{}')
    into v_target_ids
    from public.operation_plan_targets opt
    where opt.operation_plan_id = v_plan.id
      and opt.is_active = true;

    if cardinality(v_target_ids) = 0 then
      continue;
    end if;

    -- Combined grouping needs concrete same-kind targets; anything else
    -- (legacy data) falls back to per-target generation instead of
    -- failing the whole pass.
    v_combinable := v_plan.task_grouping = 'combined'
      and not exists (
        select 1
        from public.operation_plan_targets opt
        where opt.operation_plan_id = v_plan.id
          and opt.is_active = true
          and num_nonnulls(
            opt.section_id, opt.irrigation_zone_id, opt.tree_id
          ) <> 1
      )
      and (
        select count(distinct case
          when opt.section_id is not null then 'section'
          when opt.irrigation_zone_id is not null then 'zone'
          else 'tree'
        end)
        from public.operation_plan_targets opt
        where opt.operation_plan_id = v_plan.id
          and opt.is_active = true
      ) = 1;

    if v_combinable then
      return query
      select g.operation_plan_run_id, g.generated_task_id
      from private.generate_plan_run_group(
        v_plan.id, v_target_ids, p_operation_date
      ) g;
    else
      return query
      select g.operation_plan_run_id, g.generated_task_id
      from unnest(v_target_ids) as t(id),
        lateral private.generate_plan_run_group(
          v_plan.id, array[t.id], p_operation_date
        ) g;
    end if;
  end loop;
end;
$function$
;

-- Stock check: the shared run-date rule.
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

  if not private.is_operational_manager(v_plan.farm_id) then
    raise exception 'Only the owner or agricultural engineer can view plan inventory'
      using errcode = '42501';
  end if;

  if v_plan.inventory_item_id is null then
    return;
  end if;

  select quantity into v_available
  from public.inventory_items
  where id = v_plan.inventory_item_id;

  select coalesce(sum(
    private.operation_target_required_quantity(v_plan.id, opt.id)
  ), 0) into v_per_occurrence
  from public.operation_plan_targets opt
  where opt.operation_plan_id = v_plan.id
    and opt.is_active = true;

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
$function$
;

-- Calendar: the shared run-date rule.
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
    and private.is_operational_manager(op.farm_id)
    and op.status <> 'archived'
    and p_end_date >= p_start_date
    and private.plan_runs_on(op.schedule_type, op.starts_on, op.ends_on, op.days_of_week, op.repeat_every, calendar.operation_date::date);
$function$
;

-- Default workers, or all workers.
CREATE OR REPLACE FUNCTION private.generate_plan_run_group(p_operation_plan_id uuid, p_target_ids uuid[], p_operation_date date)
 RETURNS TABLE(operation_plan_run_id uuid, generated_task_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_plan record;
  v_target_id uuid;
  v_run_id uuid;
  v_task_id uuid;
  v_pending_runs uuid[] := '{}';
  v_pending_targets uuid[] := '{}';
  v_first record;
  v_required numeric := 0;
  v_available numeric;
  v_priority public.task_priority;
  v_instructions jsonb;
  v_assignees uuid[];
  v_assignee uuid;
  v_status public.task_status;
begin
  select * into v_plan
  from public.operation_plans
  where id = p_operation_plan_id;

  if not found then
    return;
  end if;

  -- One run row per target keeps the (plan, target, date) dedup and the
  -- task-less blocked-run recovery identical for both grouping modes.
  foreach v_target_id in array p_target_ids loop
    v_run_id := null;

    insert into public.operation_plan_runs (
      operation_plan_id,
      operation_plan_target_id,
      operation_date
    )
    values (
      v_plan.id,
      v_target_id,
      p_operation_date
    )
    on conflict (
      operation_plan_id,
      operation_plan_target_id,
      operation_date
    )
    do update
    set generated_at = public.operation_plan_runs.generated_at
    where public.operation_plan_runs.generated_task_id is null
    returning public.operation_plan_runs.id into v_run_id;

    if v_run_id is not null then
      v_pending_runs := v_pending_runs || v_run_id;
      v_pending_targets := v_pending_targets || v_target_id;
    end if;
  end loop;

  if cardinality(v_pending_runs) = 0 then
    return;
  end if;

  select coalesce(
    sum(private.operation_target_required_quantity(v_plan.id, t.id)), 0
  ) into v_required
  from unnest(v_pending_targets) as t(id);

  -- Availability gate (owner decision 2): block the whole group, keep
  -- the runs task-less, and let a later pass create the task(s) after
  -- restock.
  if v_plan.inventory_item_id is not null and v_required > 0 then
    select quantity into v_available
    from public.inventory_items
    where id = v_plan.inventory_item_id
    for update;

    if coalesce(v_available, 0) < v_required then
      update public.operation_plan_runs
      set blocked_reason = 'insufficient_stock'
      where id = any (v_pending_runs);
      return;
    end if;
  end if;

  select opt.* into v_first
  from public.operation_plan_targets opt
  where opt.id = v_pending_targets[1];

  v_priority :=
    case v_plan.instructions ->> 'priority'
      when 'low' then 'low'::public.task_priority
      when 'high' then 'high'::public.task_priority
      when 'urgent' then 'urgent'::public.task_priority
      else 'medium'::public.task_priority
    end;

  v_instructions := v_plan.instructions || jsonb_build_object(
    'operation_plan_id', v_plan.id
  );

  if cardinality(v_pending_targets) = 1 then
    -- Backward-compatible singular keys for per-target tasks.
    v_instructions := v_instructions || jsonb_build_object(
      'operation_plan_target_id', v_pending_targets[1],
      'operation_plan_run_id', v_pending_runs[1]
    );
  else
    v_instructions := v_instructions || jsonb_build_object(
      'operation_plan_target_ids', to_jsonb(v_pending_targets),
      'operation_plan_run_ids', to_jsonb(v_pending_runs)
    );
  end if;

  if v_plan.inventory_item_id is not null and v_required > 0 then
    v_instructions := v_instructions || jsonb_build_object(
      'inventory_item_id', v_plan.inventory_item_id,
      'required_quantity', v_required,
      'required_unit', v_plan.rate_unit::text,
      'application_method', v_plan.application_method::text
    );
  end if;

  -- Default assignees, filtered to currently-active operational members
  -- so a deactivated member never fails generation.
  -- No default workers means every active worker (owner answer A3,
  -- 2026-10-15), decided now so workers who joined later are included.
  select coalesce(array_agg(distinct fm.profile_id), '{}') into v_assignees
  from public.farm_memberships fm
  where fm.farm_id = v_plan.farm_id
    and fm.is_active = true
    and case
      when coalesce(cardinality(v_plan.default_assignee_profile_ids), 0) > 0
        then fm.role in ('owner', 'agricultural_engineer', 'worker')
          and fm.profile_id = any (v_plan.default_assignee_profile_ids)
      else fm.role = 'worker'
    end;

  v_status := case
    when cardinality(v_assignees) > 0
      then 'assigned'::public.task_status
    else 'draft'::public.task_status
  end;

  insert into public.tasks (
    farm_id, section_id, irrigation_zone_id, tree_id,
    task_type, title, description, priority, status,
    scheduled_for, planned_start_time, planned_duration_minutes,
    instructions, created_by_profile_id
  )
  values (
    v_plan.farm_id, v_first.section_id, v_first.irrigation_zone_id,
    v_first.tree_id,
    v_plan.operation_type::text::public.task_type,
    v_plan.title, v_plan.description, v_priority, v_status,
    p_operation_date, v_plan.scheduled_start_time,
    v_plan.planned_duration_minutes,
    v_instructions, v_plan.created_by_profile_id
  )
  returning id into v_task_id;

  -- Every concrete target becomes a task target (the first was already
  -- mirrored by the tasks insert trigger; duplicates are skipped).
  insert into public.task_targets (
    task_id, section_id, irrigation_zone_id, tree_id
  )
  select v_task_id, opt.section_id, opt.irrigation_zone_id, opt.tree_id
  from public.operation_plan_targets opt
  where opt.id = any (v_pending_targets)
    and num_nonnulls(
      opt.section_id, opt.irrigation_zone_id, opt.tree_id
    ) = 1
  on conflict do nothing;

  update public.operation_plan_runs
  set
    generated_task_id = v_task_id,
    generated_at = now(),
    blocked_reason = null
  where id = any (v_pending_runs);

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, note, metadata
  )
  values (
    v_task_id, v_plan.created_by_profile_id, 'created', 'draft',
    'Generated from agricultural operation plan',
    jsonb_build_object(
      'operation_plan_id', v_plan.id,
      'operation_plan_target_ids', to_jsonb(v_pending_targets),
      'operation_plan_run_ids', to_jsonb(v_pending_runs),
      'operation_date', p_operation_date
    )
  );

  if cardinality(v_assignees) > 0 then
    foreach v_assignee in array v_assignees loop
      insert into public.task_assignments (
        task_id, assignee_profile_id, assigned_by_profile_id
      )
      values (v_task_id, v_assignee, v_plan.created_by_profile_id);
    end loop;

    insert into public.task_activity_log (
      task_id, actor_profile_id, action, old_status, new_status, metadata
    )
    values (
      v_task_id, v_plan.created_by_profile_id, 'assigned',
      'draft', 'assigned',
      jsonb_build_object('assignee_profile_ids', v_assignees)
    );
  end if;

  foreach v_run_id in array v_pending_runs loop
    operation_plan_run_id := v_run_id;
    generated_task_id := v_task_id;
    return next;
  end loop;
end;
$function$
;

-- Hourly job: complete expired schedules, skip idle farms.
CREATE OR REPLACE FUNCTION private.generate_due_operation_tasks()
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_farm record;
  v_operation_date date;
  v_log_id uuid;
  v_generated_task_count integer;
  v_error_message text;
  v_farm_local_date date;
begin
  for v_farm in
    select
      f.id,
      coalesce(nullif(f.timezone, ''), 'Africa/Cairo') as timezone
    from public.farms f
    order by f.id
  loop
    begin
      v_farm_local_date := (now() at time zone v_farm.timezone)::date;

      -- A schedule whose end date has passed is finished.
      update public.operation_plans
      set status = 'completed'
      where farm_id = v_farm.id
        and status = 'active'
        and ends_on < v_farm_local_date;

      -- Nothing to generate: no log rows.
      if not exists (
        select 1
        from public.operation_plans op
        where op.farm_id = v_farm.id
          and op.status = 'active'
      ) then
        continue;
      end if;

      foreach v_operation_date in array array[
        v_farm_local_date,
        v_farm_local_date + 1
      ]
      loop
        v_log_id := null;
        v_generated_task_count := 0;

        insert into public.operation_task_generation_logs (
          farm_id,
          operation_date,
          started_at,
          status
        )
        values (
          v_farm.id,
          v_operation_date,
          now(),
          'running'
        )
        returning id into v_log_id;

        begin
          select count(*)::integer
          into v_generated_task_count
          from public.generate_operation_tasks_for_date(
            v_farm.id,
            v_operation_date
          );

          update public.operation_task_generation_logs
          set
            completed_at = now(),
            generated_task_count = v_generated_task_count,
            status = 'completed'
          where id = v_log_id;
        exception
          when others then
            v_error_message := sqlerrm;

            update public.operation_task_generation_logs
            set
              completed_at = now(),
              status = 'failed',
              error_message = v_error_message
            where id = v_log_id;
        end;
      end loop;
    exception
      when others then
        insert into public.operation_task_generation_logs (
          farm_id,
          operation_date,
          started_at,
          completed_at,
          status,
          error_message
        )
        values (
          v_farm.id,
          null,
          now(),
          now(),
          'failed',
          sqlerrm
        );
    end;
  end loop;
end;
$function$
;

do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'public.create_operation_plan(uuid, operation_plan_type, text, operation_schedule_type, date, text, operation_plan_status, date, time without time zone, integer, smallint[], jsonb, jsonb, uuid, fertilizer_application_method, numeric, application_rate_basis, inventory_unit, uuid[], text, smallint)',
    'public.update_operation_plan(uuid, text, text, operation_plan_status, operation_schedule_type, date, date, time without time zone, integer, smallint[], jsonb, boolean, jsonb, boolean, boolean, boolean, boolean, boolean, uuid, fertilizer_application_method, numeric, application_rate_basis, inventory_unit, boolean, uuid[], text, smallint)'
  ] loop
    execute format('revoke all on function %s from public, anon', v_fn);
    execute format(
      'grant execute on function %s to authenticated, service_role', v_fn
    );
  end loop;
end;
$$;
