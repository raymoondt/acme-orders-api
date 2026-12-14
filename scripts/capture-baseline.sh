#!/usr/bin/env bash
# Capture the reference state of the orders database (row counts, checksums,
# sequences, extensions, ACLs, verifier type, sales report statistics) as
# Markdown on stdout. Run against a seeded stack; rerun unchanged on the
# upgraded server to compare.
#
#   scripts/capture-baseline.sh > /tmp/baseline.md
#
# Honours COMPOSE_PROJECT_NAME / API_PORT like docker compose does.
# REPORT_DAYS (default 45) and WARMUP_CALLS (default 5) follow the README.
# WAIT_FOR_WORKER=0 captures a frozen database as is (pending orders allowed),
# e.g. a source whose api/worker were stopped at cutover.
# REPORT_VIA=app makes the warm-up calls without a running API: a one-off api
# container calls app.reporting.sales_by_region, one connection per call, the
# same SQL and driver the API uses.
set -euo pipefail

cd "$(dirname "$0")/.."

REPORT_DAYS=${REPORT_DAYS:-45}
WARMUP_CALLS=${WARMUP_CALLS:-5}
WAIT_FOR_WORKER=${WAIT_FOR_WORKER:-1}
REPORT_VIA=${REPORT_VIA:-api}
API_BASE_URL=${API_BASE_URL:-http://127.0.0.1:${API_PORT:-8000}}

psql_admin() {
    docker compose exec -T db psql -X -q -U postgres -d orders -v ON_ERROR_STOP=1 -P pager=off "$@"
}

section() {
    printf '\n### %s\n\n' "$1"
    printf '```\n'
    cat
    printf '```\n'
}

# The worker keeps writing until every seeded order is processed; wait for it
# so the checksums describe a quiescent dataset.
for _ in $(seq 1 120); do
    pending=$(psql_admin -Atc "SELECT count(*) FROM orders WHERE status = 'pending'")
    [ "$pending" = 0 ] || [ "$WAIT_FOR_WORKER" = 0 ] && break
    sleep 1
done
if [ "$pending" != 0 ] && [ "$WAIT_FOR_WORKER" != 0 ]; then
    echo "error: $pending orders still pending; is the worker running?" >&2
    exit 1
fi

echo "## Captured $(date -u +%Y-%m-%dT%H:%M:%SZ)"

psql_admin -c "SELECT current_setting('server_version') AS server_version,
                      current_setting('server_version_num') AS server_version_num" \
           -c "SELECT version()" | section "Server version"

psql_admin <<'SQL' | section "Row counts"
SELECT table_name, row_count FROM (
    SELECT 1 AS ord, 'customers' AS table_name, count(*) AS row_count FROM customers
    UNION ALL SELECT 2, 'products', count(*) FROM products
    UNION ALL SELECT 3, 'orders', count(*) FROM orders
    UNION ALL SELECT 4, 'order_items', count(*) FROM order_items
    UNION ALL SELECT 5, 'order_audit', count(*) FROM order_audit
) t ORDER BY ord;
SELECT status, count(*) FROM orders GROUP BY status ORDER BY status;
SELECT event, count(*) FROM order_audit GROUP BY event ORDER BY event;
SQL

# Fixed session settings so row-to-text rendering is identical on both servers.
psql_admin <<'SQL' | section "Per-table checksums (md5 of rows as text, UTC, ISO dates)"
SET TimeZone = 'UTC';
SET DateStyle = 'ISO, YMD';
SET IntervalStyle = 'postgres';
SET extra_float_digits = 1;
-- Fixed output order: the UNION ALL branches may run in parallel and return in any order.
SELECT table_name, checksum FROM (
    SELECT 1 AS ord, 'customers' AS table_name, md5(string_agg(t::text, ',' ORDER BY id)) AS checksum FROM customers t
    UNION ALL SELECT 2, 'products', md5(string_agg(t::text, ',' ORDER BY id)) FROM products t
    UNION ALL SELECT 3, 'orders', md5(string_agg(t::text, ',' ORDER BY id)) FROM orders t
    UNION ALL SELECT 4, 'order_items', md5(string_agg(t::text, ',' ORDER BY order_id, product_id)) FROM order_items t
    UNION ALL SELECT 5, 'order_audit', md5(string_agg(t::text, ',' ORDER BY order_id, event, recorded_at)) FROM order_audit t
) c ORDER BY ord;
SQL

# Read from pg_sequences rather than nextval() so the capture consumes nothing.
psql_admin <<'SQL' | section "Identity sequences (next value without consuming it)"
SELECT tbl AS table_name, s.sequencename, s.last_value,
       coalesce(s.last_value + s.increment_by, s.start_value) AS next_value, m.max_id
FROM (VALUES ('customers', pg_get_serial_sequence('customers', 'id'), (SELECT max(id) FROM customers)),
             ('products', pg_get_serial_sequence('products', 'id'), (SELECT max(id) FROM products)),
             ('orders', pg_get_serial_sequence('orders', 'id'), (SELECT max(id) FROM orders)),
             ('order_audit', pg_get_serial_sequence('order_audit', 'id'), (SELECT max(id) FROM order_audit))) m(tbl, seq, max_id)
JOIN pg_sequences s ON format('%I.%I', s.schemaname, s.sequencename) = m.seq
ORDER BY tbl;
SQL

psql_admin -c "SELECT name, installed_version, default_version
               FROM pg_available_extensions
               WHERE name IN ('pg_trgm', 'pg_stat_statements') ORDER BY name" \
    | section "Extensions"

psql_admin -c '\dn+ public' | section "Schema public ACLs (\\dn+ public)"

psql_admin -c "SELECT rolname, left(rolpassword, 3) AS verifier_prefix,
                      CASE WHEN rolpassword LIKE 'md5%' THEN 'md5'
                           WHEN rolpassword LIKE 'SCRAM-SHA-256$%' THEN 'scram-sha-256'
                           ELSE 'other/none' END AS verifier_type
               FROM pg_authid WHERE rolname = 'orders_app'" \
           -c "SELECT current_setting('password_encryption') AS password_encryption" \
           -c "SELECT type, database, user_name, address, auth_method FROM pg_hba_file_rules ORDER BY line_number" \
    | section "orders_app password verifier type and HBA (hash never printed)"

report_json=$(mktemp)
trap 'rm -f "$report_json"' EXIT

# Reset statement stats so calls/rows reflect exactly the warm-up calls.
psql_admin -Atc "SELECT pg_stat_statements_reset()" >/dev/null
if [ "$REPORT_VIA" = app ]; then
    docker compose run --rm --no-deps -T api python -c "
import json
from app.db import connect
from app.reporting import sales_by_region
for _ in range($WARMUP_CALLS):
    with connect() as conn:
        rows = sales_by_region(conn, $REPORT_DAYS)
print(json.dumps(rows, default=str))" >"$report_json"
else
    for _ in $(seq 1 "$WARMUP_CALLS"); do
        curl -fsS "$API_BASE_URL/reports/sales?days=$REPORT_DAYS" -o "$report_json"
    done
fi

# db/report-baseline.sql reads blk_*_time on 14 and shared_blk_*_time on 17+
# under the same column names (see docs/upgrade-traps.md).
{
    echo "seed: $(psql_admin -Atc "SELECT count(*) FROM orders") orders; report window: $REPORT_DAYS days; warm-up calls: $WARMUP_CALLS (via $REPORT_VIA)"
    echo "result groups per call: $(python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' <"$report_json")"
    echo "result checksum: $(python3 -c 'import hashlib,json,sys; print(hashlib.md5(json.dumps(json.load(sys.stdin), sort_keys=True).encode()).hexdigest())' <"$report_json")"
    psql_admin -x <db/report-baseline.sql
} | section "Sales report (pg_stat_statements via db/report-baseline.sql)"
