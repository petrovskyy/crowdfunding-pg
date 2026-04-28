# Shared helpers for the AWS scripts. Source this from each script.
# All scripts expect the user to have:
#   * aws cli v2 configured (AWS_PROFILE / AWS_REGION or terraform.tfvars region)
#   * kubectl + helm installed and on PATH
#   * docker / docker buildx
#   * jq
#   * psql (only for seed-rds.sh)
#
# Convention: every function uses absolute paths and never `cd`s into the
# repo. Caller drives.

set -euo pipefail

# Resolve the repo root from any of the AWS script paths.
PGSKIP_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TF_DIR="$PGSKIP_ROOT/aws/terraform"
CHARTS_DIR="$PGSKIP_ROOT/aws/k8s/charts"
VALUES_DIR="$PGSKIP_ROOT/aws/k8s/values"

# Cache for terraform output -json so we don't shell out N times.
_TF_OUT_CACHE=""

tf_output() {
    # tf_output <key>
    local key="$1"
    if [[ -z "$_TF_OUT_CACHE" ]]; then
        _TF_OUT_CACHE="$(terraform -chdir="$TF_DIR" output -json)"
    fi
    jq -r --arg k "$key" '.[$k].value // empty' <<<"$_TF_OUT_CACHE"
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "missing required command: $cmd" >&2
            exit 1
        fi
    done
}

aws_account_id() {
    aws sts get-caller-identity --query Account --output text
}

aws_region() {
    # Prefer terraform output, fall back to aws cli's configured region.
    local r
    r="$(tf_output region 2>/dev/null || true)"
    if [[ -n "$r" ]]; then
        echo "$r"
        return
    fi
    aws configure get region 2>/dev/null || echo "${AWS_REGION:-eu-west-2}"
}

ecr_base() {
    echo "$(aws_account_id).dkr.ecr.$(aws_region).amazonaws.com"
}

ecr_login() {
    aws ecr get-login-password --region "$(aws_region)" | \
        docker login --username AWS --password-stdin "$(ecr_base)"
}

# Fetch the master-DB-credentials secret value as JSON.
fetch_master_secret() {
    local secret_name
    secret_name="$(tf_output master_password_secret_name)"
    if [[ -z "$secret_name" ]]; then
        echo "no master_password_secret_name in terraform output" >&2
        return 1
    fi
    aws secretsmanager get-secret-value \
        --region "$(aws_region)" \
        --secret-id "$secret_name" \
        --query SecretString --output text
}

log()   { printf '\n[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
fatal() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
