output "app_log_group_name" {
  value = aws_cloudwatch_log_group.app.name
}

output "collector_log_group_name" {
  value = aws_cloudwatch_log_group.collector.name
}

output "loadgen_log_group_name" {
  value = aws_cloudwatch_log_group.loadgen.name
}

output "fluent_bit_log_group_name" {
  value = aws_cloudwatch_log_group.fluent_bit.name
}

output "log_group_arns" {
  value = [
    aws_cloudwatch_log_group.app.arn,
    aws_cloudwatch_log_group.collector.arn,
    aws_cloudwatch_log_group.loadgen.arn,
    aws_cloudwatch_log_group.fluent_bit.arn,
  ]
}

output "dashboard_url" {
  value = "https://${data.aws_region.current.name}.console.aws.amazon.com/cloudwatch/home?region=${data.aws_region.current.name}#dashboards:name=${aws_cloudwatch_dashboard.main.dashboard_name}"
}
