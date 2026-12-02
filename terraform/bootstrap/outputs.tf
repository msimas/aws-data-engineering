output "repository_url" {
  description = "Push target for container/build.sh."
  value       = aws_ecr_repository.jobs.repository_url
}

output "repository_name" {
  description = "The main stack looks the repository up by this name (var.ecr_repository_name, default <project>-<env>-jobs)."
  value       = aws_ecr_repository.jobs.name
}
