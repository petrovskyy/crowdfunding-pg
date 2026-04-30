#!/usr/bin/env bash
# pgbench-design2-multi.sh — measure Design 2 throughput under realistic
# multi-partition workload.
#
# Method:
#   * Each transaction calls a stored procedure reserve_d2() that implements
#     the actual Design 2 algorithm: ring-walk from a random start, SELECT
#     ... FOR UPDATE SKIP LOCKED on each partition, take min(remaining, avail),
#     INSERT allocations row, continue until _k satisfied.
#   * We pre-seed each partition's capacity ≈ K so the FIRST UPDATE on a
#     partition takes most of it; the second order to that partition spills.
#   * Auto-replenish: when an UPDATE drives a partition to 0, the proc resets
#     it back to its capacity. This breaks Design 2's allocation invariant
#     (we're "creating" inventory) but lets us sustain the multi-partition
#     workload. We're measuring DB transaction throughput, not real share
#     allocation — the SQL shape (UPDATE+INSERT pattern, lock acquisitions,
#     WAL emission) is identical to a real Design 2 multi-partition order.
#
# Tunables that produce ~1.4 partitions touched per order on average:
#   N = 128, capacity = 8000 per partition, K = 5000
#   - First order hitting a fresh partition takes 5000, leaves 3000
#   - Second order hitting the same partition takes 3000 + spills 2000 to next
#   - So every other order spans 2 partitions

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
DURATION="${PGBENCH_DURATION:-60}"
PARTITIONS=128
PER_PARTITION_CAPACITY=8000
K=5000
NS=default
POD=pgskip-pgbench-d2m
SUMMARY=/tmp/pgbench-d2-multi-summary.csv

CONC_LIST=(1 2 4 8 16 32 64 128 256)

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

# ---- Spawn pgbench pod ----
log "Fetching master credentials"
SECRET=$(aws secretsmanager get-secret-value --region "$REGION" \
    --secret-id pgskip/db/master --query SecretString --output text)
PASS=$(echo "$SECRET" | jq -r .password)

log "Spawning pgbench pod"
kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl run "$POD" -n "$NS" --image=postgres:17 --restart=Never \
    --env="PGHOST=pgskip-rds.cbmw4kgc2is9.eu-west-2.rds.amazonaws.com" \
    --env="PGPORT=5432" --env="PGDATABASE=pgskip" --env="PGUSER=pgskip_admin" \
    --env="PGPASSWORD=$PASS" \
    --command -- sleep 7200 >/dev/null
kubectl wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=120s >/dev/null

log "Probing RDS connectivity"
kubectl exec -n "$NS" "$POD" -- psql -tAc "SELECT 'connected'"

# ---- Install the stored proc that implements Design 2 + auto-replenish -----
log "Installing reserve_d2_multi() stored proc"
kubectl exec -i -n "$NS" "$POD" -- psql -v ON_ERROR_STOP=1 <<'SQL'
CREATE OR REPLACE FUNCTION reserve_d2_multi(_k int, _start smallint, _user_id bigint)
RETURNS uuid
LANGUAGE plpgsql
AS $$
DECLARE
    _order_id  uuid := gen_random_uuid();
    _remaining int  := _k;
    _take      int;
    _avail     bigint;
    _cap       bigint;
    _pid       smallint;
    _i         smallint := 0;
    _n         smallint := 128;
BEGIN
    -- Ring-walk from _start. SKIP LOCKED ensures concurrent transactions
    -- starting from different partitions don't deadlock. Auto-replenish
    -- when a partition is drained so the test workload is sustained.
    WHILE _i < _n AND _remaining > 0 LOOP
        _pid := ((_start::int + _i::int) % _n)::smallint;

        SELECT available, capacity INTO _avail, _cap
          FROM share_partitions
         WHERE partition_id = _pid AND available > 0
           FOR UPDATE SKIP LOCKED;

        IF FOUND THEN
            _take := LEAST(_remaining, _avail)::int;
            -- If this take empties the partition, replenish in the same
            -- statement (benchmark-only hack — see script header).
            IF _take = _avail THEN
                UPDATE share_partitions
                   SET available = _cap, version = version + 1
                 WHERE partition_id = _pid;
            ELSE
                UPDATE share_partitions
                   SET available = available - _take, version = version + 1
                 WHERE partition_id = _pid;
            END IF;
            INSERT INTO allocations(order_id, partition_id, count, user_id)
            VALUES (_order_id, _pid, _take, _user_id);
            _remaining := _remaining - _take;
        END IF;

        _i := _i + 1;
    END LOOP;

    IF _remaining > 0 THEN
        RAISE EXCEPTION 'insufficient_inventory: remaining=%', _remaining;
    END IF;

    RETURN _order_id;
END;
$$;

-- Make sure the app user can call it (the role exists from earlier seed).
GRANT EXECUTE ON FUNCTION reserve_d2_multi(int, smallint, bigint) TO pgskip;
SQL

# ---- Pre-seed: set each partition's capacity = K + 3000 = 8000 -------------
log "Resetting partitions to capacity=$PER_PARTITION_CAPACITY (forces frequent multi-partition orders at K=$K)"
kubectl exec -n "$NS" "$POD" -- psql -tAc \
    "UPDATE share_partitions SET capacity = $PER_PARTITION_CAPACITY, available = $PER_PARTITION_CAPACITY, version = 0;
     TRUNCATE allocations;" >/dev/null

# ---- pgbench transaction script ----
log "Staging pgbench script"
kubectl exec -i -n "$NS" "$POD" -- sh -c 'cat > /tmp/design2-multi.sql' <<PGBENCH
\set k $K
\set start random(0, $((PARTITIONS - 1)))
SELECT reserve_d2_multi(:k, :start::smallint, :client_id);
PGBENCH

# ---- Cleanup ----
cleanup() {
    set +e
    log "Cleanup"
    kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

# Reset between concurrency levels: refill all partitions, truncate
# allocations, vacuum analyze.
reset_state() {
    kubectl exec -n "$NS" "$POD" -- psql -tAc \
        "UPDATE share_partitions SET available = capacity, version = 0;
         TRUNCATE allocations;" >/dev/null
    kubectl exec -n "$NS" "$POD" -- psql -tAc \
        "VACUUM ANALYZE share_partitions; VACUUM ANALYZE allocations;" >/dev/null 2>&1 || true
}

# ---- Sweep ----
echo "concurrency,tps,latency_avg_ms,xacts_completed,duration_s,avg_partitions_per_order" > "$SUMMARY"

for c in "${CONC_LIST[@]}"; do
    j=$(( c < 4 ? c : 4 ))
    log "STEP concurrency=$c threads=$j"
    reset_state

    OUT=$(kubectl exec -n "$NS" "$POD" -- pgbench \
        -c "$c" -j "$j" -T "$DURATION" -n \
        -f /tmp/design2-multi.sql 2>&1)

    TPS=$(echo "$OUT" | awk '/^tps = / { print $3; exit }')
    AVG_LAT=$(echo "$OUT" | awk '/latency average/ { print $4; exit }')
    XACTS=$(echo "$OUT" | awk '/^number of transactions actually processed/ { print $6; exit }' | tr -d '/')
    DUR=$(echo "$OUT" | awk '/^duration:/ { print $2; exit }')

    # Measure how many partitions each order touched on average — the whole
    # point of the multi-partition path. allocations rows / orders.
    AVG_PARTS=$(kubectl exec -n "$NS" "$POD" -- psql -tAc \
        "SELECT round(count(*)::numeric / NULLIF(count(DISTINCT order_id),0)::numeric, 2)
           FROM allocations;" 2>/dev/null | tr -d ' \n\r')
    [[ -z "$AVG_PARTS" ]] && AVG_PARTS=0

    [[ -z "$TPS" ]] && TPS=0
    [[ -z "$AVG_LAT" ]] && AVG_LAT=0
    [[ -z "$XACTS" ]] && XACTS=0
    [[ -z "$DUR" ]] && DUR="$DURATION"

    printf '  tps=%s  avg_latency=%sms  xacts=%s  avg_partitions/order=%s\n' \
        "$TPS" "$AVG_LAT" "$XACTS" "$AVG_PARTS"
    echo "$c,$TPS,$AVG_LAT,$XACTS,$DUR,$AVG_PARTS" >> "$SUMMARY"
done

log "==== pgbench Design 2 multi-partition SWEEP (N=$PARTITIONS, capacity=$PER_PARTITION_CAPACITY, K=$K) ===="
column -t -s, "$SUMMARY"
log "Full CSV: $SUMMARY"
