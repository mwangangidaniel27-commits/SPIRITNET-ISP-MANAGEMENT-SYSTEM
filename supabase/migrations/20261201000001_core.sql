-- SpiritNet ISP Billing — core multi-tenant schema
-- Every business row carries tenant_id; RLS (see 0003) restricts access to tenant members.

create extension if not exists pgcrypto;
create extension if not exists citext with schema extensions;

-- ---------------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------------
create type member_role       as enum ('owner', 'admin', 'finance', 'support');
create type service_type      as enum ('hotspot', 'pppoe');
create type account_status    as enum ('active', 'expired', 'suspended');
create type payment_provider  as enum ('mpesa_stk', 'mpesa_c2b', 'intasend', 'manual', 'cash');
create type payment_status    as enum ('pending', 'completed', 'failed', 'unmatched');
create type voucher_status    as enum ('unused', 'used', 'void');
create type ticket_status     as enum ('open', 'pending', 'resolved', 'closed');
create type ticket_priority   as enum ('low', 'normal', 'high', 'urgent');
create type queue_status      as enum ('pending', 'done', 'failed');

-- ---------------------------------------------------------------------------
-- Tenancy: each ISP that leases the platform is a tenant
-- ---------------------------------------------------------------------------
create table tenants (
  id            uuid primary key default gen_random_uuid(),
  name          text not null,
  slug          extensions.citext not null unique check (slug ~ '^[a-z0-9-]{3,32}$'),
  phone         text,
  email         extensions.citext,
  support_phone text,
  brand_color   text default '#0E7C66',
  -- platform subscription (what Spiritbulb charges the ISP)
  platform_plan text not null default 'starter' check (platform_plan in ('trial','starter','growth','pro')),
  trial_ends_at timestamptz default now() + interval '14 days',
  is_active     boolean not null default true,
  created_at    timestamptz not null default now()
);

create table tenant_members (
  tenant_id  uuid not null references tenants(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  role       member_role not null default 'support',
  created_at timestamptz not null default now(),
  primary key (tenant_id, user_id)
);
create index on tenant_members(user_id);

-- Payment gateway credentials. Never exposed to the client (no SELECT policy);
-- edge functions read them with the service role. Move secrets to Supabase Vault for production.
create table tenant_payment_configs (
  tenant_id        uuid primary key references tenants(id) on delete cascade,
  stk_provider     text not null default 'daraja' check (stk_provider in ('daraja','intasend')),
  -- Safaricom Daraja
  daraja_env       text not null default 'sandbox' check (daraja_env in ('sandbox','production')),
  shortcode_type   text not null default 'paybill' check (shortcode_type in ('paybill','till')),
  shortcode        text,          -- Paybill number, or Head Office / Store number for tills
  till_number      text,          -- Buy Goods till (PartyB for till STK)
  consumer_key     text,
  consumer_secret  text,
  passkey          text,
  -- IntaSend (cards, bank/PesaLink, M-Pesa fallback)
  intasend_env             text not null default 'sandbox' check (intasend_env in ('sandbox','live')),
  intasend_publishable_key text,
  intasend_secret_key      text,
  intasend_webhook_challenge text,
  -- SMS (Africa's Talking)
  at_username     text,
  at_api_key      text,
  at_sender_id    text,
  updated_at      timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Network
-- ---------------------------------------------------------------------------
create table routers (
  id              uuid primary key default gen_random_uuid(),
  tenant_id       uuid not null references tenants(id) on delete cascade,
  name            text not null,
  identity        text not null unique,                 -- /system identity, also NAS-Identifier
  site            text,
  tunnel_ip       inet unique,                          -- WireGuard address, used as RADIUS NAS address
  wg_private_key  text,                                 -- generated server-side, delivered once via install script
  wg_public_key   text,
 radius_secret   text not null default encode(extensions.gen_random_bytes(12), 'hex'),
 install_token   text not null unique default encode(extensions.gen_random_bytes(18), 'hex'),
  hotspot_interface text default 'bridge-hotspot',
  pppoe_interface   text default 'bridge-pppoe',
  hotspot_network   cidr default '10.10.0.0/22',
  pppoe_network     cidr default '10.20.0.0/22',
  enable_hotspot  boolean not null default true,
  enable_pppoe    boolean not null default true,
  last_seen_at    timestamptz,
  created_at      timestamptz not null default now()
);
create index on routers(tenant_id);

-- ---------------------------------------------------------------------------
-- Catalogue
-- ---------------------------------------------------------------------------
create table plans (
  id               uuid primary key default gen_random_uuid(),
  tenant_id        uuid not null references tenants(id) on delete cascade,
  name             text not null,
  service          service_type not null,
  price            numeric(12,2) not null check (price >= 0),
  duration_minutes integer not null check (duration_minutes > 0),
  upload_kbps      integer not null default 2048,
  download_kbps    integer not null default 5120,
  data_cap_mb      integer,                       -- null = unlimited
  devices          integer not null default 1,    -- Simultaneous-Use
  is_public        boolean not null default true, -- shown on captive portal
  is_active        boolean not null default true,
  sort_order       integer not null default 0,
  created_at       timestamptz not null default now()
);
create index on plans(tenant_id, service);

-- ---------------------------------------------------------------------------
-- Customers & service accounts
-- ---------------------------------------------------------------------------
create table customers (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references tenants(id) on delete cascade,
  account_no  text not null,           -- Paybill "Account Number"
  full_name   text not null,
  phone       text,                    -- normalised 2547XXXXXXXX
  email       extensions.citext,
  location    text,
  notes       text,
  balance     numeric(12,2) not null default 0,  -- wallet credit from over/partial payments
  created_at  timestamptz not null default now(),
  unique (tenant_id, account_no)
);
create index on customers(tenant_id, phone);

create table service_accounts (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references tenants(id) on delete cascade,
  customer_id uuid references customers(id) on delete set null,  -- null for anonymous hotspot buyers
  service     service_type not null,
  username    text not null,
  password    text not null,
  plan_id     uuid references plans(id),
  status      account_status not null default 'expired',
  expires_at  timestamptz,
  auto_renew  boolean not null default true,     -- PPPoE: renew from wallet balance when due
  mac_address macaddr,
  static_ip   inet,
  phone       text,
  created_at  timestamptz not null default now(),
  unique (tenant_id, username)
);
create index on service_accounts(tenant_id, status, expires_at);
create index on service_accounts(customer_id);

create table vouchers (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references tenants(id) on delete cascade,
  plan_id     uuid not null references plans(id),
  code        text not null,
  batch       text,
  status      voucher_status not null default 'unused',
  service_account_id uuid references service_accounts(id),
  used_at     timestamptz,
  created_at  timestamptz not null default now(),
  unique (tenant_id, code)
);

-- ---------------------------------------------------------------------------
-- Money
-- ---------------------------------------------------------------------------
create table payments (
  id            uuid primary key default gen_random_uuid(),
  tenant_id     uuid not null references tenants(id) on delete cascade,
  provider      payment_provider not null,
  status        payment_status not null default 'pending',
  amount        numeric(12,2) not null check (amount > 0),
  phone         text,
  reference     text,               -- M-Pesa receipt / IntaSend invoice id (unique per provider)
  account_ref   text,               -- BillRefNumber / customer account_no
  payer_name    text,
  -- what the money is for; resolved by apply_payment()
  intent        jsonb not null default '{}'::jsonb,  -- {kind:'hotspot', plan_id, mac} | {kind:'account', customer_id}
  checkout_id   text,               -- Daraja CheckoutRequestID / IntaSend invoice
  customer_id   uuid references customers(id),
  service_account_id uuid references service_accounts(id),
  failure_reason text,
  raw           jsonb,
  created_by    uuid references auth.users(id),
  created_at    timestamptz not null default now(),
  completed_at  timestamptz
);
create unique index payments_provider_reference_uq on payments(provider, reference) where reference is not null;
create index on payments(tenant_id, created_at desc);
create index on payments(checkout_id);

-- ---------------------------------------------------------------------------
-- Support
-- ---------------------------------------------------------------------------
create table tickets (
  id          uuid primary key default gen_random_uuid(),
  tenant_id   uuid not null references tenants(id) on delete cascade,
  customer_id uuid references customers(id) on delete set null,
  subject     text not null,
  status      ticket_status not null default 'open',
  priority    ticket_priority not null default 'normal',
  assigned_to uuid references auth.users(id),
  channel     text not null default 'admin' check (channel in ('admin','portal','sms','phone')),
  contact_phone text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index on tickets(tenant_id, status);

create table ticket_messages (
  id         uuid primary key default gen_random_uuid(),
  ticket_id  uuid not null references tickets(id) on delete cascade,
  tenant_id  uuid not null references tenants(id) on delete cascade,
  author_id  uuid references auth.users(id),
  body       text not null,
  is_internal boolean not null default false,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- Ops queues & logs
-- ---------------------------------------------------------------------------
create table audit_logs (
  id         bigserial primary key,
  tenant_id  uuid references tenants(id) on delete cascade,
  actor_id   uuid,
  action     text not null,
  entity     text not null,
  entity_id  text,
  data       jsonb,
  created_at timestamptz not null default now()
);
create index on audit_logs(tenant_id, created_at desc);

-- RADIUS Change-of-Authorization jobs, consumed by radius/agent
create table coa_queue (
  id         bigserial primary key,
  tenant_id  uuid not null references tenants(id) on delete cascade,
  router_id  uuid references routers(id) on delete cascade,
  username   text not null,
  action     text not null default 'disconnect' check (action in ('disconnect','coa')),
  attributes jsonb,
  status     queue_status not null default 'pending',
  attempts   integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  processed_at timestamptz
);
create index on coa_queue(status, created_at);

create table sms_outbox (
  id         bigserial primary key,
  tenant_id  uuid not null references tenants(id) on delete cascade,
  phone      text not null,
  message    text not null,
  status     queue_status not null default 'pending',
  attempts   integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  sent_at    timestamptz
);
create index on sms_outbox(status, created_at);
