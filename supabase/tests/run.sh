#!/usr/bin/env bash
# Rebuild a scratch database from migrations and run the SQL test suites.
#   PGHOST/PGPORT/PGUSER must point at a disposable Postgres 15+ server.
set -euo pipefail
cd "$(dirname "$0")/../.."
DB="${TEST_DB:-spiritnet_test}"
psql -q -d postgres -c "drop database if exists $DB" -c "create database $DB" >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f supabase/tests/supabase_stubs.sql
for f in supabase/migrations/*.sql; do
  case "$f" in *_cron.sql) ;; *) psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f" ;; esac
done
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f supabase/tests/billing_smoke_test.sql 2>&1 | grep -E "PASS|ERROR|unexpected|FAILED|CONTEXT" || true
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f supabase/tests/billing_smoke_test.sql >/dev/null 2>&1 || { echo "SQL TESTS FAILED"; exit 1; }
bash supabase/tests/concurrency_test.sh "$DB"
