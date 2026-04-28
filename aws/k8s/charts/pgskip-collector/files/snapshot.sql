-- snapshot.sql — observability sampling queries.
--
-- The collector runs each labelled block every N seconds (recommended: 5s for hot signals,
-- 60s for slower signals like bloat). Each query is independent — emit one query at a time
-- so a slow one doesn't block the rest.
--
-- All queries are read-only and either touch pg_stat_* views (cheap, in-memory) or run a
-- bounded LIMIT against pg_stat_statements / pg_locks. None should add measurable load.
--
-- Convention: \echo lines mark sample boundaries for a tail-style log collector. If you're
-- shipping to CloudWatch via a Spring Boot collector, ignore them and read result sets
-- directly.

----------------------------------------------------------------------
-- 1. WAL bytes since last sample.
--    The collector subtracts successive samples; we expose the raw LSN.
----------------------------------------------------------------------
\echo --- snapshot:wal
SELECT
    now()                                               AS sampled_at,
    pg_current_wal_lsn()                                AS wal_lsn,
    pg_wal_lsn_diff(pg_current_wal_lsn(), '0/0')::bigint AS wal_bytes_total,
    pg_walfile_name(pg_current_wal_lsn())               AS wal_file;

----------------------------------------------------------------------
-- 2. Per-table tuple stats. Cheap (pg_stat_all_tables is just shared memory).
--    n_tup_hot_upd / n_tup_upd is the HOT ratio — Design 1's predicted bottleneck.
----------------------------------------------------------------------
\echo --- snapshot:table_stats
SELECT
    now()                AS sampled_at,
    schemaname,
    relname,
    n_live_tup,
    n_dead_tup,
    n_tup_ins,
    n_tup_upd,
    n_tup_hot_upd,
    n_tup_del,
    CASE WHEN n_tup_upd > 0
         THEN round(100.0 * n_tup_hot_upd / n_tup_upd, 2)
         ELSE NULL END  AS hot_ratio_pct,
    last_vacuum,
    last_autovacuum,
    last_analyze,
    last_autoanalyze,
    autovacuum_count,
    vacuum_count
FROM pg_stat_all_tables
WHERE relname IN ('shares', 'share_partitions', 'allocations', 'idempotency_keys');

----------------------------------------------------------------------
-- 3. Per-index stats: usage and size. Bloat estimate via pgstattuple is in block 4 below
--    (run less frequently — pgstattuple is expensive).
----------------------------------------------------------------------
\echo --- snapshot:index_stats
SELECT
    now()                AS sampled_at,
    schemaname,
    relname              AS table_name,
    indexrelname         AS index_name,
    idx_scan,
    idx_tup_read,
    idx_tup_fetch,
    pg_relation_size(indexrelid) AS index_bytes
FROM pg_stat_all_indexes
WHERE relname IN ('shares', 'share_partitions', 'allocations', 'idempotency_keys');

----------------------------------------------------------------------
-- 4. Bloat estimate (pgstattuple). Run every 60s, NOT every 5s — pgstattuple does a full
--    relation scan. For very large tables (shares at 100M+ rows) prefer pgstattuple_approx.
--    Requires: CREATE EXTENSION pgstattuple;
----------------------------------------------------------------------
\echo --- snapshot:bloat
SELECT
    now() AS sampled_at,
    'shares'::text AS rel,
    *
FROM pgstattuple_approx('shares');

\echo --- snapshot:bloat
SELECT
    now() AS sampled_at,
    'shares_issued_idx'::text AS rel,
    *
FROM pgstattuple('shares_issued_idx');

\echo --- snapshot:bloat
SELECT
    now() AS sampled_at,
    'share_partitions'::text AS rel,
    *
FROM pgstattuple('share_partitions');

\echo --- snapshot:bloat
SELECT
    now() AS sampled_at,
    'idempotency_keys'::text AS rel,
    *
FROM pgstattuple_approx('idempotency_keys');

----------------------------------------------------------------------
-- 5. Lock waits. Filter to interesting tables. Use pg_blocking_pids to identify root
--    blocker. Cheap because pg_locks is in-memory and we filter aggressively.
----------------------------------------------------------------------
\echo --- snapshot:locks
SELECT
    now()                                       AS sampled_at,
    a.pid,
    a.state,
    a.wait_event_type,
    a.wait_event,
    EXTRACT(EPOCH FROM (now() - a.state_change)) AS state_age_s,
    EXTRACT(EPOCH FROM (now() - a.xact_start))   AS xact_age_s,
    a.query_start,
    pg_blocking_pids(a.pid)                      AS blocked_by,
    left(a.query, 200)                           AS query
FROM pg_stat_activity a
WHERE a.state != 'idle'
  AND (a.wait_event_type IN ('Lock', 'LWLock', 'BufferPin') OR pg_blocking_pids(a.pid) <> '{}')
ORDER BY xact_age_s DESC NULLS LAST
LIMIT 50;

----------------------------------------------------------------------
-- 6. Connection state distribution.
----------------------------------------------------------------------
\echo --- snapshot:connections
SELECT
    now()        AS sampled_at,
    state,
    wait_event_type,
    wait_event,
    count(*)     AS conn_count
FROM pg_stat_activity
WHERE backend_type = 'client backend'
GROUP BY state, wait_event_type, wait_event
ORDER BY conn_count DESC;

----------------------------------------------------------------------
-- 7. Background writer + checkpointer. PG 17+ splits these; PG 16 keeps them merged in
--    pg_stat_bgwriter. We query both and let unmatched rows return null.
--    On PG 16, pg_stat_checkpointer does not exist — wrap in a guarded block.
----------------------------------------------------------------------
\echo --- snapshot:bgwriter
SELECT
    now() AS sampled_at,
    *
FROM pg_stat_bgwriter;

\echo --- snapshot:checkpointer
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_views WHERE viewname = 'pg_stat_checkpointer') THEN
        PERFORM 1; -- collector should issue a separate query for this view on PG17+
    END IF;
END $$;
-- For PG 17+ run separately:
-- SELECT now() AS sampled_at, * FROM pg_stat_checkpointer;

----------------------------------------------------------------------
-- 8. pg_stat_statements top-N. Sample every 60s — calling pg_stat_statements has fixed
--    overhead (snapshotting the hash table). Limit to the queries we care about.
--    Filter by mean_exec_time and total_exec_time descending; keep both views.
----------------------------------------------------------------------
\echo --- snapshot:top_by_total_time
SELECT
    now() AS sampled_at,
    queryid,
    calls,
    total_exec_time,
    mean_exec_time,
    rows,
    shared_blks_hit,
    shared_blks_read,
    shared_blks_dirtied,
    wal_records,
    wal_bytes,
    left(query, 300) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;

\echo --- snapshot:top_by_io
SELECT
    now() AS sampled_at,
    queryid,
    calls,
    shared_blks_read,
    shared_blks_dirtied,
    shared_blks_written,
    temp_blks_read,
    temp_blks_written,
    left(query, 300) AS query
FROM pg_stat_statements
ORDER BY shared_blks_read + shared_blks_written DESC
LIMIT 20;

----------------------------------------------------------------------
-- 9. SKIP LOCKED scan-vs-return ratio. We cannot capture this from production queries
--    without auto_explain (which dumps to log) or an EXPLAIN ANALYZE on a representative
--    query. The right approach for this study:
--      * Enable auto_explain.log_min_duration = 50ms for the reservation query only by
--        setting it on a dedicated role used by a "shadow" client running ~1% of traffic.
--      * Or, run this synthetic probe out-of-band against a copy of state:
--
--    The scan-vs-return ratio is the key Design 1 health metric: as the table fills up
--    with dead tuples and reserved rows, the partial-index scan must walk past more entries
--    to find K live ones. SKIP LOCKED hides this from the row count but EXPLAIN BUFFERS
--    reveals it via shared_blks_hit growth.
----------------------------------------------------------------------
\echo --- snapshot:skip_locked_probe
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT id FROM shares
WHERE state = 0
ORDER BY id
LIMIT 100
FOR UPDATE SKIP LOCKED;
-- NOTE: this probe acquires real row locks. Run it in a transaction that ROLLBACKs:
--   BEGIN; <probe>; ROLLBACK;
-- The collector wrapper must do this. Sample at most every 30s.

----------------------------------------------------------------------
-- 10. Replication lag (if a replica exists). Cheap; skip silently if no replicas.
----------------------------------------------------------------------
\echo --- snapshot:replication
SELECT
    now() AS sampled_at,
    application_name,
    state,
    sync_state,
    pg_wal_lsn_diff(pg_current_wal_lsn(), sent_lsn)   AS sent_lag_bytes,
    pg_wal_lsn_diff(pg_current_wal_lsn(), write_lsn)  AS write_lag_bytes,
    pg_wal_lsn_diff(pg_current_wal_lsn(), flush_lsn)  AS flush_lag_bytes,
    pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS replay_lag_bytes,
    write_lag,
    flush_lag,
    replay_lag
FROM pg_stat_replication;

----------------------------------------------------------------------
-- 11. pg_wait_sampling profile — wait-event attribution by queryid.
--    This is the answer to spec §7.4: which call site dominates LWLock:LockManager?
--    `pg_wait_sampling_profile` is cumulative since extension load (or last reset
--    via pg_wait_sampling_reset_profile()). One row per (pid, event_type, event,
--    queryid). We aggregate across pids and join pg_stat_statements for the
--    actual query text. The collector samples this every 30s so we can also
--    eyeball deltas if needed.
--    Cost: cheap; pg_wait_sampling stores aggregates in shared memory.
----------------------------------------------------------------------
\echo --- snapshot:wait_sampling
SELECT
    now()                AS sampled_at,
    p.event_type,
    p.event,
    p.queryid,
    SUM(p.count)         AS samples,
    s.calls,
    s.total_exec_time,
    s.mean_exec_time,
    LEFT(COALESCE(s.query, '<no pg_stat_statements row>'), 240) AS query
FROM pg_wait_sampling_profile p
LEFT JOIN pg_stat_statements s ON p.queryid = s.queryid
GROUP BY p.event_type, p.event, p.queryid, s.calls, s.total_exec_time, s.mean_exec_time, s.query
ORDER BY samples DESC
LIMIT 100;

----------------------------------------------------------------------
-- 12. Reset hooks. Useful at the start of each run so deltas are clean. Don't include
--    in the periodic sample — only call once at run start.
----------------------------------------------------------------------
-- SELECT pg_stat_statements_reset();
-- SELECT pg_wait_sampling_reset_profile();
-- SELECT pg_stat_reset();
-- SELECT pg_stat_reset_shared('bgwriter');
