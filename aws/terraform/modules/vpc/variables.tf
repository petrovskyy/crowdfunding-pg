variable "name" {
  type = string
}

variable "cluster_name" {
  type        = string
  description = "EKS cluster name — used for the kubernetes.io/cluster/<name> subnet tag."
}

variable "cidr" {
  type = string
}

variable "az_count" {
  type    = number
  default = 2
}

variable "tags" {
  type    = map(string)
  default = {}
}
