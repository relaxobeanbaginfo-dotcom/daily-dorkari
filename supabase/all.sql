-- Daily Dorkari: complete database setup (v1 to v10). Run once in the SQL Editor.
begin;

-- ##### setup
-- =====================================================================
-- Daily Dorkari: database setup for Supabase.
-- Run once in Supabase: SQL Editor -> New query -> paste -> Run.
-- Safe to run again: it only creates what is missing and replaces functions.
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------- tables ----------
-- Store data as documents: 'public' (catalogue, settings, site text, reviews,
-- coupons) is readable by everyone; 'private' (gift cards, suppliers, logs)
-- only by staff.
create table if not exists public.store_docs (
  key text primary key check (key in ('public', 'private')),
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- Staff who can open the admin. They sign in with Supabase Auth (email + password).
create table if not exists public.staff (
  email text primary key,
  name text not null default '',
  role text not null check (role in ('Owner', 'Manager', 'Inventory', 'Support')),
  created_at timestamptz not null default now()
);

create sequence if not exists public.order_seq start 1001;

create table if not exists public.orders (
  id text primary key,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  phone text not null default '',
  status text not null default 'Placed',
  trx_id text,
  data jsonb not null
);
create index if not exists orders_created_idx on public.orders (created_at desc);
-- One transaction ID can pay for only one order (unless that payment was rejected).
create unique index if not exists orders_trx_unique on public.orders (upper(trx_id))
  where trx_id is not null and coalesce(data -> 'manualPay' ->> 'status', '') <> 'rejected';

create table if not exists public.chat_messages (
  id bigserial primary key,
  session_id text not null check (length(session_id) between 8 and 80),
  sender text not null check (sender in ('customer', 'agent', 'bot')),
  text text not null check (length(text) between 1 and 2000),
  name text,
  phone text,
  at timestamptz not null default now()
);
create index if not exists chat_session_idx on public.chat_messages (session_id, id);

-- Forms customers send: returns, reviews, business applications, contact, newsletter, gift card requests.
create table if not exists public.submissions (
  id bigserial primary key,
  kind text not null check (kind in ('return', 'review', 'b2b', 'contact', 'newsletter', 'gift_request')),
  data jsonb not null,
  status text not null default 'new',
  at timestamptz not null default now()
);
create index if not exists submissions_at_idx on public.submissions (at desc);

-- ---------- who is staff ----------
create or replace function public.staff_role() returns text
language sql stable security definer set search_path = public as $$
  select role from public.staff
  where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  limit 1;
$$;

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select public.staff_role() is not null;
$$;

-- ---------- row level security ----------
alter table public.store_docs enable row level security;
alter table public.staff enable row level security;
alter table public.orders enable row level security;
alter table public.chat_messages enable row level security;
alter table public.submissions enable row level security;

drop policy if exists docs_read on public.store_docs;
create policy docs_read on public.store_docs for select using (key = 'public' or public.is_staff());
drop policy if exists docs_insert on public.store_docs;
create policy docs_insert on public.store_docs for insert with check (public.is_staff());
drop policy if exists docs_update on public.store_docs;
create policy docs_update on public.store_docs for update using (public.is_staff()) with check (public.is_staff());

drop policy if exists staff_read on public.staff;
create policy staff_read on public.staff for select using (public.is_staff());
drop policy if exists staff_write on public.staff;
create policy staff_write on public.staff for all using (public.staff_role() = 'Owner') with check (public.staff_role() = 'Owner');

drop policy if exists orders_staff_read on public.orders;
create policy orders_staff_read on public.orders for select using (public.is_staff());
drop policy if exists orders_staff_update on public.orders;
create policy orders_staff_update on public.orders for update using (public.is_staff()) with check (public.is_staff());
drop policy if exists orders_staff_insert on public.orders;
create policy orders_staff_insert on public.orders for insert with check (public.is_staff());
drop policy if exists orders_owner_delete on public.orders;
create policy orders_owner_delete on public.orders for delete using (public.staff_role() in ('Owner', 'Manager'));

drop policy if exists chat_staff_read on public.chat_messages;
create policy chat_staff_read on public.chat_messages for select using (public.is_staff());
drop policy if exists chat_staff_insert on public.chat_messages;
create policy chat_staff_insert on public.chat_messages for insert with check (public.is_staff() and sender = 'agent');

drop policy if exists sub_staff_read on public.submissions;
create policy sub_staff_read on public.submissions for select using (public.is_staff());
drop policy if exists sub_staff_update on public.submissions;
create policy sub_staff_update on public.submissions for update using (public.is_staff()) with check (public.is_staff());
drop policy if exists sub_staff_delete on public.submissions;
create policy sub_staff_delete on public.submissions for delete using (public.is_staff());

-- ---------- customer actions (run with the server's rights, checked inside) ----------

-- Place an order. The server re-checks every price, the stock, delivery charge,
-- coupon and gift card, takes the stock, and gives the order its number.
create or replace function public.place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pub jsonb; priv jsonb; prods jsonb; st jsonb;
  it jsonb; pi int; vi int; prod jsonb; var jsonb;
  qty int; unit int; min_unit int; price int; stock int;
  subtotal int := 0; discount int := 0; shipping int := 0; cod_fee int := 0; gift_used int := 0; total int;
  cpn jsonb; code text; free_ship boolean := false; zone jsonb; free_over int;
  gc_code text; gi int; bal int;
  new_id text; trx text; pay text; mp jsonb; phone text;
begin
  if p is null or jsonb_typeof(p -> 'items') <> 'array' or jsonb_array_length(p -> 'items') = 0 then
    raise exception 'Your cart is empty.';
  end if;
  if jsonb_array_length(p -> 'items') > 50 then raise exception 'Too many items in one order.'; end if;

  phone := regexp_replace(coalesce(p -> 'customer' ->> 'phone', ''), '[\s-]', '', 'g');
  if phone !~ '^(\+?880|0)1[3-9][0-9]{8}$' then raise exception 'Enter a valid Bangladeshi mobile number.'; end if;
  if length(coalesce(p -> 'customer' ->> 'name', '')) = 0 then raise exception 'Enter your name.'; end if;

  select data into pub from store_docs where key = 'public' for update;
  if pub is null then raise exception 'The shop is not set up yet. Please try again later.'; end if;
  prods := coalesce(pub -> 'products', '[]'::jsonb);
  st := coalesce(pub -> 'settings', '{}'::jsonb);

  for it in select * from jsonb_array_elements(p -> 'items') loop
    select (e.ord - 1)::int, e.val into pi, prod
      from jsonb_array_elements(prods) with ordinality as e(val, ord)
      where e.val ->> 'id' = it ->> 'productId' limit 1;
    if prod is null then raise exception 'A product in your cart is no longer available. Please refresh.'; end if;
    select (e.ord - 1)::int, e.val into vi, var
      from jsonb_array_elements(prod -> 'variants') with ordinality as e(val, ord)
      where e.val ->> 'id' = it ->> 'variantId' limit 1;
    if var is null then raise exception '% : that option is no longer available.', prod ->> 'name'; end if;

    qty := coalesce((it ->> 'qty')::int, 0);
    if qty < 1 or qty > 99 then raise exception 'Check the quantity for %.', prod ->> 'name'; end if;
    stock := coalesce((var ->> 'stock')::int, 0);
    if stock < qty then raise exception '% (%) has only % left.', prod ->> 'name', var ->> 'label', stock; end if;

    price := (prod ->> 'price')::int;
    min_unit := price;
    if coalesce((st -> 'wholesale' ->> 'on')::boolean, false) and qty >= coalesce((st -> 'wholesale' ->> 'minQty')::int, 9999) then
      min_unit := round(price * (1 - coalesce((st -> 'wholesale' ->> 'pct')::numeric, 0) / 100));
    end if;
    unit := coalesce((it ->> 'unit')::int, price);
    if unit < min_unit or unit > price then raise exception 'Prices have changed. Please refresh the page and try again.'; end if;
    subtotal := subtotal + unit * qty;

    prods := jsonb_set(prods, array[pi::text, 'variants', vi::text, 'stock'], to_jsonb(stock - qty));
    prod := null; var := null;
  end loop;

  -- coupon
  code := upper(trim(coalesce(p ->> 'couponCode', '')));
  if code <> '' then
    select c into cpn from jsonb_array_elements(coalesce(pub -> 'coupons', '[]'::jsonb)) c
      where upper(c ->> 'code') = code and coalesce((c ->> 'active')::boolean, false) limit 1;
    if cpn is null then raise exception 'That coupon is not valid.'; end if;
    if subtotal < coalesce((cpn ->> 'min')::int, 0) then raise exception 'Coupon % needs a bigger order.', code; end if;
    if cpn ->> 'type' = 'percent' then discount := round(subtotal * (cpn ->> 'value')::numeric / 100);
    elsif cpn ->> 'type' = 'fixed' then discount := (cpn ->> 'value')::int;
    elsif cpn ->> 'type' = 'ship' then free_ship := true; end if;
  end if;
  discount := least(discount, subtotal);

  -- delivery
  select z into zone from jsonb_array_elements(coalesce(st -> 'zones', '[]'::jsonb)) z
    where z ->> 'zone' = coalesce(p -> 'customer' ->> 'zone', '') limit 1;
  if zone is null then zone := coalesce(st -> 'zones' -> 0, '{"fee":0}'::jsonb); end if;
  free_over := coalesce((st ->> 'freeOver')::int, 0);
  if p ->> 'delivery' = 'Store pickup' and coalesce((st ->> 'pickup')::boolean, false) then shipping := 0;
  elsif free_ship or coalesce((st ->> 'freeAll')::boolean, false) or (free_over > 0 and subtotal - discount >= free_over) then shipping := 0;
  else shipping := coalesce((zone ->> 'fee')::int, 0); end if;

  pay := coalesce(p ->> 'payment', '');
  if pay = 'Cash on delivery' then
    if not coalesce((st -> 'pay' -> 'cod' ->> 'on')::boolean, true) then raise exception 'Cash on delivery is not available.'; end if;
    cod_fee := coalesce((st ->> 'codFee')::int, 0);
  end if;

  total := subtotal - discount + shipping + cod_fee;

  -- gift card (kept in the private document)
  gc_code := upper(trim(coalesce(p ->> 'giftCode', '')));
  if gc_code <> '' and coalesce((st -> 'gift' ->> 'on')::boolean, false) then
    select data into priv from store_docs where key = 'private' for update;
    select (e.ord - 1)::int, (e.val ->> 'balance')::int into gi, bal
      from jsonb_array_elements(coalesce(priv -> 'giftCards', '[]'::jsonb)) with ordinality as e(val, ord)
      where upper(e.val ->> 'code') = gc_code limit 1;
    if gi is null then raise exception 'Gift card not found.'; end if;
    gift_used := least(coalesce(bal, 0), total);
    if gift_used > 0 then
      update store_docs set data = jsonb_set(data, array['giftCards', gi::text, 'balance'], to_jsonb(bal - gift_used)), updated_at = now()
        where key = 'private';
    end if;
  end if;
  total := total - gift_used;

  if coalesce((p ->> 'total')::int, -1) <> total then
    raise exception 'Prices have changed. Please refresh the page and try again.';
  end if;

  -- manual bKash / Nagad / Rocket payment
  mp := p -> 'manualPay';
  if mp is not null and jsonb_typeof(mp) = 'object' then
    trx := upper(trim(coalesce(mp ->> 'trxId', '')));
    if trx !~ '^[A-Z0-9]{6,14}$' then raise exception 'Enter the transaction ID (TrxID) from your payment message.'; end if;
    mp := mp || jsonb_build_object('trxId', trx, 'status', 'pending', 'amount', total, 'at', now());
  else
    mp := null;
  end if;

  new_id := 'DD' || nextval('order_seq');
  begin
    insert into orders (id, phone, status, trx_id, data) values (
      new_id, phone, 'Placed', trx,
      p || jsonb_build_object(
        'id', new_id, 'createdAt', to_char(now() at time zone 'Asia/Dhaka', 'YYYY-MM-DD'),
        'subtotal', subtotal, 'discount', discount, 'shipping', shipping, 'codFee', cod_fee,
        'giftUsed', gift_used, 'loyaltyUsed', 0, 'total', total, 'status', 'Placed',
        'paymentStatus', case when mp is not null then 'Awaiting verification' when pay = 'Cash on delivery' then 'Due on delivery' else 'Pending' end,
        'manualPay', coalesce(mp, 'null'::jsonb),
        'timeline', jsonb_build_array(jsonb_build_object('status', 'Placed', 'at', to_char(now() at time zone 'Asia/Dhaka', 'YYYY-MM-DD')))
      )
    );
  exception when unique_violation then
    raise exception 'That transaction ID is already used on another order. Check the ID, or contact us.';
  end;

  update store_docs set data = jsonb_set(data, '{products}', prods), updated_at = now() where key = 'public';

  return (select data from orders where id = new_id);
end;
$$;

-- Track an order with its number and the last 4 digits (or all) of the phone number.
create or replace function public.track_order(p_id text, p_phone text) returns jsonb
language sql stable security definer set search_path = public as $$
  select data - 'customer' || jsonb_build_object('customer', jsonb_build_object('name', data -> 'customer' ->> 'name'))
  from public.orders
  where id = upper(trim(p_id))
    and length(regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g')) >= 4
    and right(phone, 4) = right(regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g'), 4)
  limit 1;
$$;

-- Live chat for customers: send and read one conversation (its id is a long random code).
create or replace function public.chat_send(p_session text, p_sender text, p_text text, p_name text default null, p_phone text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare new_id bigint; recent int;
begin
  if p_sender not in ('customer', 'bot') then raise exception 'Not allowed.'; end if;
  select count(*) into recent from chat_messages where session_id = p_session and at > now() - interval '1 minute';
  if recent > 20 then raise exception 'Please wait a moment before sending more messages.'; end if;
  insert into chat_messages (session_id, sender, text, name, phone)
    values (p_session, p_sender, left(trim(p_text), 2000), nullif(left(trim(coalesce(p_name, '')), 80), ''), nullif(left(trim(coalesce(p_phone, '')), 20), ''))
    returning id into new_id;
  return new_id;
end;
$$;

create or replace function public.chat_get(p_session text, p_after bigint default 0)
returns setof public.chat_messages language sql stable security definer set search_path = public as $$
  select * from public.chat_messages where session_id = p_session and id > coalesce(p_after, 0) order by id limit 200;
$$;

-- Customer forms.
create or replace function public.submit_form(p_kind text, p_data jsonb) returns bigint
language plpgsql security definer set search_path = public as $$
declare new_id bigint;
begin
  if length(p_data::text) > 8000 then raise exception 'That message is too long.'; end if;
  insert into submissions (kind, data) values (p_kind, p_data) returning id into new_id;
  return new_id;
end;
$$;

-- Gift card balance check at checkout.
create or replace function public.gift_balance(p_code text) returns int
language sql stable security definer set search_path = public as $$
  select (c ->> 'balance')::int
  from public.store_docs d, jsonb_array_elements(coalesce(d.data -> 'giftCards', '[]'::jsonb)) c
  where d.key = 'private' and upper(c ->> 'code') = upper(trim(p_code))
  limit 1;
$$;

-- ---------- permissions ----------
revoke all on function public.place_order(jsonb) from public;
grant execute on function public.place_order(jsonb) to anon, authenticated;
grant execute on function public.track_order(text, text) to anon, authenticated;
grant execute on function public.chat_send(text, text, text, text, text) to anon, authenticated;
grant execute on function public.chat_get(text, bigint) to anon, authenticated;
grant execute on function public.submit_form(text, jsonb) to anon, authenticated;
grant execute on function public.gift_balance(text) to anon, authenticated;
grant execute on function public.is_staff() to anon, authenticated;
grant execute on function public.staff_role() to anon, authenticated;

grant select on public.store_docs to anon, authenticated;
grant insert, update on public.store_docs to authenticated;
grant select, insert, update, delete on public.staff to authenticated;
grant select, insert, update, delete on public.orders to authenticated;
grant select, insert on public.chat_messages to authenticated;
grant usage, select on sequence public.chat_messages_id_seq to authenticated;
grant select, update, delete on public.submissions to authenticated;

-- ---------- photo storage ----------
insert into storage.buckets (id, name, public)
values ('media', 'media', true)
on conflict (id) do update set public = true;

drop policy if exists media_read on storage.objects;
create policy media_read on storage.objects for select using (bucket_id = 'media');
drop policy if exists media_staff_insert on storage.objects;
create policy media_staff_insert on storage.objects for insert to authenticated with check (bucket_id = 'media' and public.is_staff());
drop policy if exists media_staff_update on storage.objects;
create policy media_staff_update on storage.objects for update to authenticated using (bucket_id = 'media' and public.is_staff());
drop policy if exists media_staff_delete on storage.objects;
create policy media_staff_delete on storage.objects for delete to authenticated using (bucket_id = 'media' and public.is_staff());

-- ##### v2_accounts_alerts
-- =====================================================================
-- Daily Dorkari v2: customer accounts, new-order alerts (email + WhatsApp),
-- automatic bKash / Nagad / Rocket payment checks.
-- Run in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.
-- =====================================================================
create extension if not exists pgcrypto;
create extension if not exists pg_net;

-- last 10 digits of a Bangladeshi mobile number, so 017..., 88017... and +88017... match
create or replace function public.phone10(p text) returns text language sql immutable as $$
  select right(regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g'), 10)
$$;

-- ---------------------------------------------------------------------
-- 1. Customer accounts (made automatically at checkout)
-- ---------------------------------------------------------------------
create table if not exists public.customers (
  phone10 text primary key,
  phone text not null,
  name text not null default '',
  email text not null default '',
  pass_hash text,
  fails int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now(),
  last_login timestamptz
);
create table if not exists public.customer_sessions (
  token_hash text primary key,
  phone10 text not null references public.customers(phone10) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.customers enable row level security;
alter table public.customer_sessions enable row level security;
drop policy if exists customers_staff_read on public.customers;
create policy customers_staff_read on public.customers for select using (public.is_staff());
grant select on public.customers to authenticated;

create or replace function public._new_session(p10 text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare tok text := encode(gen_random_bytes(24), 'hex');
begin
  insert into customer_sessions (token_hash, phone10) values (encode(digest(tok, 'sha256'), 'hex'), p10);
  delete from customer_sessions where phone10 = p10 and created_at < now() - interval '180 days';
  return tok;
end $$;

-- Right after an order: make the account (or sign in if it already exists).
create or replace function public.customer_after_order(p_order text, p_phone text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := phone10(p_phone); o record; c record;
begin
  if length(coalesce(p_password, '')) < 6 then raise exception 'Choose a password of at least 6 characters.'; end if;
  select * into o from orders where id = upper(trim(p_order)) and phone10(phone) = p10 and created_at > now() - interval '2 hours';
  if not found then raise exception 'Order not found for this number.'; end if;
  select * into c from customers where phone10 = p10;
  if not found then
    insert into customers (phone10, phone, name, email, pass_hash, last_login)
      values (p10, o.phone, coalesce(o.data -> 'customer' ->> 'name', ''), coalesce(o.data -> 'customer' ->> 'email', ''), crypt(p_password, gen_salt('bf')), now());
  elsif c.pass_hash is null then
    update customers set pass_hash = crypt(p_password, gen_salt('bf')), last_login = now() where phone10 = p10;
  elsif c.pass_hash <> crypt(p_password, c.pass_hash) then
    return jsonb_build_object('exists', true);
  else
    update customers set last_login = now(), name = coalesce(nullif(o.data -> 'customer' ->> 'name', ''), name) where phone10 = p10;
  end if;
  return jsonb_build_object('token', _new_session(p10), 'name', coalesce(o.data -> 'customer' ->> 'name', ''), 'phone', o.phone);
end $$;

create or replace function public.customer_login(p_phone text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := phone10(p_phone); c record;
begin
  select * into c from customers where phone10 = p10;
  if not found or c.pass_hash is null then raise exception 'No account for this number yet. Your account is made when you place your first order.'; end if;
  if c.locked_until is not null and c.locked_until > now() then raise exception 'Too many wrong tries. Please wait 15 minutes, or contact us.'; end if;
  if c.pass_hash <> crypt(coalesce(p_password, ''), c.pass_hash) then
    update customers set fails = fails + 1, locked_until = case when fails + 1 >= 8 then now() + interval '15 minutes' end where phone10 = p10;
    raise exception 'Wrong mobile number or password.';
  end if;
  update customers set fails = 0, locked_until = null, last_login = now() where phone10 = p10;
  return jsonb_build_object('token', _new_session(p10), 'name', c.name, 'phone', c.phone, 'email', c.email);
end $$;

create or replace function public._customer_of(p_token text) returns text
language sql stable security definer set search_path = public, extensions as $$
  select phone10 from customer_sessions where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex')
$$;

create or replace function public.customer_orders(p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token); c record;
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  select * into c from customers where phone10 = p10;
  return jsonb_build_object(
    'name', c.name, 'phone', c.phone, 'email', c.email,
    'orders', coalesce((select jsonb_agg(data order by created_at desc) from orders where phone10(phone) = p10), '[]'::jsonb));
end $$;

create or replace function public.customer_logout(p_token text) returns void
language sql security definer set search_path = public, extensions as $$
  delete from customer_sessions where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex')
$$;

create or replace function public.customer_set_password(p_token text, p_old text, p_new text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token); c record;
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'Choose a password of at least 6 characters.'; end if;
  select * into c from customers where phone10 = p10;
  if c.pass_hash <> crypt(coalesce(p_old, ''), c.pass_hash) then raise exception 'Your current password is not right.'; end if;
  update customers set pass_hash = crypt(p_new, gen_salt('bf')) where phone10 = p10;
end $$;

-- Staff: set a new password for a customer who forgot theirs.
create or replace function public.staff_reset_customer(p_phone text, p_new text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not is_staff() then raise exception 'Staff only.'; end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'Use at least 6 characters.'; end if;
  update customers set pass_hash = crypt(p_new, gen_salt('bf')), fails = 0, locked_until = null where phone10 = phone10(p_phone);
  if not found then raise exception 'No customer with this number.'; end if;
  delete from customer_sessions where phone10 = phone10(p_phone);
end $$;

-- ---------------------------------------------------------------------
-- 2. Alert settings (Owner and Manager only) and the send log
-- ---------------------------------------------------------------------
create table if not exists public.alert_settings (
  id int primary key default 1 check (id = 1),
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
insert into public.alert_settings (id, data) values (1, jsonb_build_object('sms_secret', encode(gen_random_bytes(18), 'hex')))
  on conflict (id) do nothing;
alter table public.alert_settings enable row level security;
drop policy if exists alert_settings_rw on public.alert_settings;
create policy alert_settings_rw on public.alert_settings for all
  using (public.staff_role() in ('Owner', 'Manager')) with check (public.staff_role() in ('Owner', 'Manager'));
grant select, update on public.alert_settings to authenticated;

create table if not exists public.alert_log (
  id bigserial primary key,
  at timestamptz not null default now(),
  channel text not null,
  target text not null default '',
  order_id text,
  request_id bigint,
  note text not null default ''
);
alter table public.alert_log enable row level security;
drop policy if exists alert_log_read on public.alert_log;
create policy alert_log_read on public.alert_log for select using (public.is_staff());
grant select on public.alert_log to authenticated;

create or replace function public._urlenc(t text) returns text language plpgsql immutable as $$
declare r text := ''; b bytea := convert_to(coalesce(t, ''), 'UTF8'); i int; c int;
begin
  for i in 0 .. length(b) - 1 loop
    c := get_byte(b, i);
    if (c between 48 and 57) or (c between 65 and 90) or (c between 97 and 122) or c in (45, 46, 95, 126) then r := r || chr(c);
    else r := r || '%' || upper(lpad(to_hex(c), 2, '0')); end if;
  end loop;
  return r;
end $$;

create or replace function public._send_email(cfg jsonb, to_email text, subject text, html text, oid text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare rid bigint;
begin
  if coalesce(cfg ->> 'brevo_key', '') = '' or coalesce(cfg ->> 'from_email', '') = '' or coalesce(to_email, '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return; end if;
  select net.http_post(
    url := 'https://api.brevo.com/v3/smtp/email',
    body := jsonb_build_object('sender', jsonb_build_object('name', coalesce(nullif(cfg ->> 'from_name', ''), 'Daily Dorkari'), 'email', cfg ->> 'from_email'),
      'to', jsonb_build_array(jsonb_build_object('email', to_email)), 'subject', subject, 'htmlContent', html),
    headers := jsonb_build_object('api-key', cfg ->> 'brevo_key', 'content-type', 'application/json', 'accept', 'application/json')
  ) into rid;
  insert into alert_log (channel, target, order_id, request_id, note) values ('email', to_email, oid, rid, subject);
end $$;

create or replace function public._send_whatsapp(cfg jsonb, msg text, oid text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare rid bigint; ph text := regexp_replace(coalesce(cfg ->> 'wa_phone', ''), '[^0-9]', '', 'g');
begin
  if ph = '' or coalesce(cfg ->> 'wa_key', '') = '' then return; end if;
  if length(ph) = 11 and left(ph, 1) = '0' then ph := '88' || ph; end if;
  select net.http_get(url := 'https://api.callmebot.com/whatsapp.php?phone=%2B' || ph || '&apikey=' || _urlenc(cfg ->> 'wa_key') || '&text=' || _urlenc(msg)) into rid;
  insert into alert_log (channel, target, order_id, request_id, note) values ('whatsapp', '+' || ph, oid, rid, left(msg, 80));
end $$;

create or replace function public._money(n numeric) returns text language sql immutable as $$
  select 'Tk ' || to_char(coalesce(n, 0), 'FM999,999,999')
$$;

create or replace function public._order_lines(d jsonb) returns text language sql immutable as $$
  select coalesce(string_agg((it ->> 'name') || ' x ' || (it ->> 'qty'), E'\n'), '') from jsonb_array_elements(coalesce(d -> 'items', '[]'::jsonb)) it
$$;

create or replace function public.alert_new_order() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; d jsonb; site text; lines text; msg text; html text; em text;
begin
  select data into cfg from alert_settings where id = 1;
  select data into d from orders where id = new.id;  -- fresh: the payment may already be verified
  d := coalesce(d, new.data);
  if cfg is null then return new; end if;
  site := coalesce(nullif(cfg ->> 'site_url', ''), 'https://dailydorkari.com');
  lines := _order_lines(d);
  -- WhatsApp to the shop
  if coalesce((cfg ->> 'wa_on')::boolean, false) then
    msg := 'New order ' || new.id || E'\n' || coalesce(d -> 'customer' ->> 'name', '') || ' ' || new.phone || E'\n' || lines ||
      E'\nTotal ' || _money((d ->> 'total')::numeric) || ' (' || coalesce(d ->> 'payment', '') || ')' ||
      case when d -> 'manualPay' ->> 'trxId' is not null then E'\nTrxID ' || (d -> 'manualPay' ->> 'trxId') else '' end ||
      E'\n' || site || '/#/admin/orders';
    perform _send_whatsapp(cfg, msg, new.id);
  end if;
  -- email to the shop
  if coalesce((cfg ->> 'email_on')::boolean, false) then
    html := '<h2>New order ' || new.id || '</h2><p><b>' || coalesce(d -> 'customer' ->> 'name', '') || '</b>, ' || new.phone || '<br>' ||
      coalesce(d -> 'customer' ->> 'address', '') || ' (' || coalesce(d -> 'customer' ->> 'zone', '') || ')</p><p>' || replace(lines, E'\n', '<br>') ||
      '</p><p><b>Total ' || _money((d ->> 'total')::numeric) || '</b> · ' || coalesce(d ->> 'payment', '') || ' · ' || coalesce(d ->> 'paymentStatus', '') ||
      '</p><p><a href="' || site || '/#/admin/orders">Open the admin</a></p>';
    for em in select trim(x) from unnest(string_to_array(coalesce(cfg ->> 'admin_emails', ''), ',')) x loop
      perform _send_email(cfg, em, 'New order ' || new.id || ' · ' || _money((d ->> 'total')::numeric), html, new.id);
    end loop;
  end if;
  -- confirmation email to the customer
  if coalesce((cfg ->> 'customer_email_on')::boolean, false) and coalesce(d -> 'customer' ->> 'email', '') <> '' then
    html := '<h2>Thank you for your order!</h2><p>Hi ' || coalesce(d -> 'customer' ->> 'name', '') || ', we have received order <b>' || new.id ||
      '</b>. We will call you to confirm it soon.</p><p>' || replace(lines, E'\n', '<br>') || '</p><p><b>Total ' || _money((d ->> 'total')::numeric) ||
      '</b> · ' || coalesce(d ->> 'payment', '') || '</p><p>See your order any time: <a href="' || site || '/#/account">' || site || '/#/account</a></p><p>Daily Dorkari</p>';
    perform _send_email(cfg, d -> 'customer' ->> 'email', 'Your Daily Dorkari order ' || new.id, html, new.id);
  end if;
  return new;
exception when others then
  insert into alert_log (channel, order_id, note) values ('error', new.id, sqlerrm);
  return new;
end $$;
drop trigger if exists orders_alert on public.orders;
drop trigger if exists orders_b_alert on public.orders;
create trigger orders_b_alert after insert on public.orders for each row execute function public.alert_new_order();

-- Staff: send a test message to check the settings.
create or replace function public.alert_test() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; em text; n int := 0;
begin
  if public.staff_role() not in ('Owner', 'Manager') then raise exception 'Owner or Manager only.'; end if;
  select data into cfg from alert_settings where id = 1;
  if coalesce(cfg ->> 'wa_phone', '') <> '' and coalesce(cfg ->> 'wa_key', '') <> '' then
    perform _send_whatsapp(cfg, 'Test from your Daily Dorkari admin: WhatsApp alerts work.', null); n := n + 1;
  end if;
  for em in select trim(x) from unnest(string_to_array(coalesce(cfg ->> 'admin_emails', ''), ',')) x where trim(x) <> '' loop
    perform _send_email(cfg, em, 'Test from your Daily Dorkari admin', '<p>Email alerts work.</p>', null); n := n + 1;
  end loop;
  return n || ' test message(s) sent';
end $$;

-- What happened to each message (the reply from Brevo or CallMeBot).
create or replace function public.alert_recent() returns jsonb
language sql stable security definer set search_path = public, extensions, net as $$
  select coalesce(jsonb_agg(x order by x.at desc), '[]'::jsonb) from (
    select l.at, l.channel, l.target, l.order_id, l.note, r.status_code, left(coalesce(r.error_msg, r.content::text, ''), 160) as reply
    from alert_log l left join net._http_response r on r.id = l.request_id
    where public.is_staff() order by l.at desc limit 20) x
$$;

-- ---------------------------------------------------------------------
-- 3. Automatic payment checks from forwarded bKash / Nagad / Rocket SMS
-- ---------------------------------------------------------------------
create table if not exists public.payments_in (
  id bigserial primary key,
  at timestamptz not null default now(),
  provider text not null,
  trx_id text not null,
  amount numeric not null,
  sender text not null default '',
  raw text not null,
  order_id text
);
create unique index if not exists payments_in_trx on public.payments_in (provider, upper(trx_id));
alter table public.payments_in enable row level security;
drop policy if exists payments_in_read on public.payments_in;
create policy payments_in_read on public.payments_in for select using (public.is_staff());
grant select on public.payments_in to authenticated;

-- Match a received payment to an order with the same TrxID; amount must cover the total.
create or replace function public._match_payment(p_trx text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare pin record; o record; want numeric; method text;
begin
  select * into pin from payments_in where upper(trx_id) = upper(p_trx) order by id limit 1;
  if not found then return null; end if;
  select * into o from orders where upper(trx_id) = upper(p_trx) and coalesce(data -> 'manualPay' ->> 'status', '') = 'pending' limit 1;
  if not found then return null; end if;
  method := lower(coalesce(o.data -> 'manualPay' ->> 'method', ''));
  if method <> '' and position(pin.provider in method) = 0 then
    update orders set data = jsonb_set(data, '{manualPay,autoNote}', to_jsonb('Paid with ' || pin.provider || ', not ' || method || '. Check by hand.')) where id = o.id;
    return null;
  end if;
  want := coalesce((o.data -> 'manualPay' ->> 'amount')::numeric, (o.data ->> 'total')::numeric);
  if pin.amount + 0.5 < want then
    update orders set data = jsonb_set(data, '{manualPay,autoNote}', to_jsonb('Received ' || _money(pin.amount) || ', order total ' || _money(want) || '. Check by hand.')) where id = o.id;
    return null;
  end if;
  update orders set data = data
      || jsonb_build_object('paymentStatus', 'Paid')
      || jsonb_build_object('manualPay', (data -> 'manualPay') || jsonb_build_object('status', 'verified', 'by', 'Automatic (SMS)', 'verifiedAt', now(), 'received', pin.amount, 'from', pin.sender)),
    updated_at = now()
    where id = o.id;
  update payments_in set order_id = o.id where id = pin.id;
  return o.id;
end $$;

-- Called by the SMS forwarder app on the phone that has the shop's bKash / Nagad / Rocket SIM.
create or replace function public.sms_in(p_secret text, p_text text, p_from text default '') returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; t text := coalesce(p_text, ''); prov text; trx text; amt numeric; snd text; oid text;
begin
  select data into cfg from alert_settings where id = 1;
  if cfg is null or coalesce(cfg ->> 'sms_secret', '') = '' or p_secret is distinct from cfg ->> 'sms_secret' then raise exception 'Not allowed.'; end if;
  if t !~* 'receiv|cash ?in|money received|payment received' then return jsonb_build_object('ok', true, 'skipped', 'not an incoming payment'); end if;
  prov := case when coalesce(p_from, '') ~* 'bkash' or t ~* 'bkash' then 'bkash'
               when coalesce(p_from, '') ~* 'nagad' or t ~* 'nagad' then 'nagad'
               when coalesce(p_from, '') ~* '16216|rocket' or t ~* 'rocket|dbbl' then 'rocket'
               else 'bkash' end;
  trx := upper((regexp_match(t, '(?:TrxID|TxnID|TxnId|Trx ID|Txn ID|TrxId)[\s:.]*([A-Za-z0-9]{6,14})', 'i'))[1]);
  amt := replace((regexp_match(t, 'Tk\.?\s?([0-9][0-9,]*(?:\.[0-9]+)?)', 'i'))[1], ',', '')::numeric;
  snd := (regexp_match(t, '(01[3-9][0-9]{8})'))[1];
  if trx is null or amt is null then return jsonb_build_object('ok', false, 'skipped', 'could not read TrxID or amount'); end if;
  insert into payments_in (provider, trx_id, amount, sender, raw) values (prov, trx, amt, coalesce(snd, ''), left(t, 600))
    on conflict do nothing;
  oid := _match_payment(trx);
  return jsonb_build_object('ok', true, 'provider', prov, 'trx', trx, 'amount', amt, 'order', oid);
end $$;

-- When an order comes in after its payment SMS (the usual case), match it straight away.
create or replace function public.orders_match_payment() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
begin
  if new.trx_id is not null then perform _match_payment(new.trx_id); end if;
  return new;
end $$;
drop trigger if exists orders_payment_match on public.orders;
drop trigger if exists orders_a_payment_match on public.orders;
create trigger orders_a_payment_match after insert on public.orders for each row execute function public.orders_match_payment();

grant execute on function public.customer_after_order(text, text, text) to anon, authenticated;
grant execute on function public.customer_login(text, text) to anon, authenticated;
grant execute on function public.customer_orders(text) to anon, authenticated;
grant execute on function public.customer_logout(text) to anon, authenticated;
grant execute on function public.customer_set_password(text, text, text) to anon, authenticated;
grant execute on function public.staff_reset_customer(text, text) to authenticated;
grant execute on function public.alert_test() to authenticated;
grant execute on function public.alert_recent() to authenticated;
grant execute on function public.sms_in(text, text, text) to anon, authenticated;
revoke execute on function public._new_session(text) from public, anon, authenticated;
revoke execute on function public._customer_of(text) from public, anon, authenticated;
revoke execute on function public._send_email(jsonb, text, text, text, text) from public, anon, authenticated;
revoke execute on function public._send_whatsapp(jsonb, text, text) from public, anon, authenticated;
revoke execute on function public._match_payment(text) from public, anon, authenticated;

-- ##### v3_staff_lock
-- Daily Dorkari v3: only emails on the staff list can create a staff login.
-- Anyone else who tries "Create your password" is refused by the database itself.
create or replace function public.only_staff_signup() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.staff s where lower(s.email) = lower(new.email)) then
    raise exception 'This email is not on the staff list.';
  end if;
  return new;
end $$;
drop trigger if exists only_staff_signup on auth.users;
create trigger only_staff_signup before insert on auth.users for each row execute function public.only_staff_signup();

-- ##### v4_phone_accounts_telegram
-- Daily Dorkari v4: phone number is the customer's account (no password); Telegram order alerts.

-- Right after an order: the account is the phone number. Placing the order proves it is theirs.
create or replace function public.customer_after_order(p_order text, p_phone text, p_password text default null)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := phone10(p_phone); o record;
begin
  select * into o from orders where id = upper(trim(p_order)) and phone10(phone) = p10 and created_at > now() - interval '2 hours';
  if not found then raise exception 'Order not found for this number.'; end if;
  insert into customers (phone10, phone, name, email, last_login)
    values (p10, o.phone, coalesce(o.data -> 'customer' ->> 'name', ''), coalesce(o.data -> 'customer' ->> 'email', ''), now())
    on conflict (phone10) do update set last_login = now(),
      name = coalesce(nullif(excluded.name, ''), customers.name), email = coalesce(nullif(excluded.email, ''), customers.email);
  return jsonb_build_object('token', _new_session(p10), 'name', coalesce(o.data -> 'customer' ->> 'name', ''), 'phone', o.phone);
end $$;

-- Sign in on another device: phone number + any one of your order numbers.
create or replace function public.customer_login_order(p_phone text, p_order text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := phone10(p_phone); o record; c record;
begin
  if length(p10) <> 10 then raise exception 'Enter your mobile number, for example 01XXXXXXXXX.'; end if;
  select * into c from customers where phone10 = p10;
  if found and c.locked_until is not null and c.locked_until > now() then raise exception 'Too many wrong tries. Please wait 15 minutes, or contact us.'; end if;
  select * into o from orders where id = upper(trim(coalesce(p_order, ''))) and phone10(phone) = p10;
  if not found then
    if c.phone10 is not null then
      update customers set fails = fails + 1, locked_until = case when fails + 1 >= 8 then now() + interval '15 minutes' end where phone10 = p10;
    end if;
    raise exception 'That order number does not match this mobile number.';
  end if;
  insert into customers (phone10, phone, name, email, last_login)
    values (p10, o.phone, coalesce(o.data -> 'customer' ->> 'name', ''), coalesce(o.data -> 'customer' ->> 'email', ''), now())
    on conflict (phone10) do update set last_login = now(), fails = 0, locked_until = null;
  select * into c from customers where phone10 = p10;
  return jsonb_build_object('token', _new_session(p10), 'name', c.name, 'phone', c.phone);
end $$;
grant execute on function public.customer_after_order(text, text, text) to anon, authenticated;
grant execute on function public.customer_login_order(text, text) to anon, authenticated;

-- Telegram alert to the shop
create or replace function public._send_telegram(cfg jsonb, msg text, oid text)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare rid bigint; chat text;
begin
  if coalesce(cfg ->> 'tg_token', '') = '' or coalesce(cfg ->> 'tg_chat', '') = '' then return; end if;
  foreach chat in array string_to_array(cfg ->> 'tg_chat', ',') loop
    chat := trim(chat);
    continue when chat = '';
    select net.http_post(url := 'https://api.telegram.org/bot' || (cfg ->> 'tg_token') || '/sendMessage',
      body := jsonb_build_object('chat_id', chat, 'text', msg, 'disable_web_page_preview', true),
      headers := jsonb_build_object('content-type', 'application/json')) into rid;
    insert into alert_log (channel, target, order_id, request_id, note) values ('telegram', chat, oid, rid, left(msg, 80));
  end loop;
end $$;
revoke execute on function public._send_telegram(jsonb, text, text) from public, anon, authenticated;

create or replace function public.alert_new_order() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; d jsonb; site text; lines text; msg text; html text; em text;
begin
  select data into cfg from alert_settings where id = 1;
  select data into d from orders where id = new.id;
  d := coalesce(d, new.data);
  if cfg is null then return new; end if;
  site := coalesce(nullif(cfg ->> 'site_url', ''), 'https://dailydorkari.com');
  lines := _order_lines(d);
  msg := 'New order ' || new.id || E'\n' || coalesce(d -> 'customer' ->> 'name', '') || ' ' || new.phone || E'\n' || lines ||
    E'\nTotal ' || _money((d ->> 'total')::numeric) || ' (' || coalesce(d ->> 'payment', '') || ', ' || coalesce(d ->> 'paymentStatus', '') || ')' ||
    case when d -> 'manualPay' ->> 'trxId' is not null then E'\nTrxID ' || (d -> 'manualPay' ->> 'trxId') else '' end ||
    E'\n' || site || '/#/admin/orders';
  if coalesce((cfg ->> 'tg_on')::boolean, false) then perform _send_telegram(cfg, msg, new.id); end if;
  if coalesce((cfg ->> 'wa_on')::boolean, false) then perform _send_whatsapp(cfg, msg, new.id); end if;
  if coalesce((cfg ->> 'email_on')::boolean, false) then
    html := '<h2>New order ' || new.id || '</h2><p><b>' || coalesce(d -> 'customer' ->> 'name', '') || '</b>, ' || new.phone || '<br>' ||
      coalesce(d -> 'customer' ->> 'address', '') || ' (' || coalesce(d -> 'customer' ->> 'zone', '') || ')</p><p>' || replace(lines, E'\n', '<br>') ||
      '</p><p><b>Total ' || _money((d ->> 'total')::numeric) || '</b> · ' || coalesce(d ->> 'payment', '') || ' · ' || coalesce(d ->> 'paymentStatus', '') ||
      '</p><p><a href="' || site || '/#/admin/orders">Open the admin</a></p>';
    for em in select trim(x) from unnest(string_to_array(coalesce(cfg ->> 'admin_emails', ''), ',')) x where trim(x) <> '' loop
      perform _send_email(cfg, em, 'New order ' || new.id || ' · ' || _money((d ->> 'total')::numeric), html, new.id);
    end loop;
  end if;
  if coalesce((cfg ->> 'customer_email_on')::boolean, false) and coalesce(d -> 'customer' ->> 'email', '') <> '' then
    html := '<h2>Thank you for your order!</h2><p>Hi ' || coalesce(d -> 'customer' ->> 'name', '') || ', we have received order <b>' || new.id ||
      '</b>. We will call you to confirm it soon.</p><p>' || replace(lines, E'\n', '<br>') || '</p><p><b>Total ' || _money((d ->> 'total')::numeric) ||
      '</b> · ' || coalesce(d ->> 'payment', '') || '</p><p>See your order any time: <a href="' || site || '/#/account">' || site || '/#/account</a></p><p>Daily Dorkari</p>';
    perform _send_email(cfg, d -> 'customer' ->> 'email', 'Your Daily Dorkari order ' || new.id, html, new.id);
  end if;
  return new;
exception when others then
  insert into alert_log (channel, order_id, note) values ('error', new.id, sqlerrm);
  return new;
end $$;

create or replace function public.alert_test() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; em text; n int := 0;
begin
  if public.staff_role() not in ('Owner', 'Manager') then raise exception 'Owner or Manager only.'; end if;
  select data into cfg from alert_settings where id = 1;
  if coalesce(cfg ->> 'tg_token', '') <> '' and coalesce(cfg ->> 'tg_chat', '') <> '' then
    perform _send_telegram(cfg, 'Test from your Daily Dorkari admin: Telegram order alerts work.', null); n := n + 1;
  end if;
  if coalesce(cfg ->> 'wa_phone', '') <> '' and coalesce(cfg ->> 'wa_key', '') <> '' then
    perform _send_whatsapp(cfg, 'Test from your Daily Dorkari admin: WhatsApp alerts work.', null); n := n + 1;
  end if;
  for em in select trim(x) from unnest(string_to_array(coalesce(cfg ->> 'admin_emails', ''), ',')) x where trim(x) <> '' loop
    perform _send_email(cfg, em, 'Test from your Daily Dorkari admin', '<p>Email alerts work.</p>', null); n := n + 1;
  end loop;
  return n || ' test message(s) sent';
end $$;

-- ##### v5_customer_profile
-- Daily Dorkari v5: customers can see and edit their profile, and add a password if they want one.
alter table public.customers add column if not exists address jsonb not null default '{}'::jsonb;

create or replace function public.customer_orders(p_token text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token); c record;
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  select * into c from customers where phone10 = p10;
  return jsonb_build_object(
    'name', c.name, 'phone', c.phone, 'email', c.email, 'address', c.address,
    'hasPassword', c.pass_hash is not null, 'since', c.created_at,
    'orders', coalesce((select jsonb_agg(data order by created_at desc) from orders where phone10(phone) = p10), '[]'::jsonb));
end $$;

create or replace function public.customer_profile_save(p_token text, p_name text, p_email text, p_address jsonb)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token);
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  if length(trim(coalesce(p_name, ''))) = 0 then raise exception 'Enter your name.'; end if;
  if coalesce(p_email, '') <> '' and p_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'That email address does not look right.'; end if;
  update customers set name = left(trim(p_name), 80), email = left(trim(coalesce(p_email, '')), 120),
    address = jsonb_build_object('division', left(coalesce(p_address ->> 'division', ''), 40), 'district', left(coalesce(p_address ->> 'district', ''), 40),
      'upazila', left(coalesce(p_address ->> 'upazila', ''), 60), 'address', left(coalesce(p_address ->> 'address', ''), 300))
  where phone10 = p10;
end $$;

-- Add a password (no old one needed the first time) or change it.
create or replace function public.customer_set_password(p_token text, p_old text, p_new text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token); c record;
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  if length(coalesce(p_new, '')) < 6 then raise exception 'Choose a password of at least 6 characters.'; end if;
  select * into c from customers where phone10 = p10;
  if c.pass_hash is not null and c.pass_hash <> crypt(coalesce(p_old, ''), c.pass_hash) then raise exception 'Your current password is not right.'; end if;
  update customers set pass_hash = crypt(p_new, gen_salt('bf')) where phone10 = p10;
end $$;

create or replace function public.customer_remove_password(p_token text, p_old text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := _customer_of(p_token); c record;
begin
  if p10 is null then raise exception 'Please sign in again.'; end if;
  select * into c from customers where phone10 = p10;
  if c.pass_hash is not null and c.pass_hash <> crypt(coalesce(p_old, ''), c.pass_hash) then raise exception 'Your current password is not right.'; end if;
  update customers set pass_hash = null where phone10 = p10;
end $$;

-- Sign in with phone + password (for customers who added one).
create or replace function public.customer_login(p_phone text, p_password text)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare p10 text := phone10(p_phone); c record;
begin
  select * into c from customers where phone10 = p10;
  if not found or c.pass_hash is null then raise exception 'This number has no password. Sign in with one of your order numbers instead.'; end if;
  if c.locked_until is not null and c.locked_until > now() then raise exception 'Too many wrong tries. Please wait 15 minutes, or contact us.'; end if;
  if c.pass_hash <> crypt(coalesce(p_password, ''), c.pass_hash) then
    update customers set fails = fails + 1, locked_until = case when fails + 1 >= 8 then now() + interval '15 minutes' end where phone10 = p10;
    raise exception 'Wrong mobile number or password.';
  end if;
  update customers set fails = 0, locked_until = null, last_login = now() where phone10 = p10;
  return jsonb_build_object('token', _new_session(p10), 'name', c.name, 'phone', c.phone, 'email', c.email);
end $$;

grant execute on function public.customer_profile_save(text, text, text, jsonb) to anon, authenticated;
grant execute on function public.customer_remove_password(text, text) to anon, authenticated;

-- ##### v6_growth
-- =====================================================================
-- Daily Dorkari v6: Facebook ad tools.
--   * Ad landing pages: offer price and free delivery checked by the server
--   * Ad source on every order, landing page view counts
--   * Incomplete checkouts (phone typed, order not placed)
--   * Fake-order check: no cash on delivery for risky numbers (optional)
--   * Facebook Conversions API: Purchase sent from the server
--   * Real Steadfast courier booking and status checks
-- Run in Supabase: SQL Editor -> New query -> paste -> Run. Safe to run again.
-- Needs v2 (alerts) to have been run before.
-- =====================================================================
create extension if not exists pgcrypto;
create extension if not exists pg_net;

create or replace function public.store_version() returns int language sql immutable as $$ select 6 $$;
grant execute on function public.store_version() to anon, authenticated;

-- ---------------------------------------------------------------------
-- 1. Incomplete checkouts
-- ---------------------------------------------------------------------
create table if not exists public.checkout_drafts (
  session_id text primary key check (length(session_id) between 8 and 80),
  phone text not null,
  name text not null default '',
  data jsonb not null default '{}'::jsonb,
  status text not null default 'open' check (status in ('open', 'contacted', 'converted', 'dismissed')),
  order_id text,
  note text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists drafts_updated_idx on public.checkout_drafts (updated_at desc);
alter table public.checkout_drafts enable row level security;
drop policy if exists drafts_staff_read on public.checkout_drafts;
create policy drafts_staff_read on public.checkout_drafts for select using (public.is_staff());
drop policy if exists drafts_staff_update on public.checkout_drafts;
create policy drafts_staff_update on public.checkout_drafts for update using (public.is_staff()) with check (public.is_staff());
drop policy if exists drafts_staff_delete on public.checkout_drafts;
create policy drafts_staff_delete on public.checkout_drafts for delete using (public.is_staff());
grant select, update, delete on public.checkout_drafts to authenticated;

create or replace function public.save_draft(p_session text, p_phone text, p_name text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare ph text := regexp_replace(coalesce(p_phone, ''), '[\s-]', '', 'g');
begin
  if not coalesce((select (data -> 'settings' -> 'features' ->> 'drafts')::boolean from store_docs where key = 'public'), true) then return; end if;
  if ph !~ '^(\+?880|0)1[3-9][0-9]{8}$' then return; end if;
  if length(coalesce(p_session, '')) not between 8 and 80 or length(coalesce(p_data::text, '')) > 6000 then return; end if;
  insert into checkout_drafts (session_id, phone, name, data)
    values (p_session, ph, left(trim(coalesce(p_name, '')), 80), coalesce(p_data, '{}'::jsonb))
  on conflict (session_id) do update set phone = excluded.phone, name = excluded.name, data = excluded.data, updated_at = now()
    where checkout_drafts.status = 'open';
end $$;
grant execute on function public.save_draft(text, text, text, jsonb) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Landing page views
-- ---------------------------------------------------------------------
create table if not exists public.landing_stats (
  slug text not null,
  day date not null default (now() at time zone 'Asia/Dhaka')::date,
  views int not null default 0,
  primary key (slug, day)
);
alter table public.landing_stats enable row level security;
drop policy if exists landing_stats_read on public.landing_stats;
create policy landing_stats_read on public.landing_stats for select using (public.is_staff());
grant select on public.landing_stats to authenticated;

create or replace function public.landing_view(p_slug text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_slug !~ '^[a-z0-9-]{1,80}$' then return; end if;
  insert into landing_stats (slug, day, views) values (p_slug, (now() at time zone 'Asia/Dhaka')::date, 1)
    on conflict (slug, day) do update set views = landing_stats.views + 1;
end $$;
grant execute on function public.landing_view(text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. place_order with landing offers, risky-COD check and drafts
-- ---------------------------------------------------------------------
create or replace function public.place_order(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  pub jsonb; priv jsonb; prods jsonb; st jsonb; land jsonb;
  it jsonb; pi int; vi int; prod jsonb; var jsonb;
  qty int; unit int; min_unit int; price int; stock int; lprice int;
  subtotal int := 0; discount int := 0; shipping int := 0; cod_fee int := 0; gift_used int := 0; total int;
  cpn jsonb; code text; free_ship boolean := false; zone jsonb; free_over int;
  gc_code text; gi int; bal int;
  new_id text; trx text; pay text; mp jsonb; cphone text;
  c_cancel int; c_deliv int; c_recent int;
begin
  if p is null or jsonb_typeof(p -> 'items') <> 'array' or jsonb_array_length(p -> 'items') = 0 then
    raise exception 'Your cart is empty.';
  end if;
  if jsonb_array_length(p -> 'items') > 50 then raise exception 'Too many items in one order.'; end if;

  cphone := regexp_replace(coalesce(p -> 'customer' ->> 'phone', ''), '[\s-]', '', 'g');
  if cphone !~ '^(\+?880|0)1[3-9][0-9]{8}$' then raise exception 'Enter a valid Bangladeshi mobile number.'; end if;
  if length(coalesce(p -> 'customer' ->> 'name', '')) = 0 then raise exception 'Enter your name.'; end if;

  select data into pub from store_docs where key = 'public' for update;
  if pub is null then raise exception 'The shop is not set up yet. Please try again later.'; end if;
  prods := coalesce(pub -> 'products', '[]'::jsonb);
  st := coalesce(pub -> 'settings', '{}'::jsonb);

  -- an ad landing page can give an offer price and free delivery
  if coalesce(p ->> 'landing', '') <> '' then
    select l into land from jsonb_array_elements(coalesce(pub -> 'landings', '[]'::jsonb)) l
      where l ->> 'slug' = p ->> 'landing' and coalesce((l ->> 'active')::boolean, true) limit 1;
  end if;

  for it in select * from jsonb_array_elements(p -> 'items') loop
    select (e.ord - 1)::int, e.val into pi, prod
      from jsonb_array_elements(prods) with ordinality as e(val, ord)
      where e.val ->> 'id' = it ->> 'productId' limit 1;
    if prod is null then raise exception 'A product in your cart is no longer available. Please refresh.'; end if;
    select (e.ord - 1)::int, e.val into vi, var
      from jsonb_array_elements(prod -> 'variants') with ordinality as e(val, ord)
      where e.val ->> 'id' = it ->> 'variantId' limit 1;
    if var is null then raise exception '% : that option is no longer available.', prod ->> 'name'; end if;

    qty := coalesce((it ->> 'qty')::int, 0);
    if qty < 1 or qty > 99 then raise exception 'Check the quantity for %.', prod ->> 'name'; end if;
    stock := coalesce((var ->> 'stock')::int, 0);
    if stock < qty then raise exception '% (%) has only % left.', prod ->> 'name', var ->> 'label', stock; end if;

    price := (prod ->> 'price')::int;
    min_unit := price;
    if coalesce((st -> 'wholesale' ->> 'on')::boolean, false) and qty >= coalesce((st -> 'wholesale' ->> 'minQty')::int, 9999) then
      min_unit := round(price * (1 - coalesce((st -> 'wholesale' ->> 'pct')::numeric, 0) / 100));
    end if;
    if land is not null then
      if land ->> 'productId' = prod ->> 'id' and coalesce((land ->> 'offerPrice')::int, 0) > 0 then
        min_unit := least(min_unit, (land ->> 'offerPrice')::int);
      end if;
      lprice := null;
      select (a ->> 'price')::int into lprice from jsonb_array_elements(coalesce(land -> 'addons', '[]'::jsonb)) a
        where a ->> 'productId' = prod ->> 'id' and coalesce((a ->> 'price')::int, 0) > 0 limit 1;
      if lprice is not null then min_unit := least(min_unit, lprice); end if;
    end if;
    unit := coalesce((it ->> 'unit')::int, price);
    if unit < min_unit or unit > price then raise exception 'Prices have changed. Please refresh the page and try again.'; end if;
    subtotal := subtotal + unit * qty;

    prods := jsonb_set(prods, array[pi::text, 'variants', vi::text, 'stock'], to_jsonb(stock - qty));
    prod := null; var := null;
  end loop;

  -- coupon
  code := upper(trim(coalesce(p ->> 'couponCode', '')));
  if code <> '' then
    select c into cpn from jsonb_array_elements(coalesce(pub -> 'coupons', '[]'::jsonb)) c
      where upper(c ->> 'code') = code and coalesce((c ->> 'active')::boolean, false) limit 1;
    if cpn is null then raise exception 'That coupon is not valid.'; end if;
    if subtotal < coalesce((cpn ->> 'min')::int, 0) then raise exception 'Coupon % needs a bigger order.', code; end if;
    if cpn ->> 'type' = 'percent' then discount := round(subtotal * (cpn ->> 'value')::numeric / 100);
    elsif cpn ->> 'type' = 'fixed' then discount := (cpn ->> 'value')::int;
    elsif cpn ->> 'type' = 'ship' then free_ship := true; end if;
  end if;
  discount := least(discount, subtotal);

  -- delivery
  select z into zone from jsonb_array_elements(coalesce(st -> 'zones', '[]'::jsonb)) z
    where z ->> 'zone' = coalesce(p -> 'customer' ->> 'zone', '') limit 1;
  if zone is null then zone := coalesce(st -> 'zones' -> 0, '{"fee":0}'::jsonb); end if;
  free_over := coalesce((st ->> 'freeOver')::int, 0);
  if land is not null and coalesce((land ->> 'freeDelivery')::boolean, false) then free_ship := true; end if;
  if p ->> 'delivery' = 'Store pickup' and coalesce((st ->> 'pickup')::boolean, false) then shipping := 0;
  elsif free_ship or coalesce((st ->> 'freeAll')::boolean, false) or (free_over > 0 and subtotal - discount >= free_over) then shipping := 0;
  else shipping := coalesce((zone ->> 'fee')::int, 0); end if;

  pay := coalesce(p ->> 'payment', '');
  if pay = 'Cash on delivery' then
    if not coalesce((st -> 'pay' -> 'cod' ->> 'on')::boolean, true) then raise exception 'Cash on delivery is not available.'; end if;
    -- fake-order check: numbers that cancel a lot, or order many times in a day, pay in advance
    if coalesce((st -> 'features' ->> 'blockRiskyCod')::boolean, false) then
      select count(*) filter (where o.status = 'Cancelled'), count(*) filter (where o.status = 'Delivered'),
             count(*) filter (where o.status = 'Placed' and o.created_at > now() - interval '1 day')
        into c_cancel, c_deliv, c_recent
        from orders o where phone10(o.phone) = phone10(cphone);
      if c_recent >= 3 or (c_cancel >= greatest(1, coalesce((st -> 'features' ->> 'riskCancels')::int, 2)) and c_cancel > c_deliv) then
        raise exception 'Cash on delivery is not available for this mobile number. Please pay in advance with bKash or Nagad, or call us.';
      end if;
    end if;
    cod_fee := coalesce((st ->> 'codFee')::int, 0);
  end if;

  total := subtotal - discount + shipping + cod_fee;

  -- gift card (kept in the private document)
  gc_code := upper(trim(coalesce(p ->> 'giftCode', '')));
  if gc_code <> '' and coalesce((st -> 'gift' ->> 'on')::boolean, false) then
    select data into priv from store_docs where key = 'private' for update;
    select (e.ord - 1)::int, (e.val ->> 'balance')::int into gi, bal
      from jsonb_array_elements(coalesce(priv -> 'giftCards', '[]'::jsonb)) with ordinality as e(val, ord)
      where upper(e.val ->> 'code') = gc_code limit 1;
    if gi is null then raise exception 'Gift card not found.'; end if;
    gift_used := least(coalesce(bal, 0), total);
    if gift_used > 0 then
      update store_docs set data = jsonb_set(data, array['giftCards', gi::text, 'balance'], to_jsonb(bal - gift_used)), updated_at = now()
        where key = 'private';
    end if;
  end if;
  total := total - gift_used;

  if coalesce((p ->> 'total')::int, -1) <> total then
    raise exception 'Prices have changed. Please refresh the page and try again.';
  end if;

  -- manual bKash / Nagad / Rocket payment
  mp := p -> 'manualPay';
  if mp is not null and jsonb_typeof(mp) = 'object' then
    trx := upper(trim(coalesce(mp ->> 'trxId', '')));
    if trx !~ '^[A-Z0-9]{6,14}$' then raise exception 'Enter the transaction ID (TrxID) from your payment message.'; end if;
    mp := mp || jsonb_build_object('trxId', trx, 'status', 'pending', 'amount', total, 'at', now());
  else
    mp := null;
  end if;

  new_id := 'DD' || nextval('order_seq');
  begin
    insert into orders (id, phone, status, trx_id, data) values (
      new_id, cphone, 'Placed', trx,
      p || jsonb_build_object(
        'id', new_id, 'createdAt', to_char(now() at time zone 'Asia/Dhaka', 'YYYY-MM-DD'),
        'subtotal', subtotal, 'discount', discount, 'shipping', shipping, 'codFee', cod_fee,
        'giftUsed', gift_used, 'loyaltyUsed', 0, 'total', total, 'status', 'Placed',
        'landing', case when land is not null then to_jsonb(land ->> 'slug') else 'null'::jsonb end,
        'paymentStatus', case when mp is not null then 'Awaiting verification' when pay = 'Cash on delivery' then 'Due on delivery' else 'Pending' end,
        'manualPay', coalesce(mp, 'null'::jsonb),
        'timeline', jsonb_build_array(jsonb_build_object('status', 'Placed', 'at', to_char(now() at time zone 'Asia/Dhaka', 'YYYY-MM-DD')))
      )
    );
  exception when unique_violation then
    raise exception 'That transaction ID is already used on another order. Check the ID, or contact us.';
  end;

  update store_docs set data = jsonb_set(data, '{products}', prods), updated_at = now() where key = 'public';

  if coalesce(p ->> 'draftSession', '') <> '' then
    update checkout_drafts set status = 'converted', order_id = new_id, updated_at = now() where session_id = p ->> 'draftSession';
  end if;

  return (select data from orders where id = new_id);
end;
$$;
revoke all on function public.place_order(jsonb) from public;
grant execute on function public.place_order(jsonb) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. Facebook Conversions API: a Purchase event for every web order,
--    sent by the server (works even when the browser blocks the Pixel).
--    Same event ID as the Pixel, so Facebook counts each order once.
-- ---------------------------------------------------------------------
create or replace function public._sha(t text) returns text
language sql immutable set search_path = public, extensions as $$
  select encode(digest(lower(trim(coalesce(t, ''))), 'sha256'), 'hex')
$$;

create or replace function public._fb_send(cfg jsonb, pix text, ev jsonb, oid text, note text)
returns bigint language plpgsql security definer set search_path = public, extensions as $$
declare body jsonb; rid bigint;
begin
  body := jsonb_build_object('data', jsonb_build_array(ev));
  if coalesce(cfg ->> 'capi_test', '') <> '' then body := body || jsonb_build_object('test_event_code', cfg ->> 'capi_test'); end if;
  select net.http_post(url := 'https://graph.facebook.com/v21.0/' || pix || '/events?access_token=' || _urlenc(cfg ->> 'capi_token'),
    body := body, headers := jsonb_build_object('content-type', 'application/json')) into rid;
  insert into alert_log (channel, target, order_id, request_id, note) values ('facebook', pix, oid, rid, note);
  return rid;
end $$;
revoke execute on function public._fb_send(jsonb, text, jsonb, text, text) from public, anon, authenticated;

create or replace function public.fb_capi_order() returns trigger
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; pix text; d jsonb; ud jsonb; p10 text; fname text; ct text; ids jsonb; n int; site text;
begin
  select data into cfg from alert_settings where id = 1;
  if cfg is null or not coalesce((cfg ->> 'capi_on')::boolean, false) or coalesce(cfg ->> 'capi_token', '') = '' then return new; end if;
  select data -> 'settings' -> 'pixel' ->> 'id' into pix from store_docs where key = 'public';
  if coalesce(pix, '') !~ '^[0-9]{6,20}$' then return new; end if;
  d := new.data;
  if coalesce(d ->> 'channel', 'Web') <> 'Web' then return new; end if;
  p10 := phone10(new.phone);
  fname := split_part(trim(coalesce(d -> 'customer' ->> 'name', '')), ' ', 1);
  ct := regexp_replace(lower(coalesce(d -> 'customer' ->> 'district', '')), '[^a-z]', '', 'g');
  ud := jsonb_build_object('ph', jsonb_build_array(_sha('880' || p10)), 'external_id', jsonb_build_array(_sha(p10)), 'country', jsonb_build_array(_sha('bd')));
  if fname <> '' then ud := ud || jsonb_build_object('fn', jsonb_build_array(_sha(fname))); end if;
  if ct <> '' then ud := ud || jsonb_build_object('ct', jsonb_build_array(_sha(ct))); end if;
  if coalesce(d -> 'customer' ->> 'email', '') <> '' then ud := ud || jsonb_build_object('em', jsonb_build_array(_sha(d -> 'customer' ->> 'email'))); end if;
  if coalesce(d -> 'fb' ->> 'fbp', '') <> '' then ud := ud || jsonb_build_object('fbp', d -> 'fb' ->> 'fbp'); end if;
  if coalesce(d -> 'fb' ->> 'fbc', '') <> '' then ud := ud || jsonb_build_object('fbc', d -> 'fb' ->> 'fbc'); end if;
  if coalesce(d -> 'fb' ->> 'ua', '') <> '' then ud := ud || jsonb_build_object('client_user_agent', left(d -> 'fb' ->> 'ua', 400)); end if;
  select coalesce(jsonb_agg(i ->> 'productId'), '[]'::jsonb), coalesce(sum((i ->> 'qty')::int), 0) into ids, n
    from jsonb_array_elements(coalesce(d -> 'items', '[]'::jsonb)) i;
  site := coalesce(nullif(cfg ->> 'site_url', ''), 'https://dailydorkari.com');
  perform _fb_send(cfg, pix, jsonb_build_object(
    'event_name', 'Purchase', 'event_time', extract(epoch from now())::bigint, 'event_id', new.id, 'action_source', 'website',
    'event_source_url', coalesce(nullif(d -> 'fb' ->> 'url', ''), site),
    'user_data', ud,
    'custom_data', jsonb_build_object('currency', 'BDT', 'value', coalesce((d ->> 'total')::numeric, 0), 'content_ids', ids,
      'content_type', 'product', 'num_items', n, 'order_id', new.id)), new.id, 'Purchase ' || coalesce(d ->> 'total', ''));
  return new;
exception when others then
  insert into alert_log (channel, order_id, note) values ('error', new.id, 'Facebook: ' || sqlerrm);
  return new;
end $$;
drop trigger if exists orders_c_capi on public.orders;
create trigger orders_c_capi after insert on public.orders for each row execute function public.fb_capi_order();

create or replace function public.fb_capi_test() returns text
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; pix text;
begin
  if public.staff_role() not in ('Owner', 'Manager') then raise exception 'Owner or Manager only.'; end if;
  select data into cfg from alert_settings where id = 1;
  select data -> 'settings' -> 'pixel' ->> 'id' into pix from store_docs where key = 'public';
  if coalesce(pix, '') !~ '^[0-9]{6,20}$' then raise exception 'Save your Pixel ID first.'; end if;
  if coalesce(cfg ->> 'capi_token', '') = '' then raise exception 'Save your Conversions API access token first.'; end if;
  perform _fb_send(cfg, pix, jsonb_build_object('event_name', 'Purchase', 'event_time', extract(epoch from now())::bigint,
    'event_id', 'TEST-' || extract(epoch from now())::bigint, 'action_source', 'website',
    'event_source_url', coalesce(nullif(cfg ->> 'site_url', ''), 'https://dailydorkari.com'),
    'user_data', jsonb_build_object('ph', jsonb_build_array(_sha('8801700000000')), 'country', jsonb_build_array(_sha('bd')), 'client_user_agent', 'Daily Dorkari admin test'),
    'custom_data', jsonb_build_object('currency', 'BDT', 'value', 1)), null, 'Test event');
  return 'Test event sent';
end $$;
grant execute on function public.fb_capi_test() to authenticated;

-- ---------------------------------------------------------------------
-- 5. Steadfast courier: book parcels and check delivery status.
--    Keys are kept in alert_settings (Owner and Manager only).
-- ---------------------------------------------------------------------
create or replace function public._order_step(d jsonb, s text) returns jsonb language sql immutable as $$
  select jsonb_set(jsonb_set(d, '{status}', to_jsonb(s)), '{timeline}',
    coalesce(d -> 'timeline', '[]'::jsonb) || jsonb_build_array(jsonb_build_object('status', s, 'at', to_char(now() at time zone 'Asia/Dhaka', 'YYYY-MM-DD'))))
$$;

create or replace function public.steadfast_send(p_order text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; d jsonb; rid bigint; cod int; ph text;
begin
  if not public.is_staff() then raise exception 'Staff only.'; end if;
  select data into cfg from alert_settings where id = 1;
  if coalesce(cfg ->> 'sf_key', '') = '' or coalesce(cfg ->> 'sf_secret', '') = '' then
    raise exception 'Add your Steadfast API key and secret key in Store settings first.';
  end if;
  select data into d from orders where id = p_order for update;
  if d is null then raise exception 'Order not found.'; end if;
  if coalesce(d -> 'courier' ->> 'consignmentId', '') <> '' then raise exception 'This order is already booked with Steadfast.'; end if;
  if d -> 'courier' ->> 'state' = 'sending' then raise exception 'This order is being booked. Wait a few seconds.'; end if;
  ph := '0' || phone10(coalesce(d -> 'customer' ->> 'phone', ''));
  cod := case when coalesce(d ->> 'paymentStatus', '') ilike 'Due on delivery%' then coalesce((d ->> 'total')::int, 0) else 0 end;
  select net.http_post(url := 'https://portal.packzy.com/api/v1/create_order',
    body := jsonb_build_object('invoice', p_order, 'recipient_name', left(coalesce(d -> 'customer' ->> 'name', 'Customer'), 100),
      'recipient_phone', ph, 'recipient_address', left(coalesce(nullif(d -> 'customer' ->> 'address', ''), '-'), 250),
      'cod_amount', cod, 'note', left(coalesce(d ->> 'note', ''), 200)),
    headers := jsonb_build_object('Api-Key', cfg ->> 'sf_key', 'Secret-Key', cfg ->> 'sf_secret', 'Content-Type', 'application/json'),
    timeout_milliseconds := 15000) into rid;
  update orders set data = jsonb_set(data, '{courier}', jsonb_build_object('name', 'Steadfast', 'state', 'sending', 'req', rid, 'cod', cod, 'sentAt', now())),
    updated_at = now() where id = p_order;
  return 'sent';
end $$;

-- ask Steadfast for the latest status of booked parcels (last 30 days, not finished)
create or replace function public.steadfast_check() returns int
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; o record; rid bigint; n int := 0;
begin
  if not public.is_staff() then raise exception 'Staff only.'; end if;
  select data into cfg from alert_settings where id = 1;
  if coalesce(cfg ->> 'sf_key', '') = '' then raise exception 'Add your Steadfast keys first.'; end if;
  for o in select id, data from orders
    where data -> 'courier' ->> 'name' = 'Steadfast' and data -> 'courier' ->> 'state' = 'booked'
      and coalesce(data -> 'courier' ->> 'consignmentId', '') <> '' and created_at > now() - interval '30 days'
      and coalesce(data -> 'courier' ->> 'status', '') not in ('delivered', 'partial_delivered', 'cancelled')
    limit 100 loop
    select net.http_get(url := 'https://portal.packzy.com/api/v1/status_by_cid/' || (o.data -> 'courier' ->> 'consignmentId'),
      headers := jsonb_build_object('Api-Key', cfg ->> 'sf_key', 'Secret-Key', cfg ->> 'sf_secret', 'Content-Type', 'application/json'),
      timeout_milliseconds := 15000) into rid;
    update orders set data = jsonb_set(jsonb_set(data, '{courier,state}', '"checking"'), '{courier,req}', to_jsonb(rid)), updated_at = now() where id = o.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- read Steadfast's answers and update the orders
create or replace function public.steadfast_sync() returns int
language plpgsql security definer set search_path = public, extensions, net as $$
declare o record; r record; j jsonb; c jsonb; s text; d jsonb; n int := 0; err text;
begin
  if not public.is_staff() then raise exception 'Staff only.'; end if;
  for o in select id, status, data from orders
    where data -> 'courier' ->> 'name' = 'Steadfast' and data -> 'courier' ->> 'state' in ('sending', 'checking') limit 200 loop
    select status_code, content, error_msg, timed_out into r from net._http_response where id = (o.data -> 'courier' ->> 'req')::bigint;
    if not found then
      if (o.data -> 'courier' ->> 'sentAt')::timestamptz < now() - interval '10 minutes' and o.data -> 'courier' ->> 'state' = 'sending' then
        update orders set data = jsonb_set(data, '{courier}', (data -> 'courier') || '{"state":"failed","error":"No answer from Steadfast. Try again."}'::jsonb) where id = o.id;
      elsif o.data -> 'courier' ->> 'state' = 'checking' then
        update orders set data = jsonb_set(data, '{courier,state}', '"booked"') where id = o.id;
      end if;
      continue;
    end if;
    begin j := r.content::jsonb; exception when others then j := null; end;
    d := o.data; c := d -> 'courier';
    if c ->> 'state' = 'sending' then
      if r.status_code = 200 and j ? 'consignment' then
        c := c || jsonb_build_object('state', 'booked', 'consignmentId', j -> 'consignment' ->> 'consignment_id',
          'tracking', j -> 'consignment' ->> 'tracking_code', 'status', coalesce(j -> 'consignment' ->> 'status', 'in_review'), 'error', null);
        d := jsonb_set(d, '{courier}', c);
        if o.status in ('Placed', 'Confirmed') then d := _order_step(d, 'Packed'); end if;
      else
        err := coalesce(j ->> 'message', r.error_msg, 'Steadfast answered ' || coalesce(r.status_code::text, 'nothing'));
        if j ? 'errors' then err := err || ' ' || (j -> 'errors')::text; end if;
        d := jsonb_set(d, '{courier}', jsonb_build_object('name', 'Steadfast', 'state', 'failed', 'error', left(err, 300)));
      end if;
    else
      c := c || jsonb_build_object('state', 'booked', 'checkedAt', now());
      if r.status_code = 200 and j ? 'delivery_status' then
        s := j ->> 'delivery_status';
        c := c || jsonb_build_object('status', s);
        d := jsonb_set(d, '{courier}', c);
        if s in ('delivered', 'delivered_approval_pending', 'partial_delivered', 'partial_delivered_approval_pending') and o.status <> 'Delivered' then
          d := _order_step(d, 'Delivered');
        elsif s in ('cancelled', 'cancelled_approval_pending') and o.status not in ('Cancelled', 'Delivered') then
          d := _order_step(d || '{"returnedByCourier":true}'::jsonb, 'Cancelled');
        elsif s in ('pending', 'in_review', 'hold') and o.status in ('Placed', 'Confirmed', 'Packed') then
          d := _order_step(d, 'Shipped');
        end if;
      else
        d := jsonb_set(d, '{courier}', c || jsonb_build_object('checkError', left(coalesce(j ->> 'message', r.error_msg, 'HTTP ' || r.status_code), 200)));
      end if;
    end if;
    update orders set data = d, status = d ->> 'status', updated_at = now() where id = o.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- test the keys: asks for the account balance; read the answer with steadfast_answer
create or replace function public.steadfast_test() returns bigint
language plpgsql security definer set search_path = public, extensions as $$
declare cfg jsonb; rid bigint;
begin
  if public.staff_role() not in ('Owner', 'Manager') then raise exception 'Owner or Manager only.'; end if;
  select data into cfg from alert_settings where id = 1;
  if coalesce(cfg ->> 'sf_key', '') = '' or coalesce(cfg ->> 'sf_secret', '') = '' then raise exception 'Add both keys first.'; end if;
  select net.http_get(url := 'https://portal.packzy.com/api/v1/get_balance',
    headers := jsonb_build_object('Api-Key', cfg ->> 'sf_key', 'Secret-Key', cfg ->> 'sf_secret', 'Content-Type', 'application/json'),
    timeout_milliseconds := 15000) into rid;
  return rid;
end $$;
create or replace function public.steadfast_answer(p_id bigint) returns jsonb
language sql stable security definer set search_path = public, net as $$
  select case when public.staff_role() in ('Owner', 'Manager') then
    (select jsonb_build_object('status', status_code, 'body', left(coalesce(content, error_msg, ''), 400)) from net._http_response where id = p_id) end
$$;

grant execute on function public.steadfast_send(text) to authenticated;
grant execute on function public.steadfast_check() to authenticated;
grant execute on function public.steadfast_sync() to authenticated;
grant execute on function public.steadfast_test() to authenticated;
grant execute on function public.steadfast_answer(bigint) to authenticated;
revoke execute on function public.steadfast_send(text) from anon;
revoke execute on function public.steadfast_check() from anon;
revoke execute on function public.steadfast_sync() from anon;
revoke execute on function public.steadfast_test() from anon;
revoke execute on function public.steadfast_answer(bigint) from anon;
revoke execute on function public.fb_capi_test() from anon;

-- forms: allow nothing new; store docs may now hold "landings" (no schema change needed)

-- ##### v7_security
-- v7: safer order tracking (run once in Supabase → SQL Editor).
-- Before: an order could be looked up with the order number and only the last 4 digits of the phone,
-- with no limit on tries. Now the full mobile number must match, and an address that makes
-- 15 wrong tries in 15 minutes is paused for 15 minutes. Correct lookups are never limited.

create table if not exists public.track_fails (
  id bigserial primary key,
  ip text not null,
  at timestamptz not null default now()
);
create index if not exists track_fails_ip_at on public.track_fails (ip, at);
alter table public.track_fails enable row level security;
revoke all on public.track_fails from anon, authenticated;

create or replace function public.track_order(p_id text, p_phone text) returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare
  hdr json := nullif(current_setting('request.headers', true), '')::json;
  v_ip text;
  p10 text := phone10(p_phone);
  r jsonb;
begin
  v_ip := trim(split_part(coalesce(hdr ->> 'cf-connecting-ip', hdr ->> 'x-forwarded-for', ''), ',', 1));
  if v_ip <> '' and (select count(*) from track_fails where ip = v_ip and at > now() - interval '15 minutes') >= 15 then
    raise exception 'Too many tries. Please wait 15 minutes and try again.';
  end if;
  if length(p10) = 10 then
    select o.data - 'customer' || jsonb_build_object('customer', jsonb_build_object('name', o.data -> 'customer' ->> 'name'))
      into r
      from orders o
      where o.id = upper(trim(coalesce(p_id, ''))) and phone10(o.phone) = p10
      limit 1;
  end if;
  if r is null and v_ip <> '' then
    insert into track_fails (ip) values (v_ip);
    delete from track_fails where at < now() - interval '1 day';
  end if;
  return r;
end $$;

grant execute on function public.track_order(text, text) to anon, authenticated;

-- ##### v8_size_prices
-- v8: each size or colour can have its own price (run once in Supabase → SQL Editor).
-- place_order keeps every check it had; it now reads the price of the chosen option,
-- and uses the product's price when the option has none. Safe to run again.
do $$
declare
  d text := pg_get_functiondef('public.place_order(jsonb)'::regprocedure);
  old_line text := 'price := (prod ->> ''price'')::int;';
  new_line text := 'price := coalesce(nullif((var ->> ''price'')::int, 0), (prod ->> ''price'')::int);';
begin
  if position(new_line in d) > 0 then
    raise notice 'Size prices are already on.';
  elsif position(old_line in d) = 0 then
    raise exception 'place_order looks different from v6. Nothing was changed.';
  else
    execute replace(d, old_line, new_line);
  end if;
end $$;

create or replace function public.store_version() returns int language sql immutable as $$ select 8 $$;
grant execute on function public.store_version() to anon, authenticated;

-- ##### v9_visitors
-- v9: visitor report (where visitors come from, time on the site, who ordered, who left at checkout)
-- and hidden products cannot be ordered. Run once in Supabase → SQL Editor. Safe to run again.
create table if not exists public.site_visits (
  id text primary key, visitor text not null, src text not null, campaign text not null default '', device text not null default '',
  entry text not null default '', started_at timestamptz not null default now(), last_at timestamptz not null default now(),
  secs int not null default 0, pages int not null default 1, products int not null default 0,
  cart boolean not null default false, checkout boolean not null default false, draft_id text, order_id text
);
create index if not exists site_visits_started_idx on public.site_visits (started_at);
create unique index if not exists site_visits_order_idx on public.site_visits (order_id) where order_id is not null;
alter table public.site_visits enable row level security;
revoke all on public.site_visits from anon, authenticated; -- read only through visit_report, by staff

create or replace function public.visit_ping(p jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare
  vid text := coalesce(p ->> 'id', ''); who text := coalesce(p ->> 'visitor', ''); s text := coalesce(p ->> 'src', '');
  sec int := case when p ->> 'secs' ~ '^[0-9]{1,6}$' then least((p ->> 'secs')::int, 14400) else 0 end;
  pg int := case when p ->> 'pages' ~ '^[0-9]{1,5}$' then least((p ->> 'pages')::int, 999) else 1 end;
  pr int := case when p ->> 'products' ~ '^[0-9]{1,5}$' then least((p ->> 'products')::int, 999) else 0 end;
  oid text := nullif(p ->> 'order', '');
begin
  if vid !~ '^[a-z0-9]{10,40}$' or who !~ '^[a-z0-9]{10,40}$' then return; end if;
  if s not in ('fb_ad', 'fb', 'google', 'direct', 'other_ad', 'other') then s := 'other'; end if;
  if oid is not null and (not exists (select 1 from orders where id = oid and created_at > now() - interval '1 day')
    or exists (select 1 from site_visits where order_id = oid and id <> vid)) then oid := null; end if;
  if not exists (select 1 from site_visits where id = vid) then
    if (select count(*) from (select 1 from site_visits where started_at > now() - interval '1 day' limit 20001) q) > 20000 then return; end if; -- flood guard
    if random() < 0.01 then delete from site_visits where started_at < now() - interval '365 days'; end if;
  end if;
  insert into site_visits as v (id, visitor, src, campaign, device, entry, secs, pages, products, cart, checkout, draft_id, order_id)
    values (vid, who, s, left(coalesce(p ->> 'campaign', ''), 80), left(coalesce(p ->> 'device', ''), 12), left(coalesce(p ->> 'entry', ''), 80), sec, pg, pr,
      coalesce(p ->> 'cart', '') = 'true', coalesce(p ->> 'checkout', '') = 'true', left(p ->> 'draft', 80), oid)
  on conflict (id) do update set last_at = now(), secs = greatest(v.secs, excluded.secs), pages = greatest(v.pages, excluded.pages),
    products = greatest(v.products, excluded.products), cart = v.cart or excluded.cart, checkout = v.checkout or excluded.checkout,
    draft_id = coalesce(excluded.draft_id, v.draft_id), order_id = coalesce(v.order_id, excluded.order_id)
    where v.last_at > now() - interval '12 hours' and v.visitor = excluded.visitor;
end $$;
revoke all on function public.visit_ping(jsonb) from public;
grant execute on function public.visit_ping(jsonb) to anon, authenticated;

create or replace function public.visit_report(p_from date, p_to date) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare a timestamptz := p_from::timestamp at time zone 'Asia/Dhaka'; b timestamptz := (p_to + 1)::timestamp at time zone 'Asia/Dhaka'; r jsonb;
begin
  if not coalesce(public.staff_role() in ('Owner', 'Manager'), false) then raise exception 'Only the owner or a manager can see this report.'; end if;
  if p_to < p_from or p_to - p_from > 366 then raise exception 'Choose a period of up to one year.'; end if;
  with v as materialized (
    select x.*, (o.id is not null) as bought, coalesce((o.data ->> 'total')::numeric, 0) as amount
    from site_visits x left join orders o on o.id = x.order_id and o.status <> 'Cancelled'
    where x.started_at >= a and x.started_at < b
  ), web as materialized (
    select o.id, o.phone, o.status, o.data, o.created_at, x.src, x.campaign, x.secs, x.pages from orders o left join site_visits x on x.order_id = o.id
    where o.created_at >= a and o.created_at < b and coalesce(o.data ->> 'channel', 'Web') = 'Web'
  ), gone as materialized (
    select d.*, x.src, x.campaign, x.secs from checkout_drafts d
    left join lateral (select * from site_visits y where y.draft_id = d.session_id order by y.last_at desc limit 1) x on true
    where d.updated_at >= a and d.updated_at < b and d.updated_at < now() - interval '15 minutes' and d.status in ('open', 'contacted')
  )
  select jsonb_build_object(
    'totals', (select jsonb_build_object('visits', count(*), 'visitors', count(distinct visitor), 'secs', coalesce(round(avg(secs)), 0), 'pages', coalesce(round(avg(pages), 1), 0),
      'viewed', count(*) filter (where products > 0), 'cart', count(*) filter (where cart or checkout or bought), 'checkout', count(*) filter (where checkout or bought), 'orders', count(*) filter (where bought), 'sales', coalesce(sum(amount), 0),
      'mobile', count(*) filter (where device = 'phone')) from v),
    'sources', (select coalesce(jsonb_agg(q order by q.visits desc), '[]') from (select src, count(*) visits, count(distinct visitor) visitors, round(avg(secs)) secs, count(*) filter (where cart or checkout or bought) cart,
      count(*) filter (where checkout or bought) checkout, count(*) filter (where bought) orders, sum(amount) sales from v group by src) q),
    'campaigns', (select coalesce(jsonb_agg(q order by q.sales desc, q.visits desc), '[]') from (select campaign, count(*) visits, round(avg(secs)) secs, count(*) filter (where checkout or bought) checkout, count(*) filter (where bought) orders, sum(amount) sales
      from v where src = 'fb_ad' group by campaign order by count(*) desc limit 30) q),
    'days', (select coalesce(jsonb_agg(q order by q.day), '[]') from (select (started_at at time zone 'Asia/Dhaka')::date as day, count(*) visits, count(*) filter (where src in ('fb_ad', 'other_ad')) ads, count(*) filter (where bought) orders from v group by 1) q),
    'buyers', (select coalesce(jsonb_agg(q), '[]') from (select id, phone, status, data -> 'customer' ->> 'name' as name, (data ->> 'total')::numeric as total, data -> 'items' as items, created_at as at, coalesce(src, '') src, campaign, secs, pages from web order by created_at desc limit 200) q),
    'left', (select coalesce(jsonb_agg(q), '[]') from (select session_id, name, phone, status, data -> 'items' as items, data ->> 'total' as total, updated_at as at, coalesce(src, '') src, campaign, secs from gone order by updated_at desc limit 200) q),
    'since', (select min(started_at) from site_visits)
  ) into r;
  return r;
end $$;
revoke all on function public.visit_report(date, date) from public, anon;
grant execute on function public.visit_report(date, date) to authenticated;

-- hidden products cannot be ordered, even from an old open page
do $$
declare
  d text := pg_get_functiondef('public.place_order(jsonb)'::regprocedure);
  l text := 'price := coalesce(nullif((var ->> ''price'')::int, 0), (prod ->> ''price'')::int);';
  g text := 'if coalesce(prod ->> ''hidden'', '''') = ''true'' then raise exception ''% is not available right now.'', prod ->> ''name''; end if; ';
begin
  if position(g in d) > 0 then raise notice 'Already on.';
  elsif position(l in d) = 0 then raise exception 'place_order looks different from v8. Run v8 first.';
  else execute replace(d, l, g || l);
  end if;
end $$;

create or replace function public.store_version() returns int language sql immutable as $$ select 9 $$;
grant execute on function public.store_version() to anon, authenticated;

-- ##### v10_review_photos
-- v10: customers can add up to 3 photos to a review. Run once in Supabase → SQL Editor. Safe to run again.
-- Photos go to their own "reviews" folder: JPG only, at most 600 KB each, at most 600 files a day.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('reviews', 'reviews', true, 614400, array['image/jpeg'])
on conflict (id) do update set public = true, file_size_limit = 614400, allowed_mime_types = array['image/jpeg'];

create or replace function public.review_photo_ok(p_name text) returns boolean
language sql stable security definer set search_path = public, storage as $$
  select p_name ~ '^[0-9a-z]{12,40}/[1-3](-s)?\.jpg$'
    and (select count(*) from (select 1 from storage.objects where bucket_id = 'reviews' and created_at > now() - interval '1 day' limit 601) q) < 600;
$$;
revoke all on function public.review_photo_ok(text) from public;
grant execute on function public.review_photo_ok(text) to anon, authenticated;

drop policy if exists reviews_customer_insert on storage.objects;
create policy reviews_customer_insert on storage.objects for insert to anon, authenticated with check (bucket_id = 'reviews' and public.review_photo_ok(name));
drop policy if exists reviews_staff_read on storage.objects;
create policy reviews_staff_read on storage.objects for select to authenticated using (bucket_id = 'reviews' and public.is_staff());
drop policy if exists reviews_staff_delete on storage.objects;
create policy reviews_staff_delete on storage.objects for delete to authenticated using (bucket_id = 'reviews' and public.is_staff());

create or replace function public.store_version() returns int language sql immutable as $$ select 10 $$;
grant execute on function public.store_version() to anon, authenticated;

commit;
