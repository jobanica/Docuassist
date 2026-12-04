-- =============================================================================
-- 0064_call_confirmed.sql — the stage is named for the call, not for the wait
--
-- 0062 called this stage "For Confirmation", which was the odd one out: every
-- other stage on the board is named for something that has happened — Details
-- Received, Released, Shipped, Delivered — and this one was named for
-- something outstanding. Renaming it Call Confirmed puts it back in line, and
-- changes what it means in a way worth being explicit about:
--
--   before   the order sat here WAITING for customer service to ring
--   after    the order gets here BECAUSE customer service has rung
--
-- So an order awaiting its call now waits at Details Received, and the move to
-- Call Confirmed is the office recording that somebody spoke to the customer.
-- That is also why confirmed_at moves with it: it is stamped on the way IN
-- rather than on the way out to Processing, because arriving here is the
-- confirmation. The gate in front of Processing is unchanged — nothing is
-- filed, by the office or by the supplier, without that stamp.
--
-- The two orders sitting in the stage under the old meaning go back to Details
-- Received. They were put there to wait for a call, and leaving them under a
-- label that asserts the call happened would be the one mistake this stage
-- exists to prevent. A second call to a customer costs a minute; filing an
-- unconfirmed order costs the fee.
-- =============================================================================

insert into order_statuses (code, label, sort_order, is_terminal, public_helper)
values (
  'call_confirmed',
  'Call Confirmed',
  3,
  false,
  'Nakausap na po namin kayo at kumpirmado na ang inyong order — ang '
  'pangalan, ang dokumento at ang delivery address. Susunod po ay ifafile na '
  'namin ito sa PSA.'
)
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

-- Back to the queue for a call, with a line in the history saying why they
-- moved rather than leaving somebody to wonder.
insert into order_status_history (order_id, status, event_type, note)
select id, 'details_received', 'backward_correction',
       'Returned to Details Received: this stage now records a completed '
       'confirmation call, and this order was still waiting for one.'
  from orders where status = 'for_confirmation';

update orders set status = 'details_received' where status = 'for_confirmation';

-- The stage was renamed, so the transitions recorded against the old code are
-- the same transitions; they move with it. The foreign key requires this
-- before the old row can go.
update order_status_history
   set status = 'call_confirmed'
 where status = 'for_confirmation';

delete from order_statuses where code = 'for_confirmation';

-- The template follows the stage. It is no longer a warning that a call is
-- coming — by the time this fires the call is done — so it reads as the
-- receipt for that call, with the tracking link. Still off by default.
update notification_settings
   set event_key = 'call_confirmed',
       template = 'Hi {name}, kumpirmado na po ang order ninyo — thank you '
                  'for answering our call. Ifafile na po namin ito. {link}'
 where event_key = 'for_confirmation';

-- The supplier files work too, so the stamp gates it the same way. An order at
-- Call Confirmed is one the office has cleared, which is exactly the point at
-- which the supplier may start it — and, now that the stamp lands on the way
-- in, the one case where this check can actually pass.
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

  if v_status <> 'call_confirmed' then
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

-- And the supplier can see a cleared order in order to start it. Details
-- Received stays in the list so the backlog from before the stage existed does
-- not vanish from their queue mid-job; they simply cannot start one until the
-- office has made the call and moved it on.
create or replace function public.supplier_queue()
returns json
language sql
stable security definer
set search_path to 'public'
as $function$
  select coalesce(json_agg(row order by (row->>'created_at')), '[]'::json)
    from (
      select json_build_object(
        'order_id',        o.id,
        'tracking_code',   o.tracking_code,
        'status',          o.status,
        'created_at',      o.created_at,
        'status_since',    o.status_since,
        'delayed_at',      o.delayed_at,
        'delay_reason',    o.delay_reason,
        'supplier_shipped_at', o.supplier_shipped_at,
        'customer_name',   cu.full_name,
        'phone',           cu.phone,
        'messenger_name',  cu.messenger_name,
        'address_line',    cu.address_line,
        'barangay',        cu.barangay,
        'city',            cu.city,
        'province',        cu.province,
        'zip',             cu.zip,
        'notes', (
          select coalesce(json_agg(json_build_object(
                   'id', n.id, 'body', n.body, 'created_at', n.created_at,
                   'addressed_at', n.addressed_at
                 ) order by n.created_at), '[]'::json)
            from supplier_notes n where n.order_id = o.id
        ),
        'delay_files', (
          select coalesce(json_agg(json_build_object(
                   'id', f.id, 'file_name', f.file_name,
                   'mime_type', f.mime_type, 'size_bytes', f.size_bytes,
                   'created_at', f.created_at
                 ) order by f.created_at), '[]'::json)
            from order_delay_files f where f.order_id = o.id
        ),
        'items', (
          select coalesce(json_agg(json_build_object(
                   'item_id',      oi.id,
                   'service_name', s.name,
                   'service_code', s.code,
                   'quantity',     oi.quantity,
                   'form_fields',  s.form_fields,
                   'form_details', oi.form_details,
                   'pasted_details', oi.pasted_details,
                   'files', (
                     select coalesce(json_agg(json_build_object(
                              'id', f.id, 'file_name', f.file_name,
                              'mime_type', f.mime_type, 'size_bytes', f.size_bytes,
                              'created_at', f.created_at
                            ) order by f.created_at), '[]'::json)
                       from order_item_files f where f.order_item_id = oi.id
                   )
                 ) order by s.sort_order), '[]'::json)
            from order_items oi
            join services s on s.id = oi.service_id
            join staff_services ss
              on ss.service_id = oi.service_id and ss.staff_id = auth.uid()
           where oi.order_id = o.id
        )
      ) as row
      from orders o
      join customers cu on cu.id = o.customer_id
     where is_supplier()
       and supplier_can_see_order(o.id)
       and o.status in ('details_received', 'call_confirmed', 'processing')
    ) t;
$function$;

comment on column orders.confirmed_at is
  'When customer service confirmed the order with the customer by phone — '
  'stamped as the order reaches Call Confirmed. Null on orders placed before '
  'the stage existed, and on orders nobody has rung yet. Nothing is filed '
  'without it: the office''s advance and the supplier''s Start both check it.';
