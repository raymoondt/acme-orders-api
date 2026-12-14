-- pg_stat_statements 17+ renamed blk_read_time/blk_write_time to shared_blk_read_time/shared_blk_write_time;
-- read whichever key exists so 14 and 18 return the same columns.
SELECT queryid, calls, rows, total_exec_time, mean_exec_time,
       shared_blks_hit, shared_blks_read,
       COALESCE(to_jsonb(s) ->> 'shared_blk_read_time', to_jsonb(s) ->> 'blk_read_time')::double precision AS blk_read_time,
       COALESCE(to_jsonb(s) ->> 'shared_blk_write_time', to_jsonb(s) ->> 'blk_write_time')::double precision AS blk_write_time,
       query
FROM pg_stat_statements s
WHERE query LIKE '%JOIN order_items oi ON oi.order_id = o.id%'
  AND query LIKE '%make_interval(days =>%'
  AND query NOT ILIKE '%FROM pg_stat_statements%'
ORDER BY total_exec_time DESC;
