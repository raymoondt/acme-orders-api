# Shared settings for the PostgreSQL 14 -> 18 logical replication scripts.
# Sourced by pg18-replicate-setup.sh, pg18-replication-status.sh and
# pg18-cutover.sh; not meant to be run directly.
#
# The 14 source and the 18 target are separate Compose projects with their
# own volumes (<project>_pgdata on 14, <project>_pgdata18 on 18). The 14 volume
# is never mounted in an 18 server.

SOURCE_PROJECT=${SOURCE_PROJECT:-acme-pg14}
TARGET_PROJECT=${TARGET_PROJECT:-acme-pg18}
SOURCE_API_PORT=${SOURCE_API_PORT:-8000}
TARGET_API_PORT=${TARGET_API_PORT:-8001}

PUBLICATION=orders_pub
SUBSCRIPTION=orders_sub
REPL_ROLE=orders_repl
# Name the 18 server uses to reach the 14 server on the target project's network.
PUBLISHER_HOST=pg14-publisher
# Reverse replication 18 -> 14 (rollback path after cutover): publication on 18,
# subscription on 14, and the name the 14 server uses to reach the 18 server on
# the source project's network.
REV_PUBLICATION=orders_rev_pub
REV_SUBSCRIPTION=orders_rev_sub
REV_PUBLISHER_HOST=pg18-publisher

REPLICATED_TABLES=(customers products orders order_items order_audit)
IDENTITY_TABLES=(customers products orders order_audit)

if [ "$SOURCE_PROJECT" = "$TARGET_PROJECT" ]; then
    echo "error: SOURCE_PROJECT and TARGET_PROJECT must differ" >&2
    exit 1
fi

DC14=(env POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data
      API_PORT="$SOURCE_API_PORT" docker compose -p "$SOURCE_PROJECT")
DC18=(env POSTGRES_IMAGE=postgres:18 PGDATA_VOLUME=pgdata18 PGDATA_MOUNT=/var/lib/postgresql
      API_PORT="$TARGET_API_PORT" docker compose -p "$TARGET_PROJECT")
PSQL14=("${DC14[@]}" exec -T db psql -X -q -U postgres -d orders -v ON_ERROR_STOP=1 -P pager=off)
PSQL18=("${DC18[@]}" exec -T db psql -X -q -U postgres -d orders -v ON_ERROR_STOP=1 -P pager=off)

TABLE_LIST=$(printf 'public.%s, ' "${REPLICATED_TABLES[@]}")
TABLE_LIST=${TABLE_LIST%, }

# Publisher-side lag: WAL written on 14 that the subscriber has not confirmed.
LAG_SQL="SELECT slot_name, active, pg_current_wal_lsn() AS current_lsn, confirmed_flush_lsn,
                pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) AS lag_bytes
         FROM pg_replication_slots WHERE slot_name = '$SUBSCRIPTION'"
# Same on 18 for the reverse slot (WAL written on 18 that 14 has not confirmed).
REV_LAG_SQL="SELECT slot_name, active, pg_current_wal_lsn() AS current_lsn, confirmed_flush_lsn,
                pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) AS lag_bytes
         FROM pg_replication_slots WHERE slot_name = '$REV_SUBSCRIPTION'"

# Row count and highest key per replicated table, comparable across both sides.
COUNTS_SQL=$(for t in "${REPLICATED_TABLES[@]}"; do
    if [[ " ${IDENTITY_TABLES[*]} " == *" $t "* ]]; then key="max(id)"; else key="max(order_id)"; fi
    printf "SELECT '%s' AS table_name, count(*) AS row_count, %s AS max_key FROM public.%s UNION ALL\n" "$t" "$key" "$t"
done)
COUNTS_SQL="${COUNTS_SQL% UNION ALL} ORDER BY 1"

# Per-table checksum of every row rendered as text, in a session pinned to the
# same TimeZone/DateStyle as scripts/capture-baseline.sh. Run with psql -At
# after SET_CHECKSUM_SESSION.
SET_CHECKSUM_SESSION="SET TimeZone = 'UTC'; SET DateStyle = 'ISO, YMD'; SET IntervalStyle = 'postgres'; SET extra_float_digits = 1;"
CHECKSUM_SQL="SELECT 'customers' AS table_name, md5(string_agg(t::text, ',' ORDER BY id)) AS checksum FROM public.customers t
    UNION ALL SELECT 'order_audit', md5(string_agg(t::text, ',' ORDER BY id)) FROM public.order_audit t
    UNION ALL SELECT 'order_items', md5(string_agg(t::text, ',' ORDER BY order_id, product_id)) FROM public.order_items t
    UNION ALL SELECT 'orders', md5(string_agg(t::text, ',' ORDER BY id)) FROM public.orders t
    UNION ALL SELECT 'products', md5(string_agg(t::text, ',' ORDER BY id)) FROM public.products t"

# Product searches compared between 14 and 18 (same SQL as GET /products).
SEARCH_TERMS=("ceramic travel mug" "canvas tote" "notebook" "fountain pen" "desk lamp" "cork tray" "mug")
SEARCH_SQL=$(for q in "${SEARCH_TERMS[@]}"; do
    printf "SELECT '%s' AS q, string_agg(id || ':' || sku || ':' || round(sim::numeric, 6), ' ' ORDER BY sim DESC, id) AS results
    FROM (SELECT id, sku, similarity(name, '%s') AS sim FROM public.products WHERE name %% '%s'
          ORDER BY similarity(name, '%s') DESC, id LIMIT 20) r UNION ALL\n" "$q" "$q" "$q" "$q"
done)
SEARCH_SQL="${SEARCH_SQL% UNION ALL}"

# Audit invariants, each expected to be 0: one 'created' and at most one
# 'processed' event per order, and orders.status = 'processed' exactly when a
# 'processed' event exists (the worker updates both in one statement).
AUDIT_CHECK_SQL="SELECT 'duplicate_created' AS check_name, count(*) AS violations FROM (
        SELECT order_id FROM order_audit WHERE event = 'created' GROUP BY order_id HAVING count(*) > 1) d
    UNION ALL SELECT 'duplicate_processed', count(*) FROM (
        SELECT order_id FROM order_audit WHERE event = 'processed' GROUP BY order_id HAVING count(*) > 1) d
    UNION ALL SELECT 'order_without_created', count(*) FROM orders o
        WHERE NOT EXISTS (SELECT 1 FROM order_audit a WHERE a.order_id = o.id AND a.event = 'created')
    UNION ALL SELECT 'processed_without_event', count(*) FROM orders o WHERE o.status = 'processed'
        AND NOT EXISTS (SELECT 1 FROM order_audit a WHERE a.order_id = o.id AND a.event = 'processed')
    UNION ALL SELECT 'event_without_processed', count(*) FROM orders o WHERE o.status <> 'processed'
        AND EXISTS (SELECT 1 FROM order_audit a WHERE a.order_id = o.id AND a.event = 'processed')"
AUDIT_TOTALS_SQL="SELECT (SELECT count(*) FROM orders) AS orders,
        (SELECT count(*) FROM orders WHERE status = 'processed') AS orders_processed,
        count(*) FILTER (WHERE event = 'created') AS created_events,
        count(*) FILTER (WHERE event = 'processed') AS processed_events,
        count(*) AS audit_rows
    FROM order_audit"

# Both lookup functions must pin search_path: replication and 17+ maintenance
# workers run index expressions with an empty/restricted search_path.
UNPINNED_LOOKUP_SQL="SELECT 2 - count(*) FILTER (WHERE EXISTS (
        SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%'))
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN ('email_lookup_key', 'customer_lookup_key')"
