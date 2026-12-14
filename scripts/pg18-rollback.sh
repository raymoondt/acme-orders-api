#!/usr/bin/env bash
# Roll writes back from PostgreSQL 18 to the 14 database (its original volume)
# after a cutover made with REVERSE_REPLICATION=1:
#   1. stop api/worker on 18 and confirm no application sessions remain,
#   2. wait until 14 has confirmed all 18 WAL (reverse slot lag 0),
#   3. compare row counts, highest keys, per-table checksums and audit invariants,
#   4. drop the reverse subscription on 14 (and its slot on 18), the publication
#      and replication role on 18, and detach the networks,
#   5. resync the identity sequences on 14 (replication does not carry them),
#   6. start api/worker on 14 and check the first insert.
# The write freeze (18 writers stopped -> first write on 14) is timed.
#
#   scripts/pg18-rollback.sh
#
# The 18 db and its volume are left running and untouched. Until step 6,
# aborting the rollback is `docker compose -p <target project> start api worker`.
# LAG_TIMEOUT (seconds, default 120) can be overridden.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

LAG_TIMEOUT=${LAG_TIMEOUT:-120}
SOURCE_API="http://127.0.0.1:$SOURCE_API_PORT"
abort_hint="(abort: ${DC18[*]} start api worker)"

printf '\n== %s ==\n' "Check the reverse subscription on 14"
[ "$("${PSQL14[@]}" -Atc "SELECT count(*) FROM pg_subscription WHERE subname = '$REV_SUBSCRIPTION' AND subenabled")" = 1 ] \
    || { echo "error: reverse subscription $REV_SUBSCRIPTION is missing or disabled on 14; 14 is not current, rollback would lose 18 writes" >&2; exit 1; }
"${PSQL14[@]}" -c "SELECT subname, pid IS NOT NULL AS worker_running, received_lsn, latest_end_lsn, latest_end_time
                   FROM pg_stat_subscription WHERE subname = '$REV_SUBSCRIPTION'"

printf '\n== %s ==\n' "Stop writes on 18 (api, worker)"
freeze_start=$(date +%s.%N)
echo "write freeze starts at $(date -u -d "@$freeze_start" +%H:%M:%S.%3N)"
"${DC18[@]}" stop api worker
running=$("${DC18[@]}" ps --status running --services | grep -xE 'api|worker' || true)
[ -z "$running" ] || { echo "error: still running on 18: $running" >&2; exit 1; }
for _ in $(seq 1 30); do
    sessions=$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_stat_activity WHERE usename = 'orders_app'")
    [ "$sessions" = 0 ] && break
    sleep 1
done
[ "$sessions" = 0 ] || { echo "error: orders_app still has $sessions sessions on 18 $abort_hint" >&2; exit 1; }
echo "api/worker stopped on 18 at $(date -u +%H:%M:%S); no orders_app sessions"

printf '\n== %s ==\n' "Wait for reverse replication lag to reach 0"
deadline=$((SECONDS + LAG_TIMEOUT))
while :; do
    lag=$("${PSQL18[@]}" -Atc "SELECT lag_bytes FROM ($REV_LAG_SQL) l")
    echo "$(date -u +%H:%M:%S) lag_bytes=${lag:-<no slot>}"
    [ "$lag" = 0 ] && break
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "error: lag did not reach 0 within ${LAG_TIMEOUT}s $abort_hint" >&2
        exit 1
    fi
    sleep 1
done
"${PSQL18[@]}" -c "$REV_LAG_SQL"

printf '\n== %s ==\n' "Compare row counts and highest keys"
src_counts=$("${PSQL18[@]}" -Atc "$COUNTS_SQL")
dst_counts=$("${PSQL14[@]}" -Atc "$COUNTS_SQL")
paste -d'|' <(echo "$src_counts") <(echo "$dst_counts" | cut -d'|' -f2-) \
    | awk -F'|' 'BEGIN { printf "%-12s %12s %12s %12s %12s\n", "table", "18 rows", "14 rows", "18 max key", "14 max key" }
                 { printf "%-12s %12s %12s %12s %12s\n", $1, $2, $4, $3, $5 }'
[ "$src_counts" = "$dst_counts" ] || { echo "error: 18 and 14 differ $abort_hint" >&2; exit 1; }
echo "Counts and highest keys match"

printf '\n== %s ==\n' "Compare per-table checksums"
src_sums=$("${PSQL18[@]}" -At -c "$SET_CHECKSUM_SESSION" -c "$CHECKSUM_SQL ORDER BY 1")
dst_sums=$("${PSQL14[@]}" -At -c "$SET_CHECKSUM_SESSION" -c "$CHECKSUM_SQL ORDER BY 1")
paste -d'|' <(echo "$src_sums") <(echo "$dst_sums" | cut -d'|' -f2) \
    | awk -F'|' 'BEGIN { printf "%-12s %-32s %-32s\n", "table", "18 checksum", "14 checksum" }
                 { printf "%-12s %-32s %-32s %s\n", $1, $2, $3, ($2 == $3 ? "" : "DIFFERS") }'
[ "$src_sums" = "$dst_sums" ] || { echo "error: checksums differ $abort_hint" >&2; exit 1; }
echo "Checksums match"

printf '\n== %s ==\n' "Check audit events on 14 (no duplicates, status matches events)"
"${PSQL14[@]}" -c "$AUDIT_TOTALS_SQL" -c "$AUDIT_CHECK_SQL"
bad=$("${PSQL14[@]}" -Atc "SELECT check_name || '=' || violations FROM ($AUDIT_CHECK_SQL) c WHERE violations > 0")
[ -z "$bad" ] || { echo "error: audit check failed on 14: $bad $abort_hint" >&2; exit 1; }

printf '\n== %s ==\n' "Drop the reverse subscription, the 18 slot, publication and replication role"
"${PSQL14[@]}" -c "ALTER SUBSCRIPTION $REV_SUBSCRIPTION DISABLE" -c "DROP SUBSCRIPTION $REV_SUBSCRIPTION"
"${PSQL18[@]}" -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
                   WHERE slot_name = '$REV_SUBSCRIPTION' OR slot_name LIKE 'pg\_%\_sync\_%'"
"${PSQL18[@]}" <<SQL
DROP PUBLICATION IF EXISTS $REV_PUBLICATION;
SELECT 'DROP OWNED BY $REPL_ROLE' FROM pg_roles WHERE rolname = '$REPL_ROLE'
\gexec
DROP ROLE IF EXISTS $REPL_ROLE;
SQL
"${PSQL18[@]}" -c "SELECT count(*) AS replication_slots_left FROM pg_replication_slots"
"${PSQL14[@]}" -c "SELECT count(*) AS subscriptions_left FROM pg_subscription"
docker network disconnect "${SOURCE_PROJECT}_default" "$("${DC18[@]}" ps -q db)" 2>/dev/null || true
docker network disconnect "${TARGET_PROJECT}_default" "$("${DC14[@]}" ps -q db)" 2>/dev/null || true

printf '\n== %s ==\n' "Resync identity sequences on 14"
seq_report="SELECT schemaname || '.' || sequencename AS sequence, last_value FROM pg_sequences
            WHERE schemaname = 'public' ORDER BY 1"
echo "Before:"
"${PSQL14[@]}" -c "$seq_report"
setval_sql=$(for t in "${IDENTITY_TABLES[@]}"; do
    printf "SELECT '%s' AS table_name, setval(pg_get_serial_sequence('public.%s', 'id'), max(id)) AS last_value FROM public.%s UNION ALL\n" "$t" "$t" "$t"
done)
"${PSQL14[@]}" -c "${setval_sql% UNION ALL}"
echo "After:"
"${PSQL14[@]}" -c "$seq_report"

printf '\n== %s ==\n' "Start api/worker on 14"
[ "$("${PSQL14[@]}" -Atc "SELECT count(*) FROM pg_subscription")" = 0 ] \
    || { echo "error: a subscription still exists on 14; not starting writers there" >&2; exit 1; }
"${DC14[@]}" start api worker
for _ in $(seq 1 30); do
    health=$(curl -fsS "$SOURCE_API/health" 2>/dev/null) && break
    sleep 1
done
echo "$SOURCE_API/health: ${health:-unreachable}"
[[ "$health" == *'"postgres":"14.'* ]] || { echo "error: the 14 API is not serving PostgreSQL 14" >&2; exit 1; }

printf '\n== %s ==\n' "First insert on 14 after rollback"
expected=$("${PSQL14[@]}" -Atc "SELECT max(id) + 1 FROM orders")
product=$("${PSQL14[@]}" -Atc "SELECT min(id) FROM products")
order=$(curl -fsS -X POST "$SOURCE_API/orders" -H 'Content-Type: application/json' \
    -d "{\"customer_email\":\"customer1@example.test\",\"items\":[{\"product_id\":$product,\"quantity\":1}]}")
freeze_end=$(date +%s.%N)
echo "POST /orders -> $order (expected id $expected)"
order_id=$(sed -E 's/.*"id":([0-9]+).*/\1/' <<<"$order")
[ "$order_id" = "$expected" ] || { echo "error: first order on 14 got id $order_id, expected $expected" >&2; exit 1; }
for _ in $(seq 1 30); do
    status=$("${PSQL14[@]}" -Atc "SELECT status FROM orders WHERE id = $order_id")
    [ "$status" = processed ] && break
    sleep 1
done
"${PSQL14[@]}" -c "SELECT id, status, processed_at FROM orders WHERE id = $order_id" \
               -c "SELECT id AS audit_row_id, order_id, event FROM order_audit WHERE order_id = $order_id ORDER BY id"
[ "$status" = processed ] || { echo "error: the worker on 14 did not process order $order_id" >&2; exit 1; }

printf '\n== %s ==\n' "Write freeze"
awk -v s="$freeze_start" -v e="$freeze_end" 'BEGIN { printf "writes stopped on 18 -> first write on 14: %.1f s\n", e - s }'

echo
echo "Rollback complete: the app writes to PostgreSQL 14 again ($SOURCE_PROJECT, $SOURCE_API)."
echo "The 18 stack ($TARGET_PROJECT) keeps its db and volume; its api/worker stay stopped."
