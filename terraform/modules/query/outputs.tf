output "workgroup_name" {
  value = aws_athena_workgroup.lakehouse.name
}

output "workgroup_arn" {
  value = aws_athena_workgroup.lakehouse.arn
}

output "analyst_role_arn" {
  description = "Read-only role for querying the lakehouse through Athena."
  value       = aws_iam_role.analyst.arn
}
