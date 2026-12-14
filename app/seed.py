import argparse

from app.db import connect

PRODUCTS = [
    ("MUG", "Ceramic Travel Mug", 1499),
    ("BAG", "Canvas Tote Bag", 1899),
    ("BOOK", "Pocket Grid Notebook", 799),
    ("PEN", "Refillable Fountain Pen", 2499),
    ("LAMP", "Adjustable Desk Lamp", 4499),
    ("TRAY", "Cork Desktop Tray", 1299),
]


def seed(conn, order_count):
    conn.execute("""
        INSERT INTO customers (email, name, region)
        SELECT 'customer' || n || '@example.test', 'Customer ' || n,
               (ARRAY['west', 'east', 'central'])[1 + n % 3]
        FROM generate_series(1, 120) n
        ON CONFLICT (email) DO NOTHING
    """)
    with conn.cursor() as cursor:
        cursor.executemany("""
            INSERT INTO products (sku, name, price_cents) VALUES (%s, %s, %s)
            ON CONFLICT (sku) DO NOTHING
        """, PRODUCTS)

    return conn.execute("""
        WITH new_orders AS (
            INSERT INTO orders (customer_id, created_at)
            SELECT c.id, now() - make_interval(days => n %% 45)
            FROM generate_series(1, %s) n
            JOIN customers c ON c.email = 'customer' || (1 + n %% 120) || '@example.test'
            RETURNING id, created_at
        ), new_items AS (
            INSERT INTO order_items (order_id, product_id, quantity, unit_price_cents)
            SELECT o.id, p.id, 1 + ((o.id + product_slot.slot) %% 5), p.price_cents
            FROM new_orders o
            CROSS JOIN generate_series(0, 2) product_slot(slot)
            JOIN products p ON p.sku = (ARRAY['MUG', 'BAG', 'BOOK', 'PEN', 'LAMP', 'TRAY'])
                [1 + ((o.id + product_slot.slot) %% 6)]
        )
        INSERT INTO order_audit (order_id, event, recorded_at)
        SELECT id, 'created', created_at FROM new_orders
    """, (order_count,)).rowcount


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--orders", type=int, default=2400)
    args = parser.parse_args()
    if args.orders < 1:
        parser.error("--orders must be positive")

    with connect() as conn:
        count = seed(conn, args.orders)
    print(f"Seeded {count} orders")


if __name__ == "__main__":
    main()
