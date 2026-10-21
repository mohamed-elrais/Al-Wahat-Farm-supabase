-- Tree health set by hand (TREE_EDIT_PLAN.md in the app repo, owner
-- decisions 2026-10-21).
--
-- The owner or an agricultural engineer can set any health status from the
-- tree sheet's Edit form. Newest wins: the manual status stays until one of
-- the tree's issues next changes, then private.refresh_tree_health decides
-- from the issues again. "Inactive" stays until someone edits it again
-- (refresh_tree_health already leaves inactive trees alone).
--
-- Every change is kept in tree_health_events. The current app doesn't call
-- set_tree_health, so this can be applied before the app that does.

alter table public.trees
  add column health_set_at timestamptz,
  add column health_set_by uuid references public.profiles (id);

comment on column public.trees.health_set_at is
  'When health was last set by hand (set_tree_health); null = never.';

create table public.tree_health_events (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references public.farms (id) on delete cascade,
  tree_id uuid not null references public.trees (id) on delete cascade,
  health_status public.tree_health_status not null,
  previous_status public.tree_health_status,
  -- false when a newer change (by hand or from an issue) had already
  -- replaced it by the time it reached the server.
  applied boolean not null,
  set_by_profile_id uuid not null references public.profiles (id),
  observed_at timestamptz not null,
  client_operation_id uuid unique,
  created_at timestamptz not null default now()
);

create index tree_health_events_tree_idx
  on public.tree_health_events (tree_id, observed_at desc);

alter table public.tree_health_events enable row level security;

create policy tree_health_events_select
  on public.tree_health_events
  for select to authenticated
  using (private.is_active_farm_member(farm_id));

grant select on public.tree_health_events to authenticated;

-- Sets a tree's health by hand. p_observed_at is when it was chosen on the
-- phone (it may sync later): it is kept in the history but doesn't replace
-- a newer manual status or a newer change to the tree's issues. Replaying
-- the same p_op_id does nothing.
create or replace function public.set_tree_health(
  p_tree_id uuid,
  p_health public.tree_health_status,
  p_observed_at timestamptz default null,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor_id uuid := auth.uid();
  v_tree public.trees%rowtype;
  v_observed_at timestamptz := least(coalesce(p_observed_at, now()), now());
  v_applies boolean;
begin
  if v_actor_id is null then
    raise exception 'Sign in to change tree health.' using errcode = '42501';
  end if;
  if p_health is null then
    raise exception 'Choose a health status.' using errcode = '22023';
  end if;
  if p_op_id is not null and exists (
    select 1 from public.tree_health_events e
    where e.client_operation_id = p_op_id
  ) then
    return;
  end if;

  select * into v_tree
  from public.trees t
  where t.id = p_tree_id and t.is_active
  for update;
  if not found then
    raise exception 'Tree not found.' using errcode = 'P0002';
  end if;

  if not private.has_farm_role(
    v_tree.farm_id,
    array['owner', 'agricultural_engineer']::public.farm_role[]
  ) then
    raise exception 'Only the owner or an engineer can change tree health.'
      using errcode = '42501';
  end if;

  v_applies := (v_tree.health_set_at is null
                or v_tree.health_set_at <= v_observed_at)
    and not exists (
      select 1 from public.tree_issue_events e
      where e.tree_id = p_tree_id and e.created_at > v_observed_at
    );

  insert into public.tree_health_events (
    farm_id, tree_id, health_status, previous_status, applied,
    set_by_profile_id, observed_at, client_operation_id
  ) values (
    v_tree.farm_id, p_tree_id, p_health, v_tree.health_status, v_applies,
    v_actor_id, v_observed_at, p_op_id
  );

  if v_applies then
    update public.trees
    set health_status = p_health,
        health_set_at = v_observed_at,
        health_set_by = v_actor_id,
        updated_at = now()
    where id = p_tree_id;
  end if;
end;
$$;

revoke all on function
  public.set_tree_health(uuid, public.tree_health_status, timestamptz, uuid)
  from public, anon;
grant execute on function
  public.set_tree_health(uuid, public.tree_health_status, timestamptz, uuid)
  to authenticated;
