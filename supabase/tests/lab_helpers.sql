-- Lab helpers: run in the Supabase SQL editor while testing with a VirtualBox CHR.
-- Replace the placeholders in <> first.

-- Run these in the SQL editor (as postgres). They bypass the edge functions' provider verification,
-- so NEVER run them against a production project.

-- 1) Complete the latest portal purchase WITHOUT M-Pesa (simulates a successful STK callback).
--    Use it before Daraja keys are configured: tap Pay on the captive portal (it will fail), then run this.
--    The result shows the hotspot username and password to log in with.
select public.complete_payment(
  (select id from public.payments where status in ('pending','failed') order by created_at desc limit 1),
  'S' || to_char(clock_timestamp(), 'HH24MISSMS'),            -- 10-char M-Pesa-style receipt
  (select expected_amount from public.payments where status in ('pending','failed') order by created_at desc limit 1),
  null, 'Lab test', '{}'::jsonb);

-- 2) Simulate a customer paying the Paybill from the M-Pesa menu / a bank app (C2B).
select public.ingest_external_payment(
  (select id from public.tenants where slug = '<your-isp-slug>'),
  'mpesa_c2b', 'C' || to_char(clock_timestamp(), 'HH24MISSMS'), 2000, '0712345678', '<CUSTOMER ACCOUNT NO>', 'Lab Payer', '{}'::jsonb);

-- 3) Make an account expire in 2 minutes to watch the router disconnect it.
update public.service_accounts set expires_at = now() + interval '2 minutes' where username = '<username>';

-- 4) What the router will receive for a user (empty = login will be rejected).
select attribute, value, nasname from radius.radcheck where username = '<username>'
union all
select attribute, value, nasname from radius.radreply where username = '<username>';

-- 5) Recent RADIUS activity
select username, reply, nasipaddress, authdate from radius.radpostauth order by authdate desc limit 20;
select username, host(nasipaddress), framedipaddress, acctstarttime, acctstoptime, acctinputoctets, acctoutputoctets
from radius.radacct order by radacctid desc limit 20;
select * from public.coa_queue order by id desc limit 20;
