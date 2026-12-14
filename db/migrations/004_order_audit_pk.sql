-- Logical replication needs a replica identity to publish UPDATE/DELETE.
-- Adding the identity column rewrites the table and backfills existing rows.
ALTER TABLE public.order_audit
    ADD COLUMN id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY;
