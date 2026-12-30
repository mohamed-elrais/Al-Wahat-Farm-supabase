-- Watering schedules by voice (al_wahat_farm_flutter VOICE_ASSISTANT.md,
-- "8. Watering schedules"). The owner and the agricultural engineer can say
-- "اعملي جدول ري للـ٣ أيام الجايين الساعة ٨ الصبح لمدة نص ساعة"; the server
-- offers it like every other voice change and, on the green button, runs the
-- connector's create_operation_plan as the person (public.create_operation_plan
-- still checks that they are the owner or the engineer).
--
-- The only change here: the offered tool may also be create_operation_plan.

alter table public.voice_pending_actions
  drop constraint voice_pending_actions_tool_check;

alter table public.voice_pending_actions
  add constraint voice_pending_actions_tool_check
    check (tool in ('record_inventory', 'start_task', 'complete_task', 'create_operation_plan'));
