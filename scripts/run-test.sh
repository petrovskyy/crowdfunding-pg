#!/usr/bin/env bash
# run-test.sh — orchestrate one pg-skip Phase 0 test end-to-end.
#
# Implements the CLI shape from /docs/contract.md §"Run script CLI". See README
# for examples. Idempotent: rerunning produces a fresh state.
#
# Steps:
#   1. parse + validate args
#   2. docker compose down -v          (clean slate)
#   3. docker compose up -d postgres   (wait healthy)
#   4. apply db/migrations/*.sql       (explicit, NOT via Flyway)
#   5. seed inventory                  (design-aware — picks .sql or .sh)
#   6. docker compose up -d pgbouncer app   (wait /readyz)
#   7. start collector  (--profile observability, one-shot detached)
#   8. run loadgen      (--profile loadgen, blocking)
#   9. stop collector
#   10. copy artefacts out -> $OUTPUT_DIR
#   11. reconciliation: SUM(reserved) <= inventory (PASS/FAIL)
#   12. headline summary
#   13. teardown (unless --keep-up)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE=(docker compose --project-directory "$REPO_ROOT" -f "$REPO_ROOT/docker-compose.yml")

DESIGN=""
INVENTORY=""
PARTITION_COUNT="128"
RPS=""
AVG_K=""
K_DISTRIBUTION="constant"
DURATION="30m"
WARMUP="1m"
SAMPLE_INTERVAL="5s"
OUTPUT_DIR=""
KEEP_UP="false"

usage() {
    cat <<USAGE
Usage: $0 [options]

Required:
  --design        single | partitioned
  --inventory     <int> total inventory size (rows for design 1, sum of partition capacity for design 2)
  --rps           <int> sustained orders per second
  --avg-k         <int> avg shares per order

Optional:
  --partition-count <int>   design-2 partition count (default 128)
  --k-distribution  constant|exponential   (default constant)
  --duration        <e.g. 30m, 60s>        (default 30m)
  --warmup          <e.g. 1m>              (default 1m)
  --sample-interval <e.g. 5s>              (default 5s)
  --output          <dir>                  (default runs/<auto>)
  --keep-up                                 don't tear down at the end

Example:
  $0 --design single --inventory 100000000 --rps 750 \\
     --avg-k 10000 --k-distribution constant --duration 30m
USAGE
}

# ---- parse args ---------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --design)            DESIGN="$2"; shift 2 ;;
        --inventory)         INVENTORY="$2"; shift 2 ;;
        --partition-count)   PARTITION_COUNT="$2"; shift 2 ;;
        --rps)               RPS="$2"; shift 2 ;;
        --avg-k)             AVG_K="$2"; shift 2 ;;
        --k-distribution)    K_DISTRIBUTION="$2"; shift 2 ;;
        --duration)          DURATION="$2"; shift 2 ;;
        --warmup)            WARMUP="$2"; shift 2 ;;
        --sample-interval)   SAMPLE_INTERVAL="$2"; shift 2 ;;
        --output)            OUTPUT_DIR="$2"; shift 2 ;;
        --keep-up)           KEEP_UP="true"; shift 1 ;;
        -h|--help)           usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage; exit 2 ;;
    esac
done

# ---- validate ----------------------------------------------------------
require() {
    local name="$1" val="$2"
    [[ -n "$val" ]] || { echo "missing --$name" >&2; usage; exit 2; }
}
require "design" "$DESIGN"
require "inventory" "$INVENTORY"
require "rps" "$RPS"
require "avg-k" "$AVG_K"

case "$DESIGN" in single|partitioned) ;; *)
    echo "--design must be 'single' or 'partitioned'" >&2; exit 2 ;;
esac
case "$K_DISTRIBUTION" in constant|exponential) ;; *)
    echo "--k-distribution must be 'constant' or 'exponential'" >&2; exit 2 ;;
esac
[[ "$INVENTORY" =~ ^[0-9]+$ ]] || { echo "--inventory must be a non-negative int" >&2; exit 2; }
[[ "$RPS"       =~ ^[0-9]+$ ]] || { echo "--rps must be a non-negative int" >&2; exit 2; }
[[ "$AVG_K"     =~ ^[0-9]+$ ]] || { echo "--avg-k must be a non-negative int" >&2; exit 2; }

# Convert duration / warmup / interval to seconds (accept Ns / Nm / Nh).
to_seconds() {
    local v="$1"
    if   [[ "$v" =~ ^([0-9]+)s$ ]]; then echo "${BASH_REMATCH[1]}"
    elif [[ "$v" =~ ^([0-9]+)m$ ]]; then echo $(( ${BASH_REMATCH[1]} * 60 ))
    elif [[ "$v" =~ ^([0-9]+)h$ ]]; then echo $(( ${BASH_REMATCH[1]} * 3600 ))
    elif [[ "$v" =~ ^[0-9]+$ ]];     then echo "$v"
    else echo "bad duration: $v" >&2; exit 2
    fi
}
DURATION_SEC=$(to_seconds "$DURATION")
WARMUP_SEC=$(to_seconds "$WARMUP")
SAMPLE_INTERVAL_SEC=$(to_seconds "$SAMPLE_INTERVAL")

TIMESTAMP="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
RUN_ID="${DESIGN}_K${AVG_K}_rps${RPS}_${TIMESTAMP}"
if [[ -z "$OUTPUT_DIR" ]]; then
    OUTPUT_DIR="$REPO_ROOT/runs/$RUN_ID"
fi
mkdir -p "$OUTPUT_DIR/observability" "$OUTPUT_DIR/gatling"

echo "================================================================"
echo "pg-skip run"
echo "  design          : $DESIGN"
echo "  inventory       : $INVENTORY"
echo "  partition count : $PARTITION_COUNT"
echo "  rps             : $RPS"
echo "  avg_k           : $AVG_K  (distribution=$K_DISTRIBUTION)"
echo "  warmup / dur    : ${WARMUP_SEC}s / ${DURATION_SEC}s"
echo "  sample interval : ${SAMPLE_INTERVAL_SEC}s"
echo "  run id          : $RUN_ID"
echo "  output dir      : $OUTPUT_DIR"
echo "================================================================"

# Persist run params for later analysis.
cat > "$OUTPUT_DIR/run-params.json" <<EOF
{
  "run_id": "$RUN_ID",
  "design": "$DESIGN",
  "inventory": $INVENTORY,
  "partition_count": $PARTITION_COUNT,
  "rps": $RPS,
  "avg_k": $AVG_K,
  "k_distribution": "$K_DISTRIBUTION",
  "duration_sec": $DURATION_SEC,
  "warmup_sec": $WARMUP_SEC,
  "sample_interval_sec": $SAMPLE_INTERVAL_SEC,
  "started_at": "$TIMESTAMP"
}
EOF

# Helpers ---------------------------------------------------------------
in_pg() {
    "${COMPOSE[@]}" exec -T -e PGPASSWORD=pgskip postgres \
        psql -v ON_ERROR_STOP=1 -U pgskip -d pgskip "$@"
}

wait_healthy() {
    local svc="$1" max="${2:-60}"
    local cid
    cid="$("${COMPOSE[@]}" ps -q "$svc")"
    if [[ -z "$cid" ]]; then
        echo "service $svc has no container yet" >&2; return 1
    fi
    for _ in $(seq 1 "$max"); do
        local status
        status="$(docker inspect --format '{{.State.Health.Status}}' "$cid" 2>/dev/null || echo none)"
        if [[ "$status" == "healthy" ]]; then return 0; fi
        if [[ "$status" == "unhealthy" ]]; then
            echo "service $svc reported unhealthy" >&2; return 1
        fi
        sleep 2
    done
    echo "service $svc did not become healthy in $((max * 2))s" >&2
    return 1
}

# Step 1: clean slate ----------------------------------------------------
echo "--- step 1: docker compose down -v"
"${COMPOSE[@]}" down -v --remove-orphans || true

# Step 2: bring postgres up ---------------------------------------------
echo "--- step 2: docker compose up -d postgres"
"${COMPOSE[@]}" up -d postgres
wait_healthy postgres 60

# Step 3: apply migrations ---------------------------------------------
echo "--- step 3: applying migrations"
for mig in "$REPO_ROOT/db/migrations"/V*.sql; do
    name="$(basename "$mig")"
    echo "    apply $name"
    in_pg -f "/db/migrations/$name"
done

# Step 4: seed inventory -----------------------------------------------
echo "--- step 4: seeding inventory ($DESIGN, $INVENTORY)"
seed_start=$(date +%s)
if [[ "$DESIGN" == "single" ]]; then
    if [[ "$INVENTORY" -le 500000000 ]]; then
        in_pg -v inventory="$INVENTORY" -f /db/seed/seed_design1.sql
    else
        echo "    inventory >500M — invoking parallel seed_design1_large.sh"
        "${COMPOSE[@]}" exec -T -e PGPASSWORD=pgskip -e PGHOST=localhost \
            -e PGUSER=pgskip -e PGDATABASE=pgskip \
            -e INVENTORY="$INVENTORY" -e PARALLEL="${SEED_PARALLEL:-4}" \
            postgres bash /db/seed/seed_design1_large.sh
    fi
else
    in_pg -v inventory="$INVENTORY" -v partitions="$PARTITION_COUNT" \
          -f /db/seed/seed_design2.sql
fi
seed_end=$(date +%s)
echo "    seed completed in $((seed_end - seed_start))s"

# Step 5: bring up pgbouncer + app -------------------------------------
echo "--- step 5: starting pgbouncer + app"
PGSKIP_DESIGN="$DESIGN" PGSKIP_PARTITION_COUNT="$PARTITION_COUNT" \
    "${COMPOSE[@]}" up -d pgbouncer app
wait_healthy pgbouncer 60
wait_healthy app 90

# Step 6: collector ----------------------------------------------------
echo "--- step 6: starting observability collector"
mkdir -p "$OUTPUT_DIR/observability"
RUN_ID="$RUN_ID" \
SAMPLE_INTERVAL_SEC="$SAMPLE_INTERVAL_SEC" \
COLLECTOR_OUTPUT_DIR="$OUTPUT_DIR/observability" \
    "${COMPOSE[@]}" --profile observability up -d collector

# Step 7: loadgen ------------------------------------------------------
echo "--- step 7: running Gatling for ${DURATION_SEC}s (warmup ${WARMUP_SEC}s)"
mkdir -p "$OUTPUT_DIR/gatling"
loadgen_rc=0
BASE_URL="http://app:8080" \
DESIGN="$DESIGN" \
TARGET_RPS="$RPS" \
DURATION_SEC="$DURATION_SEC" \
WARMUP_SEC="$WARMUP_SEC" \
AVG_K="$AVG_K" \
K_DISTRIBUTION="$K_DISTRIBUTION" \
LOADGEN_OUTPUT_DIR="$OUTPUT_DIR" \
    "${COMPOSE[@]}" --profile loadgen run --rm loadgen || loadgen_rc=$?

echo "    loadgen exited rc=$loadgen_rc"

# Step 8: stop collector ----------------------------------------------
echo "--- step 8: stopping collector"
"${COMPOSE[@]}" stop collector || true

# Step 9: dump pg_stat_statements snapshot ---------------------------
echo "--- step 9: capturing final pg_stat_statements + explain"
in_pg -At -F',' -c "
COPY (
    SELECT queryid, calls, total_exec_time, mean_exec_time, rows,
           shared_blks_hit, shared_blks_read, shared_blks_dirtied,
           wal_records, wal_bytes, regexp_replace(query, E'[\n\r]+', ' ', 'g') AS query
    FROM pg_stat_statements
    ORDER BY total_exec_time DESC
    LIMIT 50
) TO STDOUT WITH CSV HEADER" \
    > "$OUTPUT_DIR/pg_stat_statements_final.csv" || true

in_pg -c "EXPLAIN (ANALYZE, BUFFERS) SELECT id FROM shares WHERE state=0 ORDER BY id LIMIT 100 FOR UPDATE SKIP LOCKED" \
    > "$OUTPUT_DIR/explain_final.txt" 2>&1 || true

# Step 10: reconciliation --------------------------------------------
echo "--- step 10: reconciliation"
recon_pass="UNKNOWN"
recon_detail=""
if [[ "$DESIGN" == "single" ]]; then
    reserved=$(in_pg -At -c "SELECT count(*) FROM shares WHERE state IN (1,2)")
    issued=$(in_pg -At -c "SELECT count(*) FROM shares")
    recon_detail="reserved=$reserved issued=$issued inventory=$INVENTORY"
    if (( reserved <= INVENTORY )); then recon_pass="PASS"; else recon_pass="FAIL"; fi
else
    reserved=$(in_pg -At -c "SELECT COALESCE(sum(capacity - available), 0) FROM share_partitions")
    capacity=$(in_pg -At -c "SELECT COALESCE(sum(capacity), 0) FROM share_partitions")
    alloc=$(in_pg -At -c "SELECT COALESCE(sum(count), 0) FROM allocations")
    recon_detail="reserved_via_partitions=$reserved sum_allocations=$alloc capacity=$capacity"
    if (( reserved == alloc )) && (( reserved <= capacity )) && (( capacity == INVENTORY )); then
        recon_pass="PASS"
    else
        recon_pass="FAIL"
    fi
fi
echo "    reconciliation: $recon_pass ($recon_detail)"
echo "$recon_pass | $recon_detail" > "$OUTPUT_DIR/reconciliation.txt"

# Step 11: headline summary -----------------------------------------
echo "--- step 11: summary"
summary_file="$OUTPUT_DIR/summary.txt"
{
    echo "RUN_ID:        $RUN_ID"
    echo "OUTPUT_DIR:    $OUTPUT_DIR"
    echo "DESIGN:        $DESIGN  (partitions=$PARTITION_COUNT)"
    echo "INVENTORY:     $INVENTORY"
    echo "TARGET_RPS:    $RPS  (avg_k=$AVG_K, dist=$K_DISTRIBUTION)"
    echo "DURATION:      ${DURATION_SEC}s (warmup ${WARMUP_SEC}s)"
    echo "RECONCILE:     $recon_pass — $recon_detail"
    echo "LOADGEN_RC:    $loadgen_rc"
} | tee "$summary_file"

# Try to surface Gatling p50/p95/p99 from its index.html — best-effort.
if command -v jq > /dev/null 2>&1; then
    sim_log=$(find "$OUTPUT_DIR/gatling" -name 'simulation.log' 2>/dev/null | head -n1 || true)
    if [[ -n "$sim_log" ]]; then
        echo "Gatling simulation.log: $sim_log" >> "$summary_file"
    fi
fi

# Top wait events from the connections snapshot, if collected.
conn_csv="$OUTPUT_DIR/observability/connections.csv"
if [[ -f "$conn_csv" ]]; then
    echo "" >> "$summary_file"
    echo "Top wait events (from observability/connections.csv):" >> "$summary_file"
    awk -F',' 'NR>1 && $4!="" && $5!="" {print $4"/"$5}' "$conn_csv" \
        | sort | uniq -c | sort -nr | head -3 >> "$summary_file"
fi

# Step 12: teardown -------------------------------------------------
if [[ "$KEEP_UP" == "true" ]]; then
    echo "--- step 12: --keep-up set; leaving stack running"
else
    echo "--- step 12: tearing down"
    "${COMPOSE[@]}" down -v --remove-orphans
fi

if [[ "$recon_pass" == "PASS" ]]; then
    echo "DONE — $RUN_ID"
    exit 0
fi
echo "DONE WITH FAILURES — reconciliation=$recon_pass" >&2
exit 1
