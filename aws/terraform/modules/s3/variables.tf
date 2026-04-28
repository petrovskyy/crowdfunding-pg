variable "name" { type = string }
variable "account_id" { type = string }
variable "region" { type = string }
variable "force_destroy" { type = bool }
variable "tags" {
  type    = map(string)
  default = {}
}
