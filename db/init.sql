CREATE ROLE orders_app LOGIN PASSWORD 'orders_demo';
GRANT CONNECT ON DATABASE orders TO orders_app;

CREATE EXTENSION pg_trgm VERSION '1.3';
CREATE EXTENSION pg_stat_statements;
