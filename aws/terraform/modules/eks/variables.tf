variable "name" {
  type = string
}

variable "kubernetes_version" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "private_subnet_ids" {
  type = list(string)
}

variable "public_subnet_ids" {
  type = list(string)
}

variable "node_instance_types" {
  type = list(string)
}

variable "node_desired_size" {
  type = number
}

variable "node_disk_gb" {
  type = number
}

variable "public_endpoint" {
  type = bool
}

variable "public_access_cidrs" {
  type = list(string)
}

variable "tags" {
  type    = map(string)
  default = {}
}
