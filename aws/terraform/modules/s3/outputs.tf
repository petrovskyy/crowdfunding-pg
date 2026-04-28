output "bucket_name" {
  value = aws_s3_bucket.results.id
}

output "bucket_arn" {
  value = aws_s3_bucket.results.arn
}
