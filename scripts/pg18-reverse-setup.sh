#!/usr/bin/env bash
# Set up reverse logical replication 18 -> 14 so the 14 database stays current
# after cutover and can take writes back (scripts/pg18-rollback.sh).
#
#   scripts/pg18-reverse-setup.sh
#
# Run it at cutover, after the 14 -> 18 subscription is dropped and before the
# app writes to 18: `REVERSE_REPLICATION=1 scripts/pg18-cutover.sh` calls it
# there. Changes made on 18 before this runs are not sent to 14 (the slot starts
# at CREATE SUBSCRIPTION), so the script refuses to run while 18 has
# orders_app sessions or while api/worker run on 14. REV_REPL_PASSWORD can be
# set; otherwise a random one is generated.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

REV_REPL_PASSWORD=${REV_REPL_PASSWORD:-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')}
if [[ ! "$REV_REPL_PASSWORD" =~ ^[A-Za-z0-9_-]+$ ]]; then
    echo "error: REV_REPL_PASSWORD may only contain letters, digits, '_' and '-'" >&2
    exit 1
fi

printf '\n== %s ==\n' "Check that neither side takes app writes"
[ "$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_subscription")" = 0 ] \
    || { echo "error: 18 still has a subscription; finish the 14 -> 18 cutover steps first" >&2; exit 1; }
running=$("${DC14[@]}" ps --status running --services | grep -xE 'api|worker' || true)
[ -z "$running" ] || { echo "error: still running on 14: $running" >&2; exit 1; }
for side in 14 18; do
    psql_var="PSQL$side[@]"
    sessions=$("${!psql_var}" -Atc "SELECT count(*) FROM pg_stat_activity WHERE usename = 'orders_app'")
    [ "$sessions" = 0 ] || { echo "error: orders_app has $sessions sessions on $side" >&2; exit 1; }
done
[ "$("${PSQL18[@]}" -Atc "SHOW wal_level")" = logical ] || { echo "error: wal_level on 18 must be logical" >&2; exit 1; }
src_counts=$("${PSQL14[@]}" -Atc "$COUNTS_SQL")
dst_counts=$("${PSQL18[@]}" -Atc "$COUNTS_SQL")
[ "$src_counts" = "$dst_counts" ] || { echo "error: 14 and 18 differ before reverse replication starts" >&2; exit 1; }
echo "No app writers on 14 or 18; wal_level=logical on 18; row counts and highest keys equal"

printf '\n== %s ==\n' "Prepare the 18 publisher: replication role, publication"
"${PSQL18[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
SELECT 'CREATE ROLE $REPL_ROLE' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '$REPL_ROLE')
\gexec
ALTER ROLE $REPL_ROLE WITH LOGIN REPLICATION NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$REV_REPL_PASSWORD';
GRANT CONNECT ON DATABASE orders TO $REPL_ROLE;
GRANT USAGE ON SCHEMA public TO $REPL_ROLE;
GRANT SELECT ON $TABLE_LIST TO $REPL_ROLE;
SELECT 'CREATE PUBLICATION $REV_PUBLICATION' WHERE NOT EXISTS (SELECT 1 FROM pg_publication WHERE pubname = '$REV_PUBLICATION')
\gexec
ALTER PUBLICATION $REV_PUBLICATION SET TABLE $TABLE_LIST;
SQL
"${PSQL18[@]}" -c "SELECT rolname, rolreplication, left(rolpassword, 14) AS verifier FROM pg_authid WHERE rolname = '$REPL_ROLE'" \
               -c "SELECT pubname, schemaname, tablename FROM pg_publication_tables WHERE pubname = '$REV_PUBLICATION' ORDER BY tablename"

printf '\n== %s ==\n' "Connect the 18 db to the 14 network as $REV_PUBLISHER_HOST"
docker network connect --alias "$REV_PUBLISHER_HOST" "${SOURCE_PROJECT}_default" "$("${DC18[@]}" ps -q db)" 2>/dev/null \
    || echo "(already connected)"
"${DC14[@]}" exec -T db getent hosts "$REV_PUBLISHER_HOST"

printf '\n== %s ==\n' "Create the subscription on 14 (copy_data = false)"
conninfo="host=$REV_PUBLISHER_HOST port=5432 dbname=orders user=$REPL_ROLE password=$REV_REPL_PASSWORD"
if [ "$("${PSQL14[@]}" -Atc "SELECT count(*) FROM pg_subscription WHERE subname = '$REV_SUBSCRIPTION'")" = 0 ]; then
    "${PSQL14[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
CREATE SUBSCRIPTION $REV_SUBSCRIPTION CONNECTION '$conninfo' PUBLICATION $REV_PUBLICATION WITH (copy_data = false);
SQL
    echo "Created subscription $REV_SUBSCRIPTION on 14 at $(date -u +%H:%M:%S.%3N); slot $REV_SUBSCRIPTION created on 18"
else
    "${PSQL14[@]}" <<SQL
SET pg_stat_statements.track_utility = off;
ALTER SUBSCRIPTION $REV_SUBSCRIPTION CONNECTION '$conninfo';
ALTER SUBSCRIPTION $REV_SUBSCRIPTION ENABLE;
SQL
    echo "Updated the connection of $REV_SUBSCRIPTION on 14 and enabled it"
fi

printf '\n== %s ==\n' "Wait for the 14 apply worker to stream from 18"
for _ in $(seq 1 30); do
    active=$("${PSQL18[@]}" -Atc "SELECT active FROM pg_replication_slots WHERE slot_name = '$REV_SUBSCRIPTION'")
    [ "$active" = t ] && break
    sleep 1
done
"${PSQL18[@]}" -c "$REV_LAG_SQL"
"${PSQL14[@]}" -c "SELECT subname, pid IS NOT NULL AS worker_running, received_lsn, latest_end_lsn
                   FROM pg_stat_subscription WHERE subname = '$REV_SUBSCRIPTION'"
[ "$active" = t ] || { echo "error: slot $REV_SUBSCRIPTION on 18 is not active" >&2; "${DC14[@]}" logs --tail=20 db >&2; exit 1; }
echo "Reverse replication 18 -> 14 is streaming. 18 writes from now on reach 14."
