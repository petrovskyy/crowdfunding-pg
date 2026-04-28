# Aurora module — Aurora-Postgres-compatible cluster, opt-in.
# Same parameter group philosophy as RDS but using cluster + db parameter
# groups. Aurora ignores some Postgres parameters (max_wal_size, checkpoint
# settings, bgwriter — Aurora's storage layer handles all that), so the
# parameter group here is the subset that still matters: extensions, stats,
# wait sampling, autovacuum, work_mem.

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

locals {
  family = "aurora-postgresql${split(".", var.postgres_version)[0]}"
}

resource "aws_security_group" "aurora" {
  name        = "${var.name}-aurora"
  description = "Aurora Postgres ingress for the pg-skip study."
  vpc_id      = var.vpc_id
  tags        = merge(var.tags, { Name = "${var.name}-aurora" })
}

resource "aws_security_group_rule" "aurora_from_eks" {
  type                     = "ingress"
  from_port                = var.db_port
  to_port                  = var.db_port
  protocol                 = "tcp"
  security_group_id        = aws_security_group.aurora.id
  source_security_group_id = var.eks_node_security_group_id
}

resource "aws_security_group_rule" "aurora_from_extra" {
  count             = length(var.extra_ingress_cidrs) > 0 ? 1 : 0
  type              = "ingress"
  from_port         = var.db_port
  to_port           = var.db_port
  protocol          = "tcp"
  security_group_id = aws_security_group.aurora.id
  cidr_blocks       = var.extra_ingress_cidrs
}

resource "aws_security_group_rule" "aurora_egress" {
  type              = "egress"
  from_port         = 0
  to_port           = 0
  protocol          = "-1"
  security_group_id = aws_security_group.aurora.id
  cidr_blocks       = ["0.0.0.0/0"]
}

resource "aws_db_subnet_group" "aurora" {
  name       = "${var.name}-aurora"
  subnet_ids = var.db_subnet_ids
  tags       = var.tags
}

# Cluster parameter group — applies to the writer and all readers.
resource "aws_rds_cluster_parameter_group" "this" {
  name        = "${var.name}-aurora-cpg"
  family      = local.family
  description = "pg-skip Aurora cluster tuning."

  parameter {
    name         = "shared_preload_libraries"
    value        = "pg_stat_statements,auto_explain"
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "rds.force_ssl"
    value        = "0"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_min_duration_statement"
    value        = "1000"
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

  tags = var.tags
}

# Per-instance parameter group — settings that vary per node.
resource "aws_db_parameter_group" "aurora_instance" {
  name        = "${var.name}-aurora-ipg"
  family      = local.family
  description = "pg-skip Aurora per-instance tuning."

  # Same observability config as RDS instance.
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
    name         = "compute_query_id"
    value        = "on"
    apply_method = "immediate"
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
  # pg_wait_sampling.* GUCs removed: Aurora Postgres also doesn't whitelist the
  # extension in shared_preload_libraries. Use Performance Insights for the
  # equivalent attribution — see docs/db-design-spec.md §7.4.
  parameter {
    name         = "auto_explain.log_min_duration"
    value        = "5000"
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

  tags = var.tags
}

resource "aws_rds_cluster" "this" {
  cluster_identifier              = "${var.name}-aurora"
  engine                          = "aurora-postgresql"
  engine_version                  = var.postgres_version
  database_name                   = var.db_name
  master_username                 = var.master_username
  master_password                 = var.master_password_value
  port                            = var.db_port
  db_subnet_group_name            = aws_db_subnet_group.aurora.name
  vpc_security_group_ids          = [aws_security_group.aurora.id]
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.this.name
  storage_encrypted               = true
  deletion_protection             = false
  skip_final_snapshot             = true
  backup_retention_period         = 1
  apply_immediately               = true

  enabled_cloudwatch_logs_exports = ["postgresql"]

  tags = var.tags
}

resource "aws_rds_cluster_instance" "writer" {
  identifier              = "${var.name}-aurora-writer"
  cluster_identifier      = aws_rds_cluster.this.id
  engine                  = aws_rds_cluster.this.engine
  engine_version          = aws_rds_cluster.this.engine_version
  instance_class          = var.instance_class
  db_parameter_group_name = aws_db_parameter_group.aurora_instance.name
  performance_insights_enabled = var.performance_insights_enabled
  monitoring_interval     = 1
  monitoring_role_arn     = aws_iam_role.aurora_monitoring.arn
  publicly_accessible     = false
  tags                    = var.tags
}

resource "aws_rds_cluster_instance" "reader" {
  count                   = var.replica_count
  identifier              = "${var.name}-aurora-reader-${count.index}"
  cluster_identifier      = aws_rds_cluster.this.id
  engine                  = aws_rds_cluster.this.engine
  engine_version          = aws_rds_cluster.this.engine_version
  instance_class          = var.instance_class
  db_parameter_group_name = aws_db_parameter_group.aurora_instance.name
  performance_insights_enabled = var.performance_insights_enabled
  monitoring_interval     = 1
  monitoring_role_arn     = aws_iam_role.aurora_monitoring.arn
  publicly_accessible     = false
  tags                    = var.tags
}

data "aws_iam_policy_document" "aurora_monitoring_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["monitoring.rds.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "aurora_monitoring" {
  name               = "${var.name}-aurora-em"
  assume_role_policy = data.aws_iam_policy_document.aurora_monitoring_assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy_attachment" "aurora_monitoring" {
  role       = aws_iam_role.aurora_monitoring.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}
