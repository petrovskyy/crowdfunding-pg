variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "db_subnet_ids" {
  type = list(string)
}

variable "postgres_version" {
  type = string
}

variable "instance_class" {
  type = string
}

variable "storage_type" {
  type = string
}

variable "storage_gb" {
  type = number
}

variable "iops" {
  type = number
}

variable "storage_throughput" {
  type = number
}

variable "master_username" {
  type = string
}

variable "master_password_secret_arn" {
  type = string
}

variable "master_password_value" {
  type      = string
  sensitive = true
}

variable "db_name" {
  type = string
}

variable "db_port" {
  type = number
}

variable "multi_az" {
  type = bool
}

variable "backup_retention_period" {
  type = number
}

variable "deletion_protection" {
  type = bool
}

variable "skip_final_snapshot" {
  type = bool
}

variable "performance_insights_enabled" {
  type = bool
}

variable "eks_node_security_group_id" {
  type = string
}

variable "extra_ingress_cidrs" {
  type    = list(string)
  default = []
}

variable "tags" {
  type    = map(string)
  default = {}
}
