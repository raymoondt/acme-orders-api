from typing import Annotated

from fastapi import FastAPI, HTTPException, Query
from pydantic import BaseModel, Field

from app.db import connect
from app.reporting import sales_by_region

app = FastAPI(title="Acme Orders")


class LineItem(BaseModel):
    product_id: int = Field(gt=0)
    quantity: int = Field(gt=0, le=1000)


class NewOrder(BaseModel):
    customer_email: str = Field(min_length=1, max_length=320)
    items: list[LineItem] = Field(min_length=1, max_length=100)


@app.get("/health")
def health():
    with connect() as conn:
        version = conn.execute("SHOW server_version").fetchone()["server_version"]
    return {"status": "ok", "postgres": version}


@app.get("/products")
def search_products(q: Annotated[str, Query(min_length=1, max_length=100)]):
    with connect() as conn:
        return conn.execute("""
            SELECT id, sku, name, price_cents
            FROM products
            WHERE name %% %s
            ORDER BY similarity(name, %s) DESC, id
            LIMIT 20
        """, (q, q)).fetchall()


@app.post("/orders", status_code=201)
def create_order(body: NewOrder):
    product_ids = [item.product_id for item in body.items]
    if len(product_ids) != len(set(product_ids)):
        raise HTTPException(422, "Product IDs must be unique within an order")

    with connect() as conn:
        customer = conn.execute("""
            SELECT id FROM customers
            WHERE customer_lookup_key(email) = customer_lookup_key(%s)
            ORDER BY id LIMIT 1
        """, (body.customer_email,)).fetchone()
        if customer is None:
            raise HTTPException(404, "Customer not found")
        products = conn.execute("""
            SELECT id, price_cents FROM products WHERE id = ANY(%s)
        """, (product_ids,)).fetchall()
        prices = {product["id"]: product["price_cents"] for product in products}
        if len(prices) != len(product_ids):
            raise HTTPException(404, "Product not found")

        order = conn.execute("""
            INSERT INTO orders (customer_id) VALUES (%s) RETURNING id, status
        """, (customer["id"],)).fetchone()
        with conn.cursor() as cursor:
            cursor.executemany("""
                INSERT INTO order_items (order_id, product_id, quantity, unit_price_cents)
                VALUES (%s, %s, %s, %s)
            """, [
                (order["id"], item.product_id, item.quantity, prices[item.product_id])
                for item in body.items
            ])
        conn.execute("INSERT INTO order_audit (order_id, event) VALUES (%s, 'created')", (order["id"],))
        return order


@app.get("/orders/{order_id}")
def get_order(order_id: int):
    with connect() as conn:
        order = conn.execute("""
            SELECT id, customer_id, status, created_at, processed_at
            FROM orders WHERE id = %s
        """, (order_id,)).fetchone()
        if order is None:
            raise HTTPException(404, "Order not found")
        order["items"] = conn.execute("""
            SELECT product_id, quantity, unit_price_cents
            FROM order_items WHERE order_id = %s ORDER BY product_id
        """, (order_id,)).fetchall()
        return order


@app.get("/reports/sales")
def sales_report(days: Annotated[int, Query(ge=1, le=365)] = 30):
    with connect() as conn:
        return sales_by_region(conn, days)
