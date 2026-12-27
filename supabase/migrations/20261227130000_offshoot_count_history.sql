-- Offshoot count history (owner request 2026-12-27, "Al Wahat Farm:
-- offshoot and tree issue history plan").
--
-- Every count was already kept in tree_offshoot_counts; this only adds:
--   1. which inspection a count came from (inspection_session_id), filled in
--      for the counts already saved where the inspection can be told;
--   2. set_tree_offshoots takes that inspection (optional, so the current
--      app keeps working);
--   3. get_tree_offshoot_history(tree): every count for one tree, newest
--      first, for the tree sheet. Owner and observer-owner, like the counts.
--
-- Nothing is deleted and no count changes. Deploy order: apply this before
-- the app that sends p_session_id or reads the history.

alter table public.tree_offshoot_counts
  add column inspection_session_id uuid
    references public.inspection_sessions (id) on delete set null;

comment on column public.tree_offshoot_counts.inspection_session_id is
  'The inspection the count was made in; null when counted on the tree''s Edit form or when it can''t be told.';

create index tree_offshoot_counts_session_idx
  on public.tree_offshoot_counts (inspection_session_id)
  where inspection_session_id is not null;

-- Counts already saved. The walk saves a tree's grade (with its inspection)
-- and its offshoot count in the same moment, so a grade from an inspection
-- on the same tree within two seconds names the inspection.
update public.tree_offshoot_counts c
set inspection_session_id = m.session_id
from (
  select c2.id,
         (
           select g.inspection_session_id
           from public.tree_grade_events g
           join public.inspection_sessions s on s.id = g.inspection_session_id
           where g.tree_id = c2.tree_id
             and s.farm_id = c2.farm_id
             and abs(extract(epoch from g.observed_at - c2.counted_at)) < 2
           order by abs(extract(epoch from g.observed_at - c2.counted_at))
           limit 1
         ) as session_id
  from public.tree_offshoot_counts c2
  where c2.inspection_session_id is null
) m
where m.id = c.id
  and m.session_id is not null;

-- The rest: only when exactly one inspection that includes the tree was
-- running when the count was made.
update public.tree_offshoot_counts c
set inspection_session_id = m.session_id
from (
  select c2.id, min(s.id::text)::uuid as session_id
  from public.tree_offshoot_counts c2
  join public.inspection_session_items i on i.tree_id = c2.tree_id
  join public.inspection_sessions s
    on s.id = i.session_id
   and s.farm_id = c2.farm_id
   and s.started_at is not null
   and c2.counted_at between s.started_at
     and coalesce(s.submitted_at, s.updated_at) + interval '5 minutes'
  where c2.inspection_session_id is null
  group by c2.id
  having count(distinct s.id) = 1
) m
where m.id = c.id;

-- set_tree_offshoots gains p_session_id. The old four-argument version is
-- replaced (not kept beside it), so a call without p_session_id, from the
-- current app or the Claude connector, still finds one function.
drop function public.set_tree_offshoots(uuid, integer, timestamptz, uuid);

-- Records the owner's offshoot count for a tree. Owner only. p_session_id is
-- the inspection it was counted in; one that isn't on this farm or doesn't
-- include the tree is left off rather than refused, so a count queued on a
-- phone is never lost over it.
create function public.set_tree_offshoots(
  p_tree_id uuid,
  p_count integer,
  p_counted_at timestamptz default null,
  p_op_id uuid default null,
  p_session_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_session_id uuid;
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

  if p_session_id is not null then
    select s.id into v_session_id
    from public.inspection_sessions s
    where s.id = p_session_id
      and s.farm_id = v_farm_id
      and exists (
        select 1 from public.inspection_session_items i
        where i.session_id = s.id and i.tree_id = p_tree_id
      );
  end if;

  insert into public.tree_offshoot_counts (
    farm_id, tree_id, offshoot_count, counted_by_profile_id, counted_at,
    client_operation_id, inspection_session_id
  ) values (
    v_farm_id, p_tree_id, p_count, v_actor_id,
    least(coalesce(p_counted_at, now()), now()), p_op_id, v_session_id
  );
end;
$$;

revoke all on function
  public.set_tree_offshoots(uuid, integer, timestamptz, uuid, uuid)
  from public, anon;
grant execute on function
  public.set_tree_offshoots(uuid, integer, timestamptz, uuid, uuid)
  to authenticated;

-- Every offshoot count for one tree, newest first, with who counted and the
-- inspection it came from. Owner and observer-owner, like the counts.
create function public.get_tree_offshoot_history(p_tree_id uuid)
returns table (
  id uuid,
  offshoot_count integer,
  counted_at timestamptz,
  counted_by_profile_id uuid,
  counted_by_name text,
  inspection_session_id uuid,
  inspection_section_code text,
  inspection_started_at timestamptz
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_farm_id uuid;
begin
  select t.farm_id into v_farm_id
  from public.trees t
  where t.id = p_tree_id;
  if auth.uid() is null
     or v_farm_id is null
     or not private.can_read_as_owner(v_farm_id) then
    raise exception 'Only the owner sees offshoots.' using errcode = '42501';
  end if;

  return query
  select c.id, c.offshoot_count, c.counted_at, c.counted_by_profile_id,
         p.full_name, c.inspection_session_id, sec.code,
         coalesce(s.started_at, s.created_at)
  from public.tree_offshoot_counts c
  left join public.profiles p on p.id = c.counted_by_profile_id
  left join public.inspection_sessions s on s.id = c.inspection_session_id
  left join public.farm_sections sec on sec.id = s.section_id
  where c.tree_id = p_tree_id
  order by c.counted_at desc, c.created_at desc;
end;
$$;

revoke all on function public.get_tree_offshoot_history(uuid)
  from public, anon;
grant execute on function public.get_tree_offshoot_history(uuid)
  to authenticated;
