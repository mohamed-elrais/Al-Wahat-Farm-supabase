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

select plan(24);

-- ------------------------------------------------------------
-- Seed: farm, owner, worker, two sections.
--   Section X, zone X1: 10 trees. Water issues on 3 trees (one urgent,
--     reported 20 days ago), a weed issue on a 4th tree.
--   Section Y, zone Y1: 5 trees, never inspected, no issues.
--   Tasks: one overdue (worker), one done today on time, one waiting
--     for review, one with nobody assigned.
--   Inspection: 6 trees of X checked 2 days ago, 2 more 30 days ago.
-- ------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('60000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'dash-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Dash Owner"}'::jsonb),
  ('60000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'dash-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Dash Worker"}'::jsonb);

insert into public.farms (id, name, code)
values ('61000000-0000-0000-0000-000000000001', 'Dash Farm', 'DASH');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('61000000-0000-0000-0000-000000000001',
   '60000000-0000-0000-0000-000000000001', 'owner'),
  ('61000000-0000-0000-0000-000000000001',
   '60000000-0000-0000-0000-000000000002', 'worker');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('61000000-0000-0000-0000-000000000002',
   '61000000-0000-0000-0000-000000000001', 'X', 'Section X', 1),
  ('61000000-0000-0000-0000-000000000003',
   '61000000-0000-0000-0000-000000000001', 'Y', 'Section Y', 2);

insert into public.irrigation_zones (id, section_id, code, name)
values
  ('61000000-0000-0000-0000-000000000004',
   '61000000-0000-0000-0000-000000000002', 'ZCV-X1', 'Zone X1'),
  ('61000000-0000-0000-0000-000000000005',
   '61000000-0000-0000-0000-000000000003', 'ZCV-Y1', 'Zone Y1');

do $$
begin
  for i in 1..10 loop
    insert into public.trees (id, farm_id, section_id, irrigation_zone_id, tree_code)
    values (('62000000-0000-0000-0000-0000000000' || lpad(i::text, 2, '0'))::uuid,
            '61000000-0000-0000-0000-000000000001',
            '61000000-0000-0000-0000-000000000002',
            '61000000-0000-0000-0000-000000000004',
            'DASH-X-' || lpad(i::text, 2, '0'));
  end loop;
  for i in 1..5 loop
    insert into public.trees (farm_id, section_id, irrigation_zone_id, tree_code)
    values ('61000000-0000-0000-0000-000000000001',
            '61000000-0000-0000-0000-000000000003',
            '61000000-0000-0000-0000-000000000005',
            'DASH-Y-' || lpad(i::text, 2, '0'));
  end loop;
end;
$$;

insert into public.tree_issues (
  farm_id, tree_id, issue_type, severity, status, reported_by_profile_id,
  reported_at
)
values
  ('61000000-0000-0000-0000-000000000001',
   '62000000-0000-0000-0000-000000000001', 'insufficient_irrigation',
   'urgent', 'open', '60000000-0000-0000-0000-000000000001',
   now() - interval '20 days'),
  ('61000000-0000-0000-0000-000000000001',
   '62000000-0000-0000-0000-000000000002', 'clogged_dripper',
   'low', 'open', '60000000-0000-0000-0000-000000000001',
   now() - interval '2 days'),
  ('61000000-0000-0000-0000-000000000001',
   '62000000-0000-0000-0000-000000000003', 'excess_irrigation',
   'medium', 'in_review', '60000000-0000-0000-0000-000000000001',
   now() - interval '1 day'),
  ('61000000-0000-0000-0000-000000000001',
   '62000000-0000-0000-0000-000000000004', 'harmful_weed',
   'low', 'open', '60000000-0000-0000-0000-000000000001',
   now() - interval '1 day');

-- Inspection: 8 trees checked, 6 of them recently.
insert into public.tasks (
  id, farm_id, section_id, task_type, title, status, created_by_profile_id,
  completed_by_profile_id, completed_at
)
values (
  '64000000-0000-0000-0000-000000000001',
  '61000000-0000-0000-0000-000000000001',
  '61000000-0000-0000-0000-000000000002',
  'tree_inspection', 'Inspect X', 'completed',
  '60000000-0000-0000-0000-000000000001',
  '60000000-0000-0000-0000-000000000001', now() - interval '2 days'
);

insert into public.inspection_sessions (
  id, farm_id, section_id, task_id, inspector_profile_id,
  created_by_profile_id, starting_tree_id, status, total_stations, total_trees,
  inspected_trees, started_at, submitted_at, created_at
)
values (
  '63000000-0000-0000-0000-000000000001',
  '61000000-0000-0000-0000-000000000001',
  '61000000-0000-0000-0000-000000000002',
  '64000000-0000-0000-0000-000000000001',
  '60000000-0000-0000-0000-000000000001',
  '60000000-0000-0000-0000-000000000001',
  '62000000-0000-0000-0000-000000000001',
  'submitted', 10, 10, 8, now() - interval '30 days',
  now() - interval '2 days', now() - interval '30 days'
);

insert into public.inspection_session_items (
  session_id, tree_id, sequence_index, corridor_index, station_index, side,
  tree_code, status, observed_by_profile_id, observed_at
)
select '63000000-0000-0000-0000-000000000001', t.id, n, 1, n, 'single',
       t.tree_code, 'inspected', '60000000-0000-0000-0000-000000000001',
       case when n <= 6 then now() - interval '2 days'
            else now() - interval '30 days' end
from (
  select tr.id, tr.tree_code, row_number() over (order by tr.tree_code)::integer as n
  from public.trees tr
  where tr.section_id = '61000000-0000-0000-0000-000000000002'
) t
where t.n <= 8;

select test.set_auth('60000000-0000-0000-0000-000000000001');

create temp table _d (key text primary key, id uuid) on commit drop;

insert into _d values ('overdue', public.create_farm_task(
  '61000000-0000-0000-0000-000000000001', 'general', 'Overdue job',
  p_section_id => '61000000-0000-0000-0000-000000000002',
  p_scheduled_for => current_date - 3,
  p_assignee_profile_ids => array['60000000-0000-0000-0000-000000000002']::uuid[]));

insert into _d values ('today_done', public.create_farm_task(
  '61000000-0000-0000-0000-000000000001', 'general', 'Done today',
  p_section_id => '61000000-0000-0000-0000-000000000002',
  p_scheduled_for => (now() at time zone 'Africa/Cairo')::date,
  p_assignee_profile_ids => array['60000000-0000-0000-0000-000000000002']::uuid[]));

insert into _d values ('review', public.create_farm_task(
  '61000000-0000-0000-0000-000000000001', 'general', 'Waits for review',
  p_section_id => '61000000-0000-0000-0000-000000000003',
  p_scheduled_for => (now() at time zone 'Africa/Cairo')::date,
  p_requires_engineer_review => true,
  p_assignee_profile_ids => array['60000000-0000-0000-0000-000000000002']::uuid[]));

insert into _d values ('unassigned', public.create_farm_task(
  '61000000-0000-0000-0000-000000000001', 'general', 'Nobody yet',
  p_section_id => '61000000-0000-0000-0000-000000000003',
  p_scheduled_for => (now() at time zone 'Africa/Cairo')::date + 2));

select test.set_auth('60000000-0000-0000-0000-000000000002');
select public.start_assigned_task((select id from _d where key = 'today_done'));
select public.complete_task((select id from _d where key = 'today_done'));
select public.complete_task((select id from _d where key = 'review'),
  p_requires_engineer_review => true);

-- ------------------------------------------------------------
-- Access
-- ------------------------------------------------------------

select throws_ok(
  $sql$ select public.get_owner_dashboard('61000000-0000-0000-0000-000000000001') $sql$,
  '42501',
  'Only the owner or agricultural engineer can view the dashboard',
  'a worker cannot read the dashboard'
);

select test.set_auth('60000000-0000-0000-0000-000000000001');

create temp table _r on commit drop as
select public.get_owner_dashboard('61000000-0000-0000-0000-000000000001') as d;

create temp table _rx on commit drop as
select public.get_owner_dashboard(
  '61000000-0000-0000-0000-000000000001',
  '61000000-0000-0000-0000-000000000003') as d;

-- ------------------------------------------------------------
-- Attention
-- ------------------------------------------------------------

select is((select (d #>> '{attention,urgent_issues}')::int from _r), 1,
  'one urgent issue');
select is((select (d #>> '{attention,issues_to_confirm}')::int from _r), 1,
  'one issue waiting for confirmation');
select is((select (d #>> '{attention,issues_without_task}')::int from _r), 1,
  'only the 20-day-old confirmed issue counts as having no task');
select is((select (d #>> '{attention,overdue_tasks}')::int from _r), 1,
  'one overdue task');
select is((select (d #>> '{attention,tasks_to_review}')::int from _r), 1,
  'one task waits for review');
select is((select (d #>> '{attention,unassigned_tasks}')::int from _r), 1,
  'one task has nobody assigned');

-- ------------------------------------------------------------
-- Today
-- ------------------------------------------------------------

select is((select (d #>> '{today,total}')::int from _r), 2,
  'two tasks today');
select is((select (d #>> '{today,done}')::int from _r), 2,
  'done includes the task waiting for review');
select is((
  select (p ->> 'overdue')::int
  from _r, jsonb_array_elements(d #> '{today,people}') p
  where p ->> 'profile_id' = '60000000-0000-0000-0000-000000000002'
), 1, 'the worker has one overdue task');
select ok((
  select p ->> 'last_activity_today' is not null
  from _r, jsonb_array_elements(d #> '{today,people}') p
  where p ->> 'profile_id' = '60000000-0000-0000-0000-000000000002'
), 'the worker''s activity today is recorded');

-- ------------------------------------------------------------
-- Coverage and issues
-- ------------------------------------------------------------

select is((select (d #>> '{coverage,total_trees}')::int from _r), 15,
  'fifteen active trees');
select is((select (d #>> '{coverage,checked_recently}')::int from _r), 6,
  'six trees checked in the last 14 days');
select is((select (d #>> '{coverage,ever_checked}')::int from _r), 8,
  'eight trees ever checked');
select is((select d #>> '{coverage,next_section_id}' from _r),
  '61000000-0000-0000-0000-000000000003',
  'the never-checked section is next');
select is((select (d #>> '{issues,open_total}')::int from _r), 4,
  'four open issues');
select is((select (d #>> '{issues,by_type,harmful_weed}')::int from _r), 1,
  'one weed issue');

-- ------------------------------------------------------------
-- Focus
-- ------------------------------------------------------------

select is((select d #>> '{focus,0,zone_code}' from _r), 'ZCV-X1',
  'zone X1 is the top priority');
select is((select (d #>> '{focus,0,water_trees}')::int from _r), 3,
  'three trees in X1 have water problems');
select ok((select (d #>> '{focus,0,line_problem}')::boolean from _r),
  'three of ten trees is a line problem');
select is((select (d #>> '{focus,0,score}')::int from _r),
  4 + 2 + 1 + 1 + 2 + 3,
  'score = urgent + medium + 2 low + one old issue + line problem');
select is((select jsonb_array_length(d #> '{focus,0,assignable_issue_ids}') from _r), 3,
  'the three confirmed, unclaimed issues can go on a fix task');

-- ------------------------------------------------------------
-- Section filter and period
-- ------------------------------------------------------------

select is((select (d #>> '{issues,open_total}')::int from _rx), 0,
  'section Y has no issues');
select is((select (d #>> '{attention,unassigned_tasks}')::int from _rx), 1,
  'the unassigned task is in section Y');

select * from finish();

rollback;
