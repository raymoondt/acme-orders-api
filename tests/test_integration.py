import json
import os
import time
from pathlib import Path
from urllib.error import URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen

import pytest

from app.db import connect


def request(path, body=None):
    base_url = os.environ.get("API_BASE_URL", "http://127.0.0.1:8000")
    data = None if body is None else json.dumps(body).encode()
    req = Request(f"{base_url}{path}", data=data, headers={"Content-Type": "application/json"})
    with urlopen(req, timeout=5) as response:
        return response.status, json.load(response)


def eventually(action, predicate, retries=30):
    for _ in range(retries):
        try:
            result = action()
        except URLError:
            pass
        else:
            if predicate(result):
                return result
        time.sleep(0.5)
    pytest.fail("Timed out waiting for the application")


def test_migrations_are_owned_by_application_role():
    with connect() as conn:
        role = conn.execute("SELECT current_user AS name, rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()
        owner = conn.execute("""
            SELECT tableowner FROM pg_tables WHERE schemaname = 'public' AND tablename = 'orders'
        """).fetchone()
        versions = conn.execute("SELECT version FROM schema_migrations ORDER BY version").fetchall()

    assert role == {"name": "orders_app", "rolsuper": False}
    assert owner == {"tableowner": "orders_app"}
    assert versions == [
        {"version": "001_orders.sql"},
        {"version": "002_customer_lookup.sql"},
        {"version": "003_lookup_search_path.sql"},
        {"version": "004_order_audit_pk.sql"},
    ]


def test_order_through_api_and_worker():
    status, health = eventually(lambda: request("/health"), lambda result: result[0] == 200)
    assert status == 200
    assert health["status"] == "ok"
    assert health["postgres"]

    _, products = request("/products?" + urlencode({"q": "ceramic travel mug"}))
    assert products[0]["sku"] == "MUG"
    product = products[0]
    status, order = request(
        "/orders",
        {"customer_email": "  CUSTOMER1@EXAMPLE.TEST  ", "items": [{"product_id": product["id"], "quantity": 2}]},
    )
    assert status == 201
    assert order["status"] == "pending"
    _, processed = eventually(
        lambda: request(f"/orders/{order['id']}"),
        lambda result: result[1]["status"] == "processed",
    )
    assert processed["processed_at"]
    assert processed["items"] == [
        {"product_id": product["id"], "quantity": 2, "unit_price_cents": product["price_cents"]}
    ]
    with connect() as conn:
        audit = conn.execute("""
            SELECT event FROM order_audit WHERE order_id = %s ORDER BY recorded_at, event
        """, (order["id"],)).fetchall()
    assert audit == [{"event": "created"}, {"event": "processed"}]


def test_sales_report_is_visible_in_pg_stat_statements():
    eventually(lambda: request("/health"), lambda result: result[0] == 200)
    status, report = eventually(lambda: request("/reports/sales?days=45"), lambda result: bool(result[1]))
    assert status == 200
    assert {row["region"] for row in report} <= {"west", "east", "central"}
    assert all(row["revenue_cents"] > 0 and row["units_sold"] >= row["order_count"] > 0 for row in report)
    assert [row["revenue_cents"] for row in report] == sorted(
        (row["revenue_cents"] for row in report), reverse=True
    )

    baseline = Path(__file__).resolve().parents[1] / "db" / "report-baseline.sql"
    with connect() as conn:
        stats = conn.execute(baseline.read_text()).fetchall()
    assert stats
    assert all(row["calls"] >= 1 and row["mean_exec_time"] > 0 for row in stats)
