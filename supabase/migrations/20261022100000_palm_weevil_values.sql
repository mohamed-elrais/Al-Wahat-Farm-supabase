-- Palm weevil (PALM_ICONS_PLAN.md in the app repo, owner decisions
-- 2026-10-22): a new issue type that replaces "tree damage" for new
-- reports, and the health status it gives a tree. Added alone because a new
-- enum value can't be used in the transaction that adds it; the functions
-- and data follow in 20261022100100.

alter type public.tree_issue_type add value if not exists 'palm_weevil'
  after 'tree_damage';
alter type public.tree_health_status add value if not exists
  'weevil_infested';
