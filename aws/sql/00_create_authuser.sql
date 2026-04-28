-- aws/sql/00_create_authuser.sql
-- Idempotent setup for pgbouncer's auth_query user against RDS Postgres.
-- Run this once after RDS is up, BEFORE deploying the pgbouncer chart.
--
-- The auth user owns nothing and can do nothing except answer pgbouncer's
-- auth_query. The function form below is the recommended pattern from the
-- pgbouncer docs:
--
--   1. Create a low-privilege role.
--   2. Create a SECURITY DEFINER function that queries pg_shadow.
--   3. Grant the role EXECUTE on the function.
--
-- Why a function rather than a direct GRANT on pg_shadow:
--   * pg_shadow is a view over pg_authid; PG won't let you GRANT SELECT on
--     pg_authid to anyone other than superusers without a wrapper.
--   * SECURITY DEFINER lets the function run with the owner's privileges
--     (we make the master user the owner) so the auth user can read the
--     SCRAM hash without itself having access to pg_authid.
--
-- After running this SQL:
--   * The application DB user (pgskip) is also created here, with
--     LOGIN + ownership of the pgskip database via the master user's grants.
--   * The pgbouncer chart's Secret needs the SCRAM verifier for the auth
--     user. We compute it server-side via password_hash() and read it back
--     in the runbook step that creates the Kubernetes Secret.

\set ON_ERROR_STOP on

-- Replace these via psql -v on the command line. The runbook shows how.
\if :{?auth_user}
\else
\set auth_user 'pgskip_authuser'
\endif

\if :{?auth_password}
\echo Using provided auth_password.
\else
\echo ERROR: pass -v auth_password=... when running this script. Aborting.
\quit
\endif

\if :{?app_user}
\else
\set app_user 'pgskip'
\endif

\if :{?app_password}
\echo Using provided app_password.
\else
\echo ERROR: pass -v app_password=... when running this script. Aborting.
\quit
\endif

-- Push :auth_user / :app_user through GUCs so DO blocks can read them
-- (psql ':var' substitution doesn't reach inside dollar-quoted blocks).
SELECT set_config('pgskip.auth_user', :'auth_user', false);
SELECT set_config('pgskip.app_user',  :'app_user',  false);

-- ---- Auth user --------------------------------------------------------
DO $$
DECLARE
    auth_user_name text := current_setting('pgskip.auth_user');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = auth_user_name) THEN
        EXECUTE format('CREATE ROLE %I LOGIN', auth_user_name);
    END IF;
END $$;

ALTER ROLE :"auth_user" WITH PASSWORD :'auth_password';

-- ---- App user ---------------------------------------------------------
DO $$
DECLARE
    app_user_name text := current_setting('pgskip.app_user');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = app_user_name) THEN
        EXECUTE format('CREATE ROLE %I LOGIN', app_user_name);
    END IF;
END $$;

ALTER ROLE :"app_user" WITH PASSWORD :'app_password';
GRANT ALL PRIVILEGES ON DATABASE pgskip TO :"app_user";

-- ---- auth_query support ----------------------------------------------
-- Drop and recreate to keep the function definition canonical.
DROP FUNCTION IF EXISTS public.pgbouncer_get_auth(text);

CREATE FUNCTION public.pgbouncer_get_auth(p_usename text)
RETURNS TABLE(usename text, passwd text)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
    SELECT usename::text, passwd::text
    FROM pg_shadow
    WHERE usename = p_usename;
$$;

REVOKE ALL ON FUNCTION public.pgbouncer_get_auth(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.pgbouncer_get_auth(text) TO :"auth_user";

-- pgbouncer's literal auth_query reads pg_shadow directly. We accommodate
-- both styles: a wrapper function (above) AND a view that the auth_user
-- can read. The view approach is what pgbouncer.ini's "SELECT usename,
-- passwd FROM pg_shadow WHERE usename = $1" actually invokes — and PG only
-- lets a non-superuser see their own row in pg_shadow. So we either:
--   (a) use the wrapper function via auth_query = "SELECT * FROM
--       pgbouncer_get_auth($1)", or
--   (b) install the wrapper as a view named pg_shadow in a schema the
--       auth_user has on its search_path.
--
-- We use (a) because it's clearer. Update pgbouncer.ini.tmpl to:
--   auth_query = SELECT usename, passwd FROM public.pgbouncer_get_auth($1)
-- The template ships with the pg_shadow form by default; the runbook step
-- patches it.

-- ---- Required extensions for the study -------------------------------
-- pg_stat_statements: required by the spec §5.
-- pg_wait_sampling:   §7.4 — the entire reason for Phase 1.
-- pgstattuple:        §5 bloat queries.
-- auto_explain:       §6 — captures slow plans (the parameter group also
--                     loads it via shared_preload_libraries; CREATE
--                     EXTENSION is unnecessary because it's a hook, not a
--                     view, but harmless if attempted).
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pgstattuple;

-- pg_wait_sampling intentionally omitted: RDS Postgres (and Aurora Postgres)
-- do not whitelist it in shared_preload_libraries. We rely on Performance
-- Insights for wait-event attribution on AWS — see docs/db-design-spec.md
-- §7.4. The Phase 0 Docker stack uses pg_wait_sampling directly because
-- that environment has no extension restrictions.

-- Sanity: list the extensions and the auth user.
\echo Extensions:
SELECT extname, extversion FROM pg_extension ORDER BY extname;

\echo Auth user roles:
SELECT rolname, rolsuper, rolcanlogin FROM pg_roles
WHERE rolname IN (:'auth_user', :'app_user')
ORDER BY rolname;
