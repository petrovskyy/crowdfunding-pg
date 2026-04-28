#!/usr/bin/env bash
# build-and-push.sh — build all 4 images and push to ECR.
#
# Reads ECR repo URIs from `terraform output -json`, so this MUST be run
# after `terraform apply`. Idempotent: re-running rebuilds with cache.
#
# Tag scheme: <repo>:<git_sha> + <repo>:latest. The run script pins the
# git_sha tag for reproducibility.
#
# Usage:
#   aws/scripts/build-and-push.sh                # builds all
#   aws/scripts/build-and-push.sh app pgbouncer  # only these

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"

require_cmd docker terraform jq aws

ALL_TARGETS=(app loadgen collector pgbouncer)
TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
    TARGETS=("${ALL_TARGETS[@]}")
fi

GIT_SHA="$(git -C "$PGSKIP_ROOT" rev-parse --short HEAD 2>/dev/null || echo "nogit")"
TAG="${IMAGE_TAG:-$GIT_SHA}"

log "Logging in to ECR"
ecr_login

# macOS ships bash 3.2 which doesn't support associative arrays (`declare -A`).
# Use case statements instead so this works without forcing the user to install
# a newer bash via Homebrew.
repo_out_for() {
    case "$1" in
        app)       echo "ecr_app_repository_url" ;;
        loadgen)   echo "ecr_loadgen_repository_url" ;;
        collector) echo "ecr_collector_repository_url" ;;
        pgbouncer) echo "ecr_pgbouncer_repository_url" ;;
        *)         return 1 ;;
    esac
}

context_for() {
    case "$1" in
        app)       echo "$PGSKIP_ROOT/app" ;;
        loadgen)   echo "$PGSKIP_ROOT/loadgen" ;;
        collector) echo "$PGSKIP_ROOT/observability/collector" ;;
        pgbouncer) echo "$PGSKIP_ROOT/aws/pgbouncer" ;;
        *)         return 1 ;;
    esac
}

for t in "${TARGETS[@]}"; do
    repo_out_key="$(repo_out_for "$t")" \
        || fatal "unknown target: $t (allowed: ${ALL_TARGETS[*]})"
    repo="$(tf_output "$repo_out_key")"
    [[ -n "$repo" ]] || fatal "no terraform output for $repo_out_key"
    ctx="$(context_for "$t")"

    log "Building $t -> $repo:$TAG (load to local store)"
    # Two-step: build with --load (output to local docker image store), then
    # push with the regular docker client. Buildx's combined --push exporter
    # has historically wedged behind Docker Desktop's internal proxy on this
    # laptop; the plain `docker push` code path is more reliable.
    docker buildx build \
        --platform linux/amd64 \
        --tag "$repo:$TAG" \
        --tag "$repo:latest" \
        --file "$ctx/Dockerfile" \
        --load \
        "$ctx"

    log "Pushing $t -> $repo:$TAG"
    docker push "$repo:$TAG"
    log "Pushing $t -> $repo:latest"
    docker push "$repo:latest"
done

log "All targets pushed. Tag in use: $TAG"
echo "export PGSKIP_IMAGE_TAG=$TAG"
