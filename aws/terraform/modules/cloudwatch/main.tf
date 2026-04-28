# CloudWatch module — log groups for app, collector, loadgen, and the
# Fluent Bit/AWS-for-fluent-bit DaemonSet that ships container logs.
#
# Container logs:
#   We use AWS-for-Fluent-Bit (the AWS-supported variant) installed via Helm
#   post-apply. It tails /var/log/containers/*.log and writes to the log
#   groups below, one stream per pod. See aws/RUNBOOK.md §6 for the install
#   command.

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

resource "aws_cloudwatch_log_group" "app" {
  name              = "/pgskip/${var.name}/app"
  retention_in_days = 7
  tags              = var.tags
}

resource "aws_cloudwatch_log_group" "collector" {
  name              = "/pgskip/${var.name}/collector"
  retention_in_days = 7
  tags              = var.tags
}

resource "aws_cloudwatch_log_group" "loadgen" {
  name              = "/pgskip/${var.name}/loadgen"
  retention_in_days = 7
  tags              = var.tags
}

resource "aws_cloudwatch_log_group" "fluent_bit" {
  name              = "/pgskip/${var.name}/fluent-bit"
  retention_in_days = 7
  tags              = var.tags
}

# Starter dashboard — single board with the headline signals so you don't
# have to assemble it during a run.
resource "aws_cloudwatch_dashboard" "main" {
  dashboard_name = "${var.name}-pg-skip"

  dashboard_body = jsonencode({
    widgets = [
      {
        type   = "metric"
        x      = 0
        y      = 0
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", "${var.name}-rds"],
            [".", "DatabaseConnections", ".", "."],
          ]
          view   = "timeSeries"
          region = data.aws_region.current.name
          title  = "RDS CPU + connections"
          period = 10
          stat   = "Average"
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 0
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/RDS", "WriteIOPS", "DBInstanceIdentifier", "${var.name}-rds"],
            [".", "ReadIOPS", ".", "."],
            [".", "WriteThroughput", ".", "."],
            [".", "ReadThroughput", ".", "."],
          ]
          view   = "timeSeries"
          region = data.aws_region.current.name
          title  = "RDS IOPS + throughput"
          period = 10
          stat   = "Average"
        }
      },
      {
        type   = "metric"
        x      = 0
        y      = 6
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/RDS", "TransactionLogsDiskUsage", "DBInstanceIdentifier", "${var.name}-rds"],
            [".", "FreeStorageSpace", ".", "."],
          ]
          view   = "timeSeries"
          region = data.aws_region.current.name
          title  = "WAL disk + free space"
          period = 10
          stat   = "Average"
        }
      },
      {
        type   = "metric"
        x      = 12
        y      = 6
        width  = 12
        height = 6
        properties = {
          metrics = [
            ["AWS/EKS", "cluster_failed_node_count", "ClusterName", var.name],
          ]
          view   = "timeSeries"
          region = data.aws_region.current.name
          title  = "EKS health"
          period = 60
          stat   = "Average"
        }
      },
    ]
  })
}

data "aws_region" "current" {}
