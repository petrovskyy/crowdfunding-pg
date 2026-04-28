#!/usr/bin/env bash
# run-test-aws.sh — orchestrate one pg-skip Phase 1 test against EKS + RDS.
#
# This is the AWS analogue of /scripts/run-test.sh. It does NOT touch
# Terraform; it assumes `terraform apply` and `build-and-push.sh` have
# already run and `seed-rds.sh` has populated the database.
#
# Steps:
#   1. parse + validate args
#   2. fetch terraform outputs (RDS endpoint, ECR base, S3 bucket, ARNs)
#   3. compute RUN_ID from args + timestamp
#   4. (if --reseed) re-seed the DB via seed-rds.sh
#   5. helm upgrade --install pgskip-pgbouncer + pgskip-app
#   6. wait for app /readyz
#   7. helm install pgskip-collector (Job) with the run id
#   8. helm install pgskip-loadgen   (Job) with the run id; wait for completion
#   9. wait for collector to drain + upload to S3, then delete its Job
#  10. download all run artefacts from S3 to runs/aws/<RUN_ID>/
#  11. reconciliation via psql
#  12. write summary, optionally tear down (--keep-up)
#
# This script is idempotent: rerunning with the same RUN_ID re-uploads
# artefacts and re-runs reconciliation. To force a fresh run, pass a new
# --output dir or omit it (timestamped default).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"

require_cmd kubectl helm terraform jq aws psql

# ---- defaults --------------------------------------------------------------
DESIGN=""
INVENTORY=""
PARTITION_COUNT="128"
RPS=""
AVG_K=""
K_DISTRIBUTION="constant"
DURATION="30m"
WARMUP="1m"
SAMPLE_INTERVAL="5s"
RESEED="false"
KEEP_UP="false"
OUTPUT_DIR=""
IMAGE_TAG="${PGSKIP_IMAGE_TAG:-latest}"
VALUES_FILE="$VALUES_DIR/values.yaml"
EXTRA_VALUES_FILE=""

usage() {
    cat <<USAGE
Usage: $0 [options]

Required:
  --design        single | partitioned
  --inventory     <int>
  --rps           <int>
  --avg-k         <int>

Optional:
  --partition-count <int>           default 128
  --k-distribution  constant|exp    default constant
  --duration        e.g. 30m        default 30m
  --warmup          e.g. 1m         default 1m
  --sample-interval e.g. 5s         default 5s
  --reseed                          re-seed DB before the run
  --keep-up                         do not uninstall after the run
  --output          <dir>           default runs/aws/<RUN_ID>
  --image-tag       <tag>           default \$PGSKIP_IMAGE_TAG or latest
  --values          <file>          default aws/k8s/values/values.yaml
  --extra-values    <file>          additional -f file (e.g. values-prod-load.yaml)
USAGE
}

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
        --reseed)            RESEED="true"; shift 1 ;;
        --keep-up)           KEEP_UP="true"; shift 1 ;;
        --output)            OUTPUT_DIR="$2"; shift 2 ;;
        --image-tag)         IMAGE_TAG="$2"; shift 2 ;;
        --values)            VALUES_FILE="$2"; shift 2 ;;
        --extra-values)      EXTRA_VALUES_FILE="$2"; shift 2 ;;
        -h|--help)           usage; exit 0 ;;
        *) fatal "unknown arg: $1" ;;
    esac
done

[[ -n "$DESIGN" && -n "$INVENTORY" && -n "$RPS" && -n "$AVG_K" ]] || { usage; exit 2; }
case "$DESIGN" in single|partitioned|counter) ;; *) fatal "--design must be single|partitioned|counter" ;; esac

to_seconds() {
    local v="$1"
    if   [[ "$v" =~ ^([0-9]+)s$ ]]; then echo "${BASH_REMATCH[1]}"
    elif [[ "$v" =~ ^([0-9]+)m$ ]]; then echo $(( ${BASH_REMATCH[1]} * 60 ))
    elif [[ "$v" =~ ^([0-9]+)h$ ]]; then echo $(( ${BASH_REMATCH[1]} * 3600 ))
    elif [[ "$v" =~ ^[0-9]+$ ]];     then echo "$v"
    else fatal "bad duration: $v"
    fi
}
DURATION_SEC=$(to_seconds "$DURATION")
WARMUP_SEC=$(to_seconds "$WARMUP")
SAMPLE_INTERVAL_SEC=$(to_seconds "$SAMPLE_INTERVAL")

TIMESTAMP="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
RUN_ID="${DESIGN}_K${AVG_K}_rps${RPS}_${TIMESTAMP}"
# Helm release names must be lowercase, no underscores, and ≤53 chars total.
# RUN_ID is too long once prefixed with "pgskip-collector-", so we use a
# short hash. RUN_ID still drives output dirs and S3 keys (where capitals /
# underscores / length are fine).
RUN_ID_HELM="run-$(echo -n "$RUN_ID" | shasum | cut -c1-12)"
[[ -n "$OUTPUT_DIR" ]] || OUTPUT_DIR="$PGSKIP_ROOT/runs/aws/$RUN_ID"
mkdir -p "$OUTPUT_DIR"

# ---- terraform outputs -----------------------------------------------------
log "Reading terraform outputs"
RDS_HOST="$(tf_output rds_address)"
RDS_PORT="$(tf_output rds_port)"
DB_NAME="$(tf_output rds_db_name)"
ECR_BASE="$(ecr_base)"
S3_BUCKET="$(tf_output results_bucket)"
SECRET_NAME="$(tf_output master_password_secret_name)"
APP_ROLE_ARN="$(tf_output irsa_app_role_arn)"
COLL_ROLE_ARN="$(tf_output irsa_collector_role_arn)"
REGION="$(aws_region)"
EKS_CLUSTER="$(tf_output eks_cluster_name)"

[[ -n "$RDS_HOST" ]] || fatal "rds_address output missing — has terraform been applied?"

# Make sure kubectl is talking to the right cluster.
log "Configuring kubectl"
aws eks update-kubeconfig --region "$REGION" --name "$EKS_CLUSTER" >/dev/null

# ---- (optional) reseed -----------------------------------------------------
if [[ "$RESEED" == "true" ]]; then
    log "Reseeding RDS ($DESIGN, inventory=$INVENTORY)"
    "$SCRIPT_DIR/seed-rds.sh" \
        --design "$DESIGN" \
        --inventory "$INVENTORY" \
        --partition-count "$PARTITION_COUNT"
fi

# ---- secrets sync to k8s ---------------------------------------------------
log "Syncing DB credentials Secret to namespace pgskip"
master_json="$(fetch_master_secret)"
APP_USER="$(jq -r '.app_user // "pgskip"' <<<"$master_json")"
APP_PW="$(jq -r '.app_password // empty' <<<"$master_json")"
AUTH_PW="$(jq -r '.auth_password // empty' <<<"$master_json")"
MASTER_USER="$(jq -r .username <<<"$master_json")"
MASTER_PW="$(jq -r .password <<<"$master_json")"

[[ -n "$APP_PW"  ]] || fatal "app_password missing in $SECRET_NAME — run seed-rds.sh first"
[[ -n "$AUTH_PW" ]] || fatal "auth_password missing in $SECRET_NAME — run seed-rds.sh first"

kubectl create namespace pgskip --dry-run=client -o yaml | kubectl apply -f -

# Master creds (used by collector — needs pg_stat_statements_reset privilege).
kubectl create secret generic pgskip-rds-master \
    --namespace pgskip \
    --from-literal=username="$MASTER_USER" \
    --from-literal=password="$MASTER_PW" \
    --dry-run=client -o yaml | kubectl apply -f -

# App creds — the app reads these via the AWS SDK at boot from Secrets
# Manager (PGSKIP_DB_PASS_SECRET_NAME). We DO NOT mount the password as a
# Kubernetes Secret to keep it out of etcd; the IRSA role grants the app
# pod GetSecretValue.

# ---- copy snapshot.sql into the collector chart's files dir ----------------
log "Bundling snapshot.sql into collector chart"
mkdir -p "$CHARTS_DIR/pgskip-collector/files"
cp "$PGSKIP_ROOT/db/observability/snapshot.sql" \
   "$CHARTS_DIR/pgskip-collector/files/snapshot.sql"

# ---- helm install: pgbouncer ----------------------------------------------
log "Helm upgrade pgskip-pgbouncer"
HELM_VALUES_ARGS=(-f "$VALUES_FILE")
if [[ -n "$EXTRA_VALUES_FILE" ]]; then HELM_VALUES_ARGS+=(-f "$EXTRA_VALUES_FILE"); fi

helm upgrade --install pgskip-pgbouncer "$CHARTS_DIR/pgskip-pgbouncer" \
    --namespace pgskip --create-namespace \
    "${HELM_VALUES_ARGS[@]}" \
    --set global.region="$REGION" \
    --set global.ecrBase="$ECR_BASE" \
    --set global.imageTag="$IMAGE_TAG" \
    --set global.rdsHost="$RDS_HOST" \
    --set global.rdsPort="$RDS_PORT" \
    --set global.dbName="$DB_NAME" \
    --set global.appUser="$APP_USER" \
    --set-string pgbouncer.authPasswordPlain="$AUTH_PW" \
    --set-string pgbouncer.appPasswordPlain="$APP_PW"

kubectl rollout status -n pgskip deployment/pgskip-pgbouncer --timeout=300s

# ---- helm install: app -----------------------------------------------------
log "Helm upgrade pgskip-app (design=$DESIGN, partitions=$PARTITION_COUNT)"
helm upgrade --install pgskip-app "$CHARTS_DIR/pgskip-app" \
    --namespace pgskip \
    "${HELM_VALUES_ARGS[@]}" \
    --set global.region="$REGION" \
    --set global.ecrBase="$ECR_BASE" \
    --set global.imageTag="$IMAGE_TAG" \
    --set global.rdsHost="$RDS_HOST" \
    --set global.dbName="$DB_NAME" \
    --set global.appUser="$APP_USER" \
    --set global.masterSecretName="$SECRET_NAME" \
    --set app.design="$DESIGN" \
    --set app.partitionCount="$PARTITION_COUNT" \
    --set app.serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="$APP_ROLE_ARN"

kubectl rollout status -n pgskip deployment/pgskip-app --timeout=300s

# ---- collector Job ---------------------------------------------------------
log "Submitting pgskip-collector Job for run $RUN_ID"
kubectl delete job -n pgskip "pgskip-collector-$RUN_ID_HELM" --ignore-not-found
helm upgrade --install "pgskip-collector-$RUN_ID_HELM" "$CHARTS_DIR/pgskip-collector" \
    --namespace pgskip \
    "${HELM_VALUES_ARGS[@]}" \
    --set global.region="$REGION" \
    --set global.ecrBase="$ECR_BASE" \
    --set global.imageTag="$IMAGE_TAG" \
    --set global.rdsHost="$RDS_HOST" \
    --set global.rdsPort="$RDS_PORT" \
    --set global.dbName="$DB_NAME" \
    --set global.masterSecretName="$SECRET_NAME" \
    --set global.s3ResultsBucket="$S3_BUCKET" \
    --set collector.runId="$RUN_ID_HELM" \
    --set collector.sampleIntervalSec="$SAMPLE_INTERVAL_SEC" \
    --set collector.durationSec=$((DURATION_SEC + WARMUP_SEC + 60)) \
    --set collector.serviceAccount.annotations."eks\.amazonaws\.com/role-arn"="$COLL_ROLE_ARN"

# ---- loadgen Job (blocking) -----------------------------------------------
# Capture wall-clock window for the test so pi-attribute.sh can pull the right
# slice of Performance Insights data afterwards.
TEST_START_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "Submitting pgskip-loadgen Job (rps=$RPS, duration=${DURATION_SEC}s, K=$AVG_K)  [test-start=$TEST_START_ISO]"
kubectl delete job -n pgskip "pgskip-loadgen-$RUN_ID_HELM" --ignore-not-found
helm upgrade --install "pgskip-loadgen-$RUN_ID_HELM" "$CHARTS_DIR/pgskip-loadgen" \
    --namespace pgskip \
    "${HELM_VALUES_ARGS[@]}" \
    --set global.region="$REGION" \
    --set global.ecrBase="$ECR_BASE" \
    --set global.imageTag="$IMAGE_TAG" \
    --set global.s3ResultsBucket="$S3_BUCKET" \
    --set loadgen.runId="$RUN_ID_HELM" \
    --set loadgen.design="$DESIGN" \
    --set loadgen.targetRps="$RPS" \
    --set loadgen.durationSec="$DURATION_SEC" \
    --set loadgen.warmupSec="$WARMUP_SEC" \
    --set loadgen.avgK="$AVG_K" \
    --set loadgen.kDistribution="$K_DISTRIBUTION"

LOADGEN_TIMEOUT=$(( (WARMUP_SEC + DURATION_SEC + 600) ))
log "Waiting up to ${LOADGEN_TIMEOUT}s for loadgen run to finish"

# Find the loadgen pod once it's running. The Job creates one Pod; wait
# for it to exist, then poll inside the container for the sentinel file
# the loadgen entrypoint touches when Gatling has finished writing reports.
loadgen_pod=""
for _ in $(seq 1 60); do
    loadgen_pod="$(kubectl get pods -n pgskip \
        -l "pgskip.io/run-id=$RUN_ID_HELM,app.kubernetes.io/name=pgskip-loadgen" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    [[ -n "$loadgen_pod" ]] && break
    sleep 2
done
[[ -n "$loadgen_pod" ]] || fatal "loadgen pod never appeared"

deadline=$((SECONDS + LOADGEN_TIMEOUT))
while (( SECONDS < deadline )); do
    if kubectl exec -n pgskip "$loadgen_pod" -- test -f /results/.done 2>/dev/null; then
        log "loadgen sentinel observed (.done) — Gatling reports ready"
        break
    fi
    sleep 5
done

# ---- copy Gatling reports out of the loadgen pod --------------------------
# Pod is intentionally kept alive for ~5 min after the run by the Helm
# chart's command (sleep 300) so kubectl cp works.
log "Pulling Gatling reports from loadgen pod $loadgen_pod"
mkdir -p "$OUTPUT_DIR/gatling"
kubectl cp -n pgskip "$loadgen_pod:/results/." "$OUTPUT_DIR/gatling/" || \
    log "kubectl cp from loadgen failed (pod may have been GC'd)"
if [[ -n "$S3_BUCKET" && -d "$OUTPUT_DIR/gatling" ]]; then
    aws s3 cp --region "$REGION" --recursive \
        "$OUTPUT_DIR/gatling/" "s3://$S3_BUCKET/runs/$RUN_ID_HELM/gatling/" >/dev/null || true
fi
# Now we can let the Job die.
kubectl delete job -n pgskip "pgskip-loadgen-$RUN_ID_HELM" --ignore-not-found

# ---- give the collector a chance to upload its CSVs ------------------------
log "Waiting up to 120s for collector Job to drain"
kubectl wait -n pgskip --for=condition=complete \
    job/pgskip-collector-"$RUN_ID_HELM" --timeout=120s \
    || kubectl delete job -n pgskip pgskip-collector-"$RUN_ID_HELM" --ignore-not-found

# ---- pull artefacts from S3 ----------------------------------------------
log "Downloading artefacts from s3://$S3_BUCKET/runs/$RUN_ID_HELM/"
aws s3 sync --region "$REGION" "s3://$S3_BUCKET/runs/$RUN_ID_HELM/" "$OUTPUT_DIR/" || true

# Save run params + small audit blob.
cat >"$OUTPUT_DIR/run-params.json" <<JSON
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
  "image_tag": "$IMAGE_TAG",
  "rds_host": "$RDS_HOST",
  "started_at": "$TIMESTAMP"
}
JSON
aws s3 cp --region "$REGION" "$OUTPUT_DIR/run-params.json" \
    "s3://$S3_BUCKET/runs/$RUN_ID_HELM/run-params.json" >/dev/null

# ---- reconciliation -------------------------------------------------------
log "Running reconciliation against RDS"
export PGPASSWORD="$MASTER_PW"
PSQL_BASE=(psql -v ON_ERROR_STOP=1 -h "$RDS_HOST" -p "$RDS_PORT" -U "$MASTER_USER" -d "$DB_NAME")

recon_pass="UNKNOWN"
recon_detail=""
if [[ "$DESIGN" == "single" ]]; then
    reserved=$("${PSQL_BASE[@]}" -At -c "SELECT count(*) FROM shares WHERE state IN (1,2)")
    issued=$("${PSQL_BASE[@]}" -At -c "SELECT count(*) FROM shares")
    recon_detail="reserved=$reserved issued=$issued inventory=$INVENTORY"
    if (( reserved <= INVENTORY )); then recon_pass="PASS"; else recon_pass="FAIL"; fi
else
    reserved=$("${PSQL_BASE[@]}" -At -c "SELECT COALESCE(sum(capacity - available), 0) FROM share_partitions")
    capacity=$("${PSQL_BASE[@]}" -At -c "SELECT COALESCE(sum(capacity), 0) FROM share_partitions")
    alloc=$("${PSQL_BASE[@]}"   -At -c "SELECT COALESCE(sum(count), 0) FROM allocations")
    recon_detail="reserved_via_partitions=$reserved sum_allocations=$alloc capacity=$capacity"
    if (( reserved == alloc )) && (( reserved <= capacity )) && (( capacity == INVENTORY )); then
        recon_pass="PASS"
    else
        recon_pass="FAIL"
    fi
fi

{
    echo "RUN_ID:        $RUN_ID"
    echo "OUTPUT_DIR:    $OUTPUT_DIR"
    echo "S3:            s3://$S3_BUCKET/runs/$RUN_ID_HELM/"
    echo "DESIGN:        $DESIGN  (partitions=$PARTITION_COUNT)"
    echo "INVENTORY:     $INVENTORY"
    echo "TARGET_RPS:    $RPS  (avg_k=$AVG_K, dist=$K_DISTRIBUTION)"
    echo "DURATION:      ${DURATION_SEC}s (warmup ${WARMUP_SEC}s)"
    echo "RECONCILE:     $recon_pass — $recon_detail"
} | tee "$OUTPUT_DIR/summary.txt"
echo "$recon_pass | $recon_detail" > "$OUTPUT_DIR/reconciliation.txt"

# ---- Performance Insights attribution -------------------------------------
# PI substitutes for pg_wait_sampling on RDS (see docs/db-design-spec.md §7.4).
# Pulls top waits, top SQL, and the LWLock:LockManager × sql.id matrix for the
# test window. PI samples at 1Hz so we widen the window by 30s on each end so
# samples near the boundary are not lost.
TEST_END_ISO="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PI_START="$(date -u -d "$TEST_START_ISO - 30 sec" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' -v -30S "$TEST_START_ISO" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || echo "$TEST_START_ISO")"
PI_END="$(date -u -d "$TEST_END_ISO + 30 sec" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' -v +30S "$TEST_END_ISO" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || echo "$TEST_END_ISO")"
log "Pulling Performance Insights attribution for [$PI_START → $PI_END]"
if bash "$REPO_ROOT/aws/scripts/pi-attribute.sh" \
    --identifier "$RDS_INSTANCE_ID" \
    --start "$PI_START" --end "$PI_END" \
    --output "$OUTPUT_DIR" --region "$REGION" 2>&1 \
    | tee -a "$OUTPUT_DIR/pi_attribution.log"; then
    log "PI attribution written under $OUTPUT_DIR/pi_*.csv"
else
    log "WARN: PI attribution failed; raw run data still in $OUTPUT_DIR"
fi

# ---- teardown -------------------------------------------------------------
if [[ "$KEEP_UP" == "false" ]]; then
    log "Tearing down per-run Helm releases"
    helm uninstall -n pgskip "pgskip-loadgen-$RUN_ID_HELM"   --ignore-not-found || true
    helm uninstall -n pgskip "pgskip-collector-$RUN_ID_HELM" --ignore-not-found || true
fi

if [[ "$recon_pass" == "PASS" ]]; then
    log "DONE — $RUN_ID"
    exit 0
fi
log "DONE WITH FAILURES — reconciliation=$recon_pass"
exit 1
