output "raw_bucket" {
  description = "Landing bucket for raw TLC files."
  value       = aws_s3_bucket.this["raw"].id
}

output "table_bucket_arn" {
  description = "ARN of the S3 table bucket."
  value       = aws_s3tables_table_bucket.lake.arn
}

output "athena_catalog" {
  description = "Catalog name to use in Athena / the console query editor."
  value       = local.athena_catalog
}

output "glue_catalog_id" {
  description = "Glue catalog id for Iceberg clients (REST warehouse / glue.id)."
  value       = local.glue_catalog_id
}

output "iceberg_rest_endpoint" {
  description = "Glue Iceberg REST endpoint. Point Spark, PyIceberg, DuckDB or Trino at it with SigV4 signing-name=glue."
  value       = "https://glue.${local.region}.amazonaws.com/iceberg"
}

output "athena_workgroup" {
  value = aws_athena_workgroup.lakehouse.name
}

output "analyst_role_arn" {
  description = "Read-only role for querying the lakehouse through Athena."
  value       = aws_iam_role.analyst.arn
}

output "state_machine_arn" {
  value = aws_sfn_state_machine.pipeline.arn
}

output "run_pipeline_command" {
  description = "Start the pipeline."
  value       = "aws stepfunctions start-execution --region ${local.region} --state-machine-arn ${aws_sfn_state_machine.pipeline.arn}"
}

output "sample_query" {
  value = "SELECT * FROM \"${local.athena_catalog}\".\"${local.curated_namespace}\".\"yellow_trips\" LIMIT 10;"
}

output "s3tables_catalog_generation" {
  description = "Changes whenever the s3tablescatalog is recreated (e.g. an access-mode change). smus/ uses it to re-create its Lake Formation grants."
  value       = terraform_data.catalog_generation.id
}

output "lakeformation_catalog_id" {
  description = "Lake Formation / Glue catalog id of this stack's table bucket."
  value       = local.table_catalog_id
}

output "ecr_repository_url" {
  description = "ECR repository for the jobs image. Push with: container/build.sh <this> <container_image_tag>."
  value       = aws_ecr_repository.jobs.repository_url
}

output "container_image" {
  description = "Image the task definitions run (must be pushed before the pipeline runs)."
  value       = local.container_image
}

output "dbt_artifacts_uri" {
  description = "Where each dbt run uploads manifest.json, run_results.json and dbt.log."
  value       = local.dbt_artifacts_uri
}

output "run_task_commands" {
  description = "Run one job on Fargate outside the pipeline. Edit the command array to pass other args, e.g. [\"load\",\"--months\",\"2025-02\"] or [\"dbt\",\"build\",\"--select\",\"hourly_demand\"]."
  value = {
    for job, cfg in {
      ingest = { td = aws_ecs_task_definition.loader.arn, cmd = ["ingest"] }
      load   = { td = aws_ecs_task_definition.loader.arn, cmd = ["load"] }
      dbt    = { td = aws_ecs_task_definition.dbt.arn, cmd = ["dbt", "build"] }
    } :
    job => join(" ", [
      "aws ecs run-task --region ${local.region} --cluster ${aws_ecs_cluster.jobs.name}",
      "--task-definition ${cfg.td} --launch-type FARGATE",
      "--network-configuration 'awsvpcConfiguration={subnets=[${join(",", local.task_subnet_ids)}],securityGroups=[${aws_security_group.tasks.id}],assignPublicIp=${var.task_assign_public_ip ? "ENABLED" : "DISABLED"}}'",
      "--overrides '${jsonencode({ containerOverrides = [{ name = "app", command = cfg.cmd }] })}'",
    ])
  }
}
