-- Voice assistant log and daily limits, 2026-12-28.
--
-- The farm app's voice assistant (al_wahat_farm_flutter VOICE_ASSISTANT.md)
-- answers spoken or typed questions through a Cloudflare Pages Function
-- (POST /api/voice/ask) that calls an AI model (Gemini first). The function
-- runs with the person's own app session token, so it cannot write this log
-- or keep counters by itself; these two RPCs do it:
--
-- 1. voice_begin_request: checks the person is an active member of the farm,
--    enforces the daily request limit and the off-topic pause the server
--    asks for, and opens a log row. Called before any AI call.
-- 2. voice_finish_request: fills in the answer, the tools used, the outcome
--    and token counts on the caller's own open row.
--
-- public.voice_log keeps one row per request, readable by the person and by
-- owners and observer owners of their farms (the owner's usage view and the
-- later daily summary read it). Nobody can insert, change or delete rows
-- directly; there are no such grants or policies.

create table public.voice_log (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid(),
  farm_id uuid not null references public.farms(id),
  -- The calendar day in the farm's time zone, which the daily limit counts.
  farm_day date not null,
  source text not null,
  heard_text text not null,
  -- The speech recognizer's other guesses (up to 2 more).
  alternatives text[] not null default '{}',
  outcome text not null default 'pending',
  answer_text text,
  -- [{tool, args, ok, error?}] for each tool the assistant used.
  tool_calls jsonb not null default '[]'::jsonb,
  error text,
  provider text,
  model text,
  input_tokens integer,
  output_tokens integer,
  created_at timestamptz not null default now(),
  finished_at timestamptz,
  constraint voice_log_source_check check (source in ('voice', 'typed')),
  constraint voice_log_outcome_check
    check (outcome in ('pending', 'answered', 'off_topic', 'limited', 'error')),
  constraint voice_log_heard_length_check
    check (char_length(heard_text) between 1 and 1000),
  constraint voice_log_alternatives_check
    check (cardinality(alternatives) <= 2),
  constraint voice_log_answer_length_check
    check (answer_text is null or char_length(answer_text) <= 2000),
  constraint voice_log_tool_calls_check
    check (jsonb_typeof(tool_calls) = 'array'
           and jsonb_array_length(tool_calls) <= 20
           and char_length(tool_calls::text) <= 40000),
  constraint voice_log_error_length_check
    check (error is null or char_length(error) <= 1000),
  constraint voice_log_provider_check
    check (provider is null or provider ~ '^[a-z][a-z0-9_-]{0,31}$'),
  constraint voice_log_model_check
    check (model is null or char_length(model) <= 100),
  constraint voice_log_tokens_check
    check (coalesce(input_tokens, 0) >= 0 and coalesce(output_tokens, 0) >= 0)
);

comment on table public.voice_log is
  'One row per voice assistant request (spoken or typed): what was heard, the '
  'answer, the tools used and the outcome. Written only through '
  'voice_begin_request and voice_finish_request.';

create index voice_log_user_day_idx
  on public.voice_log (user_id, farm_day);
create index voice_log_user_created_idx
  on public.voice_log (user_id, created_at desc);
create index voice_log_farm_created_idx
  on public.voice_log (farm_id, created_at desc);

alter table public.voice_log enable row level security;

revoke all on public.voice_log from anon, authenticated;
grant select on public.voice_log to authenticated;

-- The person reads their own rows; owners and observer owners read the rows
-- of their farms' members (the same rule as mcp_audit_log).
create policy voice_log_select_own_or_owners
  on public.voice_log
  for select
  to authenticated
  using (
    user_id = (select auth.uid())
    or private.can_read_mcp_audit_row(user_id, farm_id)
  );

-- Every public table carries this (20261222110000_mcp_audit_log_and_no_oauth_deletes).
-- There is no delete grant either, so nobody deletes voice rows through the API.
create policy no_deletes_from_oauth_clients
  on public.voice_log
  as restrictive
  for delete
  to authenticated
  using (not private.is_oauth_client_request());

-- 1. Begin -----------------------------------------------------------------

create or replace function public.voice_begin_request(
  p_farm_id uuid,
  p_source text,
  p_heard_text text,
  p_alternatives text[] default '{}',
  p_daily_limit integer default 40,
  p_off_topic_limit integer default 3,
  p_off_topic_pause_minutes integer default 10
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := auth.uid();
  v_heard text := btrim(coalesce(p_heard_text, ''));
  v_alternatives text[];
  v_timezone text;
  v_day date;
  v_used integer;
  v_recent record;
  v_off_topic integer := 0;
  v_last_off_topic timestamptz;
  v_id uuid;
begin
  if v_user is null then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  -- The voice assistant is part of the app; a connected app (the Claude
  -- connector) has its own audit log.
  if private.is_oauth_client_request() then
    raise exception 'The voice assistant works from the app only'
      using errcode = '42501';
  end if;
  if p_farm_id is null or not private.is_active_farm_member(p_farm_id) then
    raise exception 'You are not a member of this farm' using errcode = '42501';
  end if;
  if p_source is null or p_source not in ('voice', 'typed') then
    raise exception 'source must be voice or typed' using errcode = '22023';
  end if;
  if char_length(v_heard) not between 1 and 1000 then
    raise exception 'The request must be 1 to 1000 characters'
      using errcode = '22023';
  end if;
  if p_daily_limit is null or p_daily_limit not between 1 and 1000
     or p_off_topic_limit is null or p_off_topic_limit not between 1 and 50
     or p_off_topic_pause_minutes is null
     or p_off_topic_pause_minutes not between 0 and 1440 then
    raise exception 'Limits are out of range' using errcode = '22023';
  end if;

  select coalesce(array_agg(left(btrim(alt), 1000)), '{}')
  into v_alternatives
  from (
    select alt
    from unnest(coalesce(p_alternatives, '{}')) with ordinality as a(alt, n)
    where btrim(coalesce(alt, '')) <> ''
    order by n
    limit 2
  ) picked;

  select f.timezone into v_timezone from public.farms f where f.id = p_farm_id;
  v_day := (now() at time zone coalesce(v_timezone, 'Africa/Cairo'))::date;

  -- One request at a time per person, so two quick taps can't both slip
  -- under the limit.
  perform pg_advisory_xact_lock(hashtextextended('voice:' || v_user::text, 0));

  select count(*) into v_used
  from public.voice_log l
  where l.user_id = v_user
    and l.farm_day = v_day
    and l.outcome <> 'limited';

  if v_used >= p_daily_limit then
    insert into public.voice_log (
      user_id, farm_id, farm_day, source, heard_text, alternatives,
      outcome, error, finished_at
    )
    values (
      v_user, p_farm_id, v_day, p_source, v_heard, v_alternatives,
      'limited', 'daily_limit', now()
    );
    return jsonb_build_object(
      'allowed', false,
      'reason', 'daily_limit',
      'used', v_used,
      'limit', p_daily_limit
    );
  end if;

  -- Off-topic in a row: the newest answered or refused requests.
  for v_recent in
    select l.outcome, l.created_at
    from public.voice_log l
    where l.user_id = v_user
      and l.outcome in ('answered', 'off_topic')
    order by l.created_at desc
    limit p_off_topic_limit
  loop
    exit when v_recent.outcome <> 'off_topic';
    v_off_topic := v_off_topic + 1;
    v_last_off_topic := coalesce(v_last_off_topic, v_recent.created_at);
  end loop;

  if v_off_topic >= p_off_topic_limit
     and v_last_off_topic > now() - make_interval(mins => p_off_topic_pause_minutes) then
    insert into public.voice_log (
      user_id, farm_id, farm_day, source, heard_text, alternatives,
      outcome, error, finished_at
    )
    values (
      v_user, p_farm_id, v_day, p_source, v_heard, v_alternatives,
      'limited', 'off_topic_pause', now()
    );
    return jsonb_build_object(
      'allowed', false,
      'reason', 'off_topic_pause',
      'until', v_last_off_topic + make_interval(mins => p_off_topic_pause_minutes),
      'used', v_used,
      'limit', p_daily_limit
    );
  end if;

  insert into public.voice_log (
    user_id, farm_id, farm_day, source, heard_text, alternatives
  )
  values (v_user, p_farm_id, v_day, p_source, v_heard, v_alternatives)
  returning id into v_id;

  return jsonb_build_object(
    'allowed', true,
    'id', v_id,
    'used', v_used + 1,
    'limit', p_daily_limit
  );
end;
$$;

comment on function public.voice_begin_request(uuid, text, text, text[], integer, integer, integer) is
  'Voice assistant: checks membership, the daily limit and the off-topic pause, '
  'and opens a voice_log row. Returns {allowed, id?, reason?, used, limit, until?}.';

revoke all on function public.voice_begin_request(uuid, text, text, text[], integer, integer, integer)
  from public, anon;
grant execute on function public.voice_begin_request(uuid, text, text, text[], integer, integer, integer)
  to authenticated;

-- 2. Finish ----------------------------------------------------------------

create or replace function public.voice_finish_request(
  p_id uuid,
  p_outcome text,
  p_answer_text text default null,
  p_tool_calls jsonb default '[]'::jsonb,
  p_error text default null,
  p_provider text default null,
  p_model text default null,
  p_input_tokens integer default null,
  p_output_tokens integer default null
)
returns void
language plpgsql
security definer
set search_path to ''
as $$
begin
  if auth.uid() is null then
    raise exception 'Sign in first' using errcode = '42501';
  end if;
  if private.is_oauth_client_request() then
    raise exception 'The voice assistant works from the app only'
      using errcode = '42501';
  end if;
  if p_outcome is null or p_outcome not in ('answered', 'off_topic', 'error') then
    raise exception 'outcome must be answered, off_topic or error'
      using errcode = '22023';
  end if;

  update public.voice_log l
  set outcome = p_outcome,
      answer_text = left(p_answer_text, 2000),
      tool_calls = coalesce(p_tool_calls, '[]'::jsonb),
      error = left(p_error, 1000),
      provider = p_provider,
      model = left(p_model, 100),
      input_tokens = p_input_tokens,
      output_tokens = p_output_tokens,
      finished_at = now()
  where l.id = p_id
    and l.user_id = (select auth.uid())
    and l.outcome = 'pending';

  if not found then
    raise exception 'Voice request not found or already finished'
      using errcode = 'P0002';
  end if;
end;
$$;

comment on function public.voice_finish_request(uuid, text, text, jsonb, text, text, text, integer, integer) is
  'Voice assistant: records the answer and outcome on the caller''s own open voice_log row.';

revoke all on function public.voice_finish_request(uuid, text, text, jsonb, text, text, text, integer, integer)
  from public, anon;
grant execute on function public.voice_finish_request(uuid, text, text, jsonb, text, text, text, integer, integer)
  to authenticated;
