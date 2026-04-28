# pg-skip Phase 1 runbook (AWS / EKS / RDS)

End-to-end commands a senior engineer follows top-to-bottom. All paths are
relative to the repo root unless noted.

> **Estimated wall-clock for a brand-new account: 60-75 minutes** to first smoke
> test. ~25-30 minutes Terraform, ~10 minutes image builds + push, ~5 minutes
> seed (at 100M rows), ~5 minutes Helm install + smoke run.

> **Cost (eu-west-2, on-demand)**, idle vs sustained 30-min load run:
>
> | Component                          | Idle / day | Active 30 min  |
> | ---------------------------------- | ---------- | -------------- |
> | EKS control plane                  | $2.40      | $0.05          |
> | 3 × m6i.xlarge (managed nodes)     | $14        | $0.30          |
> | 1 × NAT GW + data                  | $1.10      | small          |
> | RDS db.r6i.2xlarge + 200 GiB gp3   | $14        | $0.30          |
> | RDS Performance Insights           | free       | free           |
> | CloudWatch logs (7d retention)     | <$1        | <$0.50         |
> | S3 (run artefacts, ~1 GiB / run)   | negligible | negligible     |
> | **Total per day idle**             | **~$33**   | —              |
> | **Total per 30-min run (added)**   | —          | **~$1**        |
>
> A K=10000 sustained run on db.r6i.16xlarge bumps active to ~$5/run because
> of the bigger instance.

> **Tip:** the scripts under `aws/scripts/` are not committed with executable
> bits. Either invoke them via `bash aws/scripts/<name>.sh ...` (used below)
> or run `chmod +x aws/scripts/*.sh` once and drop the `bash` prefix.

## 1. Prerequisites

Install on the workstation:

| Tool        | Minimum version | macOS install                                   |
| ----------- | --------------- | ----------------------------------------------- |
| aws cli v2  | 2.17+           | `brew install awscli`                           |
| terraform   | 1.6+            | `brew install terraform`                        |
| kubectl     | 1.30+           | `brew install kubectl`                          |
| helm        | 3.14+           | `brew install helm`                             |
| jq          | 1.7+            | `brew install jq`                               |
| psql        | 16              | `brew install libpq && brew link --force libpq` |
| docker      | with buildx     | Docker Desktop or `colima`                      |

IAM permissions on the user/role you'll run `terraform apply` with — it must
be allowed to create / read / modify / destroy:

* IAM (roles, policies, instance profiles, OIDC providers)
* EC2 (VPC, subnets, route tables, NAT GW, internet GW, EIPs, security groups)
* EKS (cluster, node groups, addons)
* ECR (repositories, images)
* RDS (instances, parameter groups, subnet groups, monitoring role)
* Secrets Manager (secret + rotation)
* CloudWatch (log groups, dashboards)
* S3 (bucket + objects)
* sts:AssumeRole (for IRSA validation)

If your account is brand-new, also run:

```bash
aws iam create-service-linked-role --aws-service-name eks.amazonaws.com 2>/dev/null || true
aws iam create-service-linked-role --aws-service-name rds.amazonaws.com 2>/dev/null || true
aws iam create-service-linked-role --aws-service-name spot.amazonaws.com 2>/dev/null || true
```

## 2. AWS account preparation

```bash
export AWS_PROFILE=...           # or rely on default
export AWS_REGION=eu-west-2
aws sts get-caller-identity      # sanity: are you the account you think?
```

Optional but recommended: set up a budget alarm so a forgotten cluster
doesn't bill silently.

```bash
aws budgets create-budget \
  --account-id "$(aws sts get-caller-identity --query Account --output text)" \
  --budget '{"BudgetName":"pgskip-monthly","BudgetType":"COST","TimeUnit":"MONTHLY","BudgetLimit":{"Amount":"200","Unit":"USD"}}'
```

## 3. terraform init && terraform apply (~25-30 min)

```bash
cd aws/terraform
cp terraform.tfvars.example terraform.tfvars
# Edit terraform.tfvars; the only field you should usually need to set is
# extra_db_ingress_cidrs = ["<your-laptop-public-ip>/32"]   for the seed step.
terraform init
terraform plan -out plan.bin
terraform apply plan.bin
```

Expected outputs (printed at the end of apply):

```
eks_cluster_name             = "pgskip"
eks_cluster_endpoint         = "https://...eks.amazonaws.com"
kubeconfig_command           = "aws eks update-kubeconfig --region eu-west-2 --name pgskip"
ecr_app_repository_url       = "<account>.dkr.ecr.eu-west-2.amazonaws.com/pgskip-app"
ecr_loadgen_repository_url   = "..."
ecr_collector_repository_url = "..."
ecr_pgbouncer_repository_url = "..."
rds_endpoint                 = "pgskip-rds....eu-west-2.rds.amazonaws.com:5432"
rds_address                  = "pgskip-rds....eu-west-2.rds.amazonaws.com"
master_password_secret_name  = "pgskip/db/master"
results_bucket               = "pgskip-runs-<acct>-eu-west-2"
irsa_app_role_arn            = "arn:aws:iam::<acct>:role/pgskip-app"
irsa_collector_role_arn      = "arn:aws:iam::<acct>:role/pgskip-collector"
```

If apply fails:

* **OIDC provider thumbprint mismatch**: known transient — re-run `terraform apply`.
* **RDS parameter group "shared_preload_libraries" rejected**: RDS only
  whitelists a fixed set of extensions. `pg_wait_sampling` is NOT supported on
  RDS or Aurora — Performance Insights replaces it (see §7.4 of the spec).
  If you see this error after editing the param group, check that you only
  added libraries from RDS's allowed set: `auto_explain, orafce, pgaudit,
  pglogical, pg_bigm, pg_cron, pg_hint_plan, pg_prewarm, pg_similarity,
  pg_stat_statements, pg_tle, pg_transport, plprofiler, plrust`.
* **EKS subnet too small**: lower `eks_node_count` or widen `vpc_cidr`.

## 4. Bootstrap kubectl + apply gp3 default StorageClass

```bash
aws eks update-kubeconfig --region eu-west-2 --name pgskip
kubectl get nodes                        # 3 nodes Ready
kubectl apply -f aws/k8s/storageclass-gp3.yaml
kubectl get sc                           # gp3 is default
```

## 5. Build & push images to ECR (~10 min first time)

```bash
bash aws/scripts/build-and-push.sh
# Capture the image tag printed on the last line, e.g.:
#   export PGSKIP_IMAGE_TAG=8a93b7f
```

If you only changed one component, push that one only:

```bash
bash aws/scripts/build-and-push.sh app
```

## 6. Create the pgbouncer auth user + seed the DB

This is the manual SCRAM-auth-user step the spec talks about. The
`seed-rds.sh` script bundles it.

```bash
# Make sure your laptop's public IP is in extra_db_ingress_cidrs in
# terraform.tfvars (re-apply if you just added it).
bash aws/scripts/seed-rds.sh \
    --design single \
    --inventory 100000000

# For the partitioned design — same DB, additional tables:
bash aws/scripts/seed-rds.sh \
    --design partitioned \
    --inventory 100000000 \
    --partition-count 128

# To seed both designs in one go:
bash aws/scripts/seed-rds.sh \
    --design both \
    --inventory 100000000
```

The script:

1. Creates `pgskip_authuser` (low-priv) and `pgskip` (app) users.
2. Generates passwords for both, stores them in Secrets Manager
   (`pgskip/db/master` gets `app_password` and `auth_password` keys).
3. Creates the `pgbouncer_get_auth(text)` SECURITY DEFINER function.
4. Installs `pg_stat_statements` and `pgstattuple` (pg_wait_sampling is not
   available on RDS — see §7.4 of the spec; we use Performance Insights).
5. Applies V1/V2/V3 migrations.
6. Grants USAGE / DML / SEQUENCES to the app user.
7. Runs the actual seed for the chosen design(s).

If your laptop can't reach RDS (timeout), check
`extra_db_ingress_cidrs` in terraform.tfvars.

### 6.1 Big seeds (10B+ rows)

For 1B+ rows, run the seed inside an EKS pod that has the bigger pipe and
no laptop wifi between you and RDS:

```bash
kubectl run pgskip-seed --rm -it --restart=Never \
    --namespace pgskip \
    --image=postgres:16 \
    --env=PGHOST="$(terraform -chdir=aws/terraform output -raw rds_address)" \
    --env=PGPORT=5432 \
    --env=PGUSER="pgskip_admin" \
    --env=PGDATABASE=pgskip \
    --env=PGPASSWORD="$(aws secretsmanager get-secret-value --secret-id pgskip/db/master --query SecretString --output text | jq -r .password)" \
    --env=INVENTORY=20000000000 \
    --env=PARALLEL=8 \
    --command -- bash -c 'apt-get -qq update && apt-get -qq install -y bash &&
      mount -t tmpfs none /tmp; cd /tmp;
      cat > seed.sh <<EOF
$(cat db/seed/seed_design1_large.sh)
EOF
      bash seed.sh'
```

(Realistically you'll mount the `db/seed` directory as a ConfigMap; this
command is approximate. Tune for your actual seed size.)

## 7. First smoke test on AWS (~5 min)

```bash
bash aws/scripts/run-test-aws.sh \
    --design single \
    --inventory 100000000 \
    --rps 100 \
    --avg-k 10 \
    --duration 60s \
    --warmup 10s
```

Expected timeline:

* T+0s: helm upgrades pgbouncer + app, waits for rollout.
* T+~30s: app /readyz green.
* T+30s: collector + loadgen Jobs submitted. Loadgen waits for app via init container.
* T+90s: 60s of load complete. Loadgen Job condition=Complete.
* T+~120s: collector Job uploads CSVs to S3, Job complete.
* T+~130s: psql reconciliation runs, summary printed.

Confirm:

```bash
ls runs/aws/single_K10_rps100_*/
# observability/{table_stats,wal,connections,...}.csv
# gatling/<sim-id>/{index.html,...}
# run-params.json
# reconciliation.txt   # contains "PASS"
# summary.txt
```

## 8. Real test runs

```bash
# Design 1, K=10, 30 minutes, full study target
bash aws/scripts/run-test-aws.sh \
    --design single \
    --inventory 100000000 \
    --rps 750 \
    --avg-k 10 \
    --duration 30m \
    --warmup 1m \
    --extra-values aws/k8s/values/values-prod-load.yaml

# Design 2, K=10000, large inventory (must be re-seeded first)
bash aws/scripts/seed-rds.sh \
    --design partitioned \
    --inventory 20000000000 \
    --partition-count 256
bash aws/scripts/run-test-aws.sh \
    --design partitioned \
    --inventory 20000000000 \
    --partition-count 256 \
    --rps 750 \
    --avg-k 10000 \
    --duration 30m \
    --extra-values aws/k8s/values/values-prod-load.yaml
```

After each run:

```bash
# Browse the dashboard
open "$(terraform -chdir=aws/terraform output -raw next_steps | grep -o 'https://.*pg-skip')" || true

# Pull a single CSV for ad-hoc analysis
aws s3 cp s3://"$(terraform -chdir=aws/terraform output -raw results_bucket)"/runs/<RUN_ID>/observability/locks.csv -

# View Performance Insights for the spike
aws rds describe-db-instances --query 'DBInstances[0].PerformanceInsightsKMSKeyId' --output text
# Then in the console: RDS -> Databases -> pgskip-rds -> Monitoring -> Performance Insights
```

## 9. Sweep matrix

```bash
# Default sweep: 4 instance classes × 4 K values × 2 designs = 32 combos
# Plan: ~24 hours wall clock. Resumable — kill and re-run sweep.sh with the
# same --sweep-id to resume.
bash aws/scripts/sweep.sh \
    --sweep-id 2026-04-27-mainstudy \
    --classes db.r6i.2xlarge,db.r6i.4xlarge,db.r6i.8xlarge \
    --k-values 10,100,1000,10000 \
    --designs single,partitioned \
    --rps 750 \
    --duration 30m

# A single combo can be repeated standalone via run-test-aws.sh.
```

The sweep writes `runs/aws/sweep-<id>/index.csv` that you can `column -ts,`
at any time to see status. Failed combos are marked `failed`; rerunning the
sweep retries them.

## 10. Tear-down between runs (cost-saving moves)

```bash
# Cheapest: leave EKS + VPC up but scale node group to 0.
aws eks update-nodegroup-config \
    --cluster-name pgskip \
    --nodegroup-name pgskip-ng \
    --scaling-config minSize=0,maxSize=5,desiredSize=0
# Resume:
aws eks update-nodegroup-config \
    --cluster-name pgskip --nodegroup-name pgskip-ng \
    --scaling-config minSize=1,maxSize=5,desiredSize=3

# Delete the RDS instance (the parameter group + subnet group survive):
terraform -chdir=aws/terraform destroy -target=module.rds

# Aurora alone:
terraform -chdir=aws/terraform destroy -target=module.aurora
```

The NAT GW costs ~$32/month even idle; if the study is paused for >2 days,
do a full destroy and re-apply on resume.

## 11. Full destroy

```bash
# 1. Drop helm releases first so PVCs and LBs detach cleanly.
helm uninstall -n pgskip pgskip-app pgskip-pgbouncer || true
kubectl delete -n pgskip jobs --all || true

# 2. Terraform destroys everything else.
terraform -chdir=aws/terraform destroy
# Type 'yes' once. Aurora destroy can take ~15 min; RDS ~5 min; EKS ~10 min.
```

If destroy gets stuck on an ENI attached to a load balancer, see
Troubleshooting §13.3.

## 12. Aurora opt-in

```bash
terraform -chdir=aws/terraform apply -var enable_aurora=true
# To direct the run script at Aurora instead of RDS, set:
#   export PGSKIP_DB_HOST=$(terraform -chdir=aws/terraform output -raw aurora_writer_endpoint)
# and pass --reseed (Aurora and RDS don't share storage).
# Note: the Helm chart's RDS_HOST is wired from terraform output rds_address;
# to swap, run with --extra-values pointing at a values file that overrides
# global.rdsHost — or temporarily pass --set global.rdsHost on the CLI.
```

## 13. Troubleshooting

### 13.1 Image pull errors `ErrImagePull`

```
Failed to pull image ".../pgskip-app:8a93b7f": authentication required
```

The node group's instance profile needs the AmazonEC2ContainerRegistryReadOnly
managed policy. The `terraform-aws-modules/eks` module attaches this by
default — verify via:

```bash
aws iam list-attached-role-policies --role-name <node-role-name>
```

If missing, attach manually:

```bash
aws iam attach-role-policy \
  --role-name <node-role-name> \
  --policy-arn arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly
```

### 13.2 pgbouncer auth failure (`SCRAM authentication failed`)

Symptoms: app pod logs `password authentication failed for user "pgskip"`
on every connection. Causes, in order of likelihood:

1. The auth user wasn't created or the password in the Helm values is
   stale. Re-run `seed-rds.sh` to rotate. The script always updates
   Secrets Manager with the current `auth_password`.

2. `pgbouncer_get_auth` function is missing or its grant was lost. Connect
   as the master user and reapply `aws/sql/00_create_authuser.sql`.

3. Wrong endpoint — pgbouncer talking to the wrong RDS instance.
   `kubectl describe configmap -n pgskip pgskip-pgbouncer-config` and
   confirm `[databases] pgskip = host=...` matches `terraform output rds_address`.

### 13.3 `terraform destroy` stuck on `aws_internet_gateway` or ENI

A leftover ELB or ENI is holding the subnet hostage. Find it:

```bash
aws ec2 describe-network-interfaces \
    --filters "Name=vpc-id,Values=$(terraform -chdir=aws/terraform output -raw vpc_id)" \
    --query 'NetworkInterfaces[].{Id:NetworkInterfaceId,Status:Status,Description:Description}'
```

Common culprits: an AWS LBC-managed ALB (delete via `kubectl delete ingress`),
an unattached EKS-managed ENI (manual delete is safe).

### 13.4 `unauthorized: insufficient permissions` on EKS API

```bash
aws eks update-kubeconfig --region eu-west-2 --name pgskip
kubectl auth can-i list pods -A
```

If this returns `no`, the IAM identity used by Terraform was given cluster
admin via `enable_cluster_creator_admin_permissions = true` — re-source
the same AWS_PROFILE you used for `terraform apply`. If you're calling from
a different identity, run `terraform plan` and look at the
`aws_eks_access_entry` block; you may need to add an access entry for the
new identity.

### 13.5 Wait-event attribution on RDS (Performance Insights, not pg_wait_sampling)

`pg_wait_sampling` is not available on RDS Postgres or Aurora Postgres — RDS
restricts `shared_preload_libraries` to a fixed whitelist that doesn't include
it. We use **Performance Insights** for the equivalent attribution; PI is
already enabled by Terraform (`db_performance_insights_enabled = true`) with
the free 7-day retention.

To pull a wait-event-by-query attribution table from PI (the AWS-equivalent
of the Phase 0 `pg_wait_sampling_profile` query):

```bash
DB_RESOURCE_ID=$(aws rds describe-db-instances \
  --db-instance-identifier pgskip-rds \
  --query 'DBInstances[0].DbiResourceId' --output text)

aws pi get-resource-metrics \
  --service-type RDS \
  --identifier "$DB_RESOURCE_ID" \
  --metric-queries '[{"Metric":"db.load.avg","GroupBy":{"Group":"db.wait_event"}}]' \
  --start-time "$(date -u -v-10M +%Y-%m-%dT%H:%M:%SZ)" \
  --end-time   "$(date -u            +%Y-%m-%dT%H:%M:%SZ)" \
  --period-in-seconds 60
```

The PI console (RDS → Performance Insights → pgskip-rds) has the same
breakdown rendered as a stacked time-series — useful for eyeballing during
a run; CLI is for sweep-harness automation.

If the V0 (initial) parameter group rejects a different extension you
edited in: confirm the name is in RDS's allowed set. Listed in §3 above.

### 13.6 Loadgen reports `Connection refused` to app

The app's readiness probe takes ~30 s after rollout (Spring Boot startup +
Hikari pool init + first SELECT 1). The loadgen Job has an init container
that polls /readyz for 90 attempts × 2 s; if that times out, the app is
actually broken. `kubectl logs -n pgskip -l app.kubernetes.io/name=pgskip-app`
to see why.

The most common cause is the password resolution from Secrets Manager —
look for `Failed to read secret`. The IRSA role must allow
`secretsmanager:GetSecretValue` on the secret ARN; re-check via
`aws iam get-role-policy --role-name pgskip-app --policy-name pgskip-app-inline`.
