variable "name" { type = string }
variable "master_username" { type = string }
variable "app_username" { type = string }
variable "tags" {
  type    = map(string)
  default = {}
}
