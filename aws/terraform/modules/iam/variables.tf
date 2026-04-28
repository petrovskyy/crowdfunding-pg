variable "name" { type = string }

variable "oidc_provider_arn" {
  type = string
}

variable "oidc_provider_url" {
  type = string
}

variable "master_password_secret_arn" {
  type = string
}

variable "results_bucket_arn" {
  type = string
}

variable "cloudwatch_log_group_arns" {
  type    = list(string)
  default = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
