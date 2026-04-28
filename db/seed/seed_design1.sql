-- seed_design1.sql — populate shares table for Design 1.
--
-- Usage:
--   psql -v inventory=100000000 -f seed_design1.sql
--   (defaults to 100M if -v inventory is omitted)
--
-- Strategy:
--   Use generate_series + INSERT ... SELECT inside an UNLOGGED-then-SET-LOGGED dance for max
--   throughput. UNLOGGED tables skip WAL during the seed; we then set LOGGED which rewrites
--   WAL once at the end. Net WAL bytes ≈ same as a logged COPY but the seed runs ~3× faster
--   because intermediate index/HOT chain bookkeeping is skipped.
--
-- For 20B rows (large-order tests) the pure-INSERT approach is too slow. Use the
-- seed_design1_large.sh shell script (TODO if the user wants it) which:
--   1. Drops indexes.
--   2. Uses parallel COPY from /dev/zero-style generators in chunks.
--   3. Recreates indexes with CREATE INDEX CONCURRENTLY.
--   4. Runs ANALYZE.
-- For now this SQL handles up to ~500M rows in reasonable time on RDS db.r6i.2xlarge.
--
-- IMPORTANT: run V1__design1_single_table.sql first.

\set ON_ERROR_STOP on

-- Default inventory if not supplied.
\if :{?inventory}
\else
\set inventory 100000000
\endif

\echo Seeding shares with :inventory rows...

-- Drop the partial index before bulk insert; recreate after. Inserts go ~2× faster without it.
DROP INDEX IF EXISTS shares_issued_idx;

-- Switch to UNLOGGED for the bulk load. Note: ALTER ... SET UNLOGGED rewrites the table, but
-- since the table is empty here, it's free.
ALTER TABLE shares SET UNLOGGED;

-- Push :inventory through a custom GUC so the DO block can read it (psql ':var' substitution
-- doesn't reach inside dollar-quoted blocks).
SELECT set_config('pgskip.inventory', :'inventory', false);

-- Insert in chunks of 10M to keep WAL/temp pressure bounded even though we're unlogged
-- (toast/vac fsm still applies).
DO $$
DECLARE
    total      bigint := current_setting('pgskip.inventory')::bigint;
    chunk      bigint := 10000000;
    cursor_pos bigint := 1;
BEGIN
    WHILE cursor_pos <= total LOOP
        INSERT INTO shares (state, user_id)
        SELECT 0, NULL
        FROM generate_series(cursor_pos, LEAST(cursor_pos + chunk - 1, total));
        RAISE NOTICE 'inserted up to %', LEAST(cursor_pos + chunk - 1, total);
        cursor_pos := cursor_pos + chunk;
    END LOOP;
END $$;

-- Re-add WAL logging so crash recovery and replication work in the test run.
ALTER TABLE shares SET LOGGED;

-- Recreate the partial index. Use CONCURRENTLY=off (default) since the test isn't running yet.
CREATE INDEX shares_issued_idx ON shares (id) WHERE state = 0;

-- Resync the identity sequence so the next INSERT uses the correct starting value if any.
SELECT setval(pg_get_serial_sequence('shares', 'id'), (SELECT max(id) FROM shares));

-- Stats for the planner. Critical: without ANALYZE the partial-index selectivity estimate is
-- garbage and the planner may choose seq scan.
ANALYZE shares;

-- Sanity checks.
SELECT count(*) AS row_count, count(*) FILTER (WHERE state = 0) AS issued FROM shares;
SELECT pg_size_pretty(pg_total_relation_size('shares')) AS table_size,
       pg_size_pretty(pg_relation_size('shares_issued_idx')) AS index_size;
