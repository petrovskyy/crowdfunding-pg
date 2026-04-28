# aws/terraform

Phase 1 infrastructure for the pg-skip study. Read `aws/RUNBOOK.md` first
for the end-to-end runbook; this file is the module-level reference.

## Layout

```
main.tf                  # module wiring
variables.tf             # all knobs (defaults documented inline)
outputs.tf               # endpoints, ECR URIs, kubeconfig command
versions.tf              # provider pins
terraform.tfvars.example # copy to terraform.tfvars and tune
modules/
  vpc/                   # 2 AZ, 1 NAT, S3 + ECR VPC endpoints
  ecr/                   # 4 repos (app, loadgen, collector, pgbouncer)
  eks/                   # cluster + managed node group + IRSA + addons
  rds/                   # Postgres 16, parameter group with tuning (PI for wait-event attribution; pg_wait_sampling unavailable on RDS)
  aurora/                # Aurora Postgres-compatible (count = enable_aurora)
  secrets/               # generated DB master password in Secrets Manager
  iam/                   # IRSA roles for app and collector
  s3/                    # bucket for run results
  cloudwatch/            # log groups + starter dashboard
```

## First apply

```bash
cd aws/terraform
cp terraform.tfvars.example terraform.tfvars   # tune values
terraform init
terraform plan -out plan.bin
terraform apply plan.bin
```

Expect ~25-30 minutes. EKS is the slow piece (~15 min), RDS another ~10 min.

After apply, `terraform output` prints:

* `kubeconfig_command` — single line to populate `~/.kube/config`.
* `rds_endpoint`, `rds_port`, `rds_db_name`.
* `master_password_secret_name` — fetch with `aws secretsmanager get-secret-value`.
* `ecr_*_repository_url` — used by `aws/scripts/build-and-push.sh`.
* `next_steps` — copy/paste block of follow-up commands.

## Sweep flow

The sweep script (`aws/scripts/sweep.sh`) drives matrix runs by re-applying
Terraform with different `db_instance_class` values, then invoking
`run-test-aws.sh` for each combination. Terraform handles the instance
modification and waits for it to complete.

## Aurora opt-in

Set `enable_aurora = true` in `terraform.tfvars`. This adds an Aurora cluster
and a writer instance (and `aurora_replica_count` readers if you want them).
Aurora and RDS coexist; the run script's `--target rds|aurora` flag selects
which the app talks to.

## Tear-down

```bash
terraform destroy
```

Module destroy order is automatic. The S3 bucket has `force_destroy = true`
so any run results are wiped — copy them off first if you want to keep them.
The Secrets Manager secret has 0-day recovery, so it disappears immediately
on destroy.

## Backend

Default is local backend. If you want shared state, configure an S3 backend
with KMS in a `backend.tf` you keep separately from the repo. See the AWS
docs for the s3 backend block — the password is in state, so encryption is
not optional.
