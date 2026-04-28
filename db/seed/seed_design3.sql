-- seed_design3.sql — initialise the single offering row.
--
-- Usage:
--   psql -v inventory=100000000 -f seed_design3.sql

\set ON_ERROR_STOP on

\if :{?inventory}
\else
\set inventory 100000000
\endif

\echo Seeding offerings: :inventory shares in a single row...

-- Push :inventory through a GUC so the DO block can read it. (psql ':var'
-- substitution doesn't reach inside dollar-quoted blocks.)
SELECT set_config('pgskip.inventory', :'inventory', false);

INSERT INTO offerings (id, total_shares, available_shares, reserved_shares)
VALUES (1,
        current_setting('pgskip.inventory')::bigint,
        current_setting('pgskip.inventory')::bigint,
        0)
ON CONFLICT (id) DO UPDATE SET
    total_shares     = EXCLUDED.total_shares,
    available_shares = EXCLUDED.available_shares,
    reserved_shares  = 0;

-- Clear any old orders rows (they'd violate the FK if offering_id changes).
TRUNCATE orders;

ANALYZE offerings;
ANALYZE orders;

SELECT id, total_shares, available_shares, reserved_shares FROM offerings;
SELECT count(*) AS orders_after_seed FROM orders;
