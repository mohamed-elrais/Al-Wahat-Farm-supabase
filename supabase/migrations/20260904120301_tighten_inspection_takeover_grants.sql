-- Supabase's project-level default privileges grant new public functions to
-- API roles explicitly. Revoke every inherited/default API grant before
-- restoring the one role allowed to call this manager-authorized RPC.
revoke all on function public.take_over_inspection(uuid, uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.take_over_inspection(uuid, uuid)
  to authenticated;
