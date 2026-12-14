-- Plans of the sales report (app/reporting.py SALES_BY_REGION, 45 days) before
-- and after the count(*) rewrite, and the settings that can change them. Run as postgres on 14 and on 18 and diff.
-- The report runs as orders_app; pg_settings is read the same way.
\pset pager off
SELECT current_setting('server_version') AS server_version;

-- Settings changed from their built-in default (config file, command line, initdb, environment).
SELECT name, setting, unit, source FROM pg_settings
WHERE source NOT IN ('default', 'override', 'client', 'session')
ORDER BY name;

-- Defaults relevant to the hypotheses (JIT, async I/O, planner, memory).
SELECT name, setting, unit, source FROM pg_settings
WHERE name IN ('jit', 'jit_above_cost', 'jit_inline_above_cost', 'jit_optimize_above_cost',
               'io_method', 'io_workers', 'io_combine_limit', 'effective_io_concurrency',
               'maintenance_io_concurrency', 'data_checksums', 'shared_buffers', 'work_mem',
               'hash_mem_multiplier', 'effective_cache_size', 'random_page_cost',
               'max_parallel_workers_per_gather', 'enable_memoize', 'enable_incremental_sort',
               'enable_presorted_aggregate', 'enable_group_by_reordering', 'enable_distinct_reordering',
               'enable_self_join_elimination', 'plan_cache_mode', 'track_io_timing',
               'pg_stat_statements.track_planning', 'huge_pages', 'wal_level')
ORDER BY name;

-- Warm up so the measured run reads only from shared buffers.
SELECT count(*) FROM orders o JOIN order_items oi ON oi.order_id = o.id;

-- Before: count(DISTINCT o.id), as in docs/pg18-rehearsal.md.
EXPLAIN (ANALYZE, BUFFERS, SETTINGS, VERBOSE, COSTS)
SELECT c.region, p.sku, count(DISTINCT o.id) AS order_count,
       sum(oi.quantity) AS units_sold,
       sum(oi.quantity::bigint * oi.unit_price_cents)::bigint AS revenue_cents
FROM orders o
JOIN customers c ON c.id = o.customer_id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p ON p.id = oi.product_id
WHERE o.status = 'processed'
  AND o.created_at >= now() - make_interval(days => 45)
GROUP BY c.region, p.sku
ORDER BY revenue_cents DESC, c.region, p.sku;

-- After: count(*), the current app/reporting.py query.
EXPLAIN (ANALYZE, BUFFERS, SETTINGS, VERBOSE, COSTS)
SELECT c.region, p.sku, count(*) AS order_count,
       sum(oi.quantity) AS units_sold,
       sum(oi.quantity::bigint * oi.unit_price_cents)::bigint AS revenue_cents
FROM orders o
JOIN customers c ON c.id = o.customer_id
JOIN order_items oi ON oi.order_id = o.id
JOIN products p ON p.id = oi.product_id
WHERE o.status = 'processed'
  AND o.created_at >= now() - make_interval(days => 45)
GROUP BY c.region, p.sku
ORDER BY revenue_cents DESC, c.region, p.sku;
