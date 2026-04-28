output "master_password_secret_arn" {
  value = aws_secretsmanager_secret.master.arn
}

output "master_password_secret_name" {
  value = aws_secretsmanager_secret.master.name
}

output "master_password_value" {
  value     = random_password.master.result
  sensitive = true
}
