-- Row Level Security: a signed-in user sees only rows of tenants they belong to.
-- Edge functions use the service role and bypass RLS.

create or replace function public.is_member(t uuid, roles member_role[] default null)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from tenant_members m
    where m.tenant_id = t and m.user_id = auth.uid()
      and (roles is null or m.role = any(roles))
  );
$$;

alter table tenants                enable row level security;
alter table tenant_members         enable row level security;
alter table tenant_payment_configs enable row level security;
alter table routers                enable row level security;
alter table plans                  enable row level security;
alter table customers              enable row level security;
alter table service_accounts       enable row level security;
alter table vouchers               enable row level security;
alter table payments               enable row level security;
alter table tickets                enable row level security;
alter table ticket_messages        enable row level security;
alter table audit_logs             enable row level security;
alter table coa_queue              enable row level security;
alter table sms_outbox             enable row level security;

-- tenants
create policy tenants_read   on tenants for select using (is_member(id));
create policy tenants_update on tenants for update using (is_member(id, '{owner,admin}'));

-- members: everyone in the tenant can see the team; owners manage it
create policy members_read  on tenant_members for select using (is_member(tenant_id));
create policy members_write on tenant_members for all
  using (is_member(tenant_id, '{owner}')) with check (is_member(tenant_id, '{owner}'));

-- payment configs: NO select policy (secrets). Writes go through set_payment_config() RPC.

-- generic tenant-scoped tables: read for all members, write for owner/admin
do $$
declare t text;
begin
  foreach t in array array['routers','plans','vouchers'] loop
    execute format('create policy %1$s_read on %1$s for select using (is_member(tenant_id))', t);
    execute format($p$create policy %1$s_write on %1$s for all
                     using (is_member(tenant_id, '{owner,admin}'))
                     with check (is_member(tenant_id, '{owner,admin}'))$p$, t);
  end loop;
  -- support staff can manage customers, accounts and tickets too
  foreach t in array array['customers','service_accounts','tickets','ticket_messages'] loop
    execute format('create policy %1$s_read on %1$s for select using (is_member(tenant_id))', t);
    execute format($p$create policy %1$s_write on %1$s for all
                     using (is_member(tenant_id, '{owner,admin,support}'))
                     with check (is_member(tenant_id, '{owner,admin,support}'))$p$, t);
  end loop;
end $$;

-- routers: hide WireGuard private key & secrets from non-admins via column privileges
-- (column privileges only bite when the table-level grant is removed first)
revoke select on routers from authenticated, anon;
grant select (id, tenant_id, name, identity, site, tunnel_ip, wg_public_key, radius_secret, install_token,
              hotspot_interface, pppoe_interface, hotspot_network, pppoe_network,
              enable_hotspot, enable_pppoe, last_seen_at, created_at)
  on routers to authenticated;

-- payments: readable by members; only manual/cash entries may be inserted from the app
create policy payments_read on payments for select using (is_member(tenant_id));
create policy payments_manual_insert on payments for insert
  with check (is_member(tenant_id, '{owner,admin,finance}') and provider in ('manual','cash'));

create policy audit_read on audit_logs for select using (is_member(tenant_id, '{owner,admin}'));
create policy coa_read   on coa_queue  for select using (is_member(tenant_id));
create policy coa_insert on coa_queue  for insert with check (is_member(tenant_id, '{owner,admin,support}'));
create policy sms_read   on sms_outbox for select using (is_member(tenant_id));
create policy sms_insert on sms_outbox for insert with check (is_member(tenant_id, '{owner,admin,support}'));

-- the anon role (captive portal) gets nothing directly; it goes through the portal-api edge function
revoke all on all tables in schema public from anon;
revoke all on all tables in schema radius from anon, authenticated;
