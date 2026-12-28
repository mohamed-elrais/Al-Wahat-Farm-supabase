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

select plan(8);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('88000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-stock-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Stock Owner"}'::jsonb),
  ('88000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-stock-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Stock Worker"}'::jsonb),
  ('88000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-stock-observer@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Stock Observer"}'::jsonb);

insert into public.farms (id, name, code)
values ('89000000-0000-0000-0000-000000000001', 'TEST Stock Farm', 'TSF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('89000000-0000-0000-0000-000000000001', '88000000-0000-0000-0000-000000000001', 'owner'),
  ('89000000-0000-0000-0000-000000000001', '88000000-0000-0000-0000-000000000002', 'worker'),
  ('89000000-0000-0000-0000-000000000001', '88000000-0000-0000-0000-000000000003', 'observer_owner');

-- A TEST item with 10 in stock. Items keep quantity only through their
-- RPCs, so the row is set up here directly, as the test runner.
insert into public.inventory_categories (id, farm_id, code, name)
values ('8b000000-0000-0000-0000-000000000001', '89000000-0000-0000-0000-000000000001',
  'pipe_joint', 'TEST وصلات');
insert into public.inventory_items (
  id, farm_id, category_id, name, unit, quantity, created_by_profile_id
)
values ('8a000000-0000-0000-0000-000000000001', '89000000-0000-0000-0000-000000000001',
  '8b000000-0000-0000-0000-000000000001', 'TEST كوع 110', 'piece', 10,
  '88000000-0000-0000-0000-000000000001');

create temporary table t_ids (k text primary key, id uuid) on commit drop;
grant all on t_ids to authenticated;

-- The worker asks to take 3 out; the server offers it.
select test.set_auth('88000000-0000-0000-0000-000000000002');
set local role authenticated;

insert into t_ids
select 'log', (public.voice_begin_request(
  '89000000-0000-0000-0000-000000000001', 'voice', 'شيل ٣ كوع', '{}', 40, 3, 10
) ->> 'id')::uuid;

insert into t_ids
select 'out', (e ->> 'id')::uuid
from jsonb_array_elements(public.voice_offer_actions(
  (select id from t_ids where k = 'log'),
  '[{"tool":"record_inventory","args":{"itemId":"8a000000-0000-0000-0000-000000000001","transactionType":"adjustment","quantity":-3,"note":"TEST صرف"},"summary":"هسحب ٣ كوع"}]'::jsonb,
  120
)) as x(e);

insert into t_ids
select 'in', (e ->> 'id')::uuid
from jsonb_array_elements(public.voice_offer_actions(
  (select id from t_ids where k = 'log'),
  '[{"tool":"record_inventory","args":{"itemId":"8a000000-0000-0000-0000-000000000001","transactionType":"addition","quantity":5},"summary":"هضيف ٥ كوع"}]'::jsonb,
  120
)) as x(e);

select throws_ok(
  $$ select public.voice_record_stock_out((select id from t_ids where k = 'out')) $$,
  '42501', null,
  'without the green button (no claim) nothing is taken out'
);

select is(
  public.voice_claim_action((select id from t_ids where k = 'out')) ->> 'status',
  'run',
  'the worker presses green'
);

select lives_ok(
  $$ select public.voice_record_stock_out((select id from t_ids where k = 'out')) $$,
  'a worker takes stock out through the confirmed voice offer'
);

select lives_ok(
  $$ select public.voice_record_stock_out((select id from t_ids where k = 'out')) $$,
  'a second call (double tap) is harmless'
);

reset role;

select is(
  (select quantity from public.inventory_items where id = '8a000000-0000-0000-0000-000000000001')::numeric,
  7::numeric,
  'stock went from 10 to 7, once'
);

select is(
  (select count(*) || '|' || min(metadata ->> 'source') from public.inventory_transactions
   where inventory_item_id = '8a000000-0000-0000-0000-000000000001'),
  '1|voice',
  'one transaction, marked as from the voice assistant'
);

select test.set_auth('88000000-0000-0000-0000-000000000002');
set local role authenticated;

select is(
  public.voice_claim_action((select id from t_ids where k = 'in')) ->> 'status',
  'run',
  'the worker presses green on a stock-in offer'
);

select throws_ok(
  $$ select public.voice_record_stock_out((select id from t_ids where k = 'in')) $$,
  '22023', null,
  'adding stock does not work this way'
);

reset role;

select * from finish();

rollback;
