# IAM module — IRSA roles for the application and collector pods.
#
# App needs:
#   * secretsmanager:GetSecretValue on the master DB secret (boot-time read).
#   * cloudwatch:PutMetricData (optional; not currently used but cheap to allow
#     for the future micrometer-cloudwatch dimension).
#
# Collector needs:
#   * secretsmanager:GetSecretValue (same).
#   * s3:PutObject on the run-results bucket (uploads CSVs at end of run).
#   * logs:* on the dedicated log group (Fluent Bit handles container logs;
#     the collector itself uses stdout, so this is belt-and-braces).
#
# Loadgen does NOT get a role — it only hits the in-cluster app via ClusterIP.

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

# ---- App role -------------------------------------------------------------

data "aws_iam_policy_document" "app_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${replace(var.oidc_provider_url, "https://", "")}:sub"
      values   = ["system:serviceaccount:pgskip:pgskip-app"]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(var.oidc_provider_url, "https://", "")}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app" {
  name               = "${var.name}-app"
  assume_role_policy = data.aws_iam_policy_document.app_assume.json
  tags               = var.tags
}

data "aws_iam_policy_document" "app_inline" {
  statement {
    sid     = "ReadDbSecret"
    actions = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [var.master_password_secret_arn]
  }

  statement {
    sid       = "PutCWMetrics"
    actions   = ["cloudwatch:PutMetricData"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "cloudwatch:namespace"
      values   = ["pgskip"]
    }
  }
}

resource "aws_iam_role_policy" "app" {
  name   = "${var.name}-app-inline"
  role   = aws_iam_role.app.id
  policy = data.aws_iam_policy_document.app_inline.json
}

# ---- Collector role -------------------------------------------------------

data "aws_iam_policy_document" "collector_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${replace(var.oidc_provider_url, "https://", "")}:sub"
      values   = ["system:serviceaccount:pgskip:pgskip-collector"]
    }
    condition {
      test     = "StringEquals"
      variable = "${replace(var.oidc_provider_url, "https://", "")}:aud"
      values   = ["sts.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "collector" {
  name               = "${var.name}-collector"
  assume_role_policy = data.aws_iam_policy_document.collector_assume.json
  tags               = var.tags
}

data "aws_iam_policy_document" "collector_inline" {
  statement {
    sid       = "ReadDbSecret"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [var.master_password_secret_arn]
  }

  statement {
    sid     = "WriteRunResults"
    actions = ["s3:PutObject", "s3:PutObjectAcl", "s3:AbortMultipartUpload", "s3:ListBucketMultipartUploads"]
    resources = [
      var.results_bucket_arn,
      "${var.results_bucket_arn}/*",
    ]
  }

  statement {
    sid       = "ListRunResults"
    actions   = ["s3:ListBucket"]
    resources = [var.results_bucket_arn]
  }
}

resource "aws_iam_role_policy" "collector" {
  name   = "${var.name}-collector-inline"
  role   = aws_iam_role.collector.id
  policy = data.aws_iam_policy_document.collector_inline.json
}
