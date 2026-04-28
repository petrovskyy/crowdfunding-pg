output "app_repository_url" {
  value = aws_ecr_repository.this["pgskip-app"].repository_url
}

output "loadgen_repository_url" {
  value = aws_ecr_repository.this["pgskip-loadgen"].repository_url
}

output "collector_repository_url" {
  value = aws_ecr_repository.this["pgskip-collector"].repository_url
}

output "pgbouncer_repository_url" {
  value = aws_ecr_repository.this["pgskip-pgbouncer"].repository_url
}

output "registry_id" {
  value = aws_ecr_repository.this["pgskip-app"].registry_id
}
