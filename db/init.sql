SET password_encryption = 'scram-sha-256';
CREATE ROLE orders_app LOGIN PASSWORD 'orders_demo';
GRANT CONNECT ON DATABASE orders TO orders_app;

CREATE EXTENSION pg_trgm;
CREATE EXTENSION pg_stat_statements;

-- PG15+ no longer grants CREATE on public to PUBLIC; migrations run as orders_app.
GRANT CREATE ON SCHEMA public TO orders_app;
