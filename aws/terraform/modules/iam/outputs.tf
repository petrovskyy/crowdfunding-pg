output "app_role_arn" {
  value = aws_iam_role.app.arn
}

output "collector_role_arn" {
  value = aws_iam_role.collector.arn
}
