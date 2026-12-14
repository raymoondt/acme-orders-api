#!/usr/bin/env bash
# Cut writes over from the PostgreSQL 14 publisher to the 18 subscriber set up
# by scripts/pg18-replicate-setup.sh:
#   1. stop api/worker on 14 and confirm no application sessions remain,
#   2. wait until the subscriber has confirmed all 14 WAL (lag 0),
#   3. compare row counts, highest keys and per-table checksums,
#   4. resync the identity sequences on 18 (logical replication does not carry them),
#   5. drop the subscription, its slot on 14, the publication and the replication role,
#      and REINDEX customers_lookup_key_idx on 18,
#   6. start api/worker on 18, check the first insert and product search parity.
# Audit invariants (no duplicate created/processed events, orders.status matches
# the events) are checked on both sides at cutover and on 18 afterwards. The
# write freeze (14 writers stopped -> first write on 18) is timed.
#
#   scripts/pg18-cutover.sh
#
# PARITY_DIR=<dir> also runs scripts/capture-baseline.sh on both sides while
# writes are frozen (after step 5, before step 6), writes pg14.md and pg18.md
# there, requires identical row counts, checksums and report results, and prints
# the sales report statistics side by side, flagging every metric that is
# higher on 18. The capture runs inside the write freeze; its duration is
# printed separately.
#
# REVERSE_REPLICATION=1 runs scripts/pg18-reverse-setup.sh after step 5, before
# step 6, so 18 -> 14 replication keeps 14 current and scripts/pg18-rollback.sh
# can move writes back after cutover. Its duration is printed separately.
#
# The 14 volume and its data stay intact. Until step 6, rolling back is
# `docker compose -p <source project> start api worker` (see docs/pg18-logical-replication.md).
# LAG_TIMEOUT (seconds, default 120) can be overridden.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

LAG_TIMEOUT=${LAG_TIMEOUT:-120}
TARGET_API="http://127.0.0.1:$TARGET_API_PORT"
PARITY_DIR=${PARITY_DIR:-}
REVERSE_REPLICATION=${REVERSE_REPLICATION:-0}
capture_seconds=0
reverse_seconds=0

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
freeze_start=$(date +%s.%N)
echo "write freeze starts at $(date -u -d "@$freeze_start" +%H:%M:%S.%3N)"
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
echo "lag reached 0 at $(date -u +%H:%M:%S.%3N)"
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

printf '\n== %s ==\n' "Compare per-table checksums"
src_sums=$("${PSQL14[@]}" -At -c "$SET_CHECKSUM_SESSION" -c "$CHECKSUM_SQL ORDER BY 1")
dst_sums=$("${PSQL18[@]}" -At -c "$SET_CHECKSUM_SESSION" -c "$CHECKSUM_SQL ORDER BY 1")
paste -d'|' <(echo "$src_sums") <(echo "$dst_sums" | cut -d'|' -f2) \
    | awk -F'|' 'BEGIN { printf "%-12s %-32s %-32s\n", "table", "14 checksum", "18 checksum" }
                 { printf "%-12s %-32s %-32s %s\n", $1, $2, $3, ($2 == $3 ? "" : "DIFFERS") }'
[ "$src_sums" = "$dst_sums" ] \
    || { echo "error: checksums differ; subscription left in place (rollback: ${DC14[*]} start api worker)" >&2; exit 1; }
echo "Checksums match"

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

printf '\n== %s ==\n' "REINDEX the expression index on 18"
"${PSQL18[@]}" -c "REINDEX INDEX public.customers_lookup_key_idx" \
               -c "SELECT indexrelid::regclass AS index, indisvalid, indisready FROM pg_index
                   WHERE indexrelid = 'public.customers_lookup_key_idx'::regclass"
echo "REINDEX INDEX public.customers_lookup_key_idx succeeded on 18"

if [ -n "$PARITY_DIR" ]; then
    printf '\n== %s ==\n' "Parity capture while writes are frozen ($PARITY_DIR)"
    mkdir -p "$PARITY_DIR"
    capture_start=$SECONDS
    env POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
        COMPOSE_PROJECT_NAME=$SOURCE_PROJECT WAIT_FOR_WORKER=0 REPORT_VIA=app scripts/capture-baseline.sh >"$PARITY_DIR/pg14.md"
    env POSTGRES_IMAGE=postgres:18 PGDATA_VOLUME=pgdata18 PGDATA_MOUNT=/var/lib/postgresql \
        COMPOSE_PROJECT_NAME=$TARGET_PROJECT WAIT_FOR_WORKER=0 REPORT_VIA=app scripts/capture-baseline.sh >"$PARITY_DIR/pg18.md"
    capture_seconds=$((SECONDS - capture_start))
    for section in "Row counts" "Per-table checksums" "Identity sequences"; do
        src=$(awk -v s="### $section" 'index($0, s) == 1 { on = 1; next } /^### / { on = 0 } on' "$PARITY_DIR/pg14.md")
        dst=$(awk -v s="### $section" 'index($0, s) == 1 { on = 1; next } /^### / { on = 0 } on' "$PARITY_DIR/pg18.md")
        if [ "$src" = "$dst" ]; then echo "$section: identical"; else echo "$section: DIFFERS"; fi
        if [ "$section" != "Identity sequences" ] && [ "$src" != "$dst" ]; then
            diff <(echo "$src") <(echo "$dst") >&2 || true
            echo "error: $section differ between the 14 and 18 captures; writers not started on 18" >&2
            exit 1
        fi
    done
    src_report=$(grep -E '^(result groups per call|result checksum):' "$PARITY_DIR/pg14.md")
    dst_report=$(grep -E '^(result groups per call|result checksum):' "$PARITY_DIR/pg18.md")
    echo "sales report 14: $(echo $src_report)"
    echo "sales report 18: $(echo $dst_report)"
    [ "$src_report" = "$dst_report" ] || { echo "error: sales report results differ; writers not started on 18" >&2; exit 1; }
    report_stats="SELECT calls, rows, round(mean_exec_time::numeric, 3), shared_blks_hit, shared_blks_read,
                         round(blk_read_time::numeric, 3), round(blk_write_time::numeric, 3)
                  FROM ($(sed 's/;[[:space:]]*$//' db/report-baseline.sql)) s LIMIT 1"
    paste -d'|' <("${PSQL14[@]}" -At -c "$report_stats" | tr '|' '\n') <("${PSQL18[@]}" -At -c "$report_stats" | tr '|' '\n') \
        | awk -F'|' 'BEGIN { split("calls rows mean_exec_time_ms shared_blks_hit shared_blks_read blk_read_time_ms blk_write_time_ms", n, " ")
                             printf "%-18s %14s %14s %9s\n", "metric", "14", "18", "18 vs 14" }
                     { d = ($1 == 0) ? (($2 == 0) ? "0%" : "+inf") : sprintf("%+.1f%%", ($2 - $1) * 100 / $1)
                       flag = (NR > 2 && $2 + 0 > $1 + 0) ? "REGRESSION" : ""
                       printf "%-18s %14s %14s %9s %s\n", n[NR], $1, $2, d, flag }'
    echo "parity capture took ${capture_seconds}s (inside the write freeze)"
fi

if [ "$REVERSE_REPLICATION" = 1 ]; then
    reverse_start=$SECONDS
    scripts/pg18-reverse-setup.sh
    reverse_seconds=$((SECONDS - reverse_start))
fi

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
audit_max=$("${PSQL18[@]}" -Atc "SELECT max(id) FROM order_audit")
order=$(curl -fsS -X POST "$TARGET_API/orders" -H 'Content-Type: application/json' \
    -d "{\"customer_email\":\"customer1@example.test\",\"items\":[{\"product_id\":$product,\"quantity\":1}]}")
freeze_end=$(date +%s.%N)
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
[ "$("${PSQL18[@]}" -Atc "SELECT count(*) FROM order_audit WHERE order_id = $order_id AND id > $audit_max")" = 2 ] \
    || { echo "error: order_audit rows for order $order_id did not get ids above the copied max $audit_max" >&2; exit 1; }
echo "order_audit ids for order $order_id are above the copied max ($audit_max)"

printf '\n== %s ==\n' "Write freeze"
awk -v s="$freeze_start" -v e="$freeze_end" -v c="$capture_seconds" -v r="$reverse_seconds" 'BEGIN {
    printf "writes stopped on 14 -> first write on 18: %.1f s\n", e - s
    if (c > 0) printf "of which parity capture: %d s; without it: %.1f s\n", c, e - s - c
    if (r > 0) printf "of which reverse replication setup: %d s\n", r }'

printf '\n== %s ==\n' "Product search parity (same SQL as GET /products)"
src_search=$("${PSQL14[@]}" -At -c "$SEARCH_SQL")
dst_search=$("${PSQL18[@]}" -At -c "$SEARCH_SQL")
paste -d'|' <(echo "$src_search") <(echo "$dst_search" | cut -d'|' -f2) \
    | awk -F'|' '{ printf "%-20s 14: %-40s 18: %-40s %s\n", $1, $2, $3, ($2 == $3 ? "same" : "DIFFERS") }'
[ "$src_search" = "$dst_search" ] || { echo "error: product search results differ between 14 and 18" >&2; exit 1; }
api_ids=$(curl -fsS -G --data-urlencode "q=${SEARCH_TERMS[0]}" "$TARGET_API/products" | python3 -c 'import json,sys; print(" ".join(str(p["id"]) for p in json.load(sys.stdin)))')
sql_ids=$(echo "$src_search" | head -1 | cut -d'|' -f2 | tr ' ' '\n' | cut -d: -f1 | paste -sd' ')
echo "GET /products?q=${SEARCH_TERMS[0]} on 18: [$api_ids]; 14 SQL: [$sql_ids]"
[ "$api_ids" = "$sql_ids" ] || { echo "error: the 18 API search differs from 14" >&2; exit 1; }

printf '\n== %s ==\n' "Check audit events on 18 after cutover"
pending=$("${PSQL18[@]}" -Atc "SELECT count(*) FROM orders WHERE status = 'pending'")
echo "orders still pending on 18: $pending (the 18 worker drains orders left pending on 14)"
check_audit "18 after cutover" "${PSQL18[@]}"

echo
echo "Cutover complete: the app now writes to PostgreSQL 18 ($TARGET_PROJECT, $TARGET_API)."
echo "The 14 stack ($SOURCE_PROJECT) keeps its db and volume; its api/worker stay stopped."
if [ "$REVERSE_REPLICATION" = 1 ]; then
    echo "Reverse replication 18 -> 14 is active ($REV_SUBSCRIPTION on 14); roll back with scripts/pg18-rollback.sh."
fi
