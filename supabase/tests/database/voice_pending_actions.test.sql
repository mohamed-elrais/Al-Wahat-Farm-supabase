begin;

create extension if not exists pgtap with schema extensions;

set local search_path = public, extensions;

create schema if not exists test;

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

create or replace function test.set_oauth_auth(p_user_id uuid, p_client_id text)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', '', true);
  perform set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', p_user_id, 'role', 'authenticated', 'client_id', p_client_id)::text,
    true
  );
end;
$$;

select plan(23);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('84000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-act-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Act Owner"}'::jsonb),
  ('84000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-act-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Act Worker"}'::jsonb),
  ('84000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-act-worker2@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Act Worker 2"}'::jsonb);

insert into public.farms (id, name, code)
values ('85000000-0000-0000-0000-000000000001', 'TEST Act Farm', 'TAF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('85000000-0000-0000-0000-000000000001',
   '84000000-0000-0000-0000-000000000001', 'owner'),
  ('85000000-0000-0000-0000-000000000001',
   '84000000-0000-0000-0000-000000000002', 'worker'),
  ('85000000-0000-0000-0000-000000000001',
   '84000000-0000-0000-0000-000000000003', 'worker');

create temporary table t_ids (k text primary key, id uuid) on commit drop;
grant all on t_ids to authenticated;

-- ------------------------------------------------------------
-- 1-2: schema.
-- ------------------------------------------------------------
select has_table('public', 'voice_pending_actions', 'voice_pending_actions exists');

select ok(
  exists (
    select 1 from pg_policies
    where schemaname = 'public' and tablename = 'voice_pending_actions'
      and policyname = 'no_deletes_from_oauth_clients'
      and permissive = 'RESTRICTIVE' and cmd = 'DELETE'
  ),
  'voice_pending_actions blocks deletes from OAuth tokens like every public table'
);

-- ------------------------------------------------------------
-- 3-6: offering two choices for an open request.
-- ------------------------------------------------------------
select test.set_auth('84000000-0000-0000-0000-000000000002');
set local role authenticated;

insert into t_ids
select 'log', (public.voice_begin_request(
  '85000000-0000-0000-0000-000000000001', 'voice', 'شيل ٣ كوع', '{}', 40, 3, 10
) ->> 'id')::uuid;

with offered as (
  select public.voice_offer_actions(
    (select id from t_ids where k = 'log'),
    '[{"tool":"record_inventory","args":{"itemId":"86000000-0000-0000-0000-000000000001","transactionType":"adjustment","quantity":-3},"summary":"هسحب ٣ كوع ١١٠"},
      {"tool":"record_inventory","args":{"itemId":"86000000-0000-0000-0000-000000000002","transactionType":"adjustment","quantity":-3},"summary":"هسحب ٣ كوع ٩٠"}]'::jsonb,
    120
  ) as r
)
insert into t_ids
select 'a' || n, (e ->> 'id')::uuid
from offered, jsonb_array_elements(r) with ordinality as x(e, n);

select is(
  (select count(distinct choice_group) || '|' || count(*) from public.voice_pending_actions),
  '1|2',
  'two choices are offered together in one group'
);

select is(
  (select status from public.voice_pending_actions where id = (select id from t_ids where k = 'a1')),
  'pending',
  'an offer waits for the green button'
);

select throws_ok(
  $$ select public.voice_offer_actions((select id from t_ids where k = 'log'),
       '[{"tool":"delete_task","args":{},"summary":"x"}]'::jsonb, 120) $$,
  '23514', null,
  'only the day-one change tools can be offered'
);

select lives_ok(
  $$ select public.voice_offer_actions((select id from t_ids where k = 'log'),
       '[{"tool":"create_operation_plan","args":{"operationType":"irrigation","title":"TEST ري"},"summary":"هعمل جدول ري. موافق؟"}]'::jsonb, 120) $$,
  'a watering schedule can be offered'
);

select throws_ok(
  $$ update public.voice_pending_actions set status = 'confirmed' $$,
  '42501', null,
  'offers cannot be changed directly'
);

-- ------------------------------------------------------------
-- 7-12: the green button, a double tap, and settling.
-- ------------------------------------------------------------
select is(
  public.voice_claim_action((select id from t_ids where k = 'a1')) ->> 'status',
  'run',
  'the green button claims the change to run'
);

select is(
  (select status from public.voice_pending_actions where id = (select id from t_ids where k = 'a2')),
  'cancelled',
  'the other choice is cancelled'
);

select is(
  (public.voice_claim_action((select id from t_ids where k = 'a1')) ->> 'op_id')::uuid,
  (select op_id from public.voice_pending_actions where id = (select id from t_ids where k = 'a1')),
  'a second tap while it runs gets the same op_id'
);

select lives_ok(
  $$ select public.voice_settle_action((select id from t_ids where k = 'a1'), true,
       '{"transactionId":"x"}'::jsonb, null) $$,
  'the server settles the change'
);

select is(
  public.voice_claim_action((select id from t_ids where k = 'a1')) ->> 'status',
  'confirmed',
  'a tap after it was made returns the result, not a second change'
);

select throws_ok(
  $$ select public.voice_settle_action((select id from t_ids where k = 'a1'), false, null, 'x') $$,
  'P0002', null,
  'a settled change cannot be settled again'
);

-- ------------------------------------------------------------
-- 13-16: red button, expiry, someone else's offer.
-- ------------------------------------------------------------
insert into t_ids
select 'b1', (e ->> 'id')::uuid
from jsonb_array_elements(public.voice_offer_actions(
  (select id from t_ids where k = 'log'),
  '[{"tool":"start_task","args":{"taskId":"87000000-0000-0000-0000-000000000001"},"summary":"هبدأ مهمة TEST"}]'::jsonb,
  120
)) as x(e);

select is(
  public.voice_cancel_actions((select id from t_ids where k = 'b1')),
  1,
  'the red button cancels the offer'
);

select is(
  public.voice_claim_action((select id from t_ids where k = 'b1')) ->> 'status',
  'cancelled',
  'a cancelled offer cannot be confirmed'
);

insert into t_ids
select 'c1', (e ->> 'id')::uuid
from jsonb_array_elements(public.voice_offer_actions(
  (select id from t_ids where k = 'log'),
  '[{"tool":"complete_task","args":{"taskId":"87000000-0000-0000-0000-000000000001"},"summary":"هخلص مهمة TEST"}]'::jsonb,
  10
)) as x(e);

reset role;
update public.voice_pending_actions set expires_at = now() - interval '1 second'
where id = (select id from t_ids where k = 'c1');
select test.set_auth('84000000-0000-0000-0000-000000000002');
set local role authenticated;

select is(
  public.voice_claim_action((select id from t_ids where k = 'c1')) ->> 'status',
  'expired',
  'an offer past its time expires instead of running'
);

reset role;
select test.set_auth('84000000-0000-0000-0000-000000000003');
set local role authenticated;

select throws_ok(
  $$ select public.voice_claim_action((select id from t_ids where k = 'c1')) $$,
  'P0002', null,
  'nobody can confirm another person''s offer'
);

-- ------------------------------------------------------------
-- 17-19: finished requests, outsiders' tokens.
-- ------------------------------------------------------------
reset role;
select test.set_auth('84000000-0000-0000-0000-000000000002');
set local role authenticated;

select lives_ok(
  $$ select public.voice_finish_request((select id from t_ids where k = 'log'), 'answered', 'تمام') $$,
  'the request is finished'
);

select throws_ok(
  $$ select public.voice_offer_actions((select id from t_ids where k = 'log'),
       '[{"tool":"start_task","args":{},"summary":"x"}]'::jsonb, 120) $$,
  'P0002', null,
  'a finished request cannot offer more changes'
);

reset role;
select test.set_oauth_auth('84000000-0000-0000-0000-000000000002', 'claude-test-client');
set local role authenticated;

select throws_ok(
  $$ select public.voice_claim_action((select id from t_ids where k = 'a1')) $$,
  '42501', null,
  'a connected app token cannot confirm voice changes'
);

-- ------------------------------------------------------------
-- 20-22: the owner's daily summary.
-- ------------------------------------------------------------
reset role;
select test.set_auth('84000000-0000-0000-0000-000000000001');
set local role authenticated;

select is(
  (public.voice_daily_summary('85000000-0000-0000-0000-000000000001') -> 'people' -> 0 ->> 'requests')::integer,
  1,
  'the owner sees the worker''s requests for today'
);

select is(
  public.voice_daily_summary('85000000-0000-0000-0000-000000000001') -> 'people' -> 0 -> 'confirmed' -> 0 ->> 'summary',
  'هسحب ٣ كوع ١١٠',
  'and the confirmed changes, in the words that were spoken'
);

reset role;
select test.set_auth('84000000-0000-0000-0000-000000000002');
set local role authenticated;

select throws_ok(
  $$ select public.voice_daily_summary('85000000-0000-0000-0000-000000000001') $$,
  '42501', null,
  'a worker cannot read the daily summary'
);

reset role;

select * from finish();

rollback;
