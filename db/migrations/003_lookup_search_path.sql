-- PG17+ maintenance (REINDEX, VACUUM, ANALYZE, autovacuum, pg_upgrade/restore)
-- runs index expressions with search_path = pg_catalog, pg_temp.
CREATE OR REPLACE FUNCTION public.email_lookup_key(email text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, public
AS $$ SELECT lower(btrim(email)) $$;

CREATE OR REPLACE FUNCTION public.customer_lookup_key(email text) RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, public
AS $$
BEGIN
    RETURN public.email_lookup_key(email);
END;
$$;

REINDEX INDEX public.customers_lookup_key_idx;
