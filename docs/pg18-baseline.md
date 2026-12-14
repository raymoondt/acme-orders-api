# PostgreSQL 14 baseline (reference for the 14 → 18 upgrade)

Reference state of the seeded PostgreSQL 14 stack that every later comparison (logical replication 14 → 18, write cutover) is checked against. Everything below the "Captured" heading is the unedited output of `scripts/capture-baseline.sh`.

## How it was captured

```sh
git checkout main                    # compose.yaml on postgres:14
docker compose up -d --build
docker compose run --rm seed         # default: 120 customers, 6 products, 2,400 orders
scripts/capture-baseline.sh > /tmp/pg14-baseline.md
docker compose down                  # no -v: the 14 volume (acme-orders-api_pgdata) is kept
```

The script:

- waits until the worker has processed every seeded order, so the data is quiescent (it fails if orders stay `pending`, e.g. because the worker exited);
- computes checksums as `md5(string_agg(t::text, ',' ORDER BY <pk>))` in a session pinned to `TimeZone = 'UTC'`, `DateStyle = 'ISO, YMD'`, so row text renders identically on both servers (`order_audit` has no primary key and is ordered by all of its columns);
- reads identity sequences from `pg_sequences` (no `nextval()`, nothing is consumed);
- reads the `orders_app` verifier type with `left(rolpassword, 3)` as `postgres`; the hash is never printed;
- resets `pg_stat_statements`, makes `WARMUP_CALLS` (5) calls to `/reports/sales?days=REPORT_DAYS` (45), then runs `db/report-baseline.sql`. On 17+ `db/report-baseline.sql` reads `shared_blk_read_time` / `shared_blk_write_time` under the old names `blk_read_time` / `blk_write_time` (the original capture script rewrote the query instead; that rewrite was dropped when this was merged with the version-aware query).

## Rerunning on 18

Run the same script against the 18 stack (e.g. `COMPOSE_PROJECT_NAME=rehearsal API_PORT=8001 scripts/capture-baseline.sh`) after the data move and before any target writes, then diff the sections.

- **Row counts and checksums** must match exactly. The seed stamps rows with `now()`, so these values identify *this* 14 volume; a fresh seed produces different checksums. Compare a copy of this volume, not a re-seeded database.
- **Sequences:** logical replication does not advance the subscriber's identity sequences. Before target writes, the 18 `next_value` must be greater than `max_id` (the 14 values are 121 / 7 / 2401 for customers / products / orders).
- **Extensions:** 14 has `pg_trgm` 1.3 installed, but the image default is 1.6. On 18 `installed_version` is whatever the move created; update it on purpose (`ALTER EXTENSION pg_trgm UPDATE`).
- **ACLs and auth:** 14 grants `=UC/postgres` on `public` (any role can create there), and `orders_app` has an **md5** verifier, with `password_encryption = md5` and md5 HBA lines. A fresh 15+ database does not grant `CREATE` on `public`, and 18 deprecates MD5.
- **Report:** use the same data, window and warm-up count. `calls = 5` and `rows = 90` (18 result groups × 5) should match. Mean exec time and buffer counters are environment-dependent and only comparable when measured on the same host under the same warm-up. The window is relative to `now()`, so seeded orders begin to fall out of a 45-day window as days pass, which changes `rows`; compare on the same day, or widen `REPORT_DAYS`.

## Captured 2026-12-14T08:06:42Z

### Server version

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

### Row counts

```
 table_name  | row_count 
-------------+-----------
 customers   |       120
 products    |         6
 orders      |      2400
 order_items |      7200
 order_audit |      4800
(5 rows)

  status   | count 
-----------+-------
 processed |  2400
(1 row)

   event   | count 
-----------+-------
 created   |  2400
 processed |  2400
(2 rows)

```

### Per-table checksums (md5 of rows as text, UTC, ISO dates)

```
 table_name  |             checksum             
-------------+----------------------------------
 customers   | 684485a7ef3ecb59b311974830b06a50
 products    | d475a5226496af43815830bd1ecbb530
 orders      | fe0e45a7a03140e1171c46fd18d8524e
 order_items | 208c0231412a1d74e388ccc6fc185a9c
 order_audit | b06ca824ff88085a5a14c9116a345915
(5 rows)

```

### Identity sequences (next value without consuming it)

```
 table_name |   sequencename   | last_value | next_value | max_id 
------------+------------------+------------+------------+--------
 customers  | customers_id_seq |        120 |        121 |    120
 orders     | orders_id_seq    |       2400 |       2401 |   2400
 products   | products_id_seq  |          6 |          7 |      6
(3 rows)

```

### Extensions

```
        name        | installed_version | default_version 
--------------------+-------------------+-----------------
 pg_stat_statements | 1.9               | 1.9
 pg_trgm            | 1.3               | 1.6
(2 rows)

```

### Schema public ACLs (\dn+ public)

```
                          List of schemas
  Name  |  Owner   |  Access privileges   |      Description       
--------+----------+----------------------+------------------------
 public | postgres | postgres=UC/postgres+| standard public schema
        |          | =UC/postgres         | 
(1 row)

```

### orders_app password verifier type and HBA (hash never printed)

```
  rolname   | verifier_prefix | verifier_type 
------------+-----------------+---------------
 orders_app | md5             | md5
(1 row)

 password_encryption 
---------------------
 md5
(1 row)

 type  |   database    | user_name |  address  | auth_method 
-------+---------------+-----------+-----------+-------------
 local | {all}         | {all}     |           | trust
 host  | {all}         | {all}     | 127.0.0.1 | md5
 host  | {all}         | {all}     | ::1       | md5
 local | {replication} | {all}     |           | trust
 host  | {replication} | {all}     | 127.0.0.1 | md5
 host  | {replication} | {all}     | ::1       | md5
 host  | {all}         | {all}     | all       | md5
(7 rows)

```

### Sales report (pg_stat_statements via db/report-baseline.sql)

```
seed: 2400 orders; report window: 45 days; warm-up calls: 5
result groups per call: 18
-[ RECORD 1 ]----+-----------------------------------------------------------------------------------
queryid          | -8901304422834772638
calls            | 5
rows             | 90
total_exec_time  | 106.242637
mean_exec_time   | 21.2485274
shared_blks_hit  | 156235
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
