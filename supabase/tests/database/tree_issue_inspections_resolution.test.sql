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

select plan(90);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('90000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'issue-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Issue Owner"}'::jsonb),
  ('90000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'issue-worker-one@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Issue Worker One"}'::jsonb),
  ('90000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'issue-worker-two@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Issue Worker Two"}'::jsonb),
  ('90000000-0000-0000-0000-000000000004',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'issue-accountant@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Issue Accountant"}'::jsonb),
  ('90000000-0000-0000-0000-000000000005',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'other-farm-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Other Farm Owner"}'::jsonb);

insert into public.farms (id, name, code)
values
  ('91000000-0000-0000-0000-000000000001', 'Issue Farm', 'ISSUE-FARM'),
  ('91000000-0000-0000-0000-000000000002', 'Other Farm', 'OTHER-FARM');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('91000000-0000-0000-0000-000000000001',
   '90000000-0000-0000-0000-000000000001', 'owner'),
  ('91000000-0000-0000-0000-000000000001',
   '90000000-0000-0000-0000-000000000002', 'worker'),
  ('91000000-0000-0000-0000-000000000001',
   '90000000-0000-0000-0000-000000000003', 'worker'),
  ('91000000-0000-0000-0000-000000000001',
   '90000000-0000-0000-0000-000000000004', 'accountant'),
  ('91000000-0000-0000-0000-000000000002',
   '90000000-0000-0000-0000-000000000005', 'owner');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('91000000-0000-0000-0000-000000000010',
   '91000000-0000-0000-0000-000000000001',
   'A', 'Section A', 1),
  ('91000000-0000-0000-0000-000000000011',
   '91000000-0000-0000-0000-000000000002',
   'B', 'Other Section', 1);

insert into public.trees (
  id, farm_id, section_id, tree_code, row_number, tree_number,
  latitude, longitude
)
values
  ('91000000-0000-0000-0000-000000000021',
   '91000000-0000-0000-0000-000000000001',
   '91000000-0000-0000-0000-000000000010',
   'TREE-A-001', 1, 1, 29.000001, 30.000001),
  ('91000000-0000-0000-0000-000000000022',
   '91000000-0000-0000-0000-000000000001',
   '91000000-0000-0000-0000-000000000010',
   'TREE-A-002', 2, 1, 29.000002, 30.000002),
  ('91000000-0000-0000-0000-000000000023',
   '91000000-0000-0000-0000-000000000002',
   '91000000-0000-0000-0000-000000000011',
   'TREE-B-001', 1, 1, 29.100001, 30.100001);

insert into public.tree_issues (
  id, farm_id, tree_id, issue_type, severity, status, description,
  reported_by_profile_id
)
values (
  '91000000-0000-0000-0000-000000000030',
  '91000000-0000-0000-0000-000000000002',
  '91000000-0000-0000-0000-000000000023',
  'other', 'medium', 'open', 'Private issue on another farm',
  '90000000-0000-0000-0000-000000000005'
);

insert into public.tree_issue_events (
  id, farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
  new_status, observed_severity, notes
)
values (
  '91000000-0000-0000-0000-000000000031',
  '91000000-0000-0000-0000-000000000002',
  '91000000-0000-0000-0000-000000000030',
  '91000000-0000-0000-0000-000000000023',
  '90000000-0000-0000-0000-000000000005',
  'detected', 'open', 'medium', 'Private event on another farm'
);

create temporary table feature_results (
  label text primary key,
  id uuid,
  related_id uuid
) on commit drop;

grant select, insert, update, delete on feature_results to authenticated;

-- 1-14: additive schema, RLS, explicit grants, and mutation contracts.
select has_table('public', 'tree_issue_events', 'issue events table exists');
select has_table('public', 'inspection_sessions', 'inspection sessions table exists');
select has_table('public', 'inspection_session_items', 'inspection route items table exists');
select has_table('public', 'inspection_issue_observations', 'inspection observations table exists');
select has_table('public', 'task_tree_issues', 'task issue work table exists');
select has_table('public', 'tree_issue_claims', 'issue claims table exists');

select is(
  (select relrowsecurity from pg_class where oid = 'public.tree_issue_events'::regclass),
  true,
  'issue events have RLS enabled'
);

select ok(
  has_table_privilege('authenticated', 'public.tree_issue_events', 'select'),
  'authenticated has explicit issue-event select privilege'
);

select ok(
  not has_table_privilege('anon', 'public.tree_issue_events', 'select'),
  'anonymous has no issue-event privilege'
);

select has_function(
  'public', 'claim_tree_issue', array['uuid', 'uuid'],
  'claim_tree_issue RPC exists'
);
select has_function(
  'public', 'assign_tree_issue', array['uuid', 'uuid', 'boolean', 'uuid'],
  'manager issue assignment RPC exists'
);
select has_function(
  'public', 'list_manager_tree_issues', array['uuid'],
  'manager issue register RPC exists'
);
select has_function(
  'public', 'resolve_tree_issue', array['uuid', 'uuid', 'text', 'text', 'uuid'],
  'resolve_tree_issue RPC exists'
);
select has_function(
  'public', 'mark_tree_issue_unable_to_fix',
  array['uuid', 'uuid', 'tree_issue_unable_reason', 'text', 'uuid', 'text'],
  'unable-to-fix RPC exists'
);
select has_function(
  'public', 'create_section_inspection',
  array['uuid', 'uuid', 'text', 'jsonb', 'date', 'task_priority',
        'boolean', 'boolean', 'smallint', 'uuid'],
  'create_section_inspection RPC exists'
);
select has_function(
  'public', 'save_inspection_station', array['uuid', 'integer', 'jsonb', 'uuid'],
  'save_inspection_station RPC exists'
);
select has_function(
  'public', 'take_over_inspection', array['uuid', 'uuid'],
  'take_over_inspection RPC exists'
);
select has_function(
  'public', 'get_tree_issue_details', array['uuid'],
  'authorized issue detail RPC exists'
);

-- 15-23: one active bucket, preserved severity, and detection confirmation.
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

insert into feature_results (label, id, related_id)
select 'first_report', tree_issue_id, task_id
from public.report_tree_issue(
  '91000000-0000-0000-0000-000000000021',
  'other', 'low', 'First observation', null,
  '92000000-0000-0000-0000-000000000001'
);

select ok(
  (select id is not null and related_id is not null
   from feature_results where label = 'first_report'),
  'new report returns its issue and review task'
);

select is(
  (select status::text from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'in_review',
  'new quick report starts in review'
);

select is(
  (select count(*)::integer from public.tree_issue_events
   where tree_issue_id = (select id from feature_results where label = 'first_report')
     and event_type = 'detected'),
  1,
  'new report records a detection event'
);

insert into feature_results (label, id, related_id)
select 'second_report', tree_issue_id, task_id
from public.report_tree_issue(
  '91000000-0000-0000-0000-000000000021',
  'other', 'urgent', 'Second observation', null, null
);

select is(
  (select id from feature_results where label = 'second_report'),
  (select id from feature_results where label = 'first_report'),
  'repeated report returns the active bucket'
);

select is(
  (select count(*)::integer from public.tree_issues
   where tree_id = '91000000-0000-0000-0000-000000000021'
     and issue_type = 'other'
     and status in ('open', 'in_review')),
  1,
  'one active tree/type bucket is enforced'
);

select is(
  (select severity::text from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'low',
  'confirmation does not overwrite active severity'
);

select is(
  (select count(*)::integer from public.tree_issue_events
   where tree_issue_id = (select id from feature_results where label = 'first_report')
     and event_type = 'confirmed'),
  1,
  'repeated report records confirmation history'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  format(
    'select public.review_task(%L, %L, %L, null, %L)',
    (select related_id from feature_results where label = 'first_report'),
    'approved', 'Confirmed by owner',
    '92000000-0000-0000-0000-000000000002'
  ),
  'manager can approve a detection review'
);

select is(
  (select status::text from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'open',
  'detection approval confirms instead of resolving'
);

select ok(
  (select resolved_at is null from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'confirmed detection has no resolution timestamp'
);

-- 24-29: limited summaries, accountant denial, and cross-farm isolation.
reset role;
select test.set_auth('90000000-0000-0000-0000-000000000003');
set local role authenticated;

select is(
  (select count(*) from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  0::bigint,
  'unassigned worker cannot read private base issue details'
);

select is(
  (select count(*) from public.list_tree_issue_summaries(
    '91000000-0000-0000-0000-000000000001'
  )),
  1::bigint,
  'operational worker can read safe active summaries'
);

select is(
  (select tree_code || ':' || section_code || ':' || active_issue_count::text
   from public.list_tree_issue_summaries(
     '91000000-0000-0000-0000-000000000001'
   )
   limit 1),
  'TREE-A-001:A:1',
  'safe summary includes location identity and the per-tree active count'
);

select throws_ok(
  $$select * from public.list_tree_issue_summaries(
      '91000000-0000-0000-0000-000000000002'
    )$$,
  '42501',
  'Operational farm membership is required',
  'worker cannot request another farm summary surface'
);

select is(
  (select
     (select count(*) from public.tree_issues
      where id = '91000000-0000-0000-0000-000000000030')
     +
     (select count(*) from public.tree_issue_events
      where tree_issue_id = '91000000-0000-0000-0000-000000000030')),
  0::bigint,
  'worker cannot read another farm private issue or event history'
);

select throws_ok(
  format(
    'select public.get_tree_issue_details(%L)',
    (select id from feature_results where label = 'first_report')
  ),
  '42501',
  'Full issue access is required',
  'unrelated worker cannot call the private issue detail contract'
);

select throws_ok(
  $$select * from public.list_manager_tree_issues(
      '91000000-0000-0000-0000-000000000001'
    )$$,
  '42501',
  'Only the owner or agricultural engineer can view the manager issue register',
  'worker cannot read the manager issue register'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000004');
set local role authenticated;

select throws_ok(
  $$select * from public.list_tree_issue_summaries(
      '91000000-0000-0000-0000-000000000001'
    )$$,
  '42501',
  'Operational farm membership is required',
  'accountant cannot read issue summaries'
);

select is(
  (select
     (select count(*) from public.tree_issues
      where id = (select id from feature_results where label = 'first_report'))
     +
     (select count(*) from public.tree_issue_events
      where tree_issue_id = (select id from feature_results where label = 'first_report'))),
  0::bigint,
  'accountant cannot read private issue or event history'
);

select throws_ok(
  format(
    'select public.get_tree_issue_details(%L)',
    (select id from feature_results where label = 'first_report')
  ),
  '42501',
  'Full issue access is required',
  'accountant cannot call the private issue detail contract'
);

-- Manager register and atomic assignment use a separate confirmed issue so the
-- worker self-claim race below remains independent.
reset role;
insert into public.tree_issues (
  id, farm_id, tree_id, issue_type, severity, status, description,
  reported_by_profile_id
) values (
  '91000000-0000-0000-0000-000000000032',
  '91000000-0000-0000-0000-000000000001',
  '91000000-0000-0000-0000-000000000022',
  'clogged_dripper', 'high', 'open', 'Manager assignment fixture',
  '90000000-0000-0000-0000-000000000002'
);

select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select is(
  (select issue_source from public.list_manager_tree_issues(
    '91000000-0000-0000-0000-000000000001'
  ) where tree_issue_id = '91000000-0000-0000-0000-000000000032'),
  'quick_report',
  'manager register identifies a quick-report source'
);

insert into feature_results (label, id, related_id)
values (
  'manager_assignment',
  public.assign_tree_issue(
    '91000000-0000-0000-0000-000000000032',
    '90000000-0000-0000-0000-000000000003',
    false,
    '92000000-0000-0000-0000-000000000015'
  ),
  '91000000-0000-0000-0000-000000000032'
);

select ok(
  (select id is not null from feature_results where label = 'manager_assignment'),
  'manager atomically creates issue work for a selected worker'
);

select is(
  (select ta.assignee_profile_id::text || ':' || t.requires_engineer_review::text
   from public.tasks t
   join public.task_assignments ta on ta.task_id = t.id and ta.is_active = true
   where t.id = (select id from feature_results where label = 'manager_assignment')),
  '90000000-0000-0000-0000-000000000003:false',
  'manager assignment preserves the selected assignee and review setting'
);

select is(
  (select assigned_name || ':' || is_claimed::text
   from public.list_manager_tree_issues(
     '91000000-0000-0000-0000-000000000001'
   )
   where tree_issue_id = '91000000-0000-0000-0000-000000000032'),
  'Issue Worker Two:true',
  'manager register exposes the accountable worker and active claim state'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

select throws_ok(
  $$select public.assign_tree_issue(
      '91000000-0000-0000-0000-000000000032',
      '90000000-0000-0000-0000-000000000002', true, null
    )$$,
  '42501',
  'Only the owner or agricultural engineer can assign issue work',
  'worker cannot use manager assignment'
);

reset role;
delete from public.tasks
where id = (select id from feature_results where label = 'manager_assignment');
delete from public.tree_issues
where id = '91000000-0000-0000-0000-000000000032';

-- 30-36: online exclusive claim and explicit unable outcome.
reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

insert into feature_results (label, id)
values (
  'unable_task',
  public.claim_tree_issue(
    (select id from feature_results where label = 'first_report'),
    '92000000-0000-0000-0000-000000000003'
  )
);

select ok(
  (select id is not null from feature_results where label = 'unable_task'),
  'worker can claim one confirmed issue'
);

select is(
  (select count(*)::integer
   from public.task_assignments ta
   where ta.task_id = (select id from feature_results where label = 'unable_task')
     and ta.assignee_profile_id = '90000000-0000-0000-0000-000000000002'
     and ta.is_active),
  1,
  'self-claim creates one active task assignment'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000003');
set local role authenticated;

select throws_ok(
  format(
    'select public.claim_tree_issue(%L, null)',
    (select id from feature_results where label = 'first_report')
  ),
  '23505',
  'This issue has already been claimed',
  'second worker cannot claim the same active issue'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

select lives_ok(
  format(
    'select public.mark_tree_issue_unable_to_fix(%L, %L, %L, %L, %L, %L)',
    (select id from feature_results where label = 'unable_task'),
    (select id from feature_results where label = 'first_report'),
    'specialist_required', 'Needs specialist',
    '92000000-0000-0000-0000-000000000004',
    '90000000-0000-0000-0000-000000000002/' ||
      '91000000-0000-0000-0000-000000000001/' ||
      (select id::text from feature_results where label = 'unable_task') ||
      '/unable.jpg'
  ),
  'assigned worker can mark one issue unable to fix'
);

select is(
  (select count(*)::integer
   from public.task_photos
   where task_id = (select id from feature_results where label = 'unable_task')
     and storage_path like '%/unable.jpg'),
  1,
  'unable-to-fix can retain its optional outcome photo'
);

select is(
  (select status::text from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'open',
  'unable to fix leaves the issue active'
);

select is(
  (select work_state::text from public.task_tree_issues
   where task_id = (select id from feature_results where label = 'unable_task')),
  'unable_to_fix',
  'unable outcome is stored per task issue'
);

select throws_ok(
  format(
    'select public.mark_tree_issue_unable_to_fix(%L, %L, %L, null, null)',
    (select id from feature_results where label = 'unable_task'),
    (select id from feature_results where label = 'first_report'),
    'other'
  ),
  '23514',
  'Notes are required when the unable reason is Other',
  'Other unable reason requires notes'
);

select is(
  (select count(*)::integer from public.tree_issue_events
   where tree_issue_id = (select id from feature_results where label = 'first_report')
     and event_type = 'unable_to_fix'),
  1,
  'unable outcome adds one audit event'
);

-- 34-47: immutable complete route and atomic paired station inspection.
reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select throws_ok(
  $$select * from public.create_section_inspection(
      '91000000-0000-0000-0000-000000000010',
      '90000000-0000-0000-0000-000000000002',
      'Invalid route',
      '[{"tree_id":"91000000-0000-0000-0000-000000000021","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"}]'::jsonb
    )$$,
  '23514',
  'Route must include every active section tree exactly once',
  'inspection rejects an incomplete route'
);

insert into feature_results (label, id, related_id)
select 'inspection', inspection_session_id, task_id
from public.create_section_inspection(
  '91000000-0000-0000-0000-000000000010',
  '90000000-0000-0000-0000-000000000002',
  'Section A inspection',
  '[
    {"tree_id":"91000000-0000-0000-0000-000000000021","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"},
    {"tree_id":"91000000-0000-0000-0000-000000000022","sequence_index":2,"corridor_index":1,"station_index":1,"side":"right"}
  ]'::jsonb,
  current_date, 'medium', true, false, 1::smallint,
  '92000000-0000-0000-0000-000000000005'
);

select ok(
  (select id is not null and related_id is not null
   from feature_results where label = 'inspection'),
  'manager creates an assigned inspection and session'
);

select is(
  (select count(*)::integer from public.inspection_session_items
   where session_id = (select id from feature_results where label = 'inspection')),
  2,
  'inspection snapshot contains both section trees'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000003');
set local role authenticated;

select throws_ok(
  format(
    'select public.set_inspection_session_status(%L, %L, null)',
    (select id from feature_results where label = 'inspection'),
    'in_progress'
  ),
  '42501',
  'Only the assigned inspector can change inspection progress',
  'unassigned worker cannot start inspection'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

select lives_ok(
  format(
    'select public.set_inspection_session_status(%L, %L, %L)',
    (select id from feature_results where label = 'inspection'),
    'in_progress', '92000000-0000-0000-0000-000000000006'
  ),
  'assigned inspector starts inspection'
);

select lives_ok(
  format(
    'select public.save_inspection_station(%L, 1, %L::jsonb, %L)',
    (select id from feature_results where label = 'inspection'),
    format(
      '[
        {"tree_id":"91000000-0000-0000-0000-000000000021","no_new_issue_found":false,"selected_issues":[{"issue_type":"pest_or_disease","severity":"high","severity_changed":false,"notes":"Visible pests","photo_storage_path":"90000000-0000-0000-0000-000000000002/91000000-0000-0000-0000-000000000001/%s/inspection-pests.jpg"}]},
        {"tree_id":"91000000-0000-0000-0000-000000000022","no_new_issue_found":true,"selected_issues":[]}
      ]',
      (select related_id from feature_results where label = 'inspection')
    ),
    '92000000-0000-0000-0000-000000000007'
  ),
  'paired station saves atomically'
);

select is(
  (select
     jsonb_array_length(details -> 'observations')::text || ':' ||
     jsonb_array_length(details -> 'linked_tasks')::text || ':' ||
     jsonb_array_length(details -> 'evidence')::text
   from (
     select public.get_tree_issue_details(ti.id) as details
     from public.tree_issues ti
     where ti.tree_id = '91000000-0000-0000-0000-000000000021'
       and ti.issue_type = 'pest_or_disease'
   ) detail_result),
  '1:1:1',
  'authorized detail returns its observation, linked task, and evidence'
);

select is(
  (select count(*)::integer
   from public.task_photos photo
   where photo.storage_path =
     '90000000-0000-0000-0000-000000000002/' ||
     '91000000-0000-0000-0000-000000000001/' ||
     (select related_id::text from feature_results where label = 'inspection') ||
     '/inspection-pests.jpg'),
  1,
  'authorized issue worker can read its attributed evidence metadata'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000003');
set local role authenticated;

select is(
  (select count(*)::integer
   from public.task_photos photo
   where photo.storage_path =
     '90000000-0000-0000-0000-000000000002/' ||
     '91000000-0000-0000-0000-000000000001/' ||
     (select related_id::text from feature_results where label = 'inspection') ||
     '/inspection-pests.jpg'),
  0,
  'unrelated worker cannot read another issue private evidence metadata'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

select is(
  (select count(*)::integer from public.inspection_session_items
   where session_id = (select id from feature_results where label = 'inspection')
     and status = 'inspected'),
  2,
  'both station trees become inspected'
);

select is(
  (select count(*)::integer from public.inspection_session_items
   where session_id = (select id from feature_results where label = 'inspection')
     and no_new_issue_found),
  1,
  'empty selection records no new issue for one tree'
);

select is(
  (select status::text from public.tree_issues
   where tree_id = '91000000-0000-0000-0000-000000000021'
     and issue_type = 'pest_or_disease'),
  'in_review',
  'new inspected issue follows inspection review setting'
);

select is(
  (select status::text from public.tree_issues
   where id = (select id from feature_results where label = 'first_report')),
  'open',
  'not observed during inspection does not resolve existing issue'
);

select lives_ok(
  format(
    'select public.submit_inspection_session(%L, %L, %L)',
    (select id from feature_results where label = 'inspection'),
    'Inspection complete', '92000000-0000-0000-0000-000000000008'
  ),
  'assigned inspector submits complete inspection'
);

select is(
  (select status::text from public.tasks
   where id = (select related_id from feature_results where label = 'inspection')),
  'needs_engineer_review',
  'submitted inspection enters task review'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  format(
    'select public.review_task(%L, %L, %L, null, %L)',
    (select related_id from feature_results where label = 'inspection'),
    'approved', 'Inspection approved',
    '92000000-0000-0000-0000-000000000009'
  ),
  'manager approves submitted inspection'
);

select is(
  (select status::text from public.tree_issues
   where tree_id = '91000000-0000-0000-0000-000000000021'
     and issue_type = 'pest_or_disease'),
  'open',
  'inspection approval confirms detected issue'
);

select is(
  (select count(*)::integer from public.tree_issues
   where tree_id = '91000000-0000-0000-0000-000000000022'),
  0,
  'no new issue observation creates no issue occurrence'
);

select is(
  (select inspected_trees from public.inspection_sessions
   where id = (select id from feature_results where label = 'inspection')),
  2,
  'submitted session keeps complete progress'
);

insert into feature_results (label, id)
select 'pest_issue', ti.id
from public.tree_issues ti
where ti.tree_id = '91000000-0000-0000-0000-000000000021'
  and ti.issue_type = 'pest_or_disease'
  and ti.status = 'open';

-- 52-62: individual reviewed resolution and a later occurrence.
reset role;
select test.set_auth('90000000-0000-0000-0000-000000000003');
set local role authenticated;

insert into feature_results (label, id, related_id)
values (
  'resolution_task',
  public.claim_tree_issue(
    (select id from feature_results where label = 'pest_issue'),
    '92000000-0000-0000-0000-000000000010'
  ),
  (select id from feature_results where label = 'pest_issue')
);

select ok(
  (select id is not null from feature_results where label = 'resolution_task'),
  'worker claims confirmed inspected issue'
);

select lives_ok(
  format(
    'select public.resolve_tree_issue(%L, %L, %L, null, %L)',
    (select id from feature_results where label = 'resolution_task'),
    (select related_id from feature_results where label = 'resolution_task'),
    'Fixed separately', '92000000-0000-0000-0000-000000000011'
  ),
  'worker resolves one explicitly linked issue'
);

select is(
  (select work_state::text from public.task_tree_issues
   where task_id = (select id from feature_results where label = 'resolution_task')),
  'resolution_submitted',
  'review-required resolution is submitted individually'
);

select is(
  (select status::text from public.tree_issues
   where id = (select related_id from feature_results where label = 'resolution_task')),
  'open',
  'issue remains active before resolution approval'
);

select lives_ok(
  format(
    'select public.complete_task(%L, %L, false, %L)',
    (select id from feature_results where label = 'resolution_task'),
    'Issue handled', '92000000-0000-0000-0000-000000000012'
  ),
  'worker completes task after individual issue outcome'
);

select is(
  (select status::text from public.tasks
   where id = (select id from feature_results where label = 'resolution_task')),
  'needs_engineer_review',
  'self-claim task reuses required engineer review'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  format(
    'select public.review_task(%L, %L, %L, null, %L)',
    (select id from feature_results where label = 'resolution_task'),
    'approved', 'Resolution approved',
    '92000000-0000-0000-0000-000000000013'
  ),
  'manager approves submitted individual resolution'
);

select is(
  (select status::text from public.tree_issues
   where id = (select related_id from feature_results where label = 'resolution_task')),
  'resolved',
  'resolution approval closes only the linked issue'
);

select is(
  (select work_state::text from public.task_tree_issues
   where task_id = (select id from feature_results where label = 'resolution_task')),
  'resolved',
  'approved work item becomes resolved'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

insert into feature_results (label, id, related_id)
select 'later_occurrence', tree_issue_id, task_id
from public.report_tree_issue(
  '91000000-0000-0000-0000-000000000021',
  'pest_or_disease', 'medium', 'Pests returned', null,
  '92000000-0000-0000-0000-000000000014'
);

select isnt(
  (select id from feature_results where label = 'later_occurrence'),
  (select related_id from feature_results where label = 'resolution_task'),
  'later detection creates a new occurrence after resolution'
);

select is(
  (select count(*)::integer from public.tree_issues
   where tree_id = '91000000-0000-0000-0000-000000000021'
     and issue_type = 'pest_or_disease'),
  2,
  'resolved and later active occurrences both remain in history'
);

-- 82-88: explicit, audited, manager-only inspection takeover.
reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

insert into feature_results (label, id, related_id)
select 'takeover_inspection', inspection_session_id, task_id
from public.create_section_inspection(
  '91000000-0000-0000-0000-000000000010',
  '90000000-0000-0000-0000-000000000002',
  'Takeover inspection',
  '[
    {"tree_id":"91000000-0000-0000-0000-000000000021","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"},
    {"tree_id":"91000000-0000-0000-0000-000000000022","sequence_index":2,"corridor_index":1,"station_index":1,"side":"right"}
  ]'::jsonb,
  current_date, 'medium', true, false, 1::smallint,
  '92000000-0000-0000-0000-000000000020'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000004');
set local role authenticated;

select throws_ok(
  format(
    'select public.take_over_inspection(%L, %L)',
    (select id from feature_results where label = 'takeover_inspection'),
    '92000000-0000-0000-0000-000000000021'
  ),
  '42501',
  'Only the owner or agricultural engineer can take over an inspection',
  'accountant cannot take over an inspection'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  format(
    'select public.take_over_inspection(%L, %L)',
    (select id from feature_results where label = 'takeover_inspection'),
    '92000000-0000-0000-0000-000000000022'
  ),
  'manager can explicitly take over an unfinished inspection'
);

select is(
  (select inspector_profile_id
   from public.inspection_sessions
   where id = (select id from feature_results where label = 'takeover_inspection')),
  '90000000-0000-0000-0000-000000000001'::uuid,
  'takeover changes the single session editor'
);

select is(
  (select assignee_profile_id
   from public.task_assignments
   where task_id = (select related_id from feature_results
                    where label = 'takeover_inspection')
     and is_active),
  '90000000-0000-0000-0000-000000000001'::uuid,
  'takeover replaces the active task assignment'
);

select is(
  (select count(*)::integer
   from public.task_activity_log
   where task_id = (select related_id from feature_results
                    where label = 'takeover_inspection')
     and action = 'assigned'
     and note like 'Inspection taken over from inspector %'),
  1,
  'takeover is recorded in task history'
);

reset role;
select test.set_auth('90000000-0000-0000-0000-000000000002');
set local role authenticated;

select throws_ok(
  format(
    'select public.set_inspection_session_status(%L, %L, null)',
    (select id from feature_results where label = 'takeover_inspection'),
    'in_progress'
  ),
  '42501',
  'Only the assigned inspector can change inspection progress',
  'previous inspector loses edit authority immediately'
);

reset role;

select ok(
  not has_function_privilege(
    'anon',
    'public.take_over_inspection(uuid, uuid)',
    'EXECUTE'
  ),
  'anonymous role cannot execute inspection takeover'
);

select ok(
  has_function_privilege(
    'authenticated',
    'public.take_over_inspection(uuid, uuid)',
    'EXECUTE'
  ),
  'authenticated role can execute inspection takeover'
);

select * from finish();

rollback;
