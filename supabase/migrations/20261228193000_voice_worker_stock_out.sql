-- Voice assistant: workers take stock out with the green button, 2026-12-28.
--
-- The owner decided (Dec 28) that workers may take stock out of the farm
-- store by voice, but only with the voice assistant's green button. In the
-- app, record_inventory_transaction stays for the owner and the agricultural
-- engineer. This RPC is the voice assistant's way to take stock out, for any
-- working member (owner, agricultural engineer, worker; not the observer
-- owner or the accountant), and it only runs a voice offer that the caller
-- is confirming right now:
--
-- * the offer is the caller's own, in status 'confirming' (claimed by
--   voice_claim_action, so the green button was pressed and it hasn't
--   expired), for record_inventory with a negative quantity;
-- * the item, quantity and op_id come from the offer, never from the caller;
-- * a repeated call returns the first transaction (the offer's op_id);
-- * stock never goes below zero.
--
-- Adding stock stays with the owner and the engineer (record_inventory).

create or replace function public.voice_record_stock_out(p_action_id uuid)
returns uuid
language plpgsql
security definer
set search_path to ''
as $$
declare
  v_user uuid := private.voice_require_app_user();
  v_action public.voice_pending_actions%rowtype;
  v_item record;
  v_quantity numeric;
  v_existing record;
  v_new_quantity numeric(14, 3);
  v_transaction_id uuid;
begin
  select * into v_action
  from public.voice_pending_actions a
  where a.id = p_action_id and a.user_id = v_user;
  if not found then
    raise exception 'Voice change not found' using errcode = 'P0002';
  end if;
  if v_action.status <> 'confirming' then
    raise exception 'This voice change is not being confirmed'
      using errcode = '42501';
  end if;
  if v_action.tool <> 'record_inventory' then
    raise exception 'This voice change is not a stock change'
      using errcode = '22023';
  end if;

  begin
    v_quantity := (v_action.args ->> 'quantity')::numeric;
  exception when others then
    v_quantity := null;
  end;
  if v_quantity is null or v_quantity >= 0 then
    raise exception 'Only taking stock out works this way'
      using errcode = '22023';
  end if;

  -- Idempotent replay: the offer's op_id.
  select id, actor_profile_id into v_existing
  from public.inventory_transactions
  where client_operation_id = v_action.op_id;
  if found then
    if v_existing.actor_profile_id <> v_user then
      raise exception 'Operation id was already used in another context'
        using errcode = '42501';
    end if;
    return v_existing.id;
  end if;

  select * into v_item
  from public.inventory_items
  where id = (v_action.args ->> 'itemId')::uuid
  for update;
  if not found then
    raise exception 'Inventory item not found' using errcode = 'P0002';
  end if;
  if v_item.farm_id <> v_action.farm_id then
    raise exception 'Inventory item not found' using errcode = 'P0002';
  end if;
  if not private.has_farm_role(
    v_item.farm_id,
    array['owner', 'agricultural_engineer', 'worker']::public.farm_role[]
  ) then
    raise exception 'Your role cannot take stock out' using errcode = '42501';
  end if;

  v_new_quantity := v_item.quantity + v_quantity;
  if v_new_quantity < 0 then
    raise exception 'Adjustment would make stock negative (available %)',
      v_item.quantity
      using errcode = '23514';
  end if;

  insert into public.inventory_transactions (
    farm_id, inventory_item_id, transaction_type,
    quantity_delta, resulting_quantity,
    actor_profile_id, note, metadata, client_operation_id
  )
  values (
    v_item.farm_id, v_item.id, 'adjustment',
    v_quantity, v_new_quantity,
    v_user, left(coalesce(v_action.args ->> 'note', 'صرف بالمساعد الصوتي'), 1000),
    jsonb_build_object('source', 'voice', 'voice_action_id', v_action.id),
    v_action.op_id
  )
  returning id into v_transaction_id;

  update public.inventory_items
  set quantity = v_new_quantity
  where id = v_item.id;

  return v_transaction_id;
end;
$$;

comment on function public.voice_record_stock_out(uuid) is
  'Voice assistant: takes stock out for the voice offer the caller is confirming '
  '(green button). Owners, agricultural engineers and workers.';

revoke all on function public.voice_record_stock_out(uuid) from public, anon;
grant execute on function public.voice_record_stock_out(uuid) to authenticated;
