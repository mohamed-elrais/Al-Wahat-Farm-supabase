-- Sections F, G, L and Q numbered like C (20261017190000), as the owner asked
-- on 2026-10-17: every place, tree or planting pit, gets the next number row
-- by row, west to east within a row, so a pit's code is the number the tree
-- planted there will get. A, B, C, D, M, N and O already followed this.
--
-- What was off:
--   F  row 1's nine pits were FUT-TREE-F-001..009 after trees 1-15.
--   G  pits counted rows from the south, trees from the north (G row 7 is
--      the same line as C row 7). Row 1 is the north end (owner); the pits'
--      rows flip. Trees were numbered without the pits (37-108).
--   L  each row's east end was numbered last (361-377).
--   Q  pits at the ends of rows 12-19 were numbered last (294-305).
-- QR tokens do not change. Inspection items keep a copy of the tree code,
-- row and number, so those copies follow.
do $$
declare
  v_expected constant jsonb := '{"F": 360, "G": 432, "L": 377, "Q": 305}';
  v_counts jsonb;
  v_bad_rows integer;
begin
  create temporary table section_places on commit drop as
  select
    kind,
    id,
    section_code,
    row_number,
    row_number() over (
      partition by section_code order by row_number, longitude
    ) as number,
    row_number() over (
      partition by section_code, row_number order by longitude
    ) as place
  from (
    select 'tree'::text as kind, t.id, s.code as section_code,
           t.row_number, t.longitude
    from public.trees t
    join public.farm_sections s on s.id = t.section_id
    where s.code in ('F', 'G', 'L', 'Q') and t.is_active
    union all
    -- G's pits counted rows from the south.
    select 'pit', p.id, s.code,
           case when s.code = 'G' then 19 - p.row_number else p.row_number end,
           p.longitude
    from public.planting_pits p
    join public.farm_sections s on s.id = p.section_id
    where s.code in ('F', 'G', 'L', 'Q')
  ) items;

  select jsonb_object_agg(section_code, n) into v_counts
  from (
    select section_code, count(*) as n from section_places group by 1
  ) c;
  if v_counts <> v_expected then
    raise exception 'unexpected places per section: %', v_counts;
  end if;
  -- After the flip every G row holds 24 places, trees and pits together.
  select count(*) into v_bad_rows
  from (
    select row_number from section_places
    where section_code = 'G'
    group by row_number having count(*) <> 24
  ) g;
  if v_bad_rows <> 0 then
    raise exception 'section G has % rows without 24 places', v_bad_rows;
  end if;

  -- Codes are unique per farm, so move them out of the way first.
  update public.trees t
  set tree_code = 'RENUMBER-' || t.id
  from section_places p
  where p.kind = 'tree' and p.id = t.id;
  update public.trees t
  set tree_number = p.number,
      tree_code = 'TREE-' || p.section_code || '-' || lpad(p.number::text, 3, '0')
  from section_places p
  where p.kind = 'tree' and p.id = t.id;

  -- Codes and (row, place) are unique per farm and section, so clear them
  -- first (a pit may have neither) and then set the new ones.
  update public.planting_pits pp
  set pit_code = 'RENUMBER-' || pp.id,
      row_number = null,
      pit_number = null
  from section_places p
  where p.kind = 'pit' and p.id = pp.id;
  update public.planting_pits pp
  set row_number = p.row_number,
      pit_number = p.place,
      pit_code = 'FUT-TREE-' || p.section_code || '-'
        || lpad(p.number::text, 3, '0')
  from section_places p
  where p.kind = 'pit' and p.id = pp.id;

  update public.inspection_session_items i
  set tree_code = t.tree_code,
      tree_number = t.tree_number,
      row_number = t.row_number
  from public.trees t
  join public.farm_sections s on s.id = t.section_id
  where i.tree_id = t.id
    and s.code in ('F', 'G', 'L', 'Q')
    and (i.tree_code is distinct from t.tree_code
      or i.tree_number is distinct from t.tree_number
      or i.row_number is distinct from t.row_number);
end;
$$;
