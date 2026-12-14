# Acme Orders API

A disposable local orders workload on **PostgreSQL 18**, built to rehearse an upgrade from the original PostgreSQL 14 baseline. Docker Compose runs the database, a one-shot SQL migration as the application role, the API, and a worker that processes pending orders and records audit events.

## Start on PostgreSQL 18

With Docker and the Compose plugin installed:

```sh
docker compose up -d --build
docker compose run --rm seed
docker compose ps -a
```

The database runs `postgres:18` with SCRAM-SHA-256 password authentication. Following the official image's 18 layout, the `pgdata18` volume is mounted at `/var/lib/postgresql` and the cluster lives in `/var/lib/postgresql/18/docker`.

### Run the PostgreSQL 14 baseline

The 14 baseline keeps its original `pgdata` volume and data path. Set all three variables together:

```sh
export POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data
docker compose up -d --build
```

`unset POSTGRES_IMAGE PGDATA_VOLUME PGDATA_MOUNT` returns to 18. The two versions never share a volume: the 18 image refuses to start if it finds the 14 cluster, and `docker compose down` between versions keeps both volumes. A `pgdata` volume created before this change still uses MD5 verifiers and HBA rules; it is not re-initialized.

The seed command creates 120 synthetic customers, six products and 2,400 orders spread across the last 45 days. Running it again reuses customers and products but adds new orders; pass `--orders N` by running `docker compose run --rm seed python -m app.seed --orders N`. Credentials are disposable local demo values, the database has no published host port, and the API binds to localhost (`API_PORT=8001` overrides the default).

```sh
curl -fsS http://127.0.0.1:8000/health
curl -fsS -G --data-urlencode 'q=ceramic travel mug' http://127.0.0.1:8000/products
curl -fsS 'http://127.0.0.1:8000/reports/sales?days=45'
docker compose logs --tail=10 worker
```

Visit [API docs](http://127.0.0.1:8000/docs) to submit a `POST /orders` with customer `customer1@example.test` and a product ID from search (for example, `{"customer_email":"customer1@example.test","items":[{"product_id":1,"quantity":2}]}`). Read it with `GET /orders/{id}` and watch the worker move it from pending to processed.

## Capture the reporting baseline

Run the same report several times, then inspect its statement timings and I/O counters:

```sh
for n in 1 2 3 4 5; do curl -fsS 'http://127.0.0.1:8000/reports/sales?days=45' >/dev/null; done
docker compose exec -T db psql -U postgres -d orders -v ON_ERROR_STOP=1 < db/report-baseline.sql
```

Record the seed size, report window, row count, mean execution time, and buffer counters before comparing against the upgraded system. Use the same data and warm-up calls after the upgrade.

For repeated runs (ANALYZE, then 3 × 50 calls with per-call exec and wall-clock times, median/p95/spread and a result checksum), use `scripts/report-bench.sh`; `db/report-explain.sql` prints the plans and settings. See `docs/pg18-perf.md`.

## Upgrade a 14 stack by logical replication

`scripts/pg18-replicate-setup.sh` replicates a running 14 stack (Compose project `acme-pg14`) into a fresh 18 stack (`acme-pg18`, API on port 8001). `scripts/pg18-cutover.sh` then moves writes to 18. See [docs/pg18-logical-replication.md](docs/pg18-logical-replication.md) for the steps, checks and rollback.

## CI and rehearsal

```sh
docker compose exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
```

CI runs these integration tests against the same Compose stack as a matrix over `postgres:14` (with `PGDATA_VOLUME=pgdata` and `PGDATA_MOUNT=/var/lib/postgresql/data`) and `postgres:18`. Branch from `main` for each rehearsal. Use a separate project/port if you want to keep the baseline running (for example, `API_PORT=8001 docker compose -p rehearsal up -d --build`). Do not mount the live 14 data volume into an 18 server; use a deliberate data migration or a fresh target. `docker compose down` preserves the baseline volume; `docker compose down -v` **deletes all demo data**.
