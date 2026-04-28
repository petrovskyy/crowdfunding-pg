#!/usr/bin/env bash
# ec2-build-push.sh — escape hatch for slow home-internet image pushes.
#
# Spins up a temporary EC2 instance in the existing pgskip VPC, copies the
# source up via S3, builds and pushes the four images to ECR over AWS internal
# network, then terminates the instance and cleans up. Total wall time ~8-10
# min; cost ~$0.01 per run on a t3.medium.
#
# Usage:
#   bash aws/scripts/ec2-build-push.sh                    # all 4 images
#   bash aws/scripts/ec2-build-push.sh loadgen pgbouncer  # subset
#
# Requires the same AWS creds as terraform (admin or equivalent), and
# `terraform output` must work (run from anywhere; we cd into terraform dir).
#
# Status visibility:
#   * Per-step messages here on stdout
#   * The remote build log lands at s3://<runs_bucket>/build-source/<run-id>/build.log
#   * `aws ssm start-session --target <instance-id>` if you want to live-tail
#
set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
INSTANCE_TYPE="${EC2_INSTANCE_TYPE:-t3.medium}"
TIMEOUT_MIN="${EC2_BUILD_TIMEOUT_MIN:-30}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SCRIPT_DIR/_lib.sh"
require_cmd aws jq tar

ALL_TARGETS=(app loadgen collector pgbouncer)
TARGETS=("$@")
if [[ ${#TARGETS[@]} -eq 0 ]]; then
    TARGETS=("${ALL_TARGETS[@]}")
fi

# ---- Resolve infra outputs ---------------------------------------------------
log "Resolving Terraform outputs"
RUNS_BUCKET="$(tf_output results_bucket)"
ECR_APP="$(tf_output ecr_app_repository_url)"
[[ -n "$RUNS_BUCKET" && -n "$ECR_APP" ]] || fatal "missing terraform outputs (run from a state with terraform applied)"

# ECR registry (the part before /pgskip-app)
ECR_REGISTRY="${ECR_APP%/pgskip-app}"

# VPC + a public subnet for internet egress (this is a build instance; it talks
# to ECR via the existing VPC endpoints; using public subnet means we don't
# also need a NAT).
VPC_ID="$(aws ec2 describe-vpcs --region "$REGION" --filters "Name=tag:Name,Values=pgskip" --query 'Vpcs[0].VpcId' --output text)"
[[ -n "$VPC_ID" && "$VPC_ID" != "None" ]] || fatal "could not find pgskip VPC in $REGION"

SUBNET_ID="$(aws ec2 describe-subnets --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=*public*" \
    --query 'Subnets[0].SubnetId' --output text)"
[[ -n "$SUBNET_ID" && "$SUBNET_ID" != "None" ]] || fatal "could not find a public subnet in VPC $VPC_ID"

log "VPC=$VPC_ID  subnet=$SUBNET_ID  ecr=$ECR_REGISTRY  bucket=$RUNS_BUCKET"

# Latest Amazon Linux 2023 x86_64 AMI
AMI_ID="$(aws ssm get-parameter --region "$REGION" \
    --name /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
    --query 'Parameter.Value' --output text)"
log "AMI: $AMI_ID"

# ---- Tar + upload source -----------------------------------------------------
RUN_ID="ec2build-$(date -u +%Y%m%dT%H%M%SZ)"
TAR_FILE="/tmp/${RUN_ID}.tar.gz"
S3_SOURCE_KEY="build-source/${RUN_ID}/source.tar.gz"
S3_STATUS_PREFIX="build-source/${RUN_ID}"

log "Creating source tarball at $TAR_FILE"
# cd explicitly into PGSKIP_ROOT before tar — BSD tar on macOS has been
# observed to silently produce an empty archive when --excludes are
# combined with -C in some versions.
(
    cd "$PGSKIP_ROOT"
    tar -czf "$TAR_FILE" \
        --exclude='./.git' \
        --exclude='./aws/terraform/.terraform' \
        --exclude='./aws/terraform/terraform.tfstate*' \
        --exclude='./aws/terraform/plan.bin' \
        --exclude='./runs' \
        --exclude='./app/build' \
        --exclude='./app/.gradle' \
        --exclude='./loadgen/build' \
        --exclude='./loadgen/.gradle' \
        --exclude='*.pyc' \
        --exclude='__pycache__' \
        .
)

SIZE_BYTES=$(stat -f %z "$TAR_FILE" 2>/dev/null || stat -c %s "$TAR_FILE")
SIZE_KB=$(( SIZE_BYTES / 1024 ))
# We exclude build/ and .gradle/ caches, so the source-only tarball is ~150 KiB.
# Anything below 50 KiB means tar produced (almost) nothing.
if (( SIZE_BYTES < 50 * 1024 )); then
    fatal "tarball is only ${SIZE_BYTES} bytes — tar produced (almost) nothing. Inspect manually:
    cd $PGSKIP_ROOT && tar -czvf /tmp/test.tgz . 2>&1 | head"
fi

# Quick sanity: ensure key paths are present in the archive.
log "Tarball size: ${SIZE_KB} KiB — verifying contents"
for must_have in app/Dockerfile loadgen/Dockerfile observability/collector/Dockerfile aws/pgbouncer/Dockerfile; do
    if ! tar -tzf "$TAR_FILE" "./$must_have" >/dev/null 2>&1 \
       && ! tar -tzf "$TAR_FILE" "$must_have" >/dev/null 2>&1; then
        fatal "tarball missing $must_have — refusing to upload an incomplete archive"
    fi
done

log "Uploading to s3://$RUNS_BUCKET/$S3_SOURCE_KEY"
aws s3 cp "$TAR_FILE" "s3://$RUNS_BUCKET/$S3_SOURCE_KEY" --region "$REGION"
rm -f "$TAR_FILE"

# ---- IAM role + instance profile (ephemeral) --------------------------------
ROLE_NAME="pgskip-build-${RUN_ID}"
log "Creating ephemeral IAM role $ROLE_NAME"

aws iam create-role --role-name "$ROLE_NAME" \
    --assume-role-policy-document '{
        "Version":"2012-10-17",
        "Statement":[{
            "Effect":"Allow",
            "Principal":{"Service":"ec2.amazonaws.com"},
            "Action":"sts:AssumeRole"
        }]
    }' >/dev/null

aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess >/dev/null
aws iam attach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null

# Inline S3 policy for the runs bucket — read source, write status + log.
aws iam put-role-policy --role-name "$ROLE_NAME" \
    --policy-name s3-runs-bucket \
    --policy-document "{
        \"Version\":\"2012-10-17\",
        \"Statement\":[{
            \"Effect\":\"Allow\",
            \"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:ListBucket\"],
            \"Resource\":[
                \"arn:aws:s3:::$RUNS_BUCKET\",
                \"arn:aws:s3:::$RUNS_BUCKET/*\"
            ]
        }]
    }" >/dev/null

aws iam create-instance-profile --instance-profile-name "$ROLE_NAME" >/dev/null
aws iam add-role-to-instance-profile --instance-profile-name "$ROLE_NAME" --role-name "$ROLE_NAME"

# ---- Build security group (permissive egress) -------------------------------
# The VPC's default security group has zero egress (terraform-aws-modules locks
# it down), so EC2 instances launched without an explicit SG can't reach AWS
# endpoints. Create a temp SG that allows all egress; instance gets nothing
# inbound (we don't need to SSH in — we use SSM via AWS internal endpoints).
log "Creating ephemeral build security group"
SG_ID="$(aws ec2 create-security-group --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --group-name "pgskip-build-${RUN_ID}" \
    --description "ephemeral SG for pgskip image builds" \
    --query 'GroupId' --output text)"
# Newly-created SGs get a default IPv4 0.0.0.0/0 ALL egress rule automatically
# (unlike the VPC's default SG, which terraform-aws-modules locks down). No
# need to authorize anything; we only need outbound access for the build.
log "Build SG: $SG_ID"

log "Sleeping 60s for IAM eventual consistency (instance profile cred propagation can be slow)"
sleep 60

# ---- Cleanup hook ------------------------------------------------------------
INSTANCE_ID=""
cleanup() {
    set +e
    log "Cleanup starting"
    if [[ -n "$INSTANCE_ID" ]]; then
        aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" --region "$REGION" >/dev/null 2>&1 || true
        # Wait for the instance to release the ENI before deleting the SG
        aws ec2 wait instance-terminated --instance-ids "$INSTANCE_ID" --region "$REGION" 2>/dev/null
    fi
    aws ec2 delete-security-group --group-id "$SG_ID" --region "$REGION" 2>/dev/null
    aws iam remove-role-from-instance-profile \
        --instance-profile-name "$ROLE_NAME" --role-name "$ROLE_NAME" 2>/dev/null
    aws iam delete-instance-profile --instance-profile-name "$ROLE_NAME" 2>/dev/null
    aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name s3-runs-bucket 2>/dev/null
    aws iam detach-role-policy --role-name "$ROLE_NAME" \
        --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess 2>/dev/null
    aws iam detach-role-policy --role-name "$ROLE_NAME" \
        --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore 2>/dev/null
    aws iam delete-role --role-name "$ROLE_NAME" 2>/dev/null
    aws s3 rm "s3://$RUNS_BUCKET/$S3_SOURCE_KEY" --region "$REGION" >/dev/null 2>&1 || true
    log "Cleanup done"
}
trap cleanup EXIT

# ---- User-data ---------------------------------------------------------------
TARGETS_STR="${TARGETS[*]}"

# Build the user-data script in a tempfile via quoted heredoc, then sed-
# substitute the @@VARS@@ for the real values. (Why tempfile: bash 3.2 on
# macOS mis-parses `;;` inside `$(cat <<EOF ... EOF)` command substitution;
# writing to a real file first sidesteps the parser bug.)
USER_DATA_TMP="$(mktemp)"
trap 'rm -f "$USER_DATA_TMP"' RETURN 2>/dev/null || true
cat > "$USER_DATA_TMP" <<'EOF'
#!/bin/bash
set -e
exec > /var/log/build.log 2>&1
set -x   # echo every command to the log so silent hangs are localisable

REGION="@@REGION@@"
ECR_REGISTRY="@@ECR_REGISTRY@@"
RUNS_BUCKET="@@RUNS_BUCKET@@"
S3_SOURCE_KEY="@@S3_SOURCE_KEY@@"
S3_STATUS_PREFIX="@@S3_STATUS_PREFIX@@"
TARGETS="@@TARGETS@@"

# IAM instance-profile credentials reach IMDS via several layers of eventual
# consistency. On a cold-boot instance the role association can take 60-90s
# to start returning credentials, even if the host script slept before launch.
# Block until `aws sts` actually succeeds.
echo "$(date -u +%FT%TZ) waiting for instance-role credentials"
for i in $(seq 1 90); do
    if aws sts get-caller-identity --region "${REGION}" >/dev/null 2>&1; then
        echo "$(date -u +%FT%TZ) IAM credentials available after ${i} attempts"
        break
    fi
    sleep 5
    if [[ $i -eq 90 ]]; then
        echo "$(date -u +%FT%TZ) FATAL: IAM credentials still unavailable after 7.5 min"
        exit 1
    fi
done

# Heartbeat: drop a marker the moment cloud-init has working credentials.
echo "started $(date -u +%FT%TZ)" \
    | aws s3 cp - "s3://${RUNS_BUCKET}/${S3_STATUS_PREFIX}/heartbeat-started" \
        --region "${REGION}" >/dev/null 2>&1 || true

upload_log() {
    aws s3 cp /var/log/build.log "s3://${RUNS_BUCKET}/${S3_STATUS_PREFIX}/build.log" \
        --region "${REGION}" >/dev/null 2>&1 || true
}

put_status() {
    local code="$1"
    upload_log
    echo "$(date -u +%FT%TZ) ${code}" \
        | aws s3 cp - "s3://${RUNS_BUCKET}/${S3_STATUS_PREFIX}/status-${code}" \
            --region "${REGION}" >/dev/null 2>&1 || true
}

trap 'put_status FAIL' ERR

dnf install -y docker
systemctl start docker
docker --version

mkdir -p /work
cd /work
aws s3 cp "s3://${RUNS_BUCKET}/${S3_SOURCE_KEY}" /work/source.tar.gz --region "${REGION}"
tar -xzf /work/source.tar.gz
rm /work/source.tar.gz

aws ecr get-login-password --region "${REGION}" \
    | docker login --username AWS --password-stdin "${ECR_REGISTRY}"

ctx_for() {
    case "$1" in
        app)       echo "/work/app" ;;
        loadgen)   echo "/work/loadgen" ;;
        collector) echo "/work/observability/collector" ;;
        pgbouncer) echo "/work/aws/pgbouncer" ;;
        *) return 1 ;;
    esac
}

for t in ${TARGETS}; do
    ctx="$(ctx_for "$t")" || { echo "unknown target $t"; exit 1; }
    REPO="${ECR_REGISTRY}/pgskip-${t}"
    echo "==> building $t ($REPO)"
    docker build --platform linux/amd64 \
        -t "${REPO}:nogit" -t "${REPO}:latest" \
        -f "${ctx}/Dockerfile" "${ctx}"
    echo "==> pushing $t"
    docker push "${REPO}:nogit"
    docker push "${REPO}:latest"
    upload_log
done

put_status OK
echo "ALL DONE"
EOF

# Substitute the placeholders. Use a delimiter unlikely to appear in any value.
sed -i.bak \
    -e "s|@@REGION@@|${REGION}|g" \
    -e "s|@@ECR_REGISTRY@@|${ECR_REGISTRY}|g" \
    -e "s|@@RUNS_BUCKET@@|${RUNS_BUCKET}|g" \
    -e "s|@@S3_SOURCE_KEY@@|${S3_SOURCE_KEY}|g" \
    -e "s|@@S3_STATUS_PREFIX@@|${S3_STATUS_PREFIX}|g" \
    -e "s|@@TARGETS@@|${TARGETS_STR}|g" \
    "$USER_DATA_TMP"
USER_DATA="$(cat "$USER_DATA_TMP")"
rm -f "$USER_DATA_TMP" "${USER_DATA_TMP}.bak"

# ---- Launch instance ---------------------------------------------------------
log "Launching $INSTANCE_TYPE in $SUBNET_ID"
INSTANCE_ID="$(aws ec2 run-instances --region "$REGION" \
    --image-id "$AMI_ID" \
    --instance-type "$INSTANCE_TYPE" \
    --subnet-id "$SUBNET_ID" \
    --associate-public-ip-address \
    --iam-instance-profile "Name=$ROLE_NAME" \
    --security-group-ids "$SG_ID" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=30,VolumeType=gp3}' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$ROLE_NAME},{Key=phase,Value=building}]" \
    --user-data "$USER_DATA" \
    --query 'Instances[0].InstanceId' --output text)"
log "Instance: $INSTANCE_ID"
log "Live tail: aws ssm start-session --target $INSTANCE_ID  # then: sudo tail -f /var/log/build.log"

# ---- Poll for status marker --------------------------------------------------
log "Polling s3://$RUNS_BUCKET/$S3_STATUS_PREFIX/ for status marker (timeout ${TIMEOUT_MIN}m)"
DEADLINE=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
STATUS=""
while (( $(date +%s) < DEADLINE )); do
    if aws s3 ls "s3://$RUNS_BUCKET/$S3_STATUS_PREFIX/status-OK" --region "$REGION" >/dev/null 2>&1; then
        STATUS="OK"; break
    fi
    if aws s3 ls "s3://$RUNS_BUCKET/$S3_STATUS_PREFIX/status-FAIL" --region "$REGION" >/dev/null 2>&1; then
        STATUS="FAIL"; break
    fi
    printf "."
    sleep 15
done
echo

# ---- Pull build log + report -------------------------------------------------
LOCAL_LOG="$PGSKIP_ROOT/runs/aws-builds/${RUN_ID}-build.log"
mkdir -p "$(dirname "$LOCAL_LOG")"
aws s3 cp "s3://$RUNS_BUCKET/$S3_STATUS_PREFIX/build.log" "$LOCAL_LOG" --region "$REGION" 2>/dev/null \
    && log "Build log copied to $LOCAL_LOG (last 30 lines):" \
    && tail -30 "$LOCAL_LOG"

if [[ "$STATUS" == "OK" ]]; then
    log "All targets pushed: ${TARGETS[*]}"
    exit 0
fi
if [[ "$STATUS" == "FAIL" ]]; then
    fatal "remote build FAILED — see $LOCAL_LOG"
fi
fatal "remote build did not finish in ${TIMEOUT_MIN}m — instance $INSTANCE_ID will be terminated by cleanup; check $LOCAL_LOG"
