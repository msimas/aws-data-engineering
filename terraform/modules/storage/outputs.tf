output "raw_bucket_id" {
  value = aws_s3_bucket.this["raw"].id
}

output "raw_bucket_arn" {
  value = aws_s3_bucket.this["raw"].arn
}

output "assets_bucket_id" {
  value = aws_s3_bucket.this["assets"].id
}

output "assets_bucket_arn" {
  value = aws_s3_bucket.this["assets"].arn
}

output "table_bucket_name" {
  value = aws_s3tables_table_bucket.lake.name
}

output "table_bucket_arn" {
  value = aws_s3tables_table_bucket.lake.arn
}

output "namespaces" {
  description = "Namespace names keyed by logical name. Referencing these makes callers depend on the namespaces existing."
  value       = { for k, ns in aws_s3tables_namespace.this : k => ns.namespace }
}
