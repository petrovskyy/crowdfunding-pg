-- V4: Design 3 — single-row counter + orders ledger.
--
-- One row in `offerings` holds (total, available, reserved). Each order
-- atomically decrements `available` and increments `reserved` under a
-- non-negative CHECK; the row lock acquired by the UPDATE serialises
-- concurrent decrements (no double-spend, no negatives, no phantoms — the
-- predicate `available_shares >= $k` is re-evaluated against the latest
-- committed value once the row lock is granted).
--
-- Per-order WAL footprint (predicted):
--   * offerings UPDATE — HOT (no indexed column changes), ~30 B WAL after FPI
--     amortisation
--   * orders INSERT  — ~50 B tuple + ~40 B btree (PK) + ~25 B btree
--     (offering_id, created_at) ≈ ~115 B WAL
--   * idempotency INSERT + UPDATE ≈ ~120 B
--   Total: ~265 B per order, regardless of K (vs Design 1's ~150-180 B × K)
--
-- Throughput ceiling (predicted):
--   * Single hot row → bounded by single-row commit rate. PG single-row HOT
--     UPDATE max ≈ 5-10k commits/sec on modern hardware.
--   * Real-world ceiling on db.r6i.2xlarge: probably 2-5k orders/sec before
--     the row lock queue + WAL flush latency dominate.
--   * Scales independently of K. K=10 and K=10000 cost the same.

CREATE TABLE IF NOT EXISTS offerings (
    id               smallint    PRIMARY KEY,
    total_shares     bigint      NOT NULL,
    available_shares bigint      NOT NULL,
    reserved_shares  bigint      NOT NULL DEFAULT 0,
    CONSTRAINT offerings_avail_nonneg  CHECK (available_shares >= 0),
    CONSTRAINT offerings_reserved_nonneg CHECK (reserved_shares >= 0),
    CONSTRAINT offerings_total_nonneg  CHECK (total_shares >= 0),
    CONSTRAINT offerings_balance       CHECK (available_shares + reserved_shares = total_shares)
)
-- fillfactor 50: leave room on the page for HOT chains. With every order
-- updating this single row the page churns constantly; without HOT-friendly
-- fillfactor every UPDATE creates a new tuple version that doesn't fit
-- on-page, breaking HOT and forcing a fresh index entry on the PK.
WITH (fillfactor = 50);

ALTER TABLE offerings SET (
    -- The single row gets thousands of dead tuples per minute under load.
    -- Aggressive autovacuum keeps the HOT chain short.
    autovacuum_vacuum_scale_factor = 0.0,
    autovacuum_vacuum_threshold    = 1000,
    autovacuum_vacuum_cost_limit   = 10000,
    autovacuum_vacuum_cost_delay   = 2,
    autovacuum_analyze_scale_factor = 0.0,
    autovacuum_analyze_threshold   = 1000
);

CREATE TABLE IF NOT EXISTS orders (
    order_id    uuid        PRIMARY KEY,
    offering_id smallint    NOT NULL REFERENCES offerings(id),
    user_id     bigint      NOT NULL,
    quantity    integer     NOT NULL CHECK (quantity > 0),
    created_at  timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- BRIN on created_at: append-only insert pattern means BRIN compresses well
-- and supports range queries for post-run analysis without bloating the
-- heap with a full btree.
CREATE INDEX IF NOT EXISTS orders_created_brin ON orders USING BRIN (created_at) WITH (pages_per_range = 32);

-- Btree on offering_id is small (single offering) but cheap and lets us
-- count orders per offering without a seq scan. Skip if it shows up as a
-- bottleneck; for the study workload (one offering) it's effectively free.
CREATE INDEX IF NOT EXISTS orders_offering_idx ON orders (offering_id);
