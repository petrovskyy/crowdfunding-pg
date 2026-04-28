# ---------------------------------------------------------------------------
# main.tf — module wiring for the pg-skip Phase 1 stack.
#
# Order of dependencies:
#   vpc -> eks
#   vpc -> rds (security group references EKS node SG)
#   vpc -> aurora (count = enable_aurora ? 1 : 0)
#   secrets (independent; surfaces ARNs to k8s Secret manifests)
#   iam (depends on eks for OIDC issuer; emits IRSA role ARNs)
#   ecr / s3 / cloudwatch are independent
#
# Backend: local for now. Switch to s3+dynamodb if you want shared state.
# ---------------------------------------------------------------------------

provider "aws" {
  region = var.region
  default_tags {
    tags = var.tags
  }
}

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# ---- VPC ------------------------------------------------------------------

module "vpc" {
  source = "./modules/vpc"

  name           = var.cluster_name
  cidr           = var.vpc_cidr
  az_count       = var.vpc_az_count
  cluster_name   = var.cluster_name
  tags           = var.tags
}

# ---- ECR ------------------------------------------------------------------

module "ecr" {
  source = "./modules/ecr"

  name = var.cluster_name
  tags = var.tags
}

# ---- S3 (run results) -----------------------------------------------------

module "s3" {
  source = "./modules/s3"

  name          = var.cluster_name
  account_id    = data.aws_caller_identity.current.account_id
  region        = var.region
  force_destroy = var.s3_force_destroy
  tags          = var.tags
}

# ---- CloudWatch -----------------------------------------------------------

module "cloudwatch" {
  source = "./modules/cloudwatch"

  name = var.cluster_name
  tags = var.tags
}

# ---- Secrets Manager ------------------------------------------------------

module "secrets" {
  source = "./modules/secrets"

  name           = var.cluster_name
  master_username = var.db_master_username
  app_username    = var.db_app_username
  tags           = var.tags
}

# ---- EKS ------------------------------------------------------------------

module "eks" {
  source = "./modules/eks"

  name                = var.cluster_name
  kubernetes_version  = var.eks_kubernetes_version
  vpc_id              = module.vpc.vpc_id
  private_subnet_ids  = module.vpc.private_subnet_ids
  public_subnet_ids   = module.vpc.public_subnet_ids
  node_instance_types = var.eks_node_instance_types
  node_desired_size   = var.eks_node_count
  node_disk_gb        = var.eks_node_disk_gb
  public_endpoint     = var.eks_public_endpoint
  public_access_cidrs = var.eks_public_access_cidrs
  tags                = var.tags
}

# ---- RDS ------------------------------------------------------------------

module "rds" {
  source = "./modules/rds"

  name                          = var.cluster_name
  vpc_id                        = module.vpc.vpc_id
  db_subnet_ids                 = module.vpc.private_subnet_ids
  postgres_version              = var.db_postgres_version
  instance_class                = var.db_instance_class
  storage_type                  = var.db_storage_type
  storage_gb                    = var.db_storage_gb
  iops                          = var.db_iops
  storage_throughput            = var.db_storage_throughput
  master_username               = var.db_master_username
  master_password_secret_arn    = module.secrets.master_password_secret_arn
  master_password_value         = module.secrets.master_password_value
  db_name                       = var.db_name
  db_port                       = var.db_port
  multi_az                      = var.db_multi_az
  backup_retention_period       = var.db_backup_retention_period
  deletion_protection           = var.db_deletion_protection
  skip_final_snapshot           = var.db_skip_final_snapshot
  performance_insights_enabled  = var.db_performance_insights_enabled
  eks_node_security_group_id    = module.eks.node_security_group_id
  extra_ingress_cidrs           = var.extra_db_ingress_cidrs
  tags                          = var.tags
}

# ---- Aurora (opt-in) ------------------------------------------------------

module "aurora" {
  source = "./modules/aurora"
  count  = var.enable_aurora ? 1 : 0

  name                          = var.cluster_name
  vpc_id                        = module.vpc.vpc_id
  db_subnet_ids                 = module.vpc.private_subnet_ids
  postgres_version              = var.aurora_postgres_version
  instance_class                = var.aurora_instance_class
  replica_count                 = var.aurora_replica_count
  master_username               = var.db_master_username
  master_password_value         = module.secrets.master_password_value
  db_name                       = var.db_name
  db_port                       = var.db_port
  eks_node_security_group_id    = module.eks.node_security_group_id
  extra_ingress_cidrs           = var.extra_db_ingress_cidrs
  performance_insights_enabled  = var.db_performance_insights_enabled
  tags                          = var.tags
}

# ---- IAM (IRSA) -----------------------------------------------------------

module "iam" {
  source = "./modules/iam"

  name                       = var.cluster_name
  oidc_provider_arn          = module.eks.oidc_provider_arn
  oidc_provider_url          = module.eks.oidc_provider_url
  master_password_secret_arn = module.secrets.master_password_secret_arn
  results_bucket_arn         = module.s3.bucket_arn
  cloudwatch_log_group_arns  = module.cloudwatch.log_group_arns
  tags                       = var.tags
}
