SELECT queryid, calls, rows, total_exec_time, mean_exec_time,
       shared_blks_hit, shared_blks_read, blk_read_time, blk_write_time,
       query
FROM pg_stat_statements
WHERE query LIKE '%JOIN order_items oi ON oi.order_id = o.id%'
  AND query LIKE '%make_interval(days =>%'
  AND query NOT ILIKE '%FROM pg_stat_statements%'
ORDER BY total_exec_time DESC;
