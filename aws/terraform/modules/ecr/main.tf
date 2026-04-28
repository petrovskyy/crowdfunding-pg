# ECR module — three repos with retention policies.
# Lifecycle: keep last 10 images, expire untagged > 7 days. Prevents the test
# environment accumulating thousands of images during a sweep.

terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 5.70" }
  }
}

locals {
  repos = ["pgskip-app", "pgskip-loadgen", "pgskip-collector", "pgskip-pgbouncer"]
}

resource "aws_ecr_repository" "this" {
  for_each = toset(local.repos)

  name                 = each.key
  image_tag_mutability = "MUTABLE" # we re-push :latest during dev; sweep uses immutable tags

  image_scanning_configuration {
    scan_on_push = true
  }

  tags = var.tags
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged > 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep last 10 tagged images"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 10
        }
        action = { type = "expire" }
      }
    ]
  })
}
