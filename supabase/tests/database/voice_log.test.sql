begin;

create extension if not exists pgtap with schema extensions;

set local search_path = public, extensions;

create schema if not exists test;

-- An app session: the token has no client_id.
create or replace function test.set_auth(p_user_id uuid)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claims', '', true);
  perform set_config('request.jwt.claim.sub', coalesce(p_user_id::text, ''), true);
  perform set_config(
    'request.jwt.claim.role',
    case when p_user_id is null then '' else 'authenticated' end,
    true
  );
end;
$$;

-- A connected app (the Claude connector) token carries client_id.
create or replace function test.set_oauth_auth(p_user_id uuid, p_client_id text)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', '', true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object(
      'sub', p_user_id,
      'role', 'authenticated',
      'aud', 'authenticated',
      'client_id', p_client_id
    )::text,
    true
  );
end;
$$;

select plan(24);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('80000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Voice Owner"}'::jsonb),
  ('80000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Voice Worker"}'::jsonb),
  ('80000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-outsider@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Voice Outsider"}'::jsonb),
  ('80000000-0000-0000-0000-000000000004',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-worker2@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Voice Worker 2"}'::jsonb);

insert into public.farms (id, name, code)
values
  ('81000000-0000-0000-0000-000000000001', 'TEST Voice Farm', 'TVF'),
  ('81000000-0000-0000-0000-000000000009', 'TEST Other Voice Farm', 'TOVF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('81000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000001', 'owner'),
  ('81000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000002', 'worker'),
  ('81000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000004', 'worker'),
  ('81000000-0000-0000-0000-000000000009',
   '80000000-0000-0000-0000-000000000003', 'owner');

-- ------------------------------------------------------------
-- 1-3: schema.
-- ------------------------------------------------------------
select has_table('public', 'voice_log', 'voice_log table exists');

select is(
  (select relrowsecurity from pg_class where oid = 'public.voice_log'::regclass),
  true,
  'voice_log has RLS enabled'
);

select ok(
  exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'voice_log'
      and policyname = 'no_deletes_from_oauth_clients'
      and permissive = 'RESTRICTIVE' and cmd = 'DELETE'
  ),
  'voice_log blocks deletes from OAuth tokens like every public table'
);

-- ------------------------------------------------------------
-- 4-9: a worker's request is opened, counted and finished.
-- ------------------------------------------------------------
select test.set_auth('80000000-0000-0000-0000-000000000002');
set local role authenticated;

create temporary table voice_ids (n integer, id uuid) on commit drop;
grant all on voice_ids to authenticated;

with began as (
  select public.voice_begin_request(
    '81000000-0000-0000-0000-000000000001', 'voice', '  أعمل إيه النهارده؟ ',
    array['اعمل ايه النهارده', 'أعمل إيه النهاردة', 'extra guess'], 2, 3, 10
  ) as r
)
insert into voice_ids select 1, (r ->> 'id')::uuid from began;

select is(
  (select count(*) from public.voice_log where id = (select id from voice_ids where n = 1)),
  1::bigint,
  'begin opens a row the worker can read'
);

select is(
  (select heard_text || '|' || cardinality(alternatives) || '|' || outcome || '|' || source
   from public.voice_log where id = (select id from voice_ids where n = 1)),
  'أعمل إيه النهارده؟|2|pending|voice',
  'heard text is trimmed, at most 2 other guesses are kept, the row is pending'
);

select lives_ok(
  $$ select public.voice_finish_request(
       (select id from voice_ids where n = 1), 'answered', 'عندك مهمتين النهارده',
       '[{"tool":"my_tasks","args":{"day":"today"},"ok":true}]'::jsonb,
       null, 'gemini', 'gemini-3.1-flash-lite', 900, 40) $$,
  'the worker finishes their own request'
);

select is(
  (select outcome || '|' || model || '|' || output_tokens
   from public.voice_log where id = (select id from voice_ids where n = 1)),
  'answered|gemini-3.1-flash-lite|40',
  'the answer, model and token counts are saved'
);

select throws_ok(
  $$ select public.voice_finish_request((select id from voice_ids where n = 1), 'answered') $$,
  'P0002', null,
  'a finished request cannot be finished again'
);

select throws_ok(
  $$ update public.voice_log set outcome = 'error' $$,
  '42501', null,
  'rows cannot be changed directly'
);

-- ------------------------------------------------------------
-- 10-12: the daily limit (2 here) and limited rows.
-- ------------------------------------------------------------
create temporary table voice_results (n integer, r jsonb) on commit drop;
grant all on voice_results to authenticated;

insert into voice_results
select 2, public.voice_begin_request(
  '81000000-0000-0000-0000-000000000001', 'typed', 'كم كوع عندنا', '{}', 2, 3, 10
);

select is(
  (select (r ->> 'used')::integer from voice_results where n = 2),
  2,
  'the second request of the day is allowed and counted'
);

select is(
  public.voice_begin_request(
    '81000000-0000-0000-0000-000000000001', 'voice', 'تالت سؤال', '{}', 2, 3, 10
  ) ->> 'reason',
  'daily_limit',
  'the third request is refused by the daily limit'
);

select is(
  (select count(*) from public.voice_log where outcome = 'limited' and error = 'daily_limit'),
  1::bigint,
  'the refused request is logged as limited'
);

-- ------------------------------------------------------------
-- 13-15: three off-topic requests in a row pause the assistant.
-- ------------------------------------------------------------
reset role;
select test.set_auth('80000000-0000-0000-0000-000000000004');
set local role authenticated;

do $$
declare
  v_result jsonb;
begin
  for i in 1..3 loop
    v_result := public.voice_begin_request(
      '81000000-0000-0000-0000-000000000001', 'voice', 'مين كسب الماتش؟', '{}', 40, 3, 10
    );
    perform public.voice_finish_request((v_result ->> 'id')::uuid, 'off_topic', 'أنا هنا للمزرعة بس');
  end loop;
end;
$$;

select is(
  public.voice_begin_request(
    '81000000-0000-0000-0000-000000000001', 'voice', 'كم ركاب عندنا', '{}', 40, 3, 10
  ) ->> 'reason',
  'off_topic_pause',
  'after 3 off-topic requests in a row the next one is paused'
);

select is(
  (public.voice_begin_request(
    '81000000-0000-0000-0000-000000000001', 'voice', 'كم ركاب عندنا', '{}', 40, 3, 0
  ) ->> 'allowed')::boolean,
  true,
  'once the pause is over (0 minutes here) requests are allowed again'
);

select is(
  (select count(*) from public.voice_log
   where user_id = '80000000-0000-0000-0000-000000000002'),
  0::bigint,
  'a worker cannot read another worker''s rows'
);

-- ------------------------------------------------------------
-- 16-18: who may read.
-- ------------------------------------------------------------
reset role;
select test.set_auth('80000000-0000-0000-0000-000000000001');
set local role authenticated;

select is(
  (select count(*) from public.voice_log),
  8::bigint,
  'the owner reads every row of the farm''s members'
);

reset role;
select test.set_auth('80000000-0000-0000-0000-000000000003');
set local role authenticated;

select is(
  (select count(*) from public.voice_log),
  0::bigint,
  'an owner of another farm reads none'
);

select throws_ok(
  $$ select public.voice_begin_request(
       '81000000-0000-0000-0000-000000000001', 'voice', 'سؤال', '{}', 40, 3, 10) $$,
  '42501', null,
  'a non-member cannot use the farm''s assistant'
);

-- ------------------------------------------------------------
-- 19-24: refused input and tokens.
-- ------------------------------------------------------------
reset role;
select test.set_auth('80000000-0000-0000-0000-000000000002');
set local role authenticated;

select throws_ok(
  $$ select public.voice_begin_request(
       '81000000-0000-0000-0000-000000000001', 'voice', '   ', '{}', 40, 3, 10) $$,
  '22023', null,
  'an empty request is refused'
);

select throws_ok(
  $$ select public.voice_begin_request(
       '81000000-0000-0000-0000-000000000001', 'radio', 'سؤال', '{}', 40, 3, 10) $$,
  '22023', null,
  'an unknown source is refused'
);

select throws_ok(
  $$ insert into public.voice_log (farm_id, farm_day, source, heard_text)
     values ('81000000-0000-0000-0000-000000000001', current_date, 'voice', 'x') $$,
  '42501', null,
  'rows cannot be inserted directly'
);

reset role;
select test.set_auth('80000000-0000-0000-0000-000000000004');
set local role authenticated;

select throws_ok(
  $$ select public.voice_finish_request(
       (select (r ->> 'id')::uuid from voice_results where n = 2), 'answered') $$,
  'P0002', null,
  'nobody can finish another person''s request (it is not even visible)'
);

reset role;
select test.set_oauth_auth('80000000-0000-0000-0000-000000000002', 'claude-test-client');
set local role authenticated;

select throws_ok(
  $$ select public.voice_begin_request(
       '81000000-0000-0000-0000-000000000001', 'voice', 'سؤال', '{}', 40, 3, 10) $$,
  '42501', null,
  'a connected app token cannot use the voice assistant'
);

reset role;

select is(
  (select count(*) from public.voice_log
   where user_id = '80000000-0000-0000-0000-000000000002' and outcome = 'pending'),
  1::bigint,
  'the worker''s second request is still open (the server finishes it)'
);

select * from finish();

rollback;
