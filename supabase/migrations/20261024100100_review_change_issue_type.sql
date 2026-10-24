-- Inspection review: the engineer can also correct an issue's type
-- (2026-10-24). A decision may carry "type"; the issue takes it and a
-- type_changed event records old -> new. When the tree already has that
-- type open, the report is the same issue and is dismissed instead. The
-- tree's health follows through the tree_issues trigger, and the water and
-- weed tasks are built after the corrections, from the new types.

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
  v_type public.tree_issue_type;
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
  v_type_changed integer := 0;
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

  -- The engineer's corrections: dismiss wrong ones, change severities and
  -- issue types.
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
    else
      if v_decision ? 'severity' then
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

      if v_decision ? 'type' then
        v_type := (v_decision ->> 'type')::public.tree_issue_type;
        if v_type::text = 'tree_damage' then
          raise exception 'Tree damage is no longer reported'
            using errcode = '23514';
        end if;
        if v_type is distinct from v_issue.issue_type then
          if exists (
            select 1 from public.tree_issues other
            where other.farm_id = v_issue.farm_id
              and other.tree_id = v_issue.tree_id
              and other.issue_type = v_type
              and other.status::text in ('open', 'in_review')
              and other.id <> v_issue.id
          ) then
            -- The tree already has this issue open: the report is that one.
            update public.tree_issues
            set status = 'dismissed', reviewed_by_profile_id = v_actor_id,
                reviewed_at = now(), resolved_by_profile_id = null,
                resolved_at = null,
                resolution_notes = 'Same as the open ' || v_type::text
                  || ' issue'
            where id = v_issue.id;

            update public.tree_issue_claims
            set is_active = false, released_at = now(),
                release_note = 'Dismissed at inspection review'
            where tree_issue_id = v_issue.id and is_active = true;

            insert into public.tree_issue_events (
              farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
              previous_status, new_status, task_id, inspection_session_id,
              notes
            ) values (
              v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
              'dismissed', v_issue.status, 'dismissed', p_task_id,
              v_session.id,
              v_issue.issue_type::text || ' -> ' || v_type::text
                || ' (already open)'
            );
            v_dismissed := v_dismissed + 1;
          else
            update public.tree_issues set issue_type = v_type
            where id = v_issue.id;

            insert into public.tree_issue_events (
              farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
              previous_status, new_status, task_id, inspection_session_id,
              notes
            ) values (
              v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
              'type_changed', v_issue.status, v_issue.status, p_task_id,
              v_session.id,
              v_issue.issue_type::text || ' -> ' || v_type::text
            );
            v_type_changed := v_type_changed + 1;
          end if;
        end if;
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
    'type_changed', v_type_changed,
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
