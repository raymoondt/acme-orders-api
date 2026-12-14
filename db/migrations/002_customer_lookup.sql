CREATE FUNCTION email_lookup_key(email text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT
AS $$ SELECT lower(btrim(email)) $$;

CREATE FUNCTION customer_lookup_key(email text) RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT
AS $$
BEGIN
    RETURN email_lookup_key(email);
END;
$$;

CREATE INDEX customers_lookup_key_idx ON customers (customer_lookup_key(email));
