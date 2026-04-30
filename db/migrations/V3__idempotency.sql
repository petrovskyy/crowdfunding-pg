-- V3: Idempotency keys table
-- Used by both designs. Lives in its own migration so it can be dropped/reseeded independently.
--
-- Concurrency model:
--   The endpoint receives Idempotency-Key from the client. Server-side flow:
--     1. INSERT INTO idempotency_keys (key, request_hash, status) VALUES ($1, $2, 'in_progress')
--        ON CONFLICT (key) DO NOTHING RETURNING key;
--     2. If RETURNING returned a row -> we own this key, proceed with reservation.
--     3. If RETURNING returned 0 rows -> someone else has it. SELECT row by key:
--          - if status='completed' and request_hash matches: return cached response_payload.
--          - if status='completed' and request_hash differs: 422 (key reuse with diff payload).
--          - if status='in_progress': either spin with backoff or return 409. Recommend 409 +
--            Retry-After. Do NOT block the connection — see spec §2.
--     4. After reservation completes, UPDATE the row to status='completed' with the response.
--
-- The INSERT...ON CONFLICT DO NOTHING RETURNING pattern is the only race-free way to do
-- "claim if not exists" in PG short of advisory locks. It performs a single index probe + at
-- most one heap insert, no row locks held across the application work.
--
-- Schema choices:
--   * key TEXT, but we constrain length to 255 in CHECK to match common HTTP header limits.
--     Native PG TEXT is fine; varchar gives no perf benefit and is just length-checked TEXT.
--   * request_hash bytea (SHA-256, 32 bytes): used to detect "same key, different payload"
--     replays. Hash is computed over canonicalised request body by the app.
--   * response_payload jsonb: the canonical response we will return on replay. NULL until
--     status='completed'.
--   * status smallint: 0 = in_progress, 1 = completed, 2 = failed. Smallint instead of enum
--     for the same reason as Design 1.
--   * created_at, completed_at: separate columns so retention can scan on created_at and
--     latency analysis can use completed_at - created_at.

CREATE TABLE IF NOT EXISTS idempotency_keys (
    key             text         PRIMARY KEY,
    request_hash    bytea        NOT NULL,
    status          smallint     NOT NULL DEFAULT 0,
    response_payload jsonb       NULL,
    order_id        uuid         NULL,
    created_at      timestamptz  NOT NULL DEFAULT clock_timestamp(),
    completed_at    timestamptz  NULL,
    CONSTRAINT idempotency_keys_key_len_chk CHECK (length(key) BETWEEN 1 AND 255),
    CONSTRAINT idempotency_keys_status_chk  CHECK (status IN (0, 1, 2))
) WITH (fillfactor = 80);
-- fillfactor 80: row is INSERTed with status=0 then UPDATEd to status=1. Two writes per row.
-- Without fillfactor headroom every completion would push the new tuple to a new page,
-- doubling buffer churn for this table.

-- Retention support index: BRIN on created_at, scanned by the cleanup job.
CREATE INDEX IF NOT EXISTS idempotency_keys_created_brin ON idempotency_keys USING BRIN (created_at);

-- Per-table autovacuum: this table's update pattern is identical to share_partitions in
-- volume but smaller per-row, with eventual deletes from retention.
ALTER TABLE idempotency_keys SET (
    autovacuum_vacuum_scale_factor = 0.0,
    autovacuum_vacuum_threshold    = 10000,
    autovacuum_vacuum_cost_limit   = 5000,
    autovacuum_vacuum_cost_delay   = 2
);

-- Retention: the application or a cron job runs this every minute.
-- 24h is the recommended window — clients should never retry an Idempotency-Key after a day.
-- Using DELETE rather than partitioning because the table is small enough (at 750 rps × 86400s
-- = 65M rows/day worst-case at full study load — still fits comfortably in a single table
-- with BRIN-driven cleanup).
--
-- Run as:
--   DELETE FROM idempotency_keys WHERE created_at < now() - interval '24 hours' LIMIT 10000;
-- ... in a loop until 0 rows affected. The LIMIT prevents one giant transaction from causing
-- WAL spike + long autovacuum bloom.
