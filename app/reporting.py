# order_items has PRIMARY KEY (order_id, product_id) and products.sku is
# UNIQUE, so a (region, sku) group holds at most one row per order and
# count(*) equals count(DISTINCT o.id). With DISTINCT, PostgreSQL 16+ sorts
# the whole join by (region, sku, o.id) for a presorted aggregate, which made
# the report about 65% slower on 18 than on 14 (docs/pg18-perf.md).
SALES_BY_REGION = """
    SELECT c.region, p.sku, count(*) AS order_count,
           sum(oi.quantity) AS units_sold,
           sum(oi.quantity::bigint * oi.unit_price_cents)::bigint AS revenue_cents
    FROM orders o
    JOIN customers c ON c.id = o.customer_id
    JOIN order_items oi ON oi.order_id = o.id
    JOIN products p ON p.id = oi.product_id
    WHERE o.status = 'processed'
      AND o.created_at >= now() - make_interval(days => %s)
    GROUP BY c.region, p.sku
    ORDER BY revenue_cents DESC, c.region, p.sku
"""


def sales_by_region(conn, days):
    return conn.execute(SALES_BY_REGION, (days,)).fetchall()
