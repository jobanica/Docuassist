-- =============================================================================
-- 0063_supplier_waits_for_confirmation.sql — the call gates the supplier too
--
-- 0062 put a confirmation call in front of Processing, but the supplier has
-- its own way in: supplier_start_processing lets the supplier account press
-- Start on an order at Details Received and file it itself. That press skips
-- the call entirely, and since every order passes through Details Received on
-- its way to the call, the gate 0062 added would have had a permanent hole
-- straight through it.
--
-- So the supplier's Start now asks the one question that matters: has anybody
-- spoken to this customer? confirmed_at is the answer, and the office stamps
-- it when it moves the order on from For Confirmation. Until then there is
-- nothing for the supplier to start, and the refusal says why rather than
-- quoting a status code at somebody who did not choose it.
--
-- Orders already at Details Received when this ships — the backlog from before
-- the stage existed — are covered by the same rule: the office walks them
-- through the call like everything else. That is the point of the change, not
-- a side effect of it.
-- =============================================================================

create or replace function public.supplier_start_processing(p_order uuid)
returns text
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_status text;
  v_confirmed timestamptz;
begin
  if not is_supplier() then
    raise exception 'Only a supplier account can start processing here.';
  end if;
  if not supplier_can_see_order(p_order) then
    raise exception 'That order is not one of yours.';
  end if;

  select status, confirmed_at into v_status, v_confirmed
    from orders where id = p_order for update;
  if v_status is null then
    raise exception 'That order no longer exists.';
  end if;
  if v_status = 'processing' then
    return 'processing';           -- already started; a second press is not an error
  end if;

  -- The fee is spent the moment this is filed, so it waits on the call.
  if v_confirmed is null then
    raise exception
      'This order has not been confirmed with the customer yet. The office '
      'calls first; it will reach you once that call is done.';
  end if;

  if v_status not in ('details_received', 'for_confirmation') then
    raise exception 'This order is at % and cannot be started here.', v_status;
  end if;

  update orders set status = 'processing' where id = p_order;
  insert into order_status_history (order_id, status, event_type, note, changed_by)
  values (p_order, 'processing', 'status_change', 'Started by the supplier', auth.uid());

  return 'processing';
end;
$function$;

revoke all on function supplier_start_processing(uuid) from public;
grant execute on function supplier_start_processing(uuid) to authenticated;
