output "writer_endpoint" {
  value = aws_rds_cluster.this.endpoint
}

output "reader_endpoint" {
  value = aws_rds_cluster.this.reader_endpoint
}

output "port" {
  value = aws_rds_cluster.this.port
}

output "cluster_id" {
  value = aws_rds_cluster.this.id
}

output "security_group_id" {
  value = aws_security_group.aurora.id
}
