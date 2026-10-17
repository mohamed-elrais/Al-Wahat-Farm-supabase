-- Owner dashboard D4 (FARM_INSIGHTS_PLAN.md in the app repo): one fix task
-- for a group of issues, such as every open issue in an irrigation zone.
--
-- create_issue_fix_task makes an assigned task with the issues' trees as
-- targets and links each issue to it (set_task_tree_issues), so the worker
-- resolves them one by one as with a single-issue task. The task type
-- follows the issues when they agree (all weeds -> weed control), otherwise
-- "general"; the priority is the worst severity.

create or replace function public.create_issue_fix_task(
  p_tree_issue_ids uuid[],
  p_assignee_profile_id uuid,
  p_title text,
  p_scheduled_for date default null,
  p_requires_engineer_review boolean default false,
  p_op_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_farm_count integer;
  v_task_id uuid;
  v_types public.task_type[];
  v_task_type public.task_type;
  v_priority public.task_priority;
  v_first_tree uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if p_op_id is not null then
    select id into v_task_id
    from public.tasks
    where client_operation_id = p_op_id;
    if found then
      return v_task_id;
    end if;
  end if;

  if p_tree_issue_ids is null or cardinality(p_tree_issue_ids) = 0 then
    raise exception 'At least one tree issue is required'
      using errcode = '23514';
  end if;

  if nullif(trim(p_title), '') is null then
    raise exception 'A title is required'
      using errcode = '23514';
  end if;

  select min(farm_id::text)::uuid, count(distinct farm_id)
  into v_farm_id, v_farm_count
  from public.tree_issues
  where id = any (p_tree_issue_ids);

  if v_farm_id is null or v_farm_count <> 1 then
    raise exception 'Every issue must belong to one farm'
      using errcode = '23514';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can assign issue work'
      using errcode = '42501';
  end if;

  if not exists (
    select 1
    from public.farm_memberships fm
    join public.profiles p on p.id = fm.profile_id
    where fm.farm_id = v_farm_id
      and fm.profile_id = p_assignee_profile_id
      and fm.is_active = true
      and fm.role in ('owner', 'agricultural_engineer', 'worker')
      and p.is_active = true
  ) then
    raise exception 'Assignee must be an active operational member of this farm'
      using errcode = '23514';
  end if;

  select array_agg(distinct private.task_type_for_tree_issue(ti.issue_type)),
         (array_agg(ti.tree_id order by ti.reported_at, ti.id))[1],
         case max(case ti.severity
                    when 'urgent' then 4 when 'high' then 3
                    when 'medium' then 2 else 1 end)
           when 4 then 'urgent'::public.task_priority
           when 3 then 'high'::public.task_priority
           when 2 then 'medium'::public.task_priority
           else 'low'::public.task_priority
         end
  into v_types, v_first_tree, v_priority
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids);

  v_task_type := case when cardinality(v_types) = 1
                      then v_types[1]
                      else 'general'::public.task_type end;

  insert into public.tasks (
    farm_id, tree_id, task_type, title, priority, status, scheduled_for,
    requires_engineer_review, created_by_profile_id, client_operation_id
  ) values (
    v_farm_id, v_first_tree, v_task_type, trim(p_title), v_priority,
    'assigned', p_scheduled_for, coalesce(p_requires_engineer_review, false),
    v_actor_id, p_op_id
  ) returning id into v_task_id;

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_task_id, p_assignee_profile_id, v_actor_id
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values
    (v_task_id, v_actor_id, 'created', 'assigned',
     jsonb_build_object(
       'tree_issue_ids', to_jsonb(p_tree_issue_ids),
       'manager_assigned', true,
       'requires_engineer_review', coalesce(p_requires_engineer_review, false)
     )),
    (v_task_id, v_actor_id, 'assigned', 'assigned',
     jsonb_build_object(
       'assignee_profile_ids', jsonb_build_array(p_assignee_profile_id)
     ));

  -- Checks the issues (confirmed, open, not on another active task), adds
  -- every tree as a target and claims the issues for the assignee.
  perform public.set_task_tree_issues(v_task_id, p_tree_issue_ids, false, null);

  update public.tree_issues
  set linked_task_id = coalesce(linked_task_id, v_task_id)
  where id = any (p_tree_issue_ids);

  return v_task_id;
end;
$$;

revoke all on function public.create_issue_fix_task(
  uuid[], uuid, text, date, boolean, uuid
) from public, anon;
grant execute on function public.create_issue_fix_task(
  uuid[], uuid, text, date, boolean, uuid
) to authenticated;
