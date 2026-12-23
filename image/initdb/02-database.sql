REVOKE ALL ON DATABASE myjcard FROM PUBLIC;
GRANT CONNECT ON DATABASE myjcard
TO myjcard_owner, myjcard_app, myjcard_ro, myjcard_backup, myjcard_metrics;
GRANT EXECUTE ON FUNCTION pg_ls_waldir() TO myjcard_metrics;

REVOKE EXECUTE ON FUNCTION
lo_creat(integer),
lo_create(oid),
lo_from_bytea(oid, bytea),
lo_put(oid, bigint, bytea),
lowrite(integer, bytea),
lo_truncate(integer, integer),
lo_truncate64(integer, bigint)
FROM PUBLIC;

CREATE SCHEMA IF NOT EXISTS app AUTHORIZATION myjcard_owner;
ALTER SCHEMA app OWNER TO myjcard_owner;

ALTER DEFAULT PRIVILEGES FOR ROLE myjcard_owner IN SCHEMA app
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO myjcard_app;
ALTER DEFAULT PRIVILEGES FOR ROLE myjcard_owner IN SCHEMA app
GRANT USAGE, SELECT ON SEQUENCES TO myjcard_app;
GRANT USAGE ON SCHEMA app TO myjcard_app, myjcard_ro;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
