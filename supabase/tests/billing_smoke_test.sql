-- SpiritNet billing + security test suite.
-- Run on a scratch database after supabase_stubs.sql and all migrations (except *_cron.sql):
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/billing_smoke_test.sql
-- Everything runs in one transaction and is rolled back.
\set ON_ERROR_STOP 1
begin;

-- ---------------------------------------------------------------- helpers
create schema tst;
grant usage on schema tst to authenticated, spiritnet_radius;
create table tst.ids (k text primary key, v uuid);
grant select, insert, update on tst.ids to authenticated, spiritnet_radius;
create function tst.id(p text) returns uuid language sql stable as $$ select v from tst.ids where k = p $$;
create function tst.put(p text, val uuid) returns uuid language sql as $$
  insert into tst.ids values (p, val) on conflict (k) do update set v = excluded.v returning v $$;
create function tst.login(uid uuid) returns void language plpgsql as $$ begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', uid::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
  execute 'set local role authenticated';
end $$;
create function tst.as_radius() returns void language plpgsql as $$ begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
  execute 'set local role spiritnet_radius';
end $$;
create function tst.as_service() returns void language plpgsql as $$ begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claim.role', 'service_role', true);
end $$;
-- true when the statement fails (optionally with a message matching pattern)
create function tst.fails(q text, pattern text default null) returns boolean language plpgsql as $$
begin
  execute q;
  return false;
exception when others then
  if pattern is not null and sqlerrm !~* pattern then
    raise notice 'unexpected error for [%]: %', q, sqlerrm;
    return false;
  end if;
  return true;
end $$;
grant execute on all functions in schema tst to authenticated, spiritnet_radius;
-- simulated STK purchase from the portal (what the edge function inserts)
create function tst.stk(t uuid, plan uuid, phone text, expected numeric) returns uuid language sql as $$
  insert into payments(tenant_id, provider, amount, expected_amount, phone, intent)
  values (t, 'mpesa_stk', expected, expected, phone, jsonb_build_object('kind','hotspot','plan_id',plan,'mac','AA:BB:CC:DD:EE:FF'))
  returning id $$;
create function tst.plan(t uuid, n text) returns uuid language sql as $$ select id from plans where tenant_id = t and name = n $$;
create function tst.ledger_ok(c uuid) returns boolean language sql as $$
  select coalesce((select sum(amount) from wallet_transactions where customer_id = c), 0) = (select balance from customers where id = c) $$;

-- ---------------------------------------------------------------- fixtures / onboarding limits
insert into auth.users(id, email_confirmed_at) values
  ('00000000-0000-0000-0000-0000000000a1', now()),   -- owner ISP A
  ('00000000-0000-0000-0000-0000000000a2', now()),   -- support ISP A
  ('00000000-0000-0000-0000-0000000000a3', now()),   -- finance ISP A
  ('00000000-0000-0000-0000-0000000000b1', now()),   -- owner ISP B
  ('00000000-0000-0000-0000-0000000000c0', null);    -- unconfirmed
select tst.put('a1', '00000000-0000-0000-0000-0000000000a1'), tst.put('a2', '00000000-0000-0000-0000-0000000000a2'),
       tst.put('a3', '00000000-0000-0000-0000-0000000000a3'), tst.put('b1', '00000000-0000-0000-0000-0000000000b1'),
       tst.put('c0', '00000000-0000-0000-0000-0000000000c0');

do $$ begin
  perform tst.login(tst.id('c0'));
  assert tst.fails($q$select create_tenant('Nope','nope-isp')$q$, 'confirm'), 'unconfirmed email cannot create ISP';
  perform tst.login(tst.id('a1'));
  perform tst.put('tA', create_tenant('ISP A', 'isp-a', '0711000000'));
  assert tst.fails($q$select create_tenant('ISP A2','isp-a2')$q$, 'already own'), 'one trial ISP per owner';
  perform tst.login(tst.id('b1'));
  perform tst.put('tB', create_tenant('ISP B', 'isp-b'));
  perform tst.as_service();
  insert into tenant_members values (tst.id('tA'), tst.id('a2'), 'support'), (tst.id('tA'), tst.id('a3'), 'finance');
  insert into routers(tenant_id, name, identity, tunnel_ip) values (tst.id('tA'), 'Main', 'snr-a-1', '10.255.0.2');
  insert into routers(tenant_id, name, identity, tunnel_ip) values (tst.id('tB'), 'B1', 'snr-b-1', '10.255.0.3');
end $$;
select tst.put('rA', (select id from routers where identity = 'snr-a-1'));
select tst.put('rB', (select id from routers where identity = 'snr-b-1'));

-- ---------------------------------------------------------------- B/C: wallet, partial, top-up, overpay, duplicates
do $$
declare tA uuid := tst.id('tA'); cid uuid; sid uuid; r jsonb; tom uuid; tsid uuid;
begin
  perform tst.as_service();
  insert into customers(tenant_id, account_no, full_name, phone) values (tA, 'DN001', 'Jane Wanjiru', '254712000111') returning id into cid;
  insert into service_accounts(tenant_id, customer_id, service, username, password, plan_id)
  values (tA, cid, 'pppoe', 'jane', 'pw1secret', tst.plan(tA, 'Home 10Mbps')) returning id into sid;
  perform tst.put('jane_c', cid), tst.put('jane_sa', sid);
  assert not exists (select 1 from radius.radcheck where username = 'jane'), 'unpaid account must not authenticate';

  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000001', 1500, '0712000111', 'dn001', 'JANE', '{}');
  assert (select balance from customers where id = cid) = 1500, 'partial credited to wallet';
  assert (select status from service_accounts where id = sid) = 'expired', 'partial payment does not renew';
  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000001', 1500, '0712000111', 'dn001', 'JANE', '{}');
  assert r ? 'duplicate' and (select balance from customers where id = cid) = 1500, 'duplicate C2B ignored';
  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000002', 600, '0712000111', 'DN001', 'JANE', '{}');
  assert (r->>'renewed')::int = 1, 'top-up renews';
  assert (select balance from customers where id = cid) = 100, 'balance after renewal';
  assert tst.ledger_ok(cid), 'ledger equals balance (jane)';
  assert (select count(*) from wallet_transactions where customer_id = cid) = 3, 'ledger: 2 credits + 1 renewal';
  assert exists (select 1 from radius.radcheck where username = 'jane' and nasname = '10.255.0.2'), 'radcheck row';
  assert (select value from radius.radreply where username = 'jane' and attribute = 'Mikrotik-Rate-Limit') = '5120k/10240k', 'rate limit';

  -- overpayment: excess stays in wallet
  insert into customers(tenant_id, account_no, full_name, phone) values (tA, 'DN002', 'Tom Otieno', '254712000222') returning id into tom;
  insert into service_accounts(tenant_id, customer_id, service, username, password, plan_id)
  values (tA, tom, 'pppoe', 'tom', 'tompass1', tst.plan(tA, 'Home 10Mbps')) returning id into tsid;
  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000003', 2500, '0712000222', 'DN002', 'TOM', '{}');
  assert (r->>'renewed')::int = 1 and (select balance from customers where id = tom) = 500, 'overpayment kept as credit';
  assert tst.ledger_ok(tom), 'ledger equals balance (tom)';
  perform tst.put('tom_c', tom), tst.put('tom_sa', tsid);
  raise notice 'PASS wallet / partial / overpay / duplicate C2B';
end $$;

-- ---------------------------------------------------------------- D/E/F/G/X: amounts, references, duplicates
do $$
declare tA uuid := tst.id('tA'); p uuid; p2 uuid; r jsonb;
begin
  perform tst.as_service();
  -- underpaid STK: never grants access
  p := tst.stk(tA, tst.plan(tA, '24 Hours'), '254700000301', 50);
  r := complete_payment(p, 'RCPT000001', 30, '254700000301', null, '{}');
  assert (select status from payments where id = p) = 'unmatched', 'underpaid -> unmatched';
  assert (select expected_amount from payments where id = p) = 50 and (select amount from payments where id = p) = 30, 'expected amount preserved, received recorded';
  assert not exists (select 1 from service_accounts where username = '254700000301'), 'no account for underpayment';

  -- overpaid STK: access granted, overpayment noted
  p := tst.stk(tA, tst.plan(tA, '24 Hours'), '254700000302', 50);
  r := complete_payment(p, 'RCPT000002', 60, '254700000302', null, '{}');
  assert r->>'username' = '254700000302' and (r->>'password') ~ '^[0-9]{6}$', 'hotspot creds issued';
  assert (select note from payments where id = p) like 'overpaid by 10%', 'overpayment noted';
  assert (select expires_at from service_accounts where username = '254700000302')
         between now() + interval '23 hours 59 minutes' and now() + interval '24 hours 1 minute', '24h granted';
  r := complete_payment(p, 'RCPT000002', 60, '254700000302', null, '{}');
  assert r ? 'duplicate', 'repeat callback is idempotent';

  -- invalid / missing data is rejected
  p := tst.stk(tA, tst.plan(tA, '1 Hour'), '254700000303', 10);
  assert tst.fails(format($q$select complete_payment(%L, 'bad ref!', 10)$q$, p), 'reference'), 'bad receipt rejected';
  assert tst.fails(format($q$select complete_payment(%L, 'RCPT000003', null)$q$, p), 'amount'), 'missing amount rejected';
  assert tst.fails(format($q$select complete_payment(%L, null, 10)$q$, p), 'reference'), 'missing receipt rejected';
  assert tst.fails($q$select ingest_external_payment(tst.id('tA'), 'mpesa_c2b', 'x', 10, null, '', null, '{}')$q$, 'reference'), 'bad C2B TransID rejected';
  assert tst.fails($q$select ingest_external_payment(tst.id('tA'), 'mpesa_c2b', 'QWE1000099', -5, null, '', null, '{}')$q$, 'amount'), 'negative amount rejected';
  assert tst.fails($q$select ingest_external_payment(tst.id('tA'), 'cash', 'QWE1000098', 5, null, '', null, '{}')$q$, 'provider'), 'webhooks cannot create cash';

  -- receipt replayed against a different payment
  p2 := tst.stk(tA, tst.plan(tA, '1 Hour'), '254700000304', 10);
  r := complete_payment(p2, 'RCPT000002', 10, '254700000304', null, '{}');
  assert (select status from payments where id = p2) = 'failed', 'reused receipt fails the second payment';
  assert not exists (select 1 from service_accounts where username = '254700000304'), 'no access from replayed receipt';

  -- provisional (STK query) reference upgraded to real receipt, applied once
  p := tst.stk(tA, tst.plan(tA, '1 Hour'), '254700000305', 10);
  r := complete_payment(p, 'ws_CO_0112202612000001', 10, null, null, '{}');
  r := complete_payment(p, 'RCPT000005', 10, '254700000305', null, '{}');
  assert (select reference from payments where id = p) = 'RCPT000005', 'receipt replaces provisional reference';
  assert (select count(*) from service_accounts where username = '254700000305') = 1
     and (select expires_at from service_accounts where username = '254700000305') < now() + interval '61 minutes', 'applied once';
  raise notice 'PASS amounts / references / replay';
end $$;

-- ---------------------------------------------------------------- H/I/J/K: plan validation, suspension, PPPoE-only renewal
do $$
declare tA uuid := tst.id('tA'); tB uuid := tst.id('tB'); p uuid; r jsonb; mary uuid; hs uuid; st account_status;
begin
  perform tst.as_service();
  -- hotspot intent pointing at a PPPoE plan / another ISP's plan / inactive plan
  p := tst.stk(tA, tst.plan(tA, 'Home 10Mbps'), '254700000401', 2000);
  r := complete_payment(p, 'RCPT000401', 2000, null, null, '{}');
  assert (select status from payments where id = p) = 'unmatched', 'pppoe plan rejected for hotspot purchase';
  p := tst.stk(tA, tst.plan(tB, '24 Hours'), '254700000402', 50);
  r := complete_payment(p, 'RCPT000402', 50, null, null, '{}');
  assert (select status from payments where id = p) = 'unmatched', 'other tenant plan rejected';
  update plans set is_active = false where id = tst.plan(tA, '7 Days');
  p := tst.stk(tA, tst.plan(tA, '7 Days'), '254700000403', 250);
  r := complete_payment(p, 'RCPT000403', 250, null, null, '{}');
  assert (select status from payments where id = p) = 'unmatched', 'inactive plan rejected';
  assert tst.fails(format($q$insert into service_accounts(tenant_id, service, username, password, plan_id) values (%L,'hotspot','xtenant1','pass1234',%L)$q$,
                   tA, tst.plan(tB, '1 Hour')), 'foreign key'), 'cannot attach another ISP''s plan';
  assert tst.fails(format($q$select extend_account(%L, %L)$q$, tst.id('jane_sa'), tst.plan(tA, '1 Hour')), 'plan does not belong'), 'service mismatch rejected';

  -- suspension (staff RPC) blocks renewals; payment still credited
  perform tst.login(tst.id('a2'));
  st := set_account_status(tst.id('jane_sa'), 'suspend');
  perform tst.as_service();
  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000004', 2000, '0712000111', 'DN001', 'JANE', '{}');
  assert (r->>'renewed')::int = 0, 'suspended account not renewed';
  assert (select status from service_accounts where id = tst.id('jane_sa')) = 'suspended', 'still suspended';
  assert (select balance from customers where id = tst.id('jane_c')) = 2100, 'money held in wallet';
  assert tst.fails(format($q$select extend_account(%L, %L)$q$, tst.id('jane_sa'), tst.plan(tA, 'Home 10Mbps')), 'suspended'), 'extend refuses suspended';
  update service_accounts set status = 'suspended' where username = '254700000302';
  p := tst.stk(tA, tst.plan(tA, '1 Hour'), '254700000302', 10);
  r := complete_payment(p, 'RCPT000404', 10, null, null, '{}');
  assert (select status from payments where id = p) = 'unmatched', 'suspended hotspot purchase not applied';
  perform tst.login(tst.id('a2'));
  st := set_account_status(tst.id('jane_sa'), 'resume');
  assert st = 'active', 'resume keeps remaining paid time';
  perform tst.as_service();

  -- wallet renewals never touch hotspot accounts
  insert into customers(tenant_id, account_no, full_name, phone, balance) values (tA, 'DN003', 'Mary', '254712000333', 0) returning id into mary;
  perform wallet_post(mary, 5000, 'adjustment');
  insert into service_accounts(tenant_id, customer_id, service, username, password, plan_id)
  values (tA, mary, 'hotspot', 'maryhs', 'marypass', tst.plan(tA, '24 Hours')) returning id into hs;
  assert renew_from_balance(mary) = 0 and (select status from service_accounts where id = hs) = 'expired', 'hotspot not auto-renewed';
  -- inactive PPPoE plan blocks renewal
  update plans set is_active = false where id = tst.plan(tA, 'Home 20Mbps');
  insert into service_accounts(tenant_id, customer_id, service, username, password, plan_id)
  values (tA, mary, 'pppoe', 'marypp', 'marypass', tst.plan(tA, 'Home 20Mbps'));
  assert renew_from_balance(mary) = 0 and (select balance from customers where id = mary) = 5000, 'inactive plan not renewed';
  assert tst.ledger_ok(mary), 'ledger ok (mary)';
  update plans set is_active = true where tenant_id = tA;
  raise notice 'PASS plan validation / suspension / pppoe-only renewal';
end $$;

-- ---------------------------------------------------------------- L/M: session timeout, data cap periods
do $$
declare tA uuid := tst.id('tA'); capped uuid; p uuid; r jsonb; st bigint; lim bigint; gw bigint;
begin
  perform tst.as_service();
  update service_accounts set expires_at = now() + interval '30 seconds' where username = 'tom';
  st := (select value::bigint from radius.radreply where username = 'tom' and attribute = 'Session-Timeout');
  assert st between 29 and 30, 'Session-Timeout is exact, got ' || st;
  update service_accounts set expires_at = now() + interval '30 days' where username = 'tom';

  insert into plans(tenant_id, name, service, price, duration_minutes, data_cap_mb) values (tA, 'Data 5GB', 'hotspot', 100, 1440, 5000) returning id into capped;
  -- usage from an older period must not count
  insert into radius.radacct(acctsessionid, acctuniqueid, username, nasipaddress, acctstarttime, acctupdatetime, acctinputoctets, acctoutputoctets)
  values ('old', 'old-1', '254700000501', '10.255.0.2', now() - interval '2 days', now() - interval '2 days', 999999999, 999999999);
  p := tst.stk(tA, capped, '254700000501', 100);
  r := complete_payment(p, 'RCPT000501', 100, null, null, '{}');
  lim := (select value::bigint from radius.radreply where username = '254700000501' and attribute = 'Mikrotik-Total-Limit');
  gw  := (select value::bigint from radius.radreply where username = '254700000501' and attribute = 'Mikrotik-Total-Limit-Gigawords');
  assert gw * 4294967296 + lim = 5000::bigint * 1048576, 'full 5 GB allowance (old usage ignored), got ' || gw || '/' || lim;
  assert gw = 1, '>4GB uses gigawords';
  insert into radius.radacct(acctsessionid, acctuniqueid, username, nasipaddress, acctstarttime, acctupdatetime, acctinputoctets, acctoutputoctets)
  values ('new', 'new-1', '254700000501', '10.255.0.2', now(), now(), 1000, 1048576);
  lim := (select value::bigint from radius.radreply where username = '254700000501' and attribute = 'Mikrotik-Total-Limit');
  gw  := (select value::bigint from radius.radreply where username = '254700000501' and attribute = 'Mikrotik-Total-Limit-Gigawords');
  assert gw * 4294967296 + lim = 5000::bigint * 1048576 - 1049576, 'current-period usage deducted';
  -- stacked purchase adds time and data
  p := tst.stk(tA, capped, '254700000501', 100);
  r := complete_payment(p, 'RCPT000502', 100, null, null, '{}');
  assert (select data_allowance_bytes from service_accounts where username = '254700000501') = 2 * 5000::bigint * 1048576, 'allowance stacks';
  assert (select expires_at from service_accounts where username = '254700000501') > now() + interval '47 hours', 'time stacks';
  raise notice 'PASS session timeout / data cap';
end $$;

-- ---------------------------------------------------------------- N/O/R: cross-tenant access, credentials, audit redaction
do $$
declare tA uuid := tst.id('tA'); unm uuid; pw text; pw2 text; foreign_cust uuid;
begin
  perform tst.as_service();
  perform ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000005', 700, '0799999999', 'NOSUCH', 'STRANGER', '{}');
  unm := (select id from payments where reference = 'QWE1000005');
  assert (select status from payments where id = unm) = 'unmatched', 'unknown payer -> unmatched';
  insert into customers(tenant_id, account_no, full_name) values (tst.id('tB'), 'B001', 'B customer') returning id into foreign_cust;

  -- ISP B cannot see or touch ISP A
  perform tst.login(tst.id('b1'));
  assert (select count(*) from tenants) = 1, 'B sees only own tenant';
  assert (select count(*) from customers where tenant_id = tA) = 0, 'B sees no A customers';
  assert (select count(*) from payments where tenant_id = tA) = 0, 'B sees no A payments';
  assert tst.fails(format($q$select allocate_payment(%L, %L)$q$, unm, foreign_cust), 'forbidden'), 'B cannot allocate A payment';
  assert tst.fails(format($q$select reveal_account_password(%L)$q$, tst.id('jane_sa')), 'forbidden'), 'B cannot reveal A password';

  perform tst.login(tst.id('a1'));
  assert tst.fails(format($q$select allocate_payment(%L, %L)$q$, unm, foreign_cust), 'does not belong'), 'cannot allocate to another ISP customer';
  -- direct writes that would mint money or access are blocked
  assert tst.fails($q$update customers set balance = 99999$q$, 'permission'), 'balance not writable';
  assert tst.fails($q$update service_accounts set expires_at = now() + interval '1 year'$q$, 'permission'), 'expiry not writable';
  assert tst.fails($q$update service_accounts set status = 'active'$q$, 'permission'), 'status not writable';
  assert tst.fails($q$insert into payments(tenant_id, provider, status, amount) values (tst.id('tA'), 'cash', 'completed', 100)$q$, 'permission'), 'payments not insertable';
  assert tst.fails($q$update vouchers set status = 'unused'$q$, 'permission'), 'vouchers not writable';
  assert tst.fails($q$insert into coa_queue(tenant_id, username) values (tst.id('tA'), 'x')$q$, 'permission'), 'coa not insertable';
  assert tst.fails($q$update tenants set platform_plan = 'pro', is_active = true$q$, 'permission'), 'platform plan not writable';
  assert tst.fails($q$select * from tenant_payment_configs$q$, 'permission'), 'gateway secrets unreadable';
  assert tst.fails($q$select radius_secret from routers$q$, 'permission'), 'radius secret unreadable';
  assert tst.fails($q$select install_token from routers$q$, 'permission'), 'install token unreadable';
  assert tst.fails($q$select wg_private_key from routers$q$, 'permission'), 'wg key unreadable';
  assert tst.fails($q$update routers set tunnel_ip = '10.255.9.9'$q$, 'permission'), 'tunnel ip not writable';
  assert tst.fails($q$select password from service_accounts$q$, 'permission'), 'subscriber passwords unreadable';
  assert tst.fails($q$select * from radius.radcheck$q$, 'permission'), 'radius views unreadable';
  assert tst.fails($q$select raw from payments$q$, 'permission'), 'raw callback payloads unreadable';
  -- internal / webhook functions are not callable by staff
  assert tst.fails($q$select log_audit(tst.id('tA'), 'x', 'y', 'z', '{}')$q$, 'permission'), 'log_audit locked';
  assert tst.fails($q$select complete_payment(gen_random_uuid(), 'RCPT999999', 1)$q$, 'permission'), 'complete_payment locked';
  assert tst.fails($q$select apply_payment(gen_random_uuid())$q$, 'permission'), 'apply_payment locked';
  assert tst.fails($q$select ingest_external_payment(tst.id('tA'), 'mpesa_c2b', 'QWE1000077', 10, null, '', null, '{}')$q$, 'permission'), 'ingest locked';
  assert tst.fails($q$select redeem_voucher(tst.id('tA'), 'ABCDEFGH')$q$, 'permission'), 'redeem locked';
  assert tst.fails($q$select wallet_post(tst.id('jane_c'), 1000, 'adjustment')$q$, 'permission'), 'wallet_post locked';
  assert tst.fails($q$select expire_accounts()$q$, 'permission'), 'expire locked';
  assert tst.fails($q$select hit_rate_limit('x', 1, 60)$q$, 'permission'), 'rate limiter locked';

  -- credentials: support cannot reveal, owner can (audited, value not logged); support can reset
  perform tst.login(tst.id('a2'));
  assert tst.fails(format($q$select reveal_account_password(%L)$q$, tst.id('jane_sa')), 'forbidden'), 'support cannot reveal';
  pw2 := reset_account_password(tst.id('jane_sa'));
  assert pw2 <> 'pw1secret' and length(pw2) = 8, 'support can reset password';
  perform tst.login(tst.id('a1'));
  pw := reveal_account_password(tst.id('jane_sa'));
  assert pw = pw2, 'owner can reveal';
  assert exists (select 1 from audit_logs where action = 'reveal_password' and not (data ? 'password')), 'reveal audited without value';
  -- finance can allocate within own ISP
  perform tst.login(tst.id('a3'));
  perform allocate_payment(unm, tst.id('tom_c'));
  assert (select status from payments where id = unm) = 'completed', 'finance allocated payment';

  -- audit redaction (gateway config + router secrets)
  perform tst.login(tst.id('a1'));
  perform set_payment_config(tA, '{"consumer_key":"CKEY111","consumer_secret":"SECRET123","passkey":"PASS789","intasend_secret_key":"ISK000","intasend_webhook_challenge":"CHAL456","at_api_key":"ATK222","shortcode":"174379"}');
  insert into routers(tenant_id, name, identity) values (tA, 'Audit test', 'snr-a-audit');
  perform tst.as_service();
  assert not exists (select 1 from audit_logs where data::text ~ '(CKEY111|SECRET123|PASS789|ISK000|CHAL456|ATK222)'), 'no secret values in audit log';
  assert not exists (select 1 from audit_logs where entity = 'routers' and (data ?| array['radius_secret','install_token','wg_private_key'])), 'router secrets redacted';
  assert not exists (select 1 from audit_logs where entity = 'service_accounts' and data ? 'password'), 'passwords redacted';
  raise notice 'PASS cross-tenant / privileges / credentials / audit redaction';
end $$;

-- ---------------------------------------------------------------- P/Q: ambiguous matching, vouchers
do $$
declare tA uuid := tst.id('tA'); r jsonb; n int; vcode text;
begin
  perform tst.as_service();
  insert into customers(tenant_id, account_no, full_name, phone) values (tA, 'DN010', 'Ann', '254733000333'), (tA, 'DN011', 'Ben', '254733000333');
  r := ingest_external_payment(tA, 'mpesa_c2b', 'QWE1000006', 500, '0733000333', '', 'ANN', '{}');
  assert (select failure_reason from payments where reference = 'QWE1000006') like 'ambiguous%', 'shared phone -> unmatched';
  assert tst.fails($q$insert into customers(tenant_id, account_no, full_name) values (tst.id('tA'), 'dn001', 'Dup')$q$, 'unique|duplicate'), 'account no. unique case-insensitively';

  perform tst.login(tst.id('a1'));
  select count(*) into n from generate_vouchers(tst.plan(tA, '1 Hour'), 50, 'TEST');
  assert n = 50, 'generated 50';
  assert (select count(distinct v.code) from vouchers v where v.batch = 'TEST') = 50, 'codes unique';
  assert not exists (select 1 from vouchers v where v.batch = 'TEST' and (v.code !~ '^[A-Z0-9]{10}$' or v.code !~ '[A-Z]')), 'format/length';
  assert tst.fails(format($q$select generate_vouchers(%L, 5)$q$, tst.plan(tA, 'Home 10Mbps')), 'hotspot'), 'no PPPoE vouchers';
  assert tst.fails(format($q$select generate_vouchers(%L, 5, null, 4)$q$, tst.plan(tA, '1 Hour')), 'length'), 'min length enforced';
  assert tst.fails(format($q$select generate_vouchers(%L, 5000)$q$, tst.plan(tA, '1 Hour')), 'qty'), 'max qty enforced';
  assert (select prosrc from pg_proc where proname = 'random_code') ~ 'gen_random_bytes'
     and (select prosrc from pg_proc where proname = 'random_code') !~ 'random\(\)', 'CSPRNG codes';

  perform tst.as_service();
  vcode := (select v.code from vouchers v where v.batch = 'TEST' limit 1);
  r := redeem_voucher(tA, 'bad!', null);
  assert not (r->>'ok')::boolean, 'malformed voucher rejected';
  r := redeem_voucher(tA, lower(substr(vcode,1,5)) || ' ' || lower(substr(vcode,6)), 'AA:BB:CC:00:11:22');
  assert (r->>'ok')::boolean and r->>'username' = vcode, 'voucher redeemed (case/space tolerant)';
  r := redeem_voucher(tA, vcode, null);
  assert (r->>'ok')::boolean, 're-login while valid';
  r := redeem_voucher(tst.id('tB'), vcode, null);
  assert not (r->>'ok')::boolean, 'voucher not valid at another ISP';
  perform tst.login(tst.id('a1'));
  assert void_vouchers(tA, 'TEST') = 49, 'void remaining';
  raise notice 'PASS ambiguous matching / vouchers';
end $$;

-- ---------------------------------------------------------------- S/T/U: dedupe, rate limit, agent leasing, radius role
do $$
declare tA uuid := tst.id('tA'); n int; jid bigint;
begin
  perform tst.as_service();
  insert into radius.radacct(acctsessionid, acctuniqueid, username, nasipaddress, acctstarttime, acctupdatetime)
  values ('s1', 'u1', 'tom', '10.255.0.2', now(), now());
  assert (select tenant_id from radius.radacct where acctuniqueid = 'u1') = tA, 'radacct tenant stamped from NAS IP';
  update service_accounts set expires_at = now() - interval '1 second' where username = 'tom';
  update customers set balance = 0 where id = tst.id('tom_c');   -- superuser fixture tweak (bypasses ledger on purpose)
  delete from wallet_transactions where customer_id = tst.id('tom_c');
  perform expire_accounts();
  perform disconnect_user(tA, 'tom');
  perform disconnect_user(tA, 'tom');
  assert (select count(*) from coa_queue where username = 'tom' and status = 'pending') = 1, 'one pending disconnect per user/router';
  perform queue_sms(tA, '0712000222', 'hello', 'k1');
  perform queue_sms(tA, '0712000222', 'hello', 'k1');
  perform queue_sms(tA, 'not-a-phone', 'hello', 'k2');
  assert (select count(*) from sms_outbox where dedupe_key in ('k1','k2')) = 1, 'sms deduped and junk numbers dropped';

  assert hit_rate_limit('t:1', 3, 60) and hit_rate_limit('t:1', 3, 60) and hit_rate_limit('t:1', 3, 60), 'within limit';
  assert not hit_rate_limit('t:1', 3, 60), '4th call limited';

  -- agent: leased claims, no double processing, least privilege
  perform tst.as_radius();
  select job_id into jid from radius.agent_claim_coa('agent-1') where username = 'tom';
  assert jid is not null, 'agent claims job';
  select count(*) into n from radius.agent_claim_coa('agent-2');
  assert n = 0, 'second agent cannot claim leased job';
  perform radius.agent_finish_coa(jid, false, 'timeout');
  select count(*) into n from radius.agent_claim_coa('agent-2');
  assert n = 1, 'failed job re-queued';
  select count(*) into n from radius.agent_claim_sms('agent-1');
  assert n >= 1, 'agent claims sms';
  select count(*) into n from radius.agent_claim_sms('agent-2');
  assert n = 0, 'sms leased';
  assert exists (select 1 from radius.radcheck), 'radius role reads radcheck';
  assert (select count(*) from radius.agent_wireguard_peers()) = 0, 'no peers without keys';
  assert tst.fails($q$select password from public.service_accounts$q$, 'permission'), 'radius role: no passwords table';
  assert tst.fails($q$select consumer_secret from public.tenant_payment_configs$q$, 'permission'), 'radius role: no gateway secrets';
  assert tst.fails($q$select radius_secret from public.routers$q$, 'permission'), 'radius role: router secrets only via nas view/functions';
  assert tst.fails($q$update public.coa_queue set status = 'done'$q$, 'permission'), 'radius role: queue only via functions';
  assert tst.fails($q$select complete_payment(gen_random_uuid(), 'RCPT999999', 1)$q$, 'permission'), 'radius role: no billing functions';
  raise notice 'PASS dedupe / rate limit / agent leasing / radius role';
end $$;

-- ---------------------------------------------------------------- V: router input validation
do $$
declare tA uuid := tst.id('tA');
begin
  perform tst.login(tst.id('a1'));
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity,hotspot_interface) values (%L,'x','snr-x-1','eth"1')$q$, tA), 'check'), 'interface quoting rejected';
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity) values (%L,E'x\n/system reset','snr-x-2')$q$, tA), 'check'), 'newline in name rejected';
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity) values (%L,'x $[/system reset]','snr-x-3')$q$, tA), 'check'), 'RouterOS substitution rejected';
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity,hotspot_network,pppoe_network) values (%L,'x','snr-x-4','10.10.0.0/22','10.10.0.0/23')$q$, tA), 'check'), 'overlapping networks rejected';
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity,hotspot_network) values (%L,'x','snr-x-5','8.8.8.0/24')$q$, tA), 'check'), 'public network rejected';
  assert tst.fails(format($q$insert into routers(tenant_id,name,identity,hotspot_network) values (%L,'x','snr-x-6','10.255.1.0/24')$q$, tA), 'check'), 'tunnel range reserved';
  perform tst.as_service();
  assert tst.fails($q$update routers set tunnel_ip = '8.8.8.8' where identity = 'snr-a-1'$q$, 'check'), 'tunnel ip outside pool rejected';
  assert tst.fails($q$update routers set tunnel_ip = '10.255.0.1' where identity = 'snr-a-1'$q$, 'check'), 'server address reserved';
  assert tst.fails($q$update routers set wg_public_key = 'not-a-key' where identity = 'snr-a-1'$q$, 'check'), 'bad wg key rejected';
  update routers set wg_public_key = 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=' where identity = 'snr-a-1';
  assert (select count(*) from radius.agent_wireguard_peers()) = 1, 'valid key accepted';
  assert tst.fails($q$update tenants set brand_color = 'red;}</style><script>' where slug = 'isp-a'$q$, 'check'), 'brand colour validated';
  raise notice 'PASS router / tenant input validation';
end $$;

-- ---------------------------------------------------------------- package delete / archive
do $$
declare tA uuid := tst.id('tA'); unused uuid; used uuid; hot uuid; r jsonb; code text;
begin
  perform tst.as_service();
  insert into plans(tenant_id, name, service, price, duration_minutes) values (tA, 'Unused', 'pppoe', 10, 60) returning id into unused;
  insert into plans(tenant_id, name, service, price, duration_minutes) values (tA, 'Old Home', 'pppoe', 10, 60) returning id into used;
  insert into plans(tenant_id, name, service, price, duration_minutes) values (tA, 'Old Hour', 'hotspot', 10, 60) returning id into hot;
  insert into service_accounts(tenant_id, service, username, password, plan_id) values (tA, 'pppoe', 'oldsub', 'pw1secret', used);

  perform tst.login(tst.id('a2'));
  assert tst.fails(format('select delete_plan(%L)', unused), 'forbidden'), 'support cannot delete packages';
  perform tst.login(tst.id('b1'));
  assert tst.fails(format('select delete_plan(%L)', unused), 'forbidden'), 'other ISP cannot delete packages';

  perform tst.login(tst.id('a1'));
  assert delete_plan(unused)->>'result' = 'deleted', 'unused package is erased';
  assert not exists (select 1 from plans where id = unused), 'unused package gone';
  r := delete_plan(used);
  assert r->>'result' = 'archived' and (r->>'subscribers')::int = 1, 'package with a subscriber is archived';
  assert (select archived_at is not null and is_active and not is_public from plans where id = used),
    'archived package is hidden but still renews';
  assert tst.fails(format($q$insert into service_accounts(tenant_id,service,username,password,plan_id) values (%L,'pppoe','newsub','pw1secret',%L)$q$, tA, used), 'archived'),
    'archived package cannot be given to a new account';

  select v.code into code from generate_vouchers(hot, 1) v;
  assert delete_plan(hot)->>'result' = 'archived', 'package with vouchers is archived';
  assert tst.fails(format('select generate_vouchers(%L, 1)', hot), 'archived'), 'no new vouchers for archived package';
  perform tst.as_service();
  assert (redeem_voucher(tA, code)->>'ok')::boolean, 'voucher sold before archiving still works';
  raise notice 'PASS package delete / archive';
end $$;

-- ---------------------------------------------------------------- router heartbeat + unambiguous joins
do $$
begin
  perform tst.as_radius();
  perform radius.agent_router_heartbeat(jsonb_build_array(jsonb_build_object(
    'public_key', 'xTIBA5rboUvnH4htodjb6e697QjLERt1NAB4mZqp8Dg=', 'handshake', extract(epoch from now())::bigint)));
  perform tst.as_service();
  assert (select last_seen_at > now() - interval '1 minute' from routers where identity = 'snr-a-1'), 'heartbeat marks router online';
  -- PostgREST cannot embed a table that is linked twice
  assert not exists (
    select 1 from pg_constraint where contype = 'f' and connamespace = 'public'::regnamespace
    group by conrelid, confrelid having count(*) > 1 and bool_or(array_length(conkey, 1) = 1)
       and bool_or(array_length(conkey, 1) > 1)), 'duplicate foreign keys make joins ambiguous';
  raise notice 'PASS router heartbeat and joins';
end $$;

-- ---------------------------------------------------------------- reporting still works
do $$
declare r jsonb;
begin
  perform tst.login(tst.id('a1'));
  r := dashboard_stats(tst.id('tA'));
  assert (r->>'revenue_30d')::numeric > 0, 'dashboard revenue';
  r := platform_invoice(tst.id('tA'));
  assert (r->>'total_kes')::numeric >= 1000, 'platform invoice';
  assert tst.ledger_ok(tst.id('jane_c')), 'final ledger check (jane)';
  raise notice 'PASS reporting';
  raise notice 'ALL BILLING & SECURITY TESTS PASSED';
end $$;

rollback;
