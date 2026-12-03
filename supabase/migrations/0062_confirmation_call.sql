-- =============================================================================
-- 0062_confirmation_call.sql — a confirmation call before anything is filed
--
-- A PSA request is paid for and filed the moment it goes to Processing. The
-- fee is spent from that second on: if the name was misheard in Messenger, if
-- the customer has changed their mind, if the address is somebody else's, the
-- money is gone and the parcel comes back RTS. That is the single most
-- expensive mistake this business makes, and it is nearly always findable in a
-- two-minute phone call.
--
-- So customer service now calls every client and confirms the order before it
-- is filed, and that call gets a stage of its own: an order sits in For
-- Confirmation until somebody has actually spoken to the customer. A stage is
-- the only honest way to track it — a checklist in somebody's head does not
-- survive a hundred orders a day, and without it there is no way to see which
-- orders are waiting on a call that nobody has made.
--
-- No existing order moves. Everything already in Processing or beyond stays
-- exactly where it is, and confirmed_at is null on every order that predates
-- the stage — which is correct, because nobody called those customers.
-- =============================================================================

-- Make room at 3. Every later stage shifts up by one; the primary key is the
-- code, not the number, so nothing collides on the way. Written as one
-- condition rather than a list so that inserting another stage later does not
-- depend on somebody remembering to extend it — and guarded on the new stage
-- not already being there, so running this file twice does not shift the
-- pipeline twice and leave a gap where Processing used to be.
do $$
begin
  if not exists (select 1 from order_statuses where code = 'for_confirmation')
  then
    update order_statuses set sort_order = sort_order + 1 where sort_order >= 3;
  end if;
end $$;

insert into order_statuses (code, label, sort_order, is_terminal, public_helper)
values (
  'for_confirmation',
  'For Confirmation',
  3,
  false,
  'Tatawagan po namin kayo para kumpirmahin ang inyong order — ang pangalan, '
  'ang dokumento at ang delivery address. Pakisagot po ang aming call para '
  'maiproseso agad; hindi pa po namin ifafile hangga''t hindi kayo nakausap.'
)
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

-- When the customer actually confirmed, set as the order leaves this stage for
-- Processing. status_since only ever holds the current stage's timestamp, so
-- it is overwritten the moment the order moves on; this keeps the fact that a
-- call happened, and when, for the life of the order. It is the figure to look
-- at if an order is disputed later: either somebody spoke to this customer on
-- this date, or nobody did.
alter table orders
  add column if not exists confirmed_at timestamptz;

comment on column orders.confirmed_at is
  'When customer service confirmed the order by phone, before it was filed. '
  'Null on orders placed before the confirmation call existed as a stage, and '
  'on orders still waiting for the call.';

-- The text that goes out when an order reaches the stage, so the customer
-- knows to pick up an unknown number. Off by default, like every other
-- template: each SMS costs money and this one would go to every customer on
-- every order, so switching it on is the owner's call in Settings →
-- Notifications.
insert into notification_settings (event_key, enabled, template)
values (
  'for_confirmation',
  false,
  'Hi {name}, DocuAssist PH po ito. Tatawagan po namin kayo ngayong araw para '
  'kumpirmahin ang order ninyo bago namin ifile. Please answer our call. '
  '{link}'
)
on conflict (event_key) do nothing;
