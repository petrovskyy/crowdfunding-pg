# ---------------------------------------------------------------------------
# outputs.tf — only non-secret values surface here. Passwords stay in
# Secrets Manager and are never printed (Terraform marks the secret value
# `sensitive = true`).
# ---------------------------------------------------------------------------

output "region" {
  value = var.region
}

# ---- EKS ------------------------------------------------------------------

output "eks_cluster_name" {
  value = module.eks.cluster_name
}

output "eks_cluster_endpoint" {
  value = module.eks.cluster_endpoint
}

output "kubeconfig_command" {
  description = "One-liner to populate ~/.kube/config for kubectl."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

# ---- ECR ------------------------------------------------------------------

output "ecr_app_repository_url" {
  value = module.ecr.app_repository_url
}

output "ecr_loadgen_repository_url" {
  value = module.ecr.loadgen_repository_url
}

output "ecr_collector_repository_url" {
  value = module.ecr.collector_repository_url
}

output "ecr_pgbouncer_repository_url" {
  value = module.ecr.pgbouncer_repository_url
}

# ---- RDS ------------------------------------------------------------------

output "rds_endpoint" {
  value = module.rds.endpoint
}

output "rds_address" {
  value = module.rds.address
}

output "rds_port" {
  value = module.rds.port
}

output "rds_db_name" {
  value = module.rds.db_name
}

output "rds_master_username" {
  value = var.db_master_username
}

# ---- Aurora ---------------------------------------------------------------

output "aurora_writer_endpoint" {
  value       = var.enable_aurora ? module.aurora[0].writer_endpoint : ""
  description = "Aurora cluster writer endpoint (empty when enable_aurora=false)."
}

output "aurora_reader_endpoint" {
  value       = var.enable_aurora ? module.aurora[0].reader_endpoint : ""
  description = "Aurora cluster reader endpoint."
}

# ---- Secrets --------------------------------------------------------------

output "master_password_secret_arn" {
  value = module.secrets.master_password_secret_arn
}

output "master_password_secret_name" {
  value = module.secrets.master_password_secret_name
}

# ---- S3 / CloudWatch ------------------------------------------------------

output "results_bucket" {
  value = module.s3.bucket_name
}

output "cloudwatch_log_group_app" {
  value = module.cloudwatch.app_log_group_name
}

# ---- IRSA -----------------------------------------------------------------

output "irsa_app_role_arn" {
  value = module.iam.app_role_arn
}

output "irsa_collector_role_arn" {
  value = module.iam.collector_role_arn
}

# ---- Helpful one-liners ---------------------------------------------------

output "next_steps" {
  description = "Copy-paste this block into the runbook §3 to verify the apply."
  value = <<-EOT
    # Configure kubectl
    aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}

    # ECR login (used by aws/scripts/build-and-push.sh)
    aws ecr get-login-password --region ${var.region} | \
        docker login --username AWS --password-stdin \
        ${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com

    # RDS endpoint
    ${module.rds.endpoint}

    # Master password — fetch from Secrets Manager (never echo to a script):
    aws secretsmanager get-secret-value --region ${var.region} \
        --secret-id ${module.secrets.master_password_secret_name} \
        --query SecretString --output text | jq -r .password
  EOT
}
