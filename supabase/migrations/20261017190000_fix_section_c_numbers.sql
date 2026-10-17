-- Section C numbers follow the fully planted section (owner, 2026-10-17):
-- 13 rows of 23 places, counted west to east, trees and planting pits
-- together. Place p of row r is number (r - 1) * 23 + p, so trees are
-- TREE-C-<nnn> and pits FUT-TREE-C-<nnn> with the number the tree there will
-- get. Row 13 (277-299) already followed this; rows 1-12 were numbered in
-- planting blocks (1-30, then 37-168) and the pits from 007 upward.
-- Rows and QR tokens do not change. Inspection items keep a copy of the tree
-- code and number, so those copies follow.
do $$
declare
  v_section uuid;
  v_places integer;
  v_bad_rows integer;
  v_changed integer;
begin
  select id into strict v_section from public.farm_sections where code = 'C';

  create temporary table section_c_places on commit drop as
  select
    kind,
    id,
    row_number,
    (row_number - 1) * 23
      + row_number() over (partition by row_number order by longitude) as place
  from (
    select 'tree'::text as kind, id, row_number, longitude
    from public.trees
    where section_id = v_section and is_active
    union all
    select 'pit', id, row_number, longitude
    from public.planting_pits
    where section_id = v_section
  ) items;

  select count(*) into v_places from section_c_places;
  select count(*) into v_bad_rows
  from (
    select row_number from section_c_places
    group by row_number having count(*) <> 23
  ) rows_off;
  if v_places <> 299 or v_bad_rows <> 0 then
    raise exception 'section C is not 13 rows of 23 places (% places, % rows off)',
      v_places, v_bad_rows;
  end if;

  -- Codes are unique per farm, so move them out of the way first.
  update public.trees t
  set tree_code = 'RENUMBER-' || t.id
  from section_c_places p
  where p.kind = 'tree' and p.id = t.id;
  update public.trees t
  set tree_number = p.place,
      tree_code = 'TREE-C-' || lpad(p.place::text, 3, '0')
  from section_c_places p
  where p.kind = 'tree' and p.id = t.id;
  get diagnostics v_changed = row_count;
  if v_changed <> 185 then
    raise exception 'expected 185 section C trees, renumbered %', v_changed;
  end if;

  update public.planting_pits pp
  set pit_code = 'RENUMBER-' || pp.id
  from section_c_places p
  where p.kind = 'pit' and p.id = pp.id;
  update public.planting_pits pp
  set pit_code = 'FUT-TREE-C-' || lpad(p.place::text, 3, '0')
  from section_c_places p
  where p.kind = 'pit' and p.id = pp.id;
  get diagnostics v_changed = row_count;
  if v_changed <> 114 then
    raise exception 'expected 114 section C pits, renumbered %', v_changed;
  end if;

  update public.inspection_session_items i
  set tree_code = t.tree_code,
      tree_number = t.tree_number
  from public.trees t
  where i.tree_id = t.id
    and t.section_id = v_section
    and (i.tree_code is distinct from t.tree_code
      or i.tree_number is distinct from t.tree_number);
end;
$$;
