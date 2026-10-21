-- Every photo of one tree, for the map's "Photos" button
-- (TREES_AND_WALK_PLAN.md in the app repo, 2026-10-21).
--
-- Sources:
--   * inspection photos of the tree (inspection_issue_observations);
--   * photos on the tree's issue review tasks (tree_issues.linked_task_id,
--     tasks.related_tree_issue_id);
--   * photos on tasks aimed at this tree alone: tasks.tree_id, a single
--     tree target, or fix tasks whose issues are all on this tree.
-- Photos on section-wide tasks are left out, inspection tasks included:
-- they don't show this tree.
-- Inspection photos are also stored as task photos of the inspection task;
-- the same storage path is returned once.
--
-- SECURITY INVOKER: the caller's row-level security decides what is seen,
-- exactly as when reading the tables directly.

create or replace function public.get_tree_photos(p_tree_id uuid)
returns table (
  photo_id uuid,
  storage_path text,
  source text,
  issue_type text,
  task_id uuid,
  taken_at timestamptz,
  taken_by text,
  caption text
)
language sql
stable
security invoker
set search_path = public
as $$
  with tree_tasks as (
    select t.id as task_id, null::text as issue_type, 'task'::text as source
    from public.tasks t
    where t.tree_id = p_tree_id
    union all
    select tt.task_id, null, 'task'
    from public.task_targets tt
    where tt.tree_id = p_tree_id
      and not exists (
        select 1 from public.task_targets other
        where other.task_id = tt.task_id
          and other.tree_id is distinct from p_tree_id
      )
    union all
    select ti.linked_task_id, ti.issue_type::text, 'issue'
    from public.tree_issues ti
    where ti.tree_id = p_tree_id and ti.linked_task_id is not null
    union all
    select t.id, ti.issue_type::text, 'issue'
    from public.tasks t
    join public.tree_issues ti on ti.id = t.related_tree_issue_id
    where ti.tree_id = p_tree_id
    union all
    select tti.task_id, ti.issue_type::text, 'task'
    from public.task_tree_issues tti
    join public.tree_issues ti on ti.id = tti.tree_issue_id
    where ti.tree_id = p_tree_id
      and not exists (
        select 1
        from public.task_tree_issues other
        join public.tree_issues other_issue
          on other_issue.id = other.tree_issue_id
        where other.task_id = tti.task_id
          and other_issue.tree_id <> p_tree_id
      )
  ),
  photos as (
    select
      o.id as photo_id,
      o.photo_storage_path as storage_path,
      'inspection'::text as source,
      o.issue_type::text as issue_type,
      s.task_id,
      o.observed_at as taken_at,
      o.observed_by_profile_id as taken_by_id,
      o.notes as caption,
      0 as preference
    from public.inspection_issue_observations o
    join public.inspection_session_items i on i.id = o.item_id
    join public.inspection_sessions s on s.id = o.session_id
    where i.tree_id = p_tree_id
      and o.photo_storage_path is not null
    union all
    select
      tp.id,
      tp.storage_path,
      x.source,
      x.issue_type,
      tp.task_id,
      coalesce(tp.taken_at, tp.created_at),
      tp.uploaded_by_profile_id,
      tp.caption,
      case x.source when 'issue' then 1 else 2 end
    from public.task_photos tp
    join tree_tasks x on x.task_id = tp.task_id
    join public.tasks t on t.id = tp.task_id
    -- An inspection task covers a whole section, and issues found in it
    -- link to it; its photos come per tree from the observations above.
    where t.task_type <> 'tree_inspection'
      and (t.tree_id is null or t.tree_id = p_tree_id)
  ),
  unique_photos as (
    select distinct on (p.storage_path) p.*
    from photos p
    order by p.storage_path, p.preference, p.issue_type nulls last
  )
  select
    u.photo_id,
    u.storage_path,
    u.source,
    u.issue_type,
    u.task_id,
    u.taken_at,
    pr.full_name,
    u.caption
  from unique_photos u
  left join public.profiles pr on pr.id = u.taken_by_id
  order by u.taken_at desc nulls last, u.photo_id;
$$;

revoke all on function public.get_tree_photos(uuid) from public, anon;
grant execute on function public.get_tree_photos(uuid) to authenticated;

comment on function public.get_tree_photos(uuid) is
  'Every photo of one tree (inspections, its issues, tasks aimed at it '
  'alone), newest first, once per storage path. Security invoker.';
