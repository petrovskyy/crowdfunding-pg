-- seed_design2.sql — initialise partition counters for Design 2.
--
-- Usage:
--   psql -v inventory=100000000 -v partitions=128 -f seed_design2.sql
--
-- Strategy:
--   N counter rows. capacity_per_partition = ceil(inventory / N). Last partition takes the
--   remainder so total exactly equals inventory.
--
-- Partition count guidance (see spec §3 for derivation):
--   * Theoretical lower bound for contention-free operation: N >= rps * avg_order_partitions
--   * For 750 rps, average orders touching ~1 partition: N=128 is fine.
--   * For large orders that span multiple partitions, scale N up: target avg_order_size /
--     capacity_per_partition <= 0.25 so most orders fit in 1 partition.
--   * Hard upper bound: a partition row + index entry costs ~80 bytes, so even N=10000 is
--     ~800KB total — partition count is essentially free.

\set ON_ERROR_STOP on

\if :{?inventory}
\else
\set inventory 100000000
\endif

\if :{?partitions}
\else
\set partitions 128
\endif

\echo Seeding share_partitions: :inventory inventory across :partitions partitions...

TRUNCATE share_partitions;

-- Push :inventory and :partitions through GUCs so the DO block can read them
-- (psql ':var' substitution doesn't reach inside dollar-quoted blocks).
SELECT set_config('pgskip.inventory', :'inventory', false);
SELECT set_config('pgskip.partitions', :'partitions', false);

-- Even split with last partition taking the remainder.
DO $$
DECLARE
    total       bigint  := current_setting('pgskip.inventory')::bigint;
    n           integer := current_setting('pgskip.partitions')::integer;
    base        bigint  := total / n;
    rem         bigint  := total - (base * n);
    cap         bigint;
BEGIN
    FOR pid IN 0 .. (n - 1) LOOP
        cap := base + CASE WHEN pid = n - 1 THEN rem ELSE 0 END;
        INSERT INTO share_partitions (partition_id, capacity, available, version)
        VALUES (pid, cap, cap, 0);
    END LOOP;
END $$;

ANALYZE share_partitions;

SELECT count(*) AS partition_count,
       sum(capacity) AS total_capacity,
       sum(available) AS total_available,
       min(capacity) AS min_cap,
       max(capacity) AS max_cap
FROM share_partitions;
