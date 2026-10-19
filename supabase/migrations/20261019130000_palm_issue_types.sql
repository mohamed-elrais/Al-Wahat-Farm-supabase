-- Two palm issue types (INSPECTION_UX_PLAN.md in the app repo, U3):
-- dwarfism and yellow leaves. Their names, pictures and fix tasks follow in
-- the next migration, because a new enum value can't be used in the same
-- transaction that adds it.

alter type public.tree_issue_type add value if not exists 'dwarfism'
  after 'tree_damage';
alter type public.tree_issue_type add value if not exists 'yellow_leaves'
  after 'dwarfism';
