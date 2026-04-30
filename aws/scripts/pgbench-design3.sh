#!/usr/bin/env bash
# pgbench-design3.sh — find the raw DB ceiling for the Design 3 transaction.
#
# Bypasses the entire app stack (Java / Tomcat / Hikari / pgbouncer) by running
# pgbench from a pod inside EKS, going direct to RDS port 5432. Sweeps client
# concurrency 1..128 and reports TPS + latency. If TPS plateaus near the
# row-lock + WAL-fsync theoretical ceiling (~330/sec on db.r6i.2xlarge gp3),
# the DB is the bottleneck. If it climbs much higher, the app stack was.
#
# Total wall time: ~12 min for 8 concurrency levels × 60s each + setup/reset.

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
DURATION="${PGBENCH_DURATION:-60}"
INVENTORY=100000000000  # 100B shares; 100× headroom over worst-case consumption
NS=default
POD=pgskip-pgbench
SUMMARY=/tmp/pgbench-d3-summary.csv

CONC_LIST=(1 2 4 8 16 32 64 128)

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

# ---- Spawn pgbench pod (one-off, kept alive for the whole sweep) ----------
log "Fetching master credentials"
SECRET=$(aws secretsmanager get-secret-value --region "$REGION" \
    --secret-id pgskip/db/master --query SecretString --output text)
PASS=$(echo "$SECRET" | jq -r .password)

log "Spawning pgbench pod (direct connection to RDS, bypassing pgbouncer)"
kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl run "$POD" -n "$NS" --image=postgres:17 --restart=Never \
    --env="PGHOST=pgskip-rds.cbmw4kgc2is9.eu-west-2.rds.amazonaws.com" \
    --env="PGPORT=5432" \
    --env="PGDATABASE=pgskip" \
    --env="PGUSER=pgskip_admin" \
    --env="PGPASSWORD=$PASS" \
    --command -- sleep 7200 >/dev/null
kubectl wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=120s >/dev/null

log "Probing RDS connectivity"
kubectl exec -n "$NS" "$POD" -- psql -tAc "SELECT 'connected'"

# ---- Stage the pgbench script inside the pod -------------------------------
log "Staging pgbench transaction script"
kubectl exec -i -n "$NS" "$POD" -- sh -c 'cat > /tmp/design3.sql' <<'PGBENCH'
\set k 5000
BEGIN;
UPDATE offerings
   SET available_shares = available_shares - :k,
       reserved_shares  = reserved_shares  + :k
 WHERE id = 1 AND available_shares >= :k;
INSERT INTO orders (order_id, offering_id, user_id, quantity)
VALUES (gen_random_uuid(), 1, :client_id, :k);
COMMIT;
PGBENCH

# ---- Cleanup hook ----------------------------------------------------------
cleanup() {
    set +e
    log "Cleanup"
    kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

# ---- Reset state helper ----------------------------------------------------
reset_state() {
    # VACUUM can't run inside a transaction; do it as a separate connection
    # AFTER the truncate/update commits. Autovacuum on offerings is already
    # tuned aggressive (threshold=1000) so this is mostly defensive.
    kubectl exec -n "$NS" "$POD" -- psql -tAc \
        "UPDATE offerings
            SET total_shares=$INVENTORY,
                available_shares=$INVENTORY,
                reserved_shares=0
          WHERE id=1;
         TRUNCATE orders;" >/dev/null
    kubectl exec -n "$NS" "$POD" -- psql -tAc "VACUUM ANALYZE offerings;" >/dev/null 2>&1 || true
}

# ---- Sweep ----------------------------------------------------------------
echo "concurrency,tps,latency_avg_ms,xacts_completed,duration_s" > "$SUMMARY"

for c in "${CONC_LIST[@]}"; do
    # Cap pgbench worker threads at 4 (RDS has 8 vCPU; leave headroom).
    j=$(( c < 4 ? c : 4 ))

    log "STEP concurrency=$c threads=$j"
    reset_state

    OUT=$(kubectl exec -n "$NS" "$POD" -- pgbench \
        -c "$c" -j "$j" -T "$DURATION" -n \
        -f /tmp/design3.sql 2>&1)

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

log "==== pgbench Design 3 SWEEP ===="
column -t -s, "$SUMMARY"
log "Full CSV: $SUMMARY"
