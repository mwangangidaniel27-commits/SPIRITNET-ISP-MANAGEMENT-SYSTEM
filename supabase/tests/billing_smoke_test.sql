-- Smoke test for the billing engine. Run against a scratch DB after migrations:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/billing_smoke_test.sql
begin;
insert into auth.users(id) values ('00000000-0000-0000-0000-0000000000a1');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true);
select set_config('request.jwt.claim.role', 'authenticated', true);

do $$
declare tid uuid; rid uuid; cid uuid; sid uuid; pid uuid; r jsonb; hs uuid; n int; v record;
begin
  tid := create_tenant('Demo Net', 'demo-net', '0712345678');
  assert (select count(*) from plans where tenant_id = tid) = 6, 'default plans';

  insert into routers(tenant_id, name, identity, tunnel_ip) values (tid, 'Main', 'snr-demo1', '10.255.0.2') returning id into rid;

  -- PPPoE customer
  insert into customers(tenant_id, account_no, full_name, phone) values (tid, 'DN001', 'Jane Wanjiru', '254712000111') returning id into cid;
  insert into service_accounts(tenant_id, customer_id, service, username, password, plan_id)
  values (tid, cid, 'pppoe', 'jane', 'pw1', (select id from plans where tenant_id = tid and name = 'Home 10Mbps')) returning id into sid;
  assert not exists (select 1 from radius.radcheck where username = 'jane'), 'expired account must not authenticate';

  -- partial Paybill payment: credited to wallet, not renewed
  r := ingest_external_payment(tid, 'mpesa_c2b', 'QWE1', 1500, '0712000111', 'dn001', 'JANE', '{}');
  assert (select balance from customers where id = cid) = 1500, 'partial credited';
  assert (select status from service_accounts where id = sid) = 'expired', 'not renewed on partial';

  -- duplicate callback ignored
  r := ingest_external_payment(tid, 'mpesa_c2b', 'QWE1', 1500, '0712000111', 'dn001', 'JANE', '{}');
  assert r ? 'duplicate', 'idempotent';

  -- top-up completes renewal
  r := ingest_external_payment(tid, 'mpesa_c2b', 'QWE2', 600, '0712000111', 'DN001', 'JANE', '{}');
  assert (r->>'renewed')::int = 1, 'renewed';
  assert (select balance from customers where id = cid) = 100, 'balance after renewal';
  assert exists (select 1 from radius.radcheck where username = 'jane' and nasname = '10.255.0.2' and attribute = 'Cleartext-Password'), 'radcheck row';
  assert (select value from radius.radreply where username = 'jane' and attribute = 'Mikrotik-Rate-Limit') = '5120k/10240k', 'rate limit';
  assert exists (select 1 from sms_outbox where phone = '254712000111'), 'renewal sms queued';

  -- unmatched till payment then manual allocation
  r := ingest_external_payment(tid, 'mpesa_c2b', 'QWE3', 300, '0799999999', '', 'STRANGER', '{}');
  select id into pid from payments where reference = 'QWE3';
  assert (select status from payments where id = pid) = 'unmatched', 'unmatched';
  r := allocate_payment(pid, cid);
  assert (select balance from customers where id = cid) = 400, 'allocated';

  -- hotspot STK purchase flow
  insert into payments(tenant_id, provider, amount, phone, intent)
  values (tid, 'mpesa_stk', 50, '254700000222', jsonb_build_object('kind','hotspot','plan_id',(select id from plans where tenant_id=tid and name='24 Hours'),'mac','AA:BB:CC:DD:EE:FF'))
  returning id into pid;
  r := complete_payment(pid, 'RCPT9', 50, '254700000222', null, '{}');
  assert r->>'username' = '254700000222', 'hotspot username';
  r := complete_payment(pid, 'RCPT9', 50, '254700000222', null, '{}');
  assert r ? 'duplicate', 'stk idempotent';
  select service_account_id into hs from payments where id = pid;
  assert (select expires_at from service_accounts where id = hs) between now() + interval '23 hours 59 minutes' and now() + interval '24 hours 1 minute', '24h';

  -- vouchers
  select count(*) into n from generate_vouchers((select id from plans where tenant_id=tid and name='1 Hour'), 5, 'TEST');
  assert n = 5, 'vouchers generated';
  select * into v from vouchers where tenant_id = tid limit 1;
  r := redeem_voucher(tid, lower(v.code), null);
  assert (r->>'ok')::boolean and r->>'username' = v.code, 'voucher redeemed';

  -- tenant isolation in RADIUS: another tenant's router cannot see jane
  insert into tenants(name, slug) values ('Other', 'other-isp');
  insert into routers(tenant_id, name, identity, tunnel_ip) select id, 'X', 'snr-other', '10.255.0.3' from tenants where slug='other-isp';
  assert not exists (select 1 from radius.radcheck where username = 'jane' and nasname = '10.255.0.3'), 'tenant isolation';

  -- expiry + CoA
  insert into radius.radacct(acctsessionid, acctuniqueid, username, nasipaddress, acctstarttime, acctupdatetime)
  values ('s1', 'u1', 'jane', '10.255.0.2', now(), now());
  update customers set balance = 0 where id = cid;
  update service_accounts set expires_at = now() - interval '1 second' where id = sid;
  n := expire_accounts();
  assert n >= 1, 'expired';
  assert exists (select 1 from coa_queue where username = 'jane' and router_id = rid and status = 'pending'), 'disconnect queued';
  assert (select tenant_id from radius.radacct where acctuniqueid = 'u1') = tid, 'radacct tenant stamped';

  r := dashboard_stats(tid);
  assert (r->>'revenue_30d')::numeric = 2450, 'revenue ' || (r->>'revenue_30d');
  r := platform_invoice(tid);
  assert (r->>'total_kes')::numeric = 1000, 'minimum fee';
  raise notice 'ALL BILLING TESTS PASSED: %', r;
end $$;
rollback;

-- RLS: a signed-in user only sees their own tenant's rows
begin;
insert into auth.users(id) values ('00000000-0000-0000-0000-0000000000b1'), ('00000000-0000-0000-0000-0000000000b2');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b1', true);
select create_tenant('ISP One', 'isp-one');
select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b2', true);
select create_tenant('ISP Two', 'isp-two');
set local role authenticated;
do $$ begin
  assert (select count(*) from tenants) = 1, 'sees only own tenant';
  assert (select count(*) from plans) = 6, 'sees only own plans';
  begin
    perform * from tenant_payment_configs;
    assert (select count(*) from tenant_payment_configs) = 0, 'secrets hidden';
  exception when insufficient_privilege then null; end;
  begin
    perform wg_private_key from routers;
    raise exception 'wg_private_key should not be readable';
  exception when insufficient_privilege then null; end;
  raise notice 'RLS TESTS PASSED';
end $$;
rollback;
