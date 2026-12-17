-- =============================================================================
-- SpiritNet hardening migration (review phases 1–5)
--   1. permissions & credential protection     4. RADIUS role / agent job leasing
--   2. billing correctness & wallet ledger      5. vouchers & tenant consistency
--   3. DB side of gateway verification (reference/amount validation, claim tokens)
-- Redefines functions in place; no data model rewrite.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 0. Platform admins (Spiritbulb staff) — bypass trial limits
-- -----------------------------------------------------------------------------
create table if not exists public.platform_admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.platform_admins enable row level security;

create or replace function public.is_platform_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from platform_admins where user_id = auth.uid());
$$;

-- -----------------------------------------------------------------------------
-- 1. Constraints, new columns, tenant-consistency keys
-- -----------------------------------------------------------------------------
-- strings that end up in RouterOS scripts / HTML must not carry control or quoting characters
alter table tenants
  add constraint tenants_brand_color_chk check (brand_color ~ '^#[0-9A-Fa-f]{6}$'),
  add constraint tenants_name_chk check (length(name) between 2 and 80 and name !~ '[\r\n<>"$\\`]'),
  add constraint tenants_support_phone_chk check (support_phone is null or support_phone ~ '^[0-9+ ()-]{6,20}$');

alter table tenant_payment_configs
  add constraint tpc_shortcode_chk check (shortcode is null or shortcode ~ '^[0-9]{5,8}$'),
  add constraint tpc_till_chk check (till_number is null or till_number ~ '^[0-9]{5,8}$'),
  add constraint tpc_sender_chk check (at_sender_id is null or at_sender_id ~ '^[A-Za-z0-9 _-]{1,11}$');

alter table routers
  add column if not exists install_token_expires_at timestamptz default now() + interval '24 hours',
  add constraint routers_identity_chk check (identity ~ '^[a-z0-9-]{3,63}$'),
  add constraint routers_name_chk check (length(name) between 1 and 64 and name !~ '[\r\n<>"$\\`]'),
  add constraint routers_site_chk check (site is null or (length(site) <= 120 and site !~ '[\r\n<>"$\\`]')),
  add constraint routers_iface_chk check (hotspot_interface ~ '^[A-Za-z0-9._-]{1,32}$' and pppoe_interface ~ '^[A-Za-z0-9._-]{1,32}$'),
  add constraint routers_networks_chk check (
        masklen(hotspot_network) between 16 and 29 and masklen(pppoe_network) between 16 and 29
    and (hotspot_network <<= '10.0.0.0/8' or hotspot_network <<= '172.16.0.0/12' or hotspot_network <<= '192.168.0.0/16')
    and (pppoe_network   <<= '10.0.0.0/8' or pppoe_network   <<= '172.16.0.0/12' or pppoe_network   <<= '192.168.0.0/16')
    and not (hotspot_network && '10.255.0.0/16'::cidr) and not (pppoe_network && '10.255.0.0/16'::cidr)
    and not (hotspot_network && pppoe_network)),
  add constraint routers_tunnel_chk check (tunnel_ip is null or (masklen(tunnel_ip) = 32 and tunnel_ip << '10.255.0.0/16'::cidr
    and tunnel_ip not in ('10.255.0.0'::inet, '10.255.0.1'::inet, '10.255.255.255'::inet))),
  add constraint routers_wg_pub_chk  check (wg_public_key  is null or wg_public_key  ~ '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$'),
  add constraint routers_wg_priv_chk check (wg_private_key is null or wg_private_key ~ '^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$'),
  add constraint routers_secret_chk check (radius_secret ~ '^[A-Za-z0-9]{16,64}$'),
  add constraint routers_token_chk check (install_token ~ '^[a-f0-9]{36}$');

-- composite unique keys so child rows can be forced into the same tenant
alter table customers        add constraint customers_id_tenant_uq unique (id, tenant_id);
alter table plans            add constraint plans_id_tenant_uq unique (id, tenant_id);
alter table plans            add constraint plans_id_tenant_service_uq unique (id, tenant_id, service);
alter table service_accounts add constraint sa_id_tenant_uq unique (id, tenant_id);
alter table routers          add constraint routers_id_tenant_uq unique (id, tenant_id);
alter table tickets          add constraint tickets_id_tenant_uq unique (id, tenant_id);

alter table customers
  add constraint customers_balance_chk check (balance >= 0),
  add constraint customers_account_no_chk check (account_no ~ '^[A-Za-z0-9-]{2,20}$'),
  add constraint customers_phone_chk check (phone is null or phone ~ '^254[17][0-9]{8}$');
create unique index if not exists customers_tenant_account_ci_uq on customers (tenant_id, upper(account_no));

alter table service_accounts
  add column if not exists period_started_at timestamptz,
  add column if not exists data_allowance_bytes bigint,
  add constraint sa_username_chk check (username ~ '^[A-Za-z0-9._@-]{3,64}$'),
  add constraint sa_password_chk check (length(password) between 4 and 64 and password !~ '[[:space:]"\\'']'),
  add constraint sa_customer_tenant_fk foreign key (customer_id, tenant_id) references customers(id, tenant_id) on delete set null (customer_id),
  add constraint sa_plan_tenant_service_fk foreign key (plan_id, tenant_id, service) references plans(id, tenant_id, service);
create unique index if not exists sa_tenant_username_ci_uq on service_accounts (tenant_id, lower(username));

-- backfill period/allowance for any existing active accounts
update service_accounts sa set
  period_started_at = coalesce(sa.period_started_at, sa.expires_at - make_interval(mins => p.duration_minutes)),
  data_allowance_bytes = case when p.data_cap_mb is null then null else p.data_cap_mb::bigint * 1048576 end
from plans p where p.id = sa.plan_id and sa.expires_at is not null and sa.period_started_at is null;

alter table vouchers
  add column if not exists service service_type not null default 'hotspot',
  add constraint vouchers_service_chk check (service = 'hotspot'),
  add constraint vouchers_code_chk check (code ~ '^[A-Z0-9]{6,16}$'),
  add constraint vouchers_plan_tenant_service_fk foreign key (plan_id, tenant_id, service) references plans(id, tenant_id, service),
  add constraint vouchers_account_tenant_fk foreign key (service_account_id, tenant_id) references service_accounts(id, tenant_id);

alter table payments
  add column if not exists expected_amount numeric(12,2) check (expected_amount is null or expected_amount > 0),
  add column if not exists claim_hash text,
  add column if not exists last_verified_at timestamptz,
  add column if not exists note text,
  add constraint payments_amount_max_chk check (amount <= 1000000),
  add constraint payments_customer_tenant_fk foreign key (customer_id, tenant_id) references customers(id, tenant_id),
  add constraint payments_account_tenant_fk foreign key (service_account_id, tenant_id) references service_accounts(id, tenant_id);

create or replace function public.valid_reference(p_provider payment_provider, p_ref text) returns boolean
language sql immutable as $$
  select case
    when p_provider in ('mpesa_stk','mpesa_c2b') then coalesce(p_ref ~ '^([A-Z0-9]{10}|ws_CO_[A-Za-z0-9_]{6,64})$', false)
    when p_provider = 'intasend' then coalesce(p_ref ~ '^[A-Za-z0-9_-]{4,40}$', false)
    else p_ref is null or length(p_ref) between 1 and 60 end;
$$;
alter table payments add constraint payments_reference_chk check (reference is null or valid_reference(provider, reference));

alter table tickets
  add constraint tickets_customer_tenant_fk foreign key (customer_id, tenant_id) references customers(id, tenant_id) on delete set null (customer_id),
  add constraint tickets_subject_chk check (length(subject) between 1 and 200);
alter table ticket_messages
  add constraint tm_ticket_tenant_fk foreign key (ticket_id, tenant_id) references tickets(id, tenant_id) on delete cascade,
  add constraint tm_body_chk check (length(body) between 1 and 4000);

alter table coa_queue
  add column if not exists claimed_at timestamptz,
  add column if not exists claimed_by text,
  add constraint coa_router_tenant_fk foreign key (router_id, tenant_id) references routers(id, tenant_id) on delete cascade;
create unique index if not exists coa_pending_uq on coa_queue (router_id, username, action) where status = 'pending';

alter table sms_outbox
  add column if not exists dedupe_key text,
  add column if not exists claimed_at timestamptz,
  add column if not exists claimed_by text,
  add constraint sms_phone_chk check (phone ~ '^254[17][0-9]{8}$'),
  add constraint sms_message_chk check (length(message) between 1 and 480);
create unique index if not exists sms_dedupe_uq on sms_outbox (tenant_id, dedupe_key) where dedupe_key is not null;

-- -----------------------------------------------------------------------------
-- 2. Wallet ledger and rate limiting
-- -----------------------------------------------------------------------------
create table if not exists wallet_transactions (
  id                 bigserial primary key,
  tenant_id          uuid not null references tenants(id) on delete cascade,
  customer_id        uuid not null,
  amount             numeric(12,2) not null check (amount <> 0),
  balance_after      numeric(12,2) not null check (balance_after >= 0),
  kind               text not null check (kind in ('payment','renewal','adjustment')),
  payment_id         uuid references payments(id),
  service_account_id uuid references service_accounts(id),
  note               text,
  created_by         uuid,
  created_at         timestamptz not null default now(),
  foreign key (customer_id, tenant_id) references customers(id, tenant_id) on delete cascade
);
create index if not exists wallet_tx_customer_idx on wallet_transactions (customer_id, created_at desc);
create unique index if not exists wallet_tx_payment_uq on wallet_transactions (payment_id) where kind = 'payment';
alter table wallet_transactions enable row level security;
create policy wallet_read on wallet_transactions for select to authenticated using (is_member(tenant_id));

-- opening balances so ledger sum always equals customers.balance
insert into wallet_transactions (tenant_id, customer_id, amount, balance_after, kind, note)
select tenant_id, id, balance, balance, 'adjustment', 'opening balance' from customers where balance > 0;

create table if not exists rate_limits (
  key          text not null,
  window_start timestamptz not null,
  hits         integer not null default 0,
  primary key (key, window_start)
);
alter table rate_limits enable row level security;

-- -----------------------------------------------------------------------------
-- 3. Helpers
-- -----------------------------------------------------------------------------
create or replace function public.normalize_phone(p text) returns text
language sql immutable as $$
  -- returns a Kenyan MSISDN (2547XXXXXXXX / 2541XXXXXXXX) or NULL; never passes junk through
  select case
    when d ~ '^254[17][0-9]{8}$' then d
    when d ~ '^0[17][0-9]{8}$'   then '254' || substr(d, 2)
    when d ~ '^[17][0-9]{8}$'    then '254' || d
    else null end
  from (select regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g') as d) s;
$$;

-- cryptographically secure codes (pgcrypto lives in "extensions" on Supabase)
create or replace function public.random_code(len int default 10) returns text
language plpgsql volatile set search_path = public, extensions as $$
declare b bytea; out text := ''; alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  if len not between 6 and 16 then raise exception 'code length must be 6..16'; end if;
  b := extensions.gen_random_bytes(len);
  for i in 0 .. len - 1 loop
    out := out || substr(alphabet, 1 + (get_byte(b, i) % 32), 1);  -- 256 % 32 = 0 → unbiased
  end loop;
  return out;
end $$;

create or replace function public.random_digits(len int default 6) returns text
language plpgsql volatile set search_path = public, extensions as $$
declare b bytea; out text := ''; v int;
begin
  if len not between 6 and 16 then
    raise exception 'digit length must be 6..16';
  end if;

  b := extensions.gen_random_bytes(len * 4);
  for i in 0 .. len - 1 loop
    v := ((get_byte(b, 4*i) << 24) | (get_byte(b, 4*i+1) << 16) | (get_byte(b, 4*i+2) << 8) | get_byte(b, 4*i+3)) & 2147483647;
    out := out || (v % 10)::text;
  end loop;
  return out;
end $$;

create or replace function public.valid_mac(p text) returns macaddr language sql immutable as $$
  select case when p ~ '^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$' then p::macaddr end;
$$;

create or replace function public.redact(j jsonb) returns jsonb language sql immutable as $$
  select coalesce(j, '{}'::jsonb) - array['password','wg_private_key','radius_secret','install_token',
    'consumer_key','consumer_secret','passkey','intasend_secret_key','intasend_webhook_challenge',
    'at_api_key','claim_hash','raw'];
$$;

create or replace function public.audit_trigger() returns trigger
language plpgsql security definer set search_path = public as $$
declare rec record; diff jsonb;
begin
  rec := coalesce(new, old);
  -- rows removed by deleting a whole ISP (cascade) have no tenant left to log against
  if tg_op = 'DELETE' and not exists (select 1 from tenants where id = rec.tenant_id) then return rec; end if;
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, n.value) into diff
    from jsonb_each(redact(to_jsonb(new))) n join jsonb_each(redact(to_jsonb(old))) o using (key)
    where n.value is distinct from o.value;
    if diff is null then return new; end if;
  else
    diff := redact(to_jsonb(rec));
  end if;
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (rec.tenant_id, auth.uid(), lower(tg_op), tg_table_name, rec.id::text, diff);
  return rec;
end $$;

-- SMS: normalise phone, silently drop undeliverable numbers (never break billing jobs)
create or replace function public.sms_before_insert() returns trigger language plpgsql as $$
begin
  new.phone := normalize_phone(new.phone);
  if new.phone is null then return null; end if;
  new.message := left(new.message, 480);
  return new;
end $$;
drop trigger if exists sms_normalize on sms_outbox;
create trigger sms_normalize before insert on sms_outbox for each row execute function sms_before_insert();

create or replace function public.queue_sms(p_tenant uuid, p_phone text, p_message text, p_key text)
returns void language sql security definer set search_path = public as $$
  insert into sms_outbox(tenant_id, phone, message, dedupe_key) values (p_tenant, p_phone, p_message, p_key)
  on conflict do nothing;
$$;

create or replace function public.hit_rate_limit(p_key text, p_max int, p_window_seconds int)
returns boolean language plpgsql security definer set search_path = public as $$
declare w timestamptz; n int;
begin
  w := to_timestamp(floor(extract(epoch from now()) / p_window_seconds) * p_window_seconds);
  insert into rate_limits(key, window_start, hits) values (left(p_key, 200), w, 1)
  on conflict (key, window_start) do update set hits = rate_limits.hits + 1
  returning hits into n;
  return n <= p_max;
end $$;

-- -----------------------------------------------------------------------------
-- 4. Onboarding & configuration
-- -----------------------------------------------------------------------------
create or replace function public.create_tenant(p_name text, p_slug text, p_phone text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare tid uuid; uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not authenticated'; end if;
  perform pg_advisory_xact_lock(hashtext('spiritnet.create_tenant'));
  if not is_platform_admin() then
    if not exists (select 1 from auth.users where id = uid and email_confirmed_at is not null) then
      raise exception 'Confirm your email address before creating an ISP';
    end if;
    if exists (select 1 from tenant_members where user_id = uid and role = 'owner') then
      raise exception 'You already own an ISP. Contact Spiritbulb to add another.';
    end if;
    if (select count(*) from tenants where created_at > now() - interval '1 hour') >= 20 then
      raise exception 'Too many sign-ups right now, please try again later';
    end if;
  end if;
  insert into tenants(name, slug, phone, platform_plan) values (trim(p_name), lower(trim(p_slug)), normalize_phone(p_phone), 'trial')
  returning id into tid;
  insert into tenant_members(tenant_id, user_id, role) values (tid, uid, 'owner');
  insert into tenant_payment_configs(tenant_id) values (tid);
  insert into plans(tenant_id, name, service, price, duration_minutes, upload_kbps, download_kbps, devices, sort_order) values
    (tid, '1 Hour',   'hotspot', 10,   60,     1024, 3072, 1, 1),
    (tid, '24 Hours', 'hotspot', 50,   1440,   2048, 5120, 1, 2),
    (tid, '7 Days',   'hotspot', 250,  10080,  2048, 5120, 2, 3),
    (tid, '30 Days',  'hotspot', 800,  43200,  3072, 8192, 2, 4),
    (tid, 'Home 10Mbps', 'pppoe', 2000, 43200, 5120, 10240, 1, 10),
    (tid, 'Home 20Mbps', 'pppoe', 3000, 43200, 10240, 20480, 1, 11);
  return tid;
end $$;

create or replace function public.set_payment_config(p_tenant uuid, cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare changed jsonb;
begin
  if not is_member(p_tenant, '{owner,admin}') then raise exception 'forbidden'; end if;
  insert into tenant_payment_configs(tenant_id) values (p_tenant) on conflict do nothing;
  update tenant_payment_configs c set
    stk_provider     = coalesce(nullif(cfg->>'stk_provider',''), c.stk_provider),
    daraja_env       = coalesce(nullif(cfg->>'daraja_env',''), c.daraja_env),
    shortcode_type   = coalesce(nullif(cfg->>'shortcode_type',''), c.shortcode_type),
    shortcode        = coalesce(nullif(cfg->>'shortcode',''), c.shortcode),
    till_number      = coalesce(nullif(cfg->>'till_number',''), c.till_number),
    consumer_key     = coalesce(nullif(cfg->>'consumer_key',''), c.consumer_key),
    consumer_secret  = coalesce(nullif(cfg->>'consumer_secret',''), c.consumer_secret),
    passkey          = coalesce(nullif(cfg->>'passkey',''), c.passkey),
    intasend_env             = coalesce(nullif(cfg->>'intasend_env',''), c.intasend_env),
    intasend_publishable_key = coalesce(nullif(cfg->>'intasend_publishable_key',''), c.intasend_publishable_key),
    intasend_secret_key      = coalesce(nullif(cfg->>'intasend_secret_key',''), c.intasend_secret_key),
    intasend_webhook_challenge = coalesce(nullif(cfg->>'intasend_webhook_challenge',''), c.intasend_webhook_challenge),
    at_username      = coalesce(nullif(cfg->>'at_username',''), c.at_username),
    at_api_key       = coalesce(nullif(cfg->>'at_api_key',''), c.at_api_key),
    at_sender_id     = coalesce(nullif(cfg->>'at_sender_id',''), c.at_sender_id),
    updated_at = now()
  where c.tenant_id = p_tenant;
  -- audit only WHICH fields changed, never values
  select coalesce(jsonb_agg(k order by k), '[]'::jsonb) into changed
  from jsonb_object_keys(cfg) k where coalesce(cfg->>k, '') <> '';
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (p_tenant, auth.uid(), 'update', 'payment_config', p_tenant::text, jsonb_build_object('changed_fields', changed));
end $$;

-- -----------------------------------------------------------------------------
-- 5. Account lifecycle
-- -----------------------------------------------------------------------------
create or replace function public.extend_account(p_account uuid, p_plan uuid)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare a service_accounts; p plans; cap bigint; new_exp timestamptz;
begin
  select * into a from service_accounts where id = p_account for update;
  if a.id is null then raise exception 'account not found'; end if;
  select * into p from plans where id = p_plan;
  if p.id is null or p.tenant_id <> a.tenant_id or p.service <> a.service then
    raise exception 'plan does not belong to this ISP/service';
  end if;
  if a.status = 'suspended' then raise exception 'account is suspended'; end if;
  cap := case when p.data_cap_mb is null then null else p.data_cap_mb::bigint * 1048576 end;
  if a.status <> 'active' or a.expires_at is null or a.expires_at <= now() then
    -- new period: usage counting restarts now
    update service_accounts set plan_id = p.id, status = 'active', period_started_at = now(),
           expires_at = now() + make_interval(mins => p.duration_minutes), data_allowance_bytes = cap
    where id = a.id returning expires_at into new_exp;
  else
    -- stacked purchase: time and data add up within the same period
    update service_accounts set plan_id = p.id,
           expires_at = a.expires_at + make_interval(mins => p.duration_minutes),
           data_allowance_bytes = case when a.data_allowance_bytes is null or cap is null then null
                                       else a.data_allowance_bytes + cap end
    where id = a.id returning expires_at into new_exp;
  end if;
  return new_exp;
end $$;

create or replace function public.wallet_post(p_customer uuid, p_amount numeric, p_kind text,
  p_payment uuid default null, p_account uuid default null, p_note text default null)
returns numeric language plpgsql security definer set search_path = public as $$
declare c customers;
begin
  update customers set balance = balance + p_amount where id = p_customer returning * into c;
  if c.id is null then raise exception 'customer not found'; end if;
  insert into wallet_transactions(tenant_id, customer_id, amount, balance_after, kind, payment_id, service_account_id, note, created_by)
  values (c.tenant_id, c.id, p_amount, c.balance, p_kind, p_payment, p_account, p_note, auth.uid());
  return c.balance;
end $$;

-- PPPoE only; locks the customer first (consistent lock order: customer -> accounts)
create or replace function public.renew_from_balance(p_customer uuid)
returns int language plpgsql security definer set search_path = public as $$
declare c customers; a record; renewed int := 0; new_exp timestamptz;
begin
  select * into c from customers where id = p_customer for update;
  if c.id is null then return 0; end if;
  for a in
    select sa.id, sa.username, sa.tenant_id, p.price, p.id as plan_id, p.name as plan_name
    from service_accounts sa
    join plans p on p.id = sa.plan_id and p.tenant_id = sa.tenant_id and p.service = sa.service
    where sa.customer_id = p_customer and sa.service = 'pppoe' and sa.auto_renew
      and sa.status <> 'suspended' and p.is_active
      and (sa.expires_at is null or sa.expires_at < now() + interval '3 days')
    order by sa.expires_at nulls first, sa.id
    for update of sa
  loop
    exit when c.balance < a.price;
    c.balance := wallet_post(c.id, -a.price, 'renewal', null, a.id, a.plan_name);
    new_exp := extend_account(a.id, a.plan_id);
    perform queue_sms(a.tenant_id, c.phone,
      format('Hi %s, your %s internet (%s) is active until %s. Thank you!', split_part(c.full_name, ' ', 1),
             a.plan_name, a.username, to_char(new_exp at time zone 'Africa/Nairobi', 'DD Mon HH24:MI')),
      'renew:' || a.id || ':' || extract(epoch from new_exp)::bigint);
    renewed := renewed + 1;
  end loop;
  return renewed;
end $$;

create or replace function public.mark_unmatched(p_payment uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  update payments set status = 'unmatched', failure_reason = p_reason where id = p_payment;
  return jsonb_build_object('applied', false, 'reason', p_reason);
end $$;

create or replace function public.apply_payment(p_payment uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pay payments; pl plans; acc service_accounts; cust customers; n int; ref text; required numeric;
begin
  select * into pay from payments where id = p_payment for update;
  if pay.id is null or pay.status <> 'completed' then return jsonb_build_object('applied', false, 'reason', 'not completed'); end if;
  if pay.intent ? 'applied' then return jsonb_build_object('applied', true, 'duplicate', true); end if;

  -- 1) hotspot purchase from the captive portal
  if pay.intent->>'kind' = 'hotspot' then
    select * into pl from plans
    where id = (pay.intent->>'plan_id')::uuid and tenant_id = pay.tenant_id and service = 'hotspot' and is_active;
    if pl.id is null then return mark_unmatched(pay.id, 'package not available'); end if;
    required := coalesce(pay.expected_amount, pl.price);
    if pay.amount < required then
      return mark_unmatched(pay.id, format('underpaid: received %s, expected %s', pay.amount, required));
    end if;
    if pay.phone is null then return mark_unmatched(pay.id, 'payer phone missing'); end if;

    insert into service_accounts(tenant_id, service, username, password, phone, plan_id, mac_address)
    values (pay.tenant_id, 'hotspot', pay.phone, random_digits(6), pay.phone, pl.id, valid_mac(pay.intent->>'mac'))
    on conflict do nothing;
    select * into acc from service_accounts where tenant_id = pay.tenant_id and lower(username) = pay.phone for update;
    if acc.service <> 'hotspot' then return mark_unmatched(pay.id, 'phone is already a PPPoE login'); end if;
    if acc.status = 'suspended' then return mark_unmatched(pay.id, 'hotspot account is suspended'); end if;

    perform extend_account(acc.id, pl.id);
    update payments set service_account_id = acc.id, intent = intent || '{"applied":true}',
           note = case when pay.amount > required then format('overpaid by %s', pay.amount - required) else note end
    where id = pay.id;
    perform queue_sms(pay.tenant_id, pay.phone,
      format('WiFi %s active. Login: %s Password: %s. Keep this SMS to reconnect.', pl.name, acc.username, acc.password),
      'creds:' || pay.id);
    return jsonb_build_object('applied', true, 'username', acc.username, 'password', acc.password);
  end if;

  -- 2) account payment: explicit customer -> account number -> PPPoE username -> unique phone
  if pay.intent ? 'customer_id' then
    select * into cust from customers where id = (pay.intent->>'customer_id')::uuid and tenant_id = pay.tenant_id;
    if cust.id is null then return mark_unmatched(pay.id, 'customer not found in this ISP'); end if;
  else
    ref := nullif(trim(coalesce(pay.account_ref, '')), '');
    if ref is not null then
      select * into cust from customers where tenant_id = pay.tenant_id and upper(account_no) = upper(ref);
      if cust.id is null then
        select count(distinct sa.customer_id) into n from service_accounts sa
        where sa.tenant_id = pay.tenant_id and lower(sa.username) = lower(ref) and sa.customer_id is not null;
        if n = 1 then
          select c.* into cust from customers c join service_accounts sa on sa.customer_id = c.id
          where sa.tenant_id = pay.tenant_id and lower(sa.username) = lower(ref) limit 1;
        end if;
      end if;
    end if;
    if cust.id is null and pay.phone is not null then
      select count(*) into n from customers where tenant_id = pay.tenant_id and phone = pay.phone;
      if n > 1 then
        return mark_unmatched(pay.id, format('ambiguous: %s customers share phone %s', n, pay.phone));
      elsif n = 1 then
        select * into cust from customers where tenant_id = pay.tenant_id and phone = pay.phone;
      end if;
    end if;
    if cust.id is null then return mark_unmatched(pay.id, 'no customer matches account/phone'); end if;
  end if;

  perform wallet_post(cust.id, pay.amount, 'payment', pay.id, null, pay.reference);
  update payments set customer_id = cust.id, intent = intent || '{"applied":true}' where id = pay.id;
  return jsonb_build_object('applied', true, 'customer_id', cust.id, 'renewed', renew_from_balance(cust.id));
end $$;

-- Webhooks only (service role). Validates reference and amount; idempotent; never overwrites expected_amount.
create or replace function public.complete_payment(
  p_payment uuid, p_reference text, p_amount numeric default null, p_phone text default null,
  p_payer text default null, p_raw jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pay payments;
begin
  select * into pay from payments where id = p_payment for update;
  if pay.id is null then raise exception 'payment % not found', p_payment; end if;

  if pay.status in ('completed', 'unmatched') then
    -- a provisional STK-query reference may be upgraded to the real M-Pesa receipt
    if pay.reference like 'ws\_CO\_%' and coalesce(p_reference ~ '^[A-Z0-9]{10}$', false)
       and not exists (select 1 from payments where provider = pay.provider and reference = p_reference) then
      update payments set reference = p_reference where id = pay.id;
    end if;
    return jsonb_build_object('applied', true, 'duplicate', true);
  end if;

  if p_amount is null or p_amount <= 0 or p_amount > 1000000 then raise exception 'invalid amount'; end if;
  if p_reference is null or not valid_reference(pay.provider, p_reference) then raise exception 'invalid payment reference'; end if;
  if exists (select 1 from payments where provider = pay.provider and reference = p_reference and id <> pay.id) then
    update payments set status = 'failed', failure_reason = 'duplicate provider reference' where id = pay.id;
    return jsonb_build_object('applied', false, 'reason', 'duplicate reference');
  end if;

  update payments set
    status = 'completed', reference = p_reference, amount = p_amount,
    phone = coalesce(normalize_phone(p_phone), phone), payer_name = coalesce(left(p_payer, 120), payer_name),
    raw = coalesce(p_raw, raw), completed_at = now(), failure_reason = null,
    note = case when expected_amount is not null and p_amount <> expected_amount
                then format('expected %s, received %s', expected_amount, p_amount) end
  where id = pay.id;
  return apply_payment(pay.id);
end $$;

create or replace function public.fail_payment(p_payment uuid, p_reason text, p_raw jsonb default null)
returns void language sql security definer set search_path = public as $$
  update payments set status = 'failed', failure_reason = left(p_reason, 300), raw = coalesce(p_raw, raw)
  where id = p_payment and status = 'pending';
$$;

drop function if exists public.ingest_external_payment(uuid, payment_provider, text, numeric, text, text, text, jsonb);
create or replace function public.ingest_external_payment(
  p_tenant uuid, p_provider payment_provider, p_reference text, p_amount numeric,
  p_phone text, p_account_ref text, p_payer text, p_raw jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  if p_provider not in ('mpesa_c2b', 'intasend') then raise exception 'unsupported provider'; end if;
  if not exists (select 1 from tenants where id = p_tenant) then raise exception 'unknown tenant'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000 then raise exception 'invalid amount'; end if;
  if p_reference is null or not valid_reference(p_provider, p_reference) then raise exception 'invalid payment reference'; end if;
  insert into payments(tenant_id, provider, status, amount, phone, reference, account_ref, payer_name, raw, completed_at)
  values (p_tenant, p_provider, 'completed', p_amount, normalize_phone(p_phone), p_reference,
          left(nullif(trim(p_account_ref), ''), 40), left(p_payer, 120), p_raw, now())
  on conflict (provider, reference) where reference is not null do nothing
  returning id into pid;
  if pid is null then return jsonb_build_object('duplicate', true); end if;
  return apply_payment(pid);
end $$;

create or replace function public.allocate_payment(p_payment uuid, p_customer uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pay payments; c customers;
begin
  select * into pay from payments where id = p_payment for update;
  if pay.id is null or not is_member(pay.tenant_id, '{owner,admin,finance}') then raise exception 'forbidden'; end if;
  if pay.status <> 'unmatched' then raise exception 'payment is not unmatched'; end if;
  select * into c from customers where id = p_customer;
  if c.id is null or c.tenant_id <> pay.tenant_id then raise exception 'customer does not belong to this ISP'; end if;
  update payments set status = 'completed', failure_reason = null,
         intent = jsonb_build_object('kind', 'account', 'customer_id', c.id, 'allocated_by', auth.uid())
  where id = p_payment;
  return apply_payment(p_payment);
end $$;

create or replace function public.record_manual_payment(p_customer uuid, p_amount numeric,
  p_provider payment_provider default 'cash', p_reference text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c customers; pid uuid;
begin
  select * into c from customers where id = p_customer;
  if c.id is null or not is_member(c.tenant_id, '{owner,admin,finance}') then raise exception 'forbidden'; end if;
  if p_provider not in ('cash', 'manual') then raise exception 'only cash/manual allowed'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 1000000 then raise exception 'invalid amount'; end if;
  insert into payments(tenant_id, provider, status, amount, expected_amount, phone, reference, intent, created_by, completed_at)
  values (c.tenant_id, p_provider, 'completed', p_amount, p_amount, c.phone, nullif(left(trim(p_reference), 60), ''),
          jsonb_build_object('kind', 'account', 'customer_id', c.id), auth.uid(), now())
  returning id into pid;
  return apply_payment(pid);
end $$;

-- staff actions on accounts (status / credentials) — the only way to change them from the app
create or replace function public.set_account_status(p_account uuid, p_action text)
returns account_status language plpgsql security definer set search_path = public as $$
declare a service_accounts; s account_status;
begin
  select * into a from service_accounts where id = p_account for update;
  if a.id is null or not is_member(a.tenant_id, '{owner,admin,support}') then raise exception 'forbidden'; end if;
  if p_action = 'suspend' then
    s := 'suspended';
  elsif p_action = 'resume' then
    if a.status <> 'suspended' then raise exception 'account is not suspended'; end if;
    s := case when a.expires_at > now() then 'active' else 'expired' end;
  else
    raise exception 'unknown action';
  end if;
  update service_accounts set status = s where id = a.id;
  if s = 'suspended' then perform disconnect_user(a.tenant_id, a.username); end if;
  return s;
end $$;

create or replace function public.reveal_account_password(p_account uuid)
returns text language plpgsql security definer set search_path = public as $$
declare a service_accounts;
begin
  select * into a from service_accounts where id = p_account;
  if a.id is null or not is_member(a.tenant_id, '{owner,admin}') then raise exception 'forbidden'; end if;
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (a.tenant_id, auth.uid(), 'reveal_password', 'service_accounts', a.id::text, jsonb_build_object('username', a.username));
  return a.password;
end $$;

create or replace function public.reset_account_password(p_account uuid)
returns text language plpgsql security definer set search_path = public as $$
declare a service_accounts; pw text := lower(random_code(8));
begin
  select * into a from service_accounts where id = p_account for update;
  if a.id is null or not is_member(a.tenant_id, '{owner,admin,support}') then raise exception 'forbidden'; end if;
  update service_accounts set password = pw where id = a.id;
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (a.tenant_id, auth.uid(), 'reset_password', 'service_accounts', a.id::text, jsonb_build_object('username', a.username));
  perform disconnect_user(a.tenant_id, a.username);
  return pw;
end $$;

-- -----------------------------------------------------------------------------
-- 6. Vouchers
-- -----------------------------------------------------------------------------
drop function if exists public.generate_vouchers(uuid, int, text);
create or replace function public.generate_vouchers(p_plan uuid, p_qty int, p_batch text default null, p_len int default 10)
returns setof vouchers language plpgsql security definer set search_path = public as $$
declare pl plans; b text; made int := 0; tries int := 0; v vouchers;
begin
  select * into pl from plans where id = p_plan;
  if pl.id is null or not is_member(pl.tenant_id, '{owner,admin}') then raise exception 'forbidden'; end if;
  if pl.service <> 'hotspot' or not pl.is_active then raise exception 'vouchers need an active hotspot package'; end if;
  if p_qty is null or p_qty not between 1 and 1000 then raise exception 'qty must be 1..1000'; end if;
  if p_len is null or p_len not between 8 and 16 then raise exception 'voucher length must be 8..16'; end if;
  b := coalesce(nullif(trim(p_batch), ''), to_char(now() at time zone 'Africa/Nairobi', 'YYMMDD-HH24MI'));
  if b !~ '^[A-Za-z0-9 _:-]{1,40}$' then raise exception 'invalid batch name'; end if;
  while made < p_qty loop
    tries := tries + 1;
    if tries > p_qty * 5 then raise exception 'could not generate unique voucher codes'; end if;
    v := null;
    insert into vouchers(tenant_id, plan_id, code, batch)
    select pl.tenant_id, pl.id, x.c, b from (select random_code(p_len) as c) x
    where x.c ~ '[A-Z]'                                   -- never all-digit (cannot collide with phone logins)
      and not exists (select 1 from service_accounts s where s.tenant_id = pl.tenant_id and lower(s.username) = lower(x.c))
    on conflict do nothing
    returning * into v;
    if v.id is not null then made := made + 1; return next v; end if;
  end loop;
end $$;

create or replace function public.void_vouchers(p_tenant uuid, p_batch text)
returns int language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not is_member(p_tenant, '{owner,admin}') then raise exception 'forbidden'; end if;
  update vouchers set status = 'void' where tenant_id = p_tenant and batch = p_batch and status = 'unused';
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.redeem_voucher(p_tenant uuid, p_code text, p_mac text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v vouchers; acc service_accounts; v_code text;
begin
  v_code := upper(regexp_replace(coalesce(p_code, ''), '[[:space:]-]', '', 'g'));
  if v_code !~ '^[A-Z0-9]{6,16}$' then return jsonb_build_object('ok', false, 'error', 'Invalid voucher'); end if;
  select * into v from vouchers where tenant_id = p_tenant and code = v_code for update;
  if v.id is null or v.status = 'void' then return jsonb_build_object('ok', false, 'error', 'Invalid voucher'); end if;
  if v.status = 'used' then
    select * into acc from service_accounts where id = v.service_account_id;
    if acc.status = 'active' and acc.expires_at > now() then
      return jsonb_build_object('ok', true, 'username', acc.username, 'password', acc.password);
    end if;
    return jsonb_build_object('ok', false, 'error', 'Voucher already used up');
  end if;
  insert into service_accounts(tenant_id, service, username, password, plan_id, mac_address)
  values (p_tenant, 'hotspot', v.code, v.code, v.plan_id, valid_mac(p_mac))
  on conflict do nothing
  returning * into acc;
  if acc.id is null then return jsonb_build_object('ok', false, 'error', 'Voucher cannot be used, contact support'); end if;
  perform extend_account(acc.id, v.plan_id);
  update vouchers set status = 'used', used_at = now(), service_account_id = acc.id where id = v.id;
  return jsonb_build_object('ok', true, 'username', acc.username, 'password', acc.password);
end $$;

-- -----------------------------------------------------------------------------
-- 7. Enforcement
-- -----------------------------------------------------------------------------
create or replace function public.disconnect_user(p_tenant uuid, p_username text)
returns int language plpgsql security definer set search_path = public, radius as $$
declare n int;
begin
  insert into coa_queue(tenant_id, router_id, username, action)
  select distinct p_tenant, r.id, p_username, 'disconnect'
  from radius.radacct a join routers r on r.tunnel_ip = a.nasipaddress and r.tenant_id = p_tenant
  where a.tenant_id = p_tenant and a.username = p_username and a.acctstoptime is null
  on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.expire_accounts()
returns int language plpgsql security definer set search_path = public as $$
declare a record; n int := 0;
begin
  -- never run two expiry passes at once (cron overlap)
  if not pg_try_advisory_xact_lock(hashtext('spiritnet.expire_accounts')) then return 0; end if;

  perform renew_from_balance(c.id) from customers c
  where c.balance > 0 and exists (
    select 1 from service_accounts sa where sa.customer_id = c.id and sa.service = 'pppoe' and sa.auto_renew
      and sa.status = 'active' and sa.expires_at < now() + interval '5 minutes');

  for a in
    update service_accounts set status = 'expired'
    where status = 'active' and expires_at <= now()
    returning id, tenant_id, username, service, customer_id, expires_at
  loop
    perform disconnect_user(a.tenant_id, a.username);
    if a.service = 'pppoe' then
      perform queue_sms(a.tenant_id, c.phone,
        format('Hi %s, your internet subscription has expired. Pay via M-Pesa Paybill %s, Account %s to reconnect.',
               split_part(c.full_name, ' ', 1), coalesce(pc.shortcode, pc.till_number, ''), c.account_no),
        'expired:' || a.id || ':' || extract(epoch from a.expires_at)::bigint)
      from customers c left join tenant_payment_configs pc on pc.tenant_id = c.tenant_id
      where c.id = a.customer_id and c.phone is not null;
    end if;
    n := n + 1;
  end loop;

  if extract(hour from now() at time zone 'Africa/Nairobi') = 9 then
    perform queue_sms(sa.tenant_id, c.phone,
      format('Reminder: your %s internet expires on %s. Pay KES %s via Paybill %s, Account %s.',
             p.name, to_char(sa.expires_at at time zone 'Africa/Nairobi', 'DD Mon'),
             greatest(p.price - c.balance, 0), coalesce(pc.shortcode, pc.till_number, ''), c.account_no),
      'remind:' || sa.id || ':' || (now() at time zone 'Africa/Nairobi')::date)
    from service_accounts sa join customers c on c.id = sa.customer_id join plans p on p.id = sa.plan_id
    left join tenant_payment_configs pc on pc.tenant_id = sa.tenant_id
    where sa.service = 'pppoe' and sa.status = 'active' and c.phone is not null and c.balance < p.price
      and sa.expires_at::date = (now() + interval '3 days')::date;
  end if;
  return n;
end $$;

create or replace function public.assign_router_tunnel(p_router uuid)
returns inet language plpgsql security definer set search_path = public as $$
declare ip inet;
begin
  perform pg_advisory_xact_lock(hashtext('spiritnet.assign_router_tunnel'));
  select tunnel_ip into ip from routers where id = p_router for update;
  if ip is not null then return ip; end if;
  select '10.255.0.0'::inet + n into ip
  from generate_series(2, 65534) n
  where not exists (select 1 from routers r where r.tunnel_ip = '10.255.0.0'::inet + n)
  order by n limit 1;
  if ip is null then raise exception 'tunnel address pool exhausted'; end if;
  update routers set tunnel_ip = ip where id = p_router;
  return ip;
end $$;

-- -----------------------------------------------------------------------------
-- 8. RADIUS views (exact Session-Timeout, per-period data allowance, >4 GB caps)
-- -----------------------------------------------------------------------------
drop view if exists radius.radreply;
drop view if exists radius.radcheck;
drop view if exists radius.valid_accounts;

create view radius.valid_accounts as
select sa.id, sa.tenant_id, sa.username, sa.password, sa.static_ip, sa.expires_at,
       sa.period_started_at, sa.data_allowance_bytes,
       p.upload_kbps, p.download_kbps, p.devices, host(r.tunnel_ip) as nasname
from public.service_accounts sa
join public.plans p   on p.id = sa.plan_id and p.tenant_id = sa.tenant_id and p.service = sa.service
join public.tenants t on t.id = sa.tenant_id and t.is_active
join public.routers r on r.tenant_id = sa.tenant_id and r.tunnel_ip is not null
where sa.status = 'active' and sa.expires_at > now();

create view radius.radcheck as
  select 1 as id, username, 'Cleartext-Password'::text as attribute, ':='::text as op, password as value, nasname
  from radius.valid_accounts
  union all
  select 2, username, 'Simultaneous-Use', ':=', devices::text, nasname
  from radius.valid_accounts;

create view radius.radreply as
  select 1 as id, username, 'Mikrotik-Rate-Limit'::text as attribute, '='::text as op,
         upload_kbps || 'k/' || download_kbps || 'k' as value, nasname
  from radius.valid_accounts
  union all
  -- exact remaining seconds (no rounding up to a minimum)
  select 2, username, 'Session-Timeout', '=',
         greatest(1, ceil(extract(epoch from (expires_at - now()))))::bigint::text, nasname
  from radius.valid_accounts
  union all
  select 3, username, 'Framed-IP-Address', '=', host(static_ip), nasname
  from radius.valid_accounts where static_ip is not null
  union all
  select x.id, va.username, x.attribute, '=', x.value, va.nasname
  from radius.valid_accounts va
  cross join lateral (
    select greatest(1::bigint, va.data_allowance_bytes - coalesce((
      select sum(coalesce(a.acctinputoctets, 0) + coalesce(a.acctoutputoctets, 0))::bigint
      from radius.radacct a
      where a.tenant_id = va.tenant_id and a.username = va.username and a.acctstarttime >= va.period_started_at), 0)) as rem
  ) u
  cross join lateral (values
    (4, 'Mikrotik-Total-Limit'::text, (u.rem % 4294967296)::text),
    (5, 'Mikrotik-Total-Limit-Gigawords'::text, (u.rem / 4294967296)::text)) x(id, attribute, value)
  where va.data_allowance_bytes is not null;

-- -----------------------------------------------------------------------------
-- 9. Agent job functions (leased claims: no double sends across agents/ticks)
-- -----------------------------------------------------------------------------
create or replace function radius.agent_claim_coa(p_worker text, p_limit int default 50)
returns table (job_id bigint, username text, host text, secret text, attempts int)
language plpgsql security definer set search_path = public, radius as $$
#variable_conflict use_column
begin
  return query
  with c as (
    select q.id from public.coa_queue q
    where q.status = 'pending' and (q.claimed_at is null or q.claimed_at < now() - interval '60 seconds')
    order by q.created_at limit p_limit for update skip locked)
  update public.coa_queue q set claimed_at = now(), claimed_by = left(p_worker, 60), attempts = q.attempts + 1
  from c, public.routers r
  where q.id = c.id and r.id = q.router_id and r.tunnel_ip is not null
  returning q.id, q.username, host(r.tunnel_ip), r.radius_secret, q.attempts;
end $$;

create or replace function radius.agent_finish_coa(p_job bigint, p_ok boolean, p_error text default null)
returns void language sql security definer set search_path = public as $$
  update public.coa_queue set
    status = (case when p_ok then 'done' when attempts >= 5 then 'failed' else 'pending' end)::queue_status,
    claimed_at = case when p_ok then claimed_at end,
    processed_at = case when p_ok then now() end,
    last_error = left(p_error, 500)
  where id = p_job;
$$;

create or replace function radius.agent_claim_sms(p_worker text, p_limit int default 50)
returns table (job_id bigint, phone text, message text, attempts int, at_username text, at_api_key text, at_sender_id text)
language plpgsql security definer set search_path = public, radius as $$
#variable_conflict use_column
begin
  return query
  with c as (
    select s.id from public.sms_outbox s
    where s.status = 'pending' and (s.claimed_at is null or s.claimed_at < now() - interval '120 seconds')
    order by s.created_at limit p_limit for update skip locked)
  update public.sms_outbox s set claimed_at = now(), claimed_by = left(p_worker, 60), attempts = s.attempts + 1
  from c
  where s.id = c.id
  returning s.id, s.phone, s.message, s.attempts,
    (select pc.at_username  from public.tenant_payment_configs pc where pc.tenant_id = s.tenant_id),
    (select pc.at_api_key   from public.tenant_payment_configs pc where pc.tenant_id = s.tenant_id),
    (select pc.at_sender_id from public.tenant_payment_configs pc where pc.tenant_id = s.tenant_id);
end $$;

create or replace function radius.agent_finish_sms(p_job bigint, p_ok boolean, p_error text default null, p_final boolean default false)
returns void language sql security definer set search_path = public as $$
  update public.sms_outbox set
    status = (case when p_ok then 'done' when p_final or attempts >= 3 then 'failed' else 'pending' end)::queue_status,
    claimed_at = case when p_ok then claimed_at end,
    sent_at = case when p_ok then now() end,
    last_error = left(p_error, 500)
  where id = p_job;
$$;

create or replace function radius.agent_wireguard_peers()
returns table (public_key text, tunnel_ip text)
language sql stable security definer set search_path = public as $$
  select wg_public_key, host(tunnel_ip) from public.routers
  where wg_public_key is not null and tunnel_ip is not null;   -- both validated by check constraints
$$;

-- -----------------------------------------------------------------------------
-- 10. Table privileges (column-level) — app users
-- -----------------------------------------------------------------------------
-- tenants: no self-service changes to plan/trial/activation
revoke insert, update, delete, truncate, references, trigger on tenants from authenticated;
grant update (name, phone, email, support_phone, brand_color) on tenants to authenticated;

revoke all on tenant_payment_configs from authenticated, anon;
revoke all on platform_admins, rate_limits from authenticated, anon;

-- routers: secrets & network identity are server-managed
revoke all on routers from authenticated;
grant select (id, tenant_id, name, identity, site, tunnel_ip, wg_public_key, hotspot_interface, pppoe_interface,
              hotspot_network, pppoe_network, enable_hotspot, enable_pppoe, last_seen_at, created_at) on routers to authenticated;
grant insert (tenant_id, name, identity, site, hotspot_interface, pppoe_interface, hotspot_network, pppoe_network,
              enable_hotspot, enable_pppoe) on routers to authenticated;
grant update (name, site, hotspot_interface, pppoe_interface, hotspot_network, pppoe_network, enable_hotspot, enable_pppoe)
  on routers to authenticated;
grant delete on routers to authenticated;

-- customers: balance only moves through the wallet ledger; account no. is fixed once issued
revoke all on customers from authenticated;
grant select on customers to authenticated;
grant insert (tenant_id, account_no, full_name, phone, email, location, notes) on customers to authenticated;
grant update (full_name, phone, email, location, notes) on customers to authenticated;
grant delete on customers to authenticated;

-- service accounts: no password reads, no direct status/expiry changes
revoke all on service_accounts from authenticated;
grant select (id, tenant_id, customer_id, service, username, plan_id, status, expires_at, period_started_at,
              data_allowance_bytes, auto_renew, mac_address, static_ip, phone, created_at) on service_accounts to authenticated;
grant insert (tenant_id, customer_id, service, username, password, plan_id, auto_renew, mac_address, static_ip, phone)
  on service_accounts to authenticated;
grant update (auto_renew, mac_address, static_ip, phone) on service_accounts to authenticated;

-- money & queues: read-only for the app; writes go through RPCs
revoke all on payments, vouchers, wallet_transactions, coa_queue, audit_logs from authenticated;
grant select on vouchers, wallet_transactions, coa_queue, audit_logs to authenticated;
grant select (id, tenant_id, provider, status, amount, expected_amount, phone, reference, account_ref, payer_name, intent,
              checkout_id, customer_id, service_account_id, failure_reason, note, created_by, created_at, completed_at)
  on payments to authenticated;
drop policy if exists payments_manual_insert on payments;
drop policy if exists coa_insert on coa_queue;
drop policy if exists vouchers_write on vouchers;

revoke all on sms_outbox from authenticated;
grant select on sms_outbox to authenticated;
grant insert (tenant_id, phone, message) on sms_outbox to authenticated;

revoke all on tickets, ticket_messages from authenticated;
grant select on tickets, ticket_messages to authenticated;
grant insert (tenant_id, customer_id, subject, status, priority, channel, contact_phone, assigned_to) on tickets to authenticated;
grant update (subject, status, priority, assigned_to, updated_at) on tickets to authenticated;
grant insert (ticket_id, tenant_id, author_id, body, is_internal) on ticket_messages to authenticated;

-- every app policy applies to signed-in users only (so other roles never evaluate is_member)
do $$ declare p record; begin
  for p in select policyname, tablename from pg_policies
           where schemaname = 'public' and policyname not like '%radius%' and roles = '{public}'
  loop
    execute format('alter policy %I on public.%I to authenticated', p.policyname, p.tablename);
  end loop;
end $$;

-- -----------------------------------------------------------------------------
-- 11. RADIUS role: views + agent functions only
-- -----------------------------------------------------------------------------
drop policy if exists tenants_radius_read on tenants;
drop policy if exists service_accounts_radius_read on service_accounts;
drop policy if exists plans_radius_read on plans;
drop policy if exists tenant_payment_configs_radius_read on tenant_payment_configs;
drop policy if exists coa_queue_radius_rw on coa_queue;
drop policy if exists sms_outbox_radius_rw on sms_outbox;
drop policy if exists routers_radius_touch on routers;

revoke all on public.routers, public.tenants, public.service_accounts, public.plans, public.tenant_payment_configs,
              public.coa_queue, public.sms_outbox from spiritnet_radius;
grant select (tenant_id, tunnel_ip) on public.routers to spiritnet_radius;   -- simultaneous-use tenant lookup

revoke all on all tables in schema radius from spiritnet_radius, anon, authenticated;
grant select on radius.radcheck, radius.radreply, radius.radgroupcheck, radius.radgroupreply,
                radius.radusergroup, radius.nas to spiritnet_radius;
grant select, insert, update on radius.radacct, radius.radpostauth to spiritnet_radius;
grant usage, select on all sequences in schema radius to spiritnet_radius;

-- -----------------------------------------------------------------------------
-- 12. Function EXECUTE: deny by default, allow explicitly
-- -----------------------------------------------------------------------------
do $$ declare f record; begin
  for f in
    select p.oid::regprocedure as sig from pg_proc p
    where p.pronamespace in ('public'::regnamespace, 'radius'::regnamespace)
      and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    execute format('grant execute on function %s to service_role', f.sig);
  end loop;
end $$;
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
alter default privileges in schema radius revoke execute on functions from public;

-- signed-in staff (each function checks tenant membership/role itself)
grant execute on function
  public.is_member(uuid, member_role[]), public.is_platform_admin(), public.normalize_phone(text),
  public.create_tenant(text, text, text), public.set_payment_config(uuid, jsonb), public.payment_config_status(uuid),
  public.allocate_payment(uuid, uuid), public.record_manual_payment(uuid, numeric, payment_provider, text),
  public.generate_vouchers(uuid, int, text, int), public.void_vouchers(uuid, text),
  public.kick_account(uuid), public.set_account_status(uuid, text),
  public.reveal_account_password(uuid), public.reset_account_password(uuid),
  public.dashboard_stats(uuid), public.online_sessions(uuid), public.platform_invoice(uuid, date)
to authenticated;

-- RADIUS node agent
grant usage on schema radius to spiritnet_radius;
grant execute on function radius.agent_claim_coa(text, int), radius.agent_finish_coa(bigint, boolean, text),
  radius.agent_claim_sms(text, int), radius.agent_finish_sms(bigint, boolean, text, boolean),
  radius.agent_wireguard_peers() to spiritnet_radius;

-- -----------------------------------------------------------------------------
-- 13. Housekeeping jobs (only where pg_cron is installed)
-- -----------------------------------------------------------------------------
do $$ begin
  if exists (select 1 from pg_namespace where nspname = 'cron') then
    perform cron.schedule('spiritnet-prune-rate-limits', '17 * * * *',
      $q$delete from public.rate_limits where window_start < now() - interval '1 day'$q$);
  end if;
end $$;
