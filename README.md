# Acme Orders API

A disposable local orders workload on **PostgreSQL 14**, built to rehearse an upgrade to PostgreSQL 18. Docker Compose runs the database, a one-shot SQL migration as the application role, the API, and a worker that processes pending orders and records audit events.

## Start on PostgreSQL 14

With Docker and the Compose plugin installed:

```sh
docker compose up -d --build
docker compose run --rm seed
docker compose ps -a
```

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

## CI and rehearsal

```sh
docker compose exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
```

CI runs these integration tests against the same Compose stack. Branch from `main` for each rehearsal. Use a separate project/port if you want to keep the baseline running (for example, `API_PORT=8001 docker compose -p rehearsal up -d --build`). Do not mount the live 14 data volume into an 18 server; use a deliberate data migration or a fresh target. `docker compose down` preserves the baseline volume; `docker compose down -v` **deletes all demo data**.
