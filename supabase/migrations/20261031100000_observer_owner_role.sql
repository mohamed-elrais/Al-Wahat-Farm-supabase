-- Observer-owner: reads everything the owner reads and changes nothing
-- (app repo OBSERVER_OWNER_PLAN.md). Its own migration, because Postgres
-- can't use a new enum value in the transaction that adds it.
alter type public.farm_role add value if not exists 'observer_owner';
