-- Billing engine. All money movement happens in these SQL functions so that it is atomic
-- and idempotent regardless of which webhook (Daraja STK, Daraja C2B, IntaSend, manual) delivered it.

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------
create or replace function public.normalize_phone(p text) returns text
language sql immutable as $$
  select case
    when d is null or d = '' then null
    when d ~ '^254[17]\d{8}$' then d
    when d ~ '^0[17]\d{8}$'   then '254' || substr(d, 2)
    when d ~ '^[17]\d{8}$'    then '254' || d
    else d end
  from (select regexp_replace(coalesce(p,''), '\D', '', 'g') as d) s;
$$;

create or replace function public.random_code(len int default 8) returns text
language sql volatile as $$
  -- no 0/O/1/I to avoid misreads on printed vouchers
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random()*32)::int, 1), '')
  from generate_series(1, len);
$$;

create or replace function public.log_audit(p_tenant uuid, p_action text, p_entity text, p_entity_id text, p_data jsonb)
returns void language sql security definer set search_path = public as $$
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (p_tenant, auth.uid(), p_action, p_entity, p_entity_id, p_data);
$$;

-- generic audit trigger
create or replace function public.audit_trigger() returns trigger
language plpgsql security definer set search_path = public as $$
declare rec record; diff jsonb;
begin
  rec := coalesce(new, old);
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, n.value) into diff
    from jsonb_each(to_jsonb(new)) n join jsonb_each(to_jsonb(old)) o using (key)
    where n.value is distinct from o.value and n.key not in ('password','wg_private_key','radius_secret');
    if diff is null then return new; end if;
  else
    diff := to_jsonb(rec) - 'password' - 'wg_private_key' - 'radius_secret';
  end if;
  insert into audit_logs(tenant_id, actor_id, action, entity, entity_id, data)
  values (rec.tenant_id, auth.uid(), lower(tg_op), tg_table_name, rec.id::text, diff);
  return rec;
end $$;

do $$ declare t text; begin
  foreach t in array array['plans','customers','service_accounts','routers','payments','tickets'] loop
    execute format('create trigger %1$s_audit after insert or update or delete on %1$s
                    for each row execute function audit_trigger()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- onboarding
-- ---------------------------------------------------------------------------
create or replace function public.create_tenant(p_name text, p_slug text, p_phone text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare tid uuid;
begin
  if auth.uid() is null then raise exception 'not authenticated'; end if;
  insert into tenants(name, slug, phone, platform_plan) values (p_name, lower(p_slug), normalize_phone(p_phone), 'trial')
  returning id into tid;
  insert into tenant_members(tenant_id, user_id, role) values (tid, auth.uid(), 'owner');
  insert into tenant_payment_configs(tenant_id) values (tid);
  -- sensible starter catalogue
  insert into plans(tenant_id, name, service, price, duration_minutes, upload_kbps, download_kbps, devices, sort_order) values
    (tid, '1 Hour',   'hotspot', 10,   60,     1024, 3072, 1, 1),
    (tid, '24 Hours', 'hotspot', 50,   1440,   2048, 5120, 1, 2),
    (tid, '7 Days',   'hotspot', 250,  10080,  2048, 5120, 2, 3),
    (tid, '30 Days',  'hotspot', 800,  43200,  3072, 8192, 2, 4),
    (tid, 'Home 10Mbps',  'pppoe', 2000, 43200, 5120, 10240, 1, 10),
    (tid, 'Home 20Mbps',  'pppoe', 3000, 43200, 10240, 20480, 1, 11);
  return tid;
end $$;

-- Write gateway credentials (owner/admin only). Empty/null values keep the existing value.
create or replace function public.set_payment_config(p_tenant uuid, cfg jsonb)
returns void language plpgsql security definer set search_path = public as $$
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
  perform log_audit(p_tenant, 'update', 'payment_config', p_tenant::text, cfg - array['consumer_secret','passkey','intasend_secret_key','at_api_key','consumer_key']);
end $$;

-- Non-secret view of the config for the admin UI
create or replace function public.payment_config_status(p_tenant uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when not is_member(p_tenant) then null else jsonb_build_object(
    'stk_provider', stk_provider, 'daraja_env', daraja_env, 'shortcode_type', shortcode_type,
    'shortcode', shortcode, 'till_number', till_number,
    'daraja_ready', consumer_key is not null and consumer_secret is not null and passkey is not null and shortcode is not null,
    'intasend_env', intasend_env,
    'intasend_ready', intasend_secret_key is not null and intasend_publishable_key is not null,
    'sms_ready', at_username is not null and at_api_key is not null,
    'at_sender_id', at_sender_id) end
  from tenant_payment_configs where tenant_id = p_tenant;
$$;

-- ---------------------------------------------------------------------------
-- account lifecycle
-- ---------------------------------------------------------------------------
create or replace function public.extend_account(p_account uuid, p_plan uuid)
returns timestamptz language plpgsql security definer set search_path = public as $$
declare p plans; new_exp timestamptz;
begin
  select * into p from plans where id = p_plan;
  update service_accounts sa set
    plan_id    = p.id,
    status     = 'active',
    expires_at = greatest(coalesce(sa.expires_at, now()), now()) + make_interval(mins => p.duration_minutes)
  where sa.id = p_account
  returning expires_at into new_exp;
  return new_exp;
end $$;

-- Renew a customer's PPPoE accounts from wallet balance (expired or due within 3 days)
create or replace function public.renew_from_balance(p_customer uuid)
returns int language plpgsql security definer set search_path = public as $$
declare a record; renewed int := 0; c customers;
begin
  for a in
    select sa.id, sa.username, sa.tenant_id, p.price, p.id as plan_id, p.name as plan_name
    from service_accounts sa join plans p on p.id = sa.plan_id
    where sa.customer_id = p_customer and sa.auto_renew and sa.status <> 'suspended'
      and (sa.expires_at is null or sa.expires_at < now() + interval '3 days')
    order by sa.expires_at nulls first
    for update of sa
  loop
    select * into c from customers where id = p_customer for update;
    exit when c.balance < a.price;
    update customers set balance = balance - a.price where id = p_customer;
    perform extend_account(a.id, a.plan_id);
    if c.phone is not null then
      insert into sms_outbox(tenant_id, phone, message)
      values (a.tenant_id, c.phone, format('Hi %s, your %s internet (%s) is active until %s. Thank you!',
              split_part(c.full_name,' ',1), a.plan_name, a.username,
              to_char((select expires_at from service_accounts where id = a.id) at time zone 'Africa/Nairobi', 'DD Mon HH24:MI')));
    end if;
    renewed := renewed + 1;
  end loop;
  return renewed;
end $$;

-- Resolve what a completed payment is for and apply it. Idempotent per payment.
create or replace function public.apply_payment(p_payment uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  pay payments; pl plans; acc service_accounts; cust customers; v_user text; v_pass text;
begin
  select * into pay from payments where id = p_payment for update;
  if pay.status <> 'completed' then return jsonb_build_object('applied', false, 'reason', 'not completed'); end if;
  if pay.intent ? 'applied' then
    return jsonb_build_object('applied', true, 'duplicate', true);
  end if;

  -- 1) Hotspot purchase from the captive portal
  if pay.intent->>'kind' = 'hotspot' then
    select * into pl from plans where id = (pay.intent->>'plan_id')::uuid and tenant_id = pay.tenant_id;
    if pl.id is null or pay.amount < pl.price then
      update payments set status = 'unmatched', failure_reason = 'amount below plan price' where id = pay.id;
      return jsonb_build_object('applied', false, 'reason', 'amount below plan price');
    end if;
    v_user := pay.phone;
    select * into acc from service_accounts where tenant_id = pay.tenant_id and username = v_user and service = 'hotspot';
    if acc.id is null then
      v_pass := lpad((floor(random()*1000000))::int::text, 6, '0');
      insert into service_accounts(tenant_id, service, username, password, phone, plan_id, mac_address)
      values (pay.tenant_id, 'hotspot', v_user, v_pass, pay.phone, pl.id, nullif(pay.intent->>'mac','')::macaddr)
      returning * into acc;
    elsif acc.status = 'expired' or acc.expires_at < now() then
      -- new period on a different plan: drop the old remaining time, apply the new plan cleanly
      update service_accounts set expires_at = now() where id = acc.id;
    end if;
    perform extend_account(acc.id, pl.id);
    update payments set service_account_id = acc.id, intent = intent || '{"applied":true}' where id = pay.id;
    insert into sms_outbox(tenant_id, phone, message)
    values (pay.tenant_id, pay.phone, format('WiFi %s active. Login: %s Password: %s. Keep this SMS to reconnect.',
            pl.name, acc.username, acc.password));
    return jsonb_build_object('applied', true, 'username', acc.username, 'password', acc.password);
  end if;

  -- 2) Account payment (PPPoE / Paybill). Match: explicit customer -> account no -> username -> phone
  if pay.intent ? 'customer_id' then
    select * into cust from customers where id = (pay.intent->>'customer_id')::uuid and tenant_id = pay.tenant_id;
  end if;
  if cust.id is null and coalesce(pay.account_ref,'') <> '' then
    select * into cust from customers where tenant_id = pay.tenant_id and upper(account_no) = upper(trim(pay.account_ref));
    if cust.id is null then
      select c.* into cust from customers c join service_accounts sa on sa.customer_id = c.id
      where c.tenant_id = pay.tenant_id and lower(sa.username) = lower(trim(pay.account_ref)) limit 1;
    end if;
  end if;
  if cust.id is null and pay.phone is not null then
    select * into cust from customers where tenant_id = pay.tenant_id and phone = pay.phone order by created_at limit 1;
  end if;

  if cust.id is null then
    update payments set status = 'unmatched', failure_reason = 'no customer matches account/phone' where id = pay.id;
    return jsonb_build_object('applied', false, 'reason', 'unmatched');
  end if;

  update customers set balance = balance + pay.amount where id = cust.id;
  update payments set customer_id = cust.id, intent = intent || '{"applied":true}' where id = pay.id;
  return jsonb_build_object('applied', true, 'customer_id', cust.id, 'renewed', renew_from_balance(cust.id));
end $$;

-- Called by webhooks (service role). Idempotent on (provider, reference).
create or replace function public.complete_payment(
  p_payment uuid, p_reference text, p_amount numeric default null, p_phone text default null,
  p_payer text default null, p_raw jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pay payments;
begin
  select * into pay from payments where id = p_payment for update;
  if pay.id is null then raise exception 'payment % not found', p_payment; end if;
  if pay.status in ('completed','unmatched') then
    return jsonb_build_object('applied', true, 'duplicate', true);
  end if;
  update payments set
    status = 'completed', reference = coalesce(p_reference, reference),
    amount = coalesce(p_amount, amount), phone = coalesce(normalize_phone(p_phone), phone),
    payer_name = coalesce(p_payer, payer_name), raw = coalesce(p_raw, raw), completed_at = now()
  where id = p_payment;
  return apply_payment(p_payment);
end $$;

create or replace function public.fail_payment(p_payment uuid, p_reason text, p_raw jsonb default null)
returns void language sql security definer set search_path = public as $$
  update payments set status = 'failed', failure_reason = p_reason, raw = coalesce(p_raw, raw)
  where id = p_payment and status = 'pending';
$$;

-- Payment that arrived without our initiating it (C2B to Paybill/Till, IntaSend link, etc.)
create or replace function public.ingest_external_payment(
  p_tenant uuid, p_provider payment_provider, p_reference text, p_amount numeric,
  p_phone text, p_account_ref text, p_payer text, p_raw jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  insert into payments(tenant_id, provider, status, amount, phone, reference, account_ref, payer_name, raw, completed_at)
  values (p_tenant, p_provider, 'completed', p_amount, normalize_phone(p_phone), p_reference, p_account_ref, p_payer, p_raw, now())
  on conflict (provider, reference) where reference is not null do nothing
  returning id into pid;
  if pid is null then return jsonb_build_object('duplicate', true); end if;
  return apply_payment(pid);
end $$;

-- Admin: allocate an unmatched payment to a customer
create or replace function public.allocate_payment(p_payment uuid, p_customer uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pay payments;
begin
  select * into pay from payments where id = p_payment;
  if not is_member(pay.tenant_id, '{owner,admin,finance}') then raise exception 'forbidden'; end if;
  if pay.status <> 'unmatched' then raise exception 'payment is not unmatched'; end if;
  update payments set status = 'completed', intent = jsonb_build_object('kind','account','customer_id',p_customer),
                      failure_reason = null where id = p_payment;
  return apply_payment(p_payment);
end $$;

-- Admin: record cash / bank deposit
create or replace function public.record_manual_payment(p_customer uuid, p_amount numeric, p_provider payment_provider default 'cash', p_reference text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c customers; pid uuid;
begin
  select * into c from customers where id = p_customer;
  if not is_member(c.tenant_id, '{owner,admin,finance}') then raise exception 'forbidden'; end if;
  if p_provider not in ('cash','manual') then raise exception 'only cash/manual allowed'; end if;
  insert into payments(tenant_id, provider, status, amount, phone, reference, intent, created_by, completed_at)
  values (c.tenant_id, p_provider, 'completed', p_amount, c.phone, p_reference,
          jsonb_build_object('kind','account','customer_id',c.id), auth.uid(), now())
  returning id into pid;
  return apply_payment(pid);
end $$;

-- ---------------------------------------------------------------------------
-- vouchers
-- ---------------------------------------------------------------------------
create or replace function public.generate_vouchers(p_plan uuid, p_qty int, p_batch text default null)
returns setof vouchers language plpgsql security definer set search_path = public as $$
declare pl plans; b text;
begin
  select * into pl from plans where id = p_plan;
  if not is_member(pl.tenant_id, '{owner,admin}') then raise exception 'forbidden'; end if;
  if p_qty not between 1 and 1000 then raise exception 'qty must be 1..1000'; end if;
  b := coalesce(p_batch, to_char(now() at time zone 'Africa/Nairobi', 'YYMMDD-HH24MI'));
  return query
  insert into vouchers(tenant_id, plan_id, code, batch)
  select pl.tenant_id, pl.id, random_code(8), b from generate_series(1, p_qty)
  on conflict do nothing
  returning *;
end $$;

-- Captive portal: turn a voucher into a hotspot login. Service role only (via portal-api).
create or replace function public.redeem_voucher(p_tenant uuid, p_code text, p_mac text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v vouchers; acc service_accounts;
begin
  select * into v from vouchers where tenant_id = p_tenant and code = upper(trim(p_code)) for update;
  if v.id is null or v.status = 'void' then return jsonb_build_object('ok', false, 'error', 'Invalid voucher'); end if;
  if v.status = 'used' then
    select * into acc from service_accounts where id = v.service_account_id;
    if acc.expires_at > now() then
      return jsonb_build_object('ok', true, 'username', acc.username, 'password', acc.password);
    end if;
    return jsonb_build_object('ok', false, 'error', 'Voucher already used up');
  end if;
  insert into service_accounts(tenant_id, service, username, password, plan_id, mac_address)
  values (p_tenant, 'hotspot', v.code, v.code, v.plan_id, nullif(p_mac,'')::macaddr)
  returning * into acc;
  perform extend_account(acc.id, v.plan_id);
  update vouchers set status = 'used', used_at = now(), service_account_id = acc.id where id = v.id;
  return jsonb_build_object('ok', true, 'username', acc.username, 'password', acc.password);
end $$;

-- ---------------------------------------------------------------------------
-- enforcement (run every minute by pg_cron, see 0005)
-- ---------------------------------------------------------------------------
create or replace function public.disconnect_user(p_tenant uuid, p_username text)
returns int language plpgsql security definer set search_path = public, radius as $$
declare n int;
begin
  insert into coa_queue(tenant_id, router_id, username, action)
  select distinct p_tenant, r.id, p_username, 'disconnect'
  from radius.radacct a join routers r on r.tunnel_ip = a.nasipaddress and r.tenant_id = p_tenant
  where a.username = p_username and a.acctstoptime is null;
  get diagnostics n = row_count;
  return n;
end $$;

-- Admin: kick a user off (e.g. after suspending, changing plan)
create or replace function public.kick_account(p_account uuid)
returns int language plpgsql security definer set search_path = public as $$
declare sa service_accounts;
begin
  select * into sa from service_accounts where id = p_account;
  if not is_member(sa.tenant_id, '{owner,admin,support}') then raise exception 'forbidden'; end if;
  return disconnect_user(sa.tenant_id, sa.username);
end $$;

create or replace function public.expire_accounts()
returns int language plpgsql security definer set search_path = public as $$
declare a record; n int := 0;
begin
  -- try wallet renewals first so prepaid PPPoE customers never drop
  perform renew_from_balance(c.id) from customers c
  where c.balance > 0 and exists (
    select 1 from service_accounts sa where sa.customer_id = c.id and sa.auto_renew
      and sa.status = 'active' and sa.expires_at < now() + interval '5 minutes');

  for a in
    update service_accounts set status = 'expired'
    where status = 'active' and expires_at <= now()
    returning id, tenant_id, username, service, phone, customer_id
  loop
    perform disconnect_user(a.tenant_id, a.username);
    if a.service = 'pppoe' then
      insert into sms_outbox(tenant_id, phone, message)
      select a.tenant_id, c.phone,
             format('Hi %s, your internet subscription has expired. Pay via M-Pesa Paybill %s, Account %s to reconnect.',
                    split_part(c.full_name,' ',1), coalesce(pc.shortcode, pc.till_number, ''), c.account_no)
      from customers c left join tenant_payment_configs pc on pc.tenant_id = c.tenant_id
      where c.id = a.customer_id and c.phone is not null;
    end if;
    n := n + 1;
  end loop;

  -- reminders: PPPoE due in 3 days without enough balance (once per day, at 09:00 EAT)
  if extract(hour from now() at time zone 'Africa/Nairobi') = 9 and extract(minute from now()) = 0 then
    insert into sms_outbox(tenant_id, phone, message)
    select sa.tenant_id, c.phone,
           format('Reminder: your %s internet expires on %s. Pay KES %s via Paybill %s, Account %s.',
                  p.name, to_char(sa.expires_at at time zone 'Africa/Nairobi','DD Mon'),
                  greatest(p.price - c.balance, 0), coalesce(pc.shortcode, pc.till_number,''), c.account_no)
    from service_accounts sa join customers c on c.id = sa.customer_id join plans p on p.id = sa.plan_id
    left join tenant_payment_configs pc on pc.tenant_id = sa.tenant_id
    where sa.service = 'pppoe' and sa.status = 'active' and c.phone is not null and c.balance < p.price
      and sa.expires_at::date = (now() + interval '3 days')::date;
  end if;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- reporting
-- ---------------------------------------------------------------------------
create or replace function public.dashboard_stats(p_tenant uuid)
returns jsonb language plpgsql stable security definer set search_path = public, radius as $$
declare r jsonb;
begin
  if not is_member(p_tenant) then raise exception 'forbidden'; end if;
  select jsonb_build_object(
    'revenue_today', (select coalesce(sum(amount),0) from payments where tenant_id = p_tenant and status = 'completed'
                       and completed_at >= date_trunc('day', now() at time zone 'Africa/Nairobi') at time zone 'Africa/Nairobi'),
    'revenue_30d',   (select coalesce(sum(amount),0) from payments where tenant_id = p_tenant and status = 'completed'
                       and completed_at >= now() - interval '30 days'),
    'active_hotspot',(select count(*) from service_accounts where tenant_id = p_tenant and service='hotspot' and status='active'),
    'active_pppoe',  (select count(*) from service_accounts where tenant_id = p_tenant and service='pppoe' and status='active'),
    'expired_pppoe', (select count(*) from service_accounts where tenant_id = p_tenant and service='pppoe' and status='expired'),
    'online_now',    (select count(*) from radius.radacct where tenant_id = p_tenant and acctstoptime is null
                       and acctupdatetime > now() - interval '15 minutes'),
    'customers',     (select count(*) from customers where tenant_id = p_tenant),
    'unmatched_payments', (select count(*) from payments where tenant_id = p_tenant and status = 'unmatched'),
    'open_tickets',  (select count(*) from tickets where tenant_id = p_tenant and status in ('open','pending')),
    'routers_online',(select count(*) from routers where tenant_id = p_tenant and last_seen_at > now() - interval '15 minutes'),
    'routers_total', (select count(*) from routers where tenant_id = p_tenant),
    'revenue_by_day', (select coalesce(jsonb_agg(jsonb_build_object('day', d, 'amount', amt) order by d), '[]')
                       from (select gs::date d, coalesce(sum(p.amount),0) amt
                             from generate_series((now() at time zone 'Africa/Nairobi')::date - 13,
                                                  (now() at time zone 'Africa/Nairobi')::date, '1 day') gs
                             left join payments p on p.tenant_id = p_tenant and p.status = 'completed'
                               and (p.completed_at at time zone 'Africa/Nairobi')::date = gs::date
                             group by gs) x)
  ) into r;
  return r;
end $$;

create or replace function public.online_sessions(p_tenant uuid)
returns table(username text, ip inet, mac text, router text, started timestamptz, bytes_in bigint, bytes_out bigint)
language plpgsql stable security definer set search_path = public, radius as $$
begin
  if not is_member(p_tenant) then raise exception 'forbidden'; end if;
  return query
  select a.username, a.framedipaddress, a.callingstationid, r.name, a.acctstarttime, a.acctinputoctets, a.acctoutputoctets
  from radius.radacct a left join routers r on r.tunnel_ip = a.nasipaddress
  where a.tenant_id = p_tenant and a.acctstoptime is null
  order by a.acctstarttime desc limit 500;
end $$;

-- What Spiritbulb bills an ISP for a month (see docs/PRICING.md). Usage-based, KES.
create or replace function public.platform_invoice(p_tenant uuid, p_month date default date_trunc('month', now())::date)
returns jsonb language plpgsql stable security definer set search_path = public, radius as $$
declare hs_rev numeric; pppoe_users int; rate numeric; fee numeric; hs_fee numeric; p_fee numeric;
begin
  if not is_member(p_tenant, '{owner,admin,finance}') and auth.role() <> 'service_role' then raise exception 'forbidden'; end if;
  select coalesce(sum(p.amount),0) into hs_rev from payments p
  where p.tenant_id = p_tenant and p.status = 'completed' and p.intent->>'kind' = 'hotspot'
    and p.completed_at >= p_month and p.completed_at < p_month + interval '1 month';
  -- "active" PPPoE = had an active period overlapping the month
  select count(distinct sa.id) into pppoe_users from service_accounts sa
  where sa.tenant_id = p_tenant and sa.service = 'pppoe' and sa.expires_at >= p_month
    and sa.created_at < p_month + interval '1 month';
  rate := case when pppoe_users <= 500 then 20 when pppoe_users <= 2000 then 15 else 10 end;
  hs_fee := round(hs_rev * 0.025, 2);
  p_fee  := pppoe_users * rate;
  fee := greatest(hs_fee + p_fee, 1000);
  return jsonb_build_object('month', p_month, 'hotspot_revenue', hs_rev, 'hotspot_fee', hs_fee,
    'pppoe_active_users', pppoe_users, 'pppoe_rate', rate, 'pppoe_fee', p_fee,
    'minimum', 1000, 'total_kes', least(fee, 25000), 'note', 'capped at KES 25,000 (Flat plan)');
end $$;

-- lock down: only authenticated members call the admin RPCs; webhook RPCs are service-role only
revoke execute on function public.complete_payment, public.fail_payment, public.ingest_external_payment,
  public.apply_payment, public.redeem_voucher, public.expire_accounts, public.extend_account,
  public.renew_from_balance, public.disconnect_user
  from public, anon, authenticated;
grant execute on function public.complete_payment, public.fail_payment, public.ingest_external_payment,
  public.apply_payment, public.redeem_voucher, public.expire_accounts, public.extend_account,
  public.renew_from_balance, public.disconnect_user
  to service_role;
