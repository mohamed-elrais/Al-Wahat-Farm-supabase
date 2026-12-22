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

-- A connected app (the Claude connector): Supabase's OAuth server adds
-- client_id to the token's claims.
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

select plan(22);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('70000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'mcp-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"MCP Owner"}'::jsonb),
  ('70000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'mcp-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"MCP Worker"}'::jsonb),
  ('70000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'mcp-outsider@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"MCP Outsider"}'::jsonb);

insert into public.farms (id, name, code)
values
  ('71000000-0000-0000-0000-000000000001', 'MCP Farm', 'MCPF'),
  ('71000000-0000-0000-0000-000000000009', 'Other MCP Farm', 'OMCP');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('71000000-0000-0000-0000-000000000001',
   '70000000-0000-0000-0000-000000000001', 'owner'),
  ('71000000-0000-0000-0000-000000000001',
   '70000000-0000-0000-0000-000000000002', 'worker'),
  ('71000000-0000-0000-0000-000000000009',
   '70000000-0000-0000-0000-000000000003', 'owner');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('71000000-0000-0000-0000-000000000002',
   '71000000-0000-0000-0000-000000000001', 'M', 'Section M', 1);

-- Pits record their creator from the session, so create them as the owner.
select test.set_auth('70000000-0000-0000-0000-000000000001');

insert into public.planting_pits (id, farm_id, section_id, pit_code)
values
  ('72000000-0000-0000-0000-000000000001',
   '71000000-0000-0000-0000-000000000001',
   '71000000-0000-0000-0000-000000000002', 'TEST-PIT-1'),
  ('72000000-0000-0000-0000-000000000002',
   '71000000-0000-0000-0000-000000000001',
   '71000000-0000-0000-0000-000000000002', 'TEST-PIT-2');

insert into public.push_subscriptions (profile_id, endpoint, p256dh, auth)
values
  ('70000000-0000-0000-0000-000000000001',
   'https://push.example.test/owner-1', 'key', 'secret'),
  ('70000000-0000-0000-0000-000000000001',
   'https://push.example.test/owner-2', 'key', 'secret');

-- ------------------------------------------------------------
-- 1-4: schema.
-- ------------------------------------------------------------
select has_table('public', 'mcp_audit_log', 'mcp_audit_log table exists');

select is(
  (select relrowsecurity from pg_class where oid = 'public.mcp_audit_log'::regclass),
  true,
  'mcp_audit_log has RLS enabled'
);

-- Every public table, including ones added by later migrations, must carry
-- the restrictive no-delete policy. A new table without it fails here.
select is(
  (
    select coalesce(array_agg(c.relname::text order by c.relname), '{}')
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relkind in ('r', 'p')
      and not exists (
        select 1 from pg_policy p
        where p.polrelid = c.oid
          and p.polname = 'no_deletes_from_oauth_clients'
          and p.polcmd = 'd'
          and not p.polpermissive
      )
  ),
  '{}'::text[],
  'every public table blocks deletes from OAuth tokens'
);

select ok(
  exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'no_deletes_from_oauth_clients'
      and permissive = 'RESTRICTIVE' and cmd = 'DELETE'
  ),
  'storage.objects blocks deletes from OAuth tokens'
);

-- ------------------------------------------------------------
-- 5-8: an owner's OAuth token deletes nothing; the app session still can.
-- ------------------------------------------------------------
select test.set_oauth_auth('70000000-0000-0000-0000-000000000001', 'claude-test-client');
set local role authenticated;

select is(
  (select count(*) from public.planting_pits),
  2::bigint,
  'owner OAuth token can read planting pits'
);

with deleted as (
  delete from public.planting_pits
  where id = '72000000-0000-0000-0000-000000000001'
  returning id
)
select is(
  (select count(*) from deleted),
  0::bigint,
  'owner OAuth token cannot delete a planting pit'
);

select throws_ok(
  $$select public.delete_push_subscription('https://push.example.test/owner-1')$$,
  '42501',
  'Connected apps cannot delete anything',
  'OAuth token cannot call delete_push_subscription'
);

reset role;
select test.set_auth('70000000-0000-0000-0000-000000000001');
set local role authenticated;

with deleted as (
  delete from public.planting_pits
  where id = '72000000-0000-0000-0000-000000000002'
  returning id
)
select is(
  (select count(*) from deleted),
  1::bigint,
  'owner app session can still delete a planting pit'
);

-- ------------------------------------------------------------
-- 9-10: delete_push_subscription still works for the app.
-- ------------------------------------------------------------
select lives_ok(
  $$select public.delete_push_subscription('https://push.example.test/owner-2')$$,
  'owner app session can remove a push subscription'
);

reset role;
select is(
  (select array_agg(endpoint order by endpoint) from public.push_subscriptions
   where profile_id = '70000000-0000-0000-0000-000000000001'),
  array['https://push.example.test/owner-1']::text[],
  'only the app session removed a push subscription'
);

-- ------------------------------------------------------------
-- 11-16: who may write audit rows.
-- ------------------------------------------------------------
select test.set_oauth_auth('70000000-0000-0000-0000-000000000002', 'claude-test-client');
set local role authenticated;

select lives_ok(
  $$insert into public.mcp_audit_log (client_id, farm_id, tool, op_id, result_id)
    values ('claude-test-client', '71000000-0000-0000-0000-000000000001',
            'create_farm_task', '73000000-0000-0000-0000-000000000001', 'task-1')$$,
  'worker OAuth token can log its own tool call'
);

select throws_ok(
  $$insert into public.mcp_audit_log (client_id, tool)
    values ('another-client', 'list_tasks')$$,
  '42501',
  null,
  'OAuth token cannot log under another client_id'
);

select throws_ok(
  $$insert into public.mcp_audit_log (user_id, client_id, tool)
    values ('70000000-0000-0000-0000-000000000001', 'claude-test-client', 'list_tasks')$$,
  '42501',
  null,
  'OAuth token cannot log as another user'
);

select throws_ok(
  $$insert into public.mcp_audit_log (client_id, farm_id, tool)
    values ('claude-test-client', '71000000-0000-0000-0000-000000000009', 'list_tasks')$$,
  '42501',
  null,
  'OAuth token cannot log against a farm the user is not in'
);

select throws_ok(
  $$update public.mcp_audit_log set error = 'changed'$$,
  '42501',
  null,
  'audit rows cannot be updated'
);

reset role;
select test.set_auth('70000000-0000-0000-0000-000000000002');
set local role authenticated;

select throws_ok(
  $$insert into public.mcp_audit_log (client_id, tool)
    values ('claude-test-client', 'list_tasks')$$,
  '42501',
  null,
  'an app session (no client_id) cannot write audit rows'
);

-- ------------------------------------------------------------
-- 17-20: who may read audit rows.
-- ------------------------------------------------------------
select is(
  (select count(*) from public.mcp_audit_log),
  0::bigint,
  'a worker cannot read audit rows'
);

reset role;
select test.set_auth('70000000-0000-0000-0000-000000000001');
set local role authenticated;

select is(
  (select tool from public.mcp_audit_log),
  'create_farm_task',
  'the farm owner reads calls made by the farm''s members'
);

reset role;
select test.set_auth('70000000-0000-0000-0000-000000000003');
set local role authenticated;

select is(
  (select count(*) from public.mcp_audit_log),
  0::bigint,
  'another farm''s owner cannot read the audit rows'
);

reset role;
select test.set_auth(null);
set local role anon;

select throws_ok(
  $$select count(*) from public.mcp_audit_log$$,
  '42501',
  null,
  'anonymous callers cannot read audit rows'
);

-- ------------------------------------------------------------
-- 21-22: audit rows cannot be deleted, even by the owner's app session.
-- ------------------------------------------------------------
reset role;
select test.set_auth('70000000-0000-0000-0000-000000000001');
set local role authenticated;

select throws_ok(
  $$delete from public.mcp_audit_log$$,
  '42501',
  null,
  'audit rows cannot be deleted'
);

reset role;
select is(
  (select count(*) from public.mcp_audit_log),
  1::bigint,
  'the audit row is still there'
);

select * from finish();

rollback;
