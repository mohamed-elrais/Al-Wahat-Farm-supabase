-- A new tree issue event for an engineer correcting an issue's type at
-- inspection review. Its own migration: a new enum value can't be used in
-- the transaction that adds it.
alter type public.tree_issue_event_type add value if not exists 'type_changed';
