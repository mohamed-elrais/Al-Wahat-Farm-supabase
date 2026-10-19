-- Tree health set by approved inspections (COLOR_BY_AND_REVIEW_PLAN.md in
-- the app repo, owner decision 2026-10-19): a status per health issue type.
-- Added alone because a new enum value can't be used in the transaction
-- that adds it.

alter type public.tree_health_status add value if not exists 'diseased';
alter type public.tree_health_status add value if not exists 'damaged';
alter type public.tree_health_status add value if not exists 'stunted';
alter type public.tree_health_status add value if not exists 'yellowing';
