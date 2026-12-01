#!/usr/bin/env bash
# Live RADIUS integration test: real FreeRADIUS (repo config) + scratch Postgres + simulated routers.
# Requires: freeradius, freeradius-postgresql, iproute2, root (for loopback aliases), Postgres env (PGHOST/PGUSER...).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DB="${TEST_DB:-spiritnet_radius_live}"
FRDIR="$(mktemp -d)"
for a in 1 2 3 4 5; do ip addr add "10.255.0.$a/32" dev lo 2>/dev/null || true; done

psql -q -d postgres -c "drop database if exists $DB" -c "create database $DB" >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$ROOT/supabase/tests/supabase_stubs.sql"
for f in "$ROOT"/supabase/migrations/*.sql; do case "$f" in *_cron.sql) ;; *) psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f" >/dev/null 2>&1 ;; esac; done
psql -q -d "$DB" -c "alter role spiritnet_radius with login password 'radpw'"

SRC=/etc/freeradius/3.0; [ -d "$SRC" ] || SRC=/etc/raddb
cp -r "$SRC/." "$FRDIR/"
find "$FRDIR/sites-enabled" -mindepth 1 -maxdepth 1 -exec rm -f {} +
rm -f "$FRDIR/mods-enabled/sql"
cp "$ROOT/radius/freeradius/mods-enabled/sql" "$FRDIR/mods-enabled/sql"
cp "$ROOT/radius/freeradius/sites-enabled/default" "$ROOT/radius/freeradius/sites-enabled/dynamic-clients" "$FRDIR/sites-enabled/"
cp "$ROOT/radius/freeradius/clients.conf" "$FRDIR/clients.conf"
mkdir -p "$FRDIR/spiritnet" && cp "$ROOT/radius/freeradius/sql/queries.conf" "$FRDIR/spiritnet/"
chown -R freerad:freerad "$FRDIR" 2>/dev/null || true

CONN="dbname=$DB user=spiritnet_radius password=radpw host=${PGHOST:-localhost} port=${PGPORT:-5432}"
export LOCAL_TEST_SECRET=localtest DB_CONNINFO="$CONN"
freeradius -d "$FRDIR" -C -X >/dev/null
freeradius -d "$FRDIR" -X > "$FRDIR/debug.log" 2>&1 &
FR=$!; trap 'kill $FR 2>/dev/null || true' EXIT
for i in $(seq 20); do grep -q "Ready to process" "$FRDIR/debug.log" && break; sleep 0.5; done
URL="postgresql://${PGUSER:-postgres}${PGPASSWORD:+:$PGPASSWORD}@${PGHOST:-localhost}:${PGPORT:-5432}/$DB"
case "${PGHOST:-}" in /*) URL="postgresql://${PGUSER:-postgres}@localhost/$DB?host=$PGHOST&port=${PGPORT:-5432}";; esac
node "$ROOT/radius/agent/test/live_radius.mjs" "$URL" || { tail -60 "$FRDIR/debug.log"; exit 1; }
