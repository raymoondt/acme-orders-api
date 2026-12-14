from pathlib import Path

from app.db import connect

MIGRATIONS = Path(__file__).resolve().parents[1] / "db" / "migrations"


def main():
    with connect() as conn:
        conn.execute("SELECT pg_advisory_xact_lock(86541997)")
        conn.execute("""
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version text PRIMARY KEY,
                applied_at timestamptz NOT NULL DEFAULT now()
            )
        """)
        applied = {row["version"] for row in conn.execute("SELECT version FROM schema_migrations")}
        for migration in sorted(MIGRATIONS.glob("*.sql")):
            if migration.name not in applied:
                conn.execute(migration.read_text())
                conn.execute("INSERT INTO schema_migrations (version) VALUES (%s)", (migration.name,))
                print(f"Applied {migration.name}")


if __name__ == "__main__":
    main()
