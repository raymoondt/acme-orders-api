# PostgreSQL 14 → 18 by logical replication

Plan step s4.1. The 14 stack is the publisher, a fresh 18 stack is the subscriber, and writes move over in one short cutover. Three scripts under `scripts/` do the work; each can be rerun. Settings shared by all three are in `scripts/pg18-env.sh`.

| Script | What it does |
| --- | --- |
| `pg18-replicate-setup.sh` | Checks the 14 source, prepares it (`pg_trgm` update, replication role, publication), starts the 18 db, creates its schema with `app.migrate`, checks roles/HBA/extensions/ACL, creates the subscription and waits for the initial copy. |
| `pg18-replication-status.sh` | Shows table sync states, subscription workers and publisher-side lag. Run it at any time while replication is active. |
| `pg18-cutover.sh` | Stops writes on 14, waits for zero lag, compares counts, keys and per-table checksums, resyncs sequences on 18, drops the subscription/slot/publication/role, REINDEXes `customers_lookup_key_idx` on 18, starts api/worker on 18, checks the first insert and product search parity, and prints the write-freeze time. With `PARITY_DIR` it also runs `scripts/capture-baseline.sh` on both sides while writes are frozen. |

## Layout

| | Source | Target |
| --- | --- | --- |
| Compose project | `acme-pg14` (`SOURCE_PROJECT`) | `acme-pg18` (`TARGET_PROJECT`) |
| Image / volume | `postgres:14`, `acme-pg14_pgdata` at `/var/lib/postgresql/data` | `postgres:18`, `acme-pg18_pgdata18` at `/var/lib/postgresql` |
| API port | 8000 (`SOURCE_API_PORT`) | 8001 (`TARGET_API_PORT`) |

The scripts set `POSTGRES_IMAGE`, `PGDATA_VOLUME` and `PGDATA_MOUNT` for each project, so the 14 volume is never mounted in an 18 server. The 18 server reaches the 14 server by attaching the 14 `db` container to the 18 project's network under the alias `pg14-publisher`. Neither database publishes a host port.

## Run it

```sh
# 14 source in its own project (skip if it is already running)
POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
  docker compose -p acme-pg14 up -d --build

scripts/pg18-replicate-setup.sh        # 18 target up, initial copy done, changes streaming
scripts/pg18-replication-status.sh     # optional: watch lag
scripts/pg18-cutover.sh                # writes move to 18 on port 8001
# PARITY_DIR=/tmp/parity scripts/pg18-cutover.sh   # same, plus capture-baseline.sh on 14 and 18 at the freeze

docker compose -p acme-pg18 exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
```

The app keeps serving on 14 during setup and the initial copy. Writes stop only during the cutover (seconds on the seeded demo data).

## Decisions

- **Target schema comes from `app.migrate`, not `pg_dump --schema-only`.** The 18 schema is created by the same migrations, run as `orders_app`. That gives 18's default `public` ACL plus the s3.1 grant (`orders_app=C`), instead of the `=UC` grant to `PUBLIC` that a 14 schema dump brings back. The setup script prints `\dn+ public` and checks that `orders_app` has `CREATE` on `public`.
- **`schema_migrations` is not replicated; it is verified equal.** The target migration run writes its own rows, so copying the table would hit primary key conflicts. Setup stops if the version lists differ. The publication covers `customers`, `products`, `orders`, `order_items` and `order_audit` only.
- **No DDL while replication is active.** DDL is not replicated. Setup runs migrations on 18 only before the subscription exists. Don't run `docker compose up` for either project while replication is active, because `up` starts the `migrate` service. The cutover script starts the 18 api/worker with `--no-deps` for this reason.
- **Dedicated replication role.** `orders_repl` has `LOGIN REPLICATION`, a SCRAM verifier, `USAGE` on `public` and `SELECT` on the five tables. Its password is random for each setup run (or `REPL_PASSWORD`), and setup refreshes the subscription connection to match. It is not stored in the repo, and `pg_stat_statements.track_utility` is turned off for the statements that carry it. The existing `host all all all scram-sha-256` rule covers logical replication connections; these match normal database entries, not `replication` ones.
- **Replication workers run as the table owner.** On 16+, a subscription applies changes as each table's owner (`orders_app`) unless `run_as_owner` is set. No setting is needed here because the subscription owner is a superuser.

## Prerequisites that setup checks

| Check | Why | Where |
| --- | --- | --- |
| `wal_level = logical` on 14 | Required for a publication | `db/postgresql.conf` |
| Replica identity on all published tables | Without the `order_audit` primary key, UPDATE/DELETE on 14 fail once it is published | `004_order_audit_pk.sql` |
| `search_path` pinned on `email_lookup_key` and `customer_lookup_key`, on **both** sides | Replication workers run with an empty `search_path`. Without the pin, the `customers` table-sync worker fails with `function email_lookup_key(text) does not exist` and retries every 5 s | `003_lookup_search_path.sql` |
| `pg_trgm` at the same version on both sides | Setup runs `ALTER EXTENSION pg_trgm UPDATE` on 14 and 18 (1.3 → 1.6 on an older 14 volume; no-op on fresh ones) | |
| `pg_stat_statements` present on 18 | Report baseline | `db/init.sql` |
| `orders_app` has a SCRAM verifier on 18 and every `host` HBA rule is `scram-sha-256` | Roles are not replicated. An MD5 verifier cannot log in under SCRAM-only HBA | `db/init.sql`, `compose.yaml` |
| Target tables empty before `CREATE SUBSCRIPTION` | `copy_data = true` would hit duplicate keys | |

## Cutover

1. `docker compose -p acme-pg14 stop api worker`. api/worker have `restart: on-failure`, and Docker does not restart containers that were stopped explicitly. The script checks that neither service is running and waits until 14 has no `orders_app` sessions. On SIGTERM the worker finishes its in-flight batch (commit, or rollback on error) and exits 0 within about a second; the api (uvicorn, PID 1) also exits 0. Exit 0 is not a failure, so `restart: on-failure` would not restart either even outside `docker stop`. If a worker is killed instead, its open transaction rolls back and the orders stay pending, so the 18 worker picks them up. A batch cannot be half applied: the worker sets `status = 'processed'` and inserts the `processed` audit rows in one statement and one transaction.
2. Wait until `pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) = 0` for slot `orders_sub` on 14 (`LAG_TIMEOUT`, default 120 s). The script also prints `pg_stat_subscription` on 18.
3. Compare row counts, the highest key and an md5 checksum of every row (same session settings as `scripts/capture-baseline.sh`) for each table. If they differ, the script stops and leaves the subscription in place. On both sides, the script also checks that no order has two `created` or two `processed` events, and that `orders.status = 'processed'` exactly when a `processed` event exists. It stops if any check fails and checks 18 again after the first insert.
4. On 18, run `setval(pg_get_serial_sequence('public.<t>', 'id'), max(id))` for `customers`, `products`, `orders` and `order_audit`. Logical replication leaves these sequences unset, and the first insert would fail with a duplicate key. The script stops if any sequence is still below `max(id)`.
5. `ALTER SUBSCRIPTION orders_sub DISABLE; DROP SUBSCRIPTION orders_sub`. This also drops slot `orders_sub` on 14, so WAL stops accumulating there. Any leftover slot is dropped explicitly. Then drop the publication and `orders_repl` on 14, and detach the 14 db from the 18 network. Run `REINDEX INDEX public.customers_lookup_key_idx` on 18; it fails on 17+ if the lookup functions lose their pinned `search_path`.
   With `PARITY_DIR` set, run `scripts/capture-baseline.sh` on both sides here (`WAIT_FOR_WORKER=0`, `REPORT_VIA=app`), require identical row counts, checksums and sales report results, and print the report statistics after the 5 warm-up calls side by side, marking every metric that is higher on 18 as `REGRESSION`. This runs inside the write freeze and its duration is printed.
6. `docker compose -p acme-pg18 up -d --no-deps api worker`. The script refuses to start them while any subscription exists on 18. A worker on 18 that processed rows while replication was still applying 14's changes would conflict with them. The 18 project's `DATABASE_URL` points at its own `db`; in a deployment outside Compose this is the step where `DATABASE_URL` changes. Check that `/health` reports 18, that the first `POST /orders` gets `max(id) + 1` and its `order_audit` rows get ids above the copied maximum, and that the 18 worker processes it. The write freeze is timed from the `stop` on 14 to that first write on 18. Then compare product search (the `GET /products` SQL for a fixed set of terms) on 14 and 18, and the 18 API against it.

Orders that were still pending on 14 at cutover are replicated as pending, and the 18 worker processes them after step 6. Each one gets its single `processed` event on 18, so audit row ids on 18 jump by about that many rows right after cutover. That is expected and does not mean double processing.

## Rollback

- **Before step 6:** nothing has been written to 18 by the app. Run `docker compose -p acme-pg14 start api worker` and 14 carries on. The 14 volume and data are never modified, apart from the publication, slot and role, which the cutover removes. To start again, `docker compose -p acme-pg18 down -v` and rerun setup.
- **After step 6:** 18 has writes that 14 does not. Run the cutover with `REVERSE_REPLICATION=1`: before starting the 18 writers it runs `scripts/pg18-reverse-setup.sh` (publication `orders_rev_pub` on 18, subscription `orders_rev_sub` on 14 with `copy_data = false`), so 14 stays current. `scripts/pg18-rollback.sh` then moves writes back to the 14 volume. The procedure, constraints and rehearsal are in [pg18-upgrade-runbook.md](pg18-upgrade-runbook.md#rollback). Keeping the old `orders_sub` slot on 14 does not help, because it replicates 14 → 18 only, so the cutover drops it.

## Evidence

The commands and output of one local end-to-end run are in the PR that added these scripts. The run covers a seeded 14 → fresh 18 with writes during the initial copy, plus the integration suite on 18 afterwards. CI repeats the run in the `logical-replication` job. The full parity rehearsal (step s4.2) is in [pg18-rehearsal.md](pg18-rehearsal.md).
