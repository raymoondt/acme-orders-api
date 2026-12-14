#!/usr/bin/env bash
# Start logical replication from the running PostgreSQL 14 stack (publisher)
# into a fresh PostgreSQL 18 stack (subscriber). Rerunnable: existing roles,
# the publication and the subscription are reused, not recreated.
#
#   scripts/pg18-replicate-setup.sh
#
# Expects the 14 source to be running in its own Compose project:
#   POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
#     docker compose -p acme-pg14 up -d --build
# The 18 target (db only, no api/worker) is brought up here in its own project.
# SOURCE_PROJECT, TARGET_PROJECT, SOURCE_API_PORT, TARGET_API_PORT,
# REPL_PASSWORD and SYNC_TIMEOUT (seconds, default 900) can be overridden.
#
# DDL is not replicated: run no migrations on either side until
# scripts/pg18-cutover.sh has dropped the subscription.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

SYNC_TIMEOUT=${SYNC_TIMEOUT:-900}
REPL_PASSWORD=${REPL_PASSWORD:-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')}
if [[ ! "$REPL_PASSWORD" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "error: REPL_PASSWORD may only contain letters, digits, '_' and '-'" >&2
    exit 1
fi

printf "\n== %s ==\n" "Check the 14 publisher ($SOURCE_PROJECT)"
[ -n "$("${DC14[@]}" ps --status running -q db)" ] || { echo "error: the 14 db is not running in project $SOURCE_PROJECT" >&2; exit 1; }
"${PSQL14[@]}" -c "SELECT version()"
[ "$("${PSQL14[@]}" -Atc "SELECT current_setting('server_version_num')::int / 10000")" = 14 ] \
    || { echo "error: project $SOURCE_PROJECT is not running PostgreSQL 14" >&2; exit 1; }
[ "$("${PSQL14[@]}" -Atc "SHOW wal_level")" = logical ] || { echo "error: wal_level on 14 must be logical" >&2; exit 1; }
missing_identity=$("${PSQL14[@]}" -Atc "
    SELECT string_agg(c.relname, ', ') FROM pg_class c
    WHERE c.oid = ANY ('{$TABLE_LIST}'::regclass[])
      AND NOT (c.relreplident = 'f'
               OR (c.relreplident = 'd' AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisprimary))
               OR (c.relreplident = 'i' AND EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = c.oid AND i.indisreplident)))")
[ -z "$missing_identity" ] || { echo "error: no replica identity on 14 for: $missing_identity (apply 004_order_audit_pk.sql first)" >&2; exit 1; }
[ "$("${PSQL14[@]}" -Atc "$UNPINNED_LOOKUP_SQL")" = 0 ] \
    || { echo "error: lookup functions on 14 do not pin search_path (apply 003_lookup_search_path.sql first)" >&2; exit 1; }
echo "wal_level=logical, all replicated tables have a replica identity, lookup functions pin search_path"

printf "\n== %s ==\n" "Prepare the 14 publisher: pg_trgm, replication role, publication"
"${PSQL14[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
SET password_encryption = 'scram-sha-256';
ALTER EXTENSION pg_trgm UPDATE;
SELECT 'CREATE ROLE $REPL_ROLE' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$REPL_ROLE')
\gexec
ALTER ROLE $REPL_ROLE WITH LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$REPL_PASSWORD';
GRANT CONNECT ON DATABASE orders TO $REPL_ROLE;
GRANT USAGE ON SCHEMA public TO $REPL_ROLE;
GRANT SELECT ON $TABLE_LIST TO $REPL_ROLE;
SELECT 'CREATE PUBLICATION $PUBLICATION' WHERE NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = '$PUBLICATION')
\gexec
ALTER PUBLICATION $PUBLICATION SET TABLE $TABLE_LIST;
SQL
"${PSQL14[@]}" -c "SELECT rolname, rolreplication, left(rolpassword, 14) AS verifier FROM pg_authid WHERE rolname = '$REPL_ROLE'" \
               -c "SELECT pubname, schemaname, tablename FROM pg_publication_tables WHERE pubname = '$PUBLICATION' ORDER BY tablename" \
               -c "SELECT extname, extversion FROM pg_extension ORDER BY extname"

printf "\n== %s ==\n" "Start the 18 subscriber ($TARGET_PROJECT, db only)"
"${DC18[@]}" up -d --build --wait db
"${PSQL18[@]}" -c "SELECT version()"
[ "$("${PSQL18[@]}" -Atc "SELECT current_setting('server_version_num')::int / 10000")" = 18 ] \
    || { echo "error: project $TARGET_PROJECT is not running PostgreSQL 18" >&2; exit 1; }
sub_exists=$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_subscription WHERE subname = '$SUBSCRIPTION'")
if [ "$sub_exists" = 0 ]; then
    echo "Creating the target schema with the app migrations (as orders_app)"
    "${DC18[@]}" run --rm --no-deps migrate
else
    echo "Subscription $SUBSCRIPTION already exists: not running migrations while replication is active"
fi

printf "\n== %s ==\n" "Check the 18 subscriber: schema, roles, HBA, extensions"
src_versions=$("${PSQL14[@]}" -Atc "SELECT string_agg(version, ',' ORDER BY version) FROM schema_migrations")
dst_versions=$("${PSQL18[@]}" -Atc "SELECT string_agg(version, ',' ORDER BY version) FROM schema_migrations")
echo "schema_migrations 14: $src_versions"
echo "schema_migrations 18: $dst_versions"
[ "$src_versions" = "$dst_versions" ] || { echo "error: schema_migrations differ between 14 and 18" >&2; exit 1; }
[ "$("${PSQL18[@]}" -Atc "$UNPINNED_LOOKUP_SQL")" = 0 ] || { echo "error: lookup functions on 18 do not pin search_path" >&2; exit 1; }
"${PSQL18[@]}" -c "ALTER EXTENSION pg_trgm UPDATE"
src_ext=$("${PSQL14[@]}" -Atc "SELECT extversion FROM pg_extension WHERE extname = 'pg_trgm'")
dst_ext=$("${PSQL18[@]}" -Atc "SELECT extversion FROM pg_extension WHERE extname = 'pg_trgm'")
echo "pg_trgm 14: $src_ext, 18: $dst_ext"
[ "$src_ext" = "$dst_ext" ] || { echo "error: pg_trgm versions differ" >&2; exit 1; }
"${PSQL18[@]}" -c "SELECT extname, extversion FROM pg_extension ORDER BY extname" \
               -c "SELECT count(*) AS pg_stat_statements_entries FROM pg_stat_statements" \
               -c "SELECT rolname, left(rolpassword, 14) AS verifier FROM pg_authid WHERE rolname = 'orders_app'" \
               -c "SELECT line_number, type, database, user_name, address, auth_method FROM pg_hba_file_rules ORDER BY line_number" \
               -c '\dn+ public'
[ "$("${PSQL18[@]}" -Atc "SELECT rolpassword LIKE 'SCRAM-SHA-256\$%' FROM pg_authid WHERE rolname = 'orders_app'")" = t ] \
    || { echo "error: orders_app on 18 has no SCRAM verifier" >&2; exit 1; }
[ "$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_hba_file_rules WHERE error IS NOT NULL OR (type LIKE 'host%' AND auth_method <> 'scram-sha-256')")" = 0 ] \
    || { echo "error: pg_hba on 18 has host rules that are not scram-sha-256" >&2; exit 1; }
[ "$("${PSQL18[@]}" -Atc "SELECT has_schema_privilege('orders_app', 'public', 'CREATE')")" = t ] \
    || { echo "error: orders_app cannot create in schema public on 18" >&2; exit 1; }
echo "orders_app: SCRAM verifier, host rules scram-sha-256 only, CREATE on public"

printf "\n== %s ==\n" "Connect the 14 db to the 18 network as $PUBLISHER_HOST"
docker network connect --alias "$PUBLISHER_HOST" "${TARGET_PROJECT}_default" "$("${DC14[@]}" ps -q db)" 2>/dev/null \
    || echo "(already connected)"
"${DC18[@]}" exec -T db getent hosts "$PUBLISHER_HOST"

printf "\n== %s ==\n" "Create or refresh the subscription on 18"
conninfo="host=$PUBLISHER_HOST port=5432 dbname=orders user=$REPL_ROLE password=$REPL_PASSWORD"
if [ "$sub_exists" = 0 ]; then
    rows=$("${PSQL18[@]}" -Atc "SELECT (SELECT count(*) FROM public.customers) + (SELECT count(*) FROM public.products)
                                     + (SELECT count(*) FROM public.orders) + (SELECT count(*) FROM public.order_items)
                                     + (SELECT count(*) FROM public.order_audit)")
    [ "$rows" = 0 ] || { echo "error: target tables on 18 already hold $rows rows; copy_data needs empty tables" >&2; exit 1; }
    echo "14 orders before the copy: $("${PSQL14[@]}" -Atc "SELECT count(*) || ' rows, max id ' || max(id) || ', ' || count(*) FILTER (WHERE status = 'pending') || ' pending' FROM orders")"
    "${PSQL18[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
CREATE SUBSCRIPTION $SUBSCRIPTION CONNECTION '$conninfo' PUBLICATION $PUBLICATION WITH (copy_data = true);
SQL
    echo "Created subscription $SUBSCRIPTION at $(date -u +%H:%M:%S)"
else
    "${PSQL18[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
ALTER SUBSCRIPTION $SUBSCRIPTION CONNECTION '$conninfo';
ALTER SUBSCRIPTION $SUBSCRIPTION ENABLE;
SQL
    echo "Updated the connection of $SUBSCRIPTION and enabled it"
fi

printf "\n== %s ==\n" "Wait for the initial copy (pg_subscription_rel all 'r')"
deadline=$((SECONDS + SYNC_TIMEOUT))
while :; do
    states=$("${PSQL18[@]}" -Atc "SELECT count(*), count(*) FILTER (WHERE srsubstate = 'r'),
                                         coalesce(string_agg(srrelid::regclass || '=' || srsubstate::text, ' ' ORDER BY srrelid::regclass::text), '')
                                  FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid = r.srsubid
                                  WHERE s.subname = '$SUBSCRIPTION'")
    IFS='|' read -r total ready detail <<<"$states"
    echo "$(date -u +%H:%M:%S) ready $ready/$total: $detail"
    [ "$total" = "${#REPLICATED_TABLES[@]}" ] && [ "$ready" = "$total" ] && break
    if [ "$SECONDS" -ge "$deadline" ]; then
        "${DC18[@]}" logs --tail=30 db >&2
        { echo "error: initial sync did not finish within ${SYNC_TIMEOUT}s" >&2; exit 1; }
    fi
    sleep 2
done
echo "14 orders after the copy: $("${PSQL14[@]}" -Atc "SELECT count(*) || ' rows, max id ' || max(id) || ', ' || count(*) FILTER (WHERE status = 'pending') || ' pending' FROM orders")"

printf "\n== %s ==\n" "Replication status"
scripts/pg18-replication-status.sh
echo
echo "Replication is running. Run no migrations on either side; cut over with scripts/pg18-cutover.sh."
