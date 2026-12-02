# ---------------------------------------------------------------- storage + catalog

output "raw_bucket" {
  description = "Landing bucket for raw TLC files."
  value       = module.storage.raw_bucket_id
}

output "table_bucket_arn" {
  description = "ARN of the S3 table bucket."
  value       = module.storage.table_bucket_arn
}

output "athena_catalog" {
  description = "Catalog name to use in Athena / the console query editor (and dbt's DBT_TABLE_CATALOG)."
  value       = module.catalog.athena_catalog
}

output "glue_catalog_id" {
  description = "Glue catalog id for Iceberg clients (REST warehouse / glue.id)."
  value       = module.catalog.table_catalog_id
}

output "iceberg_rest_endpoint" {
  description = "Glue Iceberg REST endpoint. Point Spark, PyIceberg, DuckDB or Trino at it with SigV4 signing-name=glue."
  value       = module.catalog.iceberg_rest_endpoint
}

# smus/ reads these two from this stack's state.
output "lakeformation_catalog_id" {
  description = "Lake Formation / Glue catalog id of this stack's table bucket."
  value       = module.catalog.table_catalog_id
}

output "s3tables_catalog_generation" {
  description = "Changes whenever the s3tablescatalog is recreated (e.g. an access-mode change). smus/ uses it to re-create its Lake Formation grants."
  value       = module.catalog.catalog_generation
}

# ---------------------------------------------------------------- query

output "athena_workgroup" {
  value = module.query.workgroup_name
}

output "analyst_role_arn" {
  description = "Read-only role for querying the lakehouse through Athena."
  value       = module.query.analyst_role_arn
}

output "sample_query" {
  value = "SELECT * FROM \"${module.catalog.athena_catalog}\".\"${module.storage.namespaces["curated"]}\".\"yellow_trips\" LIMIT 10;"
}

# ---------------------------------------------------------------- jobs + pipeline

output "ecr_repository_url" {
  description = "ECR repository of the jobs image (owned by bootstrap/). Push with: container/build.sh <this> <tag>."
  value       = data.aws_ecr_repository.jobs.repository_url
}

output "container_image" {
  description = "Image the task definitions run (must be pushed before the pipeline runs)."
  value       = module.jobs.container_image
}

output "dbt_artifacts_uri" {
  description = "Where each dbt run uploads manifest.json, run_results.json and dbt.log."
  value       = module.jobs.dbt_artifacts_uri
}

output "state_machine_arn" {
  value = module.pipeline.state_machine_arn
}

output "run_pipeline_command" {
  description = "Start the pipeline."
  value       = "aws stepfunctions start-execution --region ${var.aws_region} --state-machine-arn ${module.pipeline.state_machine_arn}"
}

output "run_task_commands" {
  description = "Run one job on Fargate outside the pipeline. Edit the command array to pass other args, e.g. [\"load\",\"--months\",\"2025-02\"] or [\"dbt\",\"build\",\"--select\",\"hourly_demand\"]."
  value = {
    for job, cfg in {
      ingest = { td = module.jobs.task_definitions["loader"].arn, cmd = ["ingest"] }
      load   = { td = module.jobs.task_definitions["loader"].arn, cmd = ["load"] }
      dbt    = { td = module.jobs.task_definitions["dbt"].arn, cmd = ["dbt", "build"] }
    } :
    job => join(" ", [
      "aws ecs run-task --region ${var.aws_region} --cluster ${module.jobs.cluster.name}",
      "--task-definition ${cfg.td} --launch-type FARGATE",
      "--network-configuration 'awsvpcConfiguration={subnets=[${join(",", module.jobs.network.subnets)}],securityGroups=[${join(",", module.jobs.network.security_groups)}],assignPublicIp=${module.jobs.network.assign_public_ip ? "ENABLED" : "DISABLED"}}'",
      "--overrides '${jsonencode({ containerOverrides = [{ name = module.jobs.container_name, command = cfg.cmd }] })}'",
    ])
  }
}
