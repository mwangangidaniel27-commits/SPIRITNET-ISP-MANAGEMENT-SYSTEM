-- Allocate a WireGuard tunnel IP (10.255.0.0/16; .0.1 is the RADIUS server) for a router.
create or replace function public.assign_router_tunnel(p_router uuid)
returns inet language plpgsql security definer set search_path = public as $$
declare ip inet;
begin
  select tunnel_ip into ip from routers where id = p_router for update;
  if ip is not null then return ip; end if;
  select '10.255.0.0'::inet + n into ip
  from generate_series(2, 65534) n
  where ('10.255.0.0'::inet + n) not in (select tunnel_ip from routers where tunnel_ip is not null)
  order by n limit 1;
  update routers set tunnel_ip = ip where id = p_router;
  return ip;
end $$;
revoke execute on function public.assign_router_tunnel from public, anon, authenticated;
grant execute on function public.assign_router_tunnel to service_role;

-- Public tenant lookup for the captive portal (no secrets)
create or replace view public.portal_tenants as
  select id, name, slug, support_phone, brand_color from tenants where is_active;
revoke all on public.portal_tenants from anon, authenticated;

-- The RADIUS agent connects as spiritnet_radius (not service role); give it RLS read access.
do $$ declare t text; begin
  foreach t in array array['routers','tenants','service_accounts','plans','tenant_payment_configs'] loop
    execute format('create policy %1$s_radius_read on %1$s for select to spiritnet_radius using (true)', t);
  end loop;
  foreach t in array array['coa_queue','sms_outbox'] loop
    execute format('create policy %1$s_radius_rw on %1$s for all to spiritnet_radius using (true) with check (true)', t);
  end loop;
end $$;
create policy routers_radius_touch on routers for update to spiritnet_radius using (true) with check (true);
