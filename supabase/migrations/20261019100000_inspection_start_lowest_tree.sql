-- An inspection walk starts at the section's tree 001 or, when 001 is not
-- planted, at its lowest-numbered tree, as the app's route planner already
-- does (inspection_route_planner.dart). The server accepted only 001, so
-- section G (first tree G-037, now G-145) could never be inspected, and
-- section C could not after its renumbering (20261017190000) left C-001 to
-- C-006 as pits. Only the starting-tree check changes.
CREATE OR REPLACE FUNCTION public.create_section_inspection(p_section_id uuid, p_inspector_profile_id uuid, p_title text, p_route jsonb, p_scheduled_for date DEFAULT NULL::date, p_priority task_priority DEFAULT 'medium'::task_priority, p_requires_engineer_review boolean DEFAULT true, p_requires_issue_photo boolean DEFAULT false, p_route_version smallint DEFAULT 1, p_op_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(inspection_session_id uuid, task_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_session_id uuid;
  v_task_id uuid;
  v_existing_section_id uuid;
  v_existing_actor_id uuid;
  v_tree_count integer;
  v_route_count integer;
  v_route_tree_count integer;
  v_route_sequence_count integer;
  v_route_station_side_count integer;
  v_station_count integer;
  v_starting_tree_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select fs.farm_id
  into v_farm_id
  from public.farm_sections fs
  where fs.id = p_section_id
    and fs.is_active = true;

  if not found then
    raise exception 'Section not found or inactive'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can create inspections'
      using errcode = '42501';
  end if;

  perform private.assert_assignable_profiles(
    v_farm_id, array[p_inspector_profile_id]::uuid[]
  );

  if nullif(trim(p_title), '') is null then
    raise exception 'Inspection title is required'
      using errcode = '23514';
  end if;

  if p_route_version is null or p_route_version < 1 then
    raise exception 'Route version must be positive'
      using errcode = '23514';
  end if;

  if p_route is null
    or jsonb_typeof(p_route) <> 'array'
    or jsonb_array_length(p_route) = 0 then
    raise exception 'Inspection route must be a non-empty array'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    select ins.id, ins.task_id, ins.section_id, ins.created_by_profile_id
    into v_session_id, v_task_id, v_existing_section_id, v_existing_actor_id
    from public.inspection_sessions ins
    where ins.client_operation_id = p_op_id;

    if found then
      if v_existing_section_id is distinct from p_section_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different inspection'
          using errcode = '23514';
      end if;
      return query select v_session_id, v_task_id;
      return;
    end if;
  end if;

  select count(*)
  into v_tree_count
  from public.trees t
  where t.section_id = p_section_id
    and t.farm_id = v_farm_id
    and t.is_active = true;

  select
    count(*),
    count(distinct route.tree_id),
    count(distinct route.sequence_index),
    count(distinct (route.station_index, route.side)),
    count(distinct route.station_index)
  into
    v_route_count,
    v_route_tree_count,
    v_route_sequence_count,
    v_route_station_side_count,
    v_station_count
  from jsonb_to_recordset(p_route) as route(
    tree_id uuid,
    sequence_index integer,
    corridor_index integer,
    station_index integer,
    side text
  );

  if v_tree_count = 0 then
    raise exception 'The section has no active trees to inspect'
      using errcode = '23514';
  end if;

  if v_route_count <> v_tree_count
    or v_route_tree_count <> v_tree_count
    or v_route_sequence_count <> v_tree_count
    or v_route_station_side_count <> v_tree_count then
    raise exception 'Route must include every active section tree exactly once'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_route) as route(
      tree_id uuid,
      sequence_index integer,
      corridor_index integer,
      station_index integer,
      side text
    )
    where route.tree_id is null
      or route.sequence_index is null or route.sequence_index < 1
      or route.corridor_index is null or route.corridor_index < 1
      or route.station_index is null or route.station_index < 1
      or route.side is null or route.side not in ('left', 'right', 'single')
  ) then
    raise exception 'Route rows contain invalid sequence, corridor, station, or side data'
      using errcode = '23514';
  end if;

  if (
    select count(*)
    from public.trees t
    where t.id in (
      select route.tree_id
      from jsonb_to_recordset(p_route) as route(tree_id uuid)
    )
      and t.farm_id = v_farm_id
      and t.section_id = p_section_id
      and t.is_active = true
  ) <> v_tree_count then
    raise exception 'Route contains a tree outside the selected section'
      using errcode = '23514';
  end if;

  select t.id
  into v_starting_tree_id
  from public.trees t
  join jsonb_to_recordset(p_route) as route(
    tree_id uuid, sequence_index integer
  ) on route.tree_id = t.id
  where route.sequence_index = 1
    and t.section_id = p_section_id
    and substring(t.tree_code from '-(\d+)$')::integer = (
      select min(substring(s.tree_code from '-(\d+)$')::integer)
      from public.trees s
      where s.section_id = p_section_id
        and s.farm_id = v_farm_id
        and s.is_active = true
    );

  if not found then
    raise exception 'Route sequence 1 must be the section''s first tree: the code ending in 001, or the lowest number when 001 is not planted'
      using errcode = '23514';
  end if;

  insert into public.tasks (
    farm_id, section_id, task_type, title, priority, status, scheduled_for,
    instructions, requires_engineer_review, created_by_profile_id,
    client_operation_id
  ) values (
    v_farm_id,
    p_section_id,
    'tree_inspection',
    trim(p_title),
    p_priority,
    'assigned',
    p_scheduled_for,
    jsonb_build_object(
      'inspection_route_version', p_route_version,
      'inspection_requires_issue_photo', p_requires_issue_photo
    ),
    p_requires_engineer_review,
    v_actor_id,
    p_op_id
  ) returning id into v_task_id;

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_task_id, p_inspector_profile_id, v_actor_id
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'created', 'assigned',
    jsonb_build_object(
      'section_id', p_section_id,
      'inspection_tree_count', v_tree_count,
      'inspection_station_count', v_station_count,
      'route_version', p_route_version
    )
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'assigned', 'assigned',
    jsonb_build_object(
      'assignee_profile_ids', jsonb_build_array(p_inspector_profile_id)
    )
  );

  insert into public.inspection_sessions (
    farm_id, section_id, task_id, inspector_profile_id,
    created_by_profile_id, starting_tree_id, route_version,
    total_stations, total_trees, requires_issue_photo,
    client_operation_id
  ) values (
    v_farm_id, p_section_id, v_task_id, p_inspector_profile_id,
    v_actor_id, v_starting_tree_id, p_route_version,
    v_station_count, v_tree_count, p_requires_issue_photo,
    p_op_id
  ) returning id into v_session_id;

  insert into public.inspection_session_items (
    session_id, tree_id, sequence_index, corridor_index, station_index,
    side, tree_code, row_number, tree_number, latitude, longitude
  )
  select
    v_session_id,
    t.id,
    route.sequence_index,
    route.corridor_index,
    route.station_index,
    route.side::public.inspection_item_side,
    t.tree_code,
    t.row_number,
    t.tree_number,
    t.latitude,
    t.longitude
  from jsonb_to_recordset(p_route) as route(
    tree_id uuid,
    sequence_index integer,
    corridor_index integer,
    station_index integer,
    side text
  )
  join public.trees t on t.id = route.tree_id
  order by route.sequence_index;

  return query select v_session_id, v_task_id;
end;
$$;
