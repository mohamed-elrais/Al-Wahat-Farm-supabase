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

select plan(12);

-- ------------------------------------------------------------
-- Seed: owner and worker; section X (zone X1, 5 trees, checked
-- yesterday) and section Y (3 trees, never checked).
--   2 recent water issues in X1 (40% of the zone: a line problem)
--   1 urgent weed issue in Y, 3 days old, nobody on it
--   the worker has a task today and has done nothing
-- ------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('80000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'alert-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Alert Owner"}'::jsonb),
  ('80000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'alert-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Alert Worker"}'::jsonb);

insert into public.farms (id, name, code)
values ('81000000-0000-0000-0000-000000000001', 'Alert Farm', 'ALRT');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('81000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000001', 'owner'),
  ('81000000-0000-0000-0000-000000000001',
   '80000000-0000-0000-0000-000000000002', 'worker');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('81000000-0000-0000-0000-000000000002',
   '81000000-0000-0000-0000-000000000001', 'X', 'Section X', 1),
  ('81000000-0000-0000-0000-000000000003',
   '81000000-0000-0000-0000-000000000001', 'Y', 'Section Y', 2);

insert into public.irrigation_zones (id, section_id, code, name)
values
  ('81000000-0000-0000-0000-000000000004',
   '81000000-0000-0000-0000-000000000002', 'IRR-ZCV-X-SM02-03', 'Zone X1'),
  ('81000000-0000-0000-0000-000000000005',
   '81000000-0000-0000-0000-000000000003', 'IRR-ZCV-Y-SM01-01', 'Zone Y1');

insert into public.trees (id, farm_id, section_id, irrigation_zone_id, tree_code)
select ('82000000-0000-0000-0000-00000000000' || i)::uuid,
       '81000000-0000-0000-0000-000000000001',
       case when i <= 5 then '81000000-0000-0000-0000-000000000002'::uuid
            else '81000000-0000-0000-0000-000000000003'::uuid end,
       case when i <= 5 then '81000000-0000-0000-0000-000000000004'::uuid
            else '81000000-0000-0000-0000-000000000005'::uuid end,
       'ALRT-' || i
from generate_series(1, 8) as i;

insert into public.tree_issues (
  farm_id, tree_id, issue_type, severity, status, reported_by_profile_id,
  reported_at
)
values
  ('81000000-0000-0000-0000-000000000001',
   '82000000-0000-0000-0000-000000000001', 'insufficient_irrigation', 'low',
   'open', '80000000-0000-0000-0000-000000000001', now() - interval '1 day'),
  ('81000000-0000-0000-0000-000000000001',
   '82000000-0000-0000-0000-000000000002', 'clogged_dripper', 'medium',
   'open', '80000000-0000-0000-0000-000000000001', now() - interval '1 day'),
  ('81000000-0000-0000-0000-000000000001',
   '82000000-0000-0000-0000-000000000006', 'harmful_weed', 'urgent',
   'open', '80000000-0000-0000-0000-000000000001', now() - interval '3 days');

insert into public.tasks (
  id, farm_id, section_id, task_type, title, status, created_by_profile_id,
  completed_by_profile_id, completed_at
)
values (
  '84000000-0000-0000-0000-000000000001',
  '81000000-0000-0000-0000-000000000001',
  '81000000-0000-0000-0000-000000000002',
  'tree_inspection', 'Inspect X', 'completed',
  '80000000-0000-0000-0000-000000000001',
  '80000000-0000-0000-0000-000000000001', now() - interval '1 day'
);

insert into public.inspection_sessions (
  id, farm_id, section_id, task_id, inspector_profile_id,
  created_by_profile_id, starting_tree_id, status, total_stations,
  total_trees, inspected_trees, started_at, submitted_at, created_at
)
values (
  '83000000-0000-0000-0000-000000000001',
  '81000000-0000-0000-0000-000000000001',
  '81000000-0000-0000-0000-000000000002',
  '84000000-0000-0000-0000-000000000001',
  '80000000-0000-0000-0000-000000000001',
  '80000000-0000-0000-0000-000000000001',
  '82000000-0000-0000-0000-000000000001',
  'submitted', 5, 5, 5, now() - interval '1 day',
  now() - interval '1 day', now() - interval '1 day'
);

insert into public.inspection_session_items (
  session_id, tree_id, sequence_index, corridor_index, station_index, side,
  tree_code, status, observed_by_profile_id, observed_at
)
select '83000000-0000-0000-0000-000000000001', tr.id, n, 1, n, 'single',
       tr.tree_code, 'inspected', '80000000-0000-0000-0000-000000000001',
       now() - interval '1 day'
from (
  select id, tree_code, row_number() over (order by tree_code)::integer as n
  from public.trees
  where section_id = '81000000-0000-0000-0000-000000000002'
) tr;

select test.set_auth('80000000-0000-0000-0000-000000000001');
select public.create_farm_task(
  '81000000-0000-0000-0000-000000000001', 'general', 'Clear the drain',
  p_section_id => '81000000-0000-0000-0000-000000000003',
  p_scheduled_for => (now() at time zone 'Africa/Cairo')::date,
  p_assignee_profile_ids => array['80000000-0000-0000-0000-000000000002']::uuid[]);
select test.set_auth(null);

create temp table _t (
  today date,
  saturday date
) on commit drop;
insert into _t
select d, d + ((6 - extract(isodow from d)::integer + 7) % 7)
from (select (now() at time zone 'Africa/Cairo')::date as d) x;

create or replace function test.owner_alerts(p_kind text)
returns setof public.notifications
language sql
as $$
  select * from public.notifications
  where profile_id = '80000000-0000-0000-0000-000000000001'
    and kind = p_kind;
$$;

-- ------------------------------------------------------------
-- Saturday 08:00: sections not checked
-- ------------------------------------------------------------

select ok(
  private.run_dashboard_alerts((select saturday from _t) + time '08:00') >= 1,
  'Saturday 08:00 sends the weekly check'
);
select is(
  (select data ->> 'codes' from test.owner_alerts('sections_not_checked')),
  'Y',
  'only the section nobody checked is listed'
);
select is(
  private.run_dashboard_alerts((select saturday from _t) + time '08:00'),
  0,
  'the weekly check is sent once'
);

-- ------------------------------------------------------------
-- 09:00: unhandled urgent issues and line problems
-- ------------------------------------------------------------

select ok(
  private.run_dashboard_alerts((select today from _t) + time '09:00') >= 0,
  '09:00 runs'
);
select is(
  (select (data ->> 'count')::int from test.owner_alerts('issues_unhandled')
    where dedupe_key = 'issues_unhandled:' || (select today from _t)),
  1,
  'the urgent issue nobody is on is counted'
);
select ok(
  (select urgent from test.owner_alerts('issues_unhandled')
    where dedupe_key = 'issues_unhandled:' || (select today from _t)),
  'an urgent issue pushes even in quiet hours'
);
select is(
  (select data ->> 'zone' || ' ' || (data ->> 'water_trees') || '/'
          || (data ->> 'trees')
     from test.owner_alerts('line_problem')),
  'X · SM02-03 2/5',
  'two of five trees with water problems is a line problem'
);
select is(
  (select count(*)::int from public.notifications
    where profile_id = '80000000-0000-0000-0000-000000000002'
      and kind in ('issues_unhandled', 'line_problem')),
  0,
  'workers do not get managers'' alerts'
);

-- ------------------------------------------------------------
-- 10:00: workers who have not started
-- ------------------------------------------------------------

select ok(
  private.run_dashboard_alerts((select today from _t) + time '10:00') >= 0,
  '10:00 runs'
);
select is(
  (select data ->> 'names' from test.owner_alerts('people_not_started')
    where dedupe_key = 'people_not_started:' || (select today from _t)),
  'Alert Worker',
  'the worker with work today and nothing recorded is named'
);

-- ------------------------------------------------------------
-- Push text
-- ------------------------------------------------------------

select is(
  (select title from private.notification_text(
    'line_problem', '{"zone":"X · SM02-03","water_trees":2,"trees":5}', 'en')),
  '💧 Irrigation line problem: X · SM02-03',
  'line problem push title'
);
select is(
  (select body from private.notification_text(
    'daily_summary',
    '{"completed":3,"issues":1,"review":0,"overdue":4}', 'en')),
  '3 tasks done · 1 new issues · 0 waiting for review · 4 overdue',
  'the evening summary counts overdue tasks'
);

select * from finish();

rollback;
