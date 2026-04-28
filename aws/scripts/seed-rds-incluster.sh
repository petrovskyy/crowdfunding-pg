#!/usr/bin/env bash
# seed-rds-incluster.sh — same seed flow as seed-rds.sh, but driven from a pod
# inside EKS. Required because RDS is in private subnets; the laptop has no
# route to the 10.x address even with the SG /32 ingress rule.
#
# Usage:
#   bash aws/scripts/seed-rds-incluster.sh \
#     --design both --inventory 100000000 --partition-count 128

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"
require_cmd kubectl jq aws

DESIGN=both
INVENTORY=100000000
PARTITION_COUNT=128
NS=default
POD=pgskip-seed
TIMEOUT_MIN=20

while [[ $# -gt 0 ]]; do
    case "$1" in
        --design)          DESIGN="$2"; shift 2 ;;
        --inventory)       INVENTORY="$2"; shift 2 ;;
        --partition-count) PARTITION_COUNT="$2"; shift 2 ;;
        -h|--help)
            sed -n '3,15p' "$0" >&2; exit 0 ;;
        *) fatal "unknown arg: $1" ;;
    esac
done

# ---- Gather connection params from terraform + secrets manager ---------------
log "Resolving RDS endpoint + master credentials"
RDS_HOST="$(tf_output rds_address)"
RDS_PORT="$(tf_output rds_port)"
DB_NAME="$(tf_output rds_db_name)"
master_json="$(fetch_master_secret)"
PGUSER="$(jq -r .username <<<"$master_json")"
PGPASSWORD="$(jq -r .password <<<"$master_json")"
APP_USER="$(jq -r '.app_user // "pgskip"' <<<"$master_json")"

# Fresh passwords for auth_user + app_user (or reuse existing if set)
AUTH_PASSWORD="$(jq -r '.auth_password // ""' <<<"$master_json")"
APP_PASSWORD="$(jq -r '.app_password // ""'  <<<"$master_json")"
if [[ -z "$AUTH_PASSWORD" ]]; then
    AUTH_PASSWORD="$(openssl rand -hex 16)"
fi
if [[ -z "$APP_PASSWORD" ]]; then
    APP_PASSWORD="$(openssl rand -hex 16)"
fi

# Persist generated passwords back to Secrets Manager so run-test-aws.sh
# picks them up for the Helm values.
SECRET_NAME="$(tf_output master_password_secret_name)"
log "Updating Secrets Manager with auth/app passwords"
aws secretsmanager update-secret \
    --region "$(aws_region)" \
    --secret-id "$SECRET_NAME" \
    --secret-string "$(jq \
        --arg authpw "$AUTH_PASSWORD" \
        --arg apppw  "$APP_PASSWORD" \
        '. + {auth_password:$authpw, app_password:$apppw}' <<<"$master_json")" \
    >/dev/null

# ---- Cleanup helper ---------------------------------------------------------
cleanup() {
    set +e
    kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

# ---- Bring up a long-lived seed pod -----------------------------------------
log "Starting seed pod"
kubectl delete pod "$POD" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1
kubectl run "$POD" -n "$NS" --image=postgres:17 --restart=Never \
    --env="PGHOST=$RDS_HOST" \
    --env="PGPORT=$RDS_PORT" \
    --env="PGDATABASE=$DB_NAME" \
    --env="PGUSER=$PGUSER" \
    --env="PGPASSWORD=$PGPASSWORD" \
    --command -- sleep 7200 >/dev/null
kubectl wait --for=condition=Ready "pod/$POD" -n "$NS" --timeout=120s

# Confirm connectivity
log "Probing RDS connectivity from inside the cluster"
kubectl exec -n "$NS" "$POD" -- psql -v ON_ERROR_STOP=1 -tAc "SELECT 'connected'" \
    || fatal "psql failed from inside cluster — check EKS node SG -> RDS allow rule"

# ---- Copy all SQL files into the pod ----------------------------------------
log "Copying SQL into the pod"
SQL_FILES=(
    "$PGSKIP_ROOT/aws/sql/00_create_authuser.sql"
    "$PGSKIP_ROOT/db/migrations/V1__design1_single_table.sql"
    "$PGSKIP_ROOT/db/migrations/V2__design2_partitioned_counter.sql"
    "$PGSKIP_ROOT/db/migrations/V3__idempotency.sql"
    "$PGSKIP_ROOT/db/migrations/V4__design3_single_counter.sql"
    "$PGSKIP_ROOT/db/seed/seed_design1.sql"
    "$PGSKIP_ROOT/db/seed/seed_design2.sql"
    "$PGSKIP_ROOT/db/seed/seed_design3.sql"
)
for f in "${SQL_FILES[@]}"; do
    kubectl cp "$f" "$NS/$POD:/tmp/$(basename "$f")"
done

# ---- Run the seed sequence --------------------------------------------------
exec_psql() {
    kubectl exec -n "$NS" "$POD" -- psql -v ON_ERROR_STOP=1 "$@"
}

log "Step 1: create auth user, app user, extensions"
exec_psql \
    -v auth_user="pgskip_authuser" \
    -v auth_password="$AUTH_PASSWORD" \
    -v app_user="$APP_USER" \
    -v app_password="$APP_PASSWORD" \
    -f /tmp/00_create_authuser.sql

log "Step 2: applying migrations"
for v in V1__design1_single_table.sql V2__design2_partitioned_counter.sql V3__idempotency.sql V4__design3_single_counter.sql; do
    log "  $v"
    exec_psql -f "/tmp/$v"
done

log "Step 3: granting privileges to app user $APP_USER"
exec_psql -c "GRANT USAGE ON SCHEMA public TO $APP_USER;
              GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO $APP_USER;
              GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO $APP_USER;
              ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO $APP_USER;
              ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO $APP_USER;"

if [[ "$DESIGN" == "single" || "$DESIGN" == "both" || "$DESIGN" == "all" ]]; then
    log "Step 4a: seeding Design 1 ($INVENTORY rows)"
    exec_psql -v inventory="$INVENTORY" -f /tmp/seed_design1.sql
fi

if [[ "$DESIGN" == "partitioned" || "$DESIGN" == "both" || "$DESIGN" == "all" ]]; then
    log "Step 4b: seeding Design 2 ($INVENTORY across $PARTITION_COUNT partitions)"
    exec_psql -v inventory="$INVENTORY" -v partitions="$PARTITION_COUNT" -f /tmp/seed_design2.sql
fi

if [[ "$DESIGN" == "counter" || "$DESIGN" == "all" ]]; then
    log "Step 4c: seeding Design 3 (single counter row, $INVENTORY shares)"
    exec_psql -v inventory="$INVENTORY" -f /tmp/seed_design3.sql
fi

log "Step 5: sanity check"
exec_psql -c "\dt" -c "SELECT count(*) AS shares, count(*) FILTER (WHERE state=0) AS issued FROM shares;" \
          -c "SELECT count(*) AS partitions, sum(capacity) AS capacity, sum(available) AS available FROM share_partitions;" \
          -c "SELECT id, total_shares, available_shares, reserved_shares FROM offerings;"

log "Seed complete"
