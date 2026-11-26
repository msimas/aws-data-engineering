locals {
  scripts_prefix = "s3://${aws_s3_bucket.this["assets"].id}/glue/scripts"

  common_job_args = {
    "--enable-metrics"                   = "true"
    "--enable-observability-metrics"     = "true"
    "--enable-continuous-cloudwatch-log" = "true"
    "--job-language"                     = "python"
    "--TempDir"                          = "s3://${aws_s3_bucket.this["assets"].id}/tmp/"
  }
}

resource "aws_cloudwatch_log_group" "glue" {
  name              = "/aws-glue/${local.name}"
  retention_in_days = 30
}

# ---------------------------------------------------------------- 1. Ingest (bronze)
# A small Python shell job (1/16 DPU) that streams the public TLC files into the raw bucket.
# Spark is not needed to copy a handful of HTTP files.
resource "aws_glue_job" "ingest_raw" {
  name         = "${local.name}-ingest-raw"
  description  = "Download NYC TLC yellow-taxi parquet + zone lookup into the raw landing bucket"
  role_arn     = aws_iam_role.glue_job.arn
  glue_version = "3.0" # current runtime for Python shell jobs
  max_capacity = 0.0625
  timeout      = 30
  max_retries  = 1

  command {
    name            = "pythonshell"
    python_version  = "3.9"
    script_location = "${local.scripts_prefix}/ingest_raw.py"
  }

  default_arguments = merge(local.common_job_args, {
    "--continuous-log-logGroup" = aws_cloudwatch_log_group.glue.name
    "--raw_bucket"              = aws_s3_bucket.this["raw"].id
    "--months"                  = join(",", var.taxi_months)
    "--base_url"                = var.tlc_base_url
    "--force"                   = "false"
  })

  depends_on = [aws_s3_object.glue_scripts]
}

# ---------------------------------------------------------------- 2. Transform + load (silver/gold)
# A Glue 6.0 Spark job that writes Iceberg tables into the S3 table bucket through the
# Glue Iceberg REST endpoint (see the catalog config at the top of the script).
resource "aws_glue_job" "load_curated" {
  name              = "${local.name}-load-curated"
  description       = "Clean + type raw TLC data and write Iceberg tables to S3 Tables (curated + analytics)"
  role_arn          = aws_iam_role.glue_job.arn
  glue_version      = var.glue_version
  worker_type       = var.glue_worker_type
  number_of_workers = var.glue_number_of_workers
  execution_class   = var.glue_execution_class
  timeout           = 60
  max_retries       = 0

  command {
    name            = "glueetl"
    python_version  = "3"
    script_location = "${local.scripts_prefix}/load_curated.py"
  }

  default_arguments = merge(local.common_job_args, {
    "--continuous-log-logGroup" = aws_cloudwatch_log_group.glue.name
    "--datalake-formats"        = "iceberg"
    "--conf"                    = "spark.sql.extensions=org.apache.iceberg.spark.extensions.IcebergSparkSessionExtensions"
    "--enable-spark-ui"         = "true"
    "--spark-event-logs-path"   = "s3://${aws_s3_bucket.this["assets"].id}/sparkui/"
    "--job-bookmark-option"     = "job-bookmark-disable" # idempotency comes from partition overwrites
    "--raw_bucket"              = aws_s3_bucket.this["raw"].id
    "--months"                  = join(",", var.taxi_months)
    "--table_bucket"            = local.table_bucket_name
    "--curated_namespace"       = local.curated_namespace
    "--analytics_namespace"     = local.analytics_namespace
    "--aws_region"              = local.region
    "--account_id"              = local.account_id
  })

  depends_on = [
    aws_s3_object.glue_scripts,
    aws_glue_catalog.s3tables,
    aws_s3tables_table.taxi_zones,
  ]
}
