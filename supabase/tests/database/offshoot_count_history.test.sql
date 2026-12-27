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

select plan(17);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('a1000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'offshoot-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Offshoot Owner"}'::jsonb),
  ('a1000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'offshoot-observer@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Offshoot Observer"}'::jsonb),
  ('a1000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'offshoot-engineer@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Offshoot Engineer"}'::jsonb),
  ('a1000000-0000-0000-0000-000000000004',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'offshoot-other-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Other Farm Owner"}'::jsonb);

insert into public.farms (id, name, code)
values
  ('a2000000-0000-0000-0000-000000000001', 'Offshoot Farm', 'OFFSHOOT-FARM'),
  ('a2000000-0000-0000-0000-000000000002', 'Other Farm', 'OFFSHOOT-OTHER');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('a2000000-0000-0000-0000-000000000001',
   'a1000000-0000-0000-0000-000000000001', 'owner'),
  ('a2000000-0000-0000-0000-000000000001',
   'a1000000-0000-0000-0000-000000000002', 'observer_owner'),
  ('a2000000-0000-0000-0000-000000000001',
   'a1000000-0000-0000-0000-000000000003', 'agricultural_engineer'),
  ('a2000000-0000-0000-0000-000000000002',
   'a1000000-0000-0000-0000-000000000004', 'owner');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('a2000000-0000-0000-0000-000000000010',
   'a2000000-0000-0000-0000-000000000001', 'A', 'Section A', 1),
  ('a2000000-0000-0000-0000-000000000011',
   'a2000000-0000-0000-0000-000000000002', 'B', 'Other Section', 1);

insert into public.trees (
  id, farm_id, section_id, tree_code, row_number, tree_number,
  latitude, longitude
)
values
  ('a2000000-0000-0000-0000-000000000021',
   'a2000000-0000-0000-0000-000000000001',
   'a2000000-0000-0000-0000-000000000010',
   'TREE-A-001', 1, 1, 29.000001, 30.000001),
  ('a2000000-0000-0000-0000-000000000022',
   'a2000000-0000-0000-0000-000000000001',
   'a2000000-0000-0000-0000-000000000010',
   'TREE-A-002', 2, 1, 29.000002, 30.000002),
  ('a2000000-0000-0000-0000-000000000023',
   'a2000000-0000-0000-0000-000000000002',
   'a2000000-0000-0000-0000-000000000011',
   'TREE-B-001', 1, 1, 29.100001, 30.100001);

create temporary table offshoot_results (label text primary key, id uuid)
  on commit drop;
grant select, insert on offshoot_results to authenticated;

-- 1-4: schema.
select has_column(
  'public', 'tree_offshoot_counts', 'inspection_session_id',
  'offshoot counts can name their inspection'
);
select has_function(
  'public', 'set_tree_offshoots',
  array['uuid', 'integer', 'timestamp with time zone', 'uuid', 'uuid'],
  'set_tree_offshoots takes an optional inspection'
);
select hasnt_function(
  'public', 'set_tree_offshoots',
  array['uuid', 'integer', 'timestamp with time zone', 'uuid'],
  'the old four-argument set_tree_offshoots is replaced, not kept beside it'
);
select has_function(
  'public', 'get_tree_offshoot_history', array['uuid'],
  'get_tree_offshoot_history exists'
);

-- Inspections: one on this farm (both trees), one on the other farm.
select test.set_auth('a1000000-0000-0000-0000-000000000001');
set local role authenticated;

insert into offshoot_results (label, id)
select 'inspection', inspection_session_id
from public.create_section_inspection(
  'a2000000-0000-0000-0000-000000000010',
  'a1000000-0000-0000-0000-000000000001',
  'Section A inspection',
  '[
    {"tree_id":"a2000000-0000-0000-0000-000000000021","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"},
    {"tree_id":"a2000000-0000-0000-0000-000000000022","sequence_index":2,"corridor_index":1,"station_index":1,"side":"right"}
  ]'::jsonb,
  current_date, 'medium', true, false, 1::smallint,
  'a3000000-0000-0000-0000-000000000001'
);

reset role;
select test.set_auth('a1000000-0000-0000-0000-000000000004');
set local role authenticated;

insert into offshoot_results (label, id)
select 'other_inspection', inspection_session_id
from public.create_section_inspection(
  'a2000000-0000-0000-0000-000000000011',
  'a1000000-0000-0000-0000-000000000004',
  'Other inspection',
  '[
    {"tree_id":"a2000000-0000-0000-0000-000000000023","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"}
  ]'::jsonb,
  current_date, 'medium', true, false, 1::smallint,
  'a3000000-0000-0000-0000-000000000002'
);

-- 5-10: the owner counts.
reset role;
select test.set_auth('a1000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  $$select public.set_tree_offshoots(
      p_tree_id => 'a2000000-0000-0000-0000-000000000021',
      p_count => 2,
      p_counted_at => now() - interval '20 days',
      p_op_id => 'a4000000-0000-0000-0000-000000000001'
    )$$,
  'a call without an inspection still works (current app, connector)'
);

select lives_ok(
  format(
    $$select public.set_tree_offshoots(
        p_tree_id => 'a2000000-0000-0000-0000-000000000021',
        p_count => 4,
        p_counted_at => now() - interval '5 days',
        p_op_id => 'a4000000-0000-0000-0000-000000000002',
        p_session_id => %L
      )$$,
    (select id from offshoot_results where label = 'inspection')
  ),
  'a count from an inspection is saved'
);

reset role;
select is(
  (select inspection_session_id from public.tree_offshoot_counts
   where client_operation_id = 'a4000000-0000-0000-0000-000000000002'),
  (select id from offshoot_results where label = 'inspection'),
  'the count keeps its inspection'
);
select test.set_auth('a1000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  format(
    $$select public.set_tree_offshoots(
        p_tree_id => 'a2000000-0000-0000-0000-000000000021',
        p_count => 6,
        p_counted_at => now() - interval '1 day',
        p_op_id => 'a4000000-0000-0000-0000-000000000003',
        p_session_id => %L
      )$$,
    (select id from offshoot_results where label = 'other_inspection')
  ),
  'a count naming another farm''s inspection is still saved'
);

reset role;
select ok(
  (select inspection_session_id is null from public.tree_offshoot_counts
   where client_operation_id = 'a4000000-0000-0000-0000-000000000003'),
  'another farm''s inspection is left off the count'
);
select test.set_auth('a1000000-0000-0000-0000-000000000001');
set local role authenticated;

select public.set_tree_offshoots(
  p_tree_id => 'a2000000-0000-0000-0000-000000000021',
  p_count => 9,
  p_op_id => 'a4000000-0000-0000-0000-000000000002',
  p_session_id => (select id from offshoot_results where label = 'inspection')
);
select is(
  (select count(*)::integer from public.tree_offshoot_counts
   where tree_id = 'a2000000-0000-0000-0000-000000000021'),
  3,
  'replaying an op id adds nothing'
);

-- 11-13: history for the owner.
select is(
  (select array_agg(offshoot_count order by counted_at desc)
   from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')),
  array[6, 4, 2],
  'history lists every count, newest first'
);
select is(
  (select row(counted_by_name, inspection_section_code)::text
   from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')
   where offshoot_count = 4),
  row('Offshoot Owner'::text, 'A'::text)::text,
  'history names who counted and the inspection''s section'
);
select ok(
  (select inspection_started_at is not null
   from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')
   where offshoot_count = 4),
  'history gives the inspection''s date'
);

-- 14: observer-owner reads it too.
reset role;
select test.set_auth('a1000000-0000-0000-0000-000000000002');
set local role authenticated;
select is(
  (select count(*)::integer
   from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')),
  3,
  'the observer owner reads the history'
);

-- 15-16: the engineer neither reads nor writes offshoots.
reset role;
select test.set_auth('a1000000-0000-0000-0000-000000000003');
set local role authenticated;
select throws_ok(
  $$select * from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')$$,
  '42501', 'Only the owner sees offshoots.',
  'an engineer can''t read offshoot history'
);
select throws_ok(
  $$select public.set_tree_offshoots('a2000000-0000-0000-0000-000000000021', 1)$$,
  '42501', 'Only the owner records offshoots.',
  'an engineer can''t record offshoots'
);

-- 17: another farm's owner can't read this farm's history.
reset role;
select test.set_auth('a1000000-0000-0000-0000-000000000004');
set local role authenticated;
select throws_ok(
  $$select * from public.get_tree_offshoot_history('a2000000-0000-0000-0000-000000000021')$$,
  '42501', 'Only the owner sees offshoots.',
  'another farm''s owner can''t read this tree''s history'
);

select * from finish();
rollback;
