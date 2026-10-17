begin;

create extension if not exists pgtap with schema extensions;

set local search_path = public, extensions;

create schema if not exists test;

create or replace function test.set_auth(p_user_id uuid)
returns void
language plpgsql
as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p_user_id::text, ''), true);
  perform set_config(
    'request.jwt.claim.role',
    case when p_user_id is null then '' else 'authenticated' end,
    true
  );
end;
$$;

select plan(13);

-- ------------------------------------------------------------
-- Seed: farm, owner, worker, one zone with four trees.
--   issue 1, 2: weeds (open, low and high)
--   issue 3:    blocked dripper (open, medium)
--   issue 4:    weeds, waiting for confirmation (in_review)
-- ------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('70000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'fix-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Fix Owner"}'::jsonb),
  ('70000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'fix-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Fix Worker"}'::jsonb);

insert into public.farms (id, name, code)
values ('71000000-0000-0000-0000-000000000001', 'Fix Farm', 'FIXF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('71000000-0000-0000-0000-000000000001',
   '70000000-0000-0000-0000-000000000001', 'owner'),
  ('71000000-0000-0000-0000-000000000001',
   '70000000-0000-0000-0000-000000000002', 'worker');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values ('71000000-0000-0000-0000-000000000002',
        '71000000-0000-0000-0000-000000000001', 'F', 'Section F', 1);

insert into public.irrigation_zones (id, section_id, code, name)
values ('71000000-0000-0000-0000-000000000003',
        '71000000-0000-0000-0000-000000000002', 'ZCV-F1', 'Zone F1');

insert into public.trees (id, farm_id, section_id, irrigation_zone_id, tree_code)
select ('72000000-0000-0000-0000-00000000000' || i)::uuid,
       '71000000-0000-0000-0000-000000000001',
       '71000000-0000-0000-0000-000000000002',
       '71000000-0000-0000-0000-000000000003',
       'FIX-' || i
from generate_series(1, 4) as i;

insert into public.tree_issues (
  id, farm_id, tree_id, issue_type, severity, status, reported_by_profile_id
)
values
  ('73000000-0000-0000-0000-000000000001', '71000000-0000-0000-0000-000000000001',
   '72000000-0000-0000-0000-000000000001', 'harmful_weed', 'low', 'open',
   '70000000-0000-0000-0000-000000000001'),
  ('73000000-0000-0000-0000-000000000002', '71000000-0000-0000-0000-000000000001',
   '72000000-0000-0000-0000-000000000002', 'harmful_weed', 'high', 'open',
   '70000000-0000-0000-0000-000000000001'),
  ('73000000-0000-0000-0000-000000000003', '71000000-0000-0000-0000-000000000001',
   '72000000-0000-0000-0000-000000000003', 'clogged_dripper', 'medium', 'open',
   '70000000-0000-0000-0000-000000000001'),
  ('73000000-0000-0000-0000-000000000004', '71000000-0000-0000-0000-000000000001',
   '72000000-0000-0000-0000-000000000004', 'harmful_weed', 'low', 'in_review',
   '70000000-0000-0000-0000-000000000001');

create temp table _d (key text primary key, id uuid) on commit drop;

-- ------------------------------------------------------------
-- Rules
-- ------------------------------------------------------------

select test.set_auth('70000000-0000-0000-0000-000000000002');

select throws_ok(
  $sql$ select public.create_issue_fix_task(
    array['73000000-0000-0000-0000-000000000001']::uuid[],
    '70000000-0000-0000-0000-000000000002', 'Weeds') $sql$,
  '42501',
  'Only the owner or agricultural engineer can assign issue work',
  'a worker cannot make fix tasks'
);

select test.set_auth('70000000-0000-0000-0000-000000000001');

select throws_ok(
  $sql$ select public.create_issue_fix_task(
    array['73000000-0000-0000-0000-000000000001',
          '73000000-0000-0000-0000-000000000004']::uuid[],
    '70000000-0000-0000-0000-000000000002', 'Weeds') $sql$,
  '23514',
  'Every issue must be a confirmed open issue in the task farm',
  'an issue waiting for confirmation cannot be fixed yet'
);

select throws_ok(
  $sql$ select public.create_issue_fix_task(
    array['73000000-0000-0000-0000-000000000001']::uuid[],
    '70000000-0000-0000-0000-000000000002', '  ') $sql$,
  '23514',
  'A title is required',
  'a title is required'
);

-- ------------------------------------------------------------
-- One task for two weed issues
-- ------------------------------------------------------------

insert into _d values ('weeds', public.create_issue_fix_task(
  array['73000000-0000-0000-0000-000000000001',
        '73000000-0000-0000-0000-000000000002']::uuid[],
  '70000000-0000-0000-0000-000000000002',
  'Clear weeds · F1',
  p_scheduled_for => current_date + 1,
  p_op_id => '74000000-0000-0000-0000-000000000001'));

select is(
  (select task_type::text from public.tasks where id = (select id from _d where key = 'weeds')),
  'harmful_weed_control',
  'issues of one kind give that kind of task'
);
select is(
  (select priority::text from public.tasks where id = (select id from _d where key = 'weeds')),
  'high',
  'priority is the worst severity'
);
select is(
  (select status::text || ' ' || (scheduled_for - current_date)
     from public.tasks where id = (select id from _d where key = 'weeds')),
  'assigned 1',
  'assigned, on the chosen day'
);
select is(
  (select count(*)::int from public.task_targets
    where task_id = (select id from _d where key = 'weeds') and tree_id is not null),
  2,
  'both trees are targets'
);
select is(
  (select count(*)::int from public.task_tree_issues
    where task_id = (select id from _d where key = 'weeds') and work_state = 'pending'),
  2,
  'both issues are on the task, pending'
);
select is(
  (select count(*)::int from public.tree_issue_claims
    where task_id = (select id from _d where key = 'weeds')
      and claimed_by_profile_id = '70000000-0000-0000-0000-000000000002'
      and is_active),
  2,
  'both issues are claimed for the worker'
);
select is(
  public.create_issue_fix_task(
    array['73000000-0000-0000-0000-000000000001',
          '73000000-0000-0000-0000-000000000002']::uuid[],
    '70000000-0000-0000-0000-000000000002',
    'Clear weeds · F1',
    p_op_id => '74000000-0000-0000-0000-000000000001'),
  (select id from _d where key = 'weeds'),
  'replaying the same operation returns the same task'
);

select throws_ok(
  $sql$ select public.create_issue_fix_task(
    array['73000000-0000-0000-0000-000000000002']::uuid[],
    '70000000-0000-0000-0000-000000000002', 'Again') $sql$,
  '23505',
  'One or more issues are already assigned to another active task',
  'an issue on an active task cannot go on a second one'
);

-- ------------------------------------------------------------
-- Mixed kinds
-- ------------------------------------------------------------

insert into _d values ('mixed', public.create_issue_fix_task(
  array['73000000-0000-0000-0000-000000000003']::uuid[],
  '70000000-0000-0000-0000-000000000002',
  'Dripper'));

select is(
  (select task_type::text from public.tasks where id = (select id from _d where key = 'mixed')),
  'dripper_maintenance',
  'a dripper issue gives a dripper task'
);

select test.set_auth('70000000-0000-0000-0000-000000000002');
select is(
  (select count(*)::int from public.tasks
    where id in (select id from _d)),
  2,
  'the worker sees both tasks'
);

select * from finish();

rollback;
