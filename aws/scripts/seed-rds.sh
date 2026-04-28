#!/usr/bin/env bash
# seed-rds.sh — apply migrations + seed inventory against RDS.
#
# Strategy:
#   The seed runs from the engineer's laptop via psql, NOT from inside the
#   cluster. This is intentional:
#     * RDS is reachable only from the EKS node SG and any extra CIDRs the
#       user puts in extra_db_ingress_cidrs (recommended: your laptop's /32).
#     * Running seed from the laptop avoids the "where is psql installed
#       in the cluster?" question and keeps long-running seeds debuggable.
#     * For very large seeds (10B+ rows), exec into a one-shot pod with the
#       bigger pipe; see the runbook §8.
#
# Idempotent: reruns drop+rebuild the relevant tables before seeding.
#
# Usage:
#   aws/scripts/seed-rds.sh \
#     --design single|partitioned|both \
#     --inventory 100000000 \
#     [--partition-count 128] \
#     [--auth-password <generate-or-pass>] \
#     [--app-password <generate-or-pass>]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"

require_cmd psql terraform jq aws

DESIGN=""
INVENTORY=""
PARTITION_COUNT="128"
AUTH_PASSWORD=""
APP_PASSWORD=""

usage() {
    cat <<USAGE
Usage: $0 --design single|partitioned|both --inventory <int> [options]

Options:
  --partition-count <int>    Design 2 partition count (default 128)
  --auth-password   <str>    pgbouncer auth user password (default: generated)
  --app-password    <str>    pgskip app user password    (default: generated)
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --design)            DESIGN="$2"; shift 2 ;;
        --inventory)         INVENTORY="$2"; shift 2 ;;
        --partition-count)   PARTITION_COUNT="$2"; shift 2 ;;
        --auth-password)     AUTH_PASSWORD="$2"; shift 2 ;;
        --app-password)      APP_PASSWORD="$2"; shift 2 ;;
        -h|--help)           usage; exit 0 ;;
        *) fatal "unknown arg: $1" ;;
    esac
done

[[ -n "$DESIGN" && -n "$INVENTORY" ]] || { usage; exit 2; }
case "$DESIGN" in single|partitioned|both) ;; *) fatal "--design must be single|partitioned|both" ;; esac

RDS_HOST="$(tf_output rds_address)"
RDS_PORT="$(tf_output rds_port)"
DB_NAME="$(tf_output rds_db_name)"
[[ -n "$RDS_HOST" ]] || fatal "rds_address not in terraform output — is the apply complete?"

log "Fetching master DB credentials from Secrets Manager"
master_json="$(fetch_master_secret)"
PGUSER="$(jq -r .username <<<"$master_json")"
PGPASSWORD="$(jq -r .password <<<"$master_json")"
APP_USER="$(jq -r '.app_user // "pgskip"' <<<"$master_json")"
export PGPASSWORD

if [[ -z "$AUTH_PASSWORD" ]]; then
    AUTH_PASSWORD="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)"
fi
if [[ -z "$APP_PASSWORD" ]]; then
    APP_PASSWORD="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)"
fi

# Persist generated passwords back to Secrets Manager for re-use by other
# scripts (the run-test-aws.sh script reads them when populating the helm
# values).
SECRET_NAME="$(tf_output master_password_secret_name)"
log "Updating Secrets Manager with auth_user + app_user passwords"
aws secretsmanager update-secret \
    --region "$(aws_region)" \
    --secret-id "$SECRET_NAME" \
    --secret-string "$(jq \
        --arg authpw "$AUTH_PASSWORD" \
        --arg apppw  "$APP_PASSWORD" \
        '. + {auth_password:$authpw, app_password:$apppw}' <<<"$master_json")" \
    >/dev/null

PSQL_BASE=(psql -v ON_ERROR_STOP=1 -h "$RDS_HOST" -p "$RDS_PORT" -U "$PGUSER" -d "$DB_NAME")

log "Step 1: create auth user, app user, extensions, helper function"
"${PSQL_BASE[@]}" \
    -v auth_user="pgskip_authuser" \
    -v auth_password="$AUTH_PASSWORD" \
    -v app_user="$APP_USER" \
    -v app_password="$APP_PASSWORD" \
    -f "$PGSKIP_ROOT/aws/sql/00_create_authuser.sql"

log "Step 2: applying migrations"
for mig in "$PGSKIP_ROOT/db/migrations"/V*.sql; do
    name="$(basename "$mig")"
    log "  $name"
    "${PSQL_BASE[@]}" -f "$mig"
done

# Grant ownership of newly-created tables to the app user, so the app's
# CONNECT + INSERT/UPDATE/DELETE works on the migrated schema. Migrations
# run as the master user; without this the app gets permission denied.
log "Step 3: granting privileges to app user $APP_USER"
"${PSQL_BASE[@]}" <<SQL
GRANT USAGE ON SCHEMA public TO $APP_USER;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO $APP_USER;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO $APP_USER;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO $APP_USER;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT USAGE, SELECT ON SEQUENCES TO $APP_USER;
SQL

seed_design1() {
    log "Step 4: seeding Design 1 ($INVENTORY rows)"
    if [[ "$INVENTORY" -le 500000000 ]]; then
        "${PSQL_BASE[@]}" -v inventory="$INVENTORY" -f "$PGSKIP_ROOT/db/seed/seed_design1.sql"
    else
        log "Inventory >500M — large-seed path."
        echo "  For 1B+ rows, run the parallel seed from inside an EKS pod:"
        echo "    kubectl run pgskip-seed --rm -it --restart=Never --image=postgres:16 \\"
        echo "      --env=PGHOST=$RDS_HOST --env=PGPORT=$RDS_PORT \\"
        echo "      --env=PGUSER=$PGUSER --env=PGPASSWORD=<from-secret> \\"
        echo "      --env=PGDATABASE=$DB_NAME --env=INVENTORY=$INVENTORY --env=PARALLEL=8 \\"
        echo "      -- bash /tmp/seed_design1_large.sh"
        echo "  (mount db/seed into the pod; see RUNBOOK §8.2)"
        fatal "large-seed path is operator-driven; see runbook"
    fi
}

seed_design2() {
    log "Step 4: seeding Design 2 ($INVENTORY rows across $PARTITION_COUNT partitions)"
    "${PSQL_BASE[@]}" \
        -v inventory="$INVENTORY" \
        -v partitions="$PARTITION_COUNT" \
        -f "$PGSKIP_ROOT/db/seed/seed_design2.sql"
}

case "$DESIGN" in
    single)      seed_design1 ;;
    partitioned) seed_design2 ;;
    both)        seed_design1; seed_design2 ;;
esac

log "Seed complete."
log "Auth user password and app user password persisted in Secrets Manager: $SECRET_NAME"
