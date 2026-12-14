import logging
import time

from app.db import connect

logger = logging.getLogger(__name__)


def process_batch(conn, batch_size=100):
    return conn.execute("""
        WITH next_orders AS (
            SELECT id FROM orders
            WHERE status = 'pending'
            ORDER BY id
            LIMIT %s FOR UPDATE SKIP LOCKED
        ), processed AS (
            UPDATE orders o
            SET status = 'processed', processed_at = now()
            FROM next_orders n WHERE o.id = n.id
            RETURNING o.id
        )
        INSERT INTO order_audit (order_id, event)
        SELECT id, 'processed' FROM processed
        RETURNING order_id
    """, (batch_size,)).rowcount


def main():
    logging.basicConfig(level=logging.INFO)
    while True:
        with connect() as conn:
            count = process_batch(conn)
        if count:
            logger.info("Processed %d orders", count)
        else:
            time.sleep(1)


if __name__ == "__main__":
    main()
