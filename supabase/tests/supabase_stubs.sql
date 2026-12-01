-- Minimal stand-ins for Supabase-provided roles and the auth schema, so migrations can be tested on plain Postgres (CI only).
do $$ begin create role anon; create role authenticated; create role service_role; exception when others then null; end $$;
create schema auth;
create table auth.users(id uuid primary key, email_confirmed_at timestamptz default now());
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true),'')::uuid $$;
create function auth.role() returns text language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claim.role', true),''),'service_role') $$;
grant usage on schema public to anon, authenticated;
alter default privileges in schema public grant all on tables to anon, authenticated;
