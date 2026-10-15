-- "Clogged dripper" and "Leak or dripper damage" become one issue type
-- (2026-10-14), shown in the app as "Dripper problem". The merged type keeps
-- the clogged_dripper value. leak_or_dripper_damage stays in the enum because
-- Postgres cannot drop an enum value, but it is retired: no issue uses it
-- after this migration, the app no longer offers it, and the app reads it as
-- the merged type if an out-of-date client still sends it.

-- 1. A tree with both types active has one problem recorded twice, and the
--    one-active-issue-per-type index would reject merging them. Keep the
--    clogged_dripper occurrence; dismiss the other with a note, so its
--    history stays readable.
create temporary table merged_dripper_duplicates on commit drop as
select leak.id, leak.status
from public.tree_issues leak
where leak.issue_type = 'leak_or_dripper_damage'
  and leak.status in ('open', 'in_review')
  and exists (
    select 1
    from public.tree_issues kept
    where kept.farm_id = leak.farm_id
      and kept.tree_id = leak.tree_id
      and kept.issue_type = 'clogged_dripper'
      and kept.status in ('open', 'in_review')
  );

update public.tree_issue_claims claim
set
  is_active = false,
  released_at = now(),
  release_note = 'Issue merged into the dripper problem issue'
from merged_dripper_duplicates duplicate
where claim.tree_issue_id = duplicate.id
  and claim.is_active = true;

update public.tree_issues issue
set
  status = 'dismissed',
  resolution_notes = 'Merged automatically: "Clogged dripper" and "Leak or '
    || 'dripper damage" became one issue type (Dripper problem). The '
    || 'same tree''s dripper problem issue stays open.'
from merged_dripper_duplicates duplicate
where issue.id = duplicate.id;

-- The actor is the inspector who reported the duplicate; the notes say the
-- dismissal was the automatic merge, not a person's decision.
insert into public.tree_issue_events (
  farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
  previous_status, new_status, notes
)
select
  issue.farm_id, issue.id, issue.tree_id, issue.reported_by_profile_id,
  'dismissed', duplicate.status, 'dismissed', issue.resolution_notes
from public.tree_issues issue
join merged_dripper_duplicates duplicate on duplicate.id = issue.id;

-- 2. Every occurrence, active or in history, becomes the merged type.
update public.tree_issues
set issue_type = 'clogged_dripper'
where issue_type = 'leak_or_dripper_damage';

-- 3. Inspection observations are unique per station item and type. Where the
--    same item already observed a clogged dripper, the leak observation keeps
--    its old value (the app reads both as the merged type).
update public.inspection_issue_observations observation
set issue_type = 'clogged_dripper'
where observation.issue_type = 'leak_or_dripper_damage'
  and not exists (
    select 1
    from public.inspection_issue_observations other
    where other.item_id = observation.item_id
      and other.issue_type = 'clogged_dripper'
  );

-- 4. Follow-up task type per issue type: too much water is fixed by
--    adjusting irrigation.
create or replace function private.task_type_for_tree_issue(
  p_issue_type public.tree_issue_type
)
returns public.task_type
language sql
immutable
set search_path = ''
as $$
  select case p_issue_type
    when 'insufficient_irrigation'
      then 'irrigation'::public.task_type
    when 'excess_irrigation'
      then 'irrigation'::public.task_type
    when 'clogged_dripper'
      then 'dripper_maintenance'::public.task_type
    when 'leak_or_dripper_damage'
      then 'dripper_maintenance'::public.task_type
    when 'harmful_weed'
      then 'harmful_weed_control'::public.task_type
    when 'pest_or_disease'
      then 'pest_control'::public.task_type
    else 'general'::public.task_type
  end;
$$;

revoke all on function private.task_type_for_tree_issue(public.tree_issue_type)
from public, anon, authenticated, service_role;

comment on type public.tree_issue_type is
  'Tree issue types. clogged_dripper is "Dripper problem" (clogged, leaking '
  'or damaged). leak_or_dripper_damage is retired (merged 2026-10-14).';

-- 5. Guard: no issue still uses the retired value, and the merge left one
--    active issue per tree and type.
do $$
begin
  if exists (
    select 1 from public.tree_issues
    where issue_type = 'leak_or_dripper_damage'
  ) then
    raise exception 'tree_issues still use leak_or_dripper_damage';
  end if;
  if exists (
    select 1
    from public.tree_issues
    where status in ('open', 'in_review')
    group by farm_id, tree_id, issue_type
    having count(*) > 1
  ) then
    raise exception 'duplicate active tree issues after the dripper merge';
  end if;
end;
$$;
