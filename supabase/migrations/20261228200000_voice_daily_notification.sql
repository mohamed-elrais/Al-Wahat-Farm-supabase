-- Voice assistant: the owner's daily summary as a normal notification,
-- 2026-12-28.
--
-- The owner decided (Dec 28) that the day's voice summary comes as an
-- ordinary farm-app notification. Once a day, at 20:00 Cairo, each active
-- owner of a farm where anyone used the voice assistant that day gets one
-- 'voice_summary' row in public.notifications. Like every other row, it shows
-- in the app's bell and goes out as a web push through the existing
-- private.dispatch_pushes (push subscriptions, quiet hours, languages).
--
-- Why 20:00 and not 21:00: quiet hours are 21:00-06:00 Cairo (owner's
-- decision, 2026-10-16), so a 21:00 push would wait until 06:00 the next
-- morning. Change V_HOUR in private.run_voice_summary to move it.
--
-- data: {date, people, requests, changes, failed, details}. details is a
-- plain Arabic list, one block per person: their request count, then each
-- change they confirmed with the green button ("سحب ٣ كوع ... من المخزن").
-- It is built from voice_log and voice_pending_actions only, with no model
-- call. The app shows details under the line in the bell.

alter table public.notifications
  drop constraint notifications_kind_check;

alter table public.notifications
  add constraint notifications_kind_check check (kind = any (array[
    'task_assigned', 'task_returned', 'task_needs_review', 'issue_reported',
    'stock_skipped', 'stock_low', 'task_reminder', 'daily_tasks',
    'daily_summary', 'people_not_started', 'issues_unhandled',
    'line_problem', 'sections_not_checked', 'task_cancelled',
    'task_restored', 'voice_summary'
  ]::text[]));

-- A confirmed change's spoken offer ("هسحب ٣ كوع ...، موافق؟") as a done line
-- ("سحب ٣ كوع ..."). An item with no photo has its name said twice in the
-- offer; the list says it once.
create or replace function private.voice_change_line(p_summary text)
returns text
language sql
immutable
set search_path = ''
as $$
  select btrim(
    regexp_replace(
      regexp_replace(
        regexp_replace(
          regexp_replace(
            regexp_replace(
              regexp_replace(coalesce(p_summary, ''), '\s*موافق؟\s*$', ''),
              '^هسحب ', 'سحب '),
            '^هضيف ', 'ضاف '),
          '^هبدأ ', 'بدأ '),
        '^هخلّص ', 'خلّص '),
      '([^،]+)، \1،', '\1')
  );
$$;

-- Writes the day's voice summary for each farm's owners. Returns the number
-- of notification rows written (0 when nobody used the assistant, or when
-- it already ran for that day).
create or replace function private.notify_voice_summary(p_day date)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer := 0;
  rec record;
  v_owners uuid[];
begin
  for rec in
    with people as (
      select l.farm_id, l.user_id,
             count(*) filter (where l.outcome <> 'limited') as requests
      from public.voice_log l
      where l.farm_day = p_day
      group by l.farm_id, l.user_id
    ),
    changes as (
      select a.farm_id, a.user_id,
             count(*) filter (where a.status = 'confirmed') as confirmed,
             count(*) filter (where a.status = 'failed') as failed,
             string_agg(
               '- ' || private.voice_change_line(a.summary),
               E'\n' order by a.decided_at
             ) filter (where a.status = 'confirmed') as lines
      from public.voice_pending_actions a
      join public.farms f on f.id = a.farm_id
      where a.status in ('confirmed', 'failed')
        and (a.decided_at at time zone coalesce(f.timezone, 'Africa/Cairo'))::date = p_day
      group by a.farm_id, a.user_id
    ),
    per_person as (
      select p.farm_id, p.user_id, p.requests,
             coalesce(c.confirmed, 0) as confirmed,
             coalesce(c.failed, 0) as failed,
             c.lines,
             coalesce(nullif(split_part(btrim(pr.full_name), ' ', 1), ''), '؟') as name
      from people p
      left join changes c on c.farm_id = p.farm_id and c.user_id = p.user_id
      left join public.profiles pr on pr.id = p.user_id
      where p.requests > 0 or coalesce(c.confirmed, 0) + coalesce(c.failed, 0) > 0
    )
    select farm_id,
           count(*) as people,
           sum(requests) as requests,
           sum(confirmed) as changes,
           sum(failed) as failed,
           string_agg(
             name || ': ' || requests || ' طلب'
               || case when confirmed > 0 then '، ' || confirmed || ' تغيير' else '' end
               || case when failed > 0 then '، ' || failed || ' ما اتسجلش' else '' end
               || coalesce(E'\n' || lines, ''),
             E'\n\n' order by confirmed desc, requests desc, name
           ) as details
    from per_person
    group by farm_id
  loop
    select coalesce(array_agg(distinct fm.profile_id), '{}') into v_owners
    from public.farm_memberships fm
    join public.profiles p on p.id = fm.profile_id
    where fm.farm_id = rec.farm_id
      and fm.is_active
      and p.is_active
      and fm.role::text = 'owner';

    v_count := v_count + private.notify(
      v_owners,
      rec.farm_id,
      'voice_summary',
      jsonb_build_object(
        'date', p_day,
        'people', rec.people,
        'requests', rec.requests,
        'changes', rec.changes,
        'failed', rec.failed,
        'details', left(rec.details, 3000)
      ),
      p_dedupe_key => 'voice_summary:' || p_day
    );
  end loop;
  return v_count;
end;
$$;

-- Run hourly; writes the summary in the 20:00 Cairo hour.
create or replace function private.run_voice_summary(
  p_now timestamptz default now()
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  V_HOUR constant integer := 20;
  v_local timestamp := p_now at time zone 'Africa/Cairo';
begin
  if extract(hour from v_local)::integer <> V_HOUR then
    return 0;
  end if;
  return private.notify_voice_summary(v_local::date);
end;
$$;

revoke all on function private.voice_change_line(text) from public, anon, authenticated;
revoke all on function private.notify_voice_summary(date) from public, anon, authenticated;
revoke all on function private.run_voice_summary(timestamptz) from public, anon, authenticated;

select cron.schedule(
  'al_wahat_voice_summary_hourly',
  '10 * * * *',
  'select private.run_voice_summary()'
);

-- Notification texts: voice_summary added.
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
    when 'voice_summary' then
      title := '🎙️ ' || case when v_ar
        then 'المساعد الصوتي النهارده' else 'Voice assistant today' end;
      body := case when v_ar
        then coalesce(p_data ->> 'changes', '0') || ' تغيير · '
          || coalesce(p_data ->> 'requests', '0') || ' طلب من '
          || coalesce(p_data ->> 'people', '0') || ' أشخاص. اضغط للتفاصيل.'
        else coalesce(p_data ->> 'changes', '0') || ' changes · '
          || coalesce(p_data ->> 'requests', '0') || ' requests from '
          || coalesce(p_data ->> 'people', '0') || ' people. Tap for details.'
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
