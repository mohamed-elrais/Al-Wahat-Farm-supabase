-- Claude connector (MCP server) support, 2026-12-22.
--
-- The MCP server at https://al-wahat-farm.pages.dev/mcp signs people in with
-- Supabase Auth's OAuth 2.1 server. Its access tokens are ordinary Supabase
-- JWTs with one extra claim, client_id, naming the connected app. The app's
-- own sessions never carry client_id.
--
-- 1. public.mcp_audit_log: one row per tool call the MCP server makes, written
--    with the caller's own OAuth token and readable by farm owners (and
--    observer owners, who read what owners read).
-- 2. Nothing can be deleted with an OAuth token: a restrictive delete policy
--    on every public table and on storage.objects, and a check in the one
--    public RPC that deletes (delete_push_subscription). Owners keep their
--    delete rights in the app itself.

-- True when the request's token was issued to a connected app (OAuth client).
create or replace function private.is_oauth_client_request()
returns boolean
language sql
stable
set search_path to ''
as $$
  select coalesce((select auth.jwt()) ->> 'client_id', '') <> '';
$$;

grant usage on schema private to authenticated;
grant execute on function private.is_oauth_client_request() to authenticated;

-- 1. Audit log ------------------------------------------------------------

create table public.mcp_audit_log (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid(),
  client_id text not null,
  farm_id uuid references public.farms(id) on delete set null,
  tool text not null,
  op_id uuid,
  result_id text,
  error text,
  created_at timestamptz not null default now(),
  constraint mcp_audit_log_tool_check
    check (tool ~ '^[a-z][a-z0-9_]{0,63}$'),
  constraint mcp_audit_log_error_length_check
    check (error is null or char_length(error) <= 1000),
  constraint mcp_audit_log_result_length_check
    check (result_id is null or char_length(result_id) <= 200)
);

comment on table public.mcp_audit_log is
  'One row per tool call made through the Claude connector (MCP server). '
  'Written with the caller''s OAuth token; never holds tokens or inputs.';

create index mcp_audit_log_user_created_idx
  on public.mcp_audit_log (user_id, created_at desc);
create index mcp_audit_log_farm_created_idx
  on public.mcp_audit_log (farm_id, created_at desc);

-- Owners and observer owners read the calls made by members of their farms.
create or replace function private.can_read_mcp_audit_row(
  p_user_id uuid,
  p_farm_id uuid
)
returns boolean
language sql
stable
security definer
set search_path to ''
as $$
  select
    (p_farm_id is not null and private.can_read_as_owner(p_farm_id))
    or exists (
      select 1
      from public.farm_memberships member
      where member.profile_id = p_user_id
        and private.can_read_as_owner(member.farm_id)
    );
$$;

revoke all on function private.can_read_mcp_audit_row(uuid, uuid) from public;
grant execute on function private.can_read_mcp_audit_row(uuid, uuid)
  to authenticated;

alter table public.mcp_audit_log enable row level security;

revoke all on public.mcp_audit_log from anon, authenticated;
grant select, insert on public.mcp_audit_log to authenticated;

create policy mcp_audit_log_select_owners
  on public.mcp_audit_log
  for select
  to authenticated
  using (private.can_read_mcp_audit_row(user_id, farm_id));

-- Only a connected app's token can write, only as its own user and client,
-- and only for a farm the user belongs to.
create policy mcp_audit_log_insert_own_oauth_calls
  on public.mcp_audit_log
  for insert
  to authenticated
  with check (
    user_id = (select auth.uid())
    and client_id = ((select auth.jwt()) ->> 'client_id')
    and (farm_id is null or private.is_active_farm_member(farm_id))
  );

-- No update or delete policy: audit rows cannot be changed through the API.

-- 2. No deletes with OAuth tokens ----------------------------------------

-- A restrictive policy is ANDed with the permissive ones, so the existing
-- owner delete policies keep working for the app and stop working for
-- connected apps. Every public table already has row level security on.
do $$
declare
  v_table record;
begin
  for v_table in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relkind in ('r', 'p')
  loop
    execute format(
      'create policy no_deletes_from_oauth_clients on public.%I '
      'as restrictive for delete to authenticated '
      'using (not private.is_oauth_client_request())',
      v_table.relname
    );
  end loop;
end;
$$;

-- Photos still kept in Supabase Storage (farm-evidence) cannot be deleted by
-- a connected app either. Photos in R2 are protected by the same check in the
-- Pages Function (al_wahat_farm_flutter server/photos.mjs).
create policy no_deletes_from_oauth_clients
  on storage.objects
  as restrictive
  for delete
  to authenticated
  using (not private.is_oauth_client_request());

-- The one public RPC that deletes rows. Same behaviour for the app; refused
-- for connected apps.
create or replace function public.delete_push_subscription(p_endpoint text)
returns void
language plpgsql
security definer
set search_path to ''
as $$
begin
  if private.is_oauth_client_request() then
    raise exception 'Connected apps cannot delete anything'
      using errcode = '42501';
  end if;

  delete from public.push_subscriptions
  where endpoint = p_endpoint
    and profile_id = auth.uid();
end;
$$;
