output "domain_id" {
  value = module.domain.domain_id
}

output "domain_url" {
  description = "SageMaker Unified Studio portal. Open it while signed in to the AWS console as a project owner."
  value       = module.domain.domain_url
}

output "project_url" {
  value = module.project.project_url
}

output "project_owners" {
  value = local.owners
}

output "sample_query" {
  description = "Run in the project's Query Editor (Athena connection)."
  value       = "SELECT * FROM \"s3tablescatalog/${local.table_bucket_name}\".\"curated\".\"yellow_trips\" LIMIT 10;"
}

output "project_user_role_arn" {
  description = "IAM role the project uses for data access. It holds the Lake Formation grants."
  value       = local.project_user_role_arn
}
