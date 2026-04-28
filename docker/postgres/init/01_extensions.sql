-- Bootstrap extensions required by the spec. Loaded once on first container start
-- (Postgres entrypoint runs every *.sql under /docker-entrypoint-initdb.d/).
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pgstattuple;
CREATE EXTENSION IF NOT EXISTS pg_wait_sampling;
