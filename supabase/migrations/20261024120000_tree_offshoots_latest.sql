-- The owner's latest offshoot count for each active tree, for the
-- dashboard's offshoot card and the map's offshoot colours (2026-10-24,
-- OFFSHOOTS_DASHBOARD_PLAN.md in the app repo). Owner only, like the
-- counts themselves.
create or replace function public.get_tree_offshoots(p_farm_id uuid)
returns table (tree_id uuid, offshoot_count integer, counted_at timestamptz)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null
     or not private.has_farm_role(
       p_farm_id, array['owner']::public.farm_role[]
     ) then
    raise exception 'Only the owner sees offshoots.' using errcode = '42501';
  end if;

  return query
  select distinct on (c.tree_id) c.tree_id, c.offshoot_count, c.counted_at
  from public.tree_offshoot_counts c
  join public.trees t on t.id = c.tree_id and t.is_active
  where c.farm_id = p_farm_id
  order by c.tree_id, c.counted_at desc;
end;
$$;

revoke all on function public.get_tree_offshoots(uuid) from public, anon;
grant execute on function public.get_tree_offshoots(uuid) to authenticated;
