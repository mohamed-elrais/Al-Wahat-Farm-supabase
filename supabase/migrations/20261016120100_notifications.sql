-- Notifications (NOTIFICATIONS_PLAN.md in the app repo).
--
-- Layer 1: one public.notifications row per person per event, written by the
-- database (triggers here, plus the hourly job for summaries and reminders).
-- The app's bell lists a person's own rows.
--
-- Layer 2: rows with push_due_at are sent as web pushes by
-- private.dispatch_pushes(). It posts them, with each person's devices from
-- public.push_subscriptions, to the app's /api/push/send function through
-- pg_net. The send URL and the shared secret live in Vault ('push_send_url',
-- 'push_send_secret'); without them nothing is sent.
--
-- Owner decisions (2026-10-16): quiet hours 21:00-06:00 Cairo (urgent issues
-- still push); workers get one 06:00 summary of the day's tasks; managers get
-- completed tasks in an 18:00 daily summary, not one push per task.

-- ------------------------------------------------------------
-- Tables
-- ------------------------------------------------------------

create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references public.farms (id) on delete cascade,
  profile_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null check (kind in (
    'task_assigned',
    'task_returned',
    'task_needs_review',
    'issue_reported',
    'stock_skipped',
    'stock_low',
    'task_reminder',
    'daily_tasks',
    'daily_summary'
  )),
  task_id uuid references public.tasks (id) on delete cascade,
  tree_issue_id uuid references public.tree_issues (id) on delete cascade,
  operation_plan_id uuid references public.operation_plans (id)
    on delete cascade,
  inventory_item_id uuid references public.inventory_items (id)
    on delete cascade,
  -- What the app needs to write the line in the reader's language
  -- (task title and type, issue type and severity, counts, ...).
  data jsonb not null default '{}'::jsonb,
  urgent boolean not null default false,
  -- One row per person per event: a repeat with the same key is ignored.
  dedupe_key text,
  push_due_at timestamptz,
  pushed_at timestamptz,
  read_at timestamptz,
  created_at timestamptz not null default now()
);

comment on table public.notifications is
  'One row per person per event; written only by the database. See NOTIFICATIONS_PLAN.md.';

create index notifications_profile_created_idx
  on public.notifications (profile_id, created_at desc);
create unique index notifications_dedupe_idx
  on public.notifications (profile_id, dedupe_key)
  where dedupe_key is not null;
create index notifications_push_due_idx
  on public.notifications (push_due_at)
  where pushed_at is null and push_due_at is not null;

alter table public.notifications enable row level security;

create policy "people read their own notifications"
  on public.notifications
  for select
  to authenticated
  using (profile_id = (select auth.uid()));

revoke all on public.notifications from anon, authenticated;
grant select on public.notifications to authenticated;

create table public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  -- The app's language on that device when it subscribed ('en' | 'ar').
  language text check (language in ('en', 'ar')),
  user_agent text,
  created_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

create index push_subscriptions_profile_idx
  on public.push_subscriptions (profile_id);

alter table public.push_subscriptions enable row level security;

create policy "people read their own push subscriptions"
  on public.push_subscriptions
  for select
  to authenticated
  using (profile_id = (select auth.uid()));

revoke all on public.push_subscriptions from anon, authenticated;
grant select on public.push_subscriptions to authenticated;

-- pg_net request ids, so the hourly job can read each response and delete
-- subscriptions the push services reported as gone.
create table private.push_requests (
  request_id bigint primary key,
  created_at timestamptz not null default now()
);

alter table public.profiles
  add column preferred_language text
    check (preferred_language in ('en', 'ar'));

-- ------------------------------------------------------------
-- Helpers
-- ------------------------------------------------------------

-- When a push may go out: now, or 06:00 Cairo when it is quiet hours
-- (21:00-06:00). Urgent pushes go now. Null means inbox only.
create or replace function private.push_due_at(
  p_urgent boolean,
  p_push boolean
)
returns timestamptz
language sql
stable
set search_path = ''
as $$
  select case
    when not p_push then null
    when p_urgent then now()
    when (now() at time zone 'Africa/Cairo')::time >= time '21:00'
      then ((now() at time zone 'Africa/Cairo')::date + 1 + time '06:00')
        at time zone 'Africa/Cairo'
    when (now() at time zone 'Africa/Cairo')::time < time '06:00'
      then ((now() at time zone 'Africa/Cairo')::date + time '06:00')
        at time zone 'Africa/Cairo'
    else now()
  end;
$$;

-- Active owners and agricultural engineers of a farm.
create or replace function private.farm_manager_ids(p_farm_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct fm.profile_id), '{}')
  from public.farm_memberships fm
  join public.profiles p on p.id = fm.profile_id
  where fm.farm_id = p_farm_id
    and fm.is_active
    and p.is_active
    and fm.role::text in ('owner', 'agricultural_engineer');
$$;

-- Active people assigned to a task.
create or replace function private.task_assignee_ids(p_task_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(distinct ta.assignee_profile_id), '{}')
  from public.task_assignments ta
  join public.profiles p on p.id = ta.assignee_profile_id
  where ta.task_id = p_task_id
    and ta.is_active
    and p.is_active;
$$;

-- Writes one row per person, never to the person who caused the event.
create or replace function private.notify(
  p_profile_ids uuid[],
  p_farm_id uuid,
  p_kind text,
  p_data jsonb,
  p_task_id uuid default null,
  p_tree_issue_id uuid default null,
  p_operation_plan_id uuid default null,
  p_inventory_item_id uuid default null,
  p_urgent boolean default false,
  p_push boolean default true,
  p_dedupe_key text default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  insert into public.notifications (
    farm_id, profile_id, kind, task_id, tree_issue_id, operation_plan_id,
    inventory_item_id, data, urgent, dedupe_key, push_due_at
  )
  select
    p_farm_id, person, p_kind, p_task_id, p_tree_issue_id,
    p_operation_plan_id, p_inventory_item_id, coalesce(p_data, '{}'::jsonb),
    p_urgent, p_dedupe_key, private.push_due_at(p_urgent, p_push)
  from unnest(coalesce(p_profile_ids, '{}')) as person
  where person is distinct from auth.uid()
  on conflict (profile_id, dedupe_key) where dedupe_key is not null
  do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- The push text, in English or Arabic. The app writes its own inbox lines
-- from kind + data (with icons); this is only for the phone's notification.
create or replace function private.notification_text(
  p_kind text,
  p_data jsonb,
  p_language text
)
returns table (title text, body text)
language plpgsql
immutable
set search_path = ''
as $$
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
        else coalesce(p_data ->> 'completed', '0') || ' tasks done · '
          || coalesce(p_data ->> 'issues', '0') || ' new issues · '
          || coalesce(p_data ->> 'review', '0') || ' waiting for review'
      end;
    else
      title := case when v_ar then 'الواحات' else 'Al Wahat' end;
      body := '';
  end case;
  return next;
end;
$$;

-- Sends the pushes that are due: one HTTP call with every message.
create or replace function private.dispatch_pushes()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
  v_messages jsonb;
  v_url text;
  v_secret text;
  v_request bigint;
begin
  select array_agg(q.id) into v_ids
  from (
    select n.id
    from public.notifications n
    where n.pushed_at is null
      and n.push_due_at is not null
      and n.push_due_at <= now()
    order by n.push_due_at
    limit 200
    for update skip locked
  ) as q;

  if v_ids is null then
    return 0;
  end if;

  update public.notifications
  set pushed_at = now()
  where id = any (v_ids);

  select coalesce(jsonb_agg(jsonb_build_object(
    'endpoint', s.endpoint,
    'p256dh', s.p256dh,
    'auth', s.auth,
    'title', t.title,
    'body', t.body,
    'url', case
      when n.task_id is not null then '/#/tasks/' || n.task_id
      when n.tree_issue_id is not null then '/#/issues/' || n.tree_issue_id
      when n.operation_plan_id is not null
        then '/#/more/schedules/' || n.operation_plan_id
      when n.inventory_item_id is not null
        then '/#/more/inventory/item/' || n.inventory_item_id
      when n.kind = 'daily_tasks' then '/#/tasks'
      else '/#/more/notifications'
    end,
    'tag', n.kind || ':' || coalesce(
      n.task_id, n.tree_issue_id, n.operation_plan_id, n.inventory_item_id,
      n.id
    )::text,
    'urgent', n.urgent
  )), '[]'::jsonb)
  into v_messages
  from public.notifications n
  join public.push_subscriptions s on s.profile_id = n.profile_id
  left join public.profiles p on p.id = n.profile_id
  cross join lateral private.notification_text(
    n.kind,
    n.data,
    coalesce(s.language, p.preferred_language, 'ar')
  ) as t
  where n.id = any (v_ids);

  if jsonb_array_length(v_messages) = 0 then
    return 0;
  end if;

  select decrypted_secret into v_url
  from vault.decrypted_secrets
  where name = 'push_send_url';
  select decrypted_secret into v_secret
  from vault.decrypted_secrets
  where name = 'push_send_secret';
  if v_url is null or v_secret is null then
    return 0;
  end if;

  select net.http_post(
    url := v_url,
    body := jsonb_build_object('messages', v_messages),
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || v_secret
    ),
    timeout_milliseconds := 20000
  ) into v_request;

  insert into private.push_requests (request_id) values (v_request)
  on conflict do nothing;

  return jsonb_array_length(v_messages);
end;
$$;

-- Deletes subscriptions the push services reported as gone (the send
-- function answers {"gone": [endpoint, ...]}), then forgets old requests.
create or replace function private.prune_push_subscriptions()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_deleted integer := 0;
begin
  with responses as (
    select r.content
    from private.push_requests pr
    join net._http_response r on r.id = pr.request_id
    where r.status_code = 200
  ),
  gone as (
    select jsonb_array_elements_text(
      coalesce(nullif(content, '')::jsonb -> 'gone', '[]'::jsonb)
    ) as endpoint
    from responses
  )
  delete from public.push_subscriptions s
  using gone
  where s.endpoint = gone.endpoint;
  get diagnostics v_deleted = row_count;

  delete from private.push_requests pr
  where exists (select 1 from net._http_response r where r.id = pr.request_id)
    or pr.created_at < now() - interval '1 day';

  return v_deleted;
end;
$$;

-- Sends what is due right after rows are added (inside the same
-- transaction; pg_net only sends once it commits).
create or replace function private.dispatch_pushes_after_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.dispatch_pushes();
  return null;
end;
$$;

create trigger notifications_dispatch_pushes
  after insert on public.notifications
  for each statement
  execute function private.dispatch_pushes_after_insert();

-- ------------------------------------------------------------
-- Events that notify right away
-- ------------------------------------------------------------

-- A task assigned to you by someone else. Tasks made by a schedule are left
-- to the 06:00 summary: their assignments are written in the same
-- transaction that creates the task (same now()).
create or replace function private.notify_task_assigned()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_task record;
begin
  if not new.is_active
    or (tg_op = 'UPDATE' and old.is_active)
    or new.assignee_profile_id = new.assigned_by_profile_id then
    return null;
  end if;

  select t.id, t.farm_id, t.title, t.task_type, t.status, t.scheduled_for,
         t.instructions, t.created_at
    into v_task
  from public.tasks t
  where t.id = new.task_id;

  if not found
    or v_task.status::text in ('completed', 'approved', 'cancelled')
    or (v_task.instructions ? 'operation_plan_id'
        and new.assigned_at = v_task.created_at) then
    return null;
  end if;

  perform private.notify(
    array[new.assignee_profile_id],
    v_task.farm_id,
    'task_assigned',
    jsonb_build_object(
      'title', v_task.title,
      'task_type', v_task.task_type,
      'scheduled_for', v_task.scheduled_for
    ),
    p_task_id => v_task.id,
    p_dedupe_key => 'task_assigned:' || v_task.id
  );
  return null;
end;
$$;

create trigger task_assignments_notify
  after insert or update of is_active on public.task_assignments
  for each row
  execute function private.notify_task_assigned();

-- Returned by the engineer -> the workers on it.
-- Finished and waiting for review -> owners and engineer.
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
    'reviewed_returned', 'completed', 'flagged_for_review'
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

create trigger task_activity_log_notify
  after insert on public.task_activity_log
  for each row
  execute function private.notify_task_activity();

-- A new issue -> owners and engineer. High and urgent push right away (even
-- in quiet hours); low and medium wait for the daily summary.
create or replace function private.notify_issue_reported()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_tree_code text;
  v_urgent boolean := new.severity::text in ('high', 'urgent');
begin
  select tr.tree_code into v_tree_code
  from public.trees tr
  where tr.id = new.tree_id;

  perform private.notify(
    private.farm_manager_ids(new.farm_id),
    new.farm_id,
    'issue_reported',
    jsonb_build_object(
      'issue_type', new.issue_type,
      'severity', new.severity,
      'tree_code', v_tree_code
    ),
    p_tree_issue_id => new.id,
    p_urgent => v_urgent,
    p_push => v_urgent,
    p_dedupe_key => 'issue_reported:' || new.id
  );
  return null;
end;
$$;

create trigger tree_issues_notify
  after insert on public.tree_issues
  for each row
  execute function private.notify_issue_reported();

-- A schedule run skipped for stock -> owners and engineer, once per schedule
-- per day (a run row exists per target).
create or replace function private.notify_stock_skipped()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_plan record;
  v_item_name text;
begin
  if new.blocked_reason is distinct from 'insufficient_stock'
    or (tg_op = 'UPDATE'
        and old.blocked_reason is not distinct from new.blocked_reason) then
    return null;
  end if;

  select op.id, op.farm_id, op.title, op.inventory_item_id
    into v_plan
  from public.operation_plans op
  where op.id = new.operation_plan_id;
  if not found then
    return null;
  end if;

  select i.name into v_item_name
  from public.inventory_items i
  where i.id = v_plan.inventory_item_id;

  perform private.notify(
    private.farm_manager_ids(v_plan.farm_id),
    v_plan.farm_id,
    'stock_skipped',
    jsonb_build_object(
      'plan_title', v_plan.title,
      'item_name', v_item_name,
      'date', new.operation_date
    ),
    p_operation_plan_id => v_plan.id,
    p_inventory_item_id => v_plan.inventory_item_id,
    p_dedupe_key => 'stock_skipped:' || v_plan.id || ':' || new.operation_date
  );
  return null;
end;
$$;

create trigger operation_plan_runs_notify
  after insert or update of blocked_reason on public.operation_plan_runs
  for each row
  execute function private.notify_stock_skipped();

-- A product drops to or below its minimum -> owners and engineer, once per
-- drop (it must rise above the minimum before it can notify again).
create or replace function private.notify_stock_low()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.minimum_stock is null
    or new.quantity > new.minimum_stock
    or not new.is_active
    or (old.minimum_stock is not null and old.quantity <= old.minimum_stock)
  then
    return null;
  end if;

  perform private.notify(
    private.farm_manager_ids(new.farm_id),
    new.farm_id,
    'stock_low',
    jsonb_build_object(
      'item_name', new.name,
      'quantity', trim_scale(round(new.quantity, 2))::text,
      'minimum', trim_scale(round(new.minimum_stock, 2))::text,
      'unit', new.unit
    ),
    p_inventory_item_id => new.id
  );
  return null;
end;
$$;

create trigger inventory_items_notify_low
  after update of quantity, minimum_stock on public.inventory_items
  for each row
  execute function private.notify_stock_low();

-- ------------------------------------------------------------
-- What the app calls
-- ------------------------------------------------------------

create or replace function public.mark_notifications_read(
  p_ids uuid[] default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_count integer;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  update public.notifications
  set read_at = now()
  where profile_id = auth.uid()
    and read_at is null
    and (p_ids is null or id = any (p_ids));
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

create or replace function public.save_push_subscription(
  p_endpoint text,
  p_p256dh text,
  p_auth text,
  p_language text default null,
  p_user_agent text default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;
  if coalesce(p_endpoint, '') !~ '^https://'
    or length(p_endpoint) > 2000
    or coalesce(p_p256dh, '') = ''
    or coalesce(p_auth, '') = '' then
    raise exception 'Invalid push subscription'
      using errcode = '22023';
  end if;

  -- An endpoint belongs to one device; a new sign-in on it takes it over.
  insert into public.push_subscriptions (
    profile_id, endpoint, p256dh, auth, language, user_agent
  )
  values (
    auth.uid(), p_endpoint, p_p256dh, p_auth,
    case when p_language in ('en', 'ar') then p_language end,
    left(p_user_agent, 300)
  )
  on conflict (endpoint) do update
  set profile_id = excluded.profile_id,
      p256dh = excluded.p256dh,
      auth = excluded.auth,
      language = coalesce(excluded.language, public.push_subscriptions.language),
      user_agent = excluded.user_agent,
      last_seen_at = now()
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function public.delete_push_subscription(p_endpoint text)
returns void
language sql
security definer
set search_path = ''
as $$
  delete from public.push_subscriptions
  where endpoint = p_endpoint
    and profile_id = auth.uid();
$$;

create or replace function public.set_preferred_language(p_language text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;
  if p_language not in ('en', 'ar') then
    raise exception 'Language must be en or ar'
      using errcode = '22023';
  end if;
  update public.profiles set preferred_language = p_language
  where id = auth.uid();
  update public.push_subscriptions set language = p_language
  where profile_id = auth.uid();
end;
$$;

-- The VAPID public key the browser needs to subscribe (it is public).
create or replace function public.push_public_key()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select decrypted_secret
  from vault.decrypted_secrets
  where name = 'push_vapid_public_key';
$$;

revoke all on function public.mark_notifications_read(uuid[]) from public, anon;
revoke all on function public.save_push_subscription(text, text, text, text, text)
  from public, anon;
revoke all on function public.delete_push_subscription(text) from public, anon;
revoke all on function public.set_preferred_language(text) from public, anon;
revoke all on function public.push_public_key() from public, anon;
grant execute on function public.mark_notifications_read(uuid[]) to authenticated;
grant execute on function public.save_push_subscription(text, text, text, text, text)
  to authenticated;
grant execute on function public.delete_push_subscription(text) to authenticated;
grant execute on function public.set_preferred_language(text) to authenticated;
grant execute on function public.push_public_key() to authenticated;

do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'private.push_due_at(boolean, boolean)',
    'private.farm_manager_ids(uuid)',
    'private.task_assignee_ids(uuid)',
    'private.notify(uuid[], uuid, text, jsonb, uuid, uuid, uuid, uuid, boolean, boolean, text)',
    'private.notification_text(text, jsonb, text)',
    'private.dispatch_pushes()',
    'private.prune_push_subscriptions()'
  ] loop
    execute format('revoke all on function %s from public, anon, authenticated', v_fn);
  end loop;
end;
$$;
