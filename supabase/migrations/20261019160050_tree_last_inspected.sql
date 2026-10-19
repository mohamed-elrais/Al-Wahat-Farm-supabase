-- When an inspection last checked each tree (COLOR_BY_AND_REVIEW_PLAN.md in
-- the app repo): the map's health colours show a healthy tree not checked in
-- 14 days in grey. Safe for every app version, so it goes in before the app
-- that reads it.

alter table public.trees
  add column if not exists last_inspected_at timestamptz;

create or replace function private.mark_tree_inspected()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status::text = 'inspected'
     and (tg_op = 'INSERT' or old.status is distinct from new.status
          or old.observed_at is distinct from new.observed_at) then
    update public.trees
    set last_inspected_at = greatest(
      coalesce(last_inspected_at, '-infinity'::timestamptz),
      coalesce(new.observed_at, now())
    )
    where id = new.tree_id;
  end if;
  return new;
end;
$$;

revoke all on function private.mark_tree_inspected()
  from public, anon, authenticated;

drop trigger if exists inspection_items_mark_tree_inspected
  on public.inspection_session_items;
create trigger inspection_items_mark_tree_inspected
  after insert or update of status, observed_at
  on public.inspection_session_items
  for each row execute function private.mark_tree_inspected();

update public.trees t
set last_inspected_at = latest.at
from (
  select i.tree_id, max(coalesce(i.observed_at, i.updated_at)) as at
  from public.inspection_session_items i
  where i.status::text = 'inspected'
  group by i.tree_id
) latest
where latest.tree_id = t.id
  and t.last_inspected_at is distinct from latest.at;

