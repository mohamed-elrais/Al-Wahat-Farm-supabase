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

select plan(10);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at,
  raw_app_meta_data, raw_user_meta_data
)
values
  ('8c000000-0000-0000-0000-000000000001',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-summary-owner@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Owner"}'::jsonb),
  ('8c000000-0000-0000-0000-000000000002',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-summary-worker@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TESTWorker Salah"}'::jsonb),
  ('8c000000-0000-0000-0000-000000000003',
   '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
   'voice-summary-observer@example.test', '', now(), now(), now(),
   '{"provider":"email","providers":["email"]}'::jsonb,
   '{"full_name":"TEST Observer"}'::jsonb);

insert into public.farms (id, name, code)
values ('8d000000-0000-0000-0000-000000000001', 'TEST Summary Farm', 'TSM');

insert into public.farm_memberships (farm_id, profile_id, role)
values
  ('8d000000-0000-0000-0000-000000000001', '8c000000-0000-0000-0000-000000000001', 'owner'),
  ('8d000000-0000-0000-0000-000000000001', '8c000000-0000-0000-0000-000000000002', 'worker'),
  ('8d000000-0000-0000-0000-000000000001', '8c000000-0000-0000-0000-000000000003', 'observer_owner');

-- A day of voice use by the worker, written directly as the test runner:
-- two requests, one stock-out confirmed with the green button, one offer
-- cancelled (not counted), and one limited request (not counted).
insert into public.voice_log (id, user_id, farm_id, farm_day, source, heard_text, outcome)
values
  ('8e000000-0000-0000-0000-000000000001', '8c000000-0000-0000-0000-000000000002',
   '8d000000-0000-0000-0000-000000000001', date '2026-12-20', 'voice', 'TEST شيل ٣ كوع', 'answered'),
  ('8e000000-0000-0000-0000-000000000002', '8c000000-0000-0000-0000-000000000002',
   '8d000000-0000-0000-0000-000000000001', date '2026-12-20', 'voice', 'TEST مهامي', 'answered'),
  ('8e000000-0000-0000-0000-000000000003', '8c000000-0000-0000-0000-000000000002',
   '8d000000-0000-0000-0000-000000000001', date '2026-12-20', 'voice', 'TEST', 'limited');

insert into public.voice_pending_actions (
  voice_log_id, user_id, farm_id, choice_group, tool, args, summary, status,
  expires_at, decided_at
)
values
  ('8e000000-0000-0000-0000-000000000001', '8c000000-0000-0000-0000-000000000002',
   '8d000000-0000-0000-0000-000000000001', gen_random_uuid(), 'record_inventory',
   '{"quantity": -3}', 'هسحب ٣ كوع TEST، كوع TEST، من المخزن. موافق؟', 'confirmed',
   timestamptz '2026-12-20 10:02+02', timestamptz '2026-12-20 10:01+02'),
  ('8e000000-0000-0000-0000-000000000002', '8c000000-0000-0000-0000-000000000002',
   '8d000000-0000-0000-0000-000000000001', gen_random_uuid(), 'start_task',
   '{}', 'هبدأ مهمة TEST ري. موافق؟', 'cancelled',
   timestamptz '2026-12-20 11:02+02', timestamptz '2026-12-20 11:01+02');

select is(
  private.notify_voice_summary(date '2026-12-20'),
  1,
  'one summary row, for the owner only'
);

select is(
  (select count(*)::int from public.notifications
   where kind = 'voice_summary'
     and profile_id in ('8c000000-0000-0000-0000-000000000002',
                        '8c000000-0000-0000-0000-000000000003')),
  0,
  'the worker and the observer owner get none'
);

select is(
  (select data ->> 'requests' from public.notifications
   where profile_id = '8c000000-0000-0000-0000-000000000001' and kind = 'voice_summary'),
  '2',
  'limited requests are not counted'
);

select is(
  (select data ->> 'changes' from public.notifications
   where profile_id = '8c000000-0000-0000-0000-000000000001' and kind = 'voice_summary'),
  '1',
  'only confirmed changes are counted'
);

select is(
  (select data ->> 'details' from public.notifications
   where profile_id = '8c000000-0000-0000-0000-000000000001' and kind = 'voice_summary'),
  E'TESTWorker: 2 طلب، 1 تغيير\n- سحب ٣ كوع TEST من المخزن.',
  'the details list each person and each confirmed change once'
);

select ok(
  (select push_due_at is not null from public.notifications
   where profile_id = '8c000000-0000-0000-0000-000000000001' and kind = 'voice_summary'),
  'it goes out as a push like other notifications'
);

select is(
  private.notify_voice_summary(date '2026-12-20'),
  0,
  'a second run for the same day writes nothing'
);

select is(
  private.notify_voice_summary(date '2026-12-21'),
  0,
  'a day with no voice use writes nothing'
);

select is(
  private.run_voice_summary(timestamptz '2026-12-20 19:10+02'),
  0,
  'the hourly job writes only in the 20:00 Cairo hour'
);

select is(
  (select t.title from private.notification_text(
     'voice_summary', '{"changes": 1, "requests": 2, "people": 1}'::jsonb, 'ar') t),
  '🎙️ المساعد الصوتي النهارده',
  'the push has an Arabic title'
);

select * from finish();

rollback;
