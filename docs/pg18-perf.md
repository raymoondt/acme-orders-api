# Sales report on PostgreSQL 18: repeated measurement, plans and fix

Plan step s4.4 (stacked on the rehearsal, `docs/pg18-rehearsal.md`). The rehearsal saw the sales report (`app.reporting.sales_by_region`, 45 days) at a mean of 10.517 ms on 18 vs 6.678 ms on 14 from one 5-call sample per side. This page repeats the measurement over 3 runs × 50 calls per side, compares the plans and settings, and fixes the cause.

All numbers are from one local run on 2026-12-14: Docker on a shared 8-vCPU Linux VM, `postgres:14` = 14.25, `postgres:18` = 18.7, default 2,400-order seed. The stacks were disposable and have been removed.

## Conclusion

- **The regression is a planner change, not I/O, JIT or connections.** For `count(DISTINCT o.id) ... GROUP BY c.region, p.sku`, 18 sorts all 7,200 joined rows by `(c.region, p.sku, o.id)` so that the `GroupAggregate` gets presorted input for the `DISTINCT` (the presorted-aggregate optimisation and its `enable_presorted_aggregate` switch, which 14 does not have; the PostgreSQL 16 release notes introduce both). 14 sorts by `(c.region, p.sku)` only and sorts `o.id` inside each of the 18 groups. With only 18 distinct `(region, sku)` keys the two-key sort is cheap; the three-key sort, whose keys are all distinct, costs about 6 ms on **either** version (measured below). The plans are otherwise identical.
- **Fix: `count(DISTINCT o.id)` → `count(*)` in `app/reporting.py`.** `order_items` has `PRIMARY KEY (order_id, product_id)` and `products.sku` is `UNIQUE`, so each `(region, sku)` group holds at most one row per order and the two counts are equal. The report result checksum is identical before and after, on both versions. The planner then uses a `HashAggregate` with no sort of the join.
- **After the fix, 18 is about 9% faster than 14** (median exec 2.689 vs 2.986 ms with a fresh connection per call, 2.591 vs 2.821 ms on a reused connection). Before the fix 18 was 64–68% slower. Whether the remaining numbers are acceptable for cutover is for the reviewer to decide.

## Data parity

Fresh stacks built the same way as the rehearsal: seed a 14 stack (2,400 orders), `scripts/pg18-replicate-setup.sh`, `PARITY_DIR=… scripts/pg18-cutover.sh` (parity gate passed). The cutover's first test order on 18 (id 2401 and its items/audit rows) was then deleted on 18 so that both sides hold the same rows, and the 18 api/worker were stopped like 14's, so the report was the only workload on both servers.

| Table | 14 | 18 |
| --- | --- | --- |
| customers | `684485a7ef3ecb59b311974830b06a50` | `684485a7ef3ecb59b311974830b06a50` |
| products | `d475a5226496af43815830bd1ecbb530` | `d475a5226496af43815830bd1ecbb530` |
| orders | `f9dea1b133e416cf322c4d765bebedc0` | `f9dea1b133e416cf322c4d765bebedc0` |
| order_items | `208c0231412a1d74e388ccc6fc185a9c` | `208c0231412a1d74e388ccc6fc185a9c` |
| order_audit | `36ba2eccb3917f83ad8e81bc2f876918` | `36ba2eccb3917f83ad8e81bc2f876918` |
| Report result (18 groups), every call, old and new query | `8a5ce6893b8de5cdd1333152ef236fe7` | `8a5ce6893b8de5cdd1333152ef236fe7` |

Checksums use `CHECKSUM_SQL` from `scripts/pg18-env.sh`. The report checksum is the md5 that `scripts/capture-baseline.sh` computes; `scripts/report-bench.sh` computes it on every call and printed a single value in all 14 runs listed below. In SQL, `md5(string_agg(t::text, ','))` over the old and the new query also matched on both versions (`a2ba096a39db98bea2b2372d768fa8aa`).

The physical layout differs: the 14 tables are larger (680 KB vs 590 KB heap for orders, order_items, customers and products; the orders scan touches 34 vs 23 buffers) because the 14 worker updated every order, while 18 received a compact initial copy. That favours 18, and it explains the rehearsal's 455 vs 400 buffer hits.

## How it was measured

`scripts/report-bench.sh` runs `ANALYZE`, then `RUNS` (3) × `CALLS` (50) calls of `app.reporting.sales_by_region(conn, 45)` from a one-off api container, so it uses the app's SQL and driver (psycopg 3.2.9). For every call it records:

- **exec**: the statement's `total_exec_time` delta in `pg_stat_statements` (reset at the start of each run, read on a separate `postgres` connection after each call; the script asserts exactly one execution per call);
- **wall**: client-side time around the call. In `MODE=fresh` that includes opening the connection (like the API and `REPORT_VIA=app`); in `MODE=reuse` the run keeps one connection.

```sh
COMPOSE_PROJECT_NAME=acme-pg14 POSTGRES_IMAGE=postgres:14 PGDATA_VOLUME=pgdata PGDATA_MOUNT=/var/lib/postgresql/data \
  MODE=fresh scripts/report-bench.sh
COMPOSE_PROJECT_NAME=acme-pg18 API_PORT=8001 MODE=fresh scripts/report-bench.sh
```

Sides were run back to back in the order 14 fresh, 18 fresh, 14 reuse, 18 reuse; a second reuse round per side (old query, rebuilt image) was run after the experiments and the after-fix runs. Spread is given as min–max, interquartile range (IQR) and the range of the three per-run medians.

## Before the fix (`count(DISTINCT o.id)`, as in the rehearsal)

Execution time from `pg_stat_statements`, ms, 150 calls per row:

| Side, mode | median | p95 | min–max | IQR | per-run medians |
| --- | ---: | ---: | --- | ---: | --- |
| 14, fresh connection | 6.065 | 13.972 | 5.260–34.622 | 1.858 | 6.109 / 6.903 / 5.621 |
| 18, fresh connection | **9.973** (+64%) | 16.205 | 8.969–22.939 | 1.455 | 9.570 / 10.756 / 10.396 |
| 14, reused connection | 5.587 | 8.000 | 5.011–16.121 | 0.373 | 5.538 / 5.584 / 5.781 |
| 18, reused connection | **9.294** (+66%) | 15.401 | 8.440–28.729 | 0.810 | 9.443 / 9.144 / 9.180 |
| 14, reused, round 2 | 5.122 | 5.459 | 4.879–6.302 | 0.175 | 5.122 / 5.110 / 5.129 |
| 18, reused, round 2 | **8.582** (+68%) | 9.056 | 8.238–16.200 | 0.276 | 8.602 / 8.478 / 8.635 |

Wall-clock time per call, ms:

| Side, mode | median | p95 | min–max | IQR |
| --- | ---: | ---: | --- | ---: |
| 14, fresh connection | 15.918 | 35.030 | 13.662–69.109 | 6.190 |
| 18, fresh connection | 20.312 (+28%) | 30.828 | 18.024–38.841 | 3.029 |
| 14, reused connection | 6.200 | 9.592 | 5.525–16.829 | 0.525 |
| 18, reused connection | 9.949 (+60%) | 15.795 | 8.925–29.336 | 1.004 |
| 14, reused, round 2 | 5.634 | 6.256 | 5.257–8.360 | 0.407 |
| 18, reused, round 2 | 9.145 (+62%) | 9.962 | 8.603–18.042 | 0.473 |

The gap is far larger than the run-to-run spread on either side, and it does not depend on the connection mode. The rehearsal's +57.5% (means of 5 calls) is consistent with it.

## Plans

`db/report-explain.sql` prints the settings and runs `EXPLAIN (ANALYZE, BUFFERS, SETTINGS, VERBOSE)` for the old and the new query (literal `'processed'` and 45 days, after a warm-up scan). Run it as `postgres` on each side:

```sh
docker compose -p acme-pg14 exec -T db psql -X -U postgres -d orders < db/report-explain.sql
```

Diff of the old query's plans (everything else, including join order, join methods, row counts and hash sizes, is identical):

```diff
  Sort  (rows=18)   Sort Key: revenue_cents DESC, c.region, p.sku
    ->  GroupAggregate   Group Key: c.region, p.sku
          ->  Sort  (rows=7200)
-               Sort Key: c.region, p.sku                 -- 14: done at 6.576 ms, 2.7 ms above its input
-               Sort Method: quicksort  Memory: 755kB
+               Sort Key: c.region, p.sku, o.id           -- 18: done at 10.319 ms, 6.9 ms above its input
+               Sort Method: quicksort  Memory: 530kB
                ->  Hash Join (oi.product_id = p.id) -> Hash Join (o.customer_id = c.id) -> Hash Join (oi.order_id = o.id)
                      Seq Scan order_items / orders / customers / products
- Execution Time: 7.983 ms        (14, shared hit=86)
+ Execution Time: 11.154 ms       (18, shared hit=75)
```

`SETTINGS` printed no planner settings on either side (all planner settings are at their defaults). On 14 the `GroupAggregate` itself took about 1.3 ms including its per-group `DISTINCT` sorts; on 18 about 0.8 ms. Times under `EXPLAIN ANALYZE` with per-node timing are higher than the `pg_stat_statements` numbers because of the instrumentation; the new query measured 4.807 ms (14) and 4.511 ms (18) this way.

Neither plan has a JIT section: the total cost is about 900, below `jit_above_cost` (100000).

### Checks of the mechanism

| Experiment (old query unless noted) | 14 | 18 |
| --- | --- | --- |
| `EXPLAIN ANALYZE` (TIMING OFF), 3 runs, ms | 5.76 / 5.71 / 5.57 | 9.30 / 8.98 / 9.02 |
| same with `SET jit = off` | 5.41 / 5.46 | 9.02 / 8.87 |
| same with `SET enable_presorted_aggregate = off` | parameter does not exist | **4.95 / 5.13 / 5.20**, sort key back to `(c.region, p.sku)` |
| Sort only, 7,200 `(region, sku, id)` rows in a temp table: `ORDER BY region, sku` | 1.72 / 1.82 | 1.79 / 2.06 |
| `ORDER BY region, sku, id` | 6.12 / 6.29 | 6.09 / 6.20 |
| `ORDER BY region COLLATE "C", sku COLLATE "C", id` | 6.80 / 6.13 | 6.40 / 6.28 |
| New query (`count(*)`), `HashAggregate` | 3.18 / 3.15 / 2.99 | 2.83 / 2.96 / 2.83 |

The three-key sort costs the same on both versions, and collation does not change it (both databases use `en_US.utf8`; 18 with the libc provider). 18 is slower only because its planner picks that sort.

`scripts/report-bench.sh` with the old query on 18 (150 calls each):

| 18 variant | exec median | p95 | min–max | IQR | per-run medians | wall median |
| --- | ---: | ---: | --- | ---: | --- | ---: |
| `ALTER ROLE orders_app SET enable_presorted_aggregate = off`, reused | 4.629 | 5.019 | 4.434–5.908 | 0.195 | 4.621 / 4.632 / 4.625 | 5.108 |
| same, fresh connection | 4.987 | 5.394 | 4.760–10.151 | 0.194 | 4.999 / 5.000 / 4.948 | 13.895 |
| `io_method = 'sync'` (`ALTER SYSTEM` + restart), reused | 8.684 | 10.188 | 8.354–13.942 | 0.386 | 8.739 / 8.631 / 8.752 | 9.255 |

The role setting was reset and `io_method` set back to `worker` (restart) before the next measurements.

## Settings diff

Non-default settings (`pg_settings` where the source is not `default`, `override`, `client` or `session`). Both read `db/postgresql.conf`; the only difference is `max_stack_depth = 2048kB` from the environment on 14, which does not affect this query.

<details><summary>14</summary>

```
name           |      setting       | unit |        source
--------------------------+--------------------+------+----------------------
 listen_addresses         | *                  |      | configuration file
 max_replication_slots    | 4                  |      | configuration file
 max_stack_depth          | 2048               | kB   | environment variable
 max_wal_senders          | 4                  |      | configuration file
 password_encryption      | scram-sha-256      |      | configuration file
 shared_preload_libraries | pg_stat_statements |      | configuration file
 track_io_timing          | on                 |      | configuration file
 wal_level                | logical            |      | configuration file
(8 rows)

               name                | setting | unit |       source
-----------------------------------+---------+------+--------------------
 data_checksums                    | off     |      | override
 effective_cache_size              | 524288  | 8kB  | default
 effective_io_concurrency          | 1       |      | default
 enable_incremental_sort           | on      |      | default
 enable_memoize                    | on      |      | default
 hash_mem_multiplier               | 1       |      | default
 huge_pages                        | try     |      | default
 jit                               | on      |      | default
 jit_above_cost                    | 100000  |      | default
 jit_inline_above_cost             | 500000  |      | default
 jit_optimize_above_cost           | 500000  |      | default
 maintenance_io_concurrency        | 10      |      | default
 max_parallel_workers_per_gather   | 2       |      | default
 pg_stat_statements.track_planning | off     |      | default
 plan_cache_mode                   | auto    |      | default
 random_page_cost                  | 4       |      | default
 shared_buffers                    | 1024    | 8kB  | default
 track_io_timing                   | on      |      | configuration file
 wal_level                         | logical |      | configuration file
 work_mem                          | 4096    | kB   | default
(20 rows)
```
</details>

<details><summary>18</summary>

```
name           |      setting       | unit |       source
--------------------------+--------------------+------+--------------------
 listen_addresses         | *                  |      | configuration file
 max_replication_slots    | 4                  |      | configuration file
 max_wal_senders          | 4                  |      | configuration file
 password_encryption      | scram-sha-256      |      | configuration file
 shared_preload_libraries | pg_stat_statements |      | configuration file
 track_io_timing          | on                 |      | configuration file
 wal_level                | logical            |      | configuration file
(7 rows)

               name                | setting | unit |       source
-----------------------------------+---------+------+--------------------
 data_checksums                    | on      |      | default
 effective_cache_size              | 524288  | 8kB  | default
 effective_io_concurrency          | 16      |      | default
 enable_distinct_reordering        | on      |      | default
 enable_group_by_reordering        | on      |      | default
 enable_incremental_sort           | on      |      | default
 enable_memoize                    | on      |      | default
 enable_presorted_aggregate        | on      |      | default
 enable_self_join_elimination      | on      |      | default
 hash_mem_multiplier               | 2       |      | default
 huge_pages                        | try     |      | default
 io_combine_limit                  | 16      | 8kB  | default
 io_method                         | worker  |      | default
 io_workers                        | 3       |      | default
 jit                               | on      |      | default
 jit_above_cost                    | 100000  |      | default
 jit_inline_above_cost             | 500000  |      | default
 jit_optimize_above_cost           | 500000  |      | default
 maintenance_io_concurrency        | 16      |      | default
 max_parallel_workers_per_gather   | 2       |      | default
 pg_stat_statements.track_planning | off     |      | default
 plan_cache_mode                   | auto    |      | default
 random_page_cost                  | 4       |      | default
 shared_buffers                    | 16384   | 8kB  | default
 track_io_timing                   | on      |      | configuration file
 wal_level                         | logical |      | configuration file
 work_mem                          | 4096    | kB   | default
(27 rows)
```
</details>

Relevant defaults that differ:

| Setting | 14 | 18 | Effect on this report |
| --- | --- | --- | --- |
| `enable_presorted_aggregate` | (not available) | on | **cause**, see above |
| `enable_group_by_reordering`, `enable_distinct_reordering`, `enable_self_join_elimination` | (not available) | on | none: GROUP BY order and plan shape match 14 apart from the sort key |
| `io_method` / `io_workers` / `io_combine_limit` | (not available) | worker / 3 / 128 kB | none measured: `sync` gave the same time, and the report reads 0 blocks from disk |
| `effective_io_concurrency` / `maintenance_io_concurrency` | 1 / 10 | 16 / 16 | none: only used for prefetching reads |
| `data_checksums` | off | on (initdb default in 18) | not measured; checksums are verified when a page is read from disk, and the report had 0 reads |
| `shared_buffers` | 8 MB (1024 × 8 kB) | 128 MB | none here: the data is about 1 MB and fully cached on both; worth checking on production sizing |
| `hash_mem_multiplier` | 1 | 2 | none: every hash is 1 batch on both |
| `jit` / `jit_above_cost` | on / 100000 | on / 100000 | none: cost ≈ 900, no JIT in either plan; `jit = off` changed nothing |

## Hypotheses from the ticket

| Hypothesis | Result | Evidence |
| --- | --- | --- |
| JIT | ruled out | no JIT in the plans (cost below `jit_above_cost`); `SET jit = off` gives the same times |
| PG18 asynchronous I/O (`io_method`, `io_workers`) | ruled out | 0 blocks read; `io_method = 'sync'` on 18 measured 8.684 ms median vs 9.294 / 8.582 ms with `worker` |
| Planner change between 14 and 18 | **confirmed** | sort key `(region, sku, o.id)` on 18; `enable_presorted_aggregate = off` removes the gap; the same sort costs the same on 14 |
| Fresh connection per call | ruled out as the cause | the gap is the same on a reused connection (+66–68% exec); opening a connection adds 8–10 ms wall time on both versions (fresh minus reused medians: 14: 9.7 ms, 18: 10.4 ms before; 8.4 / 8.2 ms after) |
| Physical layout (not in the ticket) | ruled out | 14 has more pages to scan, which favours 18 |

## After the fix (`count(*)`)

Execution time from `pg_stat_statements`, ms, 150 calls per row, same stacks and data:

| Side, mode | median | p95 | min–max | IQR | per-run medians | before → after (median) |
| --- | ---: | ---: | --- | ---: | --- | --- |
| 14, fresh connection | 2.986 | 3.349 | 2.831–5.920 | 0.245 | 2.986 / 3.020 / 2.938 | 6.065 → 2.986 (−51%) |
| 18, fresh connection | 2.689 (−10% vs 14) | 3.095 | 2.628–12.841 | 0.105 | 2.683 / 2.683 / 2.708 | 9.973 → 2.689 (−73%) |
| 14, reused connection | 2.821 | 3.175 | 2.607–4.245 | 0.212 | 2.815 / 2.795 / 2.872 | 5.587 → 2.821 (−50%) |
| 18, reused connection | 2.591 (−8% vs 14) | 3.878 | 2.389–12.836 | 0.385 | 3.060 / 2.545 / 2.532 | 9.294 → 2.591 (−72%) |

Wall-clock time per call, ms:

| Side, mode | median | p95 | min–max | IQR |
| --- | ---: | ---: | --- | ---: |
| 14, fresh connection | 11.711 | 13.915 | 10.730–30.264 | 0.774 |
| 18, fresh connection | 11.362 (−3% vs 14) | 14.404 | 10.881–27.823 | 0.450 |
| 14, reused connection | 3.276 | 3.899 | 2.837–5.651 | 0.390 |
| 18, reused connection | 3.126 (−5% vs 14) | 4.780 | 2.562–14.727 | 0.787 |

18's first reused run had a higher median (3.060 ms) and a 12.8 ms outlier; the other two runs were 2.545 and 2.532 ms. The p95 and max values on both sides include such single-call outliers, typical of a shared VM.

Plan of the new query on both versions: `Sort (revenue_cents DESC, region, sku) -> HashAggregate (Batches: 1) -> the same three hash joins`. No sort of the 7,200 joined rows remains.

`db/report-baseline.sql` still matches the new statement (it filters on the join and `make_interval` text), and the integration suite passed against both stacks with the new query (`3 passed`).

CI on this change (integration on 14 and 18, logical replication 14 → 18): [run 49251061329](https://github.com/raymoondt/acme-orders-api/actions/runs/49251061329), all checks green.

## Alternatives considered

- **`enable_presorted_aggregate = off`** also removes the gap (4.6–5.0 ms on 18). It is a global planner switch that affects every query using `ORDER BY`/`DISTINCT` aggregates, and 14 rejects the parameter, so it cannot go into the shared `db/postgresql.conf` as is. A per-role setting on 18 would work but keeps the slower sort-based plan on both versions.
- **An index** does not help here: every order in the window is read, and the time goes to the sort, not the scans.

## Not covered

- Only the rehearsal's data size (2,400 orders, 7,200 items) was measured, not the CI scale (100,000 orders). The rewrite removes a sort whose cost grows as n log n, so the relative benefit should not shrink with more rows; that is an expectation, not a measurement.
- One VM, one day. The tables give the spread observed here, not a production prediction.

<details><summary>Full EXPLAIN (ANALYZE, BUFFERS, SETTINGS, VERBOSE) output</summary>

### 14, old query

```
                                                                         QUERY PLAN
------------------------------------------------------------------------------------------------------------------------------------------------------------
 Sort  (cost=912.53..912.57 rows=18 width=34) (actual time=7.857..7.862 rows=18 loops=1)
   Output: c.region, p.sku, (count(DISTINCT o.id)), (sum(oi.quantity)), ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint)
   Sort Key: ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint) DESC, c.region, p.sku
   Sort Method: quicksort  Memory: 26kB
   Buffers: shared hit=86
   ->  GroupAggregate  (cost=767.88..912.15 rows=18 width=34) (actual time=6.397..7.832 rows=18 loops=1)
         Output: c.region, p.sku, count(DISTINCT o.id), sum(oi.quantity), (sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint
         Group Key: c.region, p.sku
         Buffers: shared hit=83
         ->  Sort  (cost=767.88..785.88 rows=7200 width=26) (actual time=6.307..6.576 rows=7200 loops=1)
               Output: c.region, p.sku, o.id, oi.quantity, oi.unit_price_cents
               Sort Key: c.region, p.sku
               Sort Method: quicksort  Memory: 755kB
               Buffers: shared hit=83
               ->  Hash Join  (cost=117.84..306.59 rows=7200 width=26) (actual time=0.777..3.876 rows=7200 loops=1)
                     Output: c.region, p.sku, o.id, oi.quantity, oi.unit_price_cents
                     Inner Unique: true
                     Hash Cond: (oi.product_id = p.id)
                     Buffers: shared hit=83
                     ->  Hash Join  (cost=116.70..273.20 rows=7200 width=30) (actual time=0.756..3.058 rows=7200 loops=1)
                           Output: o.id, c.region, oi.quantity, oi.unit_price_cents, oi.product_id
                           Inner Unique: true
                           Hash Cond: (o.customer_id = c.id)
                           Buffers: shared hit=82
                           ->  Hash Join  (cost=112.00..248.93 rows=7200 width=32) (actual time=0.714..2.206 rows=7200 loops=1)
                                 Output: o.id, o.customer_id, oi.quantity, oi.unit_price_cents, oi.product_id
                                 Inner Unique: true
                                 Hash Cond: (oi.order_id = o.id)
                                 Buffers: shared hit=80
                                 ->  Seq Scan on public.order_items oi  (cost=0.00..118.00 rows=7200 width=24) (actual time=0.002..0.432 rows=7200 loops=1)
                                       Output: oi.order_id, oi.product_id, oi.quantity, oi.unit_price_cents
                                       Buffers: shared hit=46
                                 ->  Hash  (cost=82.00..82.00 rows=2400 width=16) (actual time=0.690..0.691 rows=2400 loops=1)
                                       Output: o.id, o.customer_id
                                       Buckets: 4096  Batches: 1  Memory Usage: 145kB
                                       Buffers: shared hit=34
                                       ->  Seq Scan on public.orders o  (cost=0.00..82.00 rows=2400 width=16) (actual time=0.004..0.411 rows=2400 loops=1)
                                             Output: o.id, o.customer_id
                                             Filter: ((o.status = 'processed'::text) AND (o.created_at >= (now() - '45 days'::interval)))
                                             Buffers: shared hit=34
                           ->  Hash  (cost=3.20..3.20 rows=120 width=14) (actual time=0.028..0.029 rows=120 loops=1)
                                 Output: c.region, c.id
                                 Buckets: 1024  Batches: 1  Memory Usage: 14kB
                                 Buffers: shared hit=2
                                 ->  Seq Scan on public.customers c  (cost=0.00..3.20 rows=120 width=14) (actual time=0.004..0.013 rows=120 loops=1)
                                       Output: c.region, c.id
                                       Buffers: shared hit=2
                     ->  Hash  (cost=1.06..1.06 rows=6 width=12) (actual time=0.007..0.008 rows=6 loops=1)
                           Output: p.sku, p.id
                           Buckets: 1024  Batches: 1  Memory Usage: 9kB
                           Buffers: shared hit=1
                           ->  Seq Scan on public.products p  (cost=0.00..1.06 rows=6 width=12) (actual time=0.003..0.004 rows=6 loops=1)
                                 Output: p.sku, p.id
                                 Buffers: shared hit=1
 Query Identifier: 484377279158075607
 Planning:
   Buffers: shared hit=192
 Planning Time: 0.542 ms
 Execution Time: 7.983 ms
```

### 18, old query

```
                                                                          QUERY PLAN
---------------------------------------------------------------------------------------------------------------------------------------------------------------
 Sort  (cost=901.53..901.57 rows=18 width=34) (actual time=11.094..11.097 rows=18.00 loops=1)
   Output: c.region, p.sku, (count(DISTINCT o.id)), (sum(oi.quantity)), ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint)
   Sort Key: ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint) DESC, c.region, p.sku
   Sort Method: quicksort  Memory: 25kB
   Buffers: shared hit=75
   ->  GroupAggregate  (cost=756.88..901.15 rows=18 width=34) (actual time=10.121..11.074 rows=18.00 loops=1)
         Output: c.region, p.sku, count(DISTINCT o.id), sum(oi.quantity), (sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint
         Group Key: c.region, p.sku
         Buffers: shared hit=72
         ->  Sort  (cost=756.88..774.88 rows=7200 width=26) (actual time=10.054..10.319 rows=7200.00 loops=1)
               Output: c.region, p.sku, o.id, oi.quantity, oi.unit_price_cents
               Sort Key: c.region, p.sku, o.id
               Sort Method: quicksort  Memory: 530kB
               Buffers: shared hit=72
               ->  Hash Join  (cost=106.84..295.59 rows=7200 width=26) (actual time=0.700..3.422 rows=7200.00 loops=1)
                     Output: c.region, p.sku, o.id, oi.quantity, oi.unit_price_cents
                     Inner Unique: true
                     Hash Cond: (oi.product_id = p.id)
                     Buffers: shared hit=72
                     ->  Hash Join  (cost=105.70..262.20 rows=7200 width=30) (actual time=0.660..2.651 rows=7200.00 loops=1)
                           Output: o.id, c.region, oi.quantity, oi.unit_price_cents, oi.product_id
                           Inner Unique: true
                           Hash Cond: (o.customer_id = c.id)
                           Buffers: shared hit=71
                           ->  Hash Join  (cost=101.00..237.93 rows=7200 width=32) (actual time=0.615..1.846 rows=7200.00 loops=1)
                                 Output: o.id, o.customer_id, oi.quantity, oi.unit_price_cents, oi.product_id
                                 Inner Unique: true
                                 Hash Cond: (oi.order_id = o.id)
                                 Buffers: shared hit=69
                                 ->  Seq Scan on public.order_items oi  (cost=0.00..118.00 rows=7200 width=24) (actual time=0.004..0.312 rows=7200.00 loops=1)
                                       Output: oi.order_id, oi.product_id, oi.quantity, oi.unit_price_cents
                                       Buffers: shared hit=46
                                 ->  Hash  (cost=71.00..71.00 rows=2400 width=16) (actual time=0.588..0.589 rows=2400.00 loops=1)
                                       Output: o.id, o.customer_id
                                       Buckets: 4096  Batches: 1  Memory Usage: 145kB
                                       Buffers: shared hit=23
                                       ->  Seq Scan on public.orders o  (cost=0.00..71.00 rows=2400 width=16) (actual time=0.004..0.346 rows=2400.00 loops=1)
                                             Output: o.id, o.customer_id
                                             Filter: ((o.status = 'processed'::text) AND (o.created_at >= (now() - '45 days'::interval)))
                                             Buffers: shared hit=23
                           ->  Hash  (cost=3.20..3.20 rows=120 width=14) (actual time=0.029..0.029 rows=120.00 loops=1)
                                 Output: c.region, c.id
                                 Buckets: 1024  Batches: 1  Memory Usage: 14kB
                                 Buffers: shared hit=2
                                 ->  Seq Scan on public.customers c  (cost=0.00..3.20 rows=120 width=14) (actual time=0.007..0.014 rows=120.00 loops=1)
                                       Output: c.region, c.id
                                       Buffers: shared hit=2
                     ->  Hash  (cost=1.06..1.06 rows=6 width=12) (actual time=0.025..0.026 rows=6.00 loops=1)
                           Output: p.sku, p.id
                           Buckets: 1024  Batches: 1  Memory Usage: 9kB
                           Buffers: shared hit=1
                           ->  Seq Scan on public.products p  (cost=0.00..1.06 rows=6 width=12) (actual time=0.020..0.021 rows=6.00 loops=1)
                                 Output: p.sku, p.id
                                 Buffers: shared hit=1
 Query Identifier: 2690800771648020018
 Planning:
   Buffers: shared hit=184
 Planning Time: 0.450 ms
 Execution Time: 11.154 ms
```

### 14, new query

```
                                                                      QUERY PLAN
------------------------------------------------------------------------------------------------------------------------------------------------------
 Sort  (cost=433.23..433.28 rows=18 width=34) (actual time=4.762..4.765 rows=18 loops=1)
   Output: c.region, p.sku, (count(*)), (sum(oi.quantity)), ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint)
   Sort Key: ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint) DESC, c.region, p.sku
   Sort Method: quicksort  Memory: 26kB
   Buffers: shared hit=83
   ->  HashAggregate  (cost=432.59..432.86 rows=18 width=34) (actual time=4.748..4.755 rows=18 loops=1)
         Output: c.region, p.sku, count(*), sum(oi.quantity), (sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint
         Group Key: c.region, p.sku
         Batches: 1  Memory Usage: 24kB
         Buffers: shared hit=83
         ->  Hash Join  (cost=117.84..306.59 rows=7200 width=18) (actual time=0.697..3.598 rows=7200 loops=1)
               Output: c.region, p.sku, oi.quantity, oi.unit_price_cents
               Inner Unique: true
               Hash Cond: (oi.product_id = p.id)
               Buffers: shared hit=83
               ->  Hash Join  (cost=116.70..273.20 rows=7200 width=22) (actual time=0.685..2.811 rows=7200 loops=1)
                     Output: c.region, oi.quantity, oi.unit_price_cents, oi.product_id
                     Inner Unique: true
                     Hash Cond: (o.customer_id = c.id)
                     Buffers: shared hit=82
                     ->  Hash Join  (cost=112.00..248.93 rows=7200 width=24) (actual time=0.662..2.003 rows=7200 loops=1)
                           Output: o.customer_id, oi.quantity, oi.unit_price_cents, oi.product_id
                           Inner Unique: true
                           Hash Cond: (oi.order_id = o.id)
                           Buffers: shared hit=80
                           ->  Seq Scan on public.order_items oi  (cost=0.00..118.00 rows=7200 width=24) (actual time=0.002..0.360 rows=7200 loops=1)
                                 Output: oi.order_id, oi.product_id, oi.quantity, oi.unit_price_cents
                                 Buffers: shared hit=46
                           ->  Hash  (cost=82.00..82.00 rows=2400 width=16) (actual time=0.657..0.658 rows=2400 loops=1)
                                 Output: o.customer_id, o.id
                                 Buckets: 4096  Batches: 1  Memory Usage: 145kB
                                 Buffers: shared hit=34
                                 ->  Seq Scan on public.orders o  (cost=0.00..82.00 rows=2400 width=16) (actual time=0.004..0.367 rows=2400 loops=1)
                                       Output: o.customer_id, o.id
                                       Filter: ((o.status = 'processed'::text) AND (o.created_at >= (now() - '45 days'::interval)))
                                       Buffers: shared hit=34
                     ->  Hash  (cost=3.20..3.20 rows=120 width=14) (actual time=0.021..0.022 rows=120 loops=1)
                           Output: c.region, c.id
                           Buckets: 1024  Batches: 1  Memory Usage: 14kB
                           Buffers: shared hit=2
                           ->  Seq Scan on public.customers c  (cost=0.00..3.20 rows=120 width=14) (actual time=0.002..0.010 rows=120 loops=1)
                                 Output: c.region, c.id
                                 Buffers: shared hit=2
               ->  Hash  (cost=1.06..1.06 rows=6 width=12) (actual time=0.006..0.006 rows=6 loops=1)
                     Output: p.sku, p.id
                     Buckets: 1024  Batches: 1  Memory Usage: 9kB
                     Buffers: shared hit=1
                     ->  Seq Scan on public.products p  (cost=0.00..1.06 rows=6 width=12) (actual time=0.003..0.004 rows=6 loops=1)
                           Output: p.sku, p.id
                           Buffers: shared hit=1
 Query Identifier: -5657423114439473527
 Planning:
   Buffers: shared hit=32
 Planning Time: 0.316 ms
 Execution Time: 4.807 ms
```

### 18, new query

```
                                                                       QUERY PLAN
---------------------------------------------------------------------------------------------------------------------------------------------------------
 Sort  (cost=422.23..422.28 rows=18 width=34) (actual time=4.469..4.471 rows=18.00 loops=1)
   Output: c.region, p.sku, (count(*)), (sum(oi.quantity)), ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint)
   Sort Key: ((sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint) DESC, c.region, p.sku
   Sort Method: quicksort  Memory: 25kB
   Buffers: shared hit=72
   ->  HashAggregate  (cost=421.59..421.86 rows=18 width=34) (actual time=4.454..4.458 rows=18.00 loops=1)
         Output: c.region, p.sku, count(*), sum(oi.quantity), (sum(((oi.quantity)::bigint * oi.unit_price_cents)))::bigint
         Group Key: c.region, p.sku
         Batches: 1  Memory Usage: 32kB
         Buffers: shared hit=72
         ->  Hash Join  (cost=106.84..295.59 rows=7200 width=18) (actual time=0.630..3.305 rows=7200.00 loops=1)
               Output: c.region, p.sku, oi.quantity, oi.unit_price_cents
               Inner Unique: true
               Hash Cond: (oi.product_id = p.id)
               Buffers: shared hit=72
               ->  Hash Join  (cost=105.70..262.20 rows=7200 width=22) (actual time=0.618..2.550 rows=7200.00 loops=1)
                     Output: c.region, oi.quantity, oi.unit_price_cents, oi.product_id
                     Inner Unique: true
                     Hash Cond: (o.customer_id = c.id)
                     Buffers: shared hit=71
                     ->  Hash Join  (cost=101.00..237.93 rows=7200 width=24) (actual time=0.591..1.779 rows=7200.00 loops=1)
                           Output: o.customer_id, oi.quantity, oi.unit_price_cents, oi.product_id
                           Inner Unique: true
                           Hash Cond: (oi.order_id = o.id)
                           Buffers: shared hit=69
                           ->  Seq Scan on public.order_items oi  (cost=0.00..118.00 rows=7200 width=24) (actual time=0.002..0.308 rows=7200.00 loops=1)
                                 Output: oi.order_id, oi.product_id, oi.quantity, oi.unit_price_cents
                                 Buffers: shared hit=46
                           ->  Hash  (cost=71.00..71.00 rows=2400 width=16) (actual time=0.586..0.586 rows=2400.00 loops=1)
                                 Output: o.customer_id, o.id
                                 Buckets: 4096  Batches: 1  Memory Usage: 145kB
                                 Buffers: shared hit=23
                                 ->  Seq Scan on public.orders o  (cost=0.00..71.00 rows=2400 width=16) (actual time=0.004..0.361 rows=2400.00 loops=1)
                                       Output: o.customer_id, o.id
                                       Filter: ((o.status = 'processed'::text) AND (o.created_at >= (now() - '45 days'::interval)))
                                       Buffers: shared hit=23
                     ->  Hash  (cost=3.20..3.20 rows=120 width=14) (actual time=0.022..0.022 rows=120.00 loops=1)
                           Output: c.region, c.id
                           Buckets: 1024  Batches: 1  Memory Usage: 14kB
                           Buffers: shared hit=2
                           ->  Seq Scan on public.customers c  (cost=0.00..3.20 rows=120 width=14) (actual time=0.003..0.010 rows=120.00 loops=1)
                                 Output: c.region, c.id
                                 Buffers: shared hit=2
               ->  Hash  (cost=1.06..1.06 rows=6 width=12) (actual time=0.006..0.007 rows=6.00 loops=1)
                     Output: p.sku, p.id
                     Buckets: 1024  Batches: 1  Memory Usage: 9kB
                     Buffers: shared hit=1
                     ->  Seq Scan on public.products p  (cost=0.00..1.06 rows=6 width=12) (actual time=0.004..0.004 rows=6.00 loops=1)
                           Output: p.sku, p.id
                           Buffers: shared hit=1
 Query Identifier: 1914468262280423757
 Planning:
   Buffers: shared hit=22
 Planning Time: 0.279 ms
 Execution Time: 4.511 ms
```
</details>
