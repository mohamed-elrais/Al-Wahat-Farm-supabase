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

select plan(30);

-- ------------------------------------------------------------
-- Seed one managed farm, a second farm, sections, and zones.
-- ------------------------------------------------------------

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('60000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'pit-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Pit Owner"}'::jsonb),
  ('60000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'pit-engineer@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Pit Engineer"}'::jsonb),
  ('60000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'pit-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"Pit Worker"}'::jsonb);

insert into public.farms (id, name, code)
values
  ('61000000-0000-0000-0000-000000000001', 'Pit Farm', 'PITF'),
  ('61000000-0000-0000-0000-000000000009', 'Other Pit Farm', 'OPIT');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('61000000-0000-0000-0000-000000000001',
   '60000000-0000-0000-0000-000000000001', 'owner'),
  ('61000000-0000-0000-0000-000000000001',
   '60000000-0000-0000-0000-000000000002', 'agricultural_engineer'),
  ('61000000-0000-0000-0000-000000000001',
   '60000000-0000-0000-0000-000000000003', 'worker');

insert into public.farm_sections (id, farm_id, code, name, sort_order)
values
  ('61000000-0000-0000-0000-000000000002',
   '61000000-0000-0000-0000-000000000001', 'E', 'Section E', 1),
  ('61000000-0000-0000-0000-000000000003',
   '61000000-0000-0000-0000-000000000001', 'L', 'Section L', 2),
  ('61000000-0000-0000-0000-000000000008',
   '61000000-0000-0000-0000-000000000009', 'X', 'Foreign Section', 1);

insert into public.irrigation_zones (id, section_id, code, name)
values
  ('61000000-0000-0000-0000-000000000004',
   '61000000-0000-0000-0000-000000000002', 'E-01', 'Section E Zone'),
  ('61000000-0000-0000-0000-000000000005',
   '61000000-0000-0000-0000-000000000003', 'L-01', 'Section L Zone');

-- ------------------------------------------------------------
-- 1-5: schema, enum, RLS, and explicit grants.
-- ------------------------------------------------------------

select has_table('public', 'planting_pits', 'planting_pits table exists');

select is(
  (
    select array_agg(e.enumlabel::text order by e.enumsortorder)
    from pg_enum e
    join pg_type t on t.oid = e.enumtypid
    join pg_namespace n on n.oid = t.typnamespace
    where n.nspname = 'public' and t.typname = 'planting_pit_status'
  ),
  array['planned', 'marked', 'dug', 'prepared', 'completed', 'cancelled']::text[],
  'planting pit statuses are defined in lifecycle order'
);

select is(
  (select relrowsecurity from pg_class where oid = 'public.planting_pits'::regclass),
  true,
  'planting_pits has RLS enabled'
);

select ok(
  has_table_privilege('authenticated', 'public.planting_pits', 'select'),
  'authenticated role has explicit select privilege'
);

select ok(
  not has_table_privilege('anon', 'public.planting_pits', 'select'),
  'anonymous role has no planting-pit access'
);

-- ------------------------------------------------------------
-- 6-8: owner creates a planned pit with clean lifecycle fields.
-- ------------------------------------------------------------

select test.set_auth('60000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  $$insert into public.planting_pits (
      id, farm_id, section_id, irrigation_zone_id, pit_code,
      row_number, pit_number, latitude, longitude
    ) values (
      '62000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      '61000000-0000-0000-0000-000000000004',
      'PIT-E-R01-001', 1, 1, 28.295100, 28.750180
    )$$,
  'owner can create a planting pit'
);

select is(
  (select status::text from public.planting_pits
   where id = '62000000-0000-0000-0000-000000000001'),
  'planned',
  'new pits start as planned'
);

select is(
  (select num_nonnulls(marked_at, dug_at, prepared_at, completed_at, cancelled_at)
   from public.planting_pits
   where id = '62000000-0000-0000-0000-000000000001'),
  0,
  'planned pits have no lifecycle timestamps'
);

-- ------------------------------------------------------------
-- 9-11: workers can read but cannot mutate.
-- ------------------------------------------------------------

reset role;
select test.set_auth('60000000-0000-0000-0000-000000000003');
set local role authenticated;

select is(
  (select count(*) from public.planting_pits),
  1::bigint,
  'worker can see pits in their farm'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-WORKER'
    )$$,
  '42501',
  null,
  'worker cannot create planting pits'
);

with changed as (
  update public.planting_pits
  set notes = 'worker edit'
  where id = '62000000-0000-0000-0000-000000000001'
  returning 1
)
select is(
  (select count(*) from changed),
  0::bigint,
  'worker updates affect no planting pits'
);

-- ------------------------------------------------------------
-- 12-18: hierarchy and shape constraints.
-- ------------------------------------------------------------

reset role;
select test.set_auth('60000000-0000-0000-0000-000000000001');
set local role authenticated;

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000008',
      'PIT-FOREIGN'
    )$$,
  '23514',
  'The selected section does not belong to this farm',
  'a pit cannot use a section from another farm'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, irrigation_zone_id, pit_code
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      '61000000-0000-0000-0000-000000000005',
      'PIT-WRONG-ZONE'
    )$$,
  '23514',
  'The selected irrigation zone does not belong to this section',
  'a pit zone must belong to its section'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code, row_number
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-HALF-GRID', 2
    )$$,
  '23514',
  null,
  'row and pit numbers must be provided together'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code, latitude
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-HALF-COORDINATE', 28.295100
    )$$,
  '23514',
  null,
  'latitude and longitude must be provided together'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code, latitude, longitude
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-BAD-LATITUDE', 91, 28.750180
    )$$,
  '23514',
  null,
  'pit latitude must be valid'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-E-R01-001'
    )$$,
  '23505',
  null,
  'pit codes are unique within a farm'
);

select throws_ok(
  $$insert into public.planting_pits (
      farm_id, section_id, pit_code, row_number, pit_number
    ) values (
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-E-DUPLICATE-POSITION', 1, 1
    )$$,
  '23505',
  null,
  'grid positions are unique within a section'
);

-- ------------------------------------------------------------
-- 19-26: forward-only lifecycle and server-managed timestamps.
-- ------------------------------------------------------------

select lives_ok(
  $$update public.planting_pits
    set status = 'marked'
    where id = '62000000-0000-0000-0000-000000000001'$$,
  'planned pit can be marked'
);

select ok(
  (select marked_at is not null from public.planting_pits
   where id = '62000000-0000-0000-0000-000000000001'),
  'marking records marked_at automatically'
);

select throws_ok(
  $$update public.planting_pits
    set status = 'prepared'
    where id = '62000000-0000-0000-0000-000000000001'$$,
  '23514',
  'Invalid planting pit status transition: marked -> prepared',
  'lifecycle stages cannot be skipped'
);

select lives_ok(
  $sql$
    do $body$
    begin
      update public.planting_pits
      set status = 'dug'
      where id = '62000000-0000-0000-0000-000000000001';

      update public.planting_pits
      set status = 'prepared'
      where id = '62000000-0000-0000-0000-000000000001';

      update public.planting_pits
      set status = 'completed'
      where id = '62000000-0000-0000-0000-000000000001';
    end
    $body$
  $sql$,
  'pit advances through dug, prepared, and completed'
);

select is(
  (select status::text || ':' ||
      num_nonnulls(marked_at, dug_at, prepared_at, completed_at, cancelled_at)
   from public.planting_pits
   where id = '62000000-0000-0000-0000-000000000001'),
  'completed:4',
  'completed pit has all four successful lifecycle timestamps'
);

select throws_ok(
  $$update public.planting_pits
    set status = 'cancelled'
    where id = '62000000-0000-0000-0000-000000000001'$$,
  '23514',
  'Invalid planting pit status transition: completed -> cancelled',
  'completed pits are terminal'
);

select throws_ok(
  $$update public.planting_pits
    set created_by_profile_id = '60000000-0000-0000-0000-000000000002'
    where id = '62000000-0000-0000-0000-000000000001'$$,
  '23514',
  'The planting pit creator cannot be changed',
  'pit creator is immutable'
);

select throws_ok(
  $$update public.planting_pits
    set completed_at = completed_at + interval '1 second'
    where id = '62000000-0000-0000-0000-000000000001'$$,
  '23514',
  'Planting pit lifecycle timestamps are managed automatically',
  'clients cannot edit lifecycle timestamps directly'
);

-- ------------------------------------------------------------
-- 27-30: engineer management, delete policy, and tree isolation.
-- ------------------------------------------------------------

reset role;
select test.set_auth('60000000-0000-0000-0000-000000000002');
set local role authenticated;

select lives_ok(
  $$insert into public.planting_pits (
      id, farm_id, section_id, pit_code, row_number, pit_number
    ) values (
      '62000000-0000-0000-0000-000000000002',
      '61000000-0000-0000-0000-000000000001',
      '61000000-0000-0000-0000-000000000002',
      'PIT-E-R01-002', 1, 2
    )$$,
  'agricultural engineer can create pits'
);

reset role;
select test.set_auth('60000000-0000-0000-0000-000000000003');
set local role authenticated;

with removed as (
  delete from public.planting_pits
  where id = '62000000-0000-0000-0000-000000000002'
  returning 1
)
select is(
  (select count(*) from removed),
  0::bigint,
  'worker deletes affect no planting pits'
);

reset role;
select test.set_auth('60000000-0000-0000-0000-000000000001');
set local role authenticated;

select lives_ok(
  $$delete from public.planting_pits
    where id = '62000000-0000-0000-0000-000000000002'$$,
  'owner can administratively delete a pit'
);

select is(
  (select count(*) from public.trees
   where farm_id = '61000000-0000-0000-0000-000000000001'),
  0::bigint,
  'planting-pit operations never create tree rows'
);

select * from finish();

rollback;
