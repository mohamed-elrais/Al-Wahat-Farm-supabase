-- Whole pieces (TASK_DETAIL_PLAN.md in the app repo, owner decision
-- 2026-10-16): products counted in pieces (tablets, bags) are rounded up to a
-- whole number per generated task, so the task, the stock check and the stock
-- deducted at completion all use whole pieces (2.565 tablets -> 3).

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

  -- Pieces (tablets, bags) are used whole: round the task's amount up.
  if v_plan.rate_unit::text = 'piece' then
    v_required := ceil(v_required);
  end if;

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
