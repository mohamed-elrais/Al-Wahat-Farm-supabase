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

select plan(6);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('82000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-limit-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Limit Owner"}'::jsonb),
  ('82000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-limit-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Limit Worker"}'::jsonb);

insert into public.farms (id, name, code)
values ('83000000-0000-0000-0000-000000000001', 'TEST Limit Farm', 'TLF');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('83000000-0000-0000-0000-000000000001',
   '82000000-0000-0000-0000-000000000001', 'owner'),
  ('83000000-0000-0000-0000-000000000001',
   '82000000-0000-0000-0000-000000000002', 'worker');

-- The owner has no daily limit; the worker keeps the default.
insert into private.voice_limit_overrides (profile_id, daily_limit, reason)
values ('82000000-0000-0000-0000-000000000001', null, 'TEST owner testing');

select test.set_auth('82000000-0000-0000-0000-000000000001');
set local role authenticated;

do $$
begin
  for i in 1..3 loop
    perform public.voice_begin_request(
      '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 2, 3, 10
    );
  end loop;
end;
$$;

select is(
  (public.voice_begin_request(
    '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 2, 3, 10
  ) ->> 'allowed')::boolean,
  true,
  'a person with a null override has no daily limit'
);

select is(
  public.voice_begin_request(
    '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 2, 3, 10
  ) ->> 'limit',
  null,
  'the answer shows no limit for them'
);

select throws_ok(
  $$ select * from private.voice_limit_overrides $$,
  '42501', null,
  'overrides cannot be read through the API'
);

reset role;
select test.set_auth('82000000-0000-0000-0000-000000000002');
set local role authenticated;

select is(
  (public.voice_begin_request(
    '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 1, 3, 10
  ) ->> 'allowed')::boolean,
  true,
  'a worker''s first request is allowed'
);

select is(
  public.voice_begin_request(
    '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 1, 3, 10
  ) ->> 'reason',
  'daily_limit',
  'a worker without an override keeps the daily limit'
);

reset role;
update private.voice_limit_overrides set daily_limit = 5
where profile_id = '82000000-0000-0000-0000-000000000001';
select test.set_auth('82000000-0000-0000-0000-000000000001');
set local role authenticated;

select is(
  public.voice_begin_request(
    '83000000-0000-0000-0000-000000000001', 'typed', 'سؤال', '{}', 2, 3, 10
  ) ->> 'reason',
  'daily_limit',
  'setting a number brings a limit back (5, already used)'
);

reset role;

select * from finish();

rollback;
