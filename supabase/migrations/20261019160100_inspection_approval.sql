-- Inspection approval (COLOR_BY_AND_REVIEW_PLAN.md in the app repo, R1;
-- owner decisions 2026-10-19). Approving an inspection now:
--   * applies the engineer's corrections (dismiss, change severity) and
--     approves through review_task, which opens the inspection's issues;
--   * puts water and dripper issues on one task for the section, and
--     harmful weeds on a separate task followed up every 14 days after the
--     last weed task is done, until every weed issue is resolved; both go
--     to all active workers;
--   * leaves health issues (pest or disease, damage, dwarfism, yellow
--     leaves) without a task: the tree's health status changes instead.
-- Applied after the app that reads the new health statuses is live:
-- the backfill below gives trees with open health issues their status.

-- 0. Fix tasks may go to several workers ---------------------------------
-- set_task_tree_issues accepted exactly one assignee; a task for all
-- workers now records the manager on the claims (see the comment inside).

CREATE OR REPLACE FUNCTION public.set_task_tree_issues(p_task_id uuid, p_tree_issue_ids uuid[], p_resolution_photo_required boolean DEFAULT false, p_op_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_task_type public.task_type;
  v_assignee_id uuid;
  v_unique_count integer;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select farm_id, task_type
  into v_farm_id, v_task_type
  from public.tasks
  where id = p_task_id
  for update;

  if not found then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can configure issue work'
      using errcode = '42501';
  end if;

  if v_task_type in ('engineer_review', 'tree_inspection') then
    raise exception 'Detection review and inspection tasks cannot be resolution batches'
      using errcode = '23514';
  end if;

  if p_tree_issue_ids is null or cardinality(p_tree_issue_ids) = 0 then
    raise exception 'At least one tree issue is required'
      using errcode = '23514';
  end if;

  select count(distinct issue_id)
  into v_unique_count
  from unnest(p_tree_issue_ids) as issue_id;

  if v_unique_count <> cardinality(p_tree_issue_ids) then
    raise exception 'Tree issue list cannot contain duplicates'
      using errcode = '23514';
  end if;

  select ta.assignee_profile_id
  into v_assignee_id
  from public.task_assignments ta
  where ta.task_id = p_task_id
    and ta.is_active = true
  order by ta.assignee_profile_id
  limit 1;

  if v_assignee_id is null then
    raise exception 'Issue resolution tasks require an active assignee'
      using errcode = '23514';
  end if;

  -- A task for all workers (inspection approval, 2026-10-19): any of them
  -- may fix the issues, so the claim records the manager who set it up.
  if (
    select count(*)
    from public.task_assignments ta
    where ta.task_id = p_task_id
      and ta.is_active = true
  ) > 1 then
    v_assignee_id := v_actor_id;
  end if;

  perform ti.id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  order by ti.id
  for update;

  if (
    select count(*)
    from public.tree_issues ti
    where ti.id = any (p_tree_issue_ids)
      and ti.farm_id = v_farm_id
      and ti.status = 'open'
  ) <> cardinality(p_tree_issue_ids) then
    raise exception 'Every issue must be a confirmed open issue in the task farm'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from public.tree_issue_claims c
    where c.tree_issue_id = any (p_tree_issue_ids)
      and c.is_active = true
      and c.task_id <> p_task_id
  ) then
    raise exception 'One or more issues are already assigned to another active task'
      using errcode = '23505';
  end if;

  if exists (
    select 1
    from public.task_targets tt
    where tt.task_id = p_task_id
      and tt.tree_id is null
  ) then
    raise exception 'Issue resolution tasks may only use tree targets'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  insert into public.task_tree_issues (
    task_id, tree_issue_id, resolution_photo_required
  )
  select p_task_id, ti.id, p_resolution_photo_required
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  on conflict (task_id, tree_issue_id) do update
  set resolution_photo_required = excluded.resolution_photo_required;

  insert into public.task_targets (task_id, tree_id)
  select p_task_id, ti.tree_id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  on conflict do nothing;

  insert into public.tree_issue_claims (
    farm_id, tree_issue_id, task_id, claimed_by_profile_id
  )
  select v_farm_id, ti.id, p_task_id, v_assignee_id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
    and not exists (
      select 1
      from public.tree_issue_claims c
      where c.tree_issue_id = ti.id
        and c.task_id = p_task_id
        and c.is_active = true
    );

  if cardinality(p_tree_issue_ids) = 1 then
    update public.tasks
    set related_tree_issue_id = p_tree_issue_ids[1]
    where id = p_task_id;
  end if;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  )
  select
    p_task_id,
    v_actor_id,
    'commented',
    t.status,
    jsonb_build_object(
      'linked_tree_issue_ids', to_jsonb(p_tree_issue_ids),
      'resolution_photo_required', p_resolution_photo_required
    )
  from public.tasks t
  where t.id = p_task_id;
end;
$function$;

-- 2. Tree health from its open issues --------------------------------------

-- The health a confirmed issue of this type gives a tree; null for issues
-- that get work instead (water, drippers, weeds).
create or replace function private.health_status_for_issue(
  p_type public.tree_issue_type
)
returns public.tree_health_status
language sql
immutable
set search_path = ''
as $$
  select case p_type::text
    when 'pest_or_disease' then 'diseased'::public.tree_health_status
    when 'tree_damage' then 'damaged'::public.tree_health_status
    when 'dwarfism' then 'stunted'::public.tree_health_status
    when 'yellow_leaves' then 'yellowing'::public.tree_health_status
    when 'other' then 'needs_engineer_review'::public.tree_health_status
    else null
  end;
$$;

revoke all on function private.health_status_for_issue(public.tree_issue_type)
  from public, anon, authenticated;

-- Sets a tree's health from its open health issues: the most severe wins;
-- on a tie diseased, damaged, yellowing, stunted, then "needs engineer
-- review". An issue a later inspection no longer saw (its newest event is
-- not_observed) doesn't count. Inactive trees are left alone, and a manual
-- "needs monitoring" stays until a health issue replaces it.
create or replace function private.refresh_tree_health(p_tree_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_current public.tree_health_status;
  v_new public.tree_health_status;
begin
  select health_status into v_current
  from public.trees
  where id = p_tree_id
  for update;

  if not found or v_current::text = 'inactive' then
    return;
  end if;

  select private.health_status_for_issue(ti.issue_type)
  into v_new
  from public.tree_issues ti
  where ti.tree_id = p_tree_id
    and ti.status::text = 'open'
    and private.health_status_for_issue(ti.issue_type) is not null
    and coalesce((
      select e.event_type::text
      from public.tree_issue_events e
      where e.tree_issue_id = ti.id
      order by e.created_at desc, e.id desc
      limit 1
    ), '') <> 'not_observed'
  order by
    case ti.severity::text
      when 'urgent' then 4 when 'high' then 3 when 'medium' then 2 else 1
    end desc,
    case private.health_status_for_issue(ti.issue_type)::text
      when 'diseased' then 1 when 'damaged' then 2 when 'yellowing' then 3
      when 'stunted' then 4 else 5
    end
  limit 1;

  if v_new is null then
    v_new := case when v_current::text = 'needs_monitoring'
                  then v_current
                  else 'healthy'::public.tree_health_status end;
  end if;

  if v_new is distinct from v_current then
    update public.trees set health_status = v_new where id = p_tree_id;
  end if;
end;
$$;

revoke all on function private.refresh_tree_health(uuid)
  from public, anon, authenticated;

create or replace function private.on_tree_issue_health_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.refresh_tree_health(new.tree_id);
  if tg_op = 'UPDATE' and old.tree_id is distinct from new.tree_id then
    perform private.refresh_tree_health(old.tree_id);
  end if;
  return new;
end;
$$;

revoke all on function private.on_tree_issue_health_change()
  from public, anon, authenticated;

drop trigger if exists tree_issues_refresh_health on public.tree_issues;
create trigger tree_issues_refresh_health
  after insert or update of status, severity, issue_type, tree_id
  on public.tree_issues
  for each row execute function private.on_tree_issue_health_change();

create or replace function private.on_issue_not_observed()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.event_type::text = 'not_observed' then
    perform private.refresh_tree_health(new.tree_id);
  end if;
  return new;
end;
$$;

revoke all on function private.on_issue_not_observed()
  from public, anon, authenticated;

drop trigger if exists tree_issue_events_refresh_health
  on public.tree_issue_events;
create trigger tree_issue_events_refresh_health
  after insert on public.tree_issue_events
  for each row execute function private.on_issue_not_observed();

-- Every tree with an open health issue today takes the matching status.
do $$
declare
  v_tree uuid;
begin
  for v_tree in
    select distinct ti.tree_id
    from public.tree_issues ti
    where ti.status::text = 'open'
      and private.health_status_for_issue(ti.issue_type) is not null
  loop
    perform private.refresh_tree_health(v_tree);
  end loop;
end;
$$;

-- 3. Fix tasks for all workers --------------------------------------------

-- One task for [p_issue_ids], assigned to every active worker, through
-- set_task_tree_issues. Priority is the worst severity. Caller checks the
-- manager and the issues.
create or replace function private.create_worker_issue_task(
  p_farm_id uuid,
  p_issue_ids uuid[],
  p_task_type public.task_type,
  p_title text,
  p_scheduled_for date,
  p_actor_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_task_id uuid;
  v_first_tree uuid;
  v_priority public.task_priority;
  v_workers uuid[];
begin
  select coalesce(array_agg(distinct fm.profile_id), '{}')
  into v_workers
  from public.farm_memberships fm
  join public.profiles p on p.id = fm.profile_id
  where fm.farm_id = p_farm_id
    and fm.is_active = true
    and fm.role = 'worker'
    and p.is_active = true;

  if cardinality(v_workers) = 0 then
    raise exception 'The farm has no active workers to assign'
      using errcode = '23514';
  end if;

  select (array_agg(ti.tree_id order by ti.reported_at, ti.id))[1],
         case max(case ti.severity::text
                    when 'urgent' then 4 when 'high' then 3
                    when 'medium' then 2 else 1 end)
           when 4 then 'urgent'::public.task_priority
           when 3 then 'high'::public.task_priority
           when 2 then 'medium'::public.task_priority
           else 'low'::public.task_priority
         end
  into v_first_tree, v_priority
  from public.tree_issues ti
  where ti.id = any (p_issue_ids);

  insert into public.tasks (
    farm_id, tree_id, task_type, title, priority, status, scheduled_for,
    requires_engineer_review, created_by_profile_id
  ) values (
    p_farm_id, v_first_tree, p_task_type, trim(p_title), v_priority,
    'assigned', p_scheduled_for, false, p_actor_id
  ) returning id into v_task_id;

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  )
  select v_task_id, worker, p_actor_id
  from unnest(v_workers) as worker;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values
    (v_task_id, p_actor_id, 'created', 'assigned',
     jsonb_build_object(
       'tree_issue_ids', to_jsonb(p_issue_ids),
       'manager_assigned', true,
       'from_inspection_approval', true
     )),
    (v_task_id, p_actor_id, 'assigned', 'assigned',
     jsonb_build_object('assignee_profile_ids', to_jsonb(v_workers)));

  perform public.set_task_tree_issues(v_task_id, p_issue_ids, false, null);

  update public.tree_issues
  set linked_task_id = coalesce(linked_task_id, v_task_id)
  where id = any (p_issue_ids);

  return v_task_id;
end;
$$;

revoke all on function private.create_worker_issue_task(
  uuid, uuid[], public.task_type, text, date, uuid
) from public, anon, authenticated;

-- 4. Weed follow-ups ------------------------------------------------------

create table if not exists public.weed_follow_up_chains (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references public.farms(id) on delete cascade,
  section_id uuid not null references public.farm_sections(id),
  inspection_task_id uuid references public.tasks(id) on delete set null,
  last_task_id uuid not null references public.tasks(id) on delete cascade,
  base_title text not null,
  round integer not null default 1 check (round >= 1),
  stopped_at timestamptz,
  stopped_reason text check (stopped_reason in ('resolved', 'stopped', 'cancelled')),
  stopped_by_profile_id uuid references public.profiles(id),
  created_by_profile_id uuid not null references public.profiles(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists weed_follow_up_chains_last_task_idx
  on public.weed_follow_up_chains (last_task_id);
create index if not exists weed_follow_up_chains_open_idx
  on public.weed_follow_up_chains (farm_id) where stopped_at is null;

alter table public.weed_follow_up_chains enable row level security;

drop policy if exists weed_follow_up_chains_select
  on public.weed_follow_up_chains;
create policy weed_follow_up_chains_select
  on public.weed_follow_up_chains
  for select to authenticated
  using (private.is_active_farm_member(farm_id));

grant select on public.weed_follow_up_chains to authenticated;

drop trigger if exists weed_follow_up_chains_set_updated_at
  on public.weed_follow_up_chains;
create trigger weed_follow_up_chains_set_updated_at
  before update on public.weed_follow_up_chains
  for each row execute function public.set_updated_at();

-- Managers stop a chain from the task page.
create or replace function public.stop_weed_follow_ups(p_task_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chain public.weed_follow_up_chains%rowtype;
begin
  select * into v_chain
  from public.weed_follow_up_chains
  where last_task_id = p_task_id
  for update;

  if not found then
    raise exception 'This task has no weed follow-ups'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_chain.farm_id) then
    raise exception 'Only the owner or agricultural engineer can stop follow-ups'
      using errcode = '42501';
  end if;

  if v_chain.stopped_at is null then
    update public.weed_follow_up_chains
    set stopped_at = now(), stopped_reason = 'stopped',
        stopped_by_profile_id = auth.uid()
    where id = v_chain.id;
  end if;
end;
$$;

revoke all on function public.stop_weed_follow_ups(uuid) from public, anon;
grant execute on function public.stop_weed_follow_ups(uuid) to authenticated;

-- Hourly: 14 days after a chain's last weed task is done, the trees whose
-- weed issue is still open get the next task. A chain ends when none is
-- left, or when its last task is cancelled.
create or replace function private.run_weed_follow_ups(
  p_now timestamptz default now()
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_chain public.weed_follow_up_chains%rowtype;
  v_task public.tasks%rowtype;
  v_done_at timestamptz;
  v_remaining uuid[];
  v_new_task uuid;
  v_created integer := 0;
begin
  for v_chain in
    select * from public.weed_follow_up_chains
    where stopped_at is null
    order by created_at
    for update skip locked
  loop
    select * into v_task from public.tasks where id = v_chain.last_task_id;

    if v_task.status::text = 'cancelled' then
      update public.weed_follow_up_chains
      set stopped_at = p_now, stopped_reason = 'cancelled'
      where id = v_chain.id;
      continue;
    end if;

    if v_task.status::text not in ('completed', 'approved') then
      continue;
    end if;

    v_done_at := coalesce(v_task.approved_at, v_task.completed_at);
    if v_done_at is null or p_now < v_done_at + interval '14 days' then
      continue;
    end if;

    select coalesce(array_agg(ti.id order by ti.id), '{}')
    into v_remaining
    from public.task_tree_issues tti
    join public.tree_issues ti on ti.id = tti.tree_issue_id
    where tti.task_id = v_task.id
      and ti.issue_type::text = 'harmful_weed'
      and ti.status::text = 'open'
      and not exists (
        select 1 from public.tree_issue_claims c
        where c.tree_issue_id = ti.id and c.is_active = true
      );

    if cardinality(v_remaining) = 0 then
      update public.weed_follow_up_chains
      set stopped_at = p_now, stopped_reason = 'resolved'
      where id = v_chain.id;
      continue;
    end if;

    v_new_task := private.create_worker_issue_task(
      v_chain.farm_id,
      v_remaining,
      'harmful_weed_control'::public.task_type,
      v_chain.base_title || ' (' || (v_chain.round + 1) || ')',
      (p_now at time zone 'Africa/Cairo')::date,
      v_chain.created_by_profile_id
    );

    update public.weed_follow_up_chains
    set last_task_id = v_new_task, round = round + 1
    where id = v_chain.id;

    v_created := v_created + 1;
  end loop;

  return v_created;
end;
$$;

revoke all on function private.run_weed_follow_ups(timestamptz)
  from public, anon, authenticated;

-- 5. The approval ---------------------------------------------------------

create or replace function public.approve_inspection_review(
  p_task_id uuid,
  p_decisions jsonb default '[]'::jsonb,
  p_scheduled_for date default null,
  p_water_title text default null,
  p_weed_title text default null,
  p_notes text default null,
  p_op_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_task public.tasks%rowtype;
  v_session public.inspection_sessions%rowtype;
  v_issue public.tree_issues%rowtype;
  v_decision jsonb;
  v_issue_id uuid;
  v_severity public.issue_severity;
  v_session_issues uuid[];
  v_review_id uuid;
  v_water uuid[];
  v_weeds uuid[];
  v_water_task uuid;
  v_weed_task uuid;
  v_water_type public.task_type;
  v_tree uuid;
  v_dismissed integer := 0;
  v_changed integer := 0;
  v_date date := coalesce(
    p_scheduled_for, (now() at time zone 'Africa/Cairo')::date + 1
  );
begin
  if v_actor_id is null then
    raise exception 'Authentication is required' using errcode = '42501';
  end if;

  if p_op_id is not null then
    select er.id into v_review_id
    from public.engineer_reviews er
    where er.client_operation_id = p_op_id and er.task_id = p_task_id;
    if found then
      return jsonb_build_object('review_id', v_review_id, 'replayed', true);
    end if;
  end if;

  select * into v_task from public.tasks where id = p_task_id for update;
  if not found then
    raise exception 'Task not found' using errcode = 'P0002';
  end if;
  if not private.is_operational_manager(v_task.farm_id) then
    raise exception 'Only the owner or agricultural engineer can review tasks'
      using errcode = '42501';
  end if;
  if v_task.task_type::text <> 'tree_inspection' then
    raise exception 'Only inspection tasks are approved here'
      using errcode = '23514';
  end if;
  if v_task.status::text not in ('completed', 'needs_engineer_review') then
    raise exception 'Only completed or review-needed tasks can be reviewed'
      using errcode = '23514';
  end if;

  select * into v_session
  from public.inspection_sessions
  where task_id = p_task_id
  for update;
  if not found then
    raise exception 'Inspection not found' using errcode = 'P0002';
  end if;

  select coalesce(array_agg(distinct e.tree_issue_id), '{}')
  into v_session_issues
  from public.tree_issue_events e
  where e.inspection_session_id = v_session.id
    and e.event_type::text in ('detected', 'confirmed');

  -- The engineer's corrections: dismiss wrong ones, change severities.
  for v_decision in
    select * from jsonb_array_elements(coalesce(p_decisions, '[]'::jsonb))
  loop
    v_issue_id := (v_decision ->> 'issue_id')::uuid;
    if not (v_issue_id = any (v_session_issues)) then
      raise exception 'Issue % is not from this inspection', v_issue_id
        using errcode = '23514';
    end if;

    select * into v_issue from public.tree_issues
    where id = v_issue_id for update;
    if v_issue.status::text not in ('open', 'in_review') then
      continue;
    end if;

    if coalesce((v_decision ->> 'dismiss')::boolean, false) then
      update public.tree_issues
      set status = 'dismissed', reviewed_by_profile_id = v_actor_id,
          reviewed_at = now(), resolved_by_profile_id = null,
          resolved_at = null, resolution_notes = p_notes
      where id = v_issue.id;

      update public.tree_issue_claims
      set is_active = false, released_at = now(),
          release_note = 'Dismissed at inspection review'
      where tree_issue_id = v_issue.id and is_active = true;

      insert into public.tree_issue_events (
        farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
        previous_status, new_status, task_id, inspection_session_id, notes
      ) values (
        v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
        'dismissed', v_issue.status, 'dismissed', p_task_id,
        v_session.id, p_notes
      );
      v_dismissed := v_dismissed + 1;
    elsif v_decision ? 'severity' then
      v_severity := (v_decision ->> 'severity')::public.issue_severity;
      if v_severity is distinct from v_issue.severity then
        update public.tree_issues set severity = v_severity
        where id = v_issue.id;

        insert into public.tree_issue_events (
          farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
          previous_status, new_status, task_id, inspection_session_id,
          notes
        ) values (
          v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
          'severity_changed', v_issue.status, v_issue.status, p_task_id,
          v_session.id,
          v_issue.severity::text || ' -> ' || v_severity::text
        );
        v_changed := v_changed + 1;
      end if;
    end if;
  end loop;

  -- Approve: opens the inspection's remaining issues (and so updates the
  -- trees' health through the tree_issues trigger).
  v_review_id := public.review_task(
    p_task_id, 'approved', p_notes, null, p_op_id
  );

  -- Work for the open issues not already on another task.
  select
    coalesce(array_agg(ti.id order by ti.id) filter (
      where ti.issue_type::text in
        ('insufficient_irrigation', 'excess_irrigation', 'clogged_dripper',
         'leak_or_dripper_damage')), '{}'),
    coalesce(array_agg(ti.id order by ti.id) filter (
      where ti.issue_type::text = 'harmful_weed'), '{}'),
    case when bool_and(ti.issue_type::text in
                       ('clogged_dripper', 'leak_or_dripper_damage'))
           filter (where ti.issue_type::text in
             ('insufficient_irrigation', 'excess_irrigation',
              'clogged_dripper', 'leak_or_dripper_damage'))
         then 'dripper_maintenance'::public.task_type
         else 'irrigation'::public.task_type end
  into v_water, v_weeds, v_water_type
  from public.tree_issues ti
  where ti.id = any (v_session_issues)
    and ti.status::text = 'open'
    and not exists (
      select 1 from public.tree_issue_claims c
      where c.tree_issue_id = ti.id and c.is_active = true
    );

  if cardinality(v_water) > 0 then
    v_water_task := private.create_worker_issue_task(
      v_task.farm_id, v_water, v_water_type,
      coalesce(nullif(trim(p_water_title), ''), 'Water and drippers'),
      v_date, v_actor_id
    );
  end if;

  if cardinality(v_weeds) > 0 then
    v_weed_task := private.create_worker_issue_task(
      v_task.farm_id, v_weeds, 'harmful_weed_control'::public.task_type,
      coalesce(nullif(trim(p_weed_title), ''), 'Harmful weeds'),
      v_date, v_actor_id
    );
    insert into public.weed_follow_up_chains (
      farm_id, section_id, inspection_task_id, last_task_id, base_title,
      created_by_profile_id
    ) values (
      v_task.farm_id, v_session.section_id, p_task_id, v_weed_task,
      coalesce(nullif(trim(p_weed_title), ''), 'Harmful weeds'),
      v_actor_id
    );
  end if;

  -- Issues that were already open (seen again) don't fire the trigger.
  for v_tree in
    select distinct ti.tree_id from public.tree_issues ti
    where ti.id = any (v_session_issues)
  loop
    perform private.refresh_tree_health(v_tree);
  end loop;

  return jsonb_build_object(
    'review_id', v_review_id,
    'dismissed', v_dismissed,
    'severity_changed', v_changed,
    'water_task_id', v_water_task,
    'water_issue_count', cardinality(v_water),
    'weed_task_id', v_weed_task,
    'weed_issue_count', cardinality(v_weeds)
  );
end;
$$;

revoke all on function public.approve_inspection_review(
  uuid, jsonb, date, text, text, text, uuid
) from public, anon;
grant execute on function public.approve_inspection_review(
  uuid, jsonb, date, text, text, text, uuid
) to authenticated;

-- 6. Hourly job -----------------------------------------------------------

CREATE OR REPLACE FUNCTION private.run_notification_jobs(p_now timestamp with time zone DEFAULT now())
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_weeds integer := 0;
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

  -- Weed follow-ups at 05:00, so the 06:00 summary lists them.
  if v_hour = 5 then
    v_weeds := private.run_weed_follow_ups(p_now);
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
    'weed_follow_ups', v_weeds,
    'pruned_subscriptions', v_pruned,
    'pushed', v_pushed
  );
end;
$function$;
