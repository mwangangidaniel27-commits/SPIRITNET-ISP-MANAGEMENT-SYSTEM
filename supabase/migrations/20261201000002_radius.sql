-- FreeRADIUS integration.
-- Design choice: radcheck / radreply are VIEWS computed from service_accounts + plans,
-- so there is no sync job and an expired account is rejected on its very next auth.
-- radacct / radpostauth are real tables written by FreeRADIUS.
-- Tenant isolation: each router authenticates over its WireGuard tunnel IP; every view exposes
-- the tunnel IP as `nasname` and FreeRADIUS filters on the packet source, so a username only
-- exists for the routers of the tenant that owns it.

create schema if not exists radius;

create table radius.radacct (
  radacctid           bigserial primary key,
  tenant_id           uuid references public.tenants(id) on delete cascade,
  acctsessionid       text not null,
  acctuniqueid        text not null unique,
  username            text,
  realm               text,
  nasipaddress        inet not null,
  nasportid           text,
  nasporttype         text,
  acctstarttime       timestamptz,
  acctupdatetime      timestamptz,
  acctstoptime        timestamptz,
  acctinterval        bigint,
  acctsessiontime     bigint,
  acctauthentic       text,
  connectinfo_start   text,
  connectinfo_stop    text,
  acctinputoctets     bigint,
  acctoutputoctets    bigint,
  calledstationid     text,
  callingstationid    text,
  acctterminatecause  text,
  servicetype         text,
  framedprotocol      text,
  framedipaddress     inet,
  framedipv6address   inet,
  framedipv6prefix    inet,
  framedinterfaceid   text,
  delegatedipv6prefix inet,
  class               text
);
create index radacct_active_idx on radius.radacct(username, nasipaddress) where acctstoptime is null;
create index radacct_tenant_start_idx on radius.radacct(tenant_id, acctstarttime desc);

create table radius.radpostauth (
  id               bigserial primary key,
  tenant_id        uuid references public.tenants(id) on delete cascade,
  username         text not null,
  pass             text,
  reply            text,
  calledstationid  text,
  callingstationid text,
  nasipaddress     inet,
  authdate         timestamptz not null default now(),
  class            text
);
create index on radius.radpostauth(tenant_id, authdate desc);

-- stamp tenant_id from the NAS address
create or replace function radius.stamp_tenant() returns trigger
language plpgsql security definer set search_path = public, radius as $$
begin
  if new.tenant_id is null and new.nasipaddress is not null then
    select tenant_id into new.tenant_id from public.routers where tunnel_ip = new.nasipaddress;
    update public.routers set last_seen_at = now() where tunnel_ip = new.nasipaddress;
  end if;
  return new;
end $$;
create trigger radacct_tenant before insert on radius.radacct for each row execute function radius.stamp_tenant();
create trigger radpostauth_tenant before insert on radius.radpostauth for each row execute function radius.stamp_tenant();

-- Accounts that may log in right now
create or replace view radius.valid_accounts as
select sa.id, sa.tenant_id, sa.username, sa.password, sa.static_ip, sa.expires_at,
       p.upload_kbps, p.download_kbps, p.data_cap_mb, p.devices, p.duration_minutes,
       host(r.tunnel_ip) as nasname
from public.service_accounts sa
join public.plans p   on p.id = sa.plan_id
join public.tenants t on t.id = sa.tenant_id and t.is_active
join public.routers r on r.tenant_id = sa.tenant_id and r.tunnel_ip is not null
where sa.status = 'active' and sa.expires_at > now();

create or replace view radius.radcheck as
  select 1 as id, username, 'Cleartext-Password'::text as attribute, ':='::text as op, password as value, nasname
  from radius.valid_accounts
  union all
  select 2, username, 'Simultaneous-Use', ':=', devices::text, nasname
  from radius.valid_accounts;

create or replace view radius.radreply as
  -- MikroTik rate-limit is rx/tx from the router's point of view = client upload/download
  select 1 as id, username, 'Mikrotik-Rate-Limit'::text as attribute, '='::text as op,
         upload_kbps || 'k/' || download_kbps || 'k' as value, nasname
  from radius.valid_accounts
  union all
  select 2, username, 'Session-Timeout', '=',
         greatest(60, extract(epoch from (expires_at - now()))::bigint)::text, nasname
  from radius.valid_accounts
  union all
  select 3, username, 'Framed-IP-Address', '=', host(static_ip), nasname
  from radius.valid_accounts where static_ip is not null
  union all
  -- remaining data for capped plans (usage counted since the current period started)
  select 4, va.username, 'Mikrotik-Total-Limit', '=',
         greatest(1, va.data_cap_mb::bigint * 1048576 - coalesce(u.used, 0))::text, va.nasname
  from radius.valid_accounts va
  left join lateral (
    select sum(coalesce(acctinputoctets,0) + coalesce(acctoutputoctets,0)) as used
    from radius.radacct a
    where a.username = va.username and a.tenant_id = va.tenant_id
      and a.acctstarttime >= va.expires_at - make_interval(mins => va.duration_minutes)
  ) u on true
  where va.data_cap_mb is not null;

-- Group tables are unused but FreeRADIUS' default queries expect them
create or replace view radius.radusergroup as
  select ''::text as username, ''::text as groupname, 0 as priority where false;
create or replace view radius.radgroupcheck as
  select 0 as id, ''::text as groupname, ''::text as attribute, ''::text as op, ''::text as value where false;
create or replace view radius.radgroupreply as
  select 0 as id, ''::text as groupname, ''::text as attribute, ''::text as op, ''::text as value where false;

-- Dynamic RADIUS clients (read_clients = yes)
create or replace view radius.nas as
  select row_number() over (order by r.created_at)::int as id,
         host(r.tunnel_ip) as nasname, r.identity as shortname, 'other'::text as type,
         null::int as ports, r.radius_secret as secret, null::text as server,
         null::text as community, r.name as description
  from public.routers r where r.tunnel_ip is not null;

-- Dedicated least-privilege role for FreeRADIUS + the agent.
-- After migrating:  alter role spiritnet_radius with login password '<strong password>';
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'spiritnet_radius') then
    create role spiritnet_radius nologin;
  end if;
end $$;
grant usage on schema radius to spiritnet_radius;
grant select on all tables in schema radius to spiritnet_radius;
grant insert, update on radius.radacct, radius.radpostauth to spiritnet_radius;
grant usage, select on all sequences in schema radius to spiritnet_radius;
grant select on public.routers, public.tenants, public.service_accounts, public.plans to spiritnet_radius;
grant select, update on public.coa_queue, public.sms_outbox to spiritnet_radius;
grant select on public.tenant_payment_configs to spiritnet_radius;  -- for SMS credentials
grant update (last_seen_at) on public.routers to spiritnet_radius;
