# PostgreSQL 14 → 18 rehearsal: parity at the write freeze

Plan step s4.2. A fresh, seeded 14 stack was upgraded to a fresh 18 stack with the logical replication scripts (`docs/pg18-logical-replication.md`) **while the API and worker kept writing to 14**, then cut over. Both sides were captured with the same script, `scripts/capture-baseline.sh`, while writes were frozen. All numbers below are from one local run on 2026-12-14 (Docker on one Linux VM; `postgres:14` = 14.25, `postgres:18` = 18.7). The stacks were disposable and have been removed.

## Result

| Check | 14 (source, at freeze) | 18 (target, at freeze) | Result |
| --- | --- | --- | --- |
| Row counts customers / products / orders / order_items / order_audit | 120 / 6 / 2525 / 7325 / 5050 | 120 / 6 / 2525 / 7325 / 5050 | identical |
| Checksum `customers` | `684485a7ef3ecb59b311974830b06a50` | `684485a7ef3ecb59b311974830b06a50` | identical |
| Checksum `products` | `d475a5226496af43815830bd1ecbb530` | `d475a5226496af43815830bd1ecbb530` | identical |
| Checksum `orders` | `3ecec04ed283c70570dc3721e43bcc7c` | `3ecec04ed283c70570dc3721e43bcc7c` | identical |
| Checksum `order_items` | `6141cea7baac8a47b8245af4069df1cb` | `6141cea7baac8a47b8245af4069df1cb` | identical |
| Checksum `order_audit` (cutover gate orders by `id`; the capture script orders by `order_id, event, recorded_at` like the baseline) | `65aef8d8b1d1ee858aa478853344a18c` / capture `cbc293acd2f46a40ebe3095726173a7b` | `65aef8d8b1d1ee858aa478853344a18c` / capture `cbc293acd2f46a40ebe3095726173a7b` | identical |
| Audit invariants (duplicate created/processed, status vs events) | 0 violations | 0 violations | pass |
| Replication lag before cutover | `lag_bytes=0` at 08:57:14.260 | | pass |
| Identity sequences next value vs copied max id (customers / products / orders / order_audit) | 121/120, 7/6, 2526/2525, 5051/5050 | 121/120, 7/6, 2526/2525, 5051/5050 (after resync; unset before) | ahead on 18 |
| First order through the API on 18 | | `POST /orders` → id 2526 (expected 2526); audit rows 5051 `created`, 5052 `processed`; worker processed it | no duplicate key |
| `UPDATE order_audit` on the publisher during replication | succeeded (id 1, `recorded_at` + 1 µs) | same updated value replicated | pass |
| `REINDEX INDEX public.customers_lookup_key_idx` | | succeeded, `indisvalid = t` | pass |
| Product search (7 terms, `GET /products` SQL) | ids, SKUs, similarity | identical; 18 API returns `[1]` for "ceramic travel mug" like 14 | identical |
| Sales report result (45 days, 18 groups) | md5 `3dffdd1635ce782c135d423129a0cc6e` | md5 `3dffdd1635ce782c135d423129a0cc6e` | identical |
| Write freeze (14 writers stopped → first write on 18) | | 21.1 s, of which 5 s parity capture (16.1 s without it) | see flags |
| Integration suite against 18 | | `3 passed in 1.25s` | green |

### Sales report statistics after 5 warm-up calls (same data, same call path)

| Metric | 14 | 18 | 18 vs 14 | |
| --- | ---: | ---: | ---: | --- |
| calls | 5 | 5 | 0% | |
| rows | 90 | 90 | 0% | |
| mean_exec_time (ms) | 6.678 | 10.517 | +57.5% | **REGRESSION** |
| total_exec_time (ms) | 33.391 | 52.586 | +57.5% | **REGRESSION** |
| shared_blks_hit | 455 | 400 | −12.1% | |
| shared_blks_read | 0 | 0 | 0 | |
| blk_read_time / blk_write_time (ms) | 0 / 0 | 0 / 0 | 0 | |

## Flags for review

- **Sales report mean execution time is 57.5% higher on 18** (10.517 ms vs 6.678 ms) on identical data, with 12% fewer buffer hits. This is one 5-call sample per side on a shared VM. Not explained here; it needs a repeated measurement (and plans compared) before the production cutover. Follow-up: explained (a planner change in 16+) and fixed by a query rewrite in `docs/pg18-perf.md`.
- **The write freeze is 21.1 s.** 10 s of it is `docker compose stop` waiting for the 14 worker, which ignores SIGTERM and is killed (exit 137) at the timeout (stop issued 08:57:02.556, api/worker gone 08:57:12). The parity capture adds 5 s. Lag drained in about 2 s.
  - Since the worker handles SIGTERM (UNT203-17), the same cutover run locally freezes writes for **13.9 s** (6.9 s without the 7 s parity capture): api/worker exit 0 within 1 s of `stop` (09:08:32.653 → 09:08:33).
- The API load got `Connection refused`/reset from 08:57:02.800, i.e. clients see errors (not queued requests) during the freeze.

## Starting state vs `docs/pg18-baseline.md`

The fresh 14 stack was seeded with the default 2,400 orders and captured with `scripts/capture-baseline.sh` before replication started.

| Item | `docs/pg18-baseline.md` | Rehearsal 14 start | |
| --- | --- | --- | --- |
| Row counts | 120 / 6 / 2400 / 7200 / 4800 | 120 / 6 / 2400 / 7200 / 4800 | match |
| Orders by status, audit by event | 2400 processed; 2400 created, 2400 processed | same | match |
| Next sequence values customers / products / orders | 121 / 7 / 2401 | 121 / 7 / 2401 (order_audit 4801, new) | match |
| Checksums customers / products / order_items | `684485a7…` / `d475a522…` / `208c0231…` | same | match |
| Checksums orders / order_audit | `fe0e45a7…` / `b06ca824…` | `53660ca0…` / `176f021f…` | differ, expected: the seed stamps `created_at`/`recorded_at` with `now()`, and `order_audit` has the `id` column from `004_order_audit_pk.sql` |
| pg_trgm installed | 1.3 | 1.6 | differ, expected: `db/init.sql` no longer pins 1.3 on this stack |
| orders_app verifier / HBA | md5 / md5 | scram-sha-256 / scram-sha-256 | differ, expected (SCRAM stack) |
| `public` ACL | `=UC/postgres` | `=UC/postgres`, `orders_app=C/postgres` | differ, expected (explicit grant) |
| Report rows / groups | 90 / 18 | 90 / 18 | match |
| Report mean exec / shared_blks_hit | 21.249 ms / 156,235 | 9.262 ms / 72,485 | different host and day, captured right after seeding (before autoanalyze); not comparable with the freeze-time numbers above (455 hits on the same 14 after autoanalyze) |

## What ran

Writes went to 14 the whole time until the cutover stopped its api/worker: a loop `POST`ed an order to `http://127.0.0.1:8000/orders` every 0.2 s from 08:56:34; 125 orders were created (ids 2401–2525), and the 14 worker processed them. During the initial copy 14 went from 2438 orders (1 pending) to 2440 (3 pending).

```sh
SRC="env POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data"
$SRC docker compose -p acme-pg14 up -d --build --wait
$SRC docker compose -p acme-pg14 run --rm seed                 # Seeded 2400 orders
COMPOSE_PROJECT_NAME=acme-pg14 scripts/capture-baseline.sh      # starting state, table above

./load.sh &                                                     # POST /orders on 14 every 0.2 s
scripts/pg18-replicate-setup.sh                                 # subscription created 08:56:42, 5/5 tables ready 08:56:42
# while replicating, as postgres on 14 (orders_pub publishes update/delete):
#   UPDATE order_audit SET recorded_at = recorded_at + interval '1 microsecond' WHERE id = 1 RETURNING ...
scripts/pg18-replication-status.sh                              # lag 888 bytes under load at 08:57:02
PARITY_DIR=parity scripts/pg18-cutover.sh                       # exit 0
docker compose -p acme-pg18 exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
```

`UPDATE order_audit` on the publisher:

```
$ before: order_audit id 1 on 14 and 18
  pubname   | pubupdate | pubdelete 
------------+-----------+-----------
 orders_pub | t         | t
(1 row)

 id | order_id |  event  |          recorded_at          
----+----------+---------+-------------------------------
  1 |        1 | created | 2026-12-13 08:56:26.820322+00
(1 row)

 id | order_id |  event  |          recorded_at          
----+----------+---------+-------------------------------
  1 |        1 | created | 2026-12-13 08:56:26.820322+00
(1 row)

$ UPDATE order_audit SET recorded_at = recorded_at + interval '1 microsecond' WHERE id = 1  (14 publisher, as postgres)
 id | order_id |  event  |          recorded_at          
----+----------+---------+-------------------------------
  1 |        1 | created | 2026-12-13 08:56:26.820323+00
(1 row)

$ after: order_audit id 1 on 18
 id | order_id |  event  |          recorded_at          
----+----------+---------+-------------------------------
  1 |        1 | created | 2026-12-13 08:56:26.820323+00
(1 row)
```

Cutover output (`PARITY_DIR=parity scripts/pg18-cutover.sh`, Compose progress lines removed):

```
== Check the subscription ==
Subscription orders_sub enabled, all tables ready
== Stop writes on 14 (api, worker) ==
write freeze starts at 08:57:02.556
NAME                 IMAGE             COMMAND                  SERVICE   CREATED          STATUS                                PORTS
acme-pg14-api-1      acme-orders-app   "uvicorn app.api:app…"   api       52 seconds ago   Exited (0) 9 seconds ago
acme-pg14-worker-1   acme-orders-app   "python -m app.worker"   worker    52 seconds ago   Exited (137) Less than a second ago
api/worker stopped on 14 at 08:57:12; no orders_app sessions
== Wait for replication lag to reach 0 ==
08:57:13 lag_bytes=56
08:57:14 lag_bytes=0
lag reached 0 at 08:57:14.260
 slot_name  | active | current_lsn | confirmed_flush_lsn | lag_bytes
------------+--------+-------------+---------------------+-----------
 orders_sub | t      | 0/1C93118   | 0/1C93118           |         0
(1 row)
  subname   | worker_type | received_lsn | latest_end_lsn |        latest_end_time
------------+-------------+--------------+----------------+-------------------------------
 orders_sub | apply       | 0/1C93118    | 0/1C93118      | 2026-12-14 08:57:13.182687+00
(1 row)
== Compare row counts and highest keys ==
table             14 rows      18 rows   14 max key   18 max key
customers             120          120          120          120
order_audit          5050         5050         5050         5050
order_items          7325         7325         2525         2525
orders               2525         2525         2525         2525
products                6            6            6            6
Counts and highest keys match
== Compare per-table checksums ==
table        14 checksum                      18 checksum
customers    684485a7ef3ecb59b311974830b06a50 684485a7ef3ecb59b311974830b06a50
order_audit  65aef8d8b1d1ee858aa478853344a18c 65aef8d8b1d1ee858aa478853344a18c
order_items  6141cea7baac8a47b8245af4069df1cb 6141cea7baac8a47b8245af4069df1cb
orders       3ecec04ed283c70570dc3721e43bcc7c 3ecec04ed283c70570dc3721e43bcc7c
products     d475a5226496af43815830bd1ecbb530 d475a5226496af43815830bd1ecbb530
Checksums match
== Check audit events (no duplicates, status matches events) ==
14 at cutover:
 orders | orders_processed | created_events | processed_events | audit_rows
--------+------------------+----------------+------------------+------------
   2525 |             2525 |           2525 |             2525 |       5050
(1 row)
       check_name        | violations
-------------------------+------------
 duplicate_created       |          0
 duplicate_processed     |          0
 order_without_created   |          0
 processed_without_event |          0
 event_without_processed |          0
(5 rows)
18 at cutover:
 orders | orders_processed | created_events | processed_events | audit_rows
--------+------------------+----------------+------------------+------------
   2525 |             2525 |           2525 |             2525 |       5050
(1 row)
       check_name        | violations
-------------------------+------------
 duplicate_created       |          0
 duplicate_processed     |          0
 order_without_created   |          0
 processed_without_event |          0
 event_without_processed |          0
(5 rows)
== Resync identity sequences on 18 ==
Before:
         sequence          | last_value
---------------------------+------------
 public.customers_id_seq   |
 public.order_audit_id_seq |
 public.orders_id_seq      |
 public.products_id_seq    |
(4 rows)
 table_name  | last_value
-------------+------------
 customers   |        120
 products    |          6
 orders      |       2525
 order_audit |       5050
(4 rows)
After:
         sequence          | last_value
---------------------------+------------
 public.customers_id_seq   |        120
 public.order_audit_id_seq |       5050
 public.orders_id_seq      |       2525
 public.products_id_seq    |          6
(4 rows)
== Drop the subscription, the 14 slot, publication and replication role ==
NOTICE:  dropped replication slot "orders_sub" on publisher
 pg_drop_replication_slot
--------------------------
(0 rows)
 replication_slots_left
------------------------
                      0
(1 row)
14 data and volume left intact
== REINDEX the expression index on 18 ==
          index           | indisvalid | indisready
--------------------------+------------+------------
 customers_lookup_key_idx | t          | t
(1 row)
REINDEX INDEX public.customers_lookup_key_idx succeeded on 18
== Parity capture while writes are frozen (/home/ubuntu/rehearsal/parity) ==
Row counts: identical
Per-table checksums: identical
Identity sequences: identical
sales report 14: result groups per call: 18 result checksum: 3dffdd1635ce782c135d423129a0cc6e
sales report 18: result groups per call: 18 result checksum: 3dffdd1635ce782c135d423129a0cc6e
metric                         14             18  18 vs 14
calls                           5              5     +0.0%
rows                           90             90     +0.0%
mean_exec_time_ms           6.678         10.517    +57.5% REGRESSION
shared_blks_hit               455            400    -12.1%
shared_blks_read                0              0        0%
blk_read_time_ms            0.000          0.000        0%
blk_write_time_ms           0.000          0.000        0%
parity capture took 5s (inside the write freeze)
== Start api/worker on 18 ==
DATABASE_URL=postgresql://orders_app:***@db:5432/orders
http://127.0.0.1:8001/health: {"status":"ok","postgres":"18.7 (Debian 18.7-1.pgdg13+5)"}
== First insert on 18 ==
POST /orders -> {"id":2526,"status":"pending"} (expected id 2526)
  id  |  status   |         processed_at
------+-----------+-------------------------------
 2526 | processed | 2026-12-14 08:57:23.689706+00
(1 row)
 audit_row_id | order_id |   event
--------------+----------+-----------
         5051 |     2526 | created
         5052 |     2526 | processed
(2 rows)
order_audit ids for order 2526 are above the copied max (5050)
== Write freeze ==
writes stopped on 14 -> first write on 18: 21.1 s
of which parity capture: 5 s; without it: 16.1 s
== Product search parity (same SQL as GET /products) ==
ceramic travel mug   14: 1:MUG:1.000000                           18: 1:MUG:1.000000                           same
canvas tote          14: 2:BAG:0.750000                           18: 2:BAG:0.750000                           same
notebook             14: 3:BOOK:0.428571                          18: 3:BOOK:0.428571                          same
fountain pen         14: 4:PEN:0.541667                           18: 4:PEN:0.541667                           same
desk lamp            14: 5:LAMP:0.476190                          18: 5:LAMP:0.476190                          same
cork tray            14: 6:TRAY:0.555556                          18: 6:TRAY:0.555556                          same
mug                  14:                                          18:                                          same
GET /products?q=ceramic travel mug on 18: [1]; 14 SQL: [1]
== Check audit events on 18 after cutover ==
orders still pending on 18: 0 (the 18 worker drains orders left pending on 14)
18 after cutover:
 orders | orders_processed | created_events | processed_events | audit_rows
--------+------------------+----------------+------------------+------------
   2526 |             2526 |           2526 |             2526 |       5052
(1 row)
       check_name        | violations
-------------------------+------------
 duplicate_created       |          0
 duplicate_processed     |          0
 order_without_created   |          0
 processed_without_event |          0
 event_without_processed |          0
(5 rows)
Cutover complete: the app now writes to PostgreSQL 18 (acme-pg18, http://127.0.0.1:8001).
The 14 stack (acme-pg14) keeps its db and volume; its api/worker stay stopped.
```

Integration suite on 18 after cutover:

```
$ docker compose -p acme-pg18 exec -T -e API_BASE_URL=http://127.0.0.1:8000 api python -m pytest -q
...                                                                      [100%]
3 passed in 1.25s
```

Both sides had been autoanalyzed before the capture (14 at 08:56:51, 18 at 08:56:58; capture 08:57:16 / 08:57:19). The report calls ran through `app.reporting.sales_by_region` in a one-off api container (`REPORT_VIA=app`), one connection per call, because neither API may run while writes are frozen. The `queryid` differs between 14 and 18, as it does across major versions.

## Not covered here

Rollback is exercised in the runbook step, not here.

## Appendix: captures at the write freeze

Unedited output of `scripts/capture-baseline.sh` (`WAIT_FOR_WORKER=0 REPORT_VIA=app`), headings demoted one level. Extensions, `\dn+ public` and HBA differ by design (18 image defaults, fresh 18 schema ACL).

### PostgreSQL 14: captured 2026-12-14T08:57:16Z

#### Server version

```
         server_version          | server_version_num 
---------------------------------+--------------------
 14.25 (Debian 14.25-1.pgdg13+1) | 140025
(1 row)

                                                       version                                                        
----------------------------------------------------------------------------------------------------------------------
 PostgreSQL 14.25 (Debian 14.25-1.pgdg13+1) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
(1 row)

```

#### Row counts

```
 table_name  | row_count 
-------------+-----------
 customers   |       120
 products    |         6
 orders      |      2525
 order_items |      7325
 order_audit |      5050
(5 rows)

  status   | count 
-----------+-------
 processed |  2525
(1 row)

   event   | count 
-----------+-------
 created   |  2525
 processed |  2525
(2 rows)

```

#### Per-table checksums (md5 of rows as text, UTC, ISO dates)

```
 table_name  |             checksum             
-------------+----------------------------------
 customers   | 684485a7ef3ecb59b311974830b06a50
 products    | d475a5226496af43815830bd1ecbb530
 orders      | 3ecec04ed283c70570dc3721e43bcc7c
 order_items | 6141cea7baac8a47b8245af4069df1cb
 order_audit | cbc293acd2f46a40ebe3095726173a7b
(5 rows)

```

#### Identity sequences (next value without consuming it)

```
 table_name  |    sequencename    | last_value | next_value | max_id 
-------------+--------------------+------------+------------+--------
 customers   | customers_id_seq   |        120 |        121 |    120
 order_audit | order_audit_id_seq |       5050 |       5051 |   5050
 orders      | orders_id_seq      |       2525 |       2526 |   2525
 products    | products_id_seq    |          6 |          7 |      6
(4 rows)

```

#### Extensions

```
        name        | installed_version | default_version 
--------------------+-------------------+-----------------
 pg_stat_statements | 1.9               | 1.9
 pg_trgm            | 1.6               | 1.6
(2 rows)

```

#### Schema public ACLs (\dn+ public)

```
                          List of schemas
  Name  |  Owner   |   Access privileges   |      Description       
--------+----------+-----------------------+------------------------
 public | postgres | postgres=UC/postgres +| standard public schema
        |          | =UC/postgres         +| 
        |          | orders_app=C/postgres | 
(1 row)

```

#### orders_app password verifier type and HBA (hash never printed)

```
  rolname   | verifier_prefix | verifier_type 
------------+-----------------+---------------
 orders_app | SCR             | scram-sha-256
(1 row)

 password_encryption 
---------------------
 scram-sha-256
(1 row)

 type  |   database    | user_name |  address  |  auth_method  
-------+---------------+-----------+-----------+---------------
 local | {all}         | {all}     |           | trust
 host  | {all}         | {all}     | 127.0.0.1 | scram-sha-256
 host  | {all}         | {all}     | ::1       | scram-sha-256
 local | {replication} | {all}     |           | trust
 host  | {replication} | {all}     | 127.0.0.1 | scram-sha-256
 host  | {replication} | {all}     | ::1       | scram-sha-256
 host  | {all}         | {all}     | all       | scram-sha-256
(7 rows)

```

#### Sales report (pg_stat_statements via db/report-baseline.sql)

```
seed: 2525 orders; report window: 45 days; warm-up calls: 5 (via app)
result groups per call: 18
result checksum: 3dffdd1635ce782c135d423129a0cc6e
-[ RECORD 1 ]----+-----------------------------------------------------------------------------------
queryid          | 1557939911492811677
calls            | 5
rows             | 90
total_exec_time  | 33.390815
mean_exec_time   | 6.6781630000000005
shared_blks_hit  | 455
shared_blks_read | 0
blk_read_time    | 0
blk_write_time   | 0
query            | SELECT c.region, p.sku, count(DISTINCT o.id) AS order_count,                      +
                 |            sum(oi.quantity) AS units_sold,                                        +
                 |            sum(oi.quantity::bigint * oi.unit_price_cents)::bigint AS revenue_cents+
                 |     FROM orders o                                                                 +
                 |     JOIN customers c ON c.id = o.customer_id                                      +
                 |     JOIN order_items oi ON oi.order_id = o.id                                     +
                 |     JOIN products p ON p.id = oi.product_id                                       +
                 |     WHERE o.status = $2                                                           +
                 |       AND o.created_at >= now() - make_interval(days => $1)                       +
                 |     GROUP BY c.region, p.sku                                                      +
                 |     ORDER BY revenue_cents DESC, c.region, p.sku

```

### PostgreSQL 18: captured 2026-12-14T08:57:19Z

#### Server version

```
        server_version         | server_version_num 
-------------------------------+--------------------
 18.7 (Debian 18.7-1.pgdg13+5) | 180007
(1 row)

                                                      version                                                       
--------------------------------------------------------------------------------------------------------------------
 PostgreSQL 18.7 (Debian 18.7-1.pgdg13+5) on x86_64-pc-linux-gnu, compiled by gcc (Debian 14.2.0-19) 14.2.0, 64-bit
(1 row)

```

#### Row counts

```
 table_name  | row_count 
-------------+-----------
 customers   |       120
 products    |         6
 orders      |      2525
 order_items |      7325
 order_audit |      5050
(5 rows)

  status   | count 
-----------+-------
 processed |  2525
(1 row)

   event   | count 
-----------+-------
 created   |  2525
 processed |  2525
(2 rows)

```

#### Per-table checksums (md5 of rows as text, UTC, ISO dates)

```
 table_name  |             checksum             
-------------+----------------------------------
 customers   | 684485a7ef3ecb59b311974830b06a50
 products    | d475a5226496af43815830bd1ecbb530
 orders      | 3ecec04ed283c70570dc3721e43bcc7c
 order_items | 6141cea7baac8a47b8245af4069df1cb
 order_audit | cbc293acd2f46a40ebe3095726173a7b
(5 rows)

```

#### Identity sequences (next value without consuming it)

```
 table_name  |    sequencename    | last_value | next_value | max_id 
-------------+--------------------+------------+------------+--------
 customers   | customers_id_seq   |        120 |        121 |    120
 order_audit | order_audit_id_seq |       5050 |       5051 |   5050
 orders      | orders_id_seq      |       2525 |       2526 |   2525
 products    | products_id_seq    |          6 |          7 |      6
(4 rows)

```

#### Extensions

```
        name        | installed_version | default_version 
--------------------+-------------------+-----------------
 pg_stat_statements | 1.12              | 1.12
 pg_trgm            | 1.6               | 1.6
(2 rows)

```

#### Schema public ACLs (\dn+ public)

```
                                       List of schemas
  Name  |       Owner       |           Access privileges            |      Description       
--------+-------------------+----------------------------------------+------------------------
 public | pg_database_owner | pg_database_owner=UC/pg_database_owner+| standard public schema
        |                   | =U/pg_database_owner                  +| 
        |                   | orders_app=C/pg_database_owner         | 
(1 row)

```

#### orders_app password verifier type and HBA (hash never printed)

```
  rolname   | verifier_prefix | verifier_type 
------------+-----------------+---------------
 orders_app | SCR             | scram-sha-256
(1 row)

 password_encryption 
---------------------
 scram-sha-256
(1 row)

 type  |   database    | user_name |  address  |  auth_method  
-------+---------------+-----------+-----------+---------------
 local | {all}         | {all}     |           | trust
 host  | {all}         | {all}     | 127.0.0.1 | scram-sha-256
 host  | {all}         | {all}     | ::1       | scram-sha-256
 local | {replication} | {all}     |           | trust
 host  | {replication} | {all}     | 127.0.0.1 | scram-sha-256
 host  | {replication} | {all}     | ::1       | scram-sha-256
 host  | {all}         | {all}     | all       | scram-sha-256
(7 rows)

```

#### Sales report (pg_stat_statements via db/report-baseline.sql)

```
seed: 2525 orders; report window: 45 days; warm-up calls: 5 (via app)
result groups per call: 18
result checksum: 3dffdd1635ce782c135d423129a0cc6e
-[ RECORD 1 ]----+-----------------------------------------------------------------------------------
queryid          | 3410033619568676151
calls            | 5
rows             | 90
total_exec_time  | 52.586151
mean_exec_time   | 10.5172302
shared_blks_hit  | 400
shared_blks_read | 0
blk_read_time    | 0
blk_write_time   | 0
query            | SELECT c.region, p.sku, count(DISTINCT o.id) AS order_count,                      +
                 |            sum(oi.quantity) AS units_sold,                                        +
                 |            sum(oi.quantity::bigint * oi.unit_price_cents)::bigint AS revenue_cents+
                 |     FROM orders o                                                                 +
                 |     JOIN customers c ON c.id = o.customer_id                                      +
                 |     JOIN order_items oi ON oi.order_id = o.id                                     +
                 |     JOIN products p ON p.id = oi.product_id                                       +
                 |     WHERE o.status = $2                                                           +
                 |       AND o.created_at >= now() - make_interval(days => $1)                       +
                 |     GROUP BY c.region, p.sku                                                      +
                 |     ORDER BY revenue_cents DESC, c.region, p.sku

```
