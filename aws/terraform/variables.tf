# ---------------------------------------------------------------------------
# variables.tf — every knob the user is expected to tune for the study.
# Defaults are calibrated for a UK-based engineer running a non-production
# load-test environment (single AZ NAT, no Multi-AZ RDS, no backups, no
# deletion protection). See aws/RUNBOOK.md for tuning guidance.
# ---------------------------------------------------------------------------

variable "region" {
  description = "AWS region for all resources."
  type        = string
  default     = "eu-west-2"
}

variable "cluster_name" {
  description = "Short identifier used as a prefix for VPC, EKS, RDS, S3, and IAM resources."
  type        = string
  default     = "pgskip"
}

variable "tags" {
  description = "Tags applied to every resource that supports tagging."
  type        = map(string)
  default = {
    Project = "pg-skip"
    Owner   = "pg-skip-study"
  }
}

# ---- VPC ------------------------------------------------------------------

variable "vpc_cidr" {
  description = "Primary CIDR block for the VPC. /16 gives plenty of headroom."
  type        = string
  default     = "10.42.0.0/16"
}

variable "vpc_az_count" {
  description = "Number of AZs to spread subnets across. 2 is the minimum for EKS; 3 is overkill for a load test."
  type        = number
  default     = 2
}

# ---- EKS ------------------------------------------------------------------

variable "eks_kubernetes_version" {
  description = "EKS control-plane version. 1.30 is the current stable as of writing."
  type        = string
  default     = "1.30"
}

variable "eks_node_instance_types" {
  description = "Instance types for the managed node group. m6i.xlarge gives 4 vCPU / 16 GiB which fits 3 app replicas + pgbouncer + jobs comfortably."
  type        = list(string)
  default     = ["m6i.xlarge"]
}

variable "eks_node_count" {
  description = "Desired managed node group size. 3 is the floor — losing one node mid-run still leaves quorum for app + pgbouncer + collector/loadgen jobs."
  type        = number
  default     = 3
}

variable "eks_node_disk_gb" {
  description = "Per-node EBS root volume size."
  type        = number
  default     = 50
}

variable "eks_public_endpoint" {
  description = "Whether the EKS API server is reachable from the public internet. Set true for the engineer's laptop kubectl; restrict via eks_public_access_cidrs."
  type        = bool
  default     = true
}

variable "eks_public_access_cidrs" {
  description = "List of CIDRs allowed to talk to the public EKS endpoint. Default 0.0.0.0/0 — tighten to your office IP if you want stricter."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ---- RDS ------------------------------------------------------------------

variable "db_postgres_version" {
  description = "RDS Postgres engine version (major.minor). Keep on PG 16."
  type        = string
  default     = "16.4"
}

variable "db_instance_class" {
  description = "RDS instance class. The sweep script flips this between db.r6i.{2,4,8,16}xlarge."
  type        = string
  default     = "db.r6i.2xlarge"
}

variable "db_storage_type" {
  description = "EBS storage type for RDS. gp3 is default; io2 (Block Express) for the high-K experiments where WAL bandwidth matters."
  type        = string
  default     = "gp3"
  validation {
    condition     = contains(["gp3", "io2"], var.db_storage_type)
    error_message = "db_storage_type must be gp3 or io2."
  }
}

variable "db_storage_gb" {
  description = "Allocated storage in GiB. 200 GiB is enough for 100M-row designs; bump to 4000+ for the 20B inventory run."
  type        = number
  default     = 200
}

variable "db_iops" {
  description = "Provisioned IOPS. gp3 baseline 3000; raise for higher IOPS during the study."
  type        = number
  default     = 12000
}

variable "db_storage_throughput" {
  description = "gp3 storage throughput in MB/s. Ignored for io2."
  type        = number
  default     = 500
}

variable "db_master_username" {
  description = "RDS master username (the password is generated and stored in Secrets Manager)."
  type        = string
  default     = "pgskip_admin"
}

variable "db_name" {
  description = "Database name."
  type        = string
  default     = "pgskip"
}

variable "db_port" {
  description = "Database port."
  type        = number
  default     = 5432
}

variable "db_multi_az" {
  description = "Multi-AZ RDS. Off for load tests — we want one writer instance only."
  type        = bool
  default     = false
}

variable "db_backup_retention_period" {
  description = "Days of automated backups. 0 disables backups; this is a non-prod test environment."
  type        = number
  default     = 0
}

variable "db_deletion_protection" {
  description = "RDS deletion protection. Off so terraform destroy works without surprises."
  type        = bool
  default     = false
}

variable "db_skip_final_snapshot" {
  description = "Skip the final snapshot on destroy. Set true for tear-down speed; false if you want a snapshot of the seeded state."
  type        = bool
  default     = true
}

variable "db_performance_insights_enabled" {
  description = "Performance Insights. Free 7-day retention is plenty for 30-min runs."
  type        = bool
  default     = true
}

variable "db_app_username" {
  description = "Application DB user (created post-apply via SQL in aws/sql/00_create_authuser.sql; not touched by Terraform)."
  type        = string
  default     = "pgskip"
}

# ---- Aurora (opt-in) ------------------------------------------------------

variable "enable_aurora" {
  description = "Build an Aurora Postgres-compatible cluster alongside RDS. Default off."
  type        = bool
  default     = false
}

variable "aurora_postgres_version" {
  description = "Aurora Postgres engine version. Aurora's minor versions lag plain RDS slightly."
  type        = string
  default     = "16.4"
}

variable "aurora_instance_class" {
  description = "Aurora instance class. Aurora uses db.rN g (Graviton) classes; db.r6g.2xlarge is the closest to db.r6i.2xlarge for comparison."
  type        = string
  default     = "db.r6g.2xlarge"
}

variable "aurora_replica_count" {
  description = "Number of Aurora reader instances in addition to the writer. 0 for cheap tests; 1+ if the study cares about reader behaviour."
  type        = number
  default     = 0
}

# ---- Storage / S3 ---------------------------------------------------------

variable "s3_force_destroy" {
  description = "Allow terraform destroy to wipe the run-results bucket even if it contains objects."
  type        = bool
  default     = true
}

# ---- Allow-list to RDS ----------------------------------------------------

variable "extra_db_ingress_cidrs" {
  description = "Extra CIDR blocks allowed to talk to RDS port 5432. The EKS node SG is allowed automatically. Set to your laptop's public IP/32 for direct psql access during seed."
  type        = list(string)
  default     = []
}
