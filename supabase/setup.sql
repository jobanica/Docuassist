-- =============================================================================
-- DocuAssist PH — full schema setup for a fresh Supabase project.
-- Migrations 0001–0064 concatenated in order. Run once on a fresh project.
-- =============================================================================


-- >>> 0001_init.sql <<<
-- =============================================================================
-- 0001_init.sql — DocuAssist PH core schema (CONTEXT.md §5)
-- =============================================================================
create extension if not exists pgcrypto;

-- -----------------------------------------------------------------------------
-- Reference table so statuses (and their public helper copy) are DB-driven,
-- not hardcoded in components. [ext of §5, required by §4 "statuses from DB"]
-- -----------------------------------------------------------------------------
create table if not exists order_statuses (
  code          text primary key,
  label         text not null,
  sort_order    int  not null,
  is_terminal   boolean not null default false,
  -- Customer-facing helper text for the public tracking page (§7). May contain
  -- {token} placeholders (e.g. {courier}, {number}, {total}) interpolated server-side.
  public_helper text
);

-- -----------------------------------------------------------------------------
-- Staff (identity lives in Supabase auth.users; this holds name + role). §5
-- Declared early so order_status_history.changed_by can reference it.
-- -----------------------------------------------------------------------------
create table if not exists staff_users (
  id         uuid primary key references auth.users(id) on delete cascade,
  name       text not null,
  email      text,
  role       text not null default 'staff' check (role in ('admin','staff')),
  created_at timestamptz not null default now()
);

-- -----------------------------------------------------------------------------
-- Customers §5
-- -----------------------------------------------------------------------------
create table if not exists customers (
  id             uuid primary key default gen_random_uuid(),
  full_name      text not null,
  phone          text,                 -- PH mobile, for SMS
  messenger_name text,
  messenger_link text,
  address_line   text,
  barangay       text,
  city           text,
  province       text,
  zip            text,
  notes          text,
  created_at     timestamptz not null default now()
);
create index if not exists customers_full_name_idx on customers (lower(full_name));
create index if not exists customers_phone_idx on customers (phone);

-- -----------------------------------------------------------------------------
-- Services §5 — admin-configurable; form_fields drives the dynamic encode form.
-- -----------------------------------------------------------------------------
create table if not exists services (
  id                     uuid primary key default gen_random_uuid(),
  code                   text unique not null,
  name                   text not null,
  price                  numeric(10,2) not null default 0,
  processing_days_min    int not null default 7,
  processing_days_max    int not null default 14,
  shipping_days_estimate int not null default 7,
  -- [{ key, label, type: 'text'|'date'|'number'|'textarea', required, synonyms[] }]
  form_fields            jsonb not null default '[]'::jsonb,
  active                 boolean not null default true,
  created_at             timestamptz not null default now()
);

-- -----------------------------------------------------------------------------
-- Couriers §5 — admin-configurable; general tracking page URL (no deep links).
-- -----------------------------------------------------------------------------
create table if not exists couriers (
  id                uuid primary key default gen_random_uuid(),
  name              text not null,
  tracking_page_url text,
  active            boolean not null default true,
  created_at        timestamptz not null default now()
);

-- -----------------------------------------------------------------------------
-- Orders §5 — one status per order (v1). tracking_code set by trigger (§6).
-- -----------------------------------------------------------------------------
create table if not exists orders (
  id                      uuid primary key default gen_random_uuid(),
  customer_id             uuid not null references customers(id),
  tracking_code           text unique not null,
  status                  text not null references order_statuses(code) default 'new_inquiry',
  total_amount            numeric(10,2) not null default 0,
  payment_method          text not null default 'cod',
  payment_status          text not null default 'unpaid' check (payment_status in ('unpaid','paid')),
  courier_id              uuid references couriers(id),
  courier_tracking_number text,
  shipped_at              timestamptz,
  delivered_at            timestamptz,
  delivery_attempts       int not null default 0,
  returned_at             timestamptz,
  return_reason           text,
  cancelled_at            timestamptz,           -- [ext] parallel to returned_at for §11 ledger
  cancel_reason           text,                  -- [ext] §4 cancel "with reason"
  expected_release_date   date,
  expected_delivery_date  date,
  created_at              timestamptz not null default now(),
  updated_at              timestamptz not null default now()
);
create index if not exists orders_status_idx on orders (status);
create index if not exists orders_customer_idx on orders (customer_id);
create index if not exists orders_created_idx on orders (created_at);
create index if not exists orders_courier_idx on orders (courier_id);

-- -----------------------------------------------------------------------------
-- Order items §5 — per-document form_details captured at encode time.
-- -----------------------------------------------------------------------------
create table if not exists order_items (
  id             uuid primary key default gen_random_uuid(),
  order_id       uuid not null references orders(id) on delete cascade,
  service_id     uuid not null references services(id),
  quantity       int not null default 1 check (quantity > 0),
  price_at_order numeric(10,2) not null default 0,
  form_details   jsonb not null default '{}'::jsonb
);
create index if not exists order_items_order_idx on order_items (order_id);

-- -----------------------------------------------------------------------------
-- Status history §5 — also records non-status events (failed attempts, backward
-- corrections). event_type/attempt_number are [ext] to satisfy §4.
-- -----------------------------------------------------------------------------
create table if not exists order_status_history (
  id             uuid primary key default gen_random_uuid(),
  order_id       uuid not null references orders(id) on delete cascade,
  status         text references order_statuses(code),  -- nullable for pure events
  event_type     text not null default 'status_change'
                   check (event_type in ('status_change','failed_attempt','backward_correction')),
  attempt_number int,                                    -- set for failed_attempt (1..3)
  note           text,
  changed_by     uuid references staff_users(id),
  created_at     timestamptz not null default now()
);
create index if not exists osh_order_created_idx on order_status_history (order_id, created_at);

-- -----------------------------------------------------------------------------
-- SMS templates + toggles, DB-driven (§10)
-- -----------------------------------------------------------------------------
create table if not exists notification_settings (
  event_key text primary key,   -- details_received | shipped | failed_attempt | delivered
  enabled   boolean not null default true,
  template  text not null
);

create table if not exists notifications_log (            -- §10
  id         uuid primary key default gen_random_uuid(),
  order_id   uuid references orders(id) on delete set null,
  type       text,
  phone      text,
  status     text,                                        -- sent | stubbed | failed
  response   text,
  created_at timestamptz not null default now()
);

create table if not exists parse_logs (                   -- §9 cost visibility
  id           uuid primary key default gen_random_uuid(),
  order_id     uuid references orders(id) on delete set null,
  service_code text,
  tier         int,                                       -- 1 or 2
  tokens_in    int,
  tokens_out   int,
  created_at   timestamptz not null default now()
);

-- -----------------------------------------------------------------------------
-- Generic key/value app settings (messenger_url, business_name, logo_url, ...)
-- -----------------------------------------------------------------------------
create table if not exists app_settings (
  key   text primary key,
  value text
);

-- -----------------------------------------------------------------------------
-- Rate-limit bookkeeping for the public tracking lookup (§6). Fixed window.
-- -----------------------------------------------------------------------------
create table if not exists rate_limit_hits (
  bucket_key   text not null,          -- e.g. 'track:<ip>'
  window_start timestamptz not null,
  count        int not null default 0,
  primary key (bucket_key, window_start)
);

-- >>> 0002_functions_triggers.sql <<<
-- =============================================================================
-- 0002_functions_triggers.sql — helpers, triggers, tracking-code generation
-- =============================================================================

-- --- updated_at maintenance ----------------------------------------------------
create or replace function set_updated_at() returns trigger
language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists orders_set_updated_at on orders;
create trigger orders_set_updated_at
  before update on orders
  for each row execute function set_updated_at();

-- --- Unguessable tracking code (§6) -------------------------------------------
-- Crockford base32 alphabet (no I, L, O, U to avoid ambiguity). 10 chars from
-- cryptographically-random bytes → ~50 bits of entropy, non-sequential.
create or replace function generate_tracking_code() returns text
language plpgsql as $$
declare
  alphabet constant text := '0123456789ABCDEFGHJKMNPQRSTVWXYZ';
  code text := '';
  b bytea;
  i int;
begin
  b := gen_random_bytes(10);
  for i in 0..9 loop
    code := code || substr(alphabet, (get_byte(b, i) % 32) + 1, 1);
  end loop;
  return code;
end;
$$;

-- Assign a unique tracking_code on insert if not provided (retry on collision).
create or replace function orders_set_tracking_code() returns trigger
language plpgsql as $$
declare
  candidate text;
  tries int := 0;
begin
  if new.tracking_code is not null and length(new.tracking_code) > 0 then
    return new;
  end if;
  loop
    candidate := generate_tracking_code();
    exit when not exists (select 1 from orders where tracking_code = candidate);
    tries := tries + 1;
    if tries > 10 then
      raise exception 'could not generate a unique tracking_code after % tries', tries;
    end if;
  end loop;
  new.tracking_code := candidate;
  return new;
end;
$$;

drop trigger if exists orders_tracking_code on orders;
create trigger orders_tracking_code
  before insert on orders
  for each row execute function orders_set_tracking_code();

-- --- Recompute orders.total_amount from its items (§11 ledger integrity) -------
create or replace function recalc_order_total(p_order_id uuid) returns void
language plpgsql as $$
begin
  update orders o
     set total_amount = coalesce((
       select sum(oi.price_at_order * oi.quantity)
         from order_items oi
        where oi.order_id = p_order_id
     ), 0)
   where o.id = p_order_id;
end;
$$;

-- Keep total_amount in sync whenever items change.
create or replace function order_items_touch_total() returns trigger
language plpgsql as $$
begin
  perform recalc_order_total(coalesce(new.order_id, old.order_id));
  return null;
end;
$$;

drop trigger if exists order_items_total_aiud on order_items;
create trigger order_items_total_aiud
  after insert or update or delete on order_items
  for each row execute function order_items_touch_total();

-- --- Fixed-window rate limit for the public tracking lookup (§6) ---------------
-- Returns true if the call is allowed, false if the limit is exceeded.
create or replace function check_rate_limit(
  p_key text, p_max int, p_window_seconds int
) returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  w timestamptz := to_timestamp(floor(extract(epoch from now()) / p_window_seconds) * p_window_seconds);
  current_count int;
begin
  insert into rate_limit_hits (bucket_key, window_start, count)
       values (p_key, w, 1)
  on conflict (bucket_key, window_start)
    do update set count = rate_limit_hits.count + 1
    returning count into current_count;

  -- opportunistic cleanup of old windows
  delete from rate_limit_hits where window_start < now() - interval '1 hour';

  return current_count <= p_max;
end;
$$;

revoke all on function check_rate_limit(text, int, int) from public;
grant execute on function check_rate_limit(text, int, int) to anon, authenticated, service_role;

-- >>> 0003_rls.sql <<<
-- =============================================================================
-- 0003_rls.sql — Row Level Security (§13)
--   * Staff-only access to EVERYTHING.
--   * Admin role gates settings (services, couriers, notifications, app_settings).
--   * NO anon policies anywhere → the public page cannot read tables directly;
--     it only calls get_tracking_info() (0004) which is SECURITY DEFINER.
-- =============================================================================

-- --- Role helpers -------------------------------------------------------------
create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from staff_users where id = auth.uid());
$$;

create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from staff_users where id = auth.uid() and role = 'admin');
$$;

grant execute on function is_staff() to authenticated;
grant execute on function is_admin() to authenticated;

-- --- Enable RLS on every table ------------------------------------------------
alter table order_statuses        enable row level security;
alter table staff_users           enable row level security;
alter table customers             enable row level security;
alter table services              enable row level security;
alter table couriers              enable row level security;
alter table orders                enable row level security;
alter table order_items           enable row level security;
alter table order_status_history  enable row level security;
alter table notification_settings enable row level security;
alter table notifications_log     enable row level security;
alter table parse_logs            enable row level security;
alter table app_settings          enable row level security;
alter table rate_limit_hits       enable row level security;

-- --- staff_users: read own row; admins manage all ----------------------------
create policy staff_read_self on staff_users
  for select using (id = auth.uid() or is_admin());
create policy staff_admin_write on staff_users
  for all using (is_admin()) with check (is_admin());

-- --- Order-operation tables: any staff, full CRUD ----------------------------
create policy customers_staff_all on customers
  for all using (is_staff()) with check (is_staff());
create policy orders_staff_all on orders
  for all using (is_staff()) with check (is_staff());
create policy order_items_staff_all on order_items
  for all using (is_staff()) with check (is_staff());
create policy osh_staff_all on order_status_history
  for all using (is_staff()) with check (is_staff());
create policy notifications_log_staff_all on notifications_log
  for all using (is_staff()) with check (is_staff());
create policy parse_logs_staff_all on parse_logs
  for all using (is_staff()) with check (is_staff());

-- --- Reference/settings tables: staff read, admin write ----------------------
create policy order_statuses_staff_read on order_statuses
  for select using (is_staff());
create policy order_statuses_admin_write on order_statuses
  for all using (is_admin()) with check (is_admin());

create policy services_staff_read on services
  for select using (is_staff());
create policy services_admin_write on services
  for all using (is_admin()) with check (is_admin());

create policy couriers_staff_read on couriers
  for select using (is_staff());
create policy couriers_admin_write on couriers
  for all using (is_admin()) with check (is_admin());

create policy notif_settings_staff_read on notification_settings
  for select using (is_staff());
create policy notif_settings_admin_write on notification_settings
  for all using (is_admin()) with check (is_admin());

create policy app_settings_staff_read on app_settings
  for select using (is_staff());
create policy app_settings_admin_write on app_settings
  for all using (is_admin()) with check (is_admin());

-- rate_limit_hits: no policies → only SECURITY DEFINER functions touch it.
-- (RLS enabled, zero policies = deny to all direct roles.)

-- >>> 0004_rpc_tracking.sql <<<
-- =============================================================================
-- 0004_rpc_tracking.sql — public tracking lookup (§7, §13)
--   The ONLY anon-reachable data path. SECURITY DEFINER so it bypasses RLS,
--   but it hand-selects a strict whitelist. It NEVER returns address, barangay,
--   city, province, zip, phone, birthdate, parents' names, notes, form_details,
--   customer/order ids, or courier_tracking_number when no courier is set.
-- =============================================================================

create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;               -- caller renders the friendly not-found screen
  end if;

  select * into st from order_statuses where code = o.status;

  -- First name only (never the full name). §13
  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  -- Service display names only (never form_details / document contents). §13
  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  -- Courier block only when courier info exists (§7: hidden otherwise).
  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  -- History: status + date + event type/attempt/note. Notes here are staff
  -- transition notes and failed-attempt reasons — customer-safe per §7 (which
  -- explicitly shows failure reasons). PII lives on other tables, never here.
  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id;

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;

-- Anon may execute ONLY this function. No table grants to anon anywhere.
revoke all on function public.get_tracking_info(text) from public;
grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0005_seed.sql <<<
-- =============================================================================
-- 0005_seed.sql — seed statuses, services, couriers, SMS templates, settings
-- Idempotent (on conflict do nothing / update).
-- =============================================================================

-- --- Order statuses (6 pipeline + 2 terminal) with public helper copy (§7) ----
insert into order_statuses (code, label, sort_order, is_terminal, public_helper) values
  ('new_inquiry',      'New Inquiry',      1, false,
     'We received your inquiry! Please send us your complete details so we can start.'),
  ('details_received', 'Details Received', 2, false,
     'Salamat! We got your details. Your order is queued to be processed.'),
  ('processing',       'Processing',       3, false,
     'Your documents are being processed. This usually takes 1–2 weeks.'),
  ('released',         'Released',         4, false,
     'Your document has been released and is being prepared for shipping.'),
  ('shipped',          'Shipped',          5, false,
     'Your documents are on the way via {courier}! Tracking #: {number}. Please prepare {total} for cash on delivery.'),
  ('delivered',        'Delivered',        6, true,
     'Delivered na! Salamat sa pagtitiwala sa DocuAssist PH. 💙'),
  ('cancelled',        'Cancelled',        7, true,
     'This order was cancelled. Message our page if you have questions.'),
  ('returned',         'Returned to Sender', 8, true,
     'Your parcel was returned to us after 3 delivery attempts. Please message our page to arrange redelivery.')
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

-- --- Services (§1) with per-type form_fields --------------------------------
-- Certificate group: birth / cenomar / marriage / death
-- ID group: tin_id / philhealth_id
insert into services (code, name, price, processing_days_min, processing_days_max, shipping_days_estimate, form_fields, active) values
  ('psa_birth', 'PSA Birth Certificate', 430, 7, 14, 7,
    '[
      {"key":"full_name_on_record","label":"Full Name on Record","type":"text","required":true,"synonyms":["full name","pangalan","name","name on certificate"]},
      {"key":"date_of_event","label":"Date of Birth","type":"date","required":true,"synonyms":["birthdate","date of birth","dob","kapanganakan","birthday"]},
      {"key":"place_of_event","label":"Place of Birth","type":"text","required":true,"synonyms":["place of birth","lugar ng kapanganakan","pob"]},
      {"key":"fathers_name","label":"Father''s Name","type":"text","required":false,"synonyms":["father","fathers name","tatay","ama","pangalan ng ama"]},
      {"key":"mothers_maiden_name","label":"Mother''s Maiden Name","type":"text","required":false,"synonyms":["mother","mothers maiden name","nanay","ina","pangalan ng ina","maiden name"]},
      {"key":"requester_relationship","label":"Requester''s Relationship","type":"text","required":false,"synonyms":["relationship","relasyon","kaugnayan"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin","gagamitin"]},
      {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya","number of copies"]}
    ]'::jsonb, true),
  ('cenomar', 'CENOMAR (No Marriage Record)', 465, 7, 14, 7,
    '[
      {"key":"full_name_on_record","label":"Full Name on Record","type":"text","required":true,"synonyms":["full name","pangalan","name"]},
      {"key":"date_of_event","label":"Date of Birth","type":"date","required":true,"synonyms":["birthdate","date of birth","dob","kapanganakan"]},
      {"key":"place_of_event","label":"Place of Birth","type":"text","required":true,"synonyms":["place of birth","lugar ng kapanganakan"]},
      {"key":"fathers_name","label":"Father''s Name","type":"text","required":false,"synonyms":["father","tatay","ama"]},
      {"key":"mothers_maiden_name","label":"Mother''s Maiden Name","type":"text","required":false,"synonyms":["mother","nanay","ina","maiden name"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]},
      {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya"]}
    ]'::jsonb, true),
  ('psa_marriage', 'PSA Marriage Certificate', 430, 7, 14, 7,
    '[
      {"key":"full_name_on_record","label":"Husband''s Full Name","type":"text","required":true,"synonyms":["husband","asawang lalaki","groom","full name"]},
      {"key":"spouse_name","label":"Wife''s Full Name","type":"text","required":true,"synonyms":["wife","asawang babae","bride","spouse"]},
      {"key":"date_of_event","label":"Date of Marriage","type":"date","required":true,"synonyms":["date of marriage","kasal","wedding date"]},
      {"key":"place_of_event","label":"Place of Marriage","type":"text","required":true,"synonyms":["place of marriage","lugar ng kasal"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]},
      {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya"]}
    ]'::jsonb, true),
  ('psa_death', 'PSA Death Certificate', 430, 7, 14, 7,
    '[
      {"key":"full_name_on_record","label":"Full Name of Deceased","type":"text","required":true,"synonyms":["deceased","namatay","full name"]},
      {"key":"date_of_event","label":"Date of Death","type":"date","required":true,"synonyms":["date of death","namatay","death date"]},
      {"key":"place_of_event","label":"Place of Death","type":"text","required":true,"synonyms":["place of death","lugar ng kamatayan"]},
      {"key":"requester_relationship","label":"Requester''s Relationship","type":"text","required":false,"synonyms":["relationship","relasyon","kaugnayan"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]},
      {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya"]}
    ]'::jsonb, true),
  ('tin_id', 'TIN ID', 500, 7, 14, 7,
    '[
      {"key":"full_name","label":"Full Name","type":"text","required":true,"synonyms":["full name","pangalan","name"]},
      {"key":"birthdate","label":"Birthdate","type":"date","required":true,"synonyms":["birthdate","date of birth","dob","kapanganakan"]},
      {"key":"existing_number","label":"Existing TIN (if any)","type":"text","required":false,"synonyms":["tin","tin number","existing tin"]},
      {"key":"address","label":"Address","type":"text","required":false,"synonyms":["address","tirahan"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]}
    ]'::jsonb, true),
  ('philhealth_id', 'PhilHealth ID', 500, 7, 14, 7,
    '[
      {"key":"full_name","label":"Full Name","type":"text","required":true,"synonyms":["full name","pangalan","name"]},
      {"key":"birthdate","label":"Birthdate","type":"date","required":true,"synonyms":["birthdate","date of birth","dob","kapanganakan"]},
      {"key":"existing_number","label":"Existing PhilHealth No. (if any)","type":"text","required":false,"synonyms":["philhealth","philhealth number","pin"]},
      {"key":"address","label":"Address","type":"text","required":false,"synonyms":["address","tirahan"]},
      {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]}
    ]'::jsonb, true)
on conflict (code) do nothing;

-- --- Couriers (§5) — general tracking pages, no per-number deep links --------
insert into couriers (name, tracking_page_url, active) values
  ('J&T Express', 'https://www.jtexpress.ph/trajectoryQuery', true),
  ('LBC',         'https://www.lbcexpress.com/track/',        true),
  ('Flash Express','https://www.flashexpress.ph/tracking/',   true)
on conflict do nothing;

-- --- SMS templates + toggles (§10) — failed_attempt defaults ON --------------
insert into notification_settings (event_key, enabled, template) values
  ('details_received', true,  'Order confirmed! Track here: {link}'),
  ('shipped',          true,  'Your documents are on the way via {courier}. COD {total}. Track: {link}'),
  ('failed_attempt',   true,  'Hi {name}, delivery attempt {n}/3 for your DocuAssist PH order was unsuccessful. Courier will retry — please keep your phone on and prepare {total} COD. {link}'),
  ('delivered',        false, 'Salamat, {name}! Your DocuAssist PH order was delivered. We appreciate your trust. 💙')
on conflict (event_key) do nothing;

-- --- App settings -----------------------------------------------------------
insert into app_settings (key, value) values
  ('business_name', 'DocuAssist PH'),
  ('messenger_url', 'https://www.facebook.com/docuassistphil'),
  ('logo_url', '')
on conflict (key) do nothing;

-- >>> 0006_status_since.sql <<<
-- =============================================================================
-- 0006_status_since.sql — track when an order entered its current status, so
-- the orders board can flag aging orders (§8: e.g. processing > 14 days = red).
-- =============================================================================
alter table orders
  add column if not exists status_since timestamptz not null default now();

-- Keep status_since in sync: bump it whenever status actually changes.
create or replace function orders_touch_status_since() returns trigger
language plpgsql as $$
begin
  if new.status is distinct from old.status then
    new.status_since := now();
  end if;
  return new;
end;
$$;

drop trigger if exists orders_status_since on orders;
create trigger orders_status_since
  before update on orders
  for each row execute function orders_touch_status_since();

-- Backfill any existing rows to their creation time (no-op on a fresh DB).
update orders set status_since = created_at where status_since is null;

-- >>> 0007_public_business_info.sql <<<
-- =============================================================================
-- 0007_public_business_info.sql — expose only the non-sensitive business
-- branding the public tracking page needs (name, Messenger link, logo).
-- app_settings itself stays staff-only under RLS; this whitelisted RPC is the
-- single anon-reachable path to these three keys.
-- =============================================================================
create or replace function public.get_public_business_info()
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object(
    'business_name', coalesce((select value from app_settings where key = 'business_name'), 'DocuAssist PH'),
    'messenger_url', (select value from app_settings where key = 'messenger_url'),
    'logo_url', nullif((select value from app_settings where key = 'logo_url'), '')
  );
$$;

revoke all on function public.get_public_business_info() from public;
grant execute on function public.get_public_business_info() to anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- Public, DB-driven pipeline stage labels for the tracking stepper. Returns the
-- six forward stages (excludes terminal cancelled/returned). No PII.
-- -----------------------------------------------------------------------------
create or replace function public.get_public_pipeline()
returns json
language sql
stable
security definer
set search_path = public
as $$
  -- The six forward stages new_inquiry..delivered (sort_order 1..6);
  -- terminal cancelled (7) and returned (8) are excluded.
  select coalesce(json_agg(json_build_object('code', code, 'label', label) order by sort_order), '[]'::json)
    from order_statuses
   where sort_order between 1 and 6;
$$;

revoke all on function public.get_public_pipeline() from public;
grant execute on function public.get_public_pipeline() to anon, authenticated, service_role;

-- >>> 0008_sales_rpcs.sql <<<
-- =============================================================================
-- 0008_sales_rpcs.sql — Sales & revenue reporting (§11)
--
-- Ledger integrity: every figure is COMPUTED from order statuses/amounts at
-- query time. Nothing is stored as a running total, so these numbers can never
-- drift out of sync with the orders themselves.
--
-- Range basis (as agreed in implementation_plan.md):
--   Booked        -> orders.created_at
--   Collected     -> orders.delivered_at (and payment_status = 'paid')
--   RTS losses    -> orders.returned_at
--   Cancellations -> orders.cancelled_at
--
-- All functions are staff-only: SECURITY INVOKER, so RLS applies and anon
-- (which has no policy on orders) can read nothing.
-- =============================================================================

-- --- Headline totals for a date range -----------------------------------------
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where created_at::date between p_from and p_to
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
  ),
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'returned'
       and returned_at::date between p_from and p_to
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
  ),
  -- RTS rate: share of orders shipped in the range that came back.
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
  ),
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    -- Net = Booked − Returns − Cancellations (§11)
    'net_amount', (select amt from booked)
                  - (select amt from returned)
                  - (select amt from cancelled),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$$;

-- --- RTS rate trend, monthly ---------------------------------------------------
create or replace function public.sales_rts_trend(p_months int default 6)
returns json
language sql
stable
as $$
  with months as (
    select date_trunc('month', (current_date - (n || ' months')::interval))::date m
      from generate_series(p_months - 1, 0, -1) n
  ),
  stats as (
    select m.m as month,
           count(o.id) filter (where o.shipped_at is not null) as shipped,
           count(o.id) filter (where o.status = 'returned')     as returned
      from months m
      left join orders o
        on o.shipped_at is not null
       and date_trunc('month', o.shipped_at)::date = m.m
     group by m.m
  )
  select coalesce(json_agg(json_build_object(
           'month', to_char(month, 'YYYY-MM'),
           'shipped', shipped,
           'returned', returned,
           'rts_rate', case when shipped = 0 then 0
                            else round(returned::numeric * 100 / shipped, 1) end
         ) order by month), '[]'::json)
    from stats;
$$;

-- --- Per-service breakdown -----------------------------------------------------
-- Which documents earn the most, and which get returned the most (§11).
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $$
  with item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at, o.returned_at,
           (oi.price_at_order * oi.quantity) as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$$;

-- --- Per-courier breakdown, including each courier's RTS rate ------------------
create or replace function public.sales_by_courier(p_from date, p_to date)
returns json
language sql
stable
as $$
  select coalesce(json_agg(json_build_object(
           'courier_name', name,
           'shipped_count', shipped,
           'returned_count', returned,
           'rts_amount', rts_amount,
           'rts_rate', case when shipped = 0 then 0
                            else round(returned::numeric * 100 / shipped, 1) end
         ) order by shipped desc), '[]'::json)
    from (
      select c.name,
             count(o.id) as shipped,
             count(o.id) filter (where o.status = 'returned') as returned,
             coalesce(sum(o.total_amount) filter (where o.status = 'returned'), 0) as rts_amount
        from couriers c
        join orders o on o.courier_id = c.id
       where o.shipped_at is not null
         and o.shipped_at::date between p_from and p_to
       group by c.id, c.name
    ) t;
$$;

-- --- Returned orders, with reasons, so patterns are visible (§11) --------------
create or replace function public.returned_orders(p_from date, p_to date)
returns json
language sql
stable
as $$
  select coalesce(json_agg(json_build_object(
           'order_id', o.id,
           'tracking_code', o.tracking_code,
           'customer_name', cu.full_name,
           'city', cu.city,
           'courier_name', c.name,
           'total_amount', o.total_amount,
           'delivery_attempts', o.delivery_attempts,
           'return_reason', o.return_reason,
           'returned_at', o.returned_at
         ) order by o.returned_at desc), '[]'::json)
    from orders o
    join customers cu on cu.id = o.customer_id
    left join couriers c on c.id = o.courier_id
   where o.status = 'returned'
     and o.returned_at::date between p_from and p_to;
$$;

-- Staff-only: SECURITY INVOKER (default) means RLS on orders still applies.
revoke all on function public.sales_summary(date, date) from public;
revoke all on function public.sales_rts_trend(int) from public;
revoke all on function public.sales_by_service(date, date) from public;
revoke all on function public.sales_by_courier(date, date) from public;
revoke all on function public.returned_orders(date, date) from public;
grant execute on function public.sales_summary(date, date) to authenticated;
grant execute on function public.sales_rts_trend(int) to authenticated;
grant execute on function public.sales_by_service(date, date) to authenticated;
grant execute on function public.sales_by_courier(date, date) to authenticated;
grant execute on function public.returned_orders(date, date) to authenticated;

-- >>> 0009_revoke_anon_execute.sql <<<
-- =============================================================================
-- 0009_revoke_anon_execute.sql — tighten function EXECUTE grants for anon.
--
-- Two defaults conspire to make public functions anon-callable:
--   1. Postgres grants EXECUTE on new functions to PUBLIC.
--   2. Supabase's default privileges additionally grant them to anon.
-- A plain `revoke ... from public` misses (2); revoking only from anon misses
-- (1). This migration revokes from BOTH for every function anon should not
-- reach, then stops the defaults re-granting on future functions.
--
-- Nothing here was exploitable beforehand — the sales functions are SECURITY
-- INVOKER so RLS returned zeros to anon, and recalc_order_total's UPDATE
-- affected no rows under RLS (both verified against the live project). This is
-- defense in depth: those functions should not be reachable at all.
--
-- Anon keeps EXECUTE on exactly the four functions the public tracking page
-- needs: the three whitelisted read RPCs plus the rate limiter it calls first.
-- =============================================================================

do $$
declare
  fn record;
  keep constant text[] := array[
    'get_tracking_info',
    'get_public_business_info',
    'get_public_pipeline',
    'check_rate_limit'
  ];
begin
  for fn in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prokind = 'f'
       and not (p.proname = any(keep))
  loop
    execute format('revoke all on function %s from anon', fn.sig);
    execute format('revoke all on function %s from public', fn.sig);
  end loop;
end $$;

-- Keep the four public functions explicitly granted (the loop above skips them,
-- but be explicit so intent survives future edits).
grant execute on function public.get_tracking_info(text)          to anon, authenticated, service_role;
grant execute on function public.get_public_business_info()       to anon, authenticated, service_role;
grant execute on function public.get_public_pipeline()            to anon, authenticated, service_role;
grant execute on function public.check_rate_limit(text, int, int) to anon, authenticated, service_role;

-- Staff-facing functions stay available to signed-in staff (RLS still applies).
grant execute on function public.sales_summary(date, date)   to authenticated;
grant execute on function public.sales_rts_trend(int)        to authenticated;
grant execute on function public.sales_by_service(date, date) to authenticated;
grant execute on function public.sales_by_courier(date, date) to authenticated;
grant execute on function public.returned_orders(date, date)  to authenticated;
grant execute on function public.recalc_order_total(uuid)     to authenticated;
grant execute on function public.is_staff()                   to authenticated;
grant execute on function public.is_admin()                   to authenticated;

-- Stop the defaults from auto-granting EXECUTE to anon on future functions.
alter default privileges in schema public revoke execute on functions from anon;

-- >>> 0010_sales_admin_only.sql <<<
-- =============================================================================
-- 0010_sales_admin_only.sql — restrict sales/revenue reporting to admins.
--
-- The owner wants revenue visible only to admins; staff keep full CRM access
-- (orders, customers, shipping, SMS) but must not see money.
--
-- The UI gate alone is not enough: these functions were granted to
-- `authenticated`, so any signed-in staff account could call them directly
-- through the REST API and read real revenue. The guard therefore lives in the
-- function itself — each one raises insufficient_privilege for a non-admin,
-- whatever the caller uses. The bodies are otherwise unchanged from 0008.
-- =============================================================================

create or replace function public.sales_summary(p_from date, p_to date)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    with booked as (
        select coalesce(sum(total_amount), 0) amt, count(*) cnt
          from orders
         where created_at::date between p_from and p_to
      ),
      collected as (
        select coalesce(sum(total_amount), 0) amt, count(*) cnt
          from orders
         where status = 'delivered'
           and payment_status = 'paid'
           and delivered_at::date between p_from and p_to
      ),
      returned as (
        select coalesce(sum(total_amount), 0) amt, count(*) cnt
          from orders
         where status = 'returned'
           and returned_at::date between p_from and p_to
      ),
      cancelled as (
        select coalesce(sum(total_amount), 0) amt, count(*) cnt
          from orders
         where status = 'cancelled'
           and cancelled_at::date between p_from and p_to
      ),
      -- RTS rate: share of orders shipped in the range that came back.
      shipped as (
        select count(*) cnt
          from orders
         where shipped_at is not null
           and shipped_at::date between p_from and p_to
      ),
      shipped_returned as (
        select count(*) cnt
          from orders
         where status = 'returned'
           and shipped_at is not null
           and shipped_at::date between p_from and p_to
      )
      select json_build_object(
        'booked_amount',        (select amt from booked),
        'booked_count',         (select cnt from booked),
        'collected_amount',     (select amt from collected),
        'collected_count',      (select cnt from collected),
        'rts_amount',           (select amt from returned),
        'rts_count',            (select cnt from returned),
        'cancelled_amount',     (select amt from cancelled),
        'cancelled_count',      (select cnt from cancelled),
        -- Net = Booked − Returns − Cancellations (§11)
        'net_amount', (select amt from booked)
                      - (select amt from returned)
                      - (select amt from cancelled),
        'shipped_count',        (select cnt from shipped),
        'shipped_returned_count', (select cnt from shipped_returned),
        'rts_rate', case when (select cnt from shipped) = 0 then 0
                         else round(
                           (select cnt from shipped_returned)::numeric
                           * 100 / (select cnt from shipped), 1)
                    end
      )
  );
end;
$$;

create or replace function public.sales_rts_trend(p_months int default 6)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    with months as (
        select date_trunc('month', (current_date - (n || ' months')::interval))::date m
          from generate_series(p_months - 1, 0, -1) n
      ),
      stats as (
        select m.m as month,
               count(o.id) filter (where o.shipped_at is not null) as shipped,
               count(o.id) filter (where o.status = 'returned')     as returned
          from months m
          left join orders o
            on o.shipped_at is not null
           and date_trunc('month', o.shipped_at)::date = m.m
         group by m.m
      )
      select coalesce(json_agg(json_build_object(
               'month', to_char(month, 'YYYY-MM'),
               'shipped', shipped,
               'returned', returned,
               'rts_rate', case when shipped = 0 then 0
                                else round(returned::numeric * 100 / shipped, 1) end
             ) order by month), '[]'::json)
        from stats
  );
end;
$$;

create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    with item_amounts as (
        select s.id, s.name,
               o.status, o.payment_status,
               o.created_at, o.delivered_at, o.returned_at,
               (oi.price_at_order * oi.quantity) as amount
          from order_items oi
          join services s on s.id = oi.service_id
          join orders   o on o.id = oi.order_id
      )
      select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
        from (
          select json_build_object(
            'service_name', name,
            'booked_amount', coalesce(sum(amount) filter (
                where created_at::date between p_from and p_to), 0),
            'booked_count', count(*) filter (
                where created_at::date between p_from and p_to),
            'collected_amount', coalesce(sum(amount) filter (
                where status = 'delivered' and payment_status = 'paid'
                  and delivered_at::date between p_from and p_to), 0),
            'rts_amount', coalesce(sum(amount) filter (
                where status = 'returned'
                  and returned_at::date between p_from and p_to), 0),
            'rts_count', count(*) filter (
                where status = 'returned'
                  and returned_at::date between p_from and p_to)
          ) as row
          from item_amounts
          group by id, name
        ) t
  );
end;
$$;

create or replace function public.sales_by_courier(p_from date, p_to date)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    select coalesce(json_agg(json_build_object(
               'courier_name', name,
               'shipped_count', shipped,
               'returned_count', returned,
               'rts_amount', rts_amount,
               'rts_rate', case when shipped = 0 then 0
                                else round(returned::numeric * 100 / shipped, 1) end
             ) order by shipped desc), '[]'::json)
        from (
          select c.name,
                 count(o.id) as shipped,
                 count(o.id) filter (where o.status = 'returned') as returned,
                 coalesce(sum(o.total_amount) filter (where o.status = 'returned'), 0) as rts_amount
            from couriers c
            join orders o on o.courier_id = c.id
           where o.shipped_at is not null
             and o.shipped_at::date between p_from and p_to
           group by c.id, c.name
        ) t
  );
end;
$$;

create or replace function public.returned_orders(p_from date, p_to date)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    select coalesce(json_agg(json_build_object(
               'order_id', o.id,
               'tracking_code', o.tracking_code,
               'customer_name', cu.full_name,
               'city', cu.city,
               'courier_name', c.name,
               'total_amount', o.total_amount,
               'delivery_attempts', o.delivery_attempts,
               'return_reason', o.return_reason,
               'returned_at', o.returned_at
             ) order by o.returned_at desc), '[]'::json)
        from orders o
        join customers cu on cu.id = o.customer_id
        left join couriers c on c.id = o.courier_id
       where o.status = 'returned'
         and o.returned_at::date between p_from and p_to
  );
end;
$$;

-- Re-assert grants (create or replace resets them).

revoke all on function public.sales_summary(date, date) from public, anon;
grant execute on function public.sales_summary(date, date) to authenticated;
revoke all on function public.sales_rts_trend(int) from public, anon;
grant execute on function public.sales_rts_trend(int) to authenticated;
revoke all on function public.sales_by_service(date, date) from public, anon;
grant execute on function public.sales_by_service(date, date) to authenticated;
revoke all on function public.sales_by_courier(date, date) from public, anon;
grant execute on function public.sales_by_courier(date, date) to authenticated;
revoke all on function public.returned_orders(date, date) from public, anon;
grant execute on function public.returned_orders(date, date) to authenticated;

-- >>> 0011_sales_monthly.sql <<<
-- =============================================================================
-- 0011_sales_monthly.sql — monthly booked vs collected, for the dashboard chart.
-- Same admin-only guard as the other sales functions (0010).
-- =============================================================================
create or replace function public.sales_monthly(p_months int default 6)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    with months as (
      select date_trunc('month', (current_date - (n || ' months')::interval))::date m
        from generate_series(p_months - 1, 0, -1) n
    )
    select coalesce(json_agg(json_build_object(
             'month', to_char(m.m, 'YYYY-MM'),
             'label', to_char(m.m, 'Mon'),
             'booked', coalesce((
               select sum(o.total_amount) from orders o
                where date_trunc('month', o.created_at)::date = m.m), 0),
             'collected', coalesce((
               select sum(o.total_amount) from orders o
                where o.status = 'delivered' and o.payment_status = 'paid'
                  and date_trunc('month', o.delivered_at)::date = m.m), 0)
           ) order by m.m), '[]'::json)
      from months m
  );
end;
$$;

revoke all on function public.sales_monthly(int) from public, anon;
grant execute on function public.sales_monthly(int) to authenticated;

-- >>> 0012_psa_form_fields.sql <<<
-- =============================================================================
-- 0012_psa_form_fields.sql — align form_fields with the actual PSA application
-- forms, so the printable form can be auto-filled box-for-box.
--
-- The PSA forms print Last / First / Middle name into separate character boxes,
-- for the document owner and for both parents. We previously captured one
-- "Full Name" string per person. Splitting that automatically is unsafe —
-- Filipino surnames are frequently two words ("Dela Cruz", "De Los Santos"),
-- so a guess produces a wrong application and a rejected request. The fields
-- are therefore captured separately at encode time.
--
-- Synonyms are kept generous so Paste & Parse still catches Taglish labels.
-- =============================================================================

update services set form_fields = $json$[
  {"key":"last_name","label":"Last Name","type":"text","required":true,"synonyms":["last name","apelyido","surname","family name"]},
  {"key":"first_name","label":"First Name","type":"text","required":true,"synonyms":["first name","given name","pangalan"]},
  {"key":"middle_name","label":"Middle Name","type":"text","required":false,"synonyms":["middle name","gitnang pangalan","middle"]},
  {"key":"sex","label":"Sex (Male/Female)","type":"text","required":false,"synonyms":["sex","gender","kasarian"]},
  {"key":"date_of_event","label":"Date of Birth","type":"date","required":true,"synonyms":["birthdate","date of birth","dob","kapanganakan","birthday"]},
  {"key":"birth_city","label":"Place of Birth — City / Municipality","type":"text","required":true,"synonyms":["place of birth","lugar ng kapanganakan","pob","city","municipality","bayan"]},
  {"key":"birth_province","label":"Place of Birth — Province","type":"text","required":false,"synonyms":["province","probinsya"]},
  {"key":"birth_country","label":"Country (only if born abroad)","type":"text","required":false,"synonyms":["country","bansa"]},
  {"key":"father_last","label":"Father — Last Name","type":"text","required":false,"synonyms":["father last name","apelyido ng ama","father surname"]},
  {"key":"father_first","label":"Father — First Name","type":"text","required":false,"synonyms":["father first name","pangalan ng ama","father","tatay","ama"]},
  {"key":"father_middle","label":"Father — Middle Name","type":"text","required":false,"synonyms":["father middle name"]},
  {"key":"mother_last","label":"Mother — Maiden Last Name","type":"text","required":false,"synonyms":["mother last name","apelyido ng ina","maiden name","mothers maiden name"]},
  {"key":"mother_first","label":"Mother — First Name","type":"text","required":false,"synonyms":["mother first name","pangalan ng ina","mother","nanay","ina"]},
  {"key":"mother_middle","label":"Mother — Middle Name","type":"text","required":false,"synonyms":["mother middle name"]},
  {"key":"bren","label":"Birth Reference No. (BReN, if known)","type":"text","required":false,"synonyms":["bren","birth reference","reference number"]},
  {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin","gagamitin"]},
  {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya","number of copies"]}
]$json$::jsonb
where code = 'psa_birth';

-- CENOMAR asks for the same owner + parent details as the birth certificate.
update services set form_fields = (select form_fields from services where code = 'psa_birth')
where code = 'cenomar';

update services set form_fields = $json$[
  {"key":"husband_last","label":"Husband — Last Name","type":"text","required":true,"synonyms":["husband last name","apelyido ng lalaki","groom last name"]},
  {"key":"husband_first","label":"Husband — First Name","type":"text","required":true,"synonyms":["husband first name","husband","groom","asawang lalaki","lalaki"]},
  {"key":"husband_middle","label":"Husband — Middle Name","type":"text","required":false,"synonyms":["husband middle name"]},
  {"key":"wife_last","label":"Wife — Maiden Last Name","type":"text","required":true,"synonyms":["wife last name","apelyido ng babae","bride last name","maiden name"]},
  {"key":"wife_first","label":"Wife — First Name","type":"text","required":true,"synonyms":["wife first name","wife","bride","asawang babae","babae"]},
  {"key":"wife_middle","label":"Wife — Middle Name","type":"text","required":false,"synonyms":["wife middle name"]},
  {"key":"date_of_event","label":"Date of Marriage","type":"date","required":true,"synonyms":["date of marriage","kasal","wedding date","petsa ng kasal"]},
  {"key":"marriage_city","label":"Place of Marriage — City / Municipality","type":"text","required":true,"synonyms":["place of marriage","lugar ng kasal","city","municipality"]},
  {"key":"marriage_province","label":"Place of Marriage — Province","type":"text","required":false,"synonyms":["province","probinsya"]},
  {"key":"marriage_country","label":"Country (only if married abroad)","type":"text","required":false,"synonyms":["country","bansa"]},
  {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin"]},
  {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya"]}
]$json$::jsonb
where code = 'psa_marriage';

update services set form_fields = $json$[
  {"key":"last_name","label":"Deceased — Last Name","type":"text","required":true,"synonyms":["last name","apelyido","surname"]},
  {"key":"first_name","label":"Deceased — First Name","type":"text","required":true,"synonyms":["first name","pangalan","given name"]},
  {"key":"middle_name","label":"Deceased — Middle Name","type":"text","required":false,"synonyms":["middle name","gitnang pangalan"]},
  {"key":"sex","label":"Sex (Male/Female)","type":"text","required":false,"synonyms":["sex","gender","kasarian"]},
  {"key":"date_of_event","label":"Date of Death","type":"date","required":true,"synonyms":["date of death","namatay","death date","petsa ng kamatayan"]},
  {"key":"death_city","label":"Place of Death — City / Municipality","type":"text","required":true,"synonyms":["place of death","lugar ng kamatayan","city","municipality"]},
  {"key":"death_province","label":"Place of Death — Province","type":"text","required":false,"synonyms":["province","probinsya"]},
  {"key":"death_country","label":"Country (only if died abroad)","type":"text","required":false,"synonyms":["country","bansa"]},
  {"key":"bren","label":"Birth Reference No. (BReN, if known)","type":"text","required":false,"synonyms":["bren","birth reference"]},
  {"key":"purpose","label":"Purpose","type":"text","required":false,"synonyms":["purpose","layunin","gagamitin"]},
  {"key":"copies","label":"No. of Copies","type":"number","required":false,"synonyms":["copies","kopya"]}
]$json$::jsonb
where code = 'psa_death';

-- >>> 0013_public_orders.sql <<<
-- =============================================================================
-- 0013_public_orders.sql — customer self-service order form + phone OTP.
--
-- Customers open a public link, pick their documents, fill in the details and
-- delivery address, and (when the owner requires it) confirm their mobile
-- number with a one-time code before the order is created.
--
-- SECURITY POSTURE: this is the first public *write* path into the database.
-- Nothing here is granted to `anon`. Every public order operation goes through
-- a Next.js route handler using the service-role key, which rate-limits, mints
-- and checks the OTP, and writes the rows. The browser never touches these
-- tables, and the OTP code never leaves the server in plaintext.
-- =============================================================================

-- --- Where an order came from -------------------------------------------------
alter table orders
  add column if not exists source text not null default 'staff'
    check (source in ('staff', 'public'));

comment on column orders.source is
  'staff = encoded by staff from Messenger; public = submitted by the customer '
  'through the self-service form.';

create index if not exists orders_source_idx on orders (source);

-- --- OTP challenges -----------------------------------------------------------
-- One row per code issued. The code is stored only as a salted hash: a leak of
-- this table must not let anyone complete a verification.
create table if not exists otp_verifications (
  id           uuid primary key default gen_random_uuid(),
  phone        text not null,                    -- normalized 09XXXXXXXXX
  code_hash    text not null,
  salt         text not null,
  expires_at   timestamptz not null,
  attempts     int not null default 0,           -- wrong guesses so far
  verified_at  timestamptz,
  -- Opaque token handed back on success; the submit step must present it.
  token        text,
  token_used_at timestamptz,
  ip           text,
  created_at   timestamptz not null default now()
);
create index if not exists otp_phone_idx on otp_verifications (phone, created_at desc);
create index if not exists otp_token_idx on otp_verifications (token);

-- Housekeeping: nothing here is useful for long.
create or replace function purge_expired_otps() returns void
language sql as $$
  delete from otp_verifications where created_at < now() - interval '24 hours';
$$;

-- --- RLS: staff-only, like everything else ------------------------------------
-- The service-role key used by the public routes bypasses RLS; anon has no
-- policy here and no grants, so the browser cannot read or write OTP rows.
alter table otp_verifications enable row level security;

create policy otp_staff_read on otp_verifications
  for select using (is_staff());

revoke all on table otp_verifications from anon;

-- --- Settings -----------------------------------------------------------------
insert into app_settings (key, value) values
  ('public_orders_enabled', 'true'),
  ('otp_required', 'true')
on conflict (key) do nothing;

-- --- SMS template for the OTP itself ------------------------------------------
insert into notification_settings (event_key, enabled, template) values
  ('otp', true,
   'Your DocuAssist PH confirmation code is {code}. It expires in 10 minutes. Do not share this code with anyone.')
on conflict (event_key) do nothing;

-- >>> 0014_staff_active.sql <<<
-- =============================================================================
-- 0014_staff_active.sql — deactivate staff instead of deleting them.
--
-- staff_users rows are referenced by order_status_history.changed_by, so a
-- departed staff member cannot simply be deleted without either failing on the
-- foreign key or erasing who did what. `active` revokes their access while
-- leaving the audit trail intact.
-- =============================================================================
alter table staff_users
  add column if not exists active boolean not null default true;

comment on column staff_users.active is
  'false = access revoked. The row stays so order history keeps attributing '
  'their past actions to them.';

create index if not exists staff_users_active_idx on staff_users (active);

-- is_staff()/is_admin() gate RLS on every table, so an inactive account must
-- fail them too — not just the UI.
create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from staff_users where id = auth.uid() and active
  );
$$;

create or replace function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from staff_users where id = auth.uid() and active and role = 'admin'
  );
$$;

-- >>> 0015_pasted_details.sql <<<
-- Staff intake no longer parses the customer's Messenger reply into fields.
-- Staff paste the reply as-is and it is kept verbatim on the item, so nothing
-- is lost to a parser guessing wrong. The structured form_details stay for the
-- printable PSA forms: customer-submitted orders fill them directly, and staff
-- fill them on the order when they are about to print.
alter table order_items
  add column if not exists pasted_details text;

comment on column order_items.pasted_details is
  'Customer''s filled-out form, pasted verbatim by staff from Messenger.';

-- >>> 0016_messenger_pages.sql <<<
-- =============================================================================
-- 0016_messenger_pages.sql — more than one Facebook page.
--
-- The business runs separate pages for different lines of work (the VA who
-- handles TIN and PhilHealth IDs answers on her own page). A tracking link that
-- always points at the main page sends those customers to staff who can't help
-- them, so the page is now chosen per order by whoever encodes it.
--
-- Each staff member gets a default page, so the VA's orders carry hers without
-- her having to remember; the picker on the order still overrides it.
-- =============================================================================

create table if not exists messenger_pages (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  url         text not null,
  active      boolean not null default true,
  is_default  boolean not null default false,
  created_at  timestamptz not null default now()
);

-- Exactly one default. A partial unique index makes a second one impossible
-- rather than merely discouraged.
create unique index if not exists messenger_pages_one_default
  on messenger_pages (is_default) where is_default;

alter table orders
  add column if not exists messenger_page_id uuid
    references messenger_pages(id) on delete set null;

alter table staff_users
  add column if not exists default_messenger_page_id uuid
    references messenger_pages(id) on delete set null;

-- Staff-only, like every other table. The public reaches page URLs only
-- through the whitelisted tracking RPCs below.
alter table messenger_pages enable row level security;
drop policy if exists messenger_pages_staff_all on messenger_pages;
create policy messenger_pages_staff_all on messenger_pages
  for all using (is_staff()) with check (is_staff());

-- Carry the existing single link over as the default page so nothing changes
-- for orders that were created before this.
insert into messenger_pages (name, url, is_default)
select
  coalesce((select value from app_settings where key = 'business_name'), 'DocuAssist PH'),
  value,
  true
from app_settings
where key = 'messenger_url'
  and coalesce(value, '') <> ''
  and not exists (select 1 from messenger_pages);

-- -----------------------------------------------------------------------------
-- Resolve the page a tracking link should point at: the order's own page, else
-- the default page, else the legacy app_settings value. One place, so the
-- tracking page and the order screen can never disagree.
-- -----------------------------------------------------------------------------
create or replace function public.resolve_messenger_page(p_page_id uuid)
returns json
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select json_build_object('name', name, 'url', url)
       from messenger_pages where id = p_page_id and active),
    (select json_build_object('name', name, 'url', url)
       from messenger_pages where is_default and active),
    (select json_build_object(
              'name', coalesce((select value from app_settings where key = 'business_name'), 'DocuAssist PH'),
              'url', value)
       from app_settings where key = 'messenger_url' and coalesce(value, '') <> '')
  );
$$;

revoke all on function public.resolve_messenger_page(uuid) from public;
-- Not granted to anon: it is only ever called from inside the RPCs below,
-- which run as definer. Anon has no way to enumerate pages by id.
grant execute on function public.resolve_messenger_page(uuid) to service_role;

-- The public business info now resolves through the same helper.
create or replace function public.get_public_business_info()
returns json
language sql
stable
security definer
set search_path = public
as $$
  select json_build_object(
    'business_name', coalesce((select value from app_settings where key = 'business_name'), 'DocuAssist PH'),
    'messenger_url', (select resolve_messenger_page(null) ->> 'url'),
    'logo_url', nullif((select value from app_settings where key = 'logo_url'), '')
  );
$$;

revoke all on function public.get_public_business_info() from public;
grant execute on function public.get_public_business_info() to anon, authenticated, service_role;

-- >>> 0017_tracking_messenger.sql <<<
-- =============================================================================
-- 0017_tracking_messenger.sql — the tracking page now points at the Facebook
-- page chosen on the order (0016), not one global link. Same whitelist as
-- 0004 otherwise: this only adds the resolved page name + url, which is public
-- branding, never customer data.
-- =============================================================================

create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;               -- caller renders the friendly not-found screen
  end if;

  select * into st from order_statuses where code = o.status;

  -- First name only (never the full name). §13
  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  -- Service display names only (never form_details / document contents). §13
  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  -- Courier block only when courier info exists (§7: hidden otherwise).
  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  -- Which Facebook page this customer should message. Set per order, because
  -- different lines of work are answered by different pages.
  messenger_json := resolve_messenger_page(o.messenger_page_id);

  -- History: status + date + event type/attempt/note. Notes here are staff
  -- transition notes and failed-attempt reasons — customer-safe per §7 (which
  -- explicitly shows failure reasons). PII lives on other tables, never here.
  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id;

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;

-- Anon may execute ONLY this function. No table grants to anon anywhere.
revoke all on function public.get_tracking_info(text) from public;
grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0018_staff_service_scope.sql <<<
-- =============================================================================
-- 0018_staff_service_scope.sql — limit a staff member to certain documents.
--
-- The VA who handles TIN and PhilHealth IDs has no business reading PSA birth
-- certificate applications: those carry parents' names, birthplaces and home
-- addresses. Hiding rows in the UI would not be a limit — anyone can read the
-- network tab — so the restriction lives in RLS and the app inherits it.
--
-- No rows in staff_services = no restriction. That keeps every existing account
-- working exactly as before, and makes "all documents" the deliberate default
-- rather than something you can fall into by forgetting to configure it.
-- =============================================================================

create table if not exists staff_services (
  staff_id   uuid not null references staff_users(id) on delete cascade,
  service_id uuid not null references services(id)    on delete cascade,
  primary key (staff_id, service_id)
);
create index if not exists staff_services_staff_idx on staff_services (staff_id);
create index if not exists order_items_service_idx  on order_items (service_id);

-- --- Helpers ----------------------------------------------------------------
-- SECURITY DEFINER so they read staff_services and order_items without
-- re-entering the policies that call them.

create or replace function staff_is_scoped() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from staff_services where staff_id = auth.uid());
$$;

create or replace function staff_can_see_order(p_order uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin()
      or not staff_is_scoped()
      or exists (
           select 1
             from order_items oi
             join staff_services ss
               on ss.service_id = oi.service_id
              and ss.staff_id = auth.uid()
            where oi.order_id = p_order
         )
      -- An order exists for a moment before its items are inserted, and the
      -- INSERT ... RETURNING that creates it needs to read it back. An order
      -- with no items yet is therefore visible; it stops being so as soon as
      -- the first item lands.
      or not exists (select 1 from order_items where order_id = p_order);
$$;

create or replace function staff_can_use_service(p_service uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin()
      or not staff_is_scoped()
      or exists (
           select 1 from staff_services
            where staff_id = auth.uid() and service_id = p_service
         );
$$;

create or replace function staff_can_see_customer(p_customer uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin()
      or not staff_is_scoped()
      or exists (
           select 1 from orders o
            where o.customer_id = p_customer and staff_can_see_order(o.id)
         )
      -- Same reason as above: a customer is created one statement before their
      -- first order, and that insert reads the new row back.
      or not exists (select 1 from orders where customer_id = p_customer);
$$;

grant execute on function staff_is_scoped() to authenticated;
grant execute on function staff_can_see_order(uuid) to authenticated;
grant execute on function staff_can_use_service(uuid) to authenticated;
grant execute on function staff_can_see_customer(uuid) to authenticated;

-- --- staff_services: staff read their own, admins manage all -----------------
alter table staff_services enable row level security;
drop policy if exists staff_services_read on staff_services;
drop policy if exists staff_services_admin_write on staff_services;
create policy staff_services_read on staff_services
  for select using (staff_id = auth.uid() or is_admin());
create policy staff_services_admin_write on staff_services
  for all using (is_admin()) with check (is_admin());

-- --- Replace the blanket "any staff, everything" policies --------------------
-- Split by command: reads are scoped, writes stay open to any staff so intake
-- works, with order_items checked on insert so a scoped account cannot encode
-- a document it isn't allowed to see.

drop policy if exists orders_staff_all on orders;
create policy orders_staff_select on orders
  for select using (is_staff() and staff_can_see_order(id));
create policy orders_staff_insert on orders
  for insert with check (is_staff());
create policy orders_staff_update on orders
  for update using (is_staff() and staff_can_see_order(id))
  with check (is_staff());
create policy orders_staff_delete on orders
  for delete using (is_staff() and staff_can_see_order(id));

drop policy if exists order_items_staff_all on order_items;
create policy order_items_staff_select on order_items
  for select using (is_staff() and staff_can_see_order(order_id));
create policy order_items_staff_insert on order_items
  for insert with check (is_staff() and staff_can_use_service(service_id));
create policy order_items_staff_update on order_items
  for update using (is_staff() and staff_can_see_order(order_id))
  with check (is_staff() and staff_can_use_service(service_id));
create policy order_items_staff_delete on order_items
  for delete using (is_staff() and staff_can_see_order(order_id));

drop policy if exists osh_staff_all on order_status_history;
create policy osh_staff_select on order_status_history
  for select using (is_staff() and staff_can_see_order(order_id));
create policy osh_staff_insert on order_status_history
  for insert with check (is_staff());
create policy osh_staff_update on order_status_history
  for update using (is_staff() and staff_can_see_order(order_id))
  with check (is_staff());
create policy osh_staff_delete on order_status_history
  for delete using (is_staff() and staff_can_see_order(order_id));

drop policy if exists customers_staff_all on customers;
create policy customers_staff_select on customers
  for select using (is_staff() and staff_can_see_customer(id));
create policy customers_staff_insert on customers
  for insert with check (is_staff());
create policy customers_staff_update on customers
  for update using (is_staff() and staff_can_see_customer(id))
  with check (is_staff());
create policy customers_staff_delete on customers
  for delete using (is_staff() and staff_can_see_customer(id));

-- notifications_log carries the customer's number and the message body, so it
-- follows the same scope as the order it belongs to.
drop policy if exists notifications_log_staff_all on notifications_log;
create policy notifications_log_staff_select on notifications_log
  for select using (
    is_staff() and (order_id is null or staff_can_see_order(order_id))
  );
create policy notifications_log_staff_write on notifications_log
  for insert with check (is_staff());

-- >>> 0019_parsing_toggle.sql <<<
-- =============================================================================
-- 0019_parsing_toggle.sql — auto-fill (parsing) is opt-in, admin-controlled.
--
-- Tier 1 is rule-based and free, so it defaults ON. Tier 2 calls the Anthropic
-- API and costs money per parse, so it defaults OFF — nobody should discover
-- the AI fallback by way of a bill. Both are settings rather than env vars so
-- the admin can turn them off mid-day without a redeploy.
-- =============================================================================
insert into app_settings (key, value) values
  ('parsing_enabled',    'true'),
  ('parsing_ai_enabled', 'false')
on conflict (key) do nothing;

-- >>> 0020_full_name_synonyms.sql <<<
-- =============================================================================
-- 0020_full_name_synonyms.sql — customers write "Full Name:", not "First Name:".
-- Without these the owner's own name was the one field auto-fill missed, which
-- is the one that matters most on the form. The parser splits the matched value
-- across Last / First / Middle.
-- =============================================================================
update services
   set form_fields = (
     select jsonb_agg(
       case
         when f->>'key' = 'first_name' then
           jsonb_set(f, '{synonyms}',
             to_jsonb(array(
               select distinct e from unnest(
                 array(select jsonb_array_elements_text(coalesce(f->'synonyms','[]'::jsonb)))
                 || array['full name','buong pangalan','complete name','name of applicant','pangalan ng aplikante']
               ) e
             ))
           )
         else f
       end
       order by ord
     )
     from jsonb_array_elements(form_fields) with ordinality t(f, ord)
   )
 where form_fields @> '[{"key":"first_name"}]';

-- >>> 0021_parent_name_synonyms.sql <<<
-- =============================================================================
-- 0021_parent_name_synonyms.sql — the ways customers actually name the parents.
-- The parser splits whatever matches across Last / First / Middle, so these only
-- need to catch the wording; the three boxes are filled from one line.
-- =============================================================================
update services
   set form_fields = (
     select jsonb_agg(
       case
         when f->>'key' in ('father_first', 'mother_first') then
           jsonb_set(f, '{synonyms}',
             to_jsonb(array(
               select distinct e from unnest(
                 array(select jsonb_array_elements_text(coalesce(f->'synonyms','[]'::jsonb)))
                 || case f->>'key'
                      when 'father_first' then array[
                        'name of father','fathers name','father name',
                        'buong pangalan ng ama','pangalan ng tatay','tatay',
                        'ama','father full name']
                      else array[
                        'name of mother','mothers name','mother name',
                        'buong pangalan ng ina','pangalan ng nanay','nanay',
                        'ina','mother full name','mothers maiden name',
                        'maiden name ng ina']
                    end
               ) e
             ))
           )
         else f
       end
       order by ord
     )
     from jsonb_array_elements(form_fields) with ordinality t(f, ord)
   )
 where form_fields @> '[{"key":"father_first"}]'
    or form_fields @> '[{"key":"mother_first"}]';

-- >>> 0022_customer_tags.sql <<<
-- =============================================================================
-- 0022_customer_tags.sql — batch tags on customers.
--
-- PSA requests are filed in batches: a stack goes to the counter together and
-- comes back together. Staff need to find "everyone in the 30 Aug batch" days
-- later, to chase releases or answer "where is mine?" — and nothing on the
-- order carries that, because a batch is a decision staff make, not a status.
--
-- Tags are free-form so the business names its own batches ("Batch 30 Aug",
-- "Rush", "Walk-in"). Deleting a tag detaches it everywhere rather than being
-- blocked, so a mistyped tag can always be cleaned up.
-- =============================================================================

create table if not exists tags (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  -- One of a small palette, so a batch is recognisable at a glance on the board.
  color      text not null default 'slate',
  created_at timestamptz not null default now(),
  created_by uuid references staff_users(id) on delete set null
);

-- Case-insensitive uniqueness: "Batch 30 Aug" and "batch 30 aug" are the same
-- batch, and two of them would split the very list staff came here to get.
create unique index if not exists tags_name_unique on tags (lower(name));

create table if not exists customer_tags (
  customer_id uuid not null references customers(id) on delete cascade,
  tag_id      uuid not null references tags(id) on delete cascade,
  added_at    timestamptz not null default now(),
  added_by    uuid references staff_users(id) on delete set null,
  primary key (customer_id, tag_id)
);

create index if not exists customer_tags_tag_idx on customer_tags (tag_id);

-- --- RLS -------------------------------------------------------------------
-- Tag names themselves are not customer data — every staff member sees the
-- same list, or a scoped account could not pick the batch it is working on.
alter table tags enable row level security;
drop policy if exists tags_staff_all on tags;
create policy tags_staff_all on tags
  for all using (is_staff()) with check (is_staff());

-- The attachment IS customer data: which customers are in a batch tells a
-- scoped account about customers it may not see. Same scope as the customer.
alter table customer_tags enable row level security;
drop policy if exists customer_tags_staff_all on customer_tags;
drop policy if exists customer_tags_staff_select on customer_tags;
drop policy if exists customer_tags_staff_insert on customer_tags;
drop policy if exists customer_tags_staff_delete on customer_tags;
create policy customer_tags_staff_select on customer_tags
  for select using (is_staff() and staff_can_see_customer(customer_id));
create policy customer_tags_staff_insert on customer_tags
  for insert with check (is_staff() and staff_can_see_customer(customer_id));
create policy customer_tags_staff_delete on customer_tags
  for delete using (is_staff() and staff_can_see_customer(customer_id));

-- >>> 0023_peso_sign.sql <<<
-- =============================================================================
-- 0023_peso_sign.sql — one peso sign, not two.
--
-- The seeded copy wrote "₱{total}", but {total} is filled by peso(), which
-- already formats the amount with the sign. Customers were reading
-- "₱₱685.00" on the tracking page and in the COD reminders — the two places
-- where the amount matters most.
--
-- Only the literal sign in front of the token is removed; the amount and its
-- formatting are untouched.
-- =============================================================================

update order_statuses
   set public_helper = replace(public_helper, '₱{total}', '{total}')
 where public_helper like '%₱{total}%';

update notification_settings
   set template = replace(template, '₱{total}', '{total}')
 where template like '%₱{total}%';

-- >>> 0024_service_order.sql <<<
-- =============================================================================
-- 0024_service_order.sql — services in the order the business works in.
--
-- Alphabetical put CENOMAR before the birth certificate and PhilHealth second,
-- which is neither the order staff pick documents in nor the order customers
-- expect to see them. The business order is birth, CENOMAR, marriage, death,
-- then the IDs — busiest first, PSA documents together.
--
-- A column rather than a hardcoded list, so the order can be changed from
-- Settings when a new document is added instead of needing a deploy.
-- =============================================================================

alter table services
  add column if not exists sort_order int not null default 100;

update services set sort_order = 10 where code = 'psa_birth';
update services set sort_order = 20 where code = 'cenomar';
update services set sort_order = 30 where code = 'psa_marriage';
update services set sort_order = 40 where code = 'psa_death';
update services set sort_order = 50 where code = 'tin_id';
update services set sort_order = 60 where code = 'philhealth_id';

-- Anything added since (or by hand) lands after these, in name order, rather
-- than sharing 100 with an arbitrary tie-break.
update services
   set sort_order = 100 + row_number
  from (
    select id, (row_number() over (order by name)) * 10 as row_number
      from services
     where sort_order = 100
  ) ranked
 where services.id = ranked.id;

-- >>> 0025_staff_delete.sql <<<
-- =============================================================================
-- 0025_staff_delete.sql — let a staff account be removed without losing history.
--
-- order_status_history.changed_by pointed at staff_users with no delete rule,
-- so Postgres refused to remove anyone who had ever moved an order — which is
-- everyone who has done any work. Deactivating is right for someone who has
-- left; deleting is for the account created by mistake, and it needs to be
-- possible.
--
-- SET NULL rather than CASCADE: the history entry is a record of what happened
-- to the order and must survive the person. It simply stops naming them.
-- =============================================================================

alter table order_status_history
  drop constraint if exists order_status_history_changed_by_fkey;

alter table order_status_history
  add constraint order_status_history_changed_by_fkey
  foreign key (changed_by) references staff_users(id) on delete set null;

-- >>> 0026_order_created_by.sql <<<
-- =============================================================================
-- 0026_order_created_by.sql — who encoded this order.
--
-- With several people on the board, "who took this one?" was unanswerable
-- without opening the order and reading its history. It is the first question
-- asked when a customer follows up, or when an order looks wrong.
--
-- SET NULL, like every other reference to staff: the order outlives the
-- account, and a deleted staff member must not take orders with them. A null
-- reads as the customer's own submission through the order link, which is
-- exactly what `source = 'public'` already means.
-- =============================================================================

alter table orders
  add column if not exists created_by uuid
    references staff_users(id) on delete set null;

-- Backfill from the first thing that happened to each order. Every staff-made
-- order writes a status_change as it is created, so this recovers the encoder
-- for the whole history; customer-submitted orders have no staff behind them
-- and correctly stay null.
update orders o
   set created_by = first_event.changed_by
  from (
    select distinct on (order_id) order_id, changed_by
      from order_status_history
     where changed_by is not null
     order by order_id, created_at
  ) first_event
 where o.id = first_event.order_id
   and o.created_by is null;

create index if not exists orders_created_by_idx on orders (created_by);

-- >>> 0027_id_form_fields.sql <<<
-- =============================================================================
-- 0027_id_form_fields.sql — the fields TIN and PhilHealth actually ask for.
--
-- Both services carried a four-field placeholder (full name, birthdate,
-- existing number, address) left over from the initial seed. The real intake
-- forms ask for far more, and none of it could be parsed from a pasted reply
-- because the fields did not exist to parse into.
--
-- Labels are the business's own, and the synonyms are the Taglish a customer
-- actually types — APILYEDO, BDAY, BPLACE, CP #, "Apilyedo sa Dalaga pa".
-- The delivery block (receiver, phone, purok, barangay, city, province) is not
-- here: it belongs to the customer, not the document, and is already parsed
-- into their record.
-- =============================================================================

update services
   set form_fields = '[{"key": "tin_number", "label": "TIN ID #", "type": "text", "required": false, "synonyms": ["tin id", "tin id number", "tin id no", "tin no", "tin number", "tin", "existing tin"]}, {"key": "last_name", "label": "Last Name (Apilyedo)", "type": "text", "required": true, "synonyms": ["apilyedo", "apelyido", "apellido", "surname", "last name", "family name"]}, {"key": "first_name", "label": "First Name", "type": "text", "required": true, "synonyms": ["firstname", "first name", "pangalan", "given name"]}, {"key": "middle_name", "label": "Middle Name", "type": "text", "required": false, "synonyms": ["middlename", "middle name", "gitnang pangalan"]}, {"key": "birthdate", "label": "Birthday", "type": "date", "required": true, "synonyms": ["birthday", "bday", "birthdate", "date of birth", "dob", "kapanganakan"]}, {"key": "civil_status", "label": "Civil Status", "type": "text", "required": true, "synonyms": ["civil status", "cvil status", "status", "estado", "estado sibil"]}, {"key": "sex", "label": "Gender", "type": "text", "required": true, "synonyms": ["gender", "sex", "kasarian"]}, {"key": "contact_number", "label": "Contact #", "type": "text", "required": true, "synonyms": ["contact", "contact no", "contact number", "cp", "cp no", "cp number", "cellphone", "mobile"]}, {"key": "address_line", "label": "Complete Address", "type": "text", "required": true, "synonyms": ["complete address", "address", "tirahan", "home address", "residence"]}, {"key": "zip", "label": "ZIP code", "type": "text", "required": false, "synonyms": ["zipcode", "zip code", "zip", "postal code"]}]'::jsonb
 where code = 'tin_id';

update services
   set form_fields = '[{"key": "philhealth_number", "label": "PhilHealth #", "type": "text", "required": false, "synonyms": ["philhealth", "philhealth no", "philhealth number", "philhealth id", "pin", "philhealth pin"]}, {"key": "last_name", "label": "Last Name (Apilyedo)", "type": "text", "required": true, "synonyms": ["apilyedo", "apelyido", "apellido", "surname", "last name", "family name"]}, {"key": "first_name", "label": "First Name (Pangalan)", "type": "text", "required": true, "synonyms": ["pangalan", "first name", "firstname", "given name"]}, {"key": "middle_name", "label": "Middle Name", "type": "text", "required": false, "synonyms": ["middlename", "middle name", "gitnang pangalan"]}, {"key": "birthdate", "label": "Birthday", "type": "date", "required": true, "synonyms": ["bday", "birthday", "birthdate", "date of birth", "dob", "kapanganakan"]}, {"key": "birth_place", "label": "Place of Birth", "type": "text", "required": true, "synonyms": ["bplace", "birthplace", "place of birth", "lugar ng kapanganakan"]}, {"key": "sex", "label": "Sex", "type": "text", "required": true, "synonyms": ["sex", "gender", "kasarian"]}, {"key": "civil_status", "label": "Civil Status", "type": "text", "required": true, "synonyms": ["status", "civil status", "estado", "estado sibil"]}, {"key": "contact_number", "label": "Mobile Number (CP #)", "type": "text", "required": true, "synonyms": ["cp", "cp no", "cp number", "contact", "contact no", "contact number", "cellphone", "mobile"]}, {"key": "house_number", "label": "House #", "type": "text", "required": false, "synonyms": ["house", "house no", "house number", "blk", "block", "lot"]}, {"key": "subdivision", "label": "Subdivision", "type": "text", "required": false, "synonyms": ["subdivision", "subd", "village", "purok", "street"]}, {"key": "barangay", "label": "Barangay", "type": "text", "required": true, "synonyms": ["barangay", "brgy", "bgy", "baranggay"]}, {"key": "municipality", "label": "City / Municipality", "type": "text", "required": true, "synonyms": ["municipality", "city", "bayan", "town", "lungsod"]}, {"key": "zip", "label": "ZIP code", "type": "text", "required": false, "synonyms": ["zipcode", "zip code", "zip", "postal code"]}, {"key": "mother_last", "label": "Mother \u2014 Maiden Last Name", "type": "text", "required": true, "synonyms": ["apilyedo sa dalaga pa", "apelyido sa dalaga pa", "maiden last name", "mothers maiden last name", "mother last name"]}, {"key": "mother_first", "label": "Mother \u2014 First Name", "type": "text", "required": true, "synonyms": ["pangalan ng ina", "mother first name", "mothers first name"]}, {"key": "mother_middle", "label": "Mother \u2014 Middle Name", "type": "text", "required": false, "synonyms": ["mother middle name", "mothers middle name"]}]'::jsonb
 where code = 'philhealth_id';

-- >>> 0028_rts_cost.sql <<<
-- =============================================================================
-- 0028_rts_cost.sql — What a return actually costs (§11)
--
-- A returned parcel hurts twice, and the dashboard only showed one of them.
-- It showed the sale price the customer never paid — but the money already
-- spent getting the document to their door is gone whether or not they take
-- delivery, and that is the figure the owner budgets against.
--
--   Processing   205    paid to the PSA and the encoder, spent before shipping
--   Shipping     105    the courier bills for the trip out and the trip back
--   Commission    33    the agent's cut, already earned on the booking
--   Ad cost      100    what it cost to win this order in the first place
--   ------------------
--   Total        443    per document, not per order
--
-- Per DOCUMENT: an order for three certificates burns three lots of the above,
-- so the cost follows order_items.quantity rather than the order count.
--
-- The four parts live in app_settings because they are business inputs that
-- move — the courier raises its rate, an ad campaign gets cheaper — and none
-- of that should need a deploy.
-- =============================================================================

insert into app_settings (key, value) values
  ('rts_cost_processing', '205'),
  ('rts_cost_shipping',   '105'),
  ('rts_cost_commission',  '33'),
  ('rts_cost_ad',         '100')
on conflict (key) do nothing;

-- --- The per-document cost, read from settings --------------------------------
-- Anything unset or unparseable counts as zero rather than failing the whole
-- dashboard: a blank box in Settings must not blank out the sales figures.
create or replace function public.rts_cost_per_doc()
returns numeric
language sql
stable
as $$
  select coalesce(sum(
           case when value ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                then value::numeric else 0 end
         ), 0)
    from app_settings
   where key in ('rts_cost_processing', 'rts_cost_shipping',
                 'rts_cost_commission', 'rts_cost_ad');
$$;

-- --- Headline totals ----------------------------------------------------------
-- rts_amount stays the revenue that never arrived, because Net sales is a
-- revenue figure and must keep subtracting the full sale price. rts_loss_amount
-- is the new one: cash actually spent on parcels that came back.
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where created_at::date between p_from and p_to
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
  ),
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'returned'
       and returned_at::date between p_from and p_to
  ),
  -- Documents, not orders: one return of three certificates costs three times.
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status = 'returned'
       and o.returned_at::date between p_from and p_to
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
  ),
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    -- Net = Booked − Returns − Cancellations (§11). Revenue only.
    'net_amount', (select amt from booked)
                  - (select amt from returned)
                  - (select amt from cancelled),
    -- What is left once the money already sunk into the returns is taken out.
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select amt from cancelled)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$$;

-- --- Per-service breakdown ----------------------------------------------------
-- Which document line is bleeding: the quantity is on the item, so the cost of
-- a return lands on the service that was actually in the parcel.
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at, o.returned_at,
           oi.quantity,
           (oi.price_at_order * oi.quantity) as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$$;

-- --- Per-courier breakdown ----------------------------------------------------
-- The courier that returns most parcels is the one costing the most money, so
-- the loss belongs beside its RTS rate.
create or replace function public.sales_by_courier(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc)
  select coalesce(json_agg(json_build_object(
           'courier_name', name,
           'shipped_count', shipped,
           'returned_count', returned,
           'rts_amount', rts_amount,
           'rts_docs', rts_docs,
           'rts_loss_amount', rts_docs * (select per_doc from cost),
           'rts_rate', case when shipped = 0 then 0
                            else round(returned::numeric * 100 / shipped, 1) end
         ) order by shipped desc), '[]'::json)
    from (
      select c.name,
             count(o.id) as shipped,
             count(o.id) filter (where o.status = 'returned') as returned,
             coalesce(sum(o.total_amount) filter (where o.status = 'returned'), 0) as rts_amount,
             coalesce((
               select sum(oi.quantity)
                 from order_items oi
                 join orders o2 on o2.id = oi.order_id
                where o2.courier_id = c.id
                  and o2.status = 'returned'
                  and o2.shipped_at is not null
                  and o2.shipped_at::date between p_from and p_to
             ), 0) as rts_docs
        from couriers c
        join orders o on o.courier_id = c.id
       where o.shipped_at is not null
         and o.shipped_at::date between p_from and p_to
       group by c.id, c.name
    ) t;
$$;

-- --- The returned orders themselves -------------------------------------------
-- The per-order "Lost" column showed the sale price, which is not what left the
-- account. Each row now carries its own document count and the cash behind it.
create or replace function public.returned_orders(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc)
  select coalesce(json_agg(json_build_object(
           'order_id', o.id,
           'tracking_code', o.tracking_code,
           'customer_name', cu.full_name,
           'city', cu.city,
           'courier_name', c.name,
           'total_amount', o.total_amount,
           'docs', coalesce(d.docs, 0),
           'loss_amount', coalesce(d.docs, 0) * (select per_doc from cost),
           'delivery_attempts', o.delivery_attempts,
           'return_reason', o.return_reason,
           'returned_at', o.returned_at
         ) order by o.returned_at desc), '[]'::json)
    from orders o
    join customers cu on cu.id = o.customer_id
    left join couriers c on c.id = o.courier_id
    left join lateral (
      select sum(oi.quantity) docs from order_items oi where oi.order_id = o.id
    ) d on true
   where o.status = 'returned'
     and o.returned_at::date between p_from and p_to;
$$;

revoke all on function public.rts_cost_per_doc() from public;
grant execute on function public.rts_cost_per_doc() to authenticated;

-- >>> 0029_supplier_role.sql <<<
-- =============================================================================
-- 0029_supplier_role.sql — an account for the people who process the IDs (§5)
--
-- TIN and PhilHealth are handled by an outside supplier. They need the
-- applicant's details to do the work and a way to say "this one is started",
-- and nothing else — above all not the price the customer is charged, which is
-- the margin being negotiated with them.
--
-- Hiding the price in the UI would not be a limit: the anon key is in the
-- browser bundle and PostgREST is a public endpoint, so anyone who can log in
-- can query orders.total_amount directly. The restriction therefore has to be
-- in the database.
--
-- RLS cannot hide a column, only a row. So a supplier is given no read on any
-- data table at all, and everything they see arrives through two SECURITY
-- DEFINER functions that name the columns they may have. is_staff() is the one
-- place that changes: every policy in the schema is written in terms of it, so
-- excluding suppliers there closes every table at once and no future policy can
-- forget to.
-- =============================================================================

alter table staff_users drop constraint if exists staff_users_role_check;
alter table staff_users add constraint staff_users_role_check
  check (role in ('admin', 'staff', 'supplier'));

-- --- The one gate ------------------------------------------------------------
create or replace function is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from staff_users
     where id = auth.uid() and active and role in ('admin', 'staff')
  );
$$;

create or replace function is_supplier() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from staff_users
     where id = auth.uid() and active and role = 'supplier'
  );
$$;

grant execute on function is_supplier() to authenticated;

-- --- Which orders are this supplier's ----------------------------------------
-- The same staff_services scope the staff accounts use, so the admin ticks
-- "TIN ID" and "PhilHealth ID" on the account and nothing else is theirs. A
-- supplier with no documents ticked gets nothing, rather than everything:
-- the open default that is right for staff is the wrong way round here.
create or replace function supplier_can_see_order(p_order uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
           select 1
             from order_items oi
             join staff_services ss
               on ss.service_id = oi.service_id
              and ss.staff_id = auth.uid()
            where oi.order_id = p_order
         );
$$;

grant execute on function supplier_can_see_order(uuid) to authenticated;

-- --- What the supplier sees --------------------------------------------------
-- Every column is named here on purpose. total_amount, price_at_order and
-- services.price are absent, and a column added to orders later cannot appear
-- in this list by accident.
create or replace function supplier_queue()
returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(row order by (row->>'created_at')), '[]'::json)
    from (
      select json_build_object(
        'order_id',        o.id,
        'tracking_code',   o.tracking_code,
        'status',          o.status,
        'created_at',      o.created_at,
        'customer_name',   cu.full_name,
        'phone',           cu.phone,
        'messenger_name',  cu.messenger_name,
        'address_line',    cu.address_line,
        'barangay',        cu.barangay,
        'city',            cu.city,
        'province',        cu.province,
        'zip',             cu.zip,
        'items', (
          select coalesce(json_agg(json_build_object(
                   'item_id',      oi.id,
                   'service_name', s.name,
                   'service_code', s.code,
                   'quantity',     oi.quantity,
                   'form_fields',  s.form_fields,
                   'form_details', oi.form_details,
                   'pasted_details', oi.pasted_details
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
       -- Waiting to be started, and started but not yet handed back. It leaves
       -- the list when the owner marks it Released, which is what they do when
       -- the finished IDs arrive.
       and o.status in ('details_received', 'processing')
    ) t;
$$;

revoke all on function supplier_queue() from public;
grant execute on function supplier_queue() to authenticated;

-- --- The only thing a supplier may change ------------------------------------
-- Details Received -> Processing, and nothing else. Released onwards is the
-- owner's to record, because it means the finished IDs are physically back.
create or replace function supplier_start_processing(p_order uuid)
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  v_status text;
begin
  if not is_supplier() then
    raise exception 'Only a supplier account can start processing here.';
  end if;
  if not supplier_can_see_order(p_order) then
    raise exception 'That order is not one of yours.';
  end if;

  select status into v_status from orders where id = p_order for update;
  if v_status is null then
    raise exception 'That order no longer exists.';
  end if;
  if v_status = 'processing' then
    return 'processing';           -- already started; a second press is not an error
  end if;
  if v_status <> 'details_received' then
    raise exception 'Only an order at Details Received can be started. This one is at %.', v_status;
  end if;

  update orders set status = 'processing' where id = p_order;
  insert into order_status_history (order_id, status, event_type, note, changed_by)
  values (p_order, 'processing', 'status_change', 'Started by the supplier', auth.uid());

  return 'processing';
end;
$$;

revoke all on function supplier_start_processing(uuid) from public;
grant execute on function supplier_start_processing(uuid) to authenticated;

-- >>> 0030_requirement_files.sql <<<
-- =============================================================================
-- 0030_requirement_files.sql — the papers that come with an ID application (§5)
--
-- A TIN or PhilHealth application is not just a form: the applicant has to send
-- a valid ID, sometimes a birth certificate. Those arrive as photos in
-- Messenger, and until now the only place to keep them was the chat thread —
-- so the supplier had to be sent them again by hand for every order.
--
-- Optional, always: an order is complete without them. This records what was
-- attached, never that something is missing.
--
-- The files themselves live in a PRIVATE storage bucket. Nothing is served from
-- a public URL: every view goes through a short-lived signed link minted after
-- the caller's access to the order has been checked, because these are a
-- customer's identity documents and a guessable public URL would be a leak
-- that never expires.
-- =============================================================================

create table if not exists order_item_files (
  id            uuid primary key default gen_random_uuid(),
  order_item_id uuid not null references order_items(id) on delete cascade,
  -- Path inside the private bucket. The row is the index; deleting it is what
  -- the app treats as deleting the file.
  storage_path  text not null unique,
  file_name     text not null,
  mime_type     text,
  size_bytes    bigint,
  uploaded_by   uuid references staff_users(id) on delete set null,
  created_at    timestamptz not null default now()
);

create index if not exists order_item_files_item_idx
  on order_item_files (order_item_id, created_at);

alter table order_item_files enable row level security;

-- Same scope as the order the file belongs to: an account limited to certain
-- documents cannot reach the identity papers attached to the others.
create policy order_item_files_staff_select on order_item_files
  for select using (
    is_staff() and exists (
      select 1 from order_items oi
       where oi.id = order_item_id and staff_can_see_order(oi.order_id)
    )
  );
create policy order_item_files_staff_insert on order_item_files
  for insert with check (
    is_staff() and exists (
      select 1 from order_items oi
       where oi.id = order_item_id and staff_can_see_order(oi.order_id)
    )
  );
create policy order_item_files_staff_delete on order_item_files
  for delete using (
    is_staff() and exists (
      select 1 from order_items oi
       where oi.id = order_item_id and staff_can_see_order(oi.order_id)
    )
  );

-- --- The supplier's copy ------------------------------------------------------
-- They are the reason this exists: the requirements have to travel with the
-- job. Same shape as everything else they get — through the function, never
-- from the table, so no price can ride along.
create or replace function supplier_queue()
returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(row order by (row->>'created_at')), '[]'::json)
    from (
      select json_build_object(
        'order_id',        o.id,
        'tracking_code',   o.tracking_code,
        'status',          o.status,
        'created_at',      o.created_at,
        'customer_name',   cu.full_name,
        'phone',           cu.phone,
        'messenger_name',  cu.messenger_name,
        'address_line',    cu.address_line,
        'barangay',        cu.barangay,
        'city',            cu.city,
        'province',        cu.province,
        'zip',             cu.zip,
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
                              'id',         f.id,
                              'file_name',  f.file_name,
                              'mime_type',  f.mime_type,
                              'size_bytes', f.size_bytes
                            ) order by f.created_at), '[]'::json)
                       from order_item_files f
                      where f.order_item_id = oi.id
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
       and o.status in ('details_received', 'processing')
    ) t;
$$;

revoke all on function supplier_queue() from public;
grant execute on function supplier_queue() to authenticated;

-- Answers "may this caller open this file?" for a supplier, whose access is
-- never expressed as a table read. The app asks before minting a signed link.
create or replace function supplier_can_see_file(p_file uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select is_supplier() and exists (
    select 1
      from order_item_files f
      join order_items oi on oi.id = f.order_item_id
     where f.id = p_file and supplier_can_see_order(oi.order_id)
  );
$$;

grant execute on function supplier_can_see_file(uuid) to authenticated;

-- >>> 0031_delays.sql <<<
-- =============================================================================
-- 0031_delays.sql — jobs that are taking too long, and saying so (§7, §11)
--
-- An ID application sits with the supplier for a fortnight and nobody notices
-- until the customer asks. Three things fix that:
--
--   1. Age. status_since already records when an order entered its current
--      stage, so how long it has been with the supplier is a subtraction, not
--      a new column. A week is worth a look; a fortnight needs chasing.
--   2. A reason. The supplier marks a job delayed and says why, with a photo
--      of the queue slip or the office notice if they have one.
--   3. Telling the customer. The reason reaches the tracking page, so the
--      person waiting learns it from the page rather than from asking twice.
--
-- What the supplier types here is shown to the customer verbatim. That is the
-- point — they are the one who knows why — but it is worth knowing that is how
-- it works.
-- =============================================================================

alter table orders add column if not exists delayed_at   timestamptz;
alter table orders add column if not exists delay_reason text;

-- A delay belongs to the stage it happened in. Once the order moves on, the
-- reason is history: leaving it set would keep telling the customer their
-- finished document is held up.
create or replace function orders_clear_delay() returns trigger
language plpgsql as $$
begin
  if new.status is distinct from old.status and old.status = 'processing' then
    new.delayed_at := null;
    new.delay_reason := null;
  end if;
  return new;
end;
$$;

drop trigger if exists orders_clear_delay on orders;
create trigger orders_clear_delay
  before update on orders
  for each row execute function orders_clear_delay();

-- --- The photo that goes with a delay ---------------------------------------
-- Kept apart from order_item_files: that table hangs off one document because
-- a requirement belongs to one application. A delay is the whole order's.
create table if not exists order_delay_files (
  id           uuid primary key default gen_random_uuid(),
  order_id     uuid not null references orders(id) on delete cascade,
  storage_path text not null unique,
  file_name    text not null,
  mime_type    text,
  size_bytes   bigint,
  uploaded_by  uuid references staff_users(id) on delete set null,
  created_at   timestamptz not null default now()
);
create index if not exists order_delay_files_order_idx
  on order_delay_files (order_id, created_at);

alter table order_delay_files enable row level security;

create policy order_delay_files_staff_select on order_delay_files
  for select using (is_staff() and staff_can_see_order(order_id));
create policy order_delay_files_staff_insert on order_delay_files
  for insert with check (is_staff() and staff_can_see_order(order_id));
create policy order_delay_files_staff_delete on order_delay_files
  for delete using (is_staff() and staff_can_see_order(order_id));

-- The supplier reads no table, so their access is a question the app asks.
create or replace function supplier_can_see_delay_file(p_file uuid)
returns boolean
language sql stable security definer set search_path = public as $$
  select is_supplier() and exists (
    select 1 from order_delay_files f
     where f.id = p_file and supplier_can_see_order(f.order_id)
  );
$$;
grant execute on function supplier_can_see_delay_file(uuid) to authenticated;

-- --- The supplier says why ---------------------------------------------------
-- Only while the job is actually with them. An empty reason lifts the flag,
-- which is how they say "moving again" without needing a second button.
create or replace function supplier_mark_delayed(p_order uuid, p_reason text)
returns text
language plpgsql volatile security definer set search_path = public as $$
declare
  v_status text;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  if not is_supplier() then
    raise exception 'Only a supplier account can flag a delay here.';
  end if;
  if not supplier_can_see_order(p_order) then
    raise exception 'That order is not one of yours.';
  end if;

  select status into v_status from orders where id = p_order for update;
  if v_status is null then
    raise exception 'That order no longer exists.';
  end if;
  if v_status <> 'processing' then
    raise exception 'Only a job you are processing can be flagged. This one is at %.', v_status;
  end if;
  if v_reason is not null and length(v_reason) > 300 then
    raise exception 'Keep the reason under 300 characters — the customer reads it.';
  end if;

  update orders
     set delayed_at   = case when v_reason is null then null else coalesce(delayed_at, now()) end,
         delay_reason = v_reason
   where id = p_order;

  insert into order_status_history (order_id, status, event_type, note, changed_by)
  values (p_order, 'processing', 'note',
          case when v_reason is null then 'Supplier: delay cleared'
               else 'Supplier flagged a delay: ' || v_reason end,
          auth.uid());

  return coalesce(v_reason, '');
end;
$$;

revoke all on function supplier_mark_delayed(uuid, text) from public;
grant execute on function supplier_mark_delayed(uuid, text) to authenticated;

-- --- The supplier's queue, now carrying the clock and the flag ---------------
create or replace function supplier_queue()
returns json
language sql stable security definer set search_path = public as $$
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
        'customer_name',   cu.full_name,
        'phone',           cu.phone,
        'messenger_name',  cu.messenger_name,
        'address_line',    cu.address_line,
        'barangay',        cu.barangay,
        'city',            cu.city,
        'province',        cu.province,
        'zip',             cu.zip,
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
       and o.status in ('details_received', 'processing')
    ) t;
$$;

revoke all on function supplier_queue() from public;
grant execute on function supplier_queue() to authenticated;

-- --- What the customer is told ----------------------------------------------
-- Two fields added to the whitelist, and nothing else: whether the job is held
-- up and the reason for it. Not who flagged it, not the photo, not the clock —
-- an order simply being slow is not something to announce.
create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id;

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;

grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0032_delay_note_event.sql <<<
-- =============================================================================
-- 0032_delay_note_event.sql — record a delay in the order's history (§11)
--
-- 0031 wrote the supplier's delay into order_status_history so the office can
-- see when it was flagged and how the reason changed. It used a new event_type
-- the table's own check constraint does not allow, so the insert failed and
-- took the whole flag with it.
--
-- A delay is genuinely not a status change: the order is still Processing. So
-- the event type is added rather than the note being dressed up as one.
-- =============================================================================

alter table order_status_history
  drop constraint if exists order_status_history_event_type_check;
alter table order_status_history
  add constraint order_status_history_event_type_check
  check (event_type in ('status_change', 'failed_attempt',
                        'backward_correction', 'note'));

-- The customer already gets the delay as its own banner, from delay_reason.
-- Repeating it in the timeline would say the same thing twice, so notes stay
-- on the office's side of the whitelist.
create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id
     and h.event_type <> 'note';

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;

grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0033_booked_excludes_cancelled.sql <<<
-- =============================================================================
-- 0033_booked_excludes_cancelled.sql — a cancelled order was never a sale (§11)
--
-- Booked counted every order encoded, cancelled ones included, and Net sales
-- took them off again at the bottom. So the headline figure was always higher
-- than anything that could be collected, and the two tiles disagreed by the
-- value of the cancellations.
--
-- Booked now means orders that are still live. Net sales therefore stops
-- subtracting cancellations — they are already gone — and subtracts only the
-- returns, which were real sales that came back.
--
-- cancelled_amount and cancelled_count stay in the payload: knowing what was
-- called off is worth having, it just is not revenue.
-- =============================================================================

create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
  ),
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'returned'
       and returned_at::date between p_from and p_to
  ),
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status = 'returned'
       and o.returned_at::date between p_from and p_to
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
  ),
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    -- Net = Booked − Returns. Cancellations are already out of Booked.
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$$;

-- The monthly bars are the same figure over time, so they follow the same rule
-- — otherwise the chart and the tile above it would disagree.
create or replace function public.sales_monthly(p_months integer default 6)
returns json
language plpgsql
stable
as $$
begin
  if not is_admin() then
    raise exception 'Sales reporting is restricted to admin users.'
      using errcode = 'insufficient_privilege';
  end if;

  return (
    with months as (
      select date_trunc('month', (current_date - (n || ' months')::interval))::date m
        from generate_series(p_months - 1, 0, -1) n
    )
    select coalesce(json_agg(json_build_object(
             'month', to_char(m.m, 'YYYY-MM'),
             'label', to_char(m.m, 'Mon'),
             'booked', coalesce((
               select sum(o.total_amount) from orders o
                where date_trunc('month', o.created_at)::date = m.m
                  and o.status <> 'cancelled'), 0),
             'collected', coalesce((
               select sum(o.total_amount) from orders o
                where o.status = 'delivered' and o.payment_status = 'paid'
                  and date_trunc('month', o.delivered_at)::date = m.m), 0)
           ) order by m.m), '[]'::json)
      from months m
  );
end;
$$;

-- And the per-service table, so "which document earns the most" is not skewed
-- by orders nobody paid for.
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at, o.returned_at,
           oi.quantity,
           (oi.price_at_order * oi.quantity) as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$$;

-- >>> 0034_name_check_ack.sql <<<
-- =============================================================================
-- 0034_name_check_ack.sql — accepting the parents'-surname warning (§5)
--
-- The rule says a child carries the father's last name and the mother's maiden
-- name in the middle. It is right often enough to be worth checking, and wrong
-- in one case that is common here: when the parents are not married the child
-- is registered under the mother's surname even though the father is named on
-- the certificate. Adoption and corrected entries do the same thing.
--
-- Until now the only answer was to save anyway and meet the warning again on
-- the next visit — and, since the board started listing these so they could be
-- worked through one by one, to meet it there for good. So the office can now
-- accept a warning and say why.
--
-- The acceptance is pinned to the names it was given for. ack_key holds those
-- five names, normalised; the application compares it to the names as they are
-- now, and an acceptance whose key no longer matches simply stops applying. A
-- name edited after an acceptance is therefore checked again like any other,
-- with no trigger to keep in step.
-- =============================================================================

alter table order_items
  add column if not exists name_check_ack_key    text,
  add column if not exists name_check_ack_reason text,
  add column if not exists name_check_ack_at     timestamptz,
  add column if not exists name_check_ack_by     uuid references staff_users(id);

comment on column order_items.name_check_ack_key is
  'The five parent/child names, normalised, that the acceptance was given for. '
  'The warning returns as soon as any of them changes.';
comment on column order_items.name_check_ack_reason is
  'Why the names are right despite the rule — shown on the order and the board.';

-- >>> 0035_order_discount.sql <<<
-- =============================================================================
-- 0035_order_discount.sql — a discount on an order (§8 money)
--
-- Regulars ask for one, and until now the only way to give it was to edit the
-- price on the document itself — which quietly rewrites what that document
-- costs on this order, so the per-service report then says the PSA birth
-- certificate earns ₱585 sometimes and ₱685 other times with nothing to say
-- why.
--
-- So the discount is its own figure on the order, with a reason beside it.
-- total_amount stays what it has always been — what the customer pays — since
-- every read path already trusts it: the tracking page, the COD reminder, the
-- SMS, the board, the dashboard. What changes is that it is now the items less
-- the discount.
-- =============================================================================

alter table orders
  add column if not exists discount_amount numeric(10,2) not null default 0
    check (discount_amount >= 0),
  add column if not exists discount_reason text;

comment on column orders.discount_amount is
  'Taken off this order''s items. total_amount is already net of it.';
comment on column orders.discount_reason is
  'Why it was given — "suki since 2024", "bulk of 3". Office-only.';

-- --- The total is the items, less the discount --------------------------------
create or replace function recalc_order_total(p_order_id uuid) returns void
language plpgsql as $$
begin
  update orders o
     set total_amount = greatest(
       coalesce((
         select sum(oi.price_at_order * oi.quantity)
           from order_items oi
          where oi.order_id = p_order_id
       ), 0) - o.discount_amount, 0)
   where o.id = p_order_id;
end;
$$;

-- Changing the discount has to move the total with it. A BEFORE trigger writes
-- into the row on its way through rather than issuing an update of its own,
-- which would fire this same trigger again.
create or replace function orders_touch_total() returns trigger
language plpgsql as $$
begin
  new.total_amount := greatest(
    coalesce((
      select sum(oi.price_at_order * oi.quantity)
        from order_items oi
       where oi.order_id = new.id
    ), 0) - new.discount_amount, 0);
  return new;
end;
$$;

drop trigger if exists orders_discount_total_bu on orders;
create trigger orders_discount_total_bu
  before update of discount_amount on orders
  for each row
  when (old.discount_amount is distinct from new.discount_amount)
  execute function orders_touch_total();

-- Bring existing rows in line. Every discount is zero today, so this is a
-- no-op that proves it: any row it moves would mean the totals were already
-- adrift from their items.
select recalc_order_total(id) from orders;

-- --- Reporting ----------------------------------------------------------------
-- Booked, collected, RTS and net all read total_amount, so they follow the
-- discount without being touched. Only two things need saying.

-- One: what was given away in the period, so "we started discounting" has a
-- figure against it rather than a feeling.
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt,
           coalesce(sum(discount_amount), 0) disc,
           count(*) filter (where discount_amount > 0) disc_cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
  ),
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'returned'
       and returned_at::date between p_from and p_to
  ),
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status = 'returned'
       and o.returned_at::date between p_from and p_to
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
  ),
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'discount_amount',      (select disc from booked),
    'discount_count',       (select disc_cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    -- Net = Booked − Returns. Cancellations are already out of Booked, and the
    -- discount is already out of every total_amount above.
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$$;

-- Two: the per-service table adds up item prices, not order totals, so a
-- discount would go missing there and the table would out-earn the tile above
-- it. It is spread across the order's documents in proportion to their price —
-- ₱100 off an order of a ₱685 and a ₱315 takes ₱68.50 off the one and ₱31.50
-- off the other, so the columns still sum to Booked.
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at, o.returned_at,
           oi.quantity,
           case when sub.subtotal > 0
                then (oi.price_at_order * oi.quantity)
                     - least(o.discount_amount, sub.subtotal)
                       * (oi.price_at_order * oi.quantity) / sub.subtotal
                else 0
           end as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
      join lateral (
        select coalesce(sum(x.price_at_order * x.quantity), 0) subtotal
          from order_items x where x.order_id = o.id
      ) sub on true
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$$;

-- --- The customer's own page --------------------------------------------------
-- Someone who was given ₱100 off should see the ₱100, not just a smaller
-- number than the one they were quoted. The reason stays on our side: it is
-- written for the office ("suki", "kilala ni ma'am"), not for them.
create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id
     and h.event_type <> 'note';

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'discount_amount', o.discount_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;

grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0036_combine_orders.sql <<<
-- =============================================================================
-- 0036_combine_orders.sql — two orders, one parcel, one tracking link (§4, §7)
--
-- The same person orders a death certificate on Monday and another on Friday.
-- Two orders, two tracking codes, two parcels — but one processor, one trip to
-- the PSA and one shipment. The office wants them as one job, and the customer
-- wants one link to watch.
--
-- Combining moves the documents onto the earliest of the selected orders and
-- points the others at it. They are not deleted: the customer already has
-- those links, and a link that answers "not found" is worse than no link. Each
-- absorbed code keeps working and now shows the combined order, so whichever
-- one they saved is the right one.
--
-- The absorbed rows keep their history and their place in the ledger, but they
-- no longer carry documents or money — everything moved — so they drop out of
-- the board, the queue and the per-service table on their own. Only the order
-- counts needed telling.
-- =============================================================================

alter table orders
  add column if not exists merged_into uuid references orders(id) on delete set null;

create index if not exists orders_merged_into_idx on orders (merged_into)
  where merged_into is not null;

comment on column orders.merged_into is
  'Set when this order was combined into another. Its documents moved there; '
  'its tracking code still works and now follows the combined order.';

-- An order cannot be combined into itself, and a combined order cannot itself
-- absorb others — one hop, so a tracking code never chases a chain.
alter table orders drop constraint if exists orders_merged_into_not_self;
alter table orders add constraint orders_merged_into_not_self
  check (merged_into is null or merged_into <> id);

-- --- Counting -----------------------------------------------------------------
-- Booked money is unaffected: an absorbed order's items moved, so its total is
-- already zero. Its *count* is not, and "56 orders encoded" should not grow by
-- one every time two are combined into one job.
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt,
           coalesce(sum(discount_amount), 0) disc,
           count(*) filter (where discount_amount > 0) disc_cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
       and merged_into is null
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
       and merged_into is null
  ),
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'returned'
       and returned_at::date between p_from and p_to
       and merged_into is null
  ),
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status = 'returned'
       and o.returned_at::date between p_from and p_to
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
       and merged_into is null
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  ),
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'discount_amount',      (select disc from booked),
    'discount_count',       (select disc_cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$$;

-- --- The customer's link ------------------------------------------------------
-- Whichever of the two codes they kept, it answers with the combined order.
create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  -- This order was combined into another. Follow the pointer once, so the code
  -- the customer saved shows the parcel their documents are actually in.
  if o.merged_into is not null then
    select * into o from orders where id = o.merged_into;
    if not found then
      return null;
    end if;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id
     and h.event_type <> 'note';

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'discount_amount', o.discount_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;


grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- --- A document that changes hands --------------------------------------------
-- Combining is the first thing that moves an item from one order to another,
-- and the totals trigger was not written for it: it recomputed the order the
-- item landed on and left the one it came from holding the money for a
-- document it no longer has. Both ends are recomputed now.
create or replace function order_items_touch_total() returns trigger
language plpgsql as $$
begin
  perform recalc_order_total(coalesce(new.order_id, old.order_id));
  if tg_op = 'UPDATE' and old.order_id is distinct from new.order_id then
    perform recalc_order_total(old.order_id);
  end if;
  return null;
end;
$$;

-- >>> 0037_shipping_fee.sql <<<
-- =============================================================================
-- 0037_shipping_fee.sql — the shipping fee inside every price (§8, §11)
--
-- Every service is priced as the document plus one trip to the customer:
--
--   PSA birth / marriage / death, TIN, PhilHealth   500 + 185 = 685
--   CENOMAR                                         550 + 185 = 735
--
-- That is why combining orders changes the price. Two death certificates in
-- one parcel are two documents but one delivery, so the second ₱185 is not
-- owed — ₱1,370 becomes ₱1,185, not because anyone is being generous but
-- because the customer is only being shipped to once.
--
-- The fee lives in settings, not in code: couriers raise their rates, and that
-- is not worth a deploy. It is a single figure because it is the same ₱185 on
-- every document today; the day it stops being, this is the one place to look.
-- =============================================================================

insert into app_settings (key, value) values ('shipping_fee', '185')
on conflict (key) do nothing;

-- Unparseable or missing counts as zero rather than failing the screen that
-- reads it: a blank box in Settings must not stop staff combining orders.
create or replace function public.shipping_fee()
returns numeric
language sql
stable
as $$
  select coalesce((
    select case when value ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                then value::numeric else 0 end
      from app_settings where key = 'shipping_fee'
  ), 0);
$$;

grant execute on function public.shipping_fee() to authenticated, service_role;

-- >>> 0038_tracking_document_owner.sql <<<
-- =============================================================================
-- 0038_tracking_document_owner.sql — whose document is whose (§7)
--
-- The tracking page named the documents and nothing else, so an order for two
-- birth certificates read "your PSA Birth Certificate, PSA Birth Certificate
-- order". True, and useless: the customer cannot tell which is which, and
-- combining orders makes that the normal case rather than a rare one.
--
-- So each document is now named with the person it is for. That name is
-- already on the form — it is what gets typed onto the PSA sheet — and it is
-- the only thing that distinguishes one certificate from another on an order.
-- A marriage certificate names the couple, since it belongs to both.
--
-- The owner is composed here rather than the form details being handed out:
-- this endpoint is public, reachable with a tracking code alone, and the
-- parents' names, birthdates and places of birth beside it are nobody's
-- business but the customer's.
-- =============================================================================

create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql stable security definer set search_path = public as $$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  documents_json json;
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  -- This order was combined into another. Follow the pointer once, so the code
  -- the customer saved shows the parcel their documents are actually in.
  if o.merged_into is not null then
    select * into o from orders where id = o.merged_into;
    if not found then
      return null;
    end if;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  -- Each document, with the person named on it. Every template but one holds
  -- that as first/middle/last; a marriage certificate belongs to two people,
  -- so it carries both. A document not filled in yet simply has no name to
  -- show, and falls back to what it is.
  select json_agg(json_build_object(
           'service_name', s.name,
           'quantity',     oi.quantity,
           'owner_name', nullif(
             case
               when coalesce(oi.form_details->>'husband_last', '') <> ''
                 or coalesce(oi.form_details->>'wife_last', '') <> ''
               then concat_ws(' & ',
                      nullif(concat_ws(' ',
                        nullif(trim(oi.form_details->>'husband_first'), ''),
                        nullif(trim(oi.form_details->>'husband_last'),  '')), ''),
                      nullif(concat_ws(' ',
                        nullif(trim(oi.form_details->>'wife_first'), ''),
                        nullif(trim(oi.form_details->>'wife_last'),  '')), ''))
               else concat_ws(' ',
                      nullif(trim(oi.form_details->>'first_name'),  ''),
                      nullif(trim(oi.form_details->>'middle_name'), ''),
                      nullif(trim(oi.form_details->>'last_name'),   ''))
             end, '')
         ) order by s.name)
    into documents_json
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id
     and h.event_type <> 'note';

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'documents', coalesce(documents_json, '[]'::json),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'discount_amount', o.discount_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$$;



grant execute on function public.get_tracking_info(text) to anon, authenticated, service_role;

-- >>> 0039_id_account_type.sql <<<
-- =============================================================================
-- 0039_id_account_type.sql — new account or existing one (§5, §8)
--
-- Every TIN and PhilHealth request starts with the same question, and the
-- answer changes the whole job:
--
--   New application      the supplier registers them from scratch
--   Existing, number known    no registration — the number is what is needed
--   Existing, number unknown  someone has to look it up at the agency first
--
-- The supplier could not see which of the three they were holding, so an
-- existing account got filed as a new one and bounced. It is now asked on the
-- form and shown on their card before anything else.
--
-- The third answer costs money to answer: the lookup is a separate errand at
-- the BIR or PhilHealth office. That is charged as its own fee rather than
-- folded into the price of the ID, so the ID still earns what an ID earns and
-- the verification work shows up as itself.
-- =============================================================================

insert into app_settings (key, value) values ('id_verification_fee', '100')
on conflict (key) do nothing;

create or replace function public.id_verification_fee()
returns numeric
language sql
stable
as $$
  select coalesce((
    select case when value ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                then value::numeric else 0 end
      from app_settings where key = 'id_verification_fee'
  ), 0);
$$;

grant execute on function public.id_verification_fee() to authenticated, service_role;

-- --- The question, on both ID templates --------------------------------------
-- Inserted at the front of the field list: it is the first thing asked on the
-- phone, and it decides whether the number below it is even wanted. Written as
-- an upsert on the existing array so a template edited since is not clobbered.
update services
   set form_fields = (
     jsonb_build_array(jsonb_build_object(
       'key', 'account_type',
       'label', 'New or existing account?',
       'type', 'select',
       'required', true,
       'options', jsonb_build_array(
         jsonb_build_object('value', 'new',
                            'label', 'New — first time applying'),
         jsonb_build_object('value', 'existing_known',
                            'label', 'Existing — number known'),
         jsonb_build_object('value', 'existing_unknown',
                            'label', 'Existing — number unknown (verification fee)')
       )
     )) || (
       select coalesce(jsonb_agg(f order by ord), '[]'::jsonb)
         from jsonb_array_elements(form_fields) with ordinality t(f, ord)
        where f->>'key' <> 'account_type'
     )
   )::jsonb
 where code in ('tin_id', 'philhealth_id');

-- --- What the customer pays ---------------------------------------------------
-- One fee per document that needs the lookup, not per copy: it is one errand
-- whether they asked for one card or two.
create or replace function public.order_verification_fees(p_order_id uuid)
returns numeric
language sql
stable
as $$
  select coalesce(count(*), 0) * public.id_verification_fee()
    from order_items oi
   where oi.order_id = p_order_id
     and oi.form_details->>'account_type' = 'existing_unknown';
$$;

-- Both places that compute a total have to agree, so both read the same two
-- helpers: the items plus any verification, less the discount.
create or replace function recalc_order_total(p_order_id uuid) returns void
language plpgsql as $$
begin
  update orders o
     set total_amount = greatest(
       coalesce((
         select sum(oi.price_at_order * oi.quantity)
           from order_items oi
          where oi.order_id = p_order_id
       ), 0)
       + public.order_verification_fees(p_order_id)
       - o.discount_amount, 0)
   where o.id = p_order_id;
end;
$$;

create or replace function orders_touch_total() returns trigger
language plpgsql as $$
begin
  new.total_amount := greatest(
    coalesce((
      select sum(oi.price_at_order * oi.quantity)
        from order_items oi
       where oi.order_id = new.id
    ), 0)
    + public.order_verification_fees(new.id)
    - new.discount_amount, 0);
  return new;
end;
$$;

-- Nothing has been answered yet, so every fee is zero and this only proves it.
select recalc_order_total(id) from orders;

-- --- Reporting ----------------------------------------------------------------
-- The per-service table adds up item prices, so the fee would go missing there
-- and the table would under-earn against Booked. It belongs to the document
-- that needed it — the ₱100 was earned looking up that person's TIN — so it is
-- added to that line, and the discount is spread over the larger figure.
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $$
  with cost as (select public.rts_cost_per_doc() per_doc),
  verify as (select public.id_verification_fee() fee),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at, o.returned_at,
           oi.quantity,
           case when sub.subtotal > 0
                then gross.amt
                     - least(o.discount_amount, sub.subtotal)
                       * gross.amt / sub.subtotal
                else 0
           end as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
      join lateral (
        select oi.price_at_order * oi.quantity
               + case when oi.form_details->>'account_type' = 'existing_unknown'
                      then (select fee from verify) else 0 end as amt
      ) gross on true
      join lateral (
        select coalesce(sum(
                 x.price_at_order * x.quantity
                 + case when x.form_details->>'account_type' = 'existing_unknown'
                        then (select fee from verify) else 0 end
               ), 0) subtotal
          from order_items x where x.order_id = o.id
      ) sub on true
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status = 'returned'
              and returned_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$$;

-- >>> 0040_id_address_parts.sql <<<
-- =============================================================================
-- 0040_id_address_parts.sql — a checkable address on the ID forms (§5)
--
-- TIN asked for the whole address in one "Complete Address" box, so nothing
-- could be checked against the PSGC — a wrong city or a made-up barangay went
-- straight onto the government form. PhilHealth had barangay and municipality
-- apart already but under keys the place-checker does not recognise, and no
-- province at all.
--
-- Both now carry address_barangay / address_city / address_province, the keys
-- the document place-check keys off (see documentPlacePair). The barangay is
-- checked against that city's real barangays, the city against the province,
-- exactly as a birth certificate's place of event already is.
--
-- The street line stays its own optional field — house number, purok, the
-- things the PSGC has no opinion on and should not gate the check.
-- =============================================================================

update services set form_fields = $$[
  {"key":"account_type","label":"New or existing account?","type":"select","required":true,
   "options":[
     {"value":"new","label":"New — first time applying"},
     {"value":"existing_known","label":"Existing — number known"},
     {"value":"existing_unknown","label":"Existing — number unknown (verification fee)"}]},
  {"key":"tin_number","label":"TIN ID #","type":"text","required":false,
   "synonyms":["tin id","tin id number","tin id no","tin no","tin number","tin","existing tin"]},
  {"key":"last_name","label":"Last Name (Apilyedo)","type":"text","required":true,
   "synonyms":["apilyedo","apelyido","apellido","surname","last name","family name"]},
  {"key":"first_name","label":"First Name","type":"text","required":true,
   "synonyms":["firstname","first name","pangalan","given name"]},
  {"key":"middle_name","label":"Middle Name","type":"text","required":false,
   "synonyms":["middlename","middle name","gitnang pangalan"]},
  {"key":"birthdate","label":"Birthday","type":"date","required":true,
   "synonyms":["birthday","bday","birthdate","date of birth","dob","kapanganakan"]},
  {"key":"civil_status","label":"Civil Status","type":"text","required":true,
   "synonyms":["civil status","cvil status","status","estado","estado sibil"]},
  {"key":"sex","label":"Gender","type":"text","required":true,
   "synonyms":["gender","sex","kasarian"]},
  {"key":"contact_number","label":"Contact #","type":"text","required":true,
   "synonyms":["contact","contact no","contact number","cp","cp no","cp number","cellphone","mobile"]},
  {"key":"house_street","label":"House No. / Street / Purok","type":"text","required":false,
   "synonyms":["house","house no","house number","blk","block","lot","street","purok","st"]},
  {"key":"address_barangay","label":"Barangay","type":"text","required":true,
   "synonyms":["barangay","brgy","bgy","baranggay"]},
  {"key":"address_city","label":"City / Municipality","type":"text","required":true,
   "synonyms":["city","municipality","bayan","town","lungsod"]},
  {"key":"address_province","label":"Province","type":"text","required":true,
   "synonyms":["province","probinsya","lalawigan"]},
  {"key":"zip","label":"ZIP code","type":"text","required":false,
   "synonyms":["zipcode","zip code","zip","postal code"]}
]$$::jsonb
where code = 'tin_id';

update services set form_fields = $$[
  {"key":"account_type","label":"New or existing account?","type":"select","required":true,
   "options":[
     {"value":"new","label":"New — first time applying"},
     {"value":"existing_known","label":"Existing — number known"},
     {"value":"existing_unknown","label":"Existing — number unknown (verification fee)"}]},
  {"key":"philhealth_number","label":"PhilHealth #","type":"text","required":false,
   "synonyms":["philhealth","philhealth no","philhealth number","philhealth id","pin","philhealth pin"]},
  {"key":"last_name","label":"Last Name (Apilyedo)","type":"text","required":true,
   "synonyms":["apilyedo","apelyido","apellido","surname","last name","family name"]},
  {"key":"first_name","label":"First Name (Pangalan)","type":"text","required":true,
   "synonyms":["pangalan","first name","firstname","given name"]},
  {"key":"middle_name","label":"Middle Name","type":"text","required":false,
   "synonyms":["middlename","middle name","gitnang pangalan"]},
  {"key":"birthdate","label":"Birthday","type":"date","required":true,
   "synonyms":["bday","birthday","birthdate","date of birth","dob","kapanganakan"]},
  {"key":"birth_place","label":"Place of Birth","type":"text","required":true,
   "synonyms":["bplace","birthplace","place of birth","lugar ng kapanganakan"]},
  {"key":"sex","label":"Sex","type":"text","required":true,
   "synonyms":["sex","gender","kasarian"]},
  {"key":"civil_status","label":"Civil Status","type":"text","required":true,
   "synonyms":["status","civil status","estado","estado sibil"]},
  {"key":"contact_number","label":"Mobile Number (CP #)","type":"text","required":true,
   "synonyms":["cp","cp no","cp number","contact","contact no","contact number","cellphone","mobile"]},
  {"key":"house_number","label":"House #","type":"text","required":false,
   "synonyms":["house","house no","house number","blk","block","lot"]},
  {"key":"subdivision","label":"Subdivision / Street","type":"text","required":false,
   "synonyms":["subdivision","subd","village","purok","street","st"]},
  {"key":"address_barangay","label":"Barangay","type":"text","required":true,
   "synonyms":["barangay","brgy","bgy","baranggay"]},
  {"key":"address_city","label":"City / Municipality","type":"text","required":true,
   "synonyms":["municipality","city","bayan","town","lungsod"]},
  {"key":"address_province","label":"Province","type":"text","required":true,
   "synonyms":["province","probinsya","lalawigan"]},
  {"key":"zip","label":"ZIP code","type":"text","required":false,
   "synonyms":["zipcode","zip code","zip","postal code"]},
  {"key":"mother_last","label":"Mother — Maiden Last Name","type":"text","required":true,
   "synonyms":["apilyedo sa dalaga pa","apelyido sa dalaga pa","maiden last name","mothers maiden last name","mother last name"]},
  {"key":"mother_first","label":"Mother — First Name","type":"text","required":true,
   "synonyms":["pangalan ng ina","mother first name","mothers first name"]},
  {"key":"mother_middle","label":"Mother — Middle Name","type":"text","required":false,
   "synonyms":["mother middle name","mothers middle name"]}
]$$::jsonb
where code = 'philhealth_id';

-- Carry the old PhilHealth values onto the new keys so nothing already encoded
-- is orphaned by the rename. TIN's single free-text address cannot be split
-- safely, so it is left for staff to re-enter into the parts.
update order_items oi
   set form_details = (form_details - 'barangay' - 'municipality')
     || jsonb_strip_nulls(jsonb_build_object(
          'address_barangay', form_details->>'barangay',
          'address_city',     form_details->>'municipality'))
  from services s
 where s.id = oi.service_id
   and s.code = 'philhealth_id'
   and (form_details ? 'barangay' or form_details ? 'municipality');

-- >>> 0041_supplier_notes.sql <<<
-- =============================================================================
-- 0041_supplier_notes.sql — the supplier writing back to the office (§11)
--
-- The supplier holds the TIN and PhilHealth jobs, and is the first to notice
-- when one cannot be filed — a missing birthdate, a blurry ID photo, a middle
-- name the customer never gave. They could flag a delay, but that speaks to
-- the customer; what they need is to tell the office "this one is short a
-- detail, chase it" and have the staff who handle these documents see it.
--
-- So a supplier note is its own thing: office-only, plural (one job can be
-- short several things over time), and each one open until a staff member
-- marks it handled. It never reaches the customer's tracking page.
--
-- The supplier reads no table directly, so both writing a note and reading
-- them back go through SECURITY DEFINER; the office reads and resolves them
-- through ordinary RLS, gated the same way it sees the order itself.
-- =============================================================================

create table if not exists supplier_notes (
  id           uuid primary key default gen_random_uuid(),
  order_id     uuid not null references orders(id) on delete cascade,
  body         text not null,
  created_by   uuid references staff_users(id),
  created_at   timestamptz not null default now(),
  -- Set when a staff member has acted on it, so the board can stop flagging
  -- the order and the note reads as done rather than vanishing.
  addressed_at timestamptz,
  addressed_by uuid references staff_users(id)
);
create index if not exists supplier_notes_order_idx on supplier_notes (order_id);
create index if not exists supplier_notes_open_idx on supplier_notes (order_id)
  where addressed_at is null;

alter table supplier_notes enable row level security;

-- The office: read and resolve notes on any order it can see. Insertion is the
-- supplier's job (through the function below), so staff get select + update,
-- not insert — a staff member asking the supplier a question is not what this
-- is for.
drop policy if exists supplier_notes_staff_select on supplier_notes;
create policy supplier_notes_staff_select on supplier_notes
  for select using (is_staff() and staff_can_see_order(order_id));
drop policy if exists supplier_notes_staff_update on supplier_notes;
create policy supplier_notes_staff_update on supplier_notes
  for update using (is_staff() and staff_can_see_order(order_id))
  with check (is_staff() and staff_can_see_order(order_id));

-- --- The supplier leaving a note -------------------------------------------
create or replace function public.supplier_add_note(p_order uuid, p_body text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_body text := nullif(btrim(coalesce(p_body, '')), '');
  v_row  supplier_notes%rowtype;
begin
  if not is_supplier() then
    raise exception 'Only a supplier account can leave a note here.';
  end if;
  if not supplier_can_see_order(p_order) then
    raise exception 'That order is not one of yours.';
  end if;
  if v_body is null then
    raise exception 'Write something before sending the note.';
  end if;
  if length(v_body) > 1000 then
    raise exception 'Keep the note under 1000 characters.';
  end if;

  insert into supplier_notes (order_id, body, created_by)
  values (p_order, v_body, auth.uid())
  returning * into v_row;

  return json_build_object(
    'id', v_row.id, 'body', v_row.body, 'created_at', v_row.created_at,
    'addressed_at', v_row.addressed_at
  );
end;
$$;

grant execute on function public.supplier_add_note(uuid, text)
  to authenticated, service_role;

-- The supplier's own view of a note, so the queue can show what was said and
-- whether the office has picked it up. Same-order guard, definer-run.
create or replace function public.supplier_notes_for(p_order uuid)
returns json
language sql
stable
security definer
set search_path = public
as $$
  select case when is_supplier() and supplier_can_see_order(p_order) then (
    select coalesce(json_agg(json_build_object(
             'id', n.id, 'body', n.body, 'created_at', n.created_at,
             'addressed_at', n.addressed_at
           ) order by n.created_at), '[]'::json)
      from supplier_notes n where n.order_id = p_order
  ) else '[]'::json end;
$$;

grant execute on function public.supplier_notes_for(uuid)
  to authenticated, service_role;

-- --- The supplier queue carries its notes ----------------------------------
create or replace function public.supplier_queue()
returns json
language sql
stable security definer
set search_path = public
as $$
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
       and o.status in ('details_received', 'processing')
    ) t;
$$;


-- >>> 0042_supplier_shipped_to_office.sql <<<

-- =============================================================================
-- 0042_supplier_shipped_to_office.sql — the supplier posting the ID to the office
--
-- The supplier makes the TIN/PhilHealth ID, then ships the physical card to
-- the office (Jobani), who receives it and ships it on to the customer. That
-- middle leg had nowhere to live: the supplier's board went straight from "in
-- progress" to leaving her hands, and the office had no signal the card was on
-- its way.
--
-- This is NOT a pipeline status — to the customer the order is still being
-- processed until the office releases it — so it is a flag on the order, not a
-- new stage. supplier_shipped_at set while the order is still 'processing'
-- means "made and posted to the office"; the office sees it and, when the card
-- arrives, clicks Released as it always has. Moving off 'processing' clears the
-- flag, so the card drops off the supplier's board the moment it is released.
-- =============================================================================

alter table orders
  add column if not exists supplier_shipped_at timestamptz;

comment on column orders.supplier_shipped_at is
  'Set by the supplier when the finished ID is posted to the office. Cleared '
  'when the order leaves Processing. Never shown to the customer.';

-- Fold the clear into the existing status-change guard, beside the delay clear.
create or replace function public.orders_clear_delay() returns trigger
language plpgsql as $$
begin
  if new.status is distinct from old.status and old.status = 'processing' then
    new.delayed_at := null;
    new.delay_reason := null;
    -- The card has left Processing, so "posted to the office" no longer applies.
    new.supplier_shipped_at := null;
  end if;
  return new;
end;
$$;

-- --- The supplier's action --------------------------------------------------
-- p_shipped true marks it posted, false takes the mark back (a mis-click, or
-- the card came back). Only a job the supplier is processing can be marked.
create or replace function public.supplier_ship_to_office(
  p_order uuid, p_shipped boolean default true
)
returns timestamptz
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_at     timestamptz;
begin
  if not is_supplier() then
    raise exception 'Only a supplier account can mark a job posted to the office.';
  end if;
  if not supplier_can_see_order(p_order) then
    raise exception 'That order is not one of yours.';
  end if;

  select status, supplier_shipped_at into v_status, v_at
    from orders where id = p_order for update;
  if v_status is null then
    raise exception 'That order no longer exists.';
  end if;
  if v_status <> 'processing' then
    raise exception 'Only a job you are processing can be posted. This one is at %.', v_status;
  end if;

  v_at := case when p_shipped then coalesce(v_at, now()) else null end;
  update orders set supplier_shipped_at = v_at where id = p_order;

  insert into order_status_history (order_id, status, event_type, note, changed_by)
  values (p_order, 'processing', 'note',
          case when p_shipped then 'Supplier posted the ID to the office'
               else 'Supplier un-marked "posted to the office"' end,
          auth.uid());

  return v_at;
end;
$$;

grant execute on function public.supplier_ship_to_office(uuid, boolean)
  to authenticated, service_role;

-- --- The supplier queue carries the flag ------------------------------------
create or replace function public.supplier_queue()
returns json
language sql
stable security definer
set search_path = public
as $$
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
       and o.status in ('details_received', 'processing')
    ) t;
$$;


-- >>> 0043_order_reship.sql <<<

-- =============================================================================
-- 0043_order_reship.sql — reshipping a returned parcel
--
-- After three failed delivery attempts a parcel comes back to the office and
-- the order is marked Returned to Sender — a lost sale. Sometimes the customer
-- then gets in touch and asks for it to be sent again. That parcel is still on
-- the shelf; nothing needs remaking, it just needs to go back out.
--
-- "Reship" is that move: it takes the order off Returned and back to Released,
-- ready to hand to a courier again with a fresh tracking number. It is not a
-- new status — reshipping just puts the order back into the normal outbound
-- flow — so it is recorded as two marks on the order:
--   reshipped_at  — when it was last sent back out
--   reship_count  — how many times (a parcel can bounce more than once)
-- Both are what the orders board filters and badges on, so a reship can be
-- found again later however far along it has since travelled.
--
-- The move itself (reset delivery_attempts, clear the return, stamp these) is
-- done in the staff server action, the same way markReturned/markShipped write
-- the order directly — no function is needed here, only the two columns.
-- =============================================================================

alter table orders
  add column if not exists reshipped_at timestamptz,
  add column if not exists reship_count integer not null default 0;

comment on column orders.reshipped_at is
  'When a returned parcel was last sent back out for delivery.';
comment on column orders.reship_count is
  'How many times this order has been reshipped after a return. 0 = never.';


-- >>> 0044_reship_request.sql <<<

-- =============================================================================
-- 0044_reship_request.sql — flagging a reship before the parcel is back
--
-- 0043 added the reship action, but it can only run once the returned parcel
-- is physically in hand. In practice the customer often calls while the parcel
-- is still in transit back to the office — "please just send it again". Staff
-- had nowhere to put that: they'd have to remember it, and hope whoever opens
-- the box days later knows to resend rather than shelve it.
--
-- This adds the request as its own mark, separate from the act. reship_requested_at
-- is set the moment the customer asks — allowed while the order is still Shipped
-- (the parcel is on its way back) or already Returned. It survives Mark as
-- Returned, so when the document is received the order shows plainly that a
-- reship is waiting and staff can send it straight back out. The act of
-- reshipping (or the order being delivered/cancelled instead) clears it.
-- =============================================================================

alter table orders
  add column if not exists reship_requested_at timestamptz;

comment on column orders.reship_requested_at is
  'Set when the customer asks for a reship, possibly while the parcel is still '
  'in transit back. Cleared when the order is reshipped, delivered, or cancelled.';


-- >>> 0045_tracking_search_by_phone.sql <<<

-- =============================================================================
-- 0045_tracking_search_by_phone.sql — centralized tracking search
--
-- Until now the only way in was the private per-order link (an unguessable
-- code). This adds a second way: a customer types their phone number on a
-- single public page and sees all their orders, each linking to its own
-- tracking page. The private links keep working exactly as before.
--
-- The phone number is the key, deliberately, NOT the name. A name is easy to
-- guess, and this business handles PSA and other government documents — an
-- open name search would let a stranger see who ordered what. A phone number
-- is something the customer knows and a stranger generally does not, so it
-- gates the lookup the way the private code does for the single-order page.
-- The name, when given, only narrows the matches; it never widens them.
--
-- Same shape as get_tracking_info's guarantees: a SECURITY DEFINER function,
-- granted to anon, returning only whitelisted fields — no address, no contact
-- number, no money. Every table stays blocked by RLS. Callers are rate-limited
-- by IP in the app layer, the same limiter the single-order lookup uses.
-- =============================================================================

create or replace function public.search_tracking_by_phone(
  p_phone text, p_name text default null
)
returns json
language sql
stable
security definer
set search_path = public
as $$
  -- Match on the last 10 digits, so "0917 123 4567", "+63 917 123 4567" and
  -- "639171234567" all find the same person. Fewer than 10 digits is treated
  -- as no phone at all — it stops a short string enumerating the whole table.
  with norm as (
    select right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 10) as phone10
  )
  select coalesce(json_agg(row order by (row->>'created_at') desc), '[]'::json)
  from (
    select json_build_object(
      'tracking_code',          o.tracking_code,
      'first_name',             split_part(trim(cu.full_name), ' ', 1),
      'status',                 o.status,
      'status_label',           st.label,
      'status_sort_order',      st.sort_order,
      'is_terminal',            st.is_terminal,
      'is_delayed',             (o.delayed_at is not null),
      'expected_delivery_date', o.expected_delivery_date,
      'created_at',             o.created_at,
      'documents', (
        select coalesce(json_agg(json_build_object(
                 'service_name', s.name,
                 'quantity',     oi.quantity,
                 -- Same owner-name rule as get_tracking_info: a marriage
                 -- certificate names both spouses, everything else one person,
                 -- and an unfilled form simply has no name yet.
                 'owner_name', nullif(
                   case
                     when coalesce(oi.form_details->>'husband_last', '') <> ''
                       or coalesce(oi.form_details->>'wife_last', '') <> ''
                     then concat_ws(' & ',
                            nullif(concat_ws(' ',
                              nullif(trim(oi.form_details->>'husband_first'), ''),
                              nullif(trim(oi.form_details->>'husband_last'),  '')), ''),
                            nullif(concat_ws(' ',
                              nullif(trim(oi.form_details->>'wife_first'), ''),
                              nullif(trim(oi.form_details->>'wife_last'),  '')), ''))
                     else concat_ws(' ',
                            nullif(trim(oi.form_details->>'first_name'),  ''),
                            nullif(trim(oi.form_details->>'middle_name'), ''),
                            nullif(trim(oi.form_details->>'last_name'),   ''))
                   end, '')
               ) order by s.name), '[]'::json)
          from order_items oi
          join services s on s.id = oi.service_id
         where oi.order_id = o.id
      )
    ) as row
    from orders o
    join customers cu on cu.id = o.customer_id
    join order_statuses st on st.code = o.status
    cross join norm
    where length(norm.phone10) = 10
      and right(regexp_replace(coalesce(cu.phone, ''), '\D', '', 'g'), 10) = norm.phone10
      -- A combined order's documents live on the keeper; its own link already
      -- redirects, and listing the empty shell here would just confuse.
      and o.merged_into is null
      and (
        p_name is null or trim(p_name) = ''
        or cu.full_name ilike '%' || trim(p_name) || '%'
      )
  ) t;
$$;

grant execute on function public.search_tracking_by_phone(text, text)
  to anon, authenticated, service_role;


-- >>> 0046_branding_bucket.sql <<<

-- =============================================================================
-- 0046_branding_bucket.sql — somewhere permanent to keep the logo
--
-- Business settings only ever had a logo_url text box, so the logo in use was
-- a pasted Facebook CDN link. Those URLs carry an expiring signature, and it
-- duly expired: the customer-facing tracking pages were rendering a broken
-- image where the brand should be.
--
-- This gives the logo a home we control. Unlike the `requirements` bucket,
-- which is private and served through short-lived signed URLs, branding is
-- PUBLIC on purpose — the tracking pages are opened by customers who are not
-- logged in, so a signed URL would expire and put us right back where we
-- started. Nothing sensitive belongs in here: it is the logo and things like
-- it, which are already shown to anyone holding a tracking link.
--
-- Writing is still staff-only, enforced by the same is_staff() choke point as
-- everywhere else.
-- =============================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'branding', 'branding', true, 2 * 1024 * 1024,
  array['image/png', 'image/jpeg', 'image/webp', 'image/svg+xml']
)
on conflict (id) do update
  set public = true,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- Anyone may read: that is the point of a public logo.
drop policy if exists "branding public read" on storage.objects;
create policy "branding public read" on storage.objects
  for select using (bucket_id = 'branding');

-- Only staff may put anything there, or replace what is there.
drop policy if exists "branding staff write" on storage.objects;
create policy "branding staff write" on storage.objects
  for insert to authenticated
  with check (bucket_id = 'branding' and is_staff());

drop policy if exists "branding staff update" on storage.objects;
create policy "branding staff update" on storage.objects
  for update to authenticated
  using (bucket_id = 'branding' and is_staff());

drop policy if exists "branding staff delete" on storage.objects;
create policy "branding staff delete" on storage.objects
  for delete to authenticated
  using (bucket_id = 'branding' and is_staff());


-- >>> 0047_logo_includes_name.sql <<<

-- =============================================================================
-- 0047_logo_includes_name.sql — telling a full logo lockup from a bare mark
--
-- The tracking header draws the logo and then prints the business name under
-- it. That is right for a logo that is only the icon, and wrong for a full
-- lockup — DocuAssist's own logo has "docuassist ph" set beneath the mark, so
-- the header would say the name twice and shrink the wordmark to something
-- unreadable at icon size.
--
-- Aspect ratio cannot decide this: the real file is a square canvas holding
-- both the mark and the wordmark, so it measures like an icon. So it is asked
-- rather than guessed, as one setting the owner ticks once, and carried on the
-- same public function the header already reads.
-- =============================================================================

create or replace function public.get_public_business_info()
returns json
language sql
stable security definer
set search_path to 'public'
as $$
  select json_build_object(
    'business_name', coalesce((select value from app_settings where key = 'business_name'), 'DocuAssist PH'),
    'messenger_url', (select resolve_messenger_page(null) ->> 'url'),
    'logo_url', nullif((select value from app_settings where key = 'logo_url'), ''),
    -- '1' when the logo image already carries the business name, so the header
    -- shows it larger and does not repeat the name as text underneath.
    'logo_includes_name',
      coalesce((select value from app_settings where key = 'logo_includes_name'), '0') = '1'
  );
$$;


-- >>> 0048_online_price.sql <<<

-- =============================================================================
-- 0048_online_price.sql — two price lists, one per channel
--
-- The same document is not worth the same through both doors. An order a
-- customer places on the website is paid before anything is filed, so the
-- money is in hand and there is no failed-delivery risk to carry. An order
-- staff encode is cash on delivery: the fee is paid to the PSA up front and
-- only recovered if the parcel is actually accepted, and three failed attempts
-- means it never is. The COD price carries that risk; the prepaid one doesn't.
--
-- So `price` stays exactly what it was — the COD price staff quote and the
-- figure every existing order was booked at — and `online_price` is what the
-- public form charges. Null means "no separate online price", and the channel
-- falls back to `price`, so a service nobody has set one for still works.
--
-- Nothing here touches existing orders: order_items snapshot price_at_order
-- when they are created, which is the whole reason that column exists.
-- =============================================================================

alter table services
  add column if not exists online_price numeric(10, 2);

comment on column services.online_price is
  'What the public order form charges (paid before processing). Null falls '
  'back to price, which is the cash-on-delivery figure staff quote.';

-- Seed the prices advertised on the landing page.
update services set online_price = 365 where code in ('psa_birth', 'psa_marriage', 'psa_death');
update services set online_price = 420 where code = 'cenomar';
-- The IDs are the widest gap of the three: COD carries the same delivery risk
-- as a certificate, while prepaid does not.
update services set online_price = 275 where code in ('tin_id', 'philhealth_id');
update services set price = 685 where code in ('tin_id', 'philhealth_id');


-- >>> 0049_payment_receipts.sql <<<

-- =============================================================================
-- 0049_payment_receipts.sql — proof of payment, and the state it puts an order
-- into while someone checks it
--
-- On the prepaid route the customer pays before anything is filed, so the
-- money arrives as a screenshot rather than as cash at the door. The order is
-- created first either way — an abandoned one is still a lead — and only
-- becomes 'paid' when a person has looked at the proof and said so.
-- =============================================================================

-- A private bucket: a receipt screenshot carries a name, an amount and a
-- reference number. Unlike the logo and the payment QR, none of that belongs
-- on a public URL, so staff read it through short-lived signed links exactly
-- as they do the identity papers in `requirements`.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'receipts', 'receipts', false, 8 * 1024 * 1024,
  array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf']
)
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

create table if not exists payment_receipts (
  id           uuid primary key default gen_random_uuid(),
  order_id     uuid not null references orders(id) on delete cascade,
  -- Path inside the private bucket. The row is the index; deleting it is what
  -- the app treats as deleting the file.
  storage_path text not null unique,
  file_name    text not null,
  mime_type    text,
  size_bytes   bigint,
  created_at   timestamptz not null default now()
);

create index if not exists payment_receipts_order_idx
  on payment_receipts (order_id, created_at);

alter table payment_receipts enable row level security;

-- Same scope as the order it belongs to. There is deliberately no public
-- policy: the customer uploads through a server route holding the service
-- key, which checks their tracking code first.
drop policy if exists payment_receipts_staff_select on payment_receipts;
create policy payment_receipts_staff_select on payment_receipts
  for select using (is_staff() and staff_can_see_order(order_id));

drop policy if exists payment_receipts_staff_delete on payment_receipts;
create policy payment_receipts_staff_delete on payment_receipts
  for delete using (is_staff() and staff_can_see_order(order_id));

-- --- Where a prepaid order sits while the money is being checked -----------
-- payment_status stays the truth ('paid' once accepted). These record how it
-- got there, and let the board show the ones still waiting on someone.
alter table orders
  add column if not exists payment_submitted_at   timestamptz,
  add column if not exists payment_verified_at    timestamptz,
  add column if not exists payment_verified_by    uuid references staff_users(id) on delete set null,
  add column if not exists payment_rejected_at    timestamptz,
  add column if not exists payment_rejected_reason text;

comment on column orders.payment_submitted_at is
  'When the customer said they had paid (and usually attached a receipt). '
  'Set on the public order flow; means "waiting for someone to check it".';
comment on column orders.payment_rejected_reason is
  'Why a submitted payment was not accepted. Shown to the customer so they '
  'know what to re-send.';


-- >>> 0050_tracking_payment_state.sql <<<

-- =============================================================================
-- 0050_tracking_payment_state.sql — tell the customer where their money stands
--
-- Someone who has already handed over money and hears nothing back reads it as
-- a scam far faster than they read a slow parcel that way. The tracking page
-- now answers the payment question too.
-- =============================================================================

-- The customer needs to know where their money stands, not just their parcel.
-- Three answers: nothing sent yet, sent and being checked, or turned down with
-- a reason they can act on. Whitelisted like everything else this returns —
-- no amounts beyond the total already shown, no receipt files.
create or replace function public.get_tracking_info(p_code text)
returns json
language plpgsql
stable security definer
set search_path to 'public'
as $function$
declare
  o             orders%rowtype;
  first_name    text;
  service_names text[];
  documents_json json;
  courier_json  json;
  history_json  json;
  messenger_json json;
  st            order_statuses%rowtype;
  base          json;
begin
  select * into o from orders where tracking_code = p_code;
  if not found then
    return null;
  end if;

  if o.merged_into is not null then
    select * into o from orders where id = o.merged_into;
    if not found then
      return null;
    end if;
  end if;

  select * into st from order_statuses where code = o.status;

  select split_part(trim(c.full_name), ' ', 1) into first_name
    from customers c where c.id = o.customer_id;

  select array_agg(s.name order by s.name) into service_names
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  select json_agg(json_build_object(
           'service_name', s.name,
           'quantity',     oi.quantity,
           'owner_name', nullif(
             case
               when coalesce(oi.form_details->>'husband_last', '') <> ''
                 or coalesce(oi.form_details->>'wife_last', '') <> ''
               then concat_ws(' & ',
                      nullif(concat_ws(' ',
                        nullif(trim(oi.form_details->>'husband_first'), ''),
                        nullif(trim(oi.form_details->>'husband_last'),  '')), ''),
                      nullif(concat_ws(' ',
                        nullif(trim(oi.form_details->>'wife_first'), ''),
                        nullif(trim(oi.form_details->>'wife_last'),  '')), ''))
               else concat_ws(' ',
                      nullif(trim(oi.form_details->>'first_name'),  ''),
                      nullif(trim(oi.form_details->>'middle_name'), ''),
                      nullif(trim(oi.form_details->>'last_name'),   ''))
             end, '')
         ) order by s.name)
    into documents_json
    from order_items oi
    join services s on s.id = oi.service_id
   where oi.order_id = o.id;

  if o.courier_id is not null then
    select json_build_object(
      'name', cr.name,
      'tracking_page_url', cr.tracking_page_url,
      'tracking_number', o.courier_tracking_number
    ) into courier_json
    from couriers cr where cr.id = o.courier_id;
  else
    courier_json := null;
  end if;

  messenger_json := resolve_messenger_page(o.messenger_page_id);

  select json_agg(json_build_object(
           'status', h.status,
           'label', hs.label,
           'event_type', h.event_type,
           'attempt_number', h.attempt_number,
           'note', h.note,
           'date', h.created_at
         ) order by h.created_at)
    into history_json
    from order_status_history h
    left join order_statuses hs on hs.code = h.status
   where h.order_id = o.id
     and h.event_type <> 'note';

  return json_build_object(
    'tracking_code', o.tracking_code,
    'first_name', first_name,
    'service_names', coalesce(service_names, array[]::text[]),
    'documents', coalesce(documents_json, '[]'::json),
    'status', o.status,
    'status_label', st.label,
    'status_sort_order', st.sort_order,
    'is_terminal', st.is_terminal,
    'public_helper', st.public_helper,
    'total_amount', o.total_amount,
    'discount_amount', o.discount_amount,
    'payment_method', o.payment_method,
    'payment_status', o.payment_status,
    'payment_submitted_at', o.payment_submitted_at,
    'payment_verified_at', o.payment_verified_at,
    'payment_rejected_reason', o.payment_rejected_reason,
    'courier', courier_json,
    'delivery_attempts', o.delivery_attempts,
    'expected_release_date', o.expected_release_date,
    'expected_delivery_date', o.expected_delivery_date,
    'shipped_at', o.shipped_at,
    'delivered_at', o.delivered_at,
    'returned_at', o.returned_at,
    'return_reason', o.return_reason,
    'is_delayed', o.delayed_at is not null,
    'delayed_at', o.delayed_at,
    'delay_reason', o.delay_reason,
    'messenger', messenger_json,
    'history', coalesce(history_json, '[]'::json)
  );
end;
$function$;


-- >>> 0051_order_consents.sql <<<

-- =============================================================================
-- 0051_order_consents.sql — record the two consents, don't just collect them
--
-- The public order form now shows the fraud warning and asks for two ticks
-- before any personal details are typed: the terms of the service, and
-- permission to process the data at all. These columns are where each one is
-- stamped, per order.
-- =============================================================================

-- Two consents, recorded rather than merely collected.
--
-- A tickbox nobody stores is theatre: the whole point of asking is to be able
-- to say, about one specific order, that this person was shown the warning and
-- agreed on this date. Under the Data Privacy Act the consent to process is
-- the lawful basis for holding the customer's details at all, so it is
-- evidence, not decoration.
--
-- Null on every existing order and on every order staff encode, which is
-- honest: those consents were never taken through this form.
alter table orders
  add column if not exists terms_accepted_at   timestamptz,
  add column if not exists privacy_consent_at  timestamptz;

comment on column orders.terms_accepted_at is
  'When the customer ticked the Terms and Conditions box on the public order '
  'form. Null means it was never asked — a staff-encoded order, or one placed '
  'before the box existed.';
comment on column orders.privacy_consent_at is
  'When the customer consented to processing of their personal data under RA '
  '10173, on the public order form. Null means it was never asked there.';


-- >>> 0052_out_for_delivery.sql <<<

-- =============================================================================
-- 0052_out_for_delivery.sql — a stage between Shipped and Delivered
--
-- "Shipped" means the parcel left us; it may be two provinces away and three
-- days out. "Out for delivery" means a rider has it right now, will call or
-- text within hours, and — on a COD order — the exact amount needs to be in
-- the house today. The office has been sending that message by hand out of
-- Messenger, one customer at a time; making it a status is what lets the
-- tracking page say it and the SMS fire on its own.
--
-- No order changes status here: every existing shipped order stays shipped,
-- and out_for_delivery_at is null on every order that predates the stage.
-- =============================================================================

update order_statuses set sort_order = 9 where code = 'returned';
update order_statuses set sort_order = 8 where code = 'cancelled';
update order_statuses set sort_order = 7 where code = 'delivered';

insert into order_statuses (code, label, sort_order, is_terminal, public_helper)
values (
  'out_for_delivery',
  'Out for Delivery',
  6,
  false,
  'Nasa rider na po ang inyong parcel — for delivery today! Please keep your '
  'phone on: tatawagan o ite-text kayo ng rider bago dumating.'
)
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

-- When the rider picked it up, alongside shipped_at and delivered_at. The
-- status says where it is now; this says when it got there, which is what
-- tells you whether "out for delivery" means the rider is running late today
-- or the parcel has been sitting for three days.
alter table orders
  add column if not exists out_for_delivery_at timestamptz;

comment on column orders.out_for_delivery_at is
  'When the parcel went out with the rider. Null on orders that went straight '
  'from shipped to delivered, which is every order placed before this stage '
  'existed.';

-- The text the office has been sending by hand, as a template. Off by default:
-- every SMS costs money and this one goes to every customer on every order, so
-- it is the owner's call to switch on in Settings → Notifications.
insert into notification_settings (event_key, enabled, template)
values (
  'out_for_delivery',
  false,
  'Hi {name}, out for delivery na po ang order ninyo ngayong araw. Expect a '
  'text or call from the {courier} rider. Please prepare {total} COD. {link}'
)
on conflict (event_key) do nothing;

-- The forward pipeline, as a question about the data rather than a hardcoded
-- range. The old version asked for "sort_order between 1 and 6", which would
-- have silently dropped the customer's last stepper stage the moment a new
-- stage was inserted. Cancelled and returned are the two endings that are not
-- part of the forward path; everything else is.
create or replace function public.get_public_pipeline()
returns json
language sql
stable security definer
set search_path to 'public'
as $function$
  select coalesce(
           json_agg(json_build_object('code', code, 'label', label)
                    order by sort_order),
           '[]'::json)
    from order_statuses
   where code not in ('cancelled', 'returned');
$function$;


-- >>> 0053_blocked_by_customer.sql <<<

-- =============================================================================
-- 0053_blocked_by_customer.sql — writing off an order the customer walked away from
--
-- Staff press "Blocked" on an order whose document is already filed and paid
-- for, when the customer has blocked us on Messenger or otherwise gone
-- unreachable. It closes as a lost sale and joins the RTS losses — but not the
-- RTS rate, which belongs to the courier.
-- =============================================================================

-- A customer who blocks us after the document is already paid for and filed.
--
-- The money is gone exactly as it is on a return: the PSA fee was spent the
-- moment the request was encoded, and no revenue arrives. What is different is
-- that no courier was ever involved, so this must NOT land in the RTS rate or
-- the per-courier table — blaming J&T for a customer who stopped answering
-- would quietly make a good courier look bad.
--
-- So: its own terminal status, counted in the loss money, left out of the
-- delivery-failure rates.
insert into order_statuses (code, label, sort_order, is_terminal, public_helper)
values (
  'blocked',
  'Blocked by Customer',
  10,
  true,
  'We could not reach you to complete this order. Please message our page if '
  'you still need your document.'
)
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

alter table orders
  add column if not exists blocked_at timestamptz;

comment on column orders.blocked_at is
  'When the order was written off because the customer became unreachable — '
  'blocked us on Messenger, changed number, stopped replying. Counts as a loss '
  'like a return, but never against a courier.';

-- The forward pipeline the customer sees: three endings are off it now.
create or replace function public.get_public_pipeline()
returns json
language sql
stable security definer
set search_path to 'public'
as $function$
  select coalesce(
           json_agg(json_build_object('code', code, 'label', label)
                    order by sort_order),
           '[]'::json)
    from order_statuses
   where code not in ('cancelled', 'returned', 'blocked');
$function$;

-- --- Losses: a blocked order costs the same as a returned one --------------
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt,
           coalesce(sum(discount_amount), 0) disc,
           count(*) filter (where discount_amount > 0) disc_cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
       and merged_into is null
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Lost: came back from the courier, or written off because the customer
  -- became unreachable. Same hole in the same pocket.
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status in ('returned', 'blocked')
       and coalesce(returned_at, blocked_at)::date between p_from and p_to
       and merged_into is null
  ),
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status in ('returned', 'blocked')
       and coalesce(o.returned_at, o.blocked_at)::date between p_from and p_to
       and o.merged_into is null
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
       and merged_into is null
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Deliberately still 'returned' only. This is the courier's failure rate,
  -- and a customer who blocked us is not the courier's failure.
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'discount_amount',      (select disc from booked),
    'discount_count',       (select disc_cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$function$;

create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  verify as (select public.id_verification_fee() fee),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at,
           coalesce(o.returned_at, o.blocked_at) as lost_at,
           oi.quantity,
           case when sub.subtotal > 0
                then gross.amt
                     - least(o.discount_amount, sub.subtotal)
                       * gross.amt / sub.subtotal
                else 0
           end as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
      join lateral (
        select oi.price_at_order * oi.quantity
               + case when oi.form_details->>'account_type' = 'existing_unknown'
                      then (select fee from verify) else 0 end as amt
      ) gross on true
      join lateral (
        select coalesce(sum(
                 x.price_at_order * x.quantity
                 + case when x.form_details->>'account_type' = 'existing_unknown'
                        then (select fee from verify) else 0 end
               ), 0) subtotal
          from order_items x where x.order_id = o.id
      ) sub on true
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status in ('returned', 'blocked')
              and lost_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status in ('returned', 'blocked')
              and lost_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status in ('returned', 'blocked')
              and lost_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status in ('returned', 'blocked')
              and lost_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$function$;

-- The loss list itself, now carrying both kinds with a flag to tell them
-- apart — the remedy is different (chase the address vs. write it off).
create or replace function public.returned_orders(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc)
  select coalesce(json_agg(json_build_object(
           'order_id', o.id,
           'tracking_code', o.tracking_code,
           'customer_name', cu.full_name,
           'city', cu.city,
           'courier_name', c.name,
           'total_amount', o.total_amount,
           'docs', coalesce(d.docs, 0),
           'loss_amount', coalesce(d.docs, 0) * (select per_doc from cost),
           'delivery_attempts', o.delivery_attempts,
           'return_reason', o.return_reason,
           'returned_at', coalesce(o.returned_at, o.blocked_at),
           'blocked', o.status = 'blocked'
         ) order by coalesce(o.returned_at, o.blocked_at) desc), '[]'::json)
    from orders o
    join customers cu on cu.id = o.customer_id
    left join couriers c on c.id = o.courier_id
    left join lateral (
      select sum(oi.quantity) docs from order_items oi where oi.order_id = o.id
    ) d on true
   where o.status in ('returned', 'blocked')
     and coalesce(o.returned_at, o.blocked_at)::date between p_from and p_to
     and o.merged_into is null;
$function$;


-- >>> 0054_rejected_by_customer.sql <<<

-- =============================================================================
-- 0054_rejected_by_customer.sql — the customer refused the parcel at the door
--
-- The rider arrived and the customer would not take it: changed their mind,
-- no cash for the COD, or it turned out not to be the person who ordered. The
-- order closes as a lost sale and joins the RTS losses — but, like a blocked
-- customer, not the RTS rate. The courier did its job; the sale still died.
-- =============================================================================

-- Distinct from 'returned', which says only that a parcel came back, and from
-- 'blocked', which says we never reached the customer at all. This one says
-- the customer was reached, was handed the parcel, and said no.
--
-- Worth its own status rather than a note on a return, because the remedy is
-- different: a returned parcel is often an address to fix and reship, while a
-- refusal is a customer to talk to before anything ships again.
insert into order_statuses (code, label, sort_order, is_terminal, public_helper)
values (
  'rejected',
  'Rejected by Customer',
  11,
  true,
  'This delivery was refused. Please message our page if you still need your '
  'document and we will arrange it again.'
)
on conflict (code) do update
  set label = excluded.label,
      sort_order = excluded.sort_order,
      is_terminal = excluded.is_terminal,
      public_helper = excluded.public_helper;

alter table orders
  add column if not exists rejected_at timestamptz;

comment on column orders.rejected_at is
  'When the customer refused the parcel at the door — would not accept it, or '
  'would not pay the COD. Counts as a loss like a return, but never against a '
  'courier: the delivery itself succeeded.';

-- The forward pipeline the customer sees: four endings are off it now.
create or replace function public.get_public_pipeline()
returns json
language sql
stable security definer
set search_path to 'public'
as $function$
  select coalesce(
           json_agg(json_build_object('code', code, 'label', label)
                    order by sort_order),
           '[]'::json)
    from order_statuses
   where code not in ('cancelled', 'returned', 'blocked', 'rejected');
$function$;

-- --- When an order was lost, by the way it was lost ------------------------
--
-- Replaces the coalesce(returned_at, blocked_at) the earlier migrations used.
-- That read the wrong date for an order that had been returned once and was
-- later written off some other way: returned_at is never cleared, so the
-- coalesce kept answering with the old return. Keying off the status the
-- order actually holds cannot drift that way.
create or replace function public.order_lost_at(
  p_status text,
  p_returned_at timestamptz,
  p_blocked_at timestamptz,
  p_rejected_at timestamptz
)
returns timestamptz
language sql
immutable
as $function$
  select case p_status
           when 'returned' then p_returned_at
           when 'blocked'  then p_blocked_at
           when 'rejected' then p_rejected_at
         end;
$function$;

-- Every status that means the money is gone.
create or replace function public.lost_statuses()
returns text[]
language sql
immutable
as $function$
  select array['returned', 'blocked', 'rejected']::text[];
$function$;

-- --- Losses: a refused parcel costs the same as a returned one -------------
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt,
           coalesce(sum(discount_amount), 0) disc,
           count(*) filter (where discount_amount > 0) disc_cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
       and merged_into is null
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Lost: came back from the courier, written off because the customer became
  -- unreachable, or refused at the door. Same hole in the same pocket.
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = any (public.lost_statuses())
       and public.order_lost_at(status, returned_at, blocked_at, rejected_at)::date
           between p_from and p_to
       and merged_into is null
  ),
  returned_docs as (
    select coalesce(sum(oi.quantity), 0) docs
      from orders o
      join order_items oi on oi.order_id = o.id
     where o.status = any (public.lost_statuses())
       and public.order_lost_at(o.status, o.returned_at, o.blocked_at, o.rejected_at)::date
           between p_from and p_to
       and o.merged_into is null
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
       and merged_into is null
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Deliberately still 'returned' only. This is the courier's failure rate.
  -- A customer who blocked us never saw a rider, and a customer who refused
  -- the parcel saw one who turned up — neither is the courier failing.
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'discount_amount',      (select disc from booked),
    'discount_count',       (select disc_cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'rts_cost_per_doc',     public.rts_cost_per_doc(),
    'rts_loss_amount',      (select docs from returned_docs) * public.rts_cost_per_doc(),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select docs from returned_docs) * public.rts_cost_per_doc(),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$function$;

create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  verify as (select public.id_verification_fee() fee),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at,
           public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                                o.rejected_at) as lost_at,
           oi.quantity,
           case when sub.subtotal > 0
                then gross.amt
                     - least(o.discount_amount, sub.subtotal)
                       * gross.amt / sub.subtotal
                else 0
           end as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
      join lateral (
        select oi.price_at_order * oi.quantity
               + case when oi.form_details->>'account_type' = 'existing_unknown'
                      then (select fee from verify) else 0 end as amt
      ) gross on true
      join lateral (
        select coalesce(sum(
                 x.price_at_order * x.quantity
                 + case when x.form_details->>'account_type' = 'existing_unknown'
                        then (select fee from verify) else 0 end
               ), 0) subtotal
          from order_items x where x.order_id = o.id
      ) sub on true
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0),
        'rts_loss_amount', coalesce(sum(quantity) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0)
            * (select per_doc from cost)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$function$;

-- The loss list, now carrying all three kinds. Each is flagged so the board
-- can name how the sale died: the remedy differs — fix the address and
-- reship, chase a customer who vanished, or talk to one who said no.
create or replace function public.returned_orders(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc)
  select coalesce(json_agg(json_build_object(
           'order_id', o.id,
           'tracking_code', o.tracking_code,
           'customer_name', cu.full_name,
           'city', cu.city,
           'courier_name', c.name,
           'total_amount', o.total_amount,
           'docs', coalesce(d.docs, 0),
           'loss_amount', coalesce(d.docs, 0) * (select per_doc from cost),
           'delivery_attempts', o.delivery_attempts,
           'return_reason', o.return_reason,
           'returned_at', public.order_lost_at(o.status, o.returned_at,
                                               o.blocked_at, o.rejected_at),
           'blocked', o.status = 'blocked',
           'rejected', o.status = 'rejected'
         ) order by public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                                         o.rejected_at) desc), '[]'::json)
    from orders o
    join customers cu on cu.id = o.customer_id
    left join couriers c on c.id = o.courier_id
    left join lateral (
      select sum(oi.quantity) docs from order_items oi where oi.order_id = o.id
    ) d on true
   where o.status = any (public.lost_statuses())
     and public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                              o.rejected_at)::date between p_from and p_to
     and o.merged_into is null;
$function$;


-- >>> 0055_sales_by_batch.sql <<<

-- =============================================================================
-- 0055_sales_by_batch.sql — what each tagged batch actually earned (§11)
--
-- Documents are filed in batches, and the owner reasons about them that way:
-- "did batch 91 make money, and how many came back?" The dashboard could show
-- that for a date range and for a courier, but never for a batch — so the one
-- unit of work the office actually plans around had no P&L against it.
--
-- Profit is the cash position: every document filed has already cost its
-- ₱443 (processing, shipping, commission, ad — see 0028), spent whether or
-- not the parcel is ever accepted, so the cost lands when the document is
-- filed rather than when it is delivered. A batch still in transit therefore
-- reads as a loss and climbs into profit as the deliveries land. That is the
-- honest shape of it: the money went out first.
--
--   profit = collected (delivered & paid) − documents × cost per document
--
-- The RTS rate stays the courier's failure rate — returned ÷ shipped. An
-- order blocked or refused by the customer is money lost but not a delivery
-- that failed, so it sits in the loss column and out of the rate, exactly as
-- it does on the headline figures.
--
-- Batches are tags on CUSTOMERS, not on orders, so a customer carrying two
-- tags has their order counted under both. Seven customers do today. The
-- totals are therefore per batch and do not sum to the business total; the
-- dashboard says so where it draws them.
-- =============================================================================

create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) orders,
           coalesce(sum(docs), 0) docs,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped,
           count(*) filter (where status = 'returned') returned
      from per_order
     group by tag_id, tag_name, tag_created
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'collected_amount', collected,
        'cost_amount',      docs * (select per_doc from cost),
        'profit_amount',    collected - docs * (select per_doc from cost),
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'shipped_count',    shipped,
        'returned_count',   returned,
        'rts_rate', case when shipped = 0 then 0
                         else round(returned::numeric * 100 / shipped, 1)
                    end
      ) as row
      from rolled
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0056_batch_rts_cost_split.sql <<<

-- =============================================================================
-- 0056_batch_rts_cost_split.sql — show what RTS took out of each batch
--
-- The batch table already netted the returns off: every document costs its
-- ₱443 whether or not the parcel is accepted, so the returned ones were
-- inside the single "cost" figure, and their sale price never entered
-- "collected". The arithmetic was right and the damage was invisible.
--
-- Splitting that one cost in two makes the row read as a subtraction anyone
-- can follow, and keeps the bottom line exactly where it was:
--
--   collected − doc cost − RTS cost = net profit
--
--   doc cost   documents that are delivered or still in transit × cost
--   RTS cost   documents on orders that came back, were blocked, or were
--              refused × cost — cash spent on parcels that earned nothing
--
-- Note what is NOT subtracted here: the sale price those lost orders would
-- have fetched. It is reported beside the row as unpaid revenue, because it
-- never arrived and so was never in "collected" — taking it off again would
-- charge the business twice for one return.
-- =============================================================================

create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) orders,
           coalesce(sum(docs), 0) docs,
           -- Documents on orders that earned nothing: the parcel came back,
           -- or the customer went unreachable or said no at the door.
           coalesce(sum(docs) filter (
             where status = any (public.lost_statuses())), 0) lost_docs,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped,
           count(*) filter (where status = 'returned') returned
      from per_order
     group by tag_id, tag_name, tag_created
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'lost_docs',        lost_docs,
        'collected_amount', collected,
        -- The two halves of the cost, so the row reads as a subtraction.
        'doc_cost_amount',  (docs - lost_docs) * (select per_doc from cost),
        'rts_cost_amount',  lost_docs * (select per_doc from cost),
        'cost_amount',      docs * (select per_doc from cost),
        -- Unchanged: the whole cost was always being taken off, the split
        -- above only says how much of it the returns accounted for.
        'profit_amount',    collected - docs * (select per_doc from cost),
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'shipped_count',    shipped,
        'returned_count',   returned,
        'rts_rate', case when shipped = 0 then 0
                         else round(returned::numeric * 100 / shipped, 1)
                    end
      ) as row
      from rolled
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0057_batch_loss_composition.sql <<<

-- =============================================================================
-- 0057_batch_loss_composition.sql — say which kind of loss a batch took
--
-- The batch table already charged every write-off the same way: a document is
-- a document, and its ₱443 is spent whether the parcel came back, the
-- customer blocked us, or they refused it at the door. That was right, and
-- the column calling itself "RTS cost" made it look wrong — batch 102 read
-- "RTS cost −₱1,772" beside "RTS rate 0%", which is true (no courier returned
-- anything; two customers blocked us and two refused) and reads as a bug.
--
-- So the figure keeps its meaning and the page stops calling it RTS. These
-- three counts let the row show what it is actually made of.
--
-- The rate stays returned ÷ shipped. It answers "is the courier failing?",
-- and a customer who blocked us never gave the courier a chance to fail.
-- =============================================================================

create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) orders,
           coalesce(sum(docs), 0) docs,
           -- Documents on orders that earned nothing: the parcel came back,
           -- or the customer went unreachable or said no at the door.
           coalesce(sum(docs) filter (
             where status = any (public.lost_statuses())), 0) lost_docs,
           -- The same documents again, split by how the sale actually died.
           count(*) filter (where status = 'returned') returned_count,
           count(*) filter (where status = 'blocked')  blocked_count,
           count(*) filter (where status = 'rejected') rejected_count,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped
      from per_order
     group by tag_id, tag_name, tag_created
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'lost_docs',        lost_docs,
        'collected_amount', collected,
        -- The two halves of the cost, so the row reads as a subtraction.
        'doc_cost_amount',  (docs - lost_docs) * (select per_doc from cost),
        'rts_cost_amount',  lost_docs * (select per_doc from cost),
        'cost_amount',      docs * (select per_doc from cost),
        'profit_amount',    collected - docs * (select per_doc from cost),
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'returned_count',   returned_count,
        'blocked_count',    blocked_count,
        'rejected_count',   rejected_count,
        'shipped_count',    shipped,
        -- Courier failures only. Blocked and refused orders are losses, but
        -- not deliveries the courier got wrong.
        'rts_rate', case when shipped = 0 then 0
                         else round(returned_count::numeric * 100 / shipped, 1)
                    end
      ) as row
      from rolled
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0058_batch_doc_cost_detail.sql <<<

-- =============================================================================
-- 0058_batch_doc_cost_detail.sql — make the batch cost columns add up on sight
--
-- Two things, both found by someone reading the row and asking a fair
-- question: "119 documents, why is the doc cost only ₱45,629?"
--
-- 1. The answer was "because 16 of those documents are in the Lost cost
--    column beside it" — 103 × 443 = 45,629, 16 × 443 = 7,088, and together
--    they are the full 119 × 443 = 52,717. Nothing was missing, but the Docs
--    column said 119 and the next column quietly priced 103 of them. These
--    counts let each cost name the documents it covers, the way Lost cost
--    already names "11 returned · 5 blocked".
--
-- 2. Cancelled orders were being charged. 13 documents across 8 batches,
--    ₱5,759 of cost against orders the rest of the dashboard treats as though
--    they never happened — sales_summary has excluded cancelled from booked
--    revenue since 0028. Charging the cost of something while refusing to
--    count its revenue is not a conservative estimate, it is two different
--    answers to "did this order exist". Cancelled now drops out of the
--    documents, the cost and the profit alike.
-- =============================================================================

create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) filter (where status <> 'cancelled') orders,
           -- Everything the batch is charged for. Cancelled is out: the order
           -- was pulled before it shipped and earns no revenue line either.
           coalesce(sum(docs) filter (where status <> 'cancelled'), 0) docs,
           coalesce(sum(docs) filter (where status = 'cancelled'), 0) cancelled_docs,
           -- Documents on orders that earned nothing: the parcel came back,
           -- or the customer went unreachable or said no at the door.
           coalesce(sum(docs) filter (
             where status = any (public.lost_statuses())), 0) lost_docs,
           coalesce(sum(docs) filter (where status = 'delivered'), 0) delivered_docs,
           -- The same documents again, split by how the sale actually died.
           count(*) filter (where status = 'returned') returned_count,
           count(*) filter (where status = 'blocked')  blocked_count,
           count(*) filter (where status = 'rejected') rejected_count,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped
      from per_order
     group by tag_id, tag_name, tag_created
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'cancelled_docs',   cancelled_docs,
        'lost_docs',        lost_docs,
        'delivered_docs',   delivered_docs,
        -- Charged documents that are not a write-off: delivered, or still on
        -- their way. Named so the column can show its own count.
        'live_docs',        docs - lost_docs,
        'inflight_docs',    docs - lost_docs - delivered_docs,
        'collected_amount', collected,
        -- The two halves of the cost, so the row reads as a subtraction.
        'doc_cost_amount',  (docs - lost_docs) * (select per_doc from cost),
        'rts_cost_amount',  lost_docs * (select per_doc from cost),
        'cost_amount',      docs * (select per_doc from cost),
        'profit_amount',    collected - docs * (select per_doc from cost),
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'returned_count',   returned_count,
        'blocked_count',    blocked_count,
        'rejected_count',   rejected_count,
        'shipped_count',    shipped,
        -- Courier failures only. Blocked and refused orders are losses, but
        -- not deliveries the courier got wrong.
        'rts_rate', case when shipped = 0 then 0
                         else round(returned_count::numeric * 100 / shipped, 1)
                    end
      ) as row
      from rolled
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0059_batch_blocked_rate.sql <<<

-- =============================================================================
-- 0059_batch_blocked_rate.sql — how often a batch's customers walk away
--
-- The RTS rate answers "is the courier failing?" and nothing else. It could
-- not answer "how many customers did we lose?", and that is now the larger
-- half of the problem: of 30 losses, 15 are customers who blocked us.
--
-- The denominator cannot be the shipped count the RTS rate uses. 14 of those
-- 15 orders were never shipped at all — the customer stops replying while the
-- document is still being processed, long before a parcel exists. Dividing by
-- shipped would quote a blocked rate built on the single blocked order that
-- happened to make it to dispatch and hide the other fourteen.
--
-- So: blocked over orders in the batch. Two rates, two denominators, each the
-- only one its event can honestly take —
--
--   RTS rate      returned ÷ shipped    a delivery that failed
--   Blocked rate  blocked  ÷ orders     a customer who stopped answering
--
-- Cancelled orders are out of both, as they are out of the cost and revenue.
-- =============================================================================

create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with cost as (select public.rts_cost_per_doc() per_doc),
  per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) filter (where status <> 'cancelled') orders,
           -- Everything the batch is charged for. Cancelled is out: the order
           -- was pulled before it shipped and earns no revenue line either.
           coalesce(sum(docs) filter (where status <> 'cancelled'), 0) docs,
           coalesce(sum(docs) filter (where status = 'cancelled'), 0) cancelled_docs,
           -- Documents on orders that earned nothing: the parcel came back,
           -- or the customer went unreachable or said no at the door.
           coalesce(sum(docs) filter (
             where status = any (public.lost_statuses())), 0) lost_docs,
           coalesce(sum(docs) filter (where status = 'delivered'), 0) delivered_docs,
           -- The same documents again, split by how the sale actually died.
           count(*) filter (where status = 'returned') returned_count,
           count(*) filter (where status = 'blocked')  blocked_count,
           count(*) filter (where status = 'rejected') rejected_count,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped
      from per_order
     group by tag_id, tag_name, tag_created
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'cancelled_docs',   cancelled_docs,
        'lost_docs',        lost_docs,
        'delivered_docs',   delivered_docs,
        -- Charged documents that are not a write-off: delivered, or still on
        -- their way. Named so the column can show its own count.
        'live_docs',        docs - lost_docs,
        'inflight_docs',    docs - lost_docs - delivered_docs,
        'collected_amount', collected,
        -- The two halves of the cost, so the row reads as a subtraction.
        'doc_cost_amount',  (docs - lost_docs) * (select per_doc from cost),
        'rts_cost_amount',  lost_docs * (select per_doc from cost),
        'cost_amount',      docs * (select per_doc from cost),
        'profit_amount',    collected - docs * (select per_doc from cost),
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'returned_count',   returned_count,
        'blocked_count',    blocked_count,
        'rejected_count',   rejected_count,
        'shipped_count',    shipped,
        -- Courier failures only, over what was actually dispatched.
        'rts_rate', case when shipped = 0 then 0
                         else round(returned_count::numeric * 100 / shipped, 1)
                    end,
        -- Customers who stopped answering, over every order in the batch:
        -- most of them are blocked before a parcel ever exists.
        'blocked_rate', case when orders = 0 then 0
                             else round(blocked_count::numeric * 100 / orders, 1)
                        end
      ) as row
      from rolled
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0060_cost_per_order_split.sql <<<

-- =============================================================================
-- 0060_cost_per_order_split.sql — stop charging one parcel's postage twice
--
-- 0028 priced everything per document: ₱443 each, being processing 205,
-- shipping 105, commission 33 and ad 100. Two of those four do not behave
-- per document at all.
--
--   An order for three certificates goes out as ONE parcel, so the courier
--   bills once, not three times. And one ad won that one order, not three.
--
-- On 51 multi-document orders that overstated cost by ₱12,614 — enough to
-- make a ₱1,385 three-certificate order look like ₱56 of profit when it
-- actually earned ₱466.
--
-- So the ₱443 splits by how each part is really incurred:
--
--   per document   processing 205 + commission 33 = 238
--   per order      shipping   105 + ad         100 = 205
--
--   cost = documents × 238 + orders × 205
--
-- A single-document order still costs 238 + 205 = ₱443, exactly as before, so
-- nothing moves for the 985 orders that carry one certificate. Only the 51
-- that carry more are repriced.
--
-- Applied everywhere the cost appears, not just the batch table: the headline
-- RTS loss, the per-service breakdown and the lost-orders list all charged
-- the same 443, and a dashboard that quotes two different costs for one
-- returned parcel is worse than one that quotes the wrong one consistently.
-- =============================================================================

-- --- The two halves, read from the same settings rows as before -------------
create or replace function public.cost_per_doc()
returns numeric
language sql
stable
as $function$
  select coalesce(sum(
           case when value ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                then value::numeric else 0 end
         ), 0)
    from app_settings
   where key in ('rts_cost_processing', 'rts_cost_commission');
$function$;

comment on function public.cost_per_doc() is
  'The part of the cost each certificate carries: the PSA and encoder fee, '
  'and the agent commission. Multiplies with order_items.quantity.';

create or replace function public.cost_per_order()
returns numeric
language sql
stable
as $function$
  select coalesce(sum(
           case when value ~ '^\s*[0-9]+(\.[0-9]+)?\s*$'
                then value::numeric else 0 end
         ), 0)
    from app_settings
   where key in ('rts_cost_shipping', 'rts_cost_ad');
$function$;

comment on function public.cost_per_order() is
  'The part of the cost an order carries once however many certificates are '
  'in it: the courier bills per parcel, and one ad won the whole order.';

-- --- Headline figures -------------------------------------------------------
create or replace function public.sales_summary(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with booked as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt,
           coalesce(sum(discount_amount), 0) disc,
           count(*) filter (where discount_amount > 0) disc_cnt
      from orders
     where created_at::date between p_from and p_to
       and status <> 'cancelled'
       and merged_into is null
  ),
  collected as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'delivered'
       and payment_status = 'paid'
       and delivered_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Lost: came back from the courier, written off because the customer became
  -- unreachable, or refused at the door. Same hole in the same pocket.
  returned as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = any (public.lost_statuses())
       and public.order_lost_at(status, returned_at, blocked_at, rejected_at)::date
           between p_from and p_to
       and merged_into is null
  ),
  -- Documents AND orders now, because the cost needs both.
  returned_docs as (
    select coalesce(sum(d.docs), 0) docs, count(*) orders
      from orders o
      join lateral (
        select coalesce(sum(oi.quantity), 0) docs
          from order_items oi where oi.order_id = o.id
      ) d on true
     where o.status = any (public.lost_statuses())
       and public.order_lost_at(o.status, o.returned_at, o.blocked_at, o.rejected_at)::date
           between p_from and p_to
       and o.merged_into is null
  ),
  cancelled as (
    select coalesce(sum(total_amount), 0) amt, count(*) cnt
      from orders
     where status = 'cancelled'
       and cancelled_at::date between p_from and p_to
       and merged_into is null
  ),
  shipped as (
    select count(*) cnt
      from orders
     where shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  ),
  -- Deliberately still 'returned' only. This is the courier's failure rate.
  -- A customer who blocked us never saw a rider, and a customer who refused
  -- the parcel saw one who turned up — neither is the courier failing.
  shipped_returned as (
    select count(*) cnt
      from orders
     where status = 'returned'
       and shipped_at is not null
       and shipped_at::date between p_from and p_to
       and merged_into is null
  ),
  loss as (
    select (select docs from returned_docs) * public.cost_per_doc()
         + (select orders from returned_docs) * public.cost_per_order() amt
  )
  select json_build_object(
    'booked_amount',        (select amt from booked),
    'booked_count',         (select cnt from booked),
    'discount_amount',      (select disc from booked),
    'discount_count',       (select disc_cnt from booked),
    'collected_amount',     (select amt from collected),
    'collected_count',      (select cnt from collected),
    'rts_amount',           (select amt from returned),
    'rts_count',            (select cnt from returned),
    'rts_docs',             (select docs from returned_docs),
    'cost_per_doc',         public.cost_per_doc(),
    'cost_per_order',       public.cost_per_order(),
    'rts_loss_amount',      (select amt from loss),
    'cancelled_amount',     (select amt from cancelled),
    'cancelled_count',      (select cnt from cancelled),
    'net_amount', (select amt from booked) - (select amt from returned),
    'net_after_rts_cost', (select amt from booked)
                  - (select amt from returned)
                  - (select amt from loss),
    'shipped_count',        (select cnt from shipped),
    'shipped_returned_count', (select cnt from shipped_returned),
    'rts_rate', case when (select cnt from shipped) = 0 then 0
                     else round(
                       (select cnt from shipped_returned)::numeric
                       * 100 / (select cnt from shipped), 1)
                end
  );
$function$;

-- --- Per service ------------------------------------------------------------
-- The order-level cost has to be shared out between the services inside the
-- order, or a two-service order would charge its postage twice over again,
-- once under each name. Each document carries its own share: the per-order
-- cost divided by how many documents are in that order.
create or replace function public.sales_by_service(p_from date, p_to date)
returns json
language sql
stable
as $function$
  with verify as (select public.id_verification_fee() fee),
  item_amounts as (
    select s.id, s.name,
           o.status, o.payment_status,
           o.created_at, o.delivered_at,
           public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                                o.rejected_at) as lost_at,
           oi.quantity,
           -- This item's share of the cost: its own documents, plus the slice
           -- of the one-per-order cost those documents account for.
           oi.quantity * public.cost_per_doc()
             + case when sub.order_docs > 0
                    then public.cost_per_order() * oi.quantity / sub.order_docs
                    else 0 end as item_cost,
           case when sub.subtotal > 0
                then gross.amt
                     - least(o.discount_amount, sub.subtotal)
                       * gross.amt / sub.subtotal
                else 0
           end as amount
      from order_items oi
      join services s on s.id = oi.service_id
      join orders   o on o.id = oi.order_id
      join lateral (
        select oi.price_at_order * oi.quantity
               + case when oi.form_details->>'account_type' = 'existing_unknown'
                      then (select fee from verify) else 0 end as amt
      ) gross on true
      join lateral (
        select coalesce(sum(
                 x.price_at_order * x.quantity
                 + case when x.form_details->>'account_type' = 'existing_unknown'
                        then (select fee from verify) else 0 end
               ), 0) subtotal,
               coalesce(sum(x.quantity), 0) order_docs
          from order_items x where x.order_id = o.id
      ) sub on true
  )
  select coalesce(json_agg(row order by (row->>'booked_amount')::numeric desc), '[]'::json)
    from (
      select json_build_object(
        'service_name', name,
        'booked_amount', coalesce(sum(amount) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'), 0),
        'booked_count', count(*) filter (
            where created_at::date between p_from and p_to
              and status <> 'cancelled'),
        'collected_amount', coalesce(sum(amount) filter (
            where status = 'delivered' and payment_status = 'paid'
              and delivered_at::date between p_from and p_to), 0),
        'rts_amount', coalesce(sum(amount) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0),
        'rts_count', count(*) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to),
        'rts_docs', coalesce(sum(quantity) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0),
        'rts_loss_amount', round(coalesce(sum(item_cost) filter (
            where status = any (public.lost_statuses())
              and lost_at::date between p_from and p_to), 0), 2)
      ) as row
      from item_amounts
      group by id, name
    ) t;
$function$;

-- --- The loss list ----------------------------------------------------------
create or replace function public.returned_orders(p_from date, p_to date)
returns json
language sql
stable
as $function$
  select coalesce(json_agg(json_build_object(
           'order_id', o.id,
           'tracking_code', o.tracking_code,
           'customer_name', cu.full_name,
           'city', cu.city,
           'courier_name', c.name,
           'total_amount', o.total_amount,
           'docs', coalesce(d.docs, 0),
           -- One parcel's postage and one ad, however many certificates.
           'loss_amount', coalesce(d.docs, 0) * public.cost_per_doc()
                          + public.cost_per_order(),
           'delivery_attempts', o.delivery_attempts,
           'return_reason', o.return_reason,
           'returned_at', public.order_lost_at(o.status, o.returned_at,
                                               o.blocked_at, o.rejected_at),
           'blocked', o.status = 'blocked',
           'rejected', o.status = 'rejected'
         ) order by public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                                         o.rejected_at) desc), '[]'::json)
    from orders o
    join customers cu on cu.id = o.customer_id
    left join couriers c on c.id = o.courier_id
    left join lateral (
      select sum(oi.quantity) docs from order_items oi where oi.order_id = o.id
    ) d on true
   where o.status = any (public.lost_statuses())
     and public.order_lost_at(o.status, o.returned_at, o.blocked_at,
                              o.rejected_at)::date between p_from and p_to
     and o.merged_into is null;
$function$;

-- --- Per batch --------------------------------------------------------------
create or replace function public.sales_by_batch()
returns json
language sql
stable
as $function$
  with per_order as (
    select t.id tag_id, t.name tag_name, t.created_at tag_created,
           o.id order_id, o.status, o.payment_status,
           o.total_amount, o.shipped_at,
           coalesce((select sum(q.quantity) from order_items q
                      where q.order_id = o.id), 0) docs
      from tags t
      join customer_tags ct on ct.tag_id = t.id
      join orders o on o.customer_id = ct.customer_id
     -- An order merged into another carries no documents and no money; it
     -- would put a second copy of the same job into its batch's figures.
     where o.merged_into is null
  ),
  rolled as (
    select tag_created,
           tag_name,
           count(*) filter (where status <> 'cancelled') orders,
           -- Everything the batch is charged for. Cancelled is out: the order
           -- was pulled before it shipped and earns no revenue line either.
           coalesce(sum(docs) filter (where status <> 'cancelled'), 0) docs,
           coalesce(sum(docs) filter (where status = 'cancelled'), 0) cancelled_docs,
           -- Documents on orders that earned nothing: the parcel came back,
           -- or the customer went unreachable or said no at the door.
           coalesce(sum(docs) filter (
             where status = any (public.lost_statuses())), 0) lost_docs,
           count(*) filter (where status = any (public.lost_statuses())) lost_orders,
           coalesce(sum(docs) filter (where status = 'delivered'), 0) delivered_docs,
           -- The same orders again, split by how the sale actually died.
           count(*) filter (where status = 'returned') returned_count,
           count(*) filter (where status = 'blocked')  blocked_count,
           count(*) filter (where status = 'rejected') rejected_count,
           coalesce(sum(total_amount) filter (
             where status = 'delivered' and payment_status = 'paid'), 0) collected,
           coalesce(sum(total_amount) filter (
             where status = any (public.lost_statuses())), 0) lost_amount,
           count(*) filter (where status = any (public.lost_statuses())) lost_count,
           count(*) filter (where shipped_at is not null) shipped
      from per_order
     group by tag_id, tag_name, tag_created
  ),
  costed as (
    select *,
           -- Documents and orders that are still earning or already earned.
           docs - lost_docs           live_docs,
           orders - lost_orders       live_orders,
           (docs - lost_docs) * public.cost_per_doc()
             + (orders - lost_orders) * public.cost_per_order() doc_cost,
           lost_docs * public.cost_per_doc()
             + lost_orders * public.cost_per_order()            lost_cost
      from rolled
  )
  select coalesce(json_agg(row order by tag_created desc), '[]'::json)
    from (
      select tag_created, json_build_object(
        'batch_name',       tag_name,
        'orders',           orders,
        'docs',             docs,
        'cancelled_docs',   cancelled_docs,
        'lost_docs',        lost_docs,
        'delivered_docs',   delivered_docs,
        'live_docs',        live_docs,
        'inflight_docs',    live_docs - delivered_docs,
        'collected_amount', collected,
        -- The two halves of the cost, so the row reads as a subtraction.
        'doc_cost_amount',  doc_cost,
        'rts_cost_amount',  lost_cost,
        'cost_amount',      doc_cost + lost_cost,
        'profit_amount',    collected - doc_cost - lost_cost,
        'lost_amount',      lost_amount,
        'lost_count',       lost_count,
        'returned_count',   returned_count,
        'blocked_count',    blocked_count,
        'rejected_count',   rejected_count,
        'shipped_count',    shipped,
        -- Courier failures only, over what was actually dispatched.
        'rts_rate', case when shipped = 0 then 0
                         else round(returned_count::numeric * 100 / shipped, 1)
                    end,
        -- Customers who stopped answering, over every order in the batch:
        -- most of them are blocked before a parcel ever exists.
        'blocked_rate', case when orders = 0 then 0
                             else round(blocked_count::numeric * 100 / orders, 1)
                        end
      ) as row
      from costed
      -- The newest two dozen. A batch a year old is history, and a dashboard
      -- table that grows without limit stops being readable long before that.
      order by tag_created desc
      limit 24
    ) z;
$function$;


-- >>> 0061_deleted_orders.sql <<<

-- =============================================================================
-- 0061_deleted_orders.sql — somewhere for a deleted order to land
--
-- Staff need to remove an order encoded by mistake: the wrong customer, a
-- duplicate, a test row. Cancelling is the wrong tool — a cancelled order is
-- a real order that did not proceed, and it stays in the counts as one.
--
-- But a delete on a money record with no trace is the same trap as the
-- Blocked button was before it had an undo, and worse: the foreign keys
-- cascade, so the items, the status history, the receipts and the supplier
-- notes all go with it. Pressing it on the wrong row would be unrecoverable.
--
-- So every delete writes the whole order here first — the row, its items and
-- its history, as JSON — with who removed it and why. The order really is
-- gone from the board and from every figure, which is what was asked for; it
-- is simply not gone from the record of having existed. Restoring one is a
-- deliberate act with SQL, not a button, because needing it should be rare.
-- =============================================================================

create table if not exists deleted_orders (
  id uuid primary key default gen_random_uuid(),
  -- Not a foreign key: the order it names no longer exists. That is the point.
  order_id uuid not null,
  tracking_code text not null,
  customer_name text,
  status text,
  total_amount numeric,
  -- The order row, its items and its history, exactly as they were.
  snapshot jsonb not null,
  reason text not null,
  deleted_by uuid references staff_users(id),
  deleted_at timestamptz not null default now()
);

create index if not exists deleted_orders_deleted_at_idx
  on deleted_orders (deleted_at desc);
create index if not exists deleted_orders_tracking_code_idx
  on deleted_orders (tracking_code);

comment on table deleted_orders is
  'Orders removed as encoding mistakes, kept whole so a wrong press can be '
  'undone by hand. Nothing reads this table on the dashboard: a deleted '
  'order counts towards no revenue, no loss and no rate.';

alter table deleted_orders enable row level security;

-- Readable by staff so someone can see what was removed and by whom, and
-- insertable by staff because the delete runs as the person pressing it.
-- There is deliberately no update or delete policy: the record of a deletion
-- is not itself editable, or the audit trail would be worth nothing.
drop policy if exists deleted_orders_staff_select on deleted_orders;
create policy deleted_orders_staff_select on deleted_orders
  for select using (is_staff());

drop policy if exists deleted_orders_staff_insert on deleted_orders;
create policy deleted_orders_staff_insert on deleted_orders
  for insert with check (is_staff());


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
