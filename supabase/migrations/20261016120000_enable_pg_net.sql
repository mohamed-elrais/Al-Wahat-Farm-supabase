-- Notifications (NOTIFICATIONS_PLAN.md in the app repo): the database sends
-- web pushes by calling the app's /api/push/send function over HTTP. pg_net
-- queues each request and sends it only after the transaction commits.
create extension if not exists pg_net;
