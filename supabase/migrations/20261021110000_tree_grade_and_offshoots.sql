-- Tree grade and offshoot counts (TREES_AND_WALK_PLAN.md in the app repo,
-- owner decisions 2026-10-21).
--
-- Grade: how well a tree is growing, separate from health. Five levels.
-- Set by the owner or an agricultural engineer, or by the inspector of an
-- open inspection that includes the tree. Every change is kept.
--
-- Offshoots: how many new shoots grow under the tree. Only the farm's owner
-- can read or write them, so they live in their own table, not on trees
-- (every member can read trees).
--
-- Deploy order: apply this before the app that reads trees.grade.

create type public.tree_grade as enum (
  'very_weak',
  'weak',
  'average',
  'good',
  'excellent'
);

alter table public.trees
  add column grade public.tree_grade,
  add column grade_set_at timestamptz,
  add column grade_set_by uuid references public.profiles (id);

comment on column public.trees.grade is
  'How well the tree is growing (very_weak..excellent); null = not graded.';

create table public.tree_grade_events (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references public.farms (id) on delete cascade,
  tree_id uuid not null references public.trees (id) on delete cascade,
  grade public.tree_grade not null,
  previous_grade public.tree_grade,
  set_by_profile_id uuid not null references public.profiles (id),
  inspection_session_id uuid references public.inspection_sessions (id)
    on delete set null,
  observed_at timestamptz not null,
  client_operation_id uuid unique,
  created_at timestamptz not null default now()
);

create index tree_grade_events_tree_idx
  on public.tree_grade_events (tree_id, observed_at desc);

alter table public.tree_grade_events enable row level security;

create policy tree_grade_events_select
  on public.tree_grade_events
  for select to authenticated
  using (private.is_active_farm_member(farm_id));

create table public.tree_offshoot_counts (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references public.farms (id) on delete cascade,
  tree_id uuid not null references public.trees (id) on delete cascade,
  offshoot_count integer not null
    check (offshoot_count between 0 and 500),
  counted_by_profile_id uuid not null references public.profiles (id),
  counted_at timestamptz not null,
  client_operation_id uuid unique,
  created_at timestamptz not null default now()
);

create index tree_offshoot_counts_tree_idx
  on public.tree_offshoot_counts (tree_id, counted_at desc);

alter table public.tree_offshoot_counts enable row level security;

-- Owner only (owner decision 2026-10-21).
create policy tree_offshoot_counts_select_owner
  on public.tree_offshoot_counts
  for select to authenticated
  using (private.has_farm_role(farm_id, array['owner']::public.farm_role[]));

grant select on public.tree_grade_events to authenticated;
grant select on public.tree_offshoot_counts to authenticated;

-- Sets a tree's grade. p_observed_at is when it was chosen on the phone (it
-- may sync later); an older choice is kept in the history but never
-- replaces a newer grade. Replaying the same p_op_id does nothing.
create or replace function public.set_tree_grade(
  p_tree_id uuid,
  p_grade public.tree_grade,
  p_session_id uuid default null,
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
  v_allowed boolean;
begin
  if v_actor_id is null then
    raise exception 'Sign in to grade trees.' using errcode = '42501';
  end if;
  if p_grade is null then
    raise exception 'Choose a grade.' using errcode = '22023';
  end if;
  if p_op_id is not null and exists (
    select 1 from public.tree_grade_events e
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

  v_allowed := private.has_farm_role(
    v_tree.farm_id,
    array['owner', 'agricultural_engineer']::public.farm_role[]
  );
  if not v_allowed and p_session_id is not null then
    v_allowed := private.is_operational_farm_member(v_tree.farm_id)
      and exists (
        select 1
        from public.inspection_sessions s
        join public.inspection_session_items i on i.session_id = s.id
        where s.id = p_session_id
          and s.farm_id = v_tree.farm_id
          and s.inspector_profile_id = v_actor_id
          and s.status in ('in_progress', 'paused', 'submitted')
          and i.tree_id = p_tree_id
      );
  end if;
  if not v_allowed then
    raise exception 'You can''t grade this tree.' using errcode = '42501';
  end if;

  insert into public.tree_grade_events (
    farm_id, tree_id, grade, previous_grade, set_by_profile_id,
    inspection_session_id, observed_at, client_operation_id
  ) values (
    v_tree.farm_id, p_tree_id, p_grade, v_tree.grade, v_actor_id,
    p_session_id, v_observed_at, p_op_id
  );

  if v_tree.grade_set_at is null or v_tree.grade_set_at <= v_observed_at then
    update public.trees
    set grade = p_grade,
        grade_set_at = v_observed_at,
        grade_set_by = v_actor_id,
        updated_at = now()
    where id = p_tree_id;
  end if;
end;
$$;

revoke all on function
  public.set_tree_grade(uuid, public.tree_grade, uuid, timestamptz, uuid)
  from public, anon;
grant execute on function
  public.set_tree_grade(uuid, public.tree_grade, uuid, timestamptz, uuid)
  to authenticated;

-- Records the owner's offshoot count for a tree. Owner only.
create or replace function public.set_tree_offshoots(
  p_tree_id uuid,
  p_count integer,
  p_counted_at timestamptz default null,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Sign in to count offshoots.' using errcode = '42501';
  end if;
  if p_count is null or p_count < 0 or p_count > 500 then
    raise exception 'Offshoots must be between 0 and 500.'
      using errcode = '22023';
  end if;
  if p_op_id is not null and exists (
    select 1 from public.tree_offshoot_counts c
    where c.client_operation_id = p_op_id
  ) then
    return;
  end if;

  select t.farm_id into v_farm_id
  from public.trees t
  where t.id = p_tree_id and t.is_active;
  if v_farm_id is null then
    raise exception 'Tree not found.' using errcode = 'P0002';
  end if;
  if not private.has_farm_role(v_farm_id, array['owner']::public.farm_role[])
  then
    raise exception 'Only the owner records offshoots.' using errcode = '42501';
  end if;

  insert into public.tree_offshoot_counts (
    farm_id, tree_id, offshoot_count, counted_by_profile_id, counted_at,
    client_operation_id
  ) values (
    v_farm_id, p_tree_id, p_count, v_actor_id,
    least(coalesce(p_counted_at, now()), now()), p_op_id
  );
end;
$$;

revoke all on function
  public.set_tree_offshoots(uuid, integer, timestamptz, uuid)
  from public, anon;
grant execute on function
  public.set_tree_offshoots(uuid, integer, timestamptz, uuid)
  to authenticated;
