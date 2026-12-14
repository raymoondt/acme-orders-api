#!/usr/bin/env bash
# Show logical replication progress from the 14 publisher to the 18 subscriber:
# per-table sync state, subscription workers and publisher-side lag.
#
#   scripts/pg18-replication-status.sh
#   REVERSE=1 scripts/pg18-replication-status.sh   # 18 -> 14 after a REVERSE_REPLICATION=1 cutover
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/pg18-env.sh

if [ "${REVERSE:-0}" = 1 ]; then
    echo "== 14 subscriber: pg_stat_subscription ($REV_SUBSCRIPTION, 18 -> 14) =="
    "${PSQL14[@]}" -c "SELECT subname, pid IS NOT NULL AS worker_running, received_lsn, latest_end_lsn,
                               last_msg_receipt_time
                        FROM pg_stat_subscription WHERE subname = '$REV_SUBSCRIPTION'"
    echo "== 18 publisher: replication slot lag =="
    "${PSQL18[@]}" -c "$REV_LAG_SQL"
    exit 0
fi

echo "== 18 subscriber: table sync state (r = ready, d = copying, s/f = finishing) =="
"${PSQL18[@]}" -c "SELECT srrelid::regclass AS table_name, srsubstate AS state, srsublsn AS lsn
                    FROM pg_subscription_rel r JOIN pg_subscription s ON s.oid = r.srsubid
                    WHERE s.subname = '$SUBSCRIPTION' ORDER BY 1"
echo "== 18 subscriber: pg_stat_subscription =="
"${PSQL18[@]}" -c "SELECT subname, worker_type, relid::regclass AS table_name, received_lsn, latest_end_lsn,
                           last_msg_receipt_time
                    FROM pg_stat_subscription WHERE subname = '$SUBSCRIPTION' ORDER BY worker_type, relid"
echo "== 14 publisher: replication slot lag =="
"${PSQL14[@]}" -c "$LAG_SQL"
