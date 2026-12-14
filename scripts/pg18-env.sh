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

# Row count and highest key per replicated table, comparable across both sides.
COUNTS_SQL=$(for t in "${REPLICATED_TABLES[@]}"; do
    if [[ " ${IDENTITY_TABLES[*]} " == *" $t "* ]]; then key="max(id)"; else key="max(order_id)"; fi
    printf "SELECT '%s' AS table_name, count(*) AS row_count, %s AS max_key FROM public.%s UNION ALL\n" "$t" "$key" "$t"
done)
COUNTS_SQL="${COUNTS_SQL% UNION ALL} ORDER BY 1"

# Both lookup functions must pin search_path: replication and 17+ maintenance
# workers run index expressions with an empty/restricted search_path.
UNPINNED_LOOKUP_SQL="SELECT 2 - count(*) FILTER (WHERE EXISTS (
        SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%'))
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN ('email_lookup_key', 'customer_lookup_key')"
