# Secrets module — generates the RDS master password and stashes it in
# Secrets Manager. The same password is consumed by:
#   1. The RDS module (to set the master credentials).
#   2. The application pods at boot (via IRSA + AWS SDK; see app/ changes).
#   3. The seed script (which fetches via aws secretsmanager get-secret-value).
#
# We *also* surface the value as an output to the rds module via a sensitive
# variable rather than re-fetching from Secrets Manager. That keeps the
# password out of the module's code paths but does mean it's in Terraform
# state. Backend security is your responsibility — encrypt the local state
# file or use an S3 backend with KMS.

terraform {
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 5.70" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

resource "random_password" "master" {
  length           = 32
  special          = true
  # Avoid characters RDS rejects in master_password.
  override_special = "!#$%^&*()-_=+[]{}<>:?"
}

resource "aws_secretsmanager_secret" "master" {
  name                    = "${var.name}/db/master"
  description             = "RDS master credentials for the pg-skip study."
  recovery_window_in_days = 0 # delete immediately on destroy; this is a test environment
  tags                    = var.tags
}

resource "aws_secretsmanager_secret_version" "master" {
  secret_id = aws_secretsmanager_secret.master.id
  secret_string = jsonencode({
    username = var.master_username
    password = random_password.master.result
    app_user = var.app_username
  })
}
