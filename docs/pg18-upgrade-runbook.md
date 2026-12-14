# PostgreSQL 14 → 18 upgrade and rollback runbook

Plan step s4.3. Route: logical replication 14 → 18 with a write cutover. **Rollback after cutover uses reverse logical replication 18 → 14 (option a)**, set up during the cutover before 18 takes writes, so the 14 volume stays current. Both rollbacks (before and after cutover) were exercised in rehearsal; see [Rehearsal evidence](#rehearsal-evidence).

This runbook is the order of operations. What each script checks, and why, is in [pg18-logical-replication.md](pg18-logical-replication.md); the parity rehearsal is in [pg18-rehearsal.md](pg18-rehearsal.md).

| Script | Role in this runbook |
| --- | --- |
| [`scripts/pg18-replicate-setup.sh`](../scripts/pg18-replicate-setup.sh) | Step 2: 18 target, initial copy, forward subscription `orders_sub` |
| [`scripts/pg18-replication-status.sh`](../scripts/pg18-replication-status.sh) | Step 3: catch-up monitoring (`REVERSE=1` for the 18 → 14 subscription after cutover) |
| [`scripts/pg18-cutover.sh`](../scripts/pg18-cutover.sh) | Step 4: freeze, parity gate, forward cleanup, reverse replication (`REVERSE_REPLICATION=1`), writers on 18 |
| [`scripts/pg18-reverse-setup.sh`](../scripts/pg18-reverse-setup.sh) | Called by the cutover: publication `orders_rev_pub` on 18, subscription `orders_rev_sub` on 14 (`copy_data = false`) |
| [`scripts/pg18-rollback.sh`](../scripts/pg18-rollback.sh) | Rollback after cutover: writers back on the 14 volume |
| [`scripts/capture-baseline.sh`](../scripts/capture-baseline.sh) | Precondition 2 and the parity capture at the freeze |

Names, projects and ports are in [`scripts/pg18-env.sh`](../scripts/pg18-env.sh): source `acme-pg14` (volume `acme-pg14_pgdata`, API :8000), target `acme-pg18` (volume `acme-pg18_pgdata18`, API :8001). Outside Compose, "writers on 14/18" means where the API and worker `DATABASE_URL` points. If the 14 stack runs in another Compose project (for example the default project `acme-orders-api`, volume `acme-orders-api_pgdata`), export `SOURCE_PROJECT=<project>` for every script and use `-p <project>` in the 14 commands below; the s5.1 cutover ran this way.

## Preconditions

Do not start until all three hold.

1. **Phase 3 merged.** The 14 schema must carry `003_lookup_search_path.sql` and `004_order_audit_pk.sql`; setup refuses to start otherwise (replica identity, pinned `search_path`).
2. **Baseline captured** on 14 and kept with the change record:
   ```sh
   COMPOSE_PROJECT_NAME=acme-pg14 POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
     scripts/capture-baseline.sh > pg14-start.md
   ```
3. **No migrations pending, and none until cleanup.** DDL is not replicated, in either direction. Every file in `db/migrations` must be in `schema_migrations` on 14:
   ```sh
   ls db/migrations
   POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 \
     exec -T db psql -X -U postgres -d orders -Atc "SELECT string_agg(version, ' ' ORDER BY version) FROM schema_migrations"
   ```
   Merge freeze on `db/migrations` until [Cleanup](#cleanup) is done. Don't run `docker compose up` for either project while any subscription exists (it starts `migrate`).

## Upgrade, in order

```sh
# 1. 14 source running (skip if it already is)
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
  docker compose -p acme-pg14 up -d --build

# 2. Replication setup: the app keeps writing to 14 throughout
scripts/pg18-replicate-setup.sh

# 3. Catch-up monitoring: repeat until every table is `r` and lag_bytes stays near 0
scripts/pg18-replication-status.sh

# 4. Cutover with reverse replication (write freeze starts here)
REVERSE_REPLICATION=1 PARITY_DIR=./parity scripts/pg18-cutover.sh

# 5. Integration suite against 18
docker compose -p acme-pg18 exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q

# 6. Reverse replication healthy (18 writes are reaching 14); repeat during the decision window
REVERSE=1 scripts/pg18-replication-status.sh
```

Go/no-go before step 4: step 3 shows all five tables `r` and the slot `orders_sub` active. Every gate in step 4 stops the script **before** 18 takes writes, and the failure leaves the subscription in place (rollback is then the [before-cutover](#before-cutover) path).

### Write freeze

| | Measured | Notes |
| --- | --- | --- |
| Rehearsal ([pg18-rehearsal.md](pg18-rehearsal.md)), forward only | **21.1 s** (14 writers stopped → first write on 18) | 5 s parity capture; 16.1 s without it |
| Rehearsal with reverse replication | 24.4 s | 6 s parity capture, 2 s reverse setup; 18.4 s without the capture |
| Rollback, rehearsal (18 writers stopped → first write on 14) | 16.5 s | |
| **Cutover run (s5.1)**, with reverse replication, worker SIGTERM fix | **15.5 s** | 6 s parity capture, 2 s reverse setup; **9.5 s** without the capture. api/worker exit 0 in under 1 s of `stop`; lag was 0 on the first check |

In the rehearsals about 10 s of each freeze was `docker compose stop` waiting for the worker, which ignored SIGTERM and was killed (exit 137) at the timeout. With the SIGTERM handling in `app/worker.py` (UNT203-17) api and worker exit 0 within a second, and the measured cutover freeze is 15.5 s, of which 6 s is the optional `PARITY_DIR` capture and 2 s the reverse replication setup. Clients get connection errors, not queued requests, during the freeze.

### Report performance

**Outcome: explained, fixed, and not a cutover gate** ([pg18-perf.md](pg18-perf.md)). The rehearsal measured the sales report's mean execution time 57.5% higher on 18 (10.517 ms vs 6.678 ms, [pg18-rehearsal.md](pg18-rehearsal.md#flags-for-review)).

- **Cause:** a planner change in PostgreSQL 16+ (presorted aggregates). For `count(DISTINCT o.id) ... GROUP BY c.region, p.sku`, 18 sorts the whole join by `(c.region, p.sku, o.id)`; 14 sorts by `(c.region, p.sku)` only. Not I/O, JIT or connections; the plans are otherwise identical.
- **Fix:** `count(DISTINCT o.id)` → `count(*)` in `app/reporting.py` (equal results because `order_items` has `PRIMARY KEY (order_id, product_id)` and `products.sku` is `UNIQUE`; report checksum identical before and after, on both versions). The planner then uses a `HashAggregate`.
- **Result:** 18 is about 9% faster than 14 after the fix (median exec 2.689 vs 2.986 ms over 3 × 50 calls, fresh connection per call), versus 64–68% slower before it.
- **Cutover run (s5.1):** at the write freeze, on identical data (2,670 orders, 45-day window, 5 warm-up calls), mean exec 4.471 ms on 18 vs 7.271 ms on 14 (−38.5%), shared buffer hits 415 vs 495; result checksum `e87c170cd61cabac0657a7c5425e7e10` on both. No `REGRESSION` rows.

## Verification checklist

From the rehearsal; every item is printed by the scripts.

- [ ] Setup: 14 has `wal_level=logical`, replica identity on all five tables, pinned lookup `search_path`; 18 has a SCRAM verifier for `orders_app`, SCRAM-only `host` rules, `orders_app` `CREATE` on `public`; `schema_migrations` equal.
- [ ] Monitoring: all five tables `r`; `orders_sub` worker running; `lag_bytes` small and falling.
- [ ] Freeze: api/worker stopped on 14, no `orders_app` sessions; `lag_bytes=0`.
- [ ] Row counts, highest keys and per-table md5 checksums equal on 14 and 18.
- [ ] Audit invariants 0 violations on both sides (no duplicate `created`/`processed`, status matches events).
- [ ] With `PARITY_DIR`: both captures have identical counts, checksums and sales report result; note any `REGRESSION` rows.
- [ ] 18 identity sequences ≥ `max(id)` after resync; `REINDEX INDEX public.customers_lookup_key_idx` succeeds.
- [ ] Reverse replication: `orders_rev_sub` created on 14, slot `orders_rev_sub` active on 18 with lag 0 before 18 writers start.
- [ ] `/health` on 18 reports PostgreSQL 18; first `POST /orders` gets `max(id) + 1`, its audit ids are above the copied max, the 18 worker processes it.
- [ ] Product search identical for all `SEARCH_TERMS`; 18 API matches.
- [ ] 0 orders still pending on 18; audit invariants 0 violations after the first insert.
- [ ] Integration suite: `3 passed` on 18.
- [ ] `REVERSE=1 scripts/pg18-replication-status.sh`: worker running, `lag_bytes` 0 or near 0; `max(orders.id)` equal on 14 and 18.

## Rollback

### Before cutover

Before step 4 starts the 18 writers, 18 has no application writes. Drop the subscription; 14 keeps serving the whole time (rehearsed under write load: `max(orders.id)` kept rising, 0 errors).

```sh
docker compose -p acme-pg18 exec -T db psql -X -U postgres -d orders -v ON_ERROR_STOP=1 \
  -c "ALTER SUBSCRIPTION orders_sub DISABLE" -c "DROP SUBSCRIPTION orders_sub"     # also drops slot orders_sub on 14
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 \
  exec -T db psql -X -U postgres -d orders -v ON_ERROR_STOP=1 \
  -c "DROP PUBLICATION orders_pub" -c "DROP OWNED BY orders_repl" -c "DROP ROLE orders_repl" \
  -c "SELECT count(*) AS replication_slots_left FROM pg_replication_slots"         # expect 0
docker network disconnect acme-pg18_default "$(docker compose -p acme-pg14 ps -q db)"
docker compose -p acme-pg18 down -v                                                 # 18 is disposable; rerun step 2 later
```

If the cutover script already stopped the 14 writers and failed a gate, also run `POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 start api worker`.

### After cutover (reverse replication, recommended)

Writes accepted by 18 reach 14 through `orders_rev_sub`, so rolling back loses nothing:

```sh
REVERSE=1 scripts/pg18-replication-status.sh       # worker running, lag near 0
scripts/pg18-rollback.sh                            # freeze, drain, parity gate, cleanup, writers on 14
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 \
  exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
```

`pg18-rollback.sh` refuses to run without an enabled `orders_rev_sub` on 14. It stops 18 api/worker, waits for reverse lag 0, compares counts, keys, checksums and audit invariants on 14, drops `orders_rev_sub` (and its slot on 18), `orders_rev_pub` and `orders_repl` on 18, resyncs 14's identity sequences, starts 14 api/worker on the original volume and checks the first insert. Until it starts the 14 writers, abort with `docker compose -p acme-pg18 start api worker`.

Constraints while reverse replication is active:
- **No DDL on 18** (it would break the apply on 14). Keep the `db/migrations` freeze.
- **The slot on 18 retains WAL while 14 is down.** Keep 14's db running. Decide within the rollback window (default: until the first business day's checks pass), then run [Cleanup](#cleanup).
- If `orders_rev_sub` breaks (worker not running, lag growing), 14 is no longer current. Fix it or fall back to the option below.

### After cutover without reverse replication (fallback)

Only if reverse replication could not be set up (cutover run without `REVERSE_REPLICATION=1`, or `pg18-reverse-setup.sh` failed): writes accepted by 18 are not on 14. Rolling back means pointing writers back at 14 with `docker compose -p acme-pg14 start api worker` and **accepting the loss of every write since cutover**. Allow this only in a short decision window (minutes, before customer traffic is reopened). No sequence resync is needed, because 14 never saw the 18 rows. After that window, fix forward on 18.

## Cleanup

Once 18 is accepted (after the rollback window):

```sh
# Forward replication: done by pg18-cutover.sh. Verify nothing is left:
docker compose -p acme-pg18 exec -T db psql -X -U postgres -d orders -Atc "SELECT count(*) FROM pg_subscription"           # 0 orders_sub on 18
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 \
  exec -T db psql -X -U postgres -d orders -Atc "SELECT (SELECT count(*) FROM pg_replication_slots), (SELECT count(*) FROM pg_publication)"   # 0 slots, 0 publications on 14
```

The cutover runs `ALTER SUBSCRIPTION orders_sub DISABLE; DROP SUBSCRIPTION orders_sub` on 18 (which drops slot `orders_sub` on 14), drops any leftover slot, `DROP PUBLICATION orders_pub` and `DROP ROLE orders_repl` on 14, and detaches the networks.

Reverse replication, when 14 is retired:

```sh
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data docker compose -p acme-pg14 \
  exec -T db psql -X -U postgres -d orders -v ON_ERROR_STOP=1 \
  -c "ALTER SUBSCRIPTION orders_rev_sub DISABLE" -c "DROP SUBSCRIPTION orders_rev_sub"   # also drops slot orders_rev_sub on 18
docker compose -p acme-pg18 exec -T db psql -X -U postgres -d orders -v ON_ERROR_STOP=1 \
  -c "SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name = 'orders_rev_sub'" \
  -c "DROP PUBLICATION IF EXISTS orders_rev_pub" -c "DROP OWNED BY orders_repl" -c "DROP ROLE IF EXISTS orders_repl"
docker network disconnect acme-pg14_default "$(docker compose -p acme-pg18 ps -q db)"
```

Then lift the `db/migrations` freeze. Keep the 14 volume (`acme-pg14_pgdata`) until the retention period agreed for the change ends; never mount it in an 18 server.

## pg_upgrade fallback

Kept only as a documented fallback if logical replication cannot be used. PostgreSQL 18 `initdb` enables data checksums by default and the 14 cluster has them off, so `pg_upgrade --check` fails with `old cluster does not use data checksums but the new one does` (`docs/pg18-compat.md` #10, PR #3). Either:

- initialise the 18 target with `--no-data-checksums` (`POSTGRES_INITDB_ARGS=--no-data-checksums` for the image), or
- enable checksums on 14 first with `pg_checksums --enable` (14 stopped; time grows with data size).

pg_upgrade needs downtime for the whole upgrade and has no reverse path once 18 takes writes; rollback is restoring the 14 volume from before the upgrade (losing writes since then). Run it on a copy of the volume, never in place on `acme-pg14_pgdata`.

## Rehearsal evidence

One local run on 2026-12-14 (Docker on one Linux VM, `postgres:14` = 14.25, `postgres:18` = 18.7, disposable stacks, a `POST /orders` loop every 0.1 s against 14 throughout setup). Commands and full output are in the PR that added this runbook; CI repeats the forward cutover, writes on 18, rollback and the integration suite on 14 in the `logical-replication` job.

| Step | Result |
| --- | --- |
| Preconditions | baseline captured (2400 orders); migrations 001–004 applied, none pending |
| Setup #1 + monitoring | all 5 tables `r`, `orders_sub` streaming |
| **Rollback before cutover** | subscription, slot, publication and role dropped (0 slots left), 18 removed; 14 kept taking writes (`max(orders.id)` 2486 → 2510), 0 load errors |
| Setup #2 | all 5 tables `r` |
| Cutover, `REVERSE_REPLICATION=1` | `lag_bytes=0`; counts/checksums equal; audit 0 violations; `orders_rev_sub` streaming with lag 0 before 18 writers; first order id 2577 as expected; freeze 24.4 s |
| Integration suite on 18 | `3 passed` |
| 200 orders via the 18 API | 200 created, 0 errors; `max(orders.id)` 2778 on 18 and on 14 |
| **Rollback after cutover** (`pg18-rollback.sh`) | reverse lag 0; counts, highest keys and checksums equal (orders 2778, order_audit 5556); audit 0 violations; 14 sequences resynced (orders 2576 → 2778); `/health` reports 14.25; first order on 14 id 2779, processed; freeze 16.5 s |
| **Integration suite on 14 after rollback** | `3 passed` |
| 14 volume after rollback | `acme-pg14_pgdata`, `PG_VERSION` 14; all 200 orders written on 18 present and processed on 14 |
