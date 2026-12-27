-- Schema that the app, portal and radius agent already call, plus unambiguous joins.

-- -----------------------------------------------------------------------------
-- 1. Package delete / archive
-- -----------------------------------------------------------------------------
alter table plans add column if not exists archived_at timestamptz;

-- Erase an unused package; hide one that has history. An archived package stays is_active so that
-- existing subscribers keep renewing and vouchers already sold can still be redeemed.
create or replace function public.delete_plan(p_plan uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare pl plans; subs int; used boolean;
begin
  select * into pl from plans where id = p_plan for update;
  if pl.id is null or not is_member(pl.tenant_id, '{owner,admin}') then raise exception 'forbidden'; end if;
  select count(*) into subs from service_accounts where plan_id = pl.id;
  used := subs > 0
    or exists (select 1 from vouchers where plan_id = pl.id)
    or exists (select 1 from payments where tenant_id = pl.tenant_id and intent->>'plan_id' = pl.id::text);
  if used then
    update plans set archived_at = coalesce(archived_at, now()), is_public = false where id = pl.id;
    return jsonb_build_object('result', 'archived', 'subscribers', subs);
  end if;
  delete from plans where id = pl.id;
  return jsonb_build_object('result', 'deleted', 'subscribers', 0);
end $$;
revoke all on function public.delete_plan(uuid) from public, anon;
grant execute on function public.delete_plan(uuid) to authenticated, service_role;

-- No new sales of an archived package: no new vouchers, and staff cannot put an account on it.
-- (Deliberately not security definer: current_user tells a direct staff write from voucher
-- redemption or an already-paid purchase, which run inside security definer functions.)
create or replace function public.reject_archived_plan()
returns trigger language plpgsql set search_path = public as $$
begin
  if (tg_table_name = 'vouchers' or current_user = 'authenticated')
     and exists (select 1 from plans where id = new.plan_id and archived_at is not null) then
    raise exception 'this package is archived';
  end if;
  return new;
end $$;
create trigger vouchers_archived_plan before insert on vouchers
  for each row execute function public.reject_archived_plan();
create trigger service_accounts_archived_plan before insert on service_accounts
  for each row execute function public.reject_archived_plan();

-- -----------------------------------------------------------------------------
-- 2. Router heartbeat from the radius agent (latest WireGuard handshake)
-- -----------------------------------------------------------------------------
create or replace function radius.agent_router_heartbeat(p_beats jsonb)
returns void language sql security definer set search_path = public as $$
  update routers r
  set last_seen_at = greatest(r.last_seen_at, least(to_timestamp((b->>'handshake')::bigint), now()))
  from jsonb_array_elements(p_beats) b
  where r.wg_public_key = b->>'public_key';
$$;
revoke all on function radius.agent_router_heartbeat(jsonb) from public;
grant execute on function radius.agent_router_heartbeat(jsonb) to spiritnet_radius;

-- -----------------------------------------------------------------------------
-- 3. Drop single-column foreign keys that the tenant-checked keys (0007) replace.
--    Two links between the same tables make PostgREST reject embedded selects.
-- -----------------------------------------------------------------------------
alter table service_accounts drop constraint service_accounts_customer_id_fkey,
                             drop constraint service_accounts_plan_id_fkey;
alter table vouchers         drop constraint vouchers_plan_id_fkey,
                             drop constraint vouchers_service_account_id_fkey;
alter table payments         drop constraint payments_customer_id_fkey,
                             drop constraint payments_service_account_id_fkey;
alter table tickets          drop constraint tickets_customer_id_fkey;
alter table ticket_messages  drop constraint ticket_messages_ticket_id_fkey;
alter table coa_queue        drop constraint coa_queue_router_id_fkey;

notify pgrst, 'reload schema';
