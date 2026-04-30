# RDS module — Postgres 16, custom parameter group with the §6 tuning AND
# the Phase 1 observability extensions (pg_stat_statements + pg_wait_sampling +
# auto_explain). Hardware-class-dependent values (shared_buffers,
# max_wal_size, etc.) are computed from the instance class so the same
# Terraform produces correct tuning across the sweep matrix.
#
# Why pg_wait_sampling is mandatory: see docs/db-design-spec.md §7.4. Without
# it we cannot attribute LWLock:LockManager waits to the call site that's
# pinning them, which is the entire point of Phase 1.

terraform {
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 5.70" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

# Hardware-class memory derivation — keep this aligned with
# db/postgresql.conf.tuning.md "Scaling rules". RAM in MiB, then we render
# the named-unit settings ("16GB" etc.) in the parameter group.
locals {
  ram_mb_by_class = {
    "db.r6i.large"     = 16384
    "db.r6i.xlarge"    = 32768
    "db.r6i.2xlarge"   = 65536
    "db.r6i.4xlarge"   = 131072
    "db.r6i.8xlarge"   = 262144
    "db.r6i.16xlarge"  = 524288
    "db.r6g.large"     = 16384
    "db.r6g.xlarge"    = 32768
    "db.r6g.2xlarge"   = 65536
    "db.r6g.4xlarge"   = 131072
    "db.r6g.8xlarge"   = 262144
    "db.r6g.16xlarge"  = 524288
    "db.m6i.large"     = 8192
    "db.m6i.xlarge"    = 16384
    "db.m6i.2xlarge"   = 32768
    "db.m6i.4xlarge"   = 65536
  }

  # Default to 64 GiB if we don't recognise the class — covers hand-typed
  # values during sweeps. The user should add new classes to the map above
  # rather than relying on the fallback.
  ram_mb = lookup(local.ram_mb_by_class, var.instance_class, 65536)

  # 25% of RAM for shared_buffers, 75% for effective_cache_size.
  # Values use Postgres's "8kB block" unit at the parameter-group level
  # because RDS rejects "16GB"-style strings for these specific parameters.
  shared_buffers_8kb        = floor((local.ram_mb * 1024) / 32)        # MB * 1024 / 8 = 8kB pages, * 0.25
  effective_cache_size_8kb  = floor((local.ram_mb * 1024 * 3) / 32)    # 0.75 of RAM in 8kB pages

  # maintenance_work_mem (kB). 32 MB per 1 GiB of RAM, capped at 8 GiB.
  maintenance_work_mem_kb = min(8 * 1024 * 1024, floor(local.ram_mb * 32))

  # autovacuum_work_mem mirrors maintenance_work_mem so workers don't fall back.
  autovacuum_work_mem_kb = local.maintenance_work_mem_kb

  # max_wal_size (MB). 8 GiB at 16 GiB RAM, doubling per class. Cap at 256 GiB.
  max_wal_size_mb = min(262144, floor(local.ram_mb / 2))
  min_wal_size_mb = floor(local.max_wal_size_mb / 4)

  # autovacuum_max_workers — scales with vCPU; we don't know vCPU here so
  # derive from RAM (good enough on the r6i / r6g families).
  autovacuum_max_workers = local.ram_mb >= 262144 ? 16 : (
    local.ram_mb >= 131072 ? 12 : (
      local.ram_mb >= 65536 ? 8 : (
        local.ram_mb >= 32768 ? 6 : 4
      )
    )
  )

  # Family ("postgres16") — used for parameter group family.
  parameter_group_family = "postgres${split(".", var.postgres_version)[0]}"
}

# ---- Security group for RDS ----------------------------------------------

resource "aws_security_group" "rds" {
  name        = "${var.name}-rds"
  description = "Postgres ingress for the pg-skip study."
  vpc_id      = var.vpc_id
  tags        = merge(var.tags, { Name = "${var.name}-rds" })
}

resource "aws_security_group_rule" "rds_from_eks" {
  type                     = "ingress"
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  security_group_id        = aws_security_group.rds.id
  source_security_group_id = var.eks_node_security_group_id
  description              = "EKS worker nodes to RDS"
}

resource "aws_security_group_rule" "rds_from_extra" {
  count             = length(var.extra_ingress_cidrs) > 0 ? 1 : 0
  type              = "ingress"
  from_port         = var.db_port
  to_port           = var.db_port
  protocol          = "tcp"
  security_group_id = aws_security_group.rds.id
  cidr_blocks       = var.extra_ingress_cidrs
  description       = "Operator CIDRs to RDS (e.g. seed laptop)"
}

resource "aws_security_group_rule" "rds_egress" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.rds.id
  cidr_blocks       = ["0.0.0.0/0"]
  description       = "RDS egress to internet (for engine maintenance, reach-out is harmless)"
}

# ---- DB subnet group -----------------------------------------------------

resource "aws_db_subnet_group" "this" {
  name       = "${var.name}-db"
  subnet_ids = var.db_subnet_ids
  tags       = var.tags
}

# ---- Parameter group -----------------------------------------------------
# Every parameter mirrored from db/postgresql.conf.tuning.md plus Phase 1
# observability requirements.
#
# RDS quirks worth knowing:
#   * shared_preload_libraries is "pending-reboot" — the cluster reboots
#     when this changes. Same with track_io_timing, max_wal_size on certain
#     versions.
#   * Some parameters take Postgres-native units (kB, MB, 8kB), others take
#     a raw integer. apply_method = "pending-reboot" for all static
#     parameters; "immediate" elsewhere.
#   * RDS rejects "16GB" string syntax for shared_buffers / effective_cache_size;
#     it expects 8kB-page units there. We compute those above.

resource "aws_db_parameter_group" "this" {
  # Derive the suffix from the version so a major-version bump produces a
  # sensibly-named param group (e.g. pgskip-pg17) instead of a misleading
  # pgskip-pg16 with family=postgres17.
  name        = "${var.name}-pg${split(".", var.postgres_version)[0]}"
  family      = local.parameter_group_family
  description = "pg-skip study tuning (see db/postgresql.conf.tuning.md and §7.4 of the spec)."

  # ---- shared_preload_libraries ------------------------------------------
  # pg_stat_statements: §5 of the spec.
  # auto_explain:       §6 — captures slow plans on representative queries.
  #
  # Note: pg_wait_sampling is NOT in RDS's allowed shared_preload_libraries set
  # (RDS rejects it with "allowed values are: auto_explain, orafce, pgaudit,
  # pglogical, pg_bigm, pg_cron, pg_hint_plan, pg_prewarm, pg_similarity,
  # pg_stat_statements, pg_tle, pg_transport, plprofiler, plrust"). On RDS we
  # use Performance Insights for the equivalent wait-event attribution — see
  # docs/db-design-spec.md §7.4 for the substitution. pg_wait_sampling is still
  # used in the Phase 0 Docker stack where we have full extension freedom.
  parameter {
    name         = "shared_preload_libraries"
    value        = "pg_stat_statements,auto_explain"
    apply_method = "pending-reboot"
  }

  # ---- Memory ------------------------------------------------------------
  parameter {
    name         = "shared_buffers"
    value        = tostring(local.shared_buffers_8kb)
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "effective_cache_size"
    value        = tostring(local.effective_cache_size_8kb)
    apply_method = "immediate"
  }
  parameter {
    name         = "work_mem"
    value        = "32768" # 32MB in kB
    apply_method = "immediate"
  }
  parameter {
    name         = "maintenance_work_mem"
    value        = tostring(local.maintenance_work_mem_kb)
    apply_method = "immediate"
  }
  parameter {
    name         = "autovacuum_work_mem"
    value        = tostring(local.autovacuum_work_mem_kb)
    apply_method = "immediate"
  }
  parameter {
    name         = "vacuum_buffer_usage_limit"
    value        = "262144" # 256 MB in kB
    apply_method = "immediate"
  }

  # ---- Connections -------------------------------------------------------
  # 600 caps the high-rps run footprint: 2 pgbouncer pods × default_pool_size=200
  # = 400 app-driven backends, plus headroom for admin, autovacuum, and
  # Performance Insights. db.r6i.2xlarge has 64 GiB RAM; RDS's default formula
  # (LEAST(DBInstanceClassMemory/9531392, 5000)) gives ~7000, so 600 is safe.
  parameter {
    name         = "max_connections"
    value        = "600"
    apply_method = "pending-reboot"
  }

  # ---- WAL ---------------------------------------------------------------
  parameter {
    name         = "wal_compression"
    value        = "lz4"
    apply_method = "immediate"
  }
  parameter {
    name         = "max_wal_size"
    value        = tostring(local.max_wal_size_mb)
    apply_method = "immediate"
  }
  parameter {
    name         = "min_wal_size"
    value        = tostring(local.min_wal_size_mb)
    apply_method = "immediate"
  }
  parameter {
    name         = "wal_buffers"
    value        = "8192" # 64 MB in 8kB pages
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "synchronous_commit"
    value        = "on"
    apply_method = "immediate"
  }

  # ---- Checkpoints -------------------------------------------------------
  parameter {
    name         = "checkpoint_timeout"
    value        = "900" # 15 min in seconds
    apply_method = "immediate"
  }
  parameter {
    name         = "checkpoint_completion_target"
    value        = "0.9"
    apply_method = "immediate"
  }
  parameter {
    name         = "checkpoint_flush_after"
    value        = "128" # 1MB in 8kB pages
    apply_method = "immediate"
  }

  # ---- Background writer ------------------------------------------------
  parameter {
    name         = "bgwriter_delay"
    value        = "50"
    apply_method = "immediate"
  }
  parameter {
    name         = "bgwriter_lru_maxpages"
    value        = "1000"
    apply_method = "immediate"
  }
  parameter {
    name         = "bgwriter_lru_multiplier"
    value        = "5.0"
    apply_method = "immediate"
  }
  parameter {
    name         = "backend_flush_after"
    value        = "64" # 512 kB in 8kB pages
    apply_method = "immediate"
  }

  # ---- Autovacuum (globals; per-table overrides live in V1/V2/V3) -------
  parameter {
    name         = "autovacuum"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "autovacuum_max_workers"
    value        = tostring(local.autovacuum_max_workers)
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "autovacuum_naptime"
    value        = "5"
    apply_method = "immediate"
  }
  parameter {
    name         = "autovacuum_vacuum_cost_delay"
    value        = "2"
    apply_method = "immediate"
  }
  parameter {
    name         = "autovacuum_vacuum_cost_limit"
    value        = "4000"
    apply_method = "immediate"
  }

  # ---- Stats / observability --------------------------------------------
  parameter {
    name         = "track_io_timing"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "track_wal_io_timing"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "track_activity_query_size"
    value        = "4096"
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "compute_query_id"
    value        = "on"
    apply_method = "immediate"
  }

  # ---- pg_stat_statements -----------------------------------------------
  parameter {
    name         = "pg_stat_statements.max"
    value        = "10000"
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "pg_stat_statements.track"
    value        = "all"
    apply_method = "immediate"
  }
  parameter {
    name         = "pg_stat_statements.track_utility"
    value        = "0"
    apply_method = "immediate"
  }

  # ---- pg_wait_sampling (§7.4 — the entire reason Phase 1 exists) -------
  # NOTE: AWS RDS does NOT whitelist pg_wait_sampling.* runtime GUCs in the DB
  # parameter group, even though the extension binary IS supported on RDS PG 16.
  # ModifyDBParameterGroup rejects them with "Could not find parameter with name".
  # The extension binary loads via shared_preload_libraries above; runtime knobs
  # use defaults: profile_period=10ms, history_size=5000, profile_pid=true,
  # profile_queries=top. The defaults are sufficient to attribute LWLock:LockManager
  # waits for our study. Tweaking these would require ALTER DATABASE statements
  # post-CREATE-EXTENSION (which RDS does allow) — kept out of Terraform on
  # purpose, see aws/sql/00_create_authuser.sql for the recommended ALTER DATABASE
  # block if higher-resolution sampling is needed.

  # ---- auto_explain -----------------------------------------------------
  parameter {
    name         = "auto_explain.log_min_duration"
    value        = "5000" # 5 s — only the bad ones
    apply_method = "immediate"
  }
  parameter {
    name         = "auto_explain.log_analyze"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "auto_explain.log_buffers"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "auto_explain.log_timing"
    value        = "1"
    apply_method = "immediate"
  }

  # ---- Logging ----------------------------------------------------------
  parameter {
    name         = "log_min_duration_statement"
    value        = "1000" # 1 s — catches slow reservations
    apply_method = "immediate"
  }
  parameter {
    name         = "log_lock_waits"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_autovacuum_min_duration"
    value        = "0"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_temp_files"
    value        = "0"
    apply_method = "immediate"
  }
  parameter {
    name         = "deadlock_timeout"
    value        = "1000" # 1 s
    apply_method = "immediate"
  }

  # ---- RDS-specific -----------------------------------------------------
  parameter {
    name         = "rds.force_ssl"
    value        = "0" # one less variable during the study; flip to 1 in prod
    apply_method = "immediate"
  }

  tags = var.tags

  lifecycle {
    create_before_destroy = true
  }
}

# ---- DB instance ---------------------------------------------------------
# We pass the master password through directly because it's already in
# Secrets Manager (the secrets module owns it). Terraform's state will
# contain the password as well — make sure your backend (local file) is
# protected, or switch to an encrypted S3 backend.

resource "aws_db_instance" "this" {
  identifier     = "${var.name}-rds"
  engine         = "postgres"
  engine_version = var.postgres_version

  instance_class = var.instance_class

  allocated_storage     = var.storage_gb
  max_allocated_storage = 0 # no autoscaling — sweep changes are explicit
  storage_type          = var.storage_type
  # gp3 and io2 both accept iops; standard storage doesn't (we don't permit it).
  iops                  = var.iops
  storage_throughput    = var.storage_type == "gp3" ? var.storage_throughput : null
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.master_username
  password = var.master_password_value
  port     = var.db_port

  parameter_group_name = aws_db_parameter_group.this.name
  db_subnet_group_name = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.rds.id]

  publicly_accessible = false

  multi_az                = var.multi_az
  backup_retention_period = var.backup_retention_period
  deletion_protection     = var.deletion_protection
  skip_final_snapshot     = var.skip_final_snapshot

  performance_insights_enabled          = var.performance_insights_enabled
  performance_insights_retention_period = var.performance_insights_enabled ? 7 : null

  monitoring_interval             = 1 # 1-second enhanced monitoring
  monitoring_role_arn             = aws_iam_role.rds_monitoring.arn
  enabled_cloudwatch_logs_exports = ["postgresql", "upgrade"]

  apply_immediately = true

  # auto_minor_version_upgrade off so a minor version flip doesn't surprise
  # the engineer mid-sweep.
  auto_minor_version_upgrade = false

  tags = var.tags

  # The parameter group reboot is triggered by RDS automatically on
  # apply when shared_preload_libraries changes. The first apply takes
  # ~5 min for the instance + ~3 min for the reboot once the PG is attached.
  depends_on = [aws_db_parameter_group.this]

  # Ignore PI retention drift: enabling Database Insights "Advanced" mode in
  # the console raises the retention floor to 465 days. Forcing it back to
  # 7 days here would fail with InvalidParameterCombination. We leave
  # retention to whatever the live instance has.
  lifecycle {
    ignore_changes = [
      performance_insights_retention_period,
    ]
  }
}

# Enhanced Monitoring role
data "aws_iam_policy_document" "rds_monitoring_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "rds_monitoring" {
  name               = "${var.name}-rds-em"
  assume_role_policy = data.aws_iam_policy_document.rds_monitoring_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  role       = aws_iam_role.rds_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}
