-- Owner dashboard D5: managers' summaries and alerts open the dashboard
-- (Home) instead of the inbox. Only the push link changes.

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
      when n.kind in ('daily_summary', 'people_not_started',
                      'issues_unhandled', 'line_problem',
                      'sections_not_checked') then '/#/home'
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
