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

select plan(53);

-- ------------------------------------------------------------
-- Seed: farm A with an owner (..01), an engineer (..02), a worker (..03)
-- and an observer-owner (..04); section A with two trees and two weed
-- issues. Farm B with one task, for the one-farm rule.
-- ------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
select ('c0000000-0000-0000-0000-00000000000' || i)::uuid,
       '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       'cancel-' || i || '@example.test', '', now(), now(), now(),
       '{"provider":"email","providers":["email"]}'::jsonb,
       jsonb_build_object('full_name', 'Cancel Person ' || i)
from generate_series(1, 4) as i;

insert into public.farms (id, name, code)
values ('c1000000-0000-0000-0000-000000000001', 'Cancel Farm', 'CANF'),
       ('c1000000-0000-0000-0000-000000000009', 'Other Farm', 'OTHF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('c1000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', 'owner'),
  ('c1000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000002', 'agricultural_engineer'),
  ('c1000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000003', 'worker'),
  ('c1000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000004', 'observer_owner'),
  ('c1000000-0000-0000-0000-000000000009', 'c0000000-0000-0000-0000-000000000001', 'owner');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values ('c1000000-0000-0000-0000-000000000002',
        'c1000000-0000-0000-0000-000000000001', 'A', 'Section A', 1);

insert into public.irrigation_zones (id, section_id, code, name)
values ('c1000000-0000-0000-0000-000000000003',
        'c1000000-0000-0000-0000-000000000002', 'ZCV-A1', 'Zone A1');

insert into public.trees (id, farm_id, section_id, irrigation_zone_id, tree_code)
select ('c2000000-0000-0000-0000-00000000000' || i)::uuid,
       'c1000000-0000-0000-0000-000000000001',
       'c1000000-0000-0000-0000-000000000002',
       'c1000000-0000-0000-0000-000000000003',
       'CAN-' || i
from generate_series(1, 2) as i;

insert into public.tree_issues (
  id, farm_id, tree_id, issue_type, severity, status, reported_by_profile_id
)
values
  ('c3000000-0000-0000-0000-000000000001', 'c1000000-0000-0000-0000-000000000001',
   'c2000000-0000-0000-0000-000000000001', 'harmful_weed', 'low', 'open',
   'c0000000-0000-0000-0000-000000000001');

insert into public.tasks (id, farm_id, task_type, title, created_by_profile_id)
values ('c4000000-0000-0000-0000-000000000009', 'c1000000-0000-0000-0000-000000000009',
        'general', 'Other farm task', 'c0000000-0000-0000-0000-000000000001');

create temp table _t (key text primary key, id uuid) on commit drop;
grant all on _t to authenticated;

select test.set_auth('c0000000-0000-0000-0000-000000000001');

insert into _t
select k, public.create_farm_task(
  'c1000000-0000-0000-0000-000000000001', 'general', 'TEST ' || k,
  p_section_id => 'c1000000-0000-0000-0000-000000000002',
  p_assignee_profile_ids => case when k = 'draft' then '{}'::uuid[]
    else array['c0000000-0000-0000-0000-000000000003']::uuid[] end)
from unnest(array['one', 'two', 'draft', 'done']) as k;

insert into _t values ('fix', public.create_issue_fix_task(
  array['c3000000-0000-0000-0000-000000000001']::uuid[],
  'c0000000-0000-0000-0000-000000000003', 'TEST weeds'));

insert into _t
select 'inspection', task_id
from public.create_section_inspection(
  'c1000000-0000-0000-0000-000000000002',
  'c0000000-0000-0000-0000-000000000003',
  'TEST inspection',
  '[
    {"tree_id":"c2000000-0000-0000-0000-000000000001","sequence_index":1,"corridor_index":1,"station_index":1,"side":"left"},
    {"tree_id":"c2000000-0000-0000-0000-000000000002","sequence_index":2,"corridor_index":1,"station_index":1,"side":"right"}
  ]'::jsonb);

update public.tasks set status = 'completed', completed_at = now()
where id = (select id from _t where key = 'done');

-- 1-3
select has_function('public', 'cancel_tasks', array['uuid[]', 'text', 'uuid'], 'cancel_tasks exists');
select has_function('public', 'delete_tasks', array['uuid[]', 'text', 'uuid'], 'delete_tasks exists');
select has_function('public', 'restore_task', array['uuid', 'uuid'], 'restore_task exists');

-- ------------------------------------------------------------
-- Who may cancel
-- ------------------------------------------------------------

select test.set_auth('c0000000-0000-0000-0000-000000000003');
set local role authenticated;

-- 4
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'one')], 'Mistake') $$,
  '42501', 'Only the owner or agricultural engineer can cancel tasks',
  'a worker cannot cancel');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000004');
set local role authenticated;

-- 5
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'one')], 'Mistake') $$,
  '42501', 'Only the owner or agricultural engineer can cancel tasks',
  'an observer-owner cannot cancel');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;

-- 6-9
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'one')], '   ') $$,
  '22023', 'A reason is required', 'a reason is required');
select throws_ok(
  $$ select public.cancel_tasks('{}'::uuid[], 'Mistake') $$,
  '22023', 'Choose at least one task', 'at least one task');
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'done')], 'Mistake') $$,
  '23514', 'Only tasks that are not done can be cancelled', 'a done task cannot be cancelled');
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'one'),
       'c4000000-0000-0000-0000-000000000009'::uuid], 'Mistake') $$,
  '22023', 'All tasks must be on the same farm', 'tasks from two farms are refused');

-- 10-14: the engineer cancels one task
select is(
  public.cancel_tasks(array[(select id from _t where key = 'one')], ' Duplicate ',
    'c5000000-0000-0000-0000-000000000001'),
  1, 'the engineer cancels a task');
select is(
  public.cancel_tasks(array[(select id from _t where key = 'one')], 'Duplicate',
    'c5000000-0000-0000-0000-000000000001'),
  0, 'the same op id does nothing the second time');

reset role;
select results_eq(
  $$ select status::text, cancelled_from_status::text, cancellation_reason,
            cancelled_by_profile_id
     from public.tasks where id = (select id from _t where key = 'one') $$,
  $$ values ('cancelled', 'assigned', 'Duplicate',
            'c0000000-0000-0000-0000-000000000002'::uuid) $$,
  'the task is cancelled with who, why and where it came from');
select is(
  (select count(*)::int from public.task_activity_log
   where task_id = (select id from _t where key = 'one') and action = 'cancelled'),
  1, 'one cancelled line in the history');


select is(
  (select count(*)::int from public.notifications
   where task_id = (select id from _t where key = 'one') and kind = 'task_cancelled'
     and profile_id = 'c0000000-0000-0000-0000-000000000003'),
  1, 'the worker is told the task was cancelled');

-- 15: the worker can still open a cancelled task
select test.set_auth('c0000000-0000-0000-0000-000000000003');
set local role authenticated;
select is(
  (select count(*)::int from public.tasks where id = (select id from _t where key = 'one')),
  1, 'the worker can still read a cancelled task');

-- 16-17: cancelling twice is refused; the engineer cannot delete
reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select throws_ok(
  $$ select public.cancel_tasks(array[(select id from _t where key = 'one')], 'Again') $$,
  '23514', 'Only tasks that are not done can be cancelled', 'a cancelled task cannot be cancelled again');
select throws_ok(
  $$ select public.delete_tasks(array[(select id from _t where key = 'two')], 'Mistake') $$,
  '42501', 'Only the owner can delete tasks', 'the engineer cannot delete');

-- ------------------------------------------------------------
-- The owner deletes a cancelled task and an assigned one together
-- ------------------------------------------------------------

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;

-- 18
select is(
  public.delete_tasks(array[(select id from _t where key = 'one'),
                            (select id from _t where key = 'two')],
    'Made by mistake'),
  2, 'the owner deletes two tasks');

-- 19-20
select is(
  (select count(*)::int from public.tasks
   where id in (select id from _t where key in ('one', 'two'))
     and deleted_at is not null and status = 'cancelled'),
  2, 'the owner still reads both, marked deleted');
select throws_ok(
  $$ select public.delete_tasks(array[(select id from _t where key = 'two')], 'Again') $$,
  '23514', 'This task is already deleted', 'deleting twice is refused');

reset role;

-- 21-23
select is(
  (select count(*)::int from public.notifications
   where task_id = (select id from _t where key = 'two') and kind = 'task_cancelled'),
  0, 'deleting sends no cancelled notice');
select is(
  (select cancellation_reason from public.tasks where id = (select id from _t where key = 'two')),
  'Made by mistake', 'a deleted task keeps the reason as its cancel reason');
select is(
  (select count(*)::int from public.task_activity_log
   where task_id in (select id from _t where key in ('one', 'two'))
     and action = 'cancelled' and metadata ->> 'event' = 'deleted'),
  2, 'a deleted line for each task');

-- 24-27: nobody else can read the deleted tasks
select test.set_auth('c0000000-0000-0000-0000-000000000003');
set local role authenticated;
select is(
  (select count(*)::int from public.tasks where id in (select id from _t where key in ('one', 'two'))),
  0, 'the worker cannot read deleted tasks');
select is(
  (select count(*)::int from public.notifications
   where task_id in (select id from _t where key in ('one', 'two'))),
  0, 'the worker no longer sees notices about deleted tasks');
select is(
  (select count(*)::int from public.task_assignments
   where task_id in (select id from _t where key in ('one', 'two'))),
  0, 'the worker cannot read their assignments on deleted tasks');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select is(
  (select count(*)::int from public.tasks where id in (select id from _t where key in ('one', 'two'))),
  0, 'the engineer cannot read deleted tasks');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000004');
set local role authenticated;
-- 28
select is(
  (select count(*)::int from public.tasks where id in (select id from _t where key in ('one', 'two'))),
  0, 'the observer-owner cannot read deleted tasks');

-- ------------------------------------------------------------
-- Restore
-- ------------------------------------------------------------

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
-- 29
select throws_ok(
  $$ select public.restore_task((select id from _t where key = 'two')) $$,
  '42501', 'Only the owner can restore this task', 'the engineer cannot restore a deleted task');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
-- 30-31
select is(
  public.restore_task((select id from _t where key = 'two')) ->> 'status',
  'assigned', 'the owner restores a deleted task to Assigned');
select throws_ok(
  $$ select public.restore_task((select id from _t where key = 'draft')) $$,
  '23514', 'Only a cancelled task can be restored', 'an open task cannot be restored');

reset role;
-- 32-33
select results_eq(
  $$ select status::text, deleted_at, cancelled_at, cancellation_reason
     from public.tasks where id = (select id from _t where key = 'two') $$,
  $$ values ('assigned', null::timestamptz, null::timestamptz, null::text) $$,
  'the restored task is clean');
select is(
  (select count(*)::int from public.notifications
   where task_id = (select id from _t where key = 'two') and kind = 'task_restored'
     and profile_id = 'c0000000-0000-0000-0000-000000000003'),
  1, 'the worker is told the task is back');

select test.set_auth('c0000000-0000-0000-0000-000000000003');
set local role authenticated;
-- 34
select is(
  (select count(*)::int from public.tasks where id = (select id from _t where key = 'two')),
  1, 'the worker reads the restored task again');

-- ------------------------------------------------------------
-- An issue-fix task gives its issues back, and gets them again
-- ------------------------------------------------------------

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select public.cancel_tasks(array[(select id from _t where key = 'fix')], 'No longer needed');
reset role;

-- 35-36
select is(
  (select count(*)::int from public.tree_issue_claims
   where task_id = (select id from _t where key = 'fix') and is_active),
  0, 'cancelling releases the issue claims');
select is(
  (select linked_task_id from public.tree_issues where id = 'c3000000-0000-0000-0000-000000000001'),
  null::uuid, 'the issue is no longer linked to the cancelled task');

select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
-- 37-38
select is(
  (public.restore_task((select id from _t where key = 'fix')) ->> 'issues_not_restored')::int,
  0, 'restoring gives the issue back');
reset role;
select is(
  (select count(*)::int from public.tree_issue_claims
   where task_id = (select id from _t where key = 'fix') and is_active),
  1, 'the claim is active again');

select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select public.cancel_tasks(array[(select id from _t where key = 'fix')], 'No longer needed');
insert into _t values ('fix2', public.create_issue_fix_task(
  array['c3000000-0000-0000-0000-000000000001']::uuid[],
  'c0000000-0000-0000-0000-000000000003', 'TEST weeds again'));
-- 39-40
select is(
  (public.restore_task((select id from _t where key = 'fix')) ->> 'issues_not_restored')::int,
  1, 'an issue another task took stays with that task');
reset role;
select is(
  (select task_id from public.tree_issue_claims
   where tree_issue_id = 'c3000000-0000-0000-0000-000000000001' and is_active),
  (select id from _t where key = 'fix2'), 'the new task keeps the issue');

-- ------------------------------------------------------------
-- An inspection is cancelled and restored with its task
-- ------------------------------------------------------------

select test.set_auth('c0000000-0000-0000-0000-000000000003');
set local role authenticated;
select public.set_inspection_session_status(
  (select id from public.inspection_sessions where task_id = (select id from _t where key = 'inspection')),
  'in_progress');

reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select public.cancel_tasks(array[(select id from _t where key = 'inspection')], 'Duplicate');
reset role;
-- 41
select results_eq(
  $$ select status::text, cancelled_from_status::text from public.inspection_sessions
     where task_id = (select id from _t where key = 'inspection') $$,
  $$ values ('cancelled', 'in_progress') $$,
  'cancelling the task cancels its inspection');

select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select public.restore_task((select id from _t where key = 'inspection'));
reset role;
-- 42-43
select results_eq(
  $$ select s.status::text, t.status::text from public.inspection_sessions s
     join public.tasks t on t.id = s.task_id
     where s.task_id = (select id from _t where key = 'inspection') $$,
  $$ values ('paused', 'in_progress') $$,
  'a running inspection comes back paused, its task in progress');
select is(
  (select count(*)::int from public.inspection_session_items
   where session_id = (select id from public.inspection_sessions
                       where task_id = (select id from _t where key = 'inspection'))),
  2, 'the inspection keeps its stations');

-- 44-46: the inspection screen's cancel uses the same step
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select lives_ok(
  format('select public.set_inspection_session_status(%L, %L, null)',
    (select id from public.inspection_sessions where task_id = (select id from _t where key = 'inspection')),
    'cancelled'),
  'the engineer cancels the inspection from its screen');
reset role;
select results_eq(
  $$ select status::text, cancellation_reason, cancelled_from_status::text from public.tasks
     where id = (select id from _t where key = 'inspection') $$,
  $$ values ('cancelled', 'Inspection cancelled', 'in_progress') $$,
  'its task is cancelled the same way');

-- The engineer may undo their own cancel right away.
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select is(
  public.restore_task((select id from _t where key = 'inspection')) ->> 'status',
  'in_progress', 'the engineer undoes their own cancel');

-- 47: but not one older than 10 minutes
reset role;
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select public.cancel_tasks(array[(select id from _t where key = 'draft')], 'Not needed');
reset role;
update public.tasks set cancelled_at = now() - interval '11 minutes'
where id = (select id from _t where key = 'draft');
select test.set_auth('c0000000-0000-0000-0000-000000000002');
set local role authenticated;
select throws_ok(
  $$ select public.restore_task((select id from _t where key = 'draft')) $$,
  '42501', 'Only the owner can restore this task', 'the engineer cannot restore an old cancel');

-- 48: a task with nobody on it, cancelled before this change, goes back to draft
reset role;
update public.tasks set cancelled_from_status = null
where id = (select id from _t where key = 'draft');
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select is(
  public.restore_task((select id from _t where key = 'draft')) ->> 'status',
  'draft', 'an old cancel with nobody assigned comes back as draft');

-- ------------------------------------------------------------
-- Rules on the table
-- ------------------------------------------------------------

reset role;
-- 49
select throws_ok(
  $$ update public.tasks set deleted_at = now()
     where id = (select id from _t where key = 'draft') $$,
  '23514', null, 'a deleted task must be cancelled');

-- 50-52: the app's users still cannot change tasks directly
select test.set_auth('c0000000-0000-0000-0000-000000000001');
set local role authenticated;
select throws_ok(
  $$ update public.tasks set deleted_at = now() where id = (select id from _t where key = 'draft') $$,
  '42501', null, 'the owner cannot mark a task deleted by hand');
select throws_ok(
  $$ delete from public.tasks where id = (select id from _t where key = 'draft') $$,
  '42501', null, 'the owner cannot really delete a task');
reset role;
select is(
  (select count(*)::int from public.tasks where id in (select id from _t)),
  7, 'every task row is still there');

-- 53: only actions that app versions already out can read
select is(
  (select count(*)::int from public.task_activity_log
   where task_id in (select id from _t) and action::text not in (
     'created', 'assigned', 'unassigned', 'started', 'completed',
     'flagged_for_review', 'reviewed_approved', 'reviewed_returned',
     'commented', 'cancelled', 'photo_added')),
  0, 'no history action the current app cannot read');

select * from finish();

rollback;
