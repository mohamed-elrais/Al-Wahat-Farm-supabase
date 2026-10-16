-- Inventory item photos (R2_PHOTOS_PLAN.md in the app repo).
--
-- An item photo is uploaded by the manager into their own folder under the
-- farm: {auth_user_uuid}/{farm_id}/inventory/{file}. Farm members can view it
-- (private.can_view_inventory_image_path). The item functions now refuse any
-- other path, so an item cannot point at someone else's photo.
create or replace function private.is_valid_inventory_image_path(
  p_farm_id uuid,
  p_path text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select auth.uid() is not null
    and p_path ~ (
      '^' || auth.uid()::text || '/' || p_farm_id::text
      || '/inventory/[A-Za-z0-9._-]+$'
    )
    and p_path !~ '/\.\.?$';
$$;

revoke all on function private.is_valid_inventory_image_path(uuid, text)
  from public, anon;
grant execute on function private.is_valid_inventory_image_path(uuid, text)
  to authenticated;

CREATE OR REPLACE FUNCTION public.create_inventory_item(p_farm_id uuid, p_category_id uuid, p_name text, p_unit inventory_unit, p_description text DEFAULT NULL::text, p_minimum_stock numeric DEFAULT NULL::numeric, p_attributes jsonb DEFAULT '{}'::jsonb, p_initial_quantity numeric DEFAULT 0, p_image_path text DEFAULT NULL::text, p_op_id uuid DEFAULT NULL::uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_item_id uuid;
  v_existing record;
  v_quantity numeric(14, 3) := coalesce(p_initial_quantity, 0);
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  if not private.is_operational_manager(p_farm_id) then
    raise exception 'Only the owner or agricultural engineer can manage inventory'
      using errcode = '42501';
  end if;

  if p_image_path is not null
    and not private.is_valid_inventory_image_path(p_farm_id, p_image_path) then
    raise exception 'Item photo path must follow {auth_user_uuid}/{farm_id}/inventory/filename'
      using errcode = '23514';
  end if;

  if v_quantity < 0 then
    raise exception 'Initial quantity cannot be negative'
      using errcode = '23514';
  end if;

  -- Idempotent replay: same client operation returns the existing item.
  if p_op_id is not null then
    select id, farm_id, created_by_profile_id
      into v_existing
    from public.inventory_items
    where client_operation_id = p_op_id;

    if found then
      if v_existing.farm_id <> p_farm_id
        or v_existing.created_by_profile_id <> v_actor_id then
        raise exception 'Operation id was already used in another context'
          using errcode = '42501';
      end if;
      return v_existing.id;
    end if;
  end if;

  insert into public.inventory_items (
    farm_id, category_id, name, description, unit, quantity, minimum_stock,
    attributes, image_bucket_id, image_path,
    created_by_profile_id, client_operation_id
  )
  values (
    p_farm_id, p_category_id, trim(p_name), p_description, p_unit,
    v_quantity, p_minimum_stock,
    coalesce(p_attributes, '{}'::jsonb),
    case when p_image_path is null then null else 'farm-evidence' end,
    p_image_path,
    v_actor_id, p_op_id
  )
  returning id into v_item_id;

  if v_quantity > 0 then
    insert into public.inventory_transactions (
      farm_id, inventory_item_id, transaction_type,
      quantity_delta, resulting_quantity, actor_profile_id, note
    )
    values (
      p_farm_id, v_item_id, 'addition',
      v_quantity, v_quantity, v_actor_id, 'Initial stock'
    );
  end if;

  return v_item_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.update_inventory_item(p_item_id uuid, p_name text DEFAULT NULL::text, p_category_id uuid DEFAULT NULL::uuid, p_description text DEFAULT NULL::text, p_clear_description boolean DEFAULT false, p_minimum_stock numeric DEFAULT NULL::numeric, p_clear_minimum_stock boolean DEFAULT false, p_attributes jsonb DEFAULT NULL::jsonb, p_image_path text DEFAULT NULL::text, p_clear_image boolean DEFAULT false, p_is_active boolean DEFAULT NULL::boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_actor_id uuid := auth.uid();
  v_farm_id uuid;
begin
  if v_actor_id is null then
    raise exception 'Authentication is required'
      using errcode = '42501';
  end if;

  select farm_id into v_farm_id
  from public.inventory_items
  where id = p_item_id;

  if v_farm_id is null then
    raise exception 'Inventory item not found'
      using errcode = 'P0002';
  end if;

  if not private.is_operational_manager(v_farm_id) then
    raise exception 'Only the owner or agricultural engineer can manage inventory'
      using errcode = '42501';
  end if;

  if p_image_path is not null
    and not private.is_valid_inventory_image_path(v_farm_id, p_image_path) then
    raise exception 'Item photo path must follow {auth_user_uuid}/{farm_id}/inventory/filename'
      using errcode = '23514';
  end if;

  update public.inventory_items
  set
    name = coalesce(nullif(trim(coalesce(p_name, '')), ''), name),
    category_id = coalesce(p_category_id, category_id),
    description = case
      when p_clear_description then null
      else coalesce(p_description, description)
    end,
    minimum_stock = case
      when p_clear_minimum_stock then null
      else coalesce(p_minimum_stock, minimum_stock)
    end,
    attributes = coalesce(p_attributes, attributes),
    image_bucket_id = case
      when p_clear_image then null
      when p_image_path is not null then 'farm-evidence'
      else image_bucket_id
    end,
    image_path = case
      when p_clear_image then null
      else coalesce(p_image_path, image_path)
    end,
    is_active = coalesce(p_is_active, is_active)
  where id = p_item_id;
end;
$function$;
