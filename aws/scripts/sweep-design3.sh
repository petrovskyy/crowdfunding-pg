#!/usr/bin/env bash
# sweep-design3.sh — find the Design 3 throughput ceiling.
#
# For each rps in RPS_LIST:
#   1. Reset the offerings row to a huge inventory so depletion never happens
#      during the test window.
#   2. Run run-test-aws.sh with --design counter at the target rps.
#   3. Pull PI attribution + CloudWatch peaks for the test window.
#   4. Append a row to /tmp/d3-sweep-summary.csv with the headlines.
#
# Total wall time: ~3-4 min per rps step, dominated by the 2 min Gatling run.
#
# Usage: bash aws/scripts/sweep-design3.sh
#        (intended to be run in the background; see /tmp/d3-sweep.log)

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
RPS_LIST=(500 1000 2000 4000)
DURATION_SEC=120
WARMUP_SEC=15
# 50B shares: even at 8000 rps × K=5000 × 135s = 5.4B used; 9× headroom.
INVENTORY=50000000000

PGSKIP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUMMARY=/tmp/d3-sweep-summary.csv

echo "rps_target,run_id,ok,ko,total_orders_completed,duration_seen_sec,achieved_ops_sec,mean_ok_ms,p50_ok_ms,p95_ok_ms,locktx_aas,lockmgr_aas,walsync_aas,cpu_peak_pct,wal_peak_mbps,dbload_peak_aas" > "$SUMMARY"

log() { printf '\n[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

# Reset offering counter to INVENTORY and clear orders table so each run starts
# from a clean slate.
reset_state() {
    local pod="pgskip-reset-$$-$RANDOM"
    log "Resetting offerings row to $INVENTORY shares + truncating orders"
    local secret pass
    secret="$(aws secretsmanager get-secret-value --region "$REGION" --secret-id pgskip/db/master --query SecretString --output text)"
    pass="$(echo "$secret" | jq -r .password)"
    kubectl run "$pod" -n default --image=postgres:17 --restart=Never \
        --env="PGPASSWORD=$pass" -- \
        psql -h pgskip-rds.cbmw4kgc2is9.eu-west-2.rds.amazonaws.com -U pgskip_admin -d pgskip \
        -c "UPDATE offerings SET total_shares=$INVENTORY, available_shares=$INVENTORY, reserved_shares=0 WHERE id=1;" \
        -c "TRUNCATE orders;" \
        -c "VACUUM ANALYZE offerings;" >/dev/null 2>&1
    # Wait for pod to complete
    for _ in $(seq 1 30); do
        local phase
        phase="$(kubectl get pod "$pod" -n default -o jsonpath='{.status.phase}' 2>/dev/null || echo Pending)"
        if [[ "$phase" == "Succeeded" ]]; then break; fi
        if [[ "$phase" == "Failed" ]]; then
            kubectl logs "$pod" 2>&1 | tail -5
            kubectl delete pod "$pod" --ignore-not-found >/dev/null 2>&1
            return 1
        fi
        sleep 1
    done
    kubectl logs "$pod" 2>&1 | grep -E "UPDATE|TRUNCATE|VACUUM" | head -3 || true
    kubectl delete pod "$pod" -n default --ignore-not-found --wait=false >/dev/null 2>&1
}

# Pull a numeric value from a Gatling stats.js file. The file is JavaScript
# object-literal syntax (outer keys unquoted) so json.loads() rejects it.
# Each stat group looks like:
#     "numberOfRequests": { "total": "67500", "ok": "46230", "ko": "21270" }
# So we grep for the group's key followed by the inner key. Robust to spacing.
#
# Args: $1 = stats.js path, $2 = group, $3 = inner key (e.g., "numberOfRequests" "ok")
gatling_stat() {
    local statsfile="$1" group="$2" inner="$3"
    [[ -f "$statsfile" ]] || { echo 0; return; }
    python3 - "$statsfile" "$group" "$inner" <<'PY'
import sys, re
fp, group, inner = sys.argv[1], sys.argv[2], sys.argv[3]
t = open(fp).read()
# Match: "<group>": { ... "<inner>": "<value>" ... }, skipping nested braces
m = re.search(
    rf'"{re.escape(group)}":\s*\{{[^}}]*"{re.escape(inner)}":\s*"([0-9]+(?:\.[0-9]+)?)"',
    t, re.DOTALL)
print(m.group(1) if m else "0")
PY
}

cw_max() {
    local metric="$1" start="$2" end="$3"
    aws cloudwatch get-metric-statistics --region "$REGION" --namespace AWS/RDS \
        --metric-name "$metric" --dimensions Name=DBInstanceIdentifier,Value=pgskip-rds \
        --start-time "$start" --end-time "$end" --period 60 --statistics Maximum \
        --query 'max(Datapoints[].Maximum)' --output text 2>/dev/null \
        | sed 's/^None$/0/'
}

pi_avg() {
    local jsonfile="$1" event_name_pattern="$2"
    [[ -f "$jsonfile" ]] || { echo 0; return; }
    jq -r --arg pat "$event_name_pattern" '
        [.MetricList[] |
         select(.Key.Dimensions["db.wait_event.name"] // "" | test($pat))
         | ([.DataPoints[].Value] | add / (length // 1))]
        | (add // 0)' "$jsonfile" 2>/dev/null || echo 0
}

# Date-add helper that works on both BSD (macOS) and GNU (Linux) date.
date_add() {
    local iso="$1" delta_sec="$2"
    date -u -d "$iso $delta_sec sec" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
        || date -u -j -v "${delta_sec}S" -f '%Y-%m-%dT%H:%M:%SZ' "$iso" +%Y-%m-%dT%H:%M:%SZ
}

for RPS in "${RPS_LIST[@]}"; do
    echo "============================================================"
    log "STEP rps=$RPS"
    echo "============================================================"

    reset_state

    TEST_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    log "Running test (rps=$RPS, K=5000, duration=${DURATION_SEC}s)"
    # run-test-aws.sh exits non-zero because its final laptop-side
    # reconciliation can't reach the private RDS endpoint. The Gatling run +
    # S3 upload + cleanup all succeed before that. Hard-cap the call at 6 min
    # so a network hang on reconciliation can't stall the entire sweep.
    timeout --kill-after=10s 360 \
        bash "$PGSKIP_ROOT/aws/scripts/run-test-aws.sh" \
        --design counter \
        --inventory "$INVENTORY" \
        --rps "$RPS" \
        --avg-k 5000 \
        --k-distribution constant \
        --duration "${DURATION_SEC}s" \
        --warmup "${WARMUP_SEC}s" \
        --keep-up > "/tmp/d3-sweep-rps${RPS}.log" 2>&1 || true
    TEST_END="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # Find the run output dir
    RUN_DIR="$(ls -dt "$PGSKIP_ROOT"/runs/aws/counter_K5000_rps${RPS}_* 2>/dev/null | head -1)"
    if [[ -z "$RUN_DIR" ]]; then
        log "WARN: no RUN_DIR for rps=$RPS"
        continue
    fi
    RUN_ID="$(basename "$RUN_DIR")"
    log "  run_id=$RUN_ID"

    # PI attribution window: the test window plus 30s buffer each side.
    PI_START="$(date_add "$TEST_START" "-30")"
    PI_END="$(date_add "$TEST_END" "30")"
    log "  PI window: $PI_START → $PI_END"
    bash "$PGSKIP_ROOT/aws/scripts/pi-attribute.sh" \
        --identifier pgskip-rds \
        --start "$PI_START" --end "$PI_END" \
        --output "$RUN_DIR" >/dev/null 2>&1 || true

    # ---- Extract Gatling headline stats ----
    STATS_JS="$(find "$RUN_DIR/gatling" -name stats.js | head -1)"
    if [[ -n "$STATS_JS" ]]; then
        OK="$(gatling_stat "$STATS_JS" numberOfRequests ok)"
        KO="$(gatling_stat "$STATS_JS" numberOfRequests ko)"
        MEAN_OK="$(gatling_stat "$STATS_JS" meanResponseTime ok)"
        P50="$(gatling_stat "$STATS_JS" percentiles1 ok)"
        P95="$(gatling_stat "$STATS_JS" percentiles3 ok)"
    else
        OK=0; KO=0; MEAN_OK=0; P50=0; P95=0
    fi

    # ---- PI wait-event averages ----
    LOCKTX_AAS="$(pi_avg "$RUN_DIR/pi_raw/top_waits.json" '^Lock:transactionid$')"
    LOCKMGR_AAS="$(pi_avg "$RUN_DIR/pi_raw/top_waits.json" '^LWLock:LockManager$')"
    WALSYNC_AAS="$(pi_avg "$RUN_DIR/pi_raw/top_waits.json" '^IO:WalSync$')"

    # ---- CloudWatch peaks ----
    CPU_PEAK="$(cw_max CPUUtilization "$PI_START" "$PI_END")"
    WAL_BYTES="$(cw_max TransactionLogsGeneration "$PI_START" "$PI_END")"
    DBLOAD="$(cw_max DBLoad "$PI_START" "$PI_END")"
    WAL_MBPS="$(awk "BEGIN { printf \"%.2f\", $WAL_BYTES / 1048576 }")"

    # ---- Reservations completed (orders inserted minus pre-existing) ----
    # The sweep resets orders to 0 at the start of each run, so the count after
    # the test == orders completed in this run.
    pod_count="d3sweep-cnt-$$-$RANDOM"
    secret="$(aws secretsmanager get-secret-value --region "$REGION" --secret-id pgskip/db/master --query SecretString --output text)"
    pass="$(echo "$secret" | jq -r .password)"
    kubectl run "$pod_count" -n default --image=postgres:17 --restart=Never \
        --env="PGPASSWORD=$pass" -- \
        psql -h pgskip-rds.cbmw4kgc2is9.eu-west-2.rds.amazonaws.com -U pgskip_admin -d pgskip \
        -tAc "SELECT count(*) FROM orders;" >/dev/null 2>&1
    for _ in $(seq 1 30); do
        ph="$(kubectl get pod "$pod_count" -n default -o jsonpath='{.status.phase}' 2>/dev/null || echo Pending)"
        [[ "$ph" == "Succeeded" || "$ph" == "Failed" ]] && break
        sleep 1
    done
    RESERVATIONS="$(kubectl logs "$pod_count" 2>&1 | tr -d ' \n\r' | grep -oE '^[0-9]+$' | head -1)"
    [[ -z "$RESERVATIONS" ]] && RESERVATIONS=0
    kubectl delete pod "$pod_count" -n default --ignore-not-found --wait=false >/dev/null 2>&1

    # ---- Effective duration the loadgen actually drove ----
    # We capture wall time start→end of the script invocation.
    DUR=$(( $(date -u +%s -d "$TEST_END" 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$TEST_END" +%s) \
        - $(date -u +%s -d "$TEST_START" 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$TEST_START" +%s) ))
    OPS_SEC="$(awk "BEGIN { printf \"%.1f\", $RESERVATIONS / ($DURATION_SEC + $WARMUP_SEC) }")"

    # Append summary row
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$RPS" "$RUN_ID" \
        "$OK" "$KO" "$RESERVATIONS" "$DUR" "$OPS_SEC" \
        "$MEAN_OK" "$P50" "$P95" \
        "$LOCKTX_AAS" "$LOCKMGR_AAS" "$WALSYNC_AAS" \
        "$CPU_PEAK" "$WAL_MBPS" "$DBLOAD" \
        >> "$SUMMARY"

    log "  rps=$RPS done: ok=$OK ko=$KO reservations=$RESERVATIONS ops/sec=$OPS_SEC"
done

log "==== SWEEP SUMMARY ===="
column -t -s, "$SUMMARY"
log "Full CSV: $SUMMARY"
