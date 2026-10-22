-- Palm weevil, part 2 (PALM_ICONS_PLAN.md in the app repo, owner decisions
-- 2026-10-22):
--   * an open palm weevil issue makes the tree "weevil_infested", and it
--     outranks every other health issue on the tree, whatever the severity;
--   * a fix task for it is pest control;
--   * notifications name it;
--   * the open "tree damage" issues become "pest or disease" (owner
--     decision); the tree_issues trigger then sets their trees to diseased.
--     "tree_damage" stays in the enum for closed history; the app no longer
--     offers it.
-- Apply before the app that reads the new values.

create or replace function private.health_status_for_issue(
  p_type public.tree_issue_type
)
returns public.tree_health_status
language sql
immutable
set search_path = ''
as $$
  select case p_type::text
    when 'palm_weevil' then 'weevil_infested'::public.tree_health_status
    when 'pest_or_disease' then 'diseased'::public.tree_health_status
    when 'tree_damage' then 'damaged'::public.tree_health_status
    when 'dwarfism' then 'stunted'::public.tree_health_status
    when 'yellow_leaves' then 'yellowing'::public.tree_health_status
    when 'other' then 'needs_engineer_review'::public.tree_health_status
    else null
  end;
$$;

-- As in 20261019160100, with palm weevil first.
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
    (ti.issue_type::text = 'palm_weevil') desc,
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

create or replace function private.task_type_for_tree_issue(
  p_issue_type public.tree_issue_type
)
returns public.task_type
language sql
immutable
set search_path = ''
as $$
  select case p_issue_type
    when 'insufficient_irrigation'
      then 'irrigation'::public.task_type
    when 'excess_irrigation'
      then 'irrigation'::public.task_type
    when 'clogged_dripper'
      then 'dripper_maintenance'::public.task_type
    when 'leak_or_dripper_damage'
      then 'dripper_maintenance'::public.task_type
    when 'harmful_weed'
      then 'harmful_weed_control'::public.task_type
    when 'pest_or_disease'
      then 'pest_control'::public.task_type
    when 'palm_weevil'
      then 'pest_control'::public.task_type
    when 'dwarfism'
      then 'engineer_review'::public.task_type
    when 'yellow_leaves'
      then 'engineer_review'::public.task_type
    else 'general'::public.task_type
  end;
$$;

-- Notification texts, as live on 2026-10-22, with palm weevil added.
CREATE OR REPLACE FUNCTION private.notification_text(p_kind text, p_data jsonb, p_language text)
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

-- The open "tree damage" issues become "pest or disease".
update public.tree_issues
set issue_type = 'pest_or_disease',
    updated_at = now()
where issue_type = 'tree_damage'
  and status in ('open', 'in_review');
