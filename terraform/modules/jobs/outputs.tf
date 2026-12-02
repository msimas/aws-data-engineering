output "ecr_repository_url" {
  value = aws_ecr_repository.jobs.repository_url
}

output "container_image" {
  value = local.container_image
}

output "cluster" {
  value = { arn = aws_ecs_cluster.jobs.arn, name = aws_ecs_cluster.jobs.name }
}

output "task_definitions" {
  description = "Task definition ARN and family per job type."
  value = {
    loader = { arn = aws_ecs_task_definition.loader.arn, family = aws_ecs_task_definition.loader.family }
    dbt    = { arn = aws_ecs_task_definition.dbt.arn, family = aws_ecs_task_definition.dbt.family }
  }
}

output "container_name" {
  description = "Container name to target in overrides."
  value       = "app"
}

output "role_arns" {
  value = {
    loader         = aws_iam_role.loader_task.arn
    dbt            = aws_iam_role.dbt_task.arn
    task_execution = aws_iam_role.task_execution.arn
  }
}

output "network" {
  description = "awsvpc settings every task run needs."
  value = {
    subnets          = local.subnet_ids
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = var.assign_public_ip
  }
}

output "log_group_name" {
  value = aws_cloudwatch_log_group.tasks.name
}

output "dbt_artifacts_uri" {
  value = local.dbt_artifacts_uri
}
