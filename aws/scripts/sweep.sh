#!/usr/bin/env bash
# sweep.sh — drive the parameter-sweep matrix.
#
# Walks (instance_class × order_size × concurrency × duration × design) and
# invokes run-test-aws.sh for each combo. For instance-class flips, we
# re-apply Terraform with the new db_instance_class variable and wait for
# the RDS modification to complete.
#
# Resumability:
#   The sweep writes runs/aws/sweep-<sweep_id>/index.csv with one row per
#   combo: combo_id, status (pending|running|done|failed), run_id, recon.
#   On restart we read this file and skip combos with status=done.
#
# Cost note:
#   Instance-class modifications take 5-15 min each. A full sweep across
#   {2,4,8,16}xlarge × 4 K values × 2 designs is 32 combos × ~45 min =
#   24 wall-clock hours. Plan for an overnight run, or trim the matrix.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"

require_cmd kubectl helm terraform jq aws

# ---- defaults -----------------------------------------------------------
SWEEP_ID="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
INSTANCE_CLASSES=(db.r6i.2xlarge db.r6i.4xlarge db.r6i.8xlarge db.r6i.16xlarge)
K_VALUES=(10 100 1000 10000)
DESIGNS=(single partitioned)
RPS=750
INVENTORY=100000000
INVENTORY_BIG=20000000000  # used when K=10000
DURATION="30m"
WARMUP="1m"
PARTITION_COUNT_DEFAULT=128
PARTITION_COUNT_BIG=256

usage() {
    cat <<USAGE
Usage: $0 [options]

Tune the matrix via env-vars or CLI flags:
  --sweep-id      <id>      override sweep id (default: timestamp)
  --classes       a,b,c     comma-separated instance classes
  --k-values      10,100    comma-separated avg_k values
  --designs       single,partitioned
  --rps           <int>     default 750
  --inventory     <int>     default 100M (for K!=10000)
  --duration      30m
  --warmup        1m
  --tag           <tag>     image tag, default \$PGSKIP_IMAGE_TAG or latest
USAGE
}

PARSED_TAG="${PGSKIP_IMAGE_TAG:-latest}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sweep-id)   SWEEP_ID="$2"; shift 2 ;;
        --classes)    IFS=',' read -ra INSTANCE_CLASSES <<<"$2"; shift 2 ;;
        --k-values)   IFS=',' read -ra K_VALUES <<<"$2"; shift 2 ;;
        --designs)    IFS=',' read -ra DESIGNS <<<"$2"; shift 2 ;;
        --rps)        RPS="$2"; shift 2 ;;
        --inventory)  INVENTORY="$2"; shift 2 ;;
        --duration)   DURATION="$2"; shift 2 ;;
        --warmup)     WARMUP="$2"; shift 2 ;;
        --tag)        PARSED_TAG="$2"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *) fatal "unknown arg: $1" ;;
    esac
done

SWEEP_DIR="$PGSKIP_ROOT/runs/aws/sweep-$SWEEP_ID"
mkdir -p "$SWEEP_DIR"
INDEX="$SWEEP_DIR/index.csv"
if [[ ! -f "$INDEX" ]]; then
    echo "combo_id,instance_class,design,k,rps,inventory,status,run_id,recon" >"$INDEX"
fi

# Build the combo list.
declare -a COMBOS
combo_id=0
for ic in "${INSTANCE_CLASSES[@]}"; do
  for design in "${DESIGNS[@]}"; do
    for k in "${K_VALUES[@]}"; do
        if [[ "$k" -eq 10000 ]]; then
            inv=$INVENTORY_BIG; pc=$PARTITION_COUNT_BIG
        else
            inv=$INVENTORY; pc=$PARTITION_COUNT_DEFAULT
        fi
        COMBOS+=("$combo_id|$ic|$design|$k|$RPS|$inv|$pc")
        combo_id=$((combo_id + 1))
    done
  done
done

is_done() {
    local cid="$1"
    awk -F',' -v cid="$cid" '$1==cid && $7=="done" { found=1 } END { exit found?0:1 }' "$INDEX"
}

set_status() {
    local cid="$1" status="$2" run_id="${3:-}" recon="${4:-}"
    local row=""
    for combo in "${COMBOS[@]}"; do
        IFS='|' read -ra parts <<<"$combo"
        if [[ "${parts[0]}" == "$cid" ]]; then
            row="${parts[0]},${parts[1]},${parts[2]},${parts[3]},${parts[4]},${parts[5]},$status,$run_id,$recon"
            break
        fi
    done
    # Replace existing row if present, else append.
    if grep -q "^$cid," "$INDEX"; then
        # in-place rewrite (BSD/GNU sed quirks — use awk + temp file)
        awk -F',' -v cid="$cid" -v repl="$row" 'BEGIN{OFS=","} $1==cid {print repl; next} {print}' "$INDEX" >"$INDEX.tmp"
        mv "$INDEX.tmp" "$INDEX"
    else
        echo "$row" >>"$INDEX"
    fi
}

current_instance_class() {
    terraform -chdir="$TF_DIR" output -raw rds_endpoint >/dev/null 2>&1 || return 0
    aws rds describe-db-instances \
        --region "$(aws_region)" \
        --db-instance-identifier "$(tf_output eks_cluster_name)-rds" \
        --query 'DBInstances[0].DBInstanceClass' \
        --output text 2>/dev/null || echo ""
}

apply_class() {
    local target="$1"
    local current; current="$(current_instance_class)"
    if [[ "$current" == "$target" ]]; then
        log "Instance class already $target — skipping terraform apply"
        return
    fi
    log "Switching RDS to $target via terraform apply"
    terraform -chdir="$TF_DIR" apply -auto-approve \
        -var "db_instance_class=$target"
    # apply_immediately=true on the instance triggers the modification right
    # away; wait for it to settle before we send load.
    aws rds wait db-instance-available \
        --region "$(aws_region)" \
        --db-instance-identifier "$(tf_output eks_cluster_name)-rds"
    log "RDS modification complete"
}

# ---- main loop ----------------------------------------------------------
for combo in "${COMBOS[@]}"; do
    IFS='|' read -ra parts <<<"$combo"
    cid="${parts[0]}"; ic="${parts[1]}"; design="${parts[2]}"; k="${parts[3]}"
    rps="${parts[4]}"; inv="${parts[5]}"; pc="${parts[6]}"

    if is_done "$cid"; then
        log "[combo $cid] already done — skip ($ic $design K=$k)"
        continue
    fi

    set_status "$cid" "running"

    log "[combo $cid] $ic $design K=$k inv=$inv rps=$rps"
    apply_class "$ic"

    # Always reseed when the design changes or on the first combo for the class.
    rc=0
    "$SCRIPT_DIR/run-test-aws.sh" \
        --design "$design" \
        --inventory "$inv" \
        --partition-count "$pc" \
        --rps "$rps" \
        --avg-k "$k" \
        --duration "$DURATION" \
        --warmup "$WARMUP" \
        --reseed \
        --image-tag "$PARSED_TAG" \
        --output "$SWEEP_DIR/combo-$cid" \
        2>&1 | tee "$SWEEP_DIR/combo-$cid.log" || rc=$?

    recon="UNKNOWN"
    if [[ -f "$SWEEP_DIR/combo-$cid/reconciliation.txt" ]]; then
        recon="$(awk -F'|' '{print $1}' "$SWEEP_DIR/combo-$cid/reconciliation.txt" | tr -d ' ')"
    fi
    run_id="$(jq -r '.run_id // ""' "$SWEEP_DIR/combo-$cid/run-params.json" 2>/dev/null || echo "")"

    if [[ "$rc" -eq 0 && "$recon" == "PASS" ]]; then
        set_status "$cid" "done" "$run_id" "$recon"
    else
        set_status "$cid" "failed" "$run_id" "$recon"
    fi
done

log "Sweep complete. Index: $INDEX"
column -ts, "$INDEX"
