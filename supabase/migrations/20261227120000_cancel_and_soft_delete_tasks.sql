-- Cancel and soft delete tasks (plan: "Farm app: deleting and cancelling
-- tasks plan", Dec 27, 2026).
--
-- Cancel: the owner or the agricultural engineer stops a task that is not
-- done yet, with a reason. The task stays readable as before.
-- Delete: the owner only. The task is cancelled and marked deleted; from then
-- on only the farm's owner can read it, its photos, history and inspection.
-- No row is ever removed: a real delete would erase the inspection, photos,
-- history and notifications, and the scheduler would make a plan task again.
-- Restore: puts a cancelled or deleted task back to the status it had.
--
-- Staging and production share this database. The app versions already out
-- never call these functions and read the same columns, so they keep working.

-- History lines use existing actions, because app versions already out
-- cannot read an action they don't know: a delete is a 'cancelled' line and
-- a restore a 'commented' line, told apart by metadata.event.

alter table public.tasks
  add column if not exists cancelled_from_status public.task_status,
  add column if not exists deleted_at timestamptz,
  add column if not exists deleted_by_profile_id uuid
    references public.profiles(id) on delete set null,
  add column if not exists deletion_reason text;

alter table public.tasks
  add constraint tasks_deleted_is_cancelled_check
  check (deleted_at is null or status = 'cancelled');

create index if not exists tasks_farm_deleted_idx
  on public.tasks (farm_id, deleted_at)
  where deleted_at is not null;

alter table public.inspection_sessions
  add column if not exists cancelled_from_status
    public.inspection_session_status;

alter table public.notifications
  drop constraint notifications_kind_check;
alter table public.notifications
  add constraint notifications_kind_check check (kind = any (array[
    'task_assigned', 'task_returned', 'task_needs_review', 'issue_reported',
    'stock_skipped', 'stock_low', 'task_reminder', 'daily_tasks',
    'daily_summary', 'people_not_started', 'issues_unhandled',
    'line_problem', 'sections_not_checked',
    'task_cancelled', 'task_restored'
  ]::text[]));

-- ------------------------------------------------------------
-- Who can see a deleted task: the farm's owner only.
-- ------------------------------------------------------------

create or replace function private.is_farm_owner(p_farm_id uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select private.has_farm_role(p_farm_id, array['owner']::public.farm_role[]);
$$;

-- True when the task is not deleted, when the caller owns its farm, or when
-- there is no such task (so callers can use it on nullable task ids).
create or replace function private.task_not_hidden(p_task_id uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select coalesce((
    select t.deleted_at is null or private.is_farm_owner(t.farm_id)
    from public.tasks t
    where t.id = p_task_id
  ), true);
$$;

revoke all on function private.is_farm_owner(uuid) from public;
revoke all on function private.task_not_hidden(uuid) from public;
grant execute on function private.is_farm_owner(uuid) to authenticated;
grant execute on function private.task_not_hidden(uuid) to authenticated;

create or replace function private.can_view_task(p_task_id uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tasks t
    where t.id = p_task_id
      and (
        (
          t.deleted_at is null
          and (
            private.can_read_as_manager(t.farm_id)
            or private.is_active_task_assignee(t.id)
          )
        )
        or (
          t.deleted_at is not null
          and private.is_farm_owner(t.farm_id)
        )
      )
  );
$$;

-- Nobody works on a deleted task.
create or replace function private.can_operate_task(p_task_id uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tasks t
    where t.id = p_task_id
      and t.deleted_at is null
      and (
        private.is_operational_manager(t.farm_id)
        or private.is_active_task_assignee(t.id)
      )
  );
$$;

create or replace function private.can_view_inspection_session(
  p_session_id uuid
)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.inspection_sessions ins
    where ins.id = p_session_id
      and private.task_not_hidden(ins.task_id)
      and (
        private.can_read_as_manager(ins.farm_id)
        or ins.inspector_profile_id = (select auth.uid())
        or private.can_view_task(ins.task_id)
      )
  );
$$;

create or replace function private.can_view_tree_issue_photo(p_photo_id uuid)
returns boolean
language sql
stable security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.task_photos tp
    left join public.task_activity_log tal
      on tal.id = tp.task_activity_log_id
    where tp.id = p_photo_id
      and private.task_not_hidden(tp.task_id)
      and (
        private.can_view_task(tp.task_id)
        or exists (
          select 1
          from public.tree_issues ti
          where private.can_view_tree_issue(ti.id)
            and (
              tal.metadata ->> 'tree_issue_id' = ti.id::text
              or (
                exists (
                  select 1
                  from public.task_tree_issues linked
                  where linked.task_id = tp.task_id
                    and linked.tree_issue_id = ti.id
                )
                and not exists (
                  select 1
                  from public.task_tree_issues other_link
                  where other_link.task_id = tp.task_id
                    and other_link.tree_issue_id <> ti.id
                )
              )
            )
        )
      )
  );
$$;

drop policy if exists "people read their own notifications"
  on public.notifications;
create policy "people read their own notifications"
  on public.notifications
  for select
  to authenticated
  using (
    profile_id = (select auth.uid())
    and (task_id is null or private.task_not_hidden(task_id))
  );

-- Issue details list the tasks and photos of an issue; deleted tasks are
-- left out for everyone but the owner.
create or replace function public.get_tree_issue_details(p_tree_issue_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_issue public.tree_issues%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.can_view_tree_issue(p_tree_issue_id) then
    raise exception 'Full issue access is required'
      using errcode = '42501';
  end if;

  select *
  into v_issue
  from public.tree_issues ti
  where ti.id = p_tree_issue_id;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'issue', to_jsonb(v_issue),
    'events', coalesce((
      select jsonb_agg(to_jsonb(event_row) order by event_row.created_at desc)
      from public.tree_issue_events event_row
      where event_row.tree_issue_id = p_tree_issue_id
    ), '[]'::jsonb),
    'observations', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', observation.id,
          'session_id', observation.session_id,
          'item_id', observation.item_id,
          'tree_issue_id', observation.tree_issue_id,
          'issue_type', observation.issue_type,
          'outcome', observation.outcome,
          'observed_severity', observation.observed_severity,
          'severity_changed', observation.severity_changed,
          'notes', observation.notes,
          'photo_storage_path', observation.photo_storage_path,
          'observed_by_profile_id', observation.observed_by_profile_id,
          'observed_at', observation.observed_at,
          'created_at', observation.created_at
        ) order by observation.observed_at desc
      )
      from public.inspection_issue_observations observation
      where observation.tree_issue_id = p_tree_issue_id
    ), '[]'::jsonb),
    'linked_tasks', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'task_id', linked_task.id,
          'title', linked_task.title,
          'status', linked_task.status,
          'task_type', linked_task.task_type,
          'can_open', private.can_view_task(linked_task.id)
        ) order by linked_task.created_at desc
      )
      from public.tasks linked_task
      where private.task_not_hidden(linked_task.id)
        and (linked_task.related_tree_issue_id = p_tree_issue_id
        or exists (
          select 1
          from public.task_tree_issues work_link
          where work_link.task_id = linked_task.id
            and work_link.tree_issue_id = p_tree_issue_id
        )
        or exists (
          select 1
          from public.tree_issue_events event_link
          where event_link.task_id = linked_task.id
            and event_link.tree_issue_id = p_tree_issue_id
        ))
    ), '[]'::jsonb),
    'evidence', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', photo.id,
          'task_id', photo.task_id,
          'task_activity_log_id', photo.task_activity_log_id,
          'engineer_review_id', photo.engineer_review_id,
          'storage_bucket_id', photo.storage_bucket_id,
          'storage_path', photo.storage_path,
          'photo_type', photo.photo_type,
          'caption', photo.caption,
          'uploaded_by_profile_id', photo.uploaded_by_profile_id,
          'taken_at', photo.taken_at,
          'created_at', photo.created_at
        ) order by photo.created_at
      )
      from public.task_photos photo
      join public.tasks photo_task on photo_task.id = photo.task_id
      left join public.task_activity_log photo_activity
        on photo_activity.id = photo.task_activity_log_id
      where private.task_not_hidden(photo.task_id)
        and (photo_activity.metadata ->> 'tree_issue_id' = p_tree_issue_id::text
        or (
          (
            photo_task.related_tree_issue_id = p_tree_issue_id
            or exists (
              select 1
              from public.task_tree_issues photo_link
              where photo_link.task_id = photo.task_id
                and photo_link.tree_issue_id = p_tree_issue_id
            )
          )
          and not exists (
            select 1
            from public.task_tree_issues other_photo_link
            where other_photo_link.task_id = photo.task_id
              and other_photo_link.tree_issue_id <> p_tree_issue_id
          )
        ))
    ), '[]'::jsonb)
  );
end;
$function$;

-- ------------------------------------------------------------
-- Notification texts: task_cancelled and task_restored added.
-- ------------------------------------------------------------

create or replace function private.notification_text(p_kind text, p_data jsonb, p_language text)
 RETURNS TABLE(title text, body text)
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO ''
AS $function$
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
    when 'palm_weevil' then
      case when v_ar then 'سوسة النخيل' else 'Palm weevil' end
    when 'dwarfism' then
      case when v_ar then 'تقزّم' else 'Dwarfism' end
    when 'yellow_leaves' then
      case when v_ar then 'اصفرار الأوراق' else 'Yellow leaves' end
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
    when 'task_cancelled' then
      title := '🚫 ' || case when v_ar
        then 'أُلغيت المهمة: ' else 'Task cancelled: ' end || v_title;
      body := coalesce(nullif(p_data ->> 'reason', ''), case when v_ar
        then 'لا داعي للعمل عليها.' else 'No need to work on it.' end);
    when 'task_restored' then
      title := v_emoji || ' ' || case when v_ar
        then 'عادت المهمة: ' else 'Task back on: ' end || v_title;
      body := case when v_ar
        then 'المهمة نشطة مرة أخرى.' else 'This task is active again.' end;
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
$function$;

-- Cancelled -> the people on the task (unless it is part of a delete).
-- Restored -> the people on the task.
create or replace function private.notify_task_activity()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_task record;
begin
  if new.action::text not in (
    'reviewed_returned', 'completed', 'flagged_for_review',
    'cancelled', 'commented'
  ) then
    return null;
  end if;

  select t.id, t.farm_id, t.title, t.task_type
    into v_task
  from public.tasks t
  where t.id = new.task_id;
  if not found then
    return null;
  end if;

  if new.action::text = 'reviewed_returned' then
    perform private.notify(
      private.task_assignee_ids(v_task.id),
      v_task.farm_id,
      'task_returned',
      jsonb_build_object(
        'title', v_task.title,
        'task_type', v_task.task_type,
        'note', new.note
      ),
      p_task_id => v_task.id,
      p_dedupe_key => 'task_returned:' || new.id
    );
  elsif new.action::text = 'cancelled' then
    if coalesce((new.metadata ->> 'silent')::boolean, false) then
      return null;
    end if;
    perform private.notify(
      private.task_assignee_ids(v_task.id),
      v_task.farm_id,
      'task_cancelled',
      jsonb_build_object(
        'title', v_task.title,
        'task_type', v_task.task_type,
        'reason', new.note
      ),
      p_task_id => v_task.id,
      p_dedupe_key => 'task_cancelled:' || new.id
    );
  elsif new.action::text = 'commented' then
    if new.metadata ->> 'event' is distinct from 'restored' then
      return null;
    end if;
    perform private.notify(
      private.task_assignee_ids(v_task.id),
      v_task.farm_id,
      'task_restored',
      jsonb_build_object(
        'title', v_task.title,
        'task_type', v_task.task_type
      ),
      p_task_id => v_task.id,
      p_dedupe_key => 'task_restored:' || new.id
    );
  elsif new.new_status::text = 'needs_engineer_review' then
    perform private.notify(
      private.farm_manager_ids(v_task.farm_id),
      v_task.farm_id,
      'task_needs_review',
      jsonb_build_object(
        'title', v_task.title,
        'task_type', v_task.task_type
      ),
      p_task_id => v_task.id,
      p_dedupe_key => 'task_needs_review:' || new.id
    );
  end if;
  return null;
end;
$$;

-- ------------------------------------------------------------
-- The one cancel step, used by cancel_tasks, delete_tasks and the
-- inspection cancel. The caller checks the role and locks the task.
-- ------------------------------------------------------------

create or replace function private.cancel_task_core(
  p_task_id uuid,
  p_actor_id uuid,
  p_reason text,
  p_silent boolean default false
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_task public.tasks%rowtype;
begin
  select * into v_task
  from public.tasks
  where id = p_task_id
  for update;

  if not found then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;

  if v_task.status::text not in ('draft', 'assigned', 'in_progress', 'returned') then
    raise exception 'Only tasks that are not done can be cancelled'
      using errcode = '23514';
  end if;

  if exists (
    select 1 from public.inspection_sessions ins
    where ins.task_id = p_task_id and ins.status = 'submitted'
  ) then
    raise exception 'A submitted inspection cannot be cancelled'
      using errcode = '23514';
  end if;

  update public.inspection_sessions
  set
    cancelled_from_status = status,
    status = 'cancelled',
    paused_at = null,
    revision = revision + 1
  where task_id = p_task_id
    and status in ('not_started', 'in_progress', 'paused');

  update public.tasks
  set
    cancelled_from_status = v_task.status,
    status = 'cancelled',
    cancelled_by_profile_id = p_actor_id,
    cancelled_at = now(),
    cancellation_reason = p_reason
  where id = p_task_id;

  -- The task's issues become free for another fix task.
  update public.tree_issue_claims
  set is_active = false, released_at = now(), release_note = 'Task cancelled'
  where task_id = p_task_id
    and is_active = true;

  update public.tree_issues
  set linked_task_id = null
  where linked_task_id = p_task_id;

  update public.weed_follow_up_chains
  set stopped_at = now(), stopped_reason = 'cancelled',
      stopped_by_profile_id = p_actor_id
  where last_task_id = p_task_id
    and stopped_at is null;

  -- Reminders and pushes still waiting for this task are not sent.
  update public.notifications
  set push_due_at = null
  where task_id = p_task_id
    and pushed_at is null
    and push_due_at is not null;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, old_status, new_status, note, metadata
  ) values (
    p_task_id, p_actor_id, 'cancelled', v_task.status, 'cancelled', p_reason,
    jsonb_build_object('event', 'cancelled', 'silent', p_silent)
  );
end;
$$;

revoke all on function private.cancel_task_core(uuid, uuid, text, boolean)
  from public, anon, authenticated;

-- Checks a list of task ids: not empty, at most 100, all on one farm.
-- Returns that farm.
create or replace function private.farm_of_tasks(p_task_ids uuid[])
returns uuid
language plpgsql
stable security definer
set search_path = ''
as $$
declare
  v_count integer;
  v_farms integer;
  v_farm_id uuid;
begin
  if p_task_ids is null or cardinality(p_task_ids) = 0 then
    raise exception 'Choose at least one task'
      using errcode = '22023';
  end if;
  if cardinality(p_task_ids) > 100 then
    raise exception 'Choose at most 100 tasks at a time'
      using errcode = '22023';
  end if;

  select count(*), count(distinct t.farm_id), min(t.farm_id::text)::uuid
  into v_count, v_farms, v_farm_id
  from public.tasks t
  where t.id = any (p_task_ids);

  if v_count <> (select count(distinct id) from unnest(p_task_ids) as id) then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;
  if v_farms <> 1 then
    raise exception 'All tasks must be on the same farm'
      using errcode = '22023';
  end if;
  return v_farm_id;
end;
$$;

revoke all on function private.farm_of_tasks(uuid[])
  from public, anon, authenticated;

create or replace function private.clean_reason(p_reason text)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_reason text := nullif(btrim(p_reason), '');
begin
  if v_reason is null then
    raise exception 'A reason is required'
      using errcode = '22023';
  end if;
  if char_length(v_reason) > 500 then
    raise exception 'The reason can be at most 500 characters'
      using errcode = '22023';
  end if;
  return v_reason;
end;
$$;

-- ------------------------------------------------------------
-- cancel_tasks: owner or agricultural engineer.
-- ------------------------------------------------------------

create or replace function public.cancel_tasks(
  p_task_ids uuid[],
  p_reason text,
  p_op_id uuid default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_reason text;
  v_task record;
  v_count integer := 0;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  v_farm_id := private.farm_of_tasks(p_task_ids);

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can cancel tasks'
      using errcode = '42501';
  end if;

  v_reason := private.clean_reason(p_reason);

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then
      return 0;  -- already applied
    end if;
  end if;

  for v_task in
    select t.id, t.deleted_at
    from public.tasks t
    where t.id = any (p_task_ids)
    order by t.id
    for update
  loop
    if v_task.deleted_at is not null then
      raise exception 'A deleted task cannot be cancelled'
        using errcode = '23514';
    end if;
    perform private.cancel_task_core(v_task.id, v_actor_id, v_reason, false);
    v_count := v_count + 1;
  end loop;

  return v_count;
end;
$$;

-- ------------------------------------------------------------
-- delete_tasks: owner only. Cancels what is not cancelled yet (without
-- notices, since the task is about to disappear for its people), then
-- marks every task deleted.
-- ------------------------------------------------------------

create or replace function public.delete_tasks(
  p_task_ids uuid[],
  p_reason text,
  p_op_id uuid default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_reason text;
  v_task record;
  v_count integer := 0;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  v_farm_id := private.farm_of_tasks(p_task_ids);

  if not private.is_farm_owner(v_farm_id) then
    raise exception 'Only the owner can delete tasks'
      using errcode = '42501';
  end if;

  v_reason := private.clean_reason(p_reason);

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then
      return 0;  -- already applied
    end if;
  end if;

  for v_task in
    select t.id, t.status, t.deleted_at
    from public.tasks t
    where t.id = any (p_task_ids)
    order by t.id
    for update
  loop
    if v_task.deleted_at is not null then
      raise exception 'This task is already deleted'
        using errcode = '23514';
    end if;

    if v_task.status::text <> 'cancelled' then
      perform private.cancel_task_core(v_task.id, v_actor_id, v_reason, true);
    end if;

    update public.tasks
    set
      deleted_at = now(),
      deleted_by_profile_id = v_actor_id,
      deletion_reason = v_reason
    where id = v_task.id;

    update public.notifications
    set push_due_at = null
    where task_id = v_task.id
      and pushed_at is null
      and push_due_at is not null;

    insert into public.task_activity_log (
      task_id, actor_profile_id, action, old_status, new_status, note, metadata
    ) values (
      v_task.id, v_actor_id, 'cancelled', 'cancelled', 'cancelled', v_reason,
      jsonb_build_object('event', 'deleted', 'silent', true)
    );

    v_count := v_count + 1;
  end loop;

  return v_count;
end;
$$;

-- ------------------------------------------------------------
-- restore_task: the owner, any cancelled or deleted task. The engineer, a
-- task they cancelled in the last 10 minutes and nobody deleted (the app's
-- Undo button).
-- Returns the status the task went back to and how many of its issues
-- could not be given back to it because another task took them meanwhile.
-- ------------------------------------------------------------

create or replace function public.restore_task(
  p_task_id uuid,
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
  v_status public.task_status;
  v_link record;
  v_claimer uuid;
  v_not_reclaimed integer := 0;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select * into v_task
  from public.tasks
  where id = p_task_id
  for update;

  if not found then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;

  if not (
    private.is_farm_owner(v_task.farm_id)
    or (
      private.is_operational_manager(v_task.farm_id)
      and v_task.deleted_at is null
      and v_task.cancelled_by_profile_id = v_actor_id
      and v_task.cancelled_at > now() - interval '10 minutes'
    )
  ) then
    raise exception 'Only the owner can restore this task'
      using errcode = '42501';
  end if;

  if v_task.status::text <> 'cancelled' then
    raise exception 'Only a cancelled task can be restored'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then
      return jsonb_build_object('status', v_task.status, 'issues_not_restored', 0);
    end if;
  end if;

  -- Tasks cancelled before this migration have no saved status.
  v_status := coalesce(
    v_task.cancelled_from_status,
    case
      when exists (
        select 1 from public.task_assignments ta
        where ta.task_id = p_task_id and ta.is_active = true
      ) then 'assigned'::public.task_status
      else 'draft'::public.task_status
    end
  );

  -- An inspection that was running goes back paused, since nobody is in it.
  update public.inspection_sessions
  set
    status = case coalesce(cancelled_from_status, 'not_started')
      when 'in_progress' then 'paused'::public.inspection_session_status
      else coalesce(cancelled_from_status, 'not_started')
    end,
    paused_at = case
      when coalesce(cancelled_from_status, 'not_started')
        in ('in_progress', 'paused') then now()
      else null
    end,
    cancelled_from_status = null,
    revision = revision + 1
  where task_id = p_task_id
    and status = 'cancelled';

  update public.tasks
  set
    status = v_status,
    cancelled_from_status = null,
    cancelled_by_profile_id = null,
    cancelled_at = null,
    cancellation_reason = null,
    deleted_at = null,
    deleted_by_profile_id = null,
    deletion_reason = null
  where id = p_task_id;

  -- Give the task back the issues it held, unless another task took them.
  for v_link in
    select tti.tree_issue_id, ti.status as issue_status, ti.farm_id
    from public.task_tree_issues tti
    join public.tree_issues ti on ti.id = tti.tree_issue_id
    where tti.task_id = p_task_id
      and exists (
        select 1 from public.tree_issue_claims c
        where c.task_id = p_task_id
          and c.tree_issue_id = tti.tree_issue_id
          and c.release_note = 'Task cancelled'
      )
  loop
    if v_link.issue_status::text = 'open'
      and not exists (
        select 1 from public.tree_issue_claims c
        where c.tree_issue_id = v_link.tree_issue_id and c.is_active = true
      ) then
      select c.claimed_by_profile_id into v_claimer
      from public.tree_issue_claims c
      where c.task_id = p_task_id
        and c.tree_issue_id = v_link.tree_issue_id
      order by c.released_at desc nulls last
      limit 1;

      insert into public.tree_issue_claims (
        farm_id, tree_issue_id, task_id, claimed_by_profile_id
      ) values (
        v_link.farm_id, v_link.tree_issue_id, p_task_id,
        coalesce(v_claimer, v_actor_id)
      );

      update public.tree_issues
      set linked_task_id = p_task_id
      where id = v_link.tree_issue_id
        and linked_task_id is null;
    else
      v_not_reclaimed := v_not_reclaimed + 1;
    end if;
  end loop;

  update public.weed_follow_up_chains
  set stopped_at = null, stopped_reason = null, stopped_by_profile_id = null
  where last_task_id = p_task_id
    and stopped_reason = 'cancelled';

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, old_status, new_status, note, metadata
  ) values (
    p_task_id, v_actor_id, 'commented', 'cancelled', v_status, 'Task restored',
    jsonb_build_object(
      'event', 'restored',
      'was_deleted', v_task.deleted_at is not null,
      'issues_not_restored', v_not_reclaimed
    )
  );

  return jsonb_build_object(
    'status', v_status,
    'issues_not_restored', v_not_reclaimed
  );
end;
$$;

revoke all on function public.cancel_tasks(uuid[], text, uuid) from public, anon;
revoke all on function public.delete_tasks(uuid[], text, uuid) from public, anon;
revoke all on function public.restore_task(uuid, uuid) from public, anon;
grant execute on function public.cancel_tasks(uuid[], text, uuid) to authenticated;
grant execute on function public.delete_tasks(uuid[], text, uuid) to authenticated;
grant execute on function public.restore_task(uuid, uuid) to authenticated;

-- The inspection cancel now uses the same cancel step.
create or replace function public.set_inspection_session_status(p_session_id uuid, p_status inspection_session_status, p_op_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

  if p_status = 'cancelled' then
    if not private.is_operational_manager(v_session.farm_id) then
      raise exception 'Only a manager can cancel an inspection'
        using errcode = '42501';
    end if;
  elsif v_session.inspector_profile_id <> v_actor_id then
    raise exception 'Only the assigned inspector can change inspection progress'
      using errcode = '42501';
  end if;

  if not (
    (v_session.status = 'not_started' and p_status = 'in_progress')
    or (v_session.status = 'in_progress' and p_status = 'paused')
    or (v_session.status = 'paused' and p_status = 'in_progress')
    or (v_session.status in ('not_started', 'in_progress', 'paused')
        and p_status = 'cancelled')
  ) then
    raise exception 'Invalid inspection session status transition'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  -- Cancelling the inspection cancels its task, the same way the Cancel
  -- task button does (cancel_task_core also cancels the inspection).
  if p_status = 'cancelled' then
    perform private.cancel_task_core(
      v_session.task_id, v_actor_id, 'Inspection cancelled', false
    );
    return;
  end if;

  update public.inspection_sessions
  set
    status = p_status,
    started_at = case
      when p_status = 'in_progress' then coalesce(started_at, now())
      else started_at
    end,
    paused_at = case when p_status = 'paused' then now() else null end,
    revision = revision + 1
  where id = p_session_id;

  if p_status = 'in_progress' then
    select status into v_task_status
    from public.tasks where id = v_session.task_id for update;

    if v_task_status in ('assigned', 'returned') then
      update public.tasks set status = 'in_progress'
      where id = v_session.task_id;

      insert into public.task_activity_log (
        task_id, actor_profile_id, action, old_status, new_status
      ) values (
        v_session.task_id, v_actor_id, 'started', v_task_status, 'in_progress'
      );
    end if;
  end if;
end;
$function$;
