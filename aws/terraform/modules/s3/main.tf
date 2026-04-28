# S3 module — single bucket for run results.
# Layout:
#   s3://<bucket>/runs/<RUN_ID>/observability/*.csv
#   s3://<bucket>/runs/<RUN_ID>/gatling/*
#   s3://<bucket>/runs/<RUN_ID>/run-params.json
#   s3://<bucket>/runs/<RUN_ID>/reconciliation.txt

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

resource "aws_s3_bucket" "results" {
  # Account-id + region in the name avoids global-unique collisions in shared
  # accounts. Hyphens only — S3 forbids underscores.
  bucket        = "${var.name}-runs-${var.account_id}-${var.region}"
  force_destroy = var.force_destroy
  tags          = var.tags
}

resource "aws_s3_bucket_public_access_block" "results" {
  bucket                  = aws_s3_bucket.results.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "results" {
  bucket = aws_s3_bucket.results.id
  versioning_configuration {
    status = "Disabled" # results are immutable per RUN_ID; versioning is overhead
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "results" {
  bucket = aws_s3_bucket.results.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "results" {
  bucket = aws_s3_bucket.results.id

  rule {
    id     = "expire-old-runs"
    status = "Enabled"

    filter {
      prefix = "runs/"
    }

    expiration {
      days = 90
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}
