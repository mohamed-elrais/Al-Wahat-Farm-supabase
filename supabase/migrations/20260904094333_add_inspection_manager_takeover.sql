-- Explicit manager takeover for an unfinished guided inspection. This keeps
-- the single-editor rule while recording who replaced the assigned inspector.
create function public.take_over_inspection(
  p_session_id uuid,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_session public.inspection_sessions%rowtype;
  v_task_status public.task_status;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select * into v_session
  from public.inspection_sessions
  where id = p_session_id
  for update;

  if not found then
    raise exception 'Inspection session not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_session.farm_id) then
    raise exception 'Only the owner or agricultural engineer can take over an inspection'
      using errcode = '42501';
  end if;

  if v_session.status in ('submitted', 'cancelled') then
    raise exception 'A finished inspection cannot be taken over'
      using errcode = '23514';
  end if;

  if v_session.inspector_profile_id = v_actor_id then
    return;
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  select status into v_task_status
  from public.tasks
  where id = v_session.task_id
  for update;

  update public.task_assignments
  set is_active = false, unassigned_at = now()
  where task_id = v_session.task_id
    and is_active;

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_session.task_id, v_actor_id, v_actor_id
  );

  update public.inspection_sessions
  set
    inspector_profile_id = v_actor_id,
    revision = revision + 1,
    updated_at = now()
  where id = p_session_id;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, old_status, new_status, note
  ) values (
    v_session.task_id,
    v_actor_id,
    'assigned',
    v_task_status,
    v_task_status,
    format(
      'Inspection taken over from inspector %s',
      v_session.inspector_profile_id
    )
  );
end;
$$;

revoke all on function public.take_over_inspection(uuid, uuid) from public;
grant execute on function public.take_over_inspection(uuid, uuid)
  to authenticated;
