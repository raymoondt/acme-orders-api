#!/usr/bin/env bash
# Cut writes over from the PostgreSQL 14 publisher to the 18 subscriber set up
# by scripts/pg18-replicate-setup.sh:
#   1. stop api/worker on 14 and confirm no application sessions remain,
#   2. wait until the subscriber has confirmed all 14 WAL (lag 0),
#   3. compare row counts and highest keys,
#   4. resync the identity sequences on 18 (logical replication does not carry them),
#   5. drop the subscription, its slot on 14, the publication and the replication role,
#   6. start api/worker on 18 and check the first insert.
# Audit invariants (no duplicate created/processed events, orders.status matches
# the events) are checked on both sides at cutover and on 18 afterwards.
#
#   scripts/pg18-cutover.sh
#
# The 14 volume and its data stay intact. Until step 6, rolling back is
# `docker compose -p <source project> start api worker` (see docs/pg18-logical-replication.md).
# LAG_TIMEOUT (seconds, default 120) can be overridden.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

LAG_TIMEOUT=${LAG_TIMEOUT:-120}
TARGET_API="http://127.0.0.1:$TARGET_API_PORT"

# Print audit totals and invariants for one side; fail if any invariant is violated.
check_audit() {
    local label=$1; shift
    echo "$label:"
    "$@" -c "$AUDIT_TOTALS_SQL" -c "$AUDIT_CHECK_SQL"
    local bad
    bad=$("$@" -Atc "SELECT check_name || '=' || violations FROM ($AUDIT_CHECK_SQL) c WHERE violations > 0")
    [ -z "$bad" ] || { echo "error: audit check failed on $label: $bad" >&2; exit 1; }
}

printf '\n== %s ==\n' "Check the subscription"
[ "$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_subscription WHERE subname = '$SUBSCRIPTION' AND subenabled")" = 1 ] \
    || { echo "error: subscription $SUBSCRIPTION is missing or disabled on 18; run scripts/pg18-replicate-setup.sh" >&2; exit 1; }
not_ready=$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid = r.srsubid
                                 WHERE s.subname = '$SUBSCRIPTION' AND srsubstate <> 'r'")
[ "$not_ready" = 0 ] || { echo "error: $not_ready tables are still in the initial copy" >&2; exit 1; }
echo "Subscription $SUBSCRIPTION enabled, all tables ready"

printf '\n== %s ==\n' "Stop writes on 14 (api, worker)"
"${DC14[@]}" stop api worker
running=$("${DC14[@]}" ps --status running --services | grep -xE 'api|worker' || true)
[ -z "$running" ] || { echo "error: still running on 14: $running" >&2; exit 1; }
"${DC14[@]}" ps -a api worker
for _ in $(seq 1 30); do
    sessions=$("${PSQL14[@]}" -Atc "SELECT count(*) FROM pg_stat_activity WHERE usename = 'orders_app'")
    [ "$sessions" = 0 ] && break
    sleep 1
done
if [ "$sessions" != 0 ]; then
    "${PSQL14[@]}" -c "SELECT pid, application_name, client_addr, state, query FROM pg_stat_activity WHERE usename = 'orders_app'" >&2
    echo "error: orders_app still has $sessions sessions on 14; stop those clients (rollback: ${DC14[*]} start api worker)" >&2
    exit 1
fi
echo "api/worker stopped on 14 at $(date -u +%H:%M:%S); no orders_app sessions"

printf '\n== %s ==\n' "Wait for replication lag to reach 0"
deadline=$((SECONDS + LAG_TIMEOUT))
while :; do
    lag=$("${PSQL14[@]}" -Atc "SELECT lag_bytes FROM ($LAG_SQL) l")
    echo "$(date -u +%H:%M:%S) lag_bytes=${lag:-<no slot>}"
    [ "$lag" = 0 ] && break
    if [ "$SECONDS" -ge "$deadline" ]; then
        echo "error: lag did not reach 0 within ${LAG_TIMEOUT}s (rollback: ${DC14[*]} start api worker)" >&2
        exit 1
    fi
    sleep 1
done
"${PSQL14[@]}" -c "$LAG_SQL"
"${PSQL18[@]}" -c "SELECT subname, worker_type, received_lsn, latest_end_lsn, latest_end_time
                   FROM pg_stat_subscription WHERE subname = '$SUBSCRIPTION'"

printf '\n== %s ==\n' "Compare row counts and highest keys"
src_counts=$("${PSQL14[@]}" -Atc "$COUNTS_SQL")
dst_counts=$("${PSQL18[@]}" -Atc "$COUNTS_SQL")
paste -d'|' <(echo "$src_counts") <(echo "$dst_counts" | cut -d'|' -f2-) \
    | awk -F'|' 'BEGIN { printf "%-12s %12s %12s %12s %12s\n", "table", "14 rows", "18 rows", "14 max key", "18 max key" }
                 { printf "%-12s %12s %12s %12s %12s\n", $1, $2, $4, $3, $5 }'
[ "$src_counts" = "$dst_counts" ] \
    || { echo "error: 14 and 18 differ; subscription left in place (rollback: ${DC14[*]} start api worker)" >&2; exit 1; }
echo "Counts and highest keys match"

printf '\n== %s ==\n' "Check audit events (no duplicates, status matches events)"
check_audit "14 at cutover" "${PSQL14[@]}"
check_audit "18 at cutover" "${PSQL18[@]}"

printf '\n== %s ==\n' "Resync identity sequences on 18"
seq_report="SELECT schemaname || '.' || sequencename AS sequence, last_value FROM pg_sequences
            WHERE schemaname = 'public' ORDER BY 1"
echo "Before:"
"${PSQL18[@]}" -c "$seq_report"
setval_sql=$(for t in "${IDENTITY_TABLES[@]}"; do
    printf "SELECT '%s' AS table_name, setval(pg_get_serial_sequence('public.%s', 'id'), max(id)) AS last_value FROM public.%s UNION ALL\n" "$t" "$t" "$t"
done)
"${PSQL18[@]}" -c "${setval_sql% UNION ALL}"
echo "After:"
"${PSQL18[@]}" -c "$seq_report"
behind=$("${PSQL18[@]}" -Atc "$(for t in "${IDENTITY_TABLES[@]}"; do
    printf "SELECT '%s' FROM public.%s HAVING max(id) > coalesce((SELECT last_value FROM pg_sequences WHERE schemaname = 'public' AND sequencename = '%s_id_seq'), 0) UNION ALL " "$t" "$t" "$t"
done | sed 's/ UNION ALL $//')")
[ -z "$behind" ] || { echo "error: sequences still behind max(id) for: $behind" >&2; exit 1; }

printf '\n== %s ==\n' "Drop the subscription, the 14 slot, publication and replication role"
"${PSQL18[@]}" -c "ALTER SUBSCRIPTION $SUBSCRIPTION DISABLE" -c "DROP SUBSCRIPTION $SUBSCRIPTION"
"${PSQL14[@]}" -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
                   WHERE slot_name = '$SUBSCRIPTION' OR slot_name LIKE 'pg\_%\_sync\_%'"
"${PSQL14[@]}" <<SQL
DROP PUBLICATION IF EXISTS $PUBLICATION;
SELECT 'DROP OWNED BY $REPL_ROLE' FROM pg_roles WHERE rolname = '$REPL_ROLE'
\gexec
DROP ROLE IF EXISTS $REPL_ROLE;
SQL
"${PSQL14[@]}" -c "SELECT count(*) AS replication_slots_left FROM pg_replication_slots"
docker network disconnect "${TARGET_PROJECT}_default" "$("${DC14[@]}" ps -q db)" 2>/dev/null || true
echo "14 data and volume left intact"

printf '\n== %s ==\n' "Start api/worker on 18"
[ "$("${PSQL18[@]}" -Atc "SELECT count(*) FROM pg_subscription")" = 0 ] \
    || { echo "error: a subscription still exists on 18; not starting writers there" >&2; exit 1; }
"${DC18[@]}" up -d --no-deps api worker
"${DC18[@]}" exec -T api sh -c 'echo "DATABASE_URL=$DATABASE_URL"' | sed -E 's#(://[^:]+:)[^@]*@#\1***@#'
for _ in $(seq 1 30); do
    health=$(curl -fsS "$TARGET_API/health" 2>/dev/null) && break
    sleep 1
done
echo "$TARGET_API/health: ${health:-unreachable}"
[[ "$health" == *'"postgres":"18.'* ]] || { echo "error: the 18 API is not serving PostgreSQL 18" >&2; exit 1; }

printf '\n== %s ==\n' "First insert on 18"
expected=$("${PSQL18[@]}" -Atc "SELECT max(id) + 1 FROM orders")
product=$("${PSQL18[@]}" -Atc "SELECT min(id) FROM products")
order=$(curl -fsS -X POST "$TARGET_API/orders" -H 'Content-Type: application/json' \
    -d "{\"customer_email\":\"customer1@example.test\",\"items\":[{\"product_id\":$product,\"quantity\":1}]}")
echo "POST /orders -> $order (expected id $expected)"
order_id=$(sed -E 's/.*"id":([0-9]+).*/\1/' <<<"$order")
[ "$order_id" = "$expected" ] || { echo "error: first order on 18 got id $order_id, expected $expected" >&2; exit 1; }
for _ in $(seq 1 30); do
    status=$("${PSQL18[@]}" -Atc "SELECT status FROM orders WHERE id = $order_id")
    [ "$status" = processed ] && break
    sleep 1
done
"${PSQL18[@]}" -c "SELECT id, status, processed_at FROM orders WHERE id = $order_id" \
               -c "SELECT id AS audit_row_id, order_id, event FROM order_audit WHERE order_id = $order_id ORDER BY id"
[ "$status" = processed ] || { echo "error: the worker on 18 did not process order $order_id" >&2; exit 1; }

printf '\n== %s ==\n' "Check audit events on 18 after cutover"
pending=$("${PSQL18[@]}" -Atc "SELECT count(*) FROM orders WHERE status = 'pending'")
echo "orders still pending on 18: $pending (the 18 worker drains orders left pending on 14)"
check_audit "18 after cutover" "${PSQL18[@]}"

echo
echo "Cutover complete: the app now writes to PostgreSQL 18 ($TARGET_PROJECT, $TARGET_API)."
echo "The 14 stack ($SOURCE_PROJECT) keeps its db and volume; its api/worker stay stopped."
