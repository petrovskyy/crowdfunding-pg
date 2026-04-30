#!/usr/bin/env bash
# pgbench-design2.sh — find the raw DB ceiling for the Design 2 transaction
# (partitioned counter, N=128). Same shape as pgbench-design3.sh: pgbench from
# an in-cluster pod direct to RDS, sweeping client concurrency. Each
# transaction picks a random partition, decrements its `available`, and
# inserts an allocation row. Inventory per partition is sized so depletion
# can't intervene (1B shares × 128 partitions = 128B total).
#
# Total wall time: ~12 min for 9 concurrency levels × 60s + reset.

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
DURATION="${PGBENCH_DURATION:-60}"
PARTITIONS=128
PER_PARTITION=1000000000   # 1B shares per partition; 128B total
NS=default
POD=pgskip-pgbench-d2
SUMMARY=/tmp/pgbench-d2-summary.csv

CONC_LIST=(1 2 4 8 16 32 64 128 256)

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

# ---- Spawn pgbench pod ----
log "Fetching master credentials"
SECRET=$(aws secretsmanager get-secret-value --region "$REGION" \
    --secret-id pgskip/db/master --query SecretString --output text)
PASS=$(echo "$SECRET" | jq -r .password)

log "Spawning pgbench pod (direct to RDS, bypass pgbouncer)"
kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl run "$POD" -n "$NS" --image=postgres:17 --restart=Never \
    --env="PGHOST=pgskip-rds.cbmw4kgc2is9.eu-west-2.rds.amazonaws.com" \
    --env="PGPORT=5432" --env="PGDATABASE=pgskip" --env="PGUSER=pgskip_admin" \
    --env="PGPASSWORD=$PASS" \
    --command -- sleep 7200 >/dev/null
kubectl wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=120s >/dev/null

log "Probing RDS connectivity"
kubectl exec -n "$NS" "$POD" -- psql -tAc "SELECT 'connected'"

# ---- One-time setup: ensure capacity is high enough on all partitions ----
log "One-time: bumping per-partition capacity to $PER_PARTITION"
kubectl exec -n "$NS" "$POD" -- psql -tAc \
    "UPDATE share_partitions SET capacity = $PER_PARTITION, available = $PER_PARTITION;
     TRUNCATE allocations;" >/dev/null
kubectl exec -n "$NS" "$POD" -- psql -tAc "VACUUM ANALYZE share_partitions;" >/dev/null 2>&1 || true

# ---- pgbench transaction (Design 2, single-partition path) ----
# Each tx picks a random partition_id 0..N-1, decrements its `available`,
# inserts one allocations row. This is the common case; multi-partition
# orders are rare and we don't model them in this micro-benchmark.
log "Staging pgbench transaction script"
kubectl exec -i -n "$NS" "$POD" -- sh -c 'cat > /tmp/design2.sql' <<PGBENCH
\set k 5000
\set partition_id random(0, $((PARTITIONS - 1)))
BEGIN;
UPDATE share_partitions
   SET available = available - :k,
       version   = version + 1
 WHERE partition_id = :partition_id AND available >= :k;
INSERT INTO allocations (order_id, partition_id, count, user_id)
VALUES (gen_random_uuid(), :partition_id, :k, :client_id);
COMMIT;
PGBENCH

# ---- Cleanup ----
cleanup() {
    set +e
    log "Cleanup"
    kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

# Reset between concurrency levels: re-fill all partitions, truncate allocations.
reset_state() {
    kubectl exec -n "$NS" "$POD" -- psql -tAc \
        "UPDATE share_partitions SET available = capacity, version = 0;
         TRUNCATE allocations;" >/dev/null
}

# ---- Sweep ----
echo "concurrency,tps,latency_avg_ms,xacts_completed,duration_s" > "$SUMMARY"

for c in "${CONC_LIST[@]}"; do
    j=$(( c < 4 ? c : 4 ))
    log "STEP concurrency=$c threads=$j (N=$PARTITIONS partitions)"
    reset_state

    OUT=$(kubectl exec -n "$NS" "$POD" -- pgbench \
        -c "$c" -j "$j" -T "$DURATION" -n \
        -f /tmp/design2.sql 2>&1)

    TPS=$(echo "$OUT" | awk '/^tps = / { print $3; exit }')
    AVG_LAT=$(echo "$OUT" | awk '/latency average/ { print $4; exit }')
    XACTS=$(echo "$OUT" | awk '/^number of transactions actually processed/ { print $6; exit }' | tr -d '/')
    DUR=$(echo "$OUT" | awk '/^duration:/ { print $2; exit }')

    [[ -z "$TPS" ]] && TPS=0
    [[ -z "$AVG_LAT" ]] && AVG_LAT=0
    [[ -z "$XACTS" ]] && XACTS=0
    [[ -z "$DUR" ]] && DUR="$DURATION"

    printf '  tps=%s  avg_latency=%sms  xacts=%s\n' "$TPS" "$AVG_LAT" "$XACTS"
    echo "$c,$TPS,$AVG_LAT,$XACTS,$DUR" >> "$SUMMARY"
done

log "==== pgbench Design 2 SWEEP (N=$PARTITIONS) ===="
column -t -s, "$SUMMARY"
log "Full CSV: $SUMMARY"
