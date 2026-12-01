-- Scheduled jobs (pg_cron is available on all Supabase plans; enable it under Database > Extensions)
create extension if not exists pg_cron with schema extensions;

select cron.schedule('spiritnet-expire-accounts', '* * * * *', $$select public.expire_accounts()$$);
-- close stale sessions (router rebooted without sending Accounting-Stop)
select cron.schedule('spiritnet-stale-sessions', '*/10 * * * *', $$
  update radius.radacct set acctstoptime = acctupdatetime, acctterminatecause = 'Stale-Session'
  where acctstoptime is null and acctupdatetime < now() - interval '20 minutes'
$$);
-- expire STK requests nobody completed
select cron.schedule('spiritnet-stale-payments', '*/5 * * * *', $$
  update public.payments set status = 'failed', failure_reason = 'timeout'
  where status = 'pending' and created_at < now() - interval '10 minutes'
$$);
-- keep logs lean
select cron.schedule('spiritnet-prune', '30 0 * * *', $$
  delete from radius.radpostauth where authdate < now() - interval '30 days';
  delete from public.audit_logs where created_at < now() - interval '365 days';
$$);
