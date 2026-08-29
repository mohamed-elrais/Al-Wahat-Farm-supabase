-- ============================================================
-- Al-Wahat Farm
-- Independent planting-pit planning and field lifecycle
-- ============================================================

create type public.planting_pit_status as enum (
  'planned',
  'marked',
  'dug',
  'prepared',
  'completed',
  'cancelled'
);

create table public.planting_pits (
  id uuid primary key default gen_random_uuid(),

  farm_id uuid not null
    references public.farms(id)
    on delete cascade,

  section_id uuid not null
    references public.farm_sections(id)
    on delete restrict,

  irrigation_zone_id uuid
    references public.irrigation_zones(id)
    on delete restrict,

  pit_code text not null,
  row_number integer,
  pit_number integer,

  latitude numeric(9, 6),
  longitude numeric(9, 6),
  planned_for date,

  status public.planting_pit_status not null default 'planned',
  marked_at timestamptz,
  dug_at timestamptz,
  prepared_at timestamptz,
  completed_at timestamptz,
  cancelled_at timestamptz,

  notes text,
  created_by_profile_id uuid not null default auth.uid()
    references public.profiles(id)
    on delete restrict,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint planting_pits_farm_code_key
    unique (farm_id, pit_code),

  constraint planting_pits_code_check
    check (pit_code = btrim(pit_code) and pit_code <> ''),

  constraint planting_pits_grid_position_check
    check (
      (row_number is null and pit_number is null)
      or (
        row_number is not null
        and pit_number is not null
        and row_number > 0
        and pit_number > 0
      )
    ),

  constraint planting_pits_coordinate_pair_check
    check (
      (latitude is null and longitude is null)
      or (latitude is not null and longitude is not null)
    ),

  constraint planting_pits_latitude_range_check
    check (latitude is null or latitude between -90 and 90),

  constraint planting_pits_longitude_range_check
    check (longitude is null or longitude between -180 and 180),

  constraint planting_pits_lifecycle_timestamps_check
    check (
      (
        status = 'planned'
        and marked_at is null
        and dug_at is null
        and prepared_at is null
        and completed_at is null
        and cancelled_at is null
      )
      or (
        status = 'marked'
        and marked_at is not null
        and dug_at is null
        and prepared_at is null
        and completed_at is null
        and cancelled_at is null
      )
      or (
        status = 'dug'
        and marked_at is not null
        and dug_at is not null
        and prepared_at is null
        and completed_at is null
        and cancelled_at is null
      )
      or (
        status = 'prepared'
        and marked_at is not null
        and dug_at is not null
        and prepared_at is not null
        and completed_at is null
        and cancelled_at is null
      )
      or (
        status = 'completed'
        and marked_at is not null
        and dug_at is not null
        and prepared_at is not null
        and completed_at is not null
        and cancelled_at is null
      )
      or (
        status = 'cancelled'
        and completed_at is null
        and cancelled_at is not null
      )
    ),

  constraint planting_pits_lifecycle_order_check
    check (
      (dug_at is null or (marked_at is not null and dug_at >= marked_at))
      and (
        prepared_at is null
        or (dug_at is not null and prepared_at >= dug_at)
      )
      and (
        completed_at is null
        or (prepared_at is not null and completed_at >= prepared_at)
      )
      and (
        cancelled_at is null
        or cancelled_at >= greatest(
          created_at,
          coalesce(marked_at, created_at),
          coalesce(dug_at, created_at),
          coalesce(prepared_at, created_at)
        )
      )
    )
);

create unique index planting_pits_section_grid_key
  on public.planting_pits (section_id, row_number, pit_number)
  where row_number is not null and pit_number is not null;

create index planting_pits_farm_id_idx
  on public.planting_pits (farm_id);

create index planting_pits_section_id_idx
  on public.planting_pits (section_id);

create index planting_pits_irrigation_zone_id_idx
  on public.planting_pits (irrigation_zone_id)
  where irrigation_zone_id is not null;

create index planting_pits_section_status_idx
  on public.planting_pits (section_id, status);

create index planting_pits_created_by_profile_id_idx
  on public.planting_pits (created_by_profile_id);

comment on table public.planting_pits is
  'Independent future planting positions and their field-preparation lifecycle. '
  'Rows do not reference trees and never contribute to active-tree counts.';

comment on column public.planting_pits.status is
  'Forward-only lifecycle: planned, marked, dug, prepared, completed; any '
  'non-terminal state may instead be cancelled.';

create or replace function private.validate_planting_pit_write()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  if not exists (
    select 1
    from public.farm_sections fs
    where fs.id = new.section_id
      and fs.farm_id = new.farm_id
  ) then
    raise exception 'The selected section does not belong to this farm'
      using errcode = '23514';
  end if;

  if new.irrigation_zone_id is not null
     and not exists (
       select 1
       from public.irrigation_zones iz
       where iz.id = new.irrigation_zone_id
         and iz.section_id = new.section_id
     ) then
    raise exception 'The selected irrigation zone does not belong to this section'
      using errcode = '23514';
  end if;

  if tg_op = 'INSERT' then
    if new.status <> 'planned' then
      raise exception 'A planting pit must start in planned status'
        using errcode = '23514';
    end if;
    return new;
  end if;

  if new.created_by_profile_id is distinct from old.created_by_profile_id then
    raise exception 'The planting pit creator cannot be changed'
      using errcode = '23514';
  end if;

  if new.status = old.status then
    if row(
      new.marked_at,
      new.dug_at,
      new.prepared_at,
      new.completed_at,
      new.cancelled_at
    ) is distinct from row(
      old.marked_at,
      old.dug_at,
      old.prepared_at,
      old.completed_at,
      old.cancelled_at
    ) then
      raise exception 'Planting pit lifecycle timestamps are managed automatically'
        using errcode = '23514';
    end if;
    return new;
  end if;

  if new.status = 'cancelled'
     and old.status in ('planned', 'marked', 'dug', 'prepared') then
    new.marked_at := old.marked_at;
    new.dug_at := old.dug_at;
    new.prepared_at := old.prepared_at;
    new.completed_at := null;
    new.cancelled_at := now();
    return new;
  end if;

  if old.status = 'planned' and new.status = 'marked' then
    new.marked_at := now();
  elsif old.status = 'marked' and new.status = 'dug' then
    new.marked_at := old.marked_at;
    new.dug_at := now();
  elsif old.status = 'dug' and new.status = 'prepared' then
    new.marked_at := old.marked_at;
    new.dug_at := old.dug_at;
    new.prepared_at := now();
  elsif old.status = 'prepared' and new.status = 'completed' then
    new.marked_at := old.marked_at;
    new.dug_at := old.dug_at;
    new.prepared_at := old.prepared_at;
    new.completed_at := now();
  else
    raise exception 'Invalid planting pit status transition: % -> %',
      old.status, new.status
      using errcode = '23514';
  end if;

  new.cancelled_at := null;
  return new;
end;
$$;

revoke all on function private.validate_planting_pit_write()
  from public, anon, authenticated;

create trigger planting_pits_validate_write
before insert or update on public.planting_pits
for each row
execute function private.validate_planting_pit_write();

create trigger planting_pits_set_updated_at
before update on public.planting_pits
for each row
execute function public.set_updated_at();

alter table public.planting_pits enable row level security;

revoke all on public.planting_pits from public, anon, authenticated;
grant select, insert, update, delete on public.planting_pits to authenticated;
grant all on public.planting_pits to service_role;

create policy "planting_pits_select_farm_members"
on public.planting_pits
for select
to authenticated
using (
  (select private.is_active_farm_member(farm_id))
);

create policy "planting_pits_insert_owner_or_engineer"
on public.planting_pits
for insert
to authenticated
with check (
  created_by_profile_id = (select auth.uid())
  and (select private.has_farm_role(
    farm_id,
    array['owner', 'agricultural_engineer']::public.farm_role[]
  ))
);

create policy "planting_pits_update_owner_or_engineer"
on public.planting_pits
for update
to authenticated
using (
  (select private.has_farm_role(
    farm_id,
    array['owner', 'agricultural_engineer']::public.farm_role[]
  ))
)
with check (
  (select private.has_farm_role(
    farm_id,
    array['owner', 'agricultural_engineer']::public.farm_role[]
  ))
);

create policy "planting_pits_delete_owners"
on public.planting_pits
for delete
to authenticated
using (
  (select private.has_farm_role(
    farm_id,
    array['owner']::public.farm_role[]
  ))
);
