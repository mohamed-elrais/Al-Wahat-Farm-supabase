-- Section A's rows were numbered 1-9 and then 1-6 again: trees A-199 to
-- A-298 continue south of row 9 at the same spacing, so they are rows 10-15
-- (reported by the owner on 2026-10-17 while preparing the tree labels).
-- Tree codes do not change. Inspection items keep a copy of the row for the
-- walking order, so those copies follow.
do $$
declare
  v_trees integer;
begin
  update public.trees t
  set row_number = t.row_number + 9
  from public.farm_sections s
  where s.id = t.section_id
    and s.code = 'A'
    and t.tree_number between 199 and 298
    and t.row_number between 1 and 6;
  get diagnostics v_trees = row_count;
  if v_trees <> 100 then
    raise exception 'expected to renumber 100 section A trees, found %', v_trees;
  end if;

  update public.inspection_session_items i
  set row_number = t.row_number
  from public.trees t
  join public.farm_sections s on s.id = t.section_id
  where i.tree_id = t.id
    and s.code = 'A'
    and t.tree_number between 199 and 298
    and i.row_number is distinct from t.row_number;
end;
$$;
