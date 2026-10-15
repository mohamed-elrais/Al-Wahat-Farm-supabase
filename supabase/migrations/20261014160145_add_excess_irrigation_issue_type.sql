-- New tree issue type "Too much water" (2026-10-14), next to "Insufficient
-- irrigation". On its own migration: a value added by ALTER TYPE cannot be
-- used in the same transaction, and the next migration's function uses it.
alter type public.tree_issue_type
  add value if not exists 'excess_irrigation' after 'insufficient_irrigation';
