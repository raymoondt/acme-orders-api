#!/usr/bin/env bash
# Benchmark the sales report (app.reporting.sales_by_region) on one Compose
# stack: ANALYZE, then RUNS runs of CALLS calls each through the app's own
# driver and SQL. Per call it records the wall-clock time and the statement's
# execution time from pg_stat_statements (total_exec_time delta read on a
# separate monitor connection after every call).
#
#   COMPOSE_PROJECT_NAME=acme-pg18 scripts/report-bench.sh > /tmp/pg18.txt
#
# MODE=fresh (default) opens one connection per call, like the API and
# capture-baseline.sh REPORT_VIA=app; MODE=reuse keeps one connection for the
# run. RUNS (3), CALLS (50), REPORT_DAYS (45). RAW_OUT=<file> keeps per-call
# rows as JSON lines. Set POSTGRES_IMAGE/PGDATA_* like docker compose needs.
# The report runs as orders_app; resetting and reading pg_stat_statements
# needs the postgres role (MONITOR_URL; by default built from the db
# container's POSTGRES_PASSWORD).
set -euo pipefail

cd "$(dirname "$0")/.."

RUNS=${RUNS:-3}
CALLS=${CALLS:-50}
REPORT_DAYS=${REPORT_DAYS:-45}
MODE=${MODE:-fresh}
RAW_OUT=${RAW_OUT:-/dev/null}

docker compose exec -T db psql -X -q -U postgres -d orders -v ON_ERROR_STOP=1 -c "ANALYZE"
MONITOR_URL=${MONITOR_URL:-postgresql://postgres:$(docker compose exec -T db printenv POSTGRES_PASSWORD)@db:5432/orders}

docker compose run --rm --no-deps -T \
    -e RUNS="$RUNS" -e CALLS="$CALLS" -e REPORT_DAYS="$REPORT_DAYS" -e MODE="$MODE" -e MONITOR_URL="$MONITOR_URL" \
    api python - <<'PY' | tee >(grep '^{' >"$RAW_OUT") | grep -v '^{'
import hashlib, json, os, statistics, time
import psycopg
from psycopg.rows import dict_row
from app.db import connect
from app.reporting import sales_by_region

runs, calls, days, mode = (int(os.environ["RUNS"]), int(os.environ["CALLS"]),
                           int(os.environ["REPORT_DAYS"]), os.environ["MODE"])
STAT_SQL = """SELECT coalesce(sum(total_exec_time), 0) AS t, coalesce(sum(calls), 0) AS c
              FROM pg_stat_statements
              WHERE query LIKE '%JOIN order_items oi ON oi.order_id = o.id%'
                AND query LIKE '%make_interval(days =>%'
                AND query NOT ILIKE '%FROM pg_stat_statements%'"""

def pct(xs, p):
    xs = sorted(xs)
    k = (len(xs) - 1) * p / 100
    lo, hi = int(k), min(int(k) + 1, len(xs) - 1)
    return xs[lo] + (xs[hi] - xs[lo]) * (k - lo)

def summary(xs):
    return (f"median {statistics.median(xs):7.3f}  p95 {pct(xs, 95):7.3f}  "
            f"min {min(xs):7.3f}  max {max(xs):7.3f}  IQR {pct(xs, 75) - pct(xs, 25):6.3f}")

monitor = psycopg.connect(os.environ["MONITOR_URL"], row_factory=dict_row, autocommit=True)
version = monitor.execute("SHOW server_version").fetchone()["server_version"]
print(f"server {version}; mode {mode}; {runs} runs x {calls} calls; report window {days} days")
checksums, all_exec, all_wall, run_medians = set(), [], [], []
for run in range(1, runs + 1):
    monitor.execute("SELECT pg_stat_statements_reset()")
    reused = connect() if mode == "reuse" else None
    exec_ms, wall_ms = [], []
    for i in range(calls):
        before = monitor.execute(STAT_SQL).fetchone()
        t0 = time.perf_counter()
        if reused is None:
            with connect() as conn:
                rows = sales_by_region(conn, days)
        else:
            rows = sales_by_region(reused, days)
            reused.commit()
        wall = (time.perf_counter() - t0) * 1000
        after = monitor.execute(STAT_SQL).fetchone()
        assert after["c"] - before["c"] == 1, "expected exactly one report execution per call"
        ex = after["t"] - before["t"]
        checksums.add(hashlib.md5(json.dumps(rows, default=str, sort_keys=True).encode()).hexdigest())
        exec_ms.append(ex); wall_ms.append(wall)
        print(json.dumps({"server": version, "mode": mode, "run": run, "call": i + 1,
                          "exec_ms": round(ex, 4), "wall_ms": round(wall, 4)}))
    if reused is not None:
        reused.close()
    run_medians.append(statistics.median(exec_ms))
    print(f"run {run} exec ms: {summary(exec_ms)}")
    print(f"run {run} wall ms: {summary(wall_ms)}")
    all_exec += exec_ms; all_wall += wall_ms
print(f"all  exec ms: {summary(all_exec)}")
print(f"all  wall ms: {summary(all_wall)}")
print(f"run-to-run spread of median exec ms: {min(run_medians):.3f} .. {max(run_medians):.3f}")
print(f"result groups per call: {len(rows)}")
print(f"result checksum: {' '.join(sorted(checksums))}")
PY
