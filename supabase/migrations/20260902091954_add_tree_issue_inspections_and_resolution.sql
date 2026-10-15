-- ============================================================
-- Tree issue buckets, section inspections, and worker resolution
-- ============================================================

-- The production issue table was intentionally cleared before this feature.
-- Still fail loudly if active duplicates exist instead of silently rewriting
-- field history on any environment where that assumption is no longer true.
do $$
begin
  if exists (
    select 1
    from public.tree_issues ti
    where ti.status in ('open', 'in_review')
    group by ti.farm_id, ti.tree_id, ti.issue_type
    having count(*) > 1
  ) then
    raise exception
      'Active duplicate tree issue buckets must be resolved before this migration';
  end if;
end;
$$;

create type public.tree_issue_event_type as enum (
  'detected',
  'confirmed',
  'not_observed',
  'severity_changed',
  'resolution_submitted',
  'resolved',
  'unable_to_fix',
  'dismissed',
  'review_returned'
);

create type public.tree_issue_unable_reason as enum (
  'replacement_part_required',
  'specialist_required',
  'additional_worker_required',
  'equipment_unavailable',
  'tree_inaccessible',
  'suspected_incorrect_issue',
  'other'
);

create type public.task_tree_issue_state as enum (
  'pending',
  'resolution_submitted',
  'resolved',
  'unable_to_fix',
  'returned'
);

create type public.inspection_session_status as enum (
  'not_started',
  'in_progress',
  'paused',
  'submitted',
  'cancelled'
);

create type public.inspection_item_side as enum (
  'left',
  'right',
  'single'
);

create type public.inspection_item_status as enum (
  'pending',
  'inspected'
);

create type public.inspection_observation_outcome as enum (
  'detected',
  'confirmed',
  'not_observed'
);

-- One active occurrence is the bucket shown in current dashboards. Terminal
-- occurrences remain in tree history and do not block a later occurrence.
create unique index tree_issues_one_active_type_idx
  on public.tree_issues (farm_id, tree_id, issue_type)
  where status in ('open', 'in_review');

-- ------------------------------------------------------------
-- Inspection snapshot. Route identity is immutable after creation; only
-- progress and lifecycle fields change while the assigned inspector works.
-- ------------------------------------------------------------

create table public.inspection_sessions (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null
    references public.farms(id) on delete cascade,
  section_id uuid not null
    references public.farm_sections(id) on delete restrict,
  task_id uuid not null unique
    references public.tasks(id) on delete cascade,
  inspector_profile_id uuid not null
    references public.profiles(id) on delete restrict,
  created_by_profile_id uuid not null
    references public.profiles(id) on delete restrict,
  starting_tree_id uuid not null
    references public.trees(id) on delete restrict,
  status public.inspection_session_status not null default 'not_started',
  route_version smallint not null default 1,
  total_stations integer not null,
  total_trees integer not null,
  inspected_trees integer not null default 0,
  requires_issue_photo boolean not null default false,
  revision integer not null default 0,
  started_at timestamptz,
  paused_at timestamptz,
  submitted_at timestamptz,
  client_operation_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint inspection_sessions_counts_check check (
    total_stations > 0
    and total_trees > 0
    and inspected_trees between 0 and total_trees
  ),
  constraint inspection_sessions_route_version_check
    check (route_version > 0),
  constraint inspection_sessions_revision_check check (revision >= 0)
);

create unique index inspection_sessions_client_operation_id_key
  on public.inspection_sessions (client_operation_id)
  where client_operation_id is not null;

create index inspection_sessions_farm_status_idx
  on public.inspection_sessions (farm_id, status);

create index inspection_sessions_section_created_idx
  on public.inspection_sessions (section_id, created_at desc);

create index inspection_sessions_inspector_status_idx
  on public.inspection_sessions (inspector_profile_id, status);

create index inspection_sessions_starting_tree_id_idx
  on public.inspection_sessions (starting_tree_id);

create table public.inspection_session_items (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null
    references public.inspection_sessions(id) on delete cascade,
  tree_id uuid not null
    references public.trees(id) on delete restrict,
  sequence_index integer not null,
  corridor_index integer not null,
  station_index integer not null,
  side public.inspection_item_side not null,
  tree_code text not null,
  row_number integer,
  tree_number integer,
  latitude numeric(9, 6),
  longitude numeric(9, 6),
  status public.inspection_item_status not null default 'pending',
  no_new_issue_found boolean not null default false,
  notes text,
  observed_by_profile_id uuid
    references public.profiles(id) on delete set null,
  observed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint inspection_session_items_sequence_check
    check (sequence_index > 0),
  constraint inspection_session_items_corridor_check
    check (corridor_index > 0),
  constraint inspection_session_items_station_check
    check (station_index > 0),
  constraint inspection_session_items_observation_check check (
    (status = 'pending' and observed_at is null and observed_by_profile_id is null)
    or
    (status = 'inspected' and observed_at is not null and observed_by_profile_id is not null)
  ),
  unique (session_id, tree_id),
  unique (session_id, sequence_index),
  unique (session_id, station_index, side)
);

create index inspection_session_items_session_station_idx
  on public.inspection_session_items (session_id, station_index, side);

create index inspection_session_items_tree_id_idx
  on public.inspection_session_items (tree_id);

-- ------------------------------------------------------------
-- Explicit issue work list and exclusive active claims.
-- ------------------------------------------------------------

create table public.task_tree_issues (
  id uuid primary key default gen_random_uuid(),
  task_id uuid not null
    references public.tasks(id) on delete cascade,
  tree_issue_id uuid not null
    references public.tree_issues(id) on delete cascade,
  work_state public.task_tree_issue_state not null default 'pending',
  resolution_photo_required boolean not null default false,
  resolution_notes text,
  unable_reason public.tree_issue_unable_reason,
  acted_by_profile_id uuid
    references public.profiles(id) on delete set null,
  acted_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint task_tree_issues_outcome_check check (
    (work_state in ('pending', 'returned')
      and unable_reason is null)
    or
    (work_state in ('resolution_submitted', 'resolved')
      and acted_by_profile_id is not null
      and acted_at is not null
      and unable_reason is null)
    or
    (work_state = 'unable_to_fix'
      and acted_by_profile_id is not null
      and acted_at is not null
      and unable_reason is not null)
  ),
  constraint task_tree_issues_other_reason_notes_check check (
    unable_reason is distinct from 'other'
    or nullif(trim(resolution_notes), '') is not null
  ),
  unique (task_id, tree_issue_id)
);

create index task_tree_issues_issue_id_idx
  on public.task_tree_issues (tree_issue_id);

create index task_tree_issues_task_state_idx
  on public.task_tree_issues (task_id, work_state);

create table public.tree_issue_claims (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null
    references public.farms(id) on delete cascade,
  tree_issue_id uuid not null
    references public.tree_issues(id) on delete cascade,
  task_id uuid not null
    references public.tasks(id) on delete cascade,
  claimed_by_profile_id uuid not null
    references public.profiles(id) on delete restrict,
  claimed_at timestamptz not null default now(),
  is_active boolean not null default true,
  released_at timestamptz,
  release_note text,
  client_operation_id uuid,
  created_at timestamptz not null default now(),

  constraint tree_issue_claims_release_check check (
    (is_active and released_at is null)
    or (not is_active and released_at is not null)
  )
);

create unique index tree_issue_claims_one_active_issue_idx
  on public.tree_issue_claims (tree_issue_id)
  where is_active = true;

create unique index tree_issue_claims_client_operation_id_key
  on public.tree_issue_claims (client_operation_id)
  where client_operation_id is not null;

create index tree_issue_claims_task_id_idx
  on public.tree_issue_claims (task_id);

create index tree_issue_claims_worker_active_idx
  on public.tree_issue_claims (claimed_by_profile_id, is_active);

create index tree_issue_claims_farm_active_idx
  on public.tree_issue_claims (farm_id, is_active);

-- ------------------------------------------------------------
-- Append-only issue timeline and inspection outcomes.
-- ------------------------------------------------------------

create table public.tree_issue_events (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null
    references public.farms(id) on delete cascade,
  tree_issue_id uuid not null
    references public.tree_issues(id) on delete cascade,
  tree_id uuid not null
    references public.trees(id) on delete restrict,
  actor_profile_id uuid not null
    references public.profiles(id) on delete restrict,
  event_type public.tree_issue_event_type not null,
  previous_status public.tree_issue_status,
  new_status public.tree_issue_status,
  observed_severity public.issue_severity,
  new_severity public.issue_severity,
  task_id uuid
    references public.tasks(id) on delete set null,
  inspection_session_id uuid
    references public.inspection_sessions(id) on delete set null,
  inspection_item_id uuid
    references public.inspection_session_items(id) on delete set null,
  unable_reason public.tree_issue_unable_reason,
  notes text,
  client_observed_at timestamptz,
  client_operation_id uuid,
  created_at timestamptz not null default now(),

  constraint tree_issue_events_other_reason_notes_check check (
    unable_reason is distinct from 'other'
    or nullif(trim(notes), '') is not null
  )
);

create unique index tree_issue_events_client_operation_id_key
  on public.tree_issue_events (client_operation_id)
  where client_operation_id is not null;

create index tree_issue_events_issue_created_idx
  on public.tree_issue_events (tree_issue_id, created_at desc);

create index tree_issue_events_tree_created_idx
  on public.tree_issue_events (tree_id, created_at desc);

create index tree_issue_events_farm_type_created_idx
  on public.tree_issue_events (farm_id, event_type, created_at desc);

create index tree_issue_events_task_id_idx
  on public.tree_issue_events (task_id)
  where task_id is not null;

create index tree_issue_events_session_id_idx
  on public.tree_issue_events (inspection_session_id)
  where inspection_session_id is not null;

create index tree_issue_events_item_id_idx
  on public.tree_issue_events (inspection_item_id)
  where inspection_item_id is not null;

create table public.inspection_issue_observations (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null
    references public.inspection_sessions(id) on delete cascade,
  item_id uuid not null
    references public.inspection_session_items(id) on delete cascade,
  tree_issue_id uuid
    references public.tree_issues(id) on delete set null,
  issue_type public.tree_issue_type not null,
  outcome public.inspection_observation_outcome not null,
  observed_severity public.issue_severity,
  severity_changed boolean not null default false,
  notes text,
  photo_storage_path text,
  observed_by_profile_id uuid not null
    references public.profiles(id) on delete restrict,
  observed_at timestamptz not null default now(),
  client_operation_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint inspection_observations_severity_check check (
    outcome = 'not_observed'
    or observed_severity is not null
  ),
  constraint inspection_observations_changed_severity_check check (
    not severity_changed or observed_severity is not null
  ),
  unique (item_id, issue_type)
);

create unique index inspection_observations_client_operation_id_key
  on public.inspection_issue_observations (client_operation_id)
  where client_operation_id is not null;

create index inspection_observations_session_id_idx
  on public.inspection_issue_observations (session_id);

create index inspection_observations_issue_id_idx
  on public.inspection_issue_observations (tree_issue_id)
  where tree_issue_id is not null;

create trigger inspection_sessions_set_updated_at
before update on public.inspection_sessions
for each row execute function public.set_updated_at();

create trigger inspection_session_items_set_updated_at
before update on public.inspection_session_items
for each row execute function public.set_updated_at();

create trigger task_tree_issues_set_updated_at
before update on public.task_tree_issues
for each row execute function public.set_updated_at();

create trigger inspection_observations_set_updated_at
before update on public.inspection_issue_observations
for each row execute function public.set_updated_at();

-- ------------------------------------------------------------
-- Authorization helpers and read policies.
-- ------------------------------------------------------------

create or replace function private.can_view_tree_issue(
  p_tree_issue_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tree_issues ti
    where ti.id = p_tree_issue_id
      and (
        private.is_operational_manager(ti.farm_id)
        or ti.reported_by_profile_id = (select auth.uid())
        or exists (
          select 1
          from public.tasks t
          join public.task_assignments ta on ta.task_id = t.id
          where t.related_tree_issue_id = ti.id
            and ta.assignee_profile_id = (select auth.uid())
            and ta.is_active = true
        )
        or exists (
          select 1
          from public.task_tree_issues tti
          join public.task_assignments ta on ta.task_id = tti.task_id
          where tti.tree_issue_id = ti.id
            and ta.assignee_profile_id = (select auth.uid())
            and ta.is_active = true
        )
      )
  );
$$;

create function private.can_view_inspection_session(
  p_session_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.inspection_sessions ins
    where ins.id = p_session_id
      and (
        private.is_operational_manager(ins.farm_id)
        or ins.inspector_profile_id = (select auth.uid())
        or private.can_view_task(ins.task_id)
      )
  );
$$;

create function private.can_view_tree_issue_claim(
  p_claim_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.tree_issue_claims c
    where c.id = p_claim_id
      and (
        private.is_operational_manager(c.farm_id)
        or c.claimed_by_profile_id = (select auth.uid())
        or private.can_view_task(c.task_id)
      )
  );
$$;

-- Evidence on a multi-issue task is private to the issue explicitly recorded
-- in the photo activity metadata. A task-wide photo may be attributed without
-- metadata only when that task is linked to exactly one issue.
create function private.can_view_tree_issue_photo(
  p_photo_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.task_photos tp
    left join public.task_activity_log tal
      on tal.id = tp.task_activity_log_id
    where tp.id = p_photo_id
      and (
        private.can_view_task(tp.task_id)
        or exists (
          select 1
          from public.tree_issues ti
          where private.can_view_tree_issue(ti.id)
            and (
              tal.metadata ->> 'tree_issue_id' = ti.id::text
              or (
                exists (
                  select 1
                  from public.task_tree_issues linked
                  where linked.task_id = tp.task_id
                    and linked.tree_issue_id = ti.id
                )
                and not exists (
                  select 1
                  from public.task_tree_issues other_link
                  where other_link.task_id = tp.task_id
                    and other_link.tree_issue_id <> ti.id
                )
              )
            )
        )
      )
  );
$$;

create or replace function private.can_view_task_photo_path(
  p_storage_path text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.task_photos tp
    where tp.storage_bucket_id = 'farm-evidence'
      and tp.storage_path = p_storage_path
      and private.can_view_tree_issue_photo(tp.id)
  );
$$;

revoke all on function private.can_view_tree_issue(uuid)
from public, anon, authenticated, service_role;
revoke all on function private.can_view_inspection_session(uuid)
from public, anon, authenticated, service_role;
revoke all on function private.can_view_tree_issue_claim(uuid)
from public, anon, authenticated, service_role;
revoke all on function private.can_view_tree_issue_photo(uuid)
from public, anon, authenticated, service_role;

grant execute on function private.can_view_tree_issue(uuid)
to authenticated, service_role;
grant execute on function private.can_view_inspection_session(uuid)
to authenticated, service_role;
grant execute on function private.can_view_tree_issue_claim(uuid)
to authenticated, service_role;
grant execute on function private.can_view_tree_issue_photo(uuid)
to authenticated, service_role;

alter table public.inspection_sessions enable row level security;
alter table public.inspection_session_items enable row level security;
alter table public.task_tree_issues enable row level security;
alter table public.tree_issue_claims enable row level security;
alter table public.tree_issue_events enable row level security;
alter table public.inspection_issue_observations enable row level security;

create policy "inspection sessions visible to managers and assigned inspector"
on public.inspection_sessions for select to authenticated
using ((select private.can_view_inspection_session(id)));

create policy "inspection items visible with session"
on public.inspection_session_items for select to authenticated
using ((select private.can_view_inspection_session(session_id)));

create policy "task issue work visible with task"
on public.task_tree_issues for select to authenticated
using ((select private.can_view_task(task_id)));

create policy "issue claims visible to managers and assigned worker"
on public.tree_issue_claims for select to authenticated
using ((select private.can_view_tree_issue_claim(id)));

create policy "issue events visible with full issue access"
on public.tree_issue_events for select to authenticated
using ((select private.can_view_tree_issue(tree_issue_id)));

create policy "inspection observations visible with session"
on public.inspection_issue_observations for select to authenticated
using (
  (select private.can_view_inspection_session(session_id))
  or (
    tree_issue_id is not null
    and (select private.can_view_tree_issue(tree_issue_id))
  )
);

create policy "task photos visible with full issue access"
on public.task_photos for select to authenticated
using ((select private.can_view_tree_issue_photo(id)));

revoke all on table
  public.inspection_sessions,
  public.inspection_session_items,
  public.task_tree_issues,
  public.tree_issue_claims,
  public.tree_issue_events,
  public.inspection_issue_observations
from public, anon, authenticated;

grant select on table
  public.inspection_sessions,
  public.inspection_session_items,
  public.task_tree_issues,
  public.tree_issue_claims,
  public.tree_issue_events,
  public.inspection_issue_observations
to authenticated, service_role;

-- ------------------------------------------------------------
-- Scope validation and task lifecycle guards.
-- ------------------------------------------------------------

create function private.validate_task_tree_issue_scope()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.tasks t
    join public.tree_issues ti on ti.id = new.tree_issue_id
    where t.id = new.task_id
      and t.farm_id = ti.farm_id
  ) then
    raise exception 'Task and tree issue must belong to the same farm'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger task_tree_issues_validate_scope
before insert or update of task_id, tree_issue_id
on public.task_tree_issues
for each row execute function private.validate_task_tree_issue_scope();

create function private.validate_tree_issue_claim_scope()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.tree_issues ti
    join public.tasks t on t.id = new.task_id
    join public.task_tree_issues tti
      on tti.task_id = t.id
     and tti.tree_issue_id = ti.id
    join public.farm_memberships fm
      on fm.farm_id = ti.farm_id
     and fm.profile_id = new.claimed_by_profile_id
     and fm.is_active = true
     and fm.role in ('owner', 'agricultural_engineer', 'worker')
    where ti.id = new.tree_issue_id
      and ti.farm_id = new.farm_id
      and t.farm_id = new.farm_id
  ) then
    raise exception 'Claim scope, task link, or worker membership is invalid'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger tree_issue_claims_validate_scope
before insert or update of farm_id, tree_issue_id, task_id, claimed_by_profile_id
on public.tree_issue_claims
for each row execute function private.validate_tree_issue_claim_scope();

create function private.guard_issue_task_completion()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status in ('completed', 'needs_engineer_review', 'approved')
    and new.status is distinct from old.status
    and new.task_type <> 'engineer_review'
    and exists (
      select 1
      from public.task_tree_issues tti
      where tti.task_id = new.id
        and tti.work_state in ('pending', 'returned')
    ) then
    raise exception 'Every linked issue needs an individual outcome before task completion'
      using errcode = '23514';
  end if;

  return new;
end;
$$;

create trigger tasks_guard_issue_work_completion
before update of status on public.tasks
for each row execute function private.guard_issue_task_completion();

create function private.release_issue_claims_for_closed_task()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if new.status in ('completed', 'approved', 'cancelled')
    and new.status is distinct from old.status then
    update public.tree_issue_claims
    set
      is_active = false,
      released_at = now(),
      release_note = case
        when new.status = 'cancelled' then 'Task cancelled'
        else 'Task closed'
      end
    where task_id = new.id
      and is_active = true;
  end if;

  return new;
end;
$$;

create trigger tasks_release_issue_claims
after update of status on public.tasks
for each row execute function private.release_issue_claims_for_closed_task();

revoke all on function private.validate_task_tree_issue_scope()
from public, anon, authenticated, service_role;
revoke all on function private.validate_tree_issue_claim_scope()
from public, anon, authenticated, service_role;
revoke all on function private.guard_issue_task_completion()
from public, anon, authenticated, service_role;
revoke all on function private.release_issue_claims_for_closed_task()
from public, anon, authenticated, service_role;

-- ------------------------------------------------------------
-- Safe summary surface. Other workers receive only these columns, never the
-- issue description, event notes, actors, or photo paths.
-- ------------------------------------------------------------

create function public.list_tree_issue_summaries(
  p_farm_id uuid,
  p_issue_type public.tree_issue_type default null,
  p_severity public.issue_severity default null,
  p_only_unclaimed boolean default false
)
returns table (
  tree_issue_id uuid,
  farm_id uuid,
  tree_id uuid,
  tree_code text,
  section_id uuid,
  section_code text,
  issue_type public.tree_issue_type,
  severity public.issue_severity,
  status public.tree_issue_status,
  reported_at timestamptz,
  active_issue_count integer,
  is_claimed boolean,
  claimed_by_current_user boolean,
  can_view_details boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.is_operational_farm_member(p_farm_id) then
    raise exception 'Operational farm membership is required'
      using errcode = '42501';
  end if;

  return query
  select
    ti.id,
    ti.farm_id,
    ti.tree_id,
    tr.tree_code,
    tr.section_id,
    fs.code,
    ti.issue_type,
    ti.severity,
    ti.status,
    ti.reported_at,
    (
      select count(*)::integer
      from public.tree_issues active_issue
      where active_issue.farm_id = ti.farm_id
        and active_issue.tree_id = ti.tree_id
        and active_issue.status in ('open', 'in_review')
    ),
    (c.id is not null),
    (c.claimed_by_profile_id = auth.uid()),
    private.can_view_tree_issue(ti.id)
  from public.tree_issues ti
  join public.trees tr on tr.id = ti.tree_id
  join public.farm_sections fs on fs.id = tr.section_id
  left join public.tree_issue_claims c
    on c.tree_issue_id = ti.id
   and c.is_active = true
  where ti.farm_id = p_farm_id
    and ti.status in ('open', 'in_review')
    and (p_issue_type is null or ti.issue_type = p_issue_type)
    and (p_severity is null or ti.severity = p_severity)
    and (not p_only_unclaimed or c.id is null)
  order by
    case ti.severity
      when 'urgent' then 1
      when 'high' then 2
      when 'medium' then 3
      else 4
    end,
    ti.reported_at;
end;
$$;

revoke all on function public.list_tree_issue_summaries(
  uuid, public.tree_issue_type, public.issue_severity, boolean
) from public, anon, authenticated, service_role;

grant execute on function public.list_tree_issue_summaries(
  uuid, public.tree_issue_type, public.issue_severity, boolean
) to authenticated, service_role;

-- Full farm-wide issue register for managers. This is intentionally separate
-- from list_tree_issue_summaries so the worker-safe contract never grows
-- assignment identities or terminal history by accident.
create function public.list_manager_tree_issues(
  p_farm_id uuid
)
returns table (
  tree_issue_id uuid,
  farm_id uuid,
  tree_id uuid,
  tree_code text,
  section_id uuid,
  section_code text,
  issue_type public.tree_issue_type,
  severity public.issue_severity,
  status public.tree_issue_status,
  reported_at timestamptz,
  resolved_at timestamptz,
  active_issue_count integer,
  is_claimed boolean,
  assigned_profile_id uuid,
  assigned_name text,
  issue_source text
)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.is_operational_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can view the manager issue register'
      using errcode = '42501';
  end if;

  return query
  select
    ti.id,
    ti.farm_id,
    ti.tree_id,
    tr.tree_code,
    tr.section_id,
    fs.code,
    ti.issue_type,
    ti.severity,
    ti.status,
    ti.reported_at,
    ti.resolved_at,
    (
      select count(*)::integer
      from public.tree_issues active_issue
      where active_issue.farm_id = ti.farm_id
        and active_issue.tree_id = ti.tree_id
        and active_issue.status in ('open', 'in_review')
    ),
    coalesce(latest_claim.is_active, false),
    latest_claim.claimed_by_profile_id,
    assignee.full_name,
    case when exists (
      select 1
      from public.tree_issue_events event
      where event.tree_issue_id = ti.id
        and event.event_type = 'detected'
        and event.inspection_session_id is not null
    ) then 'inspection' else 'quick_report' end
  from public.tree_issues ti
  join public.trees tr on tr.id = ti.tree_id
  join public.farm_sections fs on fs.id = tr.section_id
  left join lateral (
    select c.claimed_by_profile_id, c.is_active
    from public.tree_issue_claims c
    where c.tree_issue_id = ti.id
    order by c.is_active desc, c.claimed_at desc, c.id
    limit 1
  ) latest_claim on true
  left join public.profiles assignee
    on assignee.id = latest_claim.claimed_by_profile_id
  where ti.farm_id = p_farm_id
  order by
    case when ti.status in ('open', 'in_review') then 0 else 1 end,
    case ti.severity
      when 'urgent' then 1
      when 'high' then 2
      when 'medium' then 3
      else 4
    end,
    ti.reported_at desc;
end;
$$;

revoke all on function public.list_manager_tree_issues(uuid)
from public, anon, authenticated, service_role;
grant execute on function public.list_manager_tree_issues(uuid)
to authenticated, service_role;

-- One authorized detail contract keeps private fields out of the worker
-- summary surface and returns only evidence attributable to this issue.
create function public.get_tree_issue_details(
  p_tree_issue_id uuid
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_issue public.tree_issues%rowtype;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.can_view_tree_issue(p_tree_issue_id) then
    raise exception 'Full issue access is required'
      using errcode = '42501';
  end if;

  select *
  into v_issue
  from public.tree_issues ti
  where ti.id = p_tree_issue_id;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  return jsonb_build_object(
    'issue', to_jsonb(v_issue),
    'events', coalesce((
      select jsonb_agg(to_jsonb(event_row) order by event_row.created_at desc)
      from public.tree_issue_events event_row
      where event_row.tree_issue_id = p_tree_issue_id
    ), '[]'::jsonb),
    'observations', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', observation.id,
          'session_id', observation.session_id,
          'item_id', observation.item_id,
          'tree_issue_id', observation.tree_issue_id,
          'issue_type', observation.issue_type,
          'outcome', observation.outcome,
          'observed_severity', observation.observed_severity,
          'severity_changed', observation.severity_changed,
          'notes', observation.notes,
          'photo_storage_path', observation.photo_storage_path,
          'observed_by_profile_id', observation.observed_by_profile_id,
          'observed_at', observation.observed_at,
          'created_at', observation.created_at
        ) order by observation.observed_at desc
      )
      from public.inspection_issue_observations observation
      where observation.tree_issue_id = p_tree_issue_id
    ), '[]'::jsonb),
    'linked_tasks', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'task_id', linked_task.id,
          'title', linked_task.title,
          'status', linked_task.status,
          'task_type', linked_task.task_type,
          'can_open', private.can_view_task(linked_task.id)
        ) order by linked_task.created_at desc
      )
      from public.tasks linked_task
      where linked_task.related_tree_issue_id = p_tree_issue_id
        or exists (
          select 1
          from public.task_tree_issues work_link
          where work_link.task_id = linked_task.id
            and work_link.tree_issue_id = p_tree_issue_id
        )
        or exists (
          select 1
          from public.tree_issue_events event_link
          where event_link.task_id = linked_task.id
            and event_link.tree_issue_id = p_tree_issue_id
        )
    ), '[]'::jsonb),
    'evidence', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', photo.id,
          'task_id', photo.task_id,
          'task_activity_log_id', photo.task_activity_log_id,
          'engineer_review_id', photo.engineer_review_id,
          'storage_bucket_id', photo.storage_bucket_id,
          'storage_path', photo.storage_path,
          'photo_type', photo.photo_type,
          'caption', photo.caption,
          'uploaded_by_profile_id', photo.uploaded_by_profile_id,
          'taken_at', photo.taken_at,
          'created_at', photo.created_at
        ) order by photo.created_at
      )
      from public.task_photos photo
      join public.tasks photo_task on photo_task.id = photo.task_id
      left join public.task_activity_log photo_activity
        on photo_activity.id = photo.task_activity_log_id
      where photo_activity.metadata ->> 'tree_issue_id' = p_tree_issue_id::text
        or (
          (
            photo_task.related_tree_issue_id = p_tree_issue_id
            or exists (
              select 1
              from public.task_tree_issues photo_link
              where photo_link.task_id = photo.task_id
                and photo_link.tree_issue_id = p_tree_issue_id
            )
          )
          and not exists (
            select 1
            from public.task_tree_issues other_photo_link
            where other_photo_link.task_id = photo.task_id
              and other_photo_link.tree_issue_id <> p_tree_issue_id
          )
        )
    ), '[]'::jsonb)
  );
end;
$$;

revoke all on function public.get_tree_issue_details(uuid)
from public, anon, authenticated, service_role;

grant execute on function public.get_tree_issue_details(uuid)
to authenticated, service_role;

-- ------------------------------------------------------------
-- Quick reporting remains source compatible, but now creates or confirms one
-- active bucket. Every submission still receives a review task so the current
-- Flutter photo path and review workflow remain valid.
-- ------------------------------------------------------------

create or replace function public.report_tree_issue(
  p_tree_id uuid,
  p_issue_type public.tree_issue_type,
  p_severity public.issue_severity,
  p_description text default null,
  p_photo_storage_path text default null,
  p_op_id uuid default null
)
returns table (
  tree_issue_id uuid,
  task_id uuid
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_issue_id uuid;
  v_task_id uuid;
  v_existing_tree_id uuid;
  v_existing_actor_id uuid;
  v_created boolean := false;
  v_photo_activity_log_id uuid;
  v_priority public.task_priority;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select t.farm_id
  into v_farm_id
  from public.trees t
  where t.id = p_tree_id
    and t.is_active = true;

  if not found then
    raise exception 'Tree not found or inactive'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_farm_member(v_farm_id) then
    raise exception 'You do not have access to this farm'
      using errcode = '42501';
  end if;

  if p_op_id is not null then
    select
      tie.tree_issue_id,
      tie.task_id,
      tie.tree_id,
      tie.actor_profile_id
    into
      v_issue_id,
      v_task_id,
      v_existing_tree_id,
      v_existing_actor_id
    from public.tree_issue_events tie
    where tie.client_operation_id = p_op_id;

    if found then
      if v_existing_tree_id is distinct from p_tree_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different tree issue operation'
          using errcode = '23514';
      end if;

      if v_task_id is null then
        raise exception 'Applied tree issue operation is missing its review task'
          using errcode = 'P0002';
      end if;

      return query select v_issue_id, v_task_id;
      return;
    end if;
  end if;

  insert into public.tree_issues (
    farm_id,
    tree_id,
    issue_type,
    severity,
    status,
    description,
    reported_by_profile_id,
    client_operation_id
  )
  values (
    v_farm_id,
    p_tree_id,
    p_issue_type,
    p_severity,
    'in_review',
    p_description,
    v_actor_id,
    p_op_id
  )
  on conflict (farm_id, tree_id, issue_type)
    where status in ('open', 'in_review')
  do nothing
  returning id into v_issue_id;

  if v_issue_id is not null then
    v_created := true;
  else
    select ti.id
    into v_issue_id
    from public.tree_issues ti
    where ti.farm_id = v_farm_id
      and ti.tree_id = p_tree_id
      and ti.issue_type = p_issue_type
      and ti.status in ('open', 'in_review')
    for update;

    if not found then
      raise exception 'The active issue bucket changed while reporting; retry the operation'
        using errcode = '40001';
    end if;
  end if;

  v_priority := case p_severity
    when 'urgent' then 'urgent'::public.task_priority
    when 'high' then 'high'::public.task_priority
    when 'medium' then 'medium'::public.task_priority
    else 'low'::public.task_priority
  end;

  insert into public.tasks (
    farm_id,
    tree_id,
    related_tree_issue_id,
    task_type,
    title,
    description,
    priority,
    status,
    requires_engineer_review,
    created_by_profile_id
  )
  values (
    v_farm_id,
    p_tree_id,
    v_issue_id,
    'engineer_review',
    'Engineer review: ' || initcap(replace(p_issue_type::text, '_', ' ')),
    p_description,
    v_priority,
    'needs_engineer_review',
    true,
    v_actor_id
  )
  returning id into v_task_id;

  insert into public.task_tree_issues (task_id, tree_issue_id)
  values (v_task_id, v_issue_id)
  on conflict on constraint task_tree_issues_task_id_tree_issue_id_key
  do nothing;

  update public.tree_issues
  set linked_task_id = coalesce(linked_task_id, v_task_id)
  where id = v_issue_id;

  insert into public.tree_issue_events (
    farm_id,
    tree_issue_id,
    tree_id,
    actor_profile_id,
    event_type,
    previous_status,
    new_status,
    observed_severity,
    task_id,
    notes,
    client_operation_id
  )
  values (
    v_farm_id,
    v_issue_id,
    p_tree_id,
    v_actor_id,
    case
      when v_created then 'detected'::public.tree_issue_event_type
      else 'confirmed'::public.tree_issue_event_type
    end,
    case when v_created then null else (
      select status from public.tree_issues where id = v_issue_id
    ) end,
    (select status from public.tree_issues where id = v_issue_id),
    p_severity,
    v_task_id,
    p_description,
    p_op_id
  );

  insert into public.task_activity_log (
    task_id,
    actor_profile_id,
    action,
    new_status,
    note,
    metadata
  )
  values (
    v_task_id,
    v_actor_id,
    'created',
    'needs_engineer_review',
    p_description,
    jsonb_build_object(
      'tree_issue_id', v_issue_id,
      'issue_type', p_issue_type::text,
      'severity', p_severity::text,
      'confirmed_existing', not v_created
    )
  );

  if p_photo_storage_path is not null then
    if not private.is_valid_task_photo_path(v_task_id, p_photo_storage_path) then
      raise exception 'Photo path must follow {auth_user_uuid}/{farm_id}/{task_id}/filename'
        using errcode = '23514';
    end if;

    insert into public.task_activity_log (
      task_id,
      actor_profile_id,
      action,
      new_status,
      metadata
    )
    values (
      v_task_id,
      v_actor_id,
      'photo_added',
      'needs_engineer_review',
      jsonb_build_object(
        'photo_type', 'issue',
        'storage_path', p_photo_storage_path
      )
    )
    returning id into v_photo_activity_log_id;

    insert into public.task_photos (
      task_id,
      task_activity_log_id,
      storage_path,
      photo_type,
      uploaded_by_profile_id
    )
    values (
      v_task_id,
      v_photo_activity_log_id,
      p_photo_storage_path,
      'issue',
      v_actor_id
    );
  end if;

  return query select v_issue_id, v_task_id;
end;
$$;

revoke all on function public.report_tree_issue(
  uuid, public.tree_issue_type, public.issue_severity, text, text, uuid
) from public, anon, authenticated, service_role;

grant execute on function public.report_tree_issue(
  uuid, public.tree_issue_type, public.issue_severity, text, text, uuid
) to authenticated, service_role;

create function private.task_type_for_tree_issue(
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

-- Explicit severity changes and dismissal are manager actions. Inspection
-- confirmations use the same event rules inside save_inspection_station.
create function public.change_tree_issue_severity(
  p_tree_issue_id uuid,
  p_severity public.issue_severity,
  p_notes text default null,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_issue.farm_id) then
    raise exception 'Only the owner or agricultural engineer can change issue severity'
      using errcode = '42501';
  end if;

  if v_issue.status not in ('open', 'in_review') then
    raise exception 'Only an active issue severity can be changed'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  if v_issue.severity = p_severity then
    return;
  end if;

  update public.tree_issues
  set severity = p_severity
  where id = p_tree_issue_id;

  insert into public.tree_issue_events (
    farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
    previous_status, new_status, observed_severity, new_severity, notes,
    client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
    'severity_changed', v_issue.status, v_issue.status, v_issue.severity,
    p_severity, p_notes, p_op_id
  );
end;
$$;

create function public.dismiss_tree_issue(
  p_tree_issue_id uuid,
  p_notes text,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if nullif(trim(p_notes), '') is null then
    raise exception 'Dismissal notes are required'
      using errcode = '23514';
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_issue.farm_id) then
    raise exception 'Only the owner or agricultural engineer can dismiss issues'
      using errcode = '42501';
  end if;

  if v_issue.status not in ('open', 'in_review') then
    raise exception 'Only an active issue can be dismissed'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  update public.tree_issues
  set
    status = 'dismissed',
    reviewed_by_profile_id = v_actor_id,
    reviewed_at = now(),
    resolved_by_profile_id = null,
    resolved_at = null,
    resolution_notes = p_notes
  where id = v_issue.id;

  update public.tree_issue_claims
  set
    is_active = false,
    released_at = now(),
    release_note = 'Issue dismissed'
  where tree_issue_id = v_issue.id
    and is_active = true;

  insert into public.tree_issue_events (
    farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
    previous_status, new_status, notes, client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
    'dismissed', v_issue.status, 'dismissed', p_notes, p_op_id
  );
end;
$$;

-- Online-only single issue claim. Locking the issue plus the active-claim
-- partial unique index makes concurrent claims first-writer-wins.
create function public.claim_tree_issue(
  p_tree_issue_id uuid,
  p_op_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
  v_task_id uuid;
  v_existing_issue_id uuid;
  v_existing_actor_id uuid;
  v_task_type public.task_type;
  v_priority public.task_priority;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if p_op_id is not null then
    select c.task_id, c.tree_issue_id, c.claimed_by_profile_id
    into v_task_id, v_existing_issue_id, v_existing_actor_id
    from public.tree_issue_claims c
    where c.client_operation_id = p_op_id;

    if found then
      if v_existing_issue_id is distinct from p_tree_issue_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different claim'
          using errcode = '23514';
      end if;
      return v_task_id;
    end if;
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_farm_member(v_issue.farm_id) then
    raise exception 'Operational farm membership is required'
      using errcode = '42501';
  end if;

  if v_issue.status <> 'open' then
    raise exception 'Only a confirmed open issue can be claimed'
      using errcode = '23514';
  end if;

  if exists (
    select 1 from public.tree_issue_claims c
    where c.tree_issue_id = v_issue.id and c.is_active = true
  ) then
    raise exception 'This issue has already been claimed'
      using errcode = '23505';
  end if;

  v_task_type := private.task_type_for_tree_issue(v_issue.issue_type);
  v_priority := case v_issue.severity
    when 'urgent' then 'urgent'::public.task_priority
    when 'high' then 'high'::public.task_priority
    when 'medium' then 'medium'::public.task_priority
    else 'low'::public.task_priority
  end;

  insert into public.tasks (
    farm_id, tree_id, related_tree_issue_id, task_type, title, description,
    priority, status, requires_engineer_review, created_by_profile_id
  ) values (
    v_issue.farm_id,
    v_issue.tree_id,
    v_issue.id,
    v_task_type,
    'Resolve issue: ' || initcap(replace(v_issue.issue_type::text, '_', ' ')),
    v_issue.description,
    v_priority,
    'assigned',
    true,
    v_actor_id
  ) returning id into v_task_id;

  insert into public.task_tree_issues (task_id, tree_issue_id)
  values (v_task_id, v_issue.id);

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_task_id, v_actor_id, v_actor_id
  );

  insert into public.tree_issue_claims (
    farm_id, tree_issue_id, task_id, claimed_by_profile_id,
    client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_task_id, v_actor_id, p_op_id
  );

  update public.tree_issues
  set linked_task_id = coalesce(linked_task_id, v_task_id)
  where id = v_issue.id;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'created', 'assigned',
    jsonb_build_object(
      'tree_issue_id', v_issue.id,
      'self_claimed', true,
      'requires_engineer_review', true
    )
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'assigned', 'assigned',
    jsonb_build_object('assignee_profile_ids', jsonb_build_array(v_actor_id))
  );

  return v_task_id;
exception
  when unique_violation then
    if p_op_id is not null then
      select c.task_id, c.tree_issue_id, c.claimed_by_profile_id
      into v_task_id, v_existing_issue_id, v_existing_actor_id
      from public.tree_issue_claims c
      where c.client_operation_id = p_op_id;
      if found
        and v_existing_issue_id = p_tree_issue_id
        and v_existing_actor_id = v_actor_id then
        return v_task_id;
      end if;
    end if;
    raise exception 'This issue has already been claimed'
      using errcode = '23505';
end;
$$;

-- Manager assignment mirrors self-claiming but chooses one active operational
-- farm member. Creating the task, assignment, target, issue link, and claim in
-- one transaction prevents orphan tasks and double assignment races.
create function public.assign_tree_issue(
  p_tree_issue_id uuid,
  p_assignee_profile_id uuid,
  p_requires_engineer_review boolean default true,
  p_op_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
  v_task_id uuid;
  v_existing_issue_id uuid;
  v_existing_assignee_id uuid;
  v_task_type public.task_type;
  v_priority public.task_priority;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if p_assignee_profile_id is null then
    raise exception 'An assignee is required'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    select c.task_id, c.tree_issue_id, c.claimed_by_profile_id
    into v_task_id, v_existing_issue_id, v_existing_assignee_id
    from public.tree_issue_claims c
    where c.client_operation_id = p_op_id;

    if found then
      if v_existing_issue_id is distinct from p_tree_issue_id
        or v_existing_assignee_id is distinct from p_assignee_profile_id then
        raise exception 'Operation ID is already associated with a different assignment'
          using errcode = '23514';
      end if;
      return v_task_id;
    end if;
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if not found then
    raise exception 'Tree issue not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_issue.farm_id) then
    raise exception 'Only the owner or agricultural engineer can assign issue work'
      using errcode = '42501';
  end if;

  if not exists (
    select 1
    from public.farm_memberships fm
    join public.profiles p on p.id = fm.profile_id
    where fm.farm_id = v_issue.farm_id
      and fm.profile_id = p_assignee_profile_id
      and fm.is_active = true
      and fm.role in ('owner', 'agricultural_engineer', 'worker')
      and p.is_active = true
  ) then
    raise exception 'Assignee must be an active operational member of this farm'
      using errcode = '23514';
  end if;

  if v_issue.status <> 'open' then
    raise exception 'Only a confirmed open issue can be assigned'
      using errcode = '23514';
  end if;

  if exists (
    select 1 from public.tree_issue_claims c
    where c.tree_issue_id = v_issue.id and c.is_active = true
  ) then
    raise exception 'This issue has already been assigned'
      using errcode = '23505';
  end if;

  v_task_type := private.task_type_for_tree_issue(v_issue.issue_type);
  v_priority := case v_issue.severity
    when 'urgent' then 'urgent'::public.task_priority
    when 'high' then 'high'::public.task_priority
    when 'medium' then 'medium'::public.task_priority
    else 'low'::public.task_priority
  end;

  insert into public.tasks (
    farm_id, tree_id, related_tree_issue_id, task_type, title, description,
    priority, status, requires_engineer_review, created_by_profile_id
  ) values (
    v_issue.farm_id,
    v_issue.tree_id,
    v_issue.id,
    v_task_type,
    'Resolve issue: ' || initcap(replace(v_issue.issue_type::text, '_', ' ')),
    v_issue.description,
    v_priority,
    'assigned',
    p_requires_engineer_review,
    v_actor_id
  ) returning id into v_task_id;

  insert into public.task_tree_issues (task_id, tree_issue_id)
  values (v_task_id, v_issue.id);

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_task_id, p_assignee_profile_id, v_actor_id
  );

  insert into public.tree_issue_claims (
    farm_id, tree_issue_id, task_id, claimed_by_profile_id,
    client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_task_id, p_assignee_profile_id, p_op_id
  );

  update public.tree_issues
  set linked_task_id = coalesce(linked_task_id, v_task_id)
  where id = v_issue.id;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'created', 'assigned',
    jsonb_build_object(
      'tree_issue_id', v_issue.id,
      'manager_assigned', true,
      'requires_engineer_review', p_requires_engineer_review
    )
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'assigned', 'assigned',
    jsonb_build_object(
      'assignee_profile_ids', jsonb_build_array(p_assignee_profile_id)
    )
  );

  return v_task_id;
exception
  when unique_violation then
    if p_op_id is not null then
      select c.task_id, c.tree_issue_id, c.claimed_by_profile_id
      into v_task_id, v_existing_issue_id, v_existing_assignee_id
      from public.tree_issue_claims c
      where c.client_operation_id = p_op_id;
      if found
        and v_existing_issue_id = p_tree_issue_id
        and v_existing_assignee_id = p_assignee_profile_id then
        return v_task_id;
      end if;
    end if;
    raise exception 'This issue has already been assigned'
      using errcode = '23505';
end;
$$;

-- Managers can attach an explicit list of issues to an already assigned task.
-- Exactly one active assignee is required so each issue has one accountable
-- worker. The task target set must be empty or tree-based.
create function public.set_task_tree_issues(
  p_task_id uuid,
  p_tree_issue_ids uuid[],
  p_resolution_photo_required boolean default false,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_task_type public.task_type;
  v_assignee_id uuid;
  v_unique_count integer;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select farm_id, task_type
  into v_farm_id, v_task_type
  from public.tasks
  where id = p_task_id
  for update;

  if not found then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can configure issue work'
      using errcode = '42501';
  end if;

  if v_task_type in ('engineer_review', 'tree_inspection') then
    raise exception 'Detection review and inspection tasks cannot be resolution batches'
      using errcode = '23514';
  end if;

  if p_tree_issue_ids is null or cardinality(p_tree_issue_ids) = 0 then
    raise exception 'At least one tree issue is required'
      using errcode = '23514';
  end if;

  select count(distinct issue_id)
  into v_unique_count
  from unnest(p_tree_issue_ids) as issue_id;

  if v_unique_count <> cardinality(p_tree_issue_ids) then
    raise exception 'Tree issue list cannot contain duplicates'
      using errcode = '23514';
  end if;

  select ta.assignee_profile_id
  into v_assignee_id
  from public.task_assignments ta
  where ta.task_id = p_task_id
    and ta.is_active = true
  order by ta.assignee_profile_id
  limit 1;

  if v_assignee_id is null or (
    select count(*)
    from public.task_assignments ta
    where ta.task_id = p_task_id
      and ta.is_active = true
  ) <> 1 then
    raise exception 'Issue resolution tasks require exactly one active assignee'
      using errcode = '23514';
  end if;

  perform ti.id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  order by ti.id
  for update;

  if (
    select count(*)
    from public.tree_issues ti
    where ti.id = any (p_tree_issue_ids)
      and ti.farm_id = v_farm_id
      and ti.status = 'open'
  ) <> cardinality(p_tree_issue_ids) then
    raise exception 'Every issue must be a confirmed open issue in the task farm'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from public.tree_issue_claims c
    where c.tree_issue_id = any (p_tree_issue_ids)
      and c.is_active = true
      and c.task_id <> p_task_id
  ) then
    raise exception 'One or more issues are already assigned to another active task'
      using errcode = '23505';
  end if;

  if exists (
    select 1
    from public.task_targets tt
    where tt.task_id = p_task_id
      and tt.tree_id is null
  ) then
    raise exception 'Issue resolution tasks may only use tree targets'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  insert into public.task_tree_issues (
    task_id, tree_issue_id, resolution_photo_required
  )
  select p_task_id, ti.id, p_resolution_photo_required
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  on conflict (task_id, tree_issue_id) do update
  set resolution_photo_required = excluded.resolution_photo_required;

  insert into public.task_targets (task_id, tree_id)
  select p_task_id, ti.tree_id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
  on conflict do nothing;

  insert into public.tree_issue_claims (
    farm_id, tree_issue_id, task_id, claimed_by_profile_id
  )
  select v_farm_id, ti.id, p_task_id, v_assignee_id
  from public.tree_issues ti
  where ti.id = any (p_tree_issue_ids)
    and not exists (
      select 1
      from public.tree_issue_claims c
      where c.tree_issue_id = ti.id
        and c.task_id = p_task_id
        and c.is_active = true
    );

  if cardinality(p_tree_issue_ids) = 1 then
    update public.tasks
    set related_tree_issue_id = p_tree_issue_ids[1]
    where id = p_task_id;
  end if;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  )
  select
    p_task_id,
    v_actor_id,
    'commented',
    t.status,
    jsonb_build_object(
      'linked_tree_issue_ids', to_jsonb(p_tree_issue_ids),
      'resolution_photo_required', p_resolution_photo_required
    )
  from public.tasks t
  where t.id = p_task_id;
end;
$$;

create function public.resolve_tree_issue(
  p_task_id uuid,
  p_tree_issue_id uuid,
  p_notes text default null,
  p_photo_storage_path text default null,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
  v_requires_review boolean;
  v_photo_required boolean;
  v_work_state public.task_tree_issue_state;
  v_event_type public.tree_issue_event_type;
  v_activity_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.can_operate_task(p_task_id) then
    raise exception 'You are not assigned to this task'
      using errcode = '42501';
  end if;

  select t.requires_engineer_review, tti.resolution_photo_required,
         tti.work_state
  into v_requires_review, v_photo_required, v_work_state
  from public.tasks t
  join public.task_tree_issues tti on tti.task_id = t.id
  where t.id = p_task_id
    and tti.tree_issue_id = p_tree_issue_id
  for update of t, tti;

  if not found then
    raise exception 'This issue is not explicitly included in the assigned task'
      using errcode = 'P0002';
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if v_issue.status not in ('open', 'in_review') then
    raise exception 'Only an active issue can be resolved'
      using errcode = '23514';
  end if;

  if v_work_state not in ('pending', 'returned') then
    raise exception 'This issue already has an outcome for the task'
      using errcode = '23514';
  end if;

  if v_photo_required and p_photo_storage_path is null then
    raise exception 'This task requires a resolution photo for the issue'
      using errcode = '23514';
  end if;

  if p_photo_storage_path is not null
    and not private.is_valid_task_photo_path(p_task_id, p_photo_storage_path) then
    raise exception 'Photo path must follow {auth_user_uuid}/{farm_id}/{task_id}/filename'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  if v_requires_review then
    update public.task_tree_issues
    set
      work_state = 'resolution_submitted',
      resolution_notes = p_notes,
      unable_reason = null,
      acted_by_profile_id = v_actor_id,
      acted_at = now()
    where task_id = p_task_id
      and tree_issue_id = p_tree_issue_id;
    v_event_type := 'resolution_submitted';
  else
    update public.tree_issues
    set
      status = 'resolved',
      resolved_by_profile_id = v_actor_id,
      resolved_at = now(),
      resolution_notes = p_notes
    where id = p_tree_issue_id;

    update public.task_tree_issues
    set
      work_state = 'resolved',
      resolution_notes = p_notes,
      unable_reason = null,
      acted_by_profile_id = v_actor_id,
      acted_at = now()
    where task_id = p_task_id
      and tree_issue_id = p_tree_issue_id;

    update public.tree_issue_claims
    set is_active = false, released_at = now(), release_note = 'Issue resolved'
    where tree_issue_id = p_tree_issue_id
      and task_id = p_task_id
      and is_active = true;
    v_event_type := 'resolved';
  end if;

  insert into public.tree_issue_events (
    farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
    previous_status, new_status, task_id, notes, client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id, v_event_type,
    v_issue.status,
    case when v_requires_review then v_issue.status else 'resolved' end,
    p_task_id, p_notes, p_op_id
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, note, metadata
  )
  select
    p_task_id, v_actor_id, 'commented', t.status, p_notes,
    jsonb_build_object(
      'tree_issue_id', p_tree_issue_id,
      'issue_outcome', v_event_type::text
    )
  from public.tasks t
  where t.id = p_task_id
  returning id into v_activity_id;

  if p_photo_storage_path is not null then
    insert into public.task_photos (
      task_id, task_activity_log_id, storage_path, photo_type,
      uploaded_by_profile_id
    ) values (
      p_task_id, v_activity_id, p_photo_storage_path, 'after', v_actor_id
    );
  end if;
end;
$$;

create function public.mark_tree_issue_unable_to_fix(
  p_task_id uuid,
  p_tree_issue_id uuid,
  p_reason public.tree_issue_unable_reason,
  p_notes text default null,
  p_op_id uuid default null,
  p_photo_storage_path text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_issue public.tree_issues%rowtype;
  v_work_state public.task_tree_issue_state;
  v_activity_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if p_reason = 'other' and nullif(trim(p_notes), '') is null then
    raise exception 'Notes are required when the unable reason is Other'
      using errcode = '23514';
  end if;

  if not private.can_operate_task(p_task_id) then
    raise exception 'You are not assigned to this task'
      using errcode = '42501';
  end if;

  select tti.work_state
  into v_work_state
  from public.task_tree_issues tti
  where tti.task_id = p_task_id
    and tti.tree_issue_id = p_tree_issue_id
  for update;

  if not found then
    raise exception 'This issue is not explicitly included in the assigned task'
      using errcode = 'P0002';
  end if;

  if p_photo_storage_path is not null
    and not private.is_valid_task_photo_path(p_task_id, p_photo_storage_path) then
    raise exception 'Photo path must follow {auth_user_uuid}/{farm_id}/{task_id}/filename'
      using errcode = '23514';
  end if;

  if v_work_state not in ('pending', 'returned') then
    raise exception 'This issue already has an outcome for the task'
      using errcode = '23514';
  end if;

  select * into v_issue
  from public.tree_issues
  where id = p_tree_issue_id
  for update;

  if v_issue.status not in ('open', 'in_review') then
    raise exception 'Only an active issue can be marked unable to fix'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  update public.task_tree_issues
  set
    work_state = 'unable_to_fix',
    resolution_notes = p_notes,
    unable_reason = p_reason,
    acted_by_profile_id = v_actor_id,
    acted_at = now()
  where task_id = p_task_id
    and tree_issue_id = p_tree_issue_id;

  insert into public.tree_issue_events (
    farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
    previous_status, new_status, task_id, unable_reason, notes,
    client_operation_id
  ) values (
    v_issue.farm_id, v_issue.id, v_issue.tree_id, v_actor_id,
    'unable_to_fix', v_issue.status, v_issue.status, p_task_id, p_reason,
    p_notes, p_op_id
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, note, metadata
  )
  select
    p_task_id, v_actor_id, 'commented', t.status, p_notes,
    jsonb_build_object(
      'tree_issue_id', p_tree_issue_id,
      'issue_outcome', 'unable_to_fix',
      'unable_reason', p_reason::text
    )
  from public.tasks t
  where t.id = p_task_id
  returning id into v_activity_id;

  if p_photo_storage_path is not null then
    insert into public.task_photos (
      task_id, task_activity_log_id, storage_path, photo_type,
      uploaded_by_profile_id
    ) values (
      p_task_id, v_activity_id, p_photo_storage_path, 'after', v_actor_id
    );
  end if;
end;
$$;

do $$
declare
  v_signature text;
begin
  foreach v_signature in array array[
    'public.change_tree_issue_severity(uuid, public.issue_severity, text, uuid)',
    'public.dismiss_tree_issue(uuid, text, uuid)',
    'public.claim_tree_issue(uuid, uuid)',
    'public.assign_tree_issue(uuid, uuid, boolean, uuid)',
    'public.set_task_tree_issues(uuid, uuid[], boolean, uuid)',
    'public.resolve_tree_issue(uuid, uuid, text, text, uuid)',
    'public.mark_tree_issue_unable_to_fix(uuid, uuid, public.tree_issue_unable_reason, text, uuid, text)'
  ] loop
    execute format(
      'revoke all on function %s from public, anon, authenticated, service_role',
      v_signature
    );
    execute format(
      'grant execute on function %s to authenticated, service_role',
      v_signature
    );
  end loop;
end;
$$;

-- ------------------------------------------------------------
-- Review semantics by task purpose:
--   * detection review confirms/opens; it never resolves
--   * inspection review confirms all in-review detections in the session
--   * resolution review closes only explicitly linked submitted outcomes
-- The signature and inventory behavior remain compatible with existing apps.
-- ------------------------------------------------------------

create or replace function public.review_task(
  p_task_id uuid,
  p_decision public.engineer_review_decision,
  p_notes text default null,
  p_photo_storage_path text default null,
  p_op_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_old_status public.task_status;
  v_new_status public.task_status;
  v_task_type public.task_type;
  v_issue_id uuid;
  v_review_id uuid;
  v_existing_task_id uuid;
  v_existing_actor_id uuid;
  v_restored numeric := 0;
  v_session_id uuid;
  v_issue public.tree_issues%rowtype;
  v_link public.task_tree_issues%rowtype;
  v_link_count integer := 0;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select
    t.farm_id,
    t.status,
    t.task_type,
    t.related_tree_issue_id
  into
    v_farm_id,
    v_old_status,
    v_task_type,
    v_issue_id
  from public.tasks t
  where t.id = p_task_id
  for update;

  if not found then
    raise exception 'Task not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can review tasks'
      using errcode = '42501';
  end if;

  if p_op_id is not null then
    select er.id, er.task_id, er.reviewer_profile_id
    into v_review_id, v_existing_task_id, v_existing_actor_id
    from public.engineer_reviews er
    where er.client_operation_id = p_op_id;

    if found then
      if v_existing_task_id is distinct from p_task_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different task review operation'
          using errcode = '23514';
      end if;
      return v_review_id;
    end if;
  end if;

  if v_old_status not in ('completed', 'needs_engineer_review') then
    raise exception 'Only completed or review-needed tasks can be reviewed'
      using errcode = '23514';
  end if;

  if p_photo_storage_path is not null
    and not private.is_valid_task_photo_path(p_task_id, p_photo_storage_path) then
    raise exception 'Photo path must follow {auth_user_uuid}/{farm_id}/{task_id}/filename'
      using errcode = '23514';
  end if;

  v_new_status := case p_decision
    when 'approved' then 'approved'::public.task_status
    when 'returned_for_correction' then 'returned'::public.task_status
    else 'needs_engineer_review'::public.task_status
  end;

  begin
    insert into public.engineer_reviews (
      task_id,
      tree_issue_id,
      reviewer_profile_id,
      decision,
      notes,
      client_operation_id
    ) values (
      p_task_id,
      v_issue_id,
      v_actor_id,
      p_decision,
      p_notes,
      p_op_id
    ) returning id into v_review_id;
  exception
    when unique_violation then
      if p_op_id is null then raise; end if;

      select er.id, er.task_id, er.reviewer_profile_id
      into v_review_id, v_existing_task_id, v_existing_actor_id
      from public.engineer_reviews er
      where er.client_operation_id = p_op_id;

      if not found
        or v_existing_task_id is distinct from p_task_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different task review operation'
          using errcode = '23514';
      end if;
      return v_review_id;
  end;

  update public.tasks
  set
    status = v_new_status,
    approved_by_profile_id = case
      when p_decision = 'approved' then v_actor_id else null
    end,
    approved_at = case
      when p_decision = 'approved' then now() else null
    end
  where id = p_task_id;

  if p_decision = 'returned_for_correction' then
    v_restored := private.reverse_inventory_for_task(
      p_task_id, v_actor_id, 'Returned for correction'
    );
  end if;

  if v_task_type = 'engineer_review' and v_issue_id is not null then
    select * into v_issue
    from public.tree_issues
    where id = v_issue_id
    for update;

    if found and v_issue.status in ('open', 'in_review') then
      update public.tree_issues
      set
        status = case
          when p_decision = 'approved' then 'open'::public.tree_issue_status
          else 'in_review'::public.tree_issue_status
        end,
        reviewed_by_profile_id = v_actor_id,
        reviewed_at = now(),
        resolved_by_profile_id = null,
        resolved_at = null
      where id = v_issue.id;

      insert into public.tree_issue_events (
        farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
        previous_status, new_status, task_id, notes
      ) values (
        v_issue.farm_id,
        v_issue.id,
        v_issue.tree_id,
        v_actor_id,
        case
          when p_decision = 'approved'
            then 'confirmed'::public.tree_issue_event_type
          else 'review_returned'::public.tree_issue_event_type
        end,
        v_issue.status,
        case
          when p_decision = 'approved' then 'open'::public.tree_issue_status
          else 'in_review'::public.tree_issue_status
        end,
        p_task_id,
        p_notes
      );
    end if;

  elsif v_task_type = 'tree_inspection' then
    select ins.id into v_session_id
    from public.inspection_sessions ins
    where ins.task_id = p_task_id
    for update;

    if found then
      for v_issue in
        select ti.*
        from public.tree_issues ti
        where ti.id in (
          select distinct tie.tree_issue_id
          from public.tree_issue_events tie
          where tie.inspection_session_id = v_session_id
            and tie.event_type in ('detected', 'confirmed')
        )
          and ti.status in ('open', 'in_review')
        order by ti.id
        for update
      loop
        if p_decision = 'approved' and v_issue.status = 'in_review' then
          update public.tree_issues
          set
            status = 'open',
            reviewed_by_profile_id = v_actor_id,
            reviewed_at = now(),
            resolved_by_profile_id = null,
            resolved_at = null
          where id = v_issue.id;
        end if;

        insert into public.tree_issue_events (
          farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
          previous_status, new_status, task_id, inspection_session_id, notes
        ) values (
          v_issue.farm_id,
          v_issue.id,
          v_issue.tree_id,
          v_actor_id,
          case
            when p_decision = 'approved'
              then 'confirmed'::public.tree_issue_event_type
            else 'review_returned'::public.tree_issue_event_type
          end,
          v_issue.status,
          case
            when p_decision = 'approved'
              then 'open'::public.tree_issue_status
            else v_issue.status
          end,
          p_task_id,
          v_session_id,
          p_notes
        );
      end loop;

      if p_decision <> 'approved' then
        update public.inspection_sessions
        set status = 'paused', paused_at = now(), revision = revision + 1
        where id = v_session_id;
      end if;
    end if;

  else
    for v_link in
      select *
      from public.task_tree_issues tti
      where tti.task_id = p_task_id
        and tti.work_state = 'resolution_submitted'
      order by tti.tree_issue_id
      for update
    loop
      v_link_count := v_link_count + 1;

      select * into v_issue
      from public.tree_issues
      where id = v_link.tree_issue_id
      for update;

      if p_decision = 'approved' then
        update public.tree_issues
        set
          status = 'resolved',
          reviewed_by_profile_id = v_actor_id,
          reviewed_at = now(),
          resolved_by_profile_id = v_actor_id,
          resolved_at = now(),
          resolution_notes = coalesce(p_notes, v_link.resolution_notes)
        where id = v_issue.id
          and status in ('open', 'in_review');

        update public.task_tree_issues
        set work_state = 'resolved'
        where id = v_link.id;

        update public.tree_issue_claims
        set
          is_active = false,
          released_at = now(),
          release_note = 'Resolution approved'
        where task_id = p_task_id
          and tree_issue_id = v_issue.id
          and is_active = true;
      else
        update public.tree_issues
        set
          status = 'open',
          reviewed_by_profile_id = v_actor_id,
          reviewed_at = now(),
          resolved_by_profile_id = null,
          resolved_at = null
        where id = v_issue.id
          and status in ('open', 'in_review');

        update public.task_tree_issues
        set work_state = 'returned'
        where id = v_link.id;
      end if;

      insert into public.tree_issue_events (
        farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
        previous_status, new_status, task_id, notes
      ) values (
        v_issue.farm_id,
        v_issue.id,
        v_issue.tree_id,
        v_actor_id,
        case
          when p_decision = 'approved'
            then 'resolved'::public.tree_issue_event_type
          else 'review_returned'::public.tree_issue_event_type
        end,
        v_issue.status,
        case
          when p_decision = 'approved'
            then 'resolved'::public.tree_issue_status
          else 'open'::public.tree_issue_status
        end,
        p_task_id,
        p_notes
      );
    end loop;

    -- Compatibility fallback for a legacy single-issue resolution task that
    -- predates task_tree_issues. New detection-review tasks are handled above.
    if v_link_count = 0 and v_issue_id is not null then
      select * into v_issue
      from public.tree_issues
      where id = v_issue_id
      for update;

      if found then
        update public.tree_issues
        set
          status = case
            when p_decision = 'approved'
              then 'resolved'::public.tree_issue_status
            else 'open'::public.tree_issue_status
          end,
          reviewed_by_profile_id = v_actor_id,
          reviewed_at = now(),
          resolved_by_profile_id = case
            when p_decision = 'approved' then v_actor_id else null
          end,
          resolved_at = case
            when p_decision = 'approved' then now() else null
          end,
          resolution_notes = case
            when p_decision = 'approved' then p_notes else resolution_notes
          end
        where id = v_issue.id;
      end if;
    end if;
  end if;

  if p_photo_storage_path is not null then
    insert into public.task_photos (
      task_id,
      engineer_review_id,
      storage_path,
      photo_type,
      uploaded_by_profile_id
    ) values (
      p_task_id,
      v_review_id,
      p_photo_storage_path,
      'review',
      v_actor_id
    );
  end if;

  insert into public.task_activity_log (
    task_id,
    actor_profile_id,
    action,
    old_status,
    new_status,
    note,
    metadata
  ) values (
    p_task_id,
    v_actor_id,
    case
      when p_decision = 'approved'
        then 'reviewed_approved'::public.task_activity_action
      else 'reviewed_returned'::public.task_activity_action
    end,
    v_old_status,
    v_new_status,
    p_notes,
    jsonb_build_object(
      'engineer_review_id', v_review_id,
      'decision', p_decision::text,
      'reviewed_tree_issue_count', v_link_count
    ) || case
      when v_restored > 0
        then jsonb_build_object('inventory_restored', v_restored)
      else '{}'::jsonb
    end
  );

  return v_review_id;
end;
$$;

revoke all on function public.review_task(
  uuid, public.engineer_review_decision, text, text, uuid
) from public, anon, authenticated, service_role;

grant execute on function public.review_task(
  uuid, public.engineer_review_decision, text, text, uuid
) to authenticated, service_role;

-- ------------------------------------------------------------
-- Section inspection lifecycle.
-- Route JSON rows use:
-- {tree_id, sequence_index, corridor_index, station_index, side}.
-- ------------------------------------------------------------

create function public.create_section_inspection(
  p_section_id uuid,
  p_inspector_profile_id uuid,
  p_title text,
  p_route jsonb,
  p_scheduled_for date default null,
  p_priority public.task_priority default 'medium',
  p_requires_engineer_review boolean default true,
  p_requires_issue_photo boolean default false,
  p_route_version smallint default 1,
  p_op_id uuid default null
)
returns table (
  inspection_session_id uuid,
  task_id uuid
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
  v_session_id uuid;
  v_task_id uuid;
  v_existing_section_id uuid;
  v_existing_actor_id uuid;
  v_tree_count integer;
  v_route_count integer;
  v_route_tree_count integer;
  v_route_sequence_count integer;
  v_route_station_side_count integer;
  v_station_count integer;
  v_starting_tree_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select fs.farm_id
  into v_farm_id
  from public.farm_sections fs
  where fs.id = p_section_id
    and fs.is_active = true;

  if not found then
    raise exception 'Section not found or inactive'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can create inspections'
      using errcode = '42501';
  end if;

  perform private.assert_assignable_profiles(
    v_farm_id, array[p_inspector_profile_id]::uuid[]
  );

  if nullif(trim(p_title), '') is null then
    raise exception 'Inspection title is required'
      using errcode = '23514';
  end if;

  if p_route_version is null or p_route_version < 1 then
    raise exception 'Route version must be positive'
      using errcode = '23514';
  end if;

  if p_route is null
    or jsonb_typeof(p_route) <> 'array'
    or jsonb_array_length(p_route) = 0 then
    raise exception 'Inspection route must be a non-empty array'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    select ins.id, ins.task_id, ins.section_id, ins.created_by_profile_id
    into v_session_id, v_task_id, v_existing_section_id, v_existing_actor_id
    from public.inspection_sessions ins
    where ins.client_operation_id = p_op_id;

    if found then
      if v_existing_section_id is distinct from p_section_id
        or v_existing_actor_id is distinct from v_actor_id then
        raise exception 'Operation ID is already associated with a different inspection'
          using errcode = '23514';
      end if;
      return query select v_session_id, v_task_id;
      return;
    end if;
  end if;

  select count(*)
  into v_tree_count
  from public.trees t
  where t.section_id = p_section_id
    and t.farm_id = v_farm_id
    and t.is_active = true;

  select
    count(*),
    count(distinct route.tree_id),
    count(distinct route.sequence_index),
    count(distinct (route.station_index, route.side)),
    count(distinct route.station_index)
  into
    v_route_count,
    v_route_tree_count,
    v_route_sequence_count,
    v_route_station_side_count,
    v_station_count
  from jsonb_to_recordset(p_route) as route(
    tree_id uuid,
    sequence_index integer,
    corridor_index integer,
    station_index integer,
    side text
  );

  if v_tree_count = 0 then
    raise exception 'The section has no active trees to inspect'
      using errcode = '23514';
  end if;

  if v_route_count <> v_tree_count
    or v_route_tree_count <> v_tree_count
    or v_route_sequence_count <> v_tree_count
    or v_route_station_side_count <> v_tree_count then
    raise exception 'Route must include every active section tree exactly once'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_route) as route(
      tree_id uuid,
      sequence_index integer,
      corridor_index integer,
      station_index integer,
      side text
    )
    where route.tree_id is null
      or route.sequence_index is null or route.sequence_index < 1
      or route.corridor_index is null or route.corridor_index < 1
      or route.station_index is null or route.station_index < 1
      or route.side is null or route.side not in ('left', 'right', 'single')
  ) then
    raise exception 'Route rows contain invalid sequence, corridor, station, or side data'
      using errcode = '23514';
  end if;

  if (
    select count(*)
    from public.trees t
    where t.id in (
      select route.tree_id
      from jsonb_to_recordset(p_route) as route(tree_id uuid)
    )
      and t.farm_id = v_farm_id
      and t.section_id = p_section_id
      and t.is_active = true
  ) <> v_tree_count then
    raise exception 'Route contains a tree outside the selected section'
      using errcode = '23514';
  end if;

  select t.id
  into v_starting_tree_id
  from public.trees t
  join jsonb_to_recordset(p_route) as route(
    tree_id uuid, sequence_index integer
  ) on route.tree_id = t.id
  where route.sequence_index = 1
    and t.section_id = p_section_id
    and t.tree_code ~ '-001$';

  if not found then
    raise exception 'Route sequence 1 must be the section tree code ending in 001'
      using errcode = '23514';
  end if;

  insert into public.tasks (
    farm_id, section_id, task_type, title, priority, status, scheduled_for,
    instructions, requires_engineer_review, created_by_profile_id,
    client_operation_id
  ) values (
    v_farm_id,
    p_section_id,
    'tree_inspection',
    trim(p_title),
    p_priority,
    'assigned',
    p_scheduled_for,
    jsonb_build_object(
      'inspection_route_version', p_route_version,
      'inspection_requires_issue_photo', p_requires_issue_photo
    ),
    p_requires_engineer_review,
    v_actor_id,
    p_op_id
  ) returning id into v_task_id;

  insert into public.task_assignments (
    task_id, assignee_profile_id, assigned_by_profile_id
  ) values (
    v_task_id, p_inspector_profile_id, v_actor_id
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'created', 'assigned',
    jsonb_build_object(
      'section_id', p_section_id,
      'inspection_tree_count', v_tree_count,
      'inspection_station_count', v_station_count,
      'route_version', p_route_version
    )
  );

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, new_status, metadata
  ) values (
    v_task_id, v_actor_id, 'assigned', 'assigned',
    jsonb_build_object(
      'assignee_profile_ids', jsonb_build_array(p_inspector_profile_id)
    )
  );

  insert into public.inspection_sessions (
    farm_id, section_id, task_id, inspector_profile_id,
    created_by_profile_id, starting_tree_id, route_version,
    total_stations, total_trees, requires_issue_photo,
    client_operation_id
  ) values (
    v_farm_id, p_section_id, v_task_id, p_inspector_profile_id,
    v_actor_id, v_starting_tree_id, p_route_version,
    v_station_count, v_tree_count, p_requires_issue_photo,
    p_op_id
  ) returning id into v_session_id;

  insert into public.inspection_session_items (
    session_id, tree_id, sequence_index, corridor_index, station_index,
    side, tree_code, row_number, tree_number, latitude, longitude
  )
  select
    v_session_id,
    t.id,
    route.sequence_index,
    route.corridor_index,
    route.station_index,
    route.side::public.inspection_item_side,
    t.tree_code,
    t.row_number,
    t.tree_number,
    t.latitude,
    t.longitude
  from jsonb_to_recordset(p_route) as route(
    tree_id uuid,
    sequence_index integer,
    corridor_index integer,
    station_index integer,
    side text
  )
  join public.trees t on t.id = route.tree_id
  order by route.sequence_index;

  return query select v_session_id, v_task_id;
end;
$$;

create function public.set_inspection_session_status(
  p_session_id uuid,
  p_status public.inspection_session_status,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_session public.inspection_sessions%rowtype;
  v_task_status public.task_status;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select * into v_session
  from public.inspection_sessions
  where id = p_session_id
  for update;

  if not found then
    raise exception 'Inspection session not found'
      using errcode = 'P0002';
  end if;

  if p_status = 'cancelled' then
    if not private.is_operational_manager(v_session.farm_id) then
      raise exception 'Only a manager can cancel an inspection'
        using errcode = '42501';
    end if;
  elsif v_session.inspector_profile_id <> v_actor_id then
    raise exception 'Only the assigned inspector can change inspection progress'
      using errcode = '42501';
  end if;

  if not (
    (v_session.status = 'not_started' and p_status = 'in_progress')
    or (v_session.status = 'in_progress' and p_status = 'paused')
    or (v_session.status = 'paused' and p_status = 'in_progress')
    or (v_session.status in ('not_started', 'in_progress', 'paused')
        and p_status = 'cancelled')
  ) then
    raise exception 'Invalid inspection session status transition'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  update public.inspection_sessions
  set
    status = p_status,
    started_at = case
      when p_status = 'in_progress' then coalesce(started_at, now())
      else started_at
    end,
    paused_at = case when p_status = 'paused' then now() else null end,
    revision = revision + 1
  where id = p_session_id;

  if p_status = 'in_progress' then
    select status into v_task_status
    from public.tasks where id = v_session.task_id for update;

    if v_task_status in ('assigned', 'returned') then
      update public.tasks set status = 'in_progress'
      where id = v_session.task_id;

      insert into public.task_activity_log (
        task_id, actor_profile_id, action, old_status, new_status
      ) values (
        v_session.task_id, v_actor_id, 'started', v_task_status, 'in_progress'
      );
    end if;
  elsif p_status = 'cancelled' then
    select status into v_task_status
    from public.tasks where id = v_session.task_id for update;

    update public.tasks
    set
      status = 'cancelled',
      cancelled_by_profile_id = v_actor_id,
      cancelled_at = now(),
      cancellation_reason = 'Inspection cancelled'
    where id = v_session.task_id;

    insert into public.task_activity_log (
      task_id, actor_profile_id, action, old_status, new_status, note
    ) values (
      v_session.task_id, v_actor_id, 'cancelled', v_task_status, 'cancelled',
      'Inspection cancelled'
    );
  end if;
end;
$$;

-- Saves every tree on one walking station in one database transaction.
-- Result JSON rows use:
-- {
--   tree_id, no_new_issue_found, notes, client_observed_at,
--   selected_issues: [
--     {issue_type, severity, severity_changed, notes, photo_storage_path}
--   ]
-- }
create function public.save_inspection_station(
  p_session_id uuid,
  p_station_index integer,
  p_results jsonb,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_session public.inspection_sessions%rowtype;
  v_task_requires_review boolean;
  v_result jsonb;
  v_selected jsonb;
  v_selected_issue jsonb;
  v_selected_types public.tree_issue_type[];
  v_tree_id uuid;
  v_item public.inspection_session_items%rowtype;
  v_issue public.tree_issues%rowtype;
  v_issue_type public.tree_issue_type;
  v_severity public.issue_severity;
  v_changed boolean;
  v_notes text;
  v_photo_path text;
  v_no_new_issue boolean;
  v_client_observed_at timestamptz;
  v_created boolean;
  v_activity_id uuid;
  v_station_tree_count integer;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if p_station_index is null or p_station_index < 1 then
    raise exception 'Station index must be positive'
      using errcode = '23514';
  end if;

  if p_results is null or jsonb_typeof(p_results) <> 'array' then
    raise exception 'Station results must be an array'
      using errcode = '23514';
  end if;

  select ins.*
  into v_session
  from public.inspection_sessions ins
  where ins.id = p_session_id
  for update;

  if not found then
    raise exception 'Inspection session not found'
      using errcode = 'P0002';
  end if;

  select t.requires_engineer_review
  into v_task_requires_review
  from public.tasks t
  where t.id = v_session.task_id
  for update;

  if v_session.inspector_profile_id <> v_actor_id then
    raise exception 'Only the assigned inspector can save observations'
      using errcode = '42501';
  end if;

  if v_session.status <> 'in_progress' then
    raise exception 'Inspection must be in progress before saving observations'
      using errcode = '23514';
  end if;

  select count(*) into v_station_tree_count
  from public.inspection_session_items isi
  where isi.session_id = p_session_id
    and isi.station_index = p_station_index;

  if v_station_tree_count = 0
    or jsonb_array_length(p_results) <> v_station_tree_count then
    raise exception 'Results must include every tree on the station exactly once'
      using errcode = '23514';
  end if;

  if (
    select count(distinct (result ->> 'tree_id'))
    from jsonb_array_elements(p_results) result
  ) <> v_station_tree_count then
    raise exception 'Station results contain duplicate tree IDs'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(p_results) result
    where not exists (
      select 1
      from public.inspection_session_items isi
      where isi.session_id = p_session_id
        and isi.station_index = p_station_index
        and isi.tree_id = (result ->> 'tree_id')::uuid
    )
  ) then
    raise exception 'Station results contain a tree outside this station'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  for v_result in select * from jsonb_array_elements(p_results) loop
    v_tree_id := (v_result ->> 'tree_id')::uuid;
    v_no_new_issue := coalesce(
      (v_result ->> 'no_new_issue_found')::boolean, false
    );
    v_notes := nullif(trim(v_result ->> 'notes'), '');
    v_client_observed_at := nullif(
      v_result ->> 'client_observed_at', ''
    )::timestamptz;
    v_selected := coalesce(v_result -> 'selected_issues', '[]'::jsonb);

    if jsonb_typeof(v_selected) <> 'array' then
      raise exception 'selected_issues must be an array'
        using errcode = '23514';
    end if;

    select * into v_item
    from public.inspection_session_items isi
    where isi.session_id = p_session_id
      and isi.station_index = p_station_index
      and isi.tree_id = v_tree_id
    for update;

    select coalesce(
      array_agg((selected ->> 'issue_type')::public.tree_issue_type),
      '{}'::public.tree_issue_type[]
    )
    into v_selected_types
    from jsonb_array_elements(v_selected) selected;

    if cardinality(v_selected_types) <> (
      select count(distinct selected ->> 'issue_type')
      from jsonb_array_elements(v_selected) selected
    ) then
      raise exception 'An issue type can be selected only once per tree'
        using errcode = '23514';
    end if;

    if cardinality(v_selected_types) = 0 and not v_no_new_issue then
      raise exception 'An empty issue selection must record no new issue found'
        using errcode = '23514';
    end if;

    -- Existing active issues omitted from the selection are observations only;
    -- they remain active and keep their severity.
    for v_issue in
      select *
      from public.tree_issues ti
      where ti.farm_id = v_session.farm_id
        and ti.tree_id = v_tree_id
        and ti.status in ('open', 'in_review')
        and not (ti.issue_type = any (v_selected_types))
      order by ti.id
      for update
    loop
      insert into public.inspection_issue_observations (
        session_id, item_id, tree_issue_id, issue_type, outcome,
        observed_severity, severity_changed, notes,
        observed_by_profile_id, observed_at
      ) values (
        p_session_id, v_item.id, v_issue.id, v_issue.issue_type,
        'not_observed', null, false, v_notes, v_actor_id, now()
      )
      on conflict (item_id, issue_type) do update
      set
        tree_issue_id = excluded.tree_issue_id,
        outcome = excluded.outcome,
        observed_severity = null,
        severity_changed = false,
        notes = excluded.notes,
        photo_storage_path = null,
        observed_by_profile_id = excluded.observed_by_profile_id,
        observed_at = excluded.observed_at;

      insert into public.tree_issue_events (
        farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
        previous_status, new_status, task_id, inspection_session_id,
        inspection_item_id, notes, client_observed_at
      ) values (
        v_session.farm_id, v_issue.id, v_tree_id, v_actor_id,
        'not_observed', v_issue.status, v_issue.status, v_session.task_id,
        p_session_id, v_item.id, v_notes, v_client_observed_at
      );
    end loop;

    for v_selected_issue in
      select * from jsonb_array_elements(v_selected)
    loop
      v_issue_type := (v_selected_issue ->> 'issue_type')::public.tree_issue_type;
      v_changed := coalesce(
        (v_selected_issue ->> 'severity_changed')::boolean, false
      );
      v_notes := nullif(trim(v_selected_issue ->> 'notes'), '');
      v_photo_path := nullif(
        trim(v_selected_issue ->> 'photo_storage_path'), ''
      );
      v_created := false;

      if nullif(v_selected_issue ->> 'severity', '') is null then
        v_severity := null;
      else
        v_severity :=
          (v_selected_issue ->> 'severity')::public.issue_severity;
      end if;

      if v_session.requires_issue_photo and v_photo_path is null then
        raise exception 'This inspection requires a photo for every selected issue'
          using errcode = '23514';
      end if;

      if v_photo_path is not null
        and not private.is_valid_task_photo_path(v_session.task_id, v_photo_path) then
        raise exception 'Photo path must follow {auth_user_uuid}/{farm_id}/{task_id}/filename'
          using errcode = '23514';
      end if;

      select * into v_issue
      from public.tree_issues ti
      where ti.farm_id = v_session.farm_id
        and ti.tree_id = v_tree_id
        and ti.issue_type = v_issue_type
        and ti.status in ('open', 'in_review')
      for update;

      if not found then
        if v_severity is null then
          raise exception 'Severity is required for every newly detected issue'
            using errcode = '23514';
        end if;

        insert into public.tree_issues (
          farm_id, tree_id, issue_type, severity, status, description,
          reported_by_profile_id, linked_task_id
        ) values (
          v_session.farm_id,
          v_tree_id,
          v_issue_type,
          v_severity,
          case
            when v_task_requires_review then 'in_review'::public.tree_issue_status
            else 'open'::public.tree_issue_status
          end,
          v_notes,
          v_actor_id,
          v_session.task_id
        )
        on conflict (farm_id, tree_id, issue_type)
          where status in ('open', 'in_review')
        do nothing
        returning * into v_issue;

        if found then
          v_created := true;
        else
          select * into v_issue
          from public.tree_issues ti
          where ti.farm_id = v_session.farm_id
            and ti.tree_id = v_tree_id
            and ti.issue_type = v_issue_type
            and ti.status in ('open', 'in_review')
          for update;
        end if;
      end if;

      if not v_created then
        v_severity := coalesce(v_severity, v_issue.severity);
      end if;

      if v_changed and v_severity is null then
        raise exception 'An explicit severity change requires a severity'
          using errcode = '23514';
      end if;

      insert into public.inspection_issue_observations (
        session_id, item_id, tree_issue_id, issue_type, outcome,
        observed_severity, severity_changed, notes, photo_storage_path,
        observed_by_profile_id, observed_at
      ) values (
        p_session_id,
        v_item.id,
        v_issue.id,
        v_issue_type,
        case
          when v_created then 'detected'::public.inspection_observation_outcome
          else 'confirmed'::public.inspection_observation_outcome
        end,
        v_severity,
        v_changed,
        v_notes,
        v_photo_path,
        v_actor_id,
        now()
      )
      on conflict (item_id, issue_type) do update
      set
        tree_issue_id = excluded.tree_issue_id,
        outcome = excluded.outcome,
        observed_severity = excluded.observed_severity,
        severity_changed = excluded.severity_changed,
        notes = excluded.notes,
        photo_storage_path = excluded.photo_storage_path,
        observed_by_profile_id = excluded.observed_by_profile_id,
        observed_at = excluded.observed_at;

      insert into public.tree_issue_events (
        farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
        previous_status, new_status, observed_severity, task_id,
        inspection_session_id, inspection_item_id, notes, client_observed_at
      ) values (
        v_session.farm_id,
        v_issue.id,
        v_tree_id,
        v_actor_id,
        case
          when v_created then 'detected'::public.tree_issue_event_type
          else 'confirmed'::public.tree_issue_event_type
        end,
        case when v_created then null else v_issue.status end,
        v_issue.status,
        v_severity,
        v_session.task_id,
        p_session_id,
        v_item.id,
        v_notes,
        v_client_observed_at
      );

      if v_changed and v_severity is distinct from v_issue.severity then
        update public.tree_issues
        set severity = v_severity
        where id = v_issue.id;

        insert into public.tree_issue_events (
          farm_id, tree_issue_id, tree_id, actor_profile_id, event_type,
          previous_status, new_status, observed_severity, new_severity,
          task_id, inspection_session_id, inspection_item_id, notes,
          client_observed_at
        ) values (
          v_session.farm_id, v_issue.id, v_tree_id, v_actor_id,
          'severity_changed', v_issue.status, v_issue.status,
          v_issue.severity, v_severity, v_session.task_id, p_session_id,
          v_item.id, v_notes, v_client_observed_at
        );
      end if;

      if v_photo_path is not null then
        insert into public.task_activity_log (
          task_id, actor_profile_id, action, new_status, metadata
        )
        select
          v_session.task_id, v_actor_id, 'photo_added', t.status,
          jsonb_build_object(
            'photo_type', 'issue',
            'storage_path', v_photo_path,
            'tree_issue_id', v_issue.id,
            'inspection_item_id', v_item.id
          )
        from public.tasks t
        where t.id = v_session.task_id
        returning id into v_activity_id;

        insert into public.task_photos (
          task_id, task_activity_log_id, storage_path, photo_type,
          uploaded_by_profile_id
        ) values (
          v_session.task_id, v_activity_id, v_photo_path, 'issue', v_actor_id
        )
        on conflict do nothing;
      end if;
    end loop;

    update public.inspection_session_items
    set
      status = 'inspected',
      no_new_issue_found = v_no_new_issue,
      notes = nullif(trim(v_result ->> 'notes'), ''),
      observed_by_profile_id = v_actor_id,
      observed_at = now()
    where id = v_item.id;
  end loop;

  update public.inspection_sessions ins
  set
    inspected_trees = (
      select count(*)
      from public.inspection_session_items isi
      where isi.session_id = p_session_id
        and isi.status = 'inspected'
    ),
    revision = revision + 1
  where ins.id = p_session_id;
end;
$$;

create function public.submit_inspection_session(
  p_session_id uuid,
  p_note text default null,
  p_op_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_session public.inspection_sessions%rowtype;
  v_old_task_status public.task_status;
  v_requires_review boolean;
  v_new_task_status public.task_status;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select ins.*
  into v_session
  from public.inspection_sessions ins
  where ins.id = p_session_id
  for update;

  if not found then
    raise exception 'Inspection session not found'
      using errcode = 'P0002';
  end if;

  select t.status, t.requires_engineer_review
  into v_old_task_status, v_requires_review
  from public.tasks t
  where t.id = v_session.task_id
  for update;

  if v_session.inspector_profile_id <> v_actor_id then
    raise exception 'Only the assigned inspector can submit this inspection'
      using errcode = '42501';
  end if;

  if v_session.status not in ('in_progress', 'paused') then
    raise exception 'Only an active inspection can be submitted'
      using errcode = '23514';
  end if;

  if exists (
    select 1
    from public.inspection_session_items isi
    where isi.session_id = p_session_id
      and isi.status <> 'inspected'
  ) then
    raise exception 'Every tree must be inspected before submission'
      using errcode = '23514';
  end if;

  if p_op_id is not null then
    insert into private.applied_operations (op_id)
    values (p_op_id)
    on conflict (op_id) do nothing;
    if not found then return; end if;
  end if;

  v_new_task_status := case
    when v_requires_review
      then 'needs_engineer_review'::public.task_status
    else 'completed'::public.task_status
  end;

  update public.inspection_sessions
  set
    status = 'submitted',
    inspected_trees = total_trees,
    submitted_at = now(),
    paused_at = null,
    revision = revision + 1
  where id = p_session_id;

  update public.tasks
  set
    status = v_new_task_status,
    completed_by_profile_id = v_actor_id,
    completed_at = now()
  where id = v_session.task_id;

  insert into public.task_activity_log (
    task_id, actor_profile_id, action, old_status, new_status, note, metadata
  ) values (
    v_session.task_id,
    v_actor_id,
    case
      when v_requires_review then 'flagged_for_review'::public.task_activity_action
      else 'completed'::public.task_activity_action
    end,
    v_old_task_status,
    v_new_task_status,
    p_note,
    jsonb_build_object(
      'inspection_session_id', p_session_id,
      'inspected_trees', v_session.total_trees,
      'requires_engineer_review', v_requires_review
    )
  );
end;
$$;

do $$
declare
  v_signature text;
begin
  foreach v_signature in array array[
    'public.create_section_inspection(uuid, uuid, text, jsonb, date, public.task_priority, boolean, boolean, smallint, uuid)',
    'public.set_inspection_session_status(uuid, public.inspection_session_status, uuid)',
    'public.save_inspection_station(uuid, integer, jsonb, uuid)',
    'public.submit_inspection_session(uuid, text, uuid)'
  ] loop
    execute format(
      'revoke all on function %s from public, anon, authenticated, service_role',
      v_signature
    );
    execute format(
      'grant execute on function %s to authenticated, service_role',
      v_signature
    );
  end loop;
end;
$$;
