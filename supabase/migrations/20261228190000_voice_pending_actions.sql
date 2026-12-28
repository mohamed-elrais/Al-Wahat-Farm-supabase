-- Voice assistant: changes that wait for the green button, 2026-12-28.
--
-- Step 5 of the voice assistant (al_wahat_farm_flutter VOICE_ASSISTANT.md).
-- When a person asks for a change (stock in or out, start or finish a task),
-- the server does not make it. It offers it: one row here per offered
-- change, with the exact tool, arguments and spoken summary, and a fresh
-- op_id. The phone shows the item's photo and the big green and red buttons;
-- only the green button (POST /api/voice/confirm) makes the change, by
-- claiming the row, running exactly that tool with that op_id as the person,
-- and settling the row. A spoken "yes" never confirms.
--
-- * Two or three rows offered together share a choice_group (two items could
--   match): confirming one cancels the others.
-- * An offer expires after about 2 minutes.
-- * A double tap is safe: the second claim gets the same op_id (the farm's
--   RPCs return the first result for a repeated op_id) or the settled result.
-- * voice_daily_summary gives owners the day's confirmed voice changes and
--   request counts per person.
--
-- Rows are written only through these RPCs, as the person's own token; no
-- direct insert, update or delete. The farm's own tables (inventory
-- transactions, task activity log) record the changes themselves as usual.

create table public.voice_pending_actions (
  id uuid primary key default gen_random_uuid(),
  voice_log_id uuid not null references public.voice_log(id),
  user_id uuid not null default auth.uid(),
  farm_id uuid not null references public.farms(id),
  choice_group uuid not null,
  tool text not null,
  args jsonb not null,
  summary text not null,
  target_id uuid,
  status text not null default 'pending',
  op_id uuid not null default gen_random_uuid(),
  result jsonb,
  error text,
  expires_at timestamptz not null,
  created_at timestamptz not null default now(),
  decided_at timestamptz,
  constraint voice_pending_actions_op_id_key unique (op_id),
  constraint voice_pending_actions_tool_check
    check (tool in ('record_inventory', 'start_task', 'complete_task')),
  constraint voice_pending_actions_status_check
    check (status in ('pending', 'confirming', 'confirmed', 'cancelled', 'expired', 'failed')),
  constraint voice_pending_actions_args_check
    check (jsonb_typeof(args) = 'object' and char_length(args::text) <= 4000),
  constraint voice_pending_actions_summary_check
    check (char_length(summary) between 1 and 500),
  constraint voice_pending_actions_result_check
    check (result is null or char_length(result::text) <= 4000),
  constraint voice_pending_actions_error_check
    check (error is null or char_length(error) <= 1000)
);

comment on table public.voice_pending_actions is
  'Voice assistant changes offered to a person and waiting for the green button. '
  'Written only through voice_offer_actions, voice_claim_action, voice_settle_action '
  'and voice_cancel_actions.';

create index voice_pending_actions_group_idx
  on public.voice_pending_actions (choice_group);
create index voice_pending_actions_farm_decided_idx
  on public.voice_pending_actions (farm_id, decided_at desc);
create index voice_pending_actions_user_created_idx
  on public.voice_pending_actions (user_id, created_at desc);

alter table public.voice_pending_actions enable row level security;

revoke all on public.voice_pending_actions from anon, authenticated;
grant select on public.voice_pending_actions to authenticated;

create policy voice_pending_actions_select_own_or_owners
  on public.voice_pending_actions
  for select
  to authenticated
  using (
    user_id = (select auth.uid())
    or private.can_read_mcp_audit_row(user_id, farm_id)
  );

create policy no_deletes_from_oauth_clients
  on public.voice_pending_actions
  as restrictive
  for delete
  to authenticated
  using (not private.is_oauth_client_request());

-- Refuses anonymous and connected-app (OAuth) callers.
create or replace function private.voice_require_app_user()
returns uuid
language plpgsql
stable
set search_path to ''
as $$
declare
  v_user uuid := auth.uid();
begin
  if v_user is null then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  if private.is_oauth_client_request() then
    raise exception 'The voice assistant works from the app only'
      using errcode = '42501';
  end if;
  return v_user;
end;
$$;

grant execute on function private.voice_require_app_user() to authenticated;

-- 1. Offer -------------------------------------------------------------------

-- p_actions: [{tool, args, summary, target_id?}], 1 to 3 of them, offered
-- together for the caller's own open voice request.
create or replace function public.voice_offer_actions(
  p_voice_log_id uuid,
  p_actions jsonb,
  p_ttl_seconds integer default 120
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := private.voice_require_app_user();
  v_log record;
  v_group uuid := gen_random_uuid();
  v_action jsonb;
  v_row record;
  v_out jsonb := '[]'::jsonb;
begin
  select l.id, l.farm_id, l.outcome into v_log
  from public.voice_log l
  where l.id = p_voice_log_id and l.user_id = v_user;
  if not found or v_log.outcome <> 'pending' then
    raise exception 'Voice request not found or already finished'
      using errcode = 'P0002';
  end if;
  if not private.is_active_farm_member(v_log.farm_id) then
    raise exception 'You are not a member of this farm' using errcode = '42501';
  end if;
  if p_actions is null or jsonb_typeof(p_actions) <> 'array'
     or jsonb_array_length(p_actions) not between 1 and 3 then
    raise exception 'Offer 1 to 3 changes' using errcode = '22023';
  end if;
  if p_ttl_seconds is null or p_ttl_seconds not between 10 and 600 then
    raise exception 'The offer time is out of range' using errcode = '22023';
  end if;

  for v_action in select * from jsonb_array_elements(p_actions) loop
    insert into public.voice_pending_actions (
      voice_log_id, user_id, farm_id, choice_group, tool, args, summary,
      target_id, expires_at
    )
    values (
      p_voice_log_id, v_user, v_log.farm_id, v_group,
      v_action ->> 'tool',
      coalesce(v_action -> 'args', '{}'::jsonb),
      btrim(coalesce(v_action ->> 'summary', '')),
      nullif(v_action ->> 'target_id', '')::uuid,
      now() + make_interval(secs => p_ttl_seconds)
    )
    returning id, choice_group, expires_at into v_row;
    v_out := v_out || jsonb_build_object(
      'id', v_row.id,
      'choice_group', v_row.choice_group,
      'expires_at', v_row.expires_at
    );
  end loop;
  return v_out;
end;
$$;

-- 2. Claim (the green button) -------------------------------------------------

-- Returns {status: 'run', tool, args, op_id} when the change should be made
-- now (also on a repeated tap while it runs: same op_id), {status:
-- 'confirmed', result} when it was already made, or {status: 'expired' |
-- 'cancelled' | 'failed', error?}.
create or replace function public.voice_claim_action(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := private.voice_require_app_user();
  v_row public.voice_pending_actions%rowtype;
begin
  select * into v_row
  from public.voice_pending_actions a
  where a.id = p_id and a.user_id = v_user
  for update;
  if not found then
    raise exception 'Voice change not found' using errcode = 'P0002';
  end if;

  if v_row.status = 'pending' and v_row.expires_at <= now() then
    update public.voice_pending_actions
    set status = 'expired', decided_at = now()
    where choice_group = v_row.choice_group and status = 'pending';
    return jsonb_build_object('status', 'expired');
  end if;

  if v_row.status = 'pending' then
    update public.voice_pending_actions
    set status = 'confirming', decided_at = now()
    where id = v_row.id;
    -- The other choices offered with it are no longer wanted.
    update public.voice_pending_actions
    set status = 'cancelled', decided_at = now()
    where choice_group = v_row.choice_group
      and id <> v_row.id
      and status = 'pending';
    v_row.status := 'confirming';
  end if;

  if v_row.status = 'confirming' then
    return jsonb_build_object(
      'status', 'run',
      'tool', v_row.tool,
      'args', v_row.args,
      'op_id', v_row.op_id,
      'summary', v_row.summary
    );
  end if;
  if v_row.status = 'confirmed' then
    return jsonb_build_object('status', 'confirmed', 'result', v_row.result);
  end if;
  return jsonb_build_object('status', v_row.status, 'error', v_row.error);
end;
$$;

-- 3. Settle --------------------------------------------------------------------

create or replace function public.voice_settle_action(
  p_id uuid,
  p_ok boolean,
  p_result jsonb default null,
  p_error text default null
)
returns void
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := private.voice_require_app_user();
begin
  update public.voice_pending_actions a
  set status = case when p_ok then 'confirmed' else 'failed' end,
      result = case when p_ok then p_result else null end,
      error = case when p_ok then null else left(p_error, 1000) end,
      decided_at = now()
  where a.id = p_id
    and a.user_id = v_user
    and a.status = 'confirming';
  if not found then
    raise exception 'Voice change not found or not being confirmed'
      using errcode = 'P0002';
  end if;
end;
$$;

-- 4. Cancel (the red button) -----------------------------------------------------

-- Cancels every still-pending change offered together with p_id.
create or replace function public.voice_cancel_actions(p_id uuid)
returns integer
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := private.voice_require_app_user();
  v_group uuid;
  v_count integer;
begin
  select a.choice_group into v_group
  from public.voice_pending_actions a
  where a.id = p_id and a.user_id = v_user;
  if not found then
    raise exception 'Voice change not found' using errcode = 'P0002';
  end if;
  update public.voice_pending_actions
  set status = 'cancelled', decided_at = now()
  where choice_group = v_group and user_id = v_user and status = 'pending';
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- 5. Owner's daily summary ---------------------------------------------------------

-- The day's voice activity on a farm, per person: requests, confirmed
-- changes (with their spoken summaries) and refused or failed ones. Owners
-- and observer owners only.
create or replace function public.voice_daily_summary(
  p_farm_id uuid,
  p_day date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path to ''
as $$
declare
  v_timezone text;
  v_day date;
begin
  perform private.voice_require_app_user();
  if p_farm_id is null or not private.can_read_as_owner(p_farm_id) then
    raise exception 'Only owners can read the voice summary' using errcode = '42501';
  end if;
  select f.timezone into v_timezone from public.farms f where f.id = p_farm_id;
  v_day := coalesce(p_day, (now() at time zone coalesce(v_timezone, 'Africa/Cairo'))::date);

  return jsonb_build_object(
    'day', v_day,
    'people', coalesce((
      select jsonb_agg(person order by person ->> 'name')
      from (
        select jsonb_build_object(
          'name', coalesce(p.full_name, ''),
          'requests', (
            select count(*) from public.voice_log l
            where l.user_id = people.user_id and l.farm_id = p_farm_id
              and l.farm_day = v_day and l.outcome <> 'limited'
          ),
          'confirmed', coalesce((
            select jsonb_agg(jsonb_build_object(
              'tool', a.tool, 'summary', a.summary, 'at', a.decided_at
            ) order by a.decided_at)
            from public.voice_pending_actions a
            where a.user_id = people.user_id and a.farm_id = p_farm_id
              and a.status = 'confirmed'
              and (a.decided_at at time zone coalesce(v_timezone, 'Africa/Cairo'))::date = v_day
          ), '[]'::jsonb),
          'failed', (
            select count(*) from public.voice_pending_actions a
            where a.user_id = people.user_id and a.farm_id = p_farm_id
              and a.status = 'failed'
              and (a.decided_at at time zone coalesce(v_timezone, 'Africa/Cairo'))::date = v_day
          )
        ) as person
        from (
          select distinct l.user_id
          from public.voice_log l
          where l.farm_id = p_farm_id and l.farm_day = v_day
        ) people
        left join public.profiles p on p.id = people.user_id
      ) rows
    ), '[]'::jsonb)
  );
end;
$$;

do $$
declare
  v_fn text;
begin
  foreach v_fn in array array[
    'public.voice_offer_actions(uuid, jsonb, integer)',
    'public.voice_claim_action(uuid)',
    'public.voice_settle_action(uuid, boolean, jsonb, text)',
    'public.voice_cancel_actions(uuid)',
    'public.voice_daily_summary(uuid, date)'
  ] loop
    execute format('revoke all on function %s from public, anon', v_fn);
    execute format('grant execute on function %s to authenticated', v_fn);
  end loop;
end;
$$;
