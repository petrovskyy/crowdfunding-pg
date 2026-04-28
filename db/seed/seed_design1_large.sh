#!/usr/bin/env bash
# seed_design1_large.sh — fast seed for very large inventory (1B - 20B rows).
#
# Strategy:
#   * Drop indexes; ALTER TABLE SET UNLOGGED.
#   * Run N parallel psql workers, each COPYing a disjoint id range from a generator subshell.
#   * Re-add indexes with parallel maintenance_work_mem cranked.
#   * SET LOGGED + ANALYZE.
#
# WHY this beats the pure-SQL seed:
#   * COPY bypasses parser/rewriter overhead (~30% saving on a row this small).
#   * Parallel workers exploit RDS instance class (e.g. r6i.4xlarge has 16 vCPUs — single-
#     stream COPY tops out at 1 core).
#   * UNLOGGED skips WAL during ingest — for 20B rows × ~30 bytes WAL/row that's ~600GB of
#     WAL not written. SET LOGGED at the end forces one full table rewrite to WAL but it's
#     sequential and ~10× faster than per-row WAL.
#
# For 20B rows on r6i.4xlarge with gp3 12k IOPS: expect ~6-10 hours. Plan accordingly.
#
# Usage:
#   PGHOST=... PGUSER=... PGDATABASE=... INVENTORY=20000000000 PARALLEL=8 ./seed_design1_large.sh

set -euo pipefail

INVENTORY="${INVENTORY:-100000000}"
PARALLEL="${PARALLEL:-4}"
CHUNK_PER_WORKER=$((INVENTORY / PARALLEL))

echo "Seeding $INVENTORY rows with $PARALLEL parallel workers ($CHUNK_PER_WORKER per worker)..."

psql <<'SQL'
DROP INDEX IF EXISTS shares_issued_idx;
ALTER TABLE shares SET UNLOGGED;
TRUNCATE shares;
SQL

seed_chunk() {
    local start=$1
    local end=$2
    psql -c "\\copy shares (state, user_id) FROM PROGRAM 'awk \"BEGIN{ for(i=$start; i<=$end; i++) print 0\\\"\\t\\\\\\\\N\\\" }\"' WITH (FORMAT text)"
}

export -f seed_chunk

for ((w = 0; w < PARALLEL; w++)); do
    start=$((w * CHUNK_PER_WORKER + 1))
    end=$(( (w + 1) * CHUNK_PER_WORKER ))
    if [[ $w -eq $((PARALLEL - 1)) ]]; then
        end=$INVENTORY
    fi
    seed_chunk "$start" "$end" &
done
wait

echo "Recreating index and switching to LOGGED..."
psql <<'SQL'
SET maintenance_work_mem = '4GB';
SET max_parallel_maintenance_workers = 8;
CREATE INDEX shares_issued_idx ON shares (id) WHERE state = 0;
ALTER TABLE shares SET LOGGED;
SELECT setval(pg_get_serial_sequence('shares', 'id'), (SELECT max(id) FROM shares));
ANALYZE shares;
SELECT count(*) AS row_count FROM shares;
SELECT pg_size_pretty(pg_total_relation_size('shares')) AS table_size,
       pg_size_pretty(pg_relation_size('shares_issued_idx')) AS index_size;
SQL

echo "Seed complete."
