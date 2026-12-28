-- Voice assistant: per-person daily limit overrides, 2026-12-28.
--
-- The owner asked to test the voice assistant without the 40 requests a day
-- limit, while workers keep it. private.voice_limit_overrides holds a daily
-- limit per person that replaces the server's (VOICE_DAILY_LIMIT, 40); a row
-- with daily_limit null means no daily limit. The table is in the private
-- schema, so nobody reads or changes it through the API: rows are added in
-- the SQL editor, for example
--
--   insert into private.voice_limit_overrides (profile_id, daily_limit, reason)
--   values ('<profile id>', null, 'owner testing');
--
-- and the limit comes back with
--
--   update private.voice_limit_overrides set daily_limit = 40
--   where profile_id = '<profile id>';
--
-- The off-topic pause and the server's per-minute guard still apply.

create table private.voice_limit_overrides (
  profile_id uuid primary key references auth.users(id) on delete cascade,
  daily_limit integer,
  reason text,
  created_at timestamptz not null default now(),
  constraint voice_limit_overrides_limit_check
    check (daily_limit is null or daily_limit between 0 and 10000),
  constraint voice_limit_overrides_reason_check
    check (reason is null or char_length(reason) <= 200)
);

comment on table private.voice_limit_overrides is
  'Voice assistant: a daily request limit per person that replaces the default; '
  'null means no daily limit. Not exposed through the API.';

revoke all on private.voice_limit_overrides from public, anon, authenticated;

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
  v_limit integer;
  v_override record;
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

  -- A per-person override (private.voice_limit_overrides) replaces the
  -- server's daily limit; a null limit there means no daily limit.
  v_limit := p_daily_limit;
  select o.daily_limit into v_override
  from private.voice_limit_overrides o
  where o.profile_id = v_user;
  if found then
    v_limit := v_override.daily_limit;
  end if;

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

  if v_limit is not null and v_used >= v_limit then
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
      'limit', v_limit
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
      'limit', v_limit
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
    'limit', v_limit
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
