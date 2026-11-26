# Amazon Athena is the serverless SQL engine. It queries S3 Tables natively through the
# federated Glue catalog with no separate catalog registration:
#   SELECT ... FROM "s3tablescatalog/<table-bucket>"."<namespace>"."<table>"
#
# The workgroup uses Athena *managed query results*, so no results bucket or lifecycle rules
# are needed. It enforces its own settings and caps the data scanned per query.

resource "aws_athena_workgroup" "lakehouse" {
  name          = "${local.name}-lakehouse"
  description   = "Workgroup for querying the ${local.table_bucket_name} S3 table bucket"
  force_destroy = var.force_destroy

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.athena_bytes_scanned_cutoff

    engine_version {
      selected_engine_version = "Athena engine version 3"
    }

    managed_query_results_configuration {
      enabled = true
    }
  }
}

locals {
  named_queries = {
    "01-row-counts-by-month"     = "Sanity check: trips per month in curated.yellow_trips"
    "02-busiest-pickup-zones"    = "Top 15 pickup zones by trip volume, joined to the zone dimension"
    "03-hourly-demand-and-fares" = "Trips, average fare and tip % by hour of day and weekday/weekend"
    "04-tips-by-payment-type"    = "Tip behaviour by payment type"
    "05-airport-trips"           = "JFK / LaGuardia / Newark trips from the gold table"
    "06-iceberg-snapshots"       = "Iceberg metadata: table snapshots (time-travel source)"
    "07-time-travel"             = "Iceberg time travel: row count as of one hour ago"
    "08-congestion-pricing-2025" = "Manhattan CBD congestion fee impact (2025+ data)"
  }
}

resource "aws_athena_named_query" "this" {
  for_each = local.named_queries

  name        = each.key
  description = each.value
  workgroup   = aws_athena_workgroup.lakehouse.id
  database    = local.curated_namespace

  query = templatefile("${path.module}/sql/${each.key}.sql", {
    catalog   = local.athena_catalog
    curated   = local.curated_namespace
    analytics = local.analytics_namespace
  })
}
