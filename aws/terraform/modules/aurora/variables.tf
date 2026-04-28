variable "name" { type = string }
variable "vpc_id" { type = string }
variable "db_subnet_ids" { type = list(string) }
variable "postgres_version" { type = string }
variable "instance_class" { type = string }
variable "replica_count" { type = number }
variable "master_username" { type = string }
variable "master_password_value" {
  type      = string
  sensitive = true
}
variable "db_name" { type = string }
variable "db_port" { type = number }
variable "eks_node_security_group_id" { type = string }
variable "extra_ingress_cidrs" {
  type    = list(string)
  default = []
}
variable "performance_insights_enabled" { type = bool }
variable "tags" {
  type    = map(string)
  default = {}
}
