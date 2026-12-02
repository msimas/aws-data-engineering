# Amazon Athena is the serverless SQL engine. It queries S3 Tables natively through the
# federated Glue catalog with no separate catalog registration:
#   SELECT ... FROM "s3tablescatalog/<table-bucket>"."<namespace>"."<table>"
#
# The workgroup uses Athena *managed query results*, so no results bucket or lifecycle rules
# are needed. It enforces its own settings and caps the data scanned per query.
# Also here: the saved queries in sql/ and a read-only analyst role.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

resource "aws_athena_workgroup" "lakehouse" {
  name          = "${var.name}-lakehouse"
  description   = "Workgroup for querying the ${var.athena_catalog} S3 table bucket"
  force_destroy = var.force_destroy

  configuration {
    enforce_workgroup_configuration    = true
    publish_cloudwatch_metrics_enabled = true
    bytes_scanned_cutoff_per_query     = var.bytes_scanned_cutoff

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
  database    = var.namespaces["curated"]

  query = templatefile("${path.module}/sql/${each.key}.sql", {
    catalog   = var.athena_catalog
    curated   = var.namespaces["curated"]
    analytics = var.namespaces["analytics"]
  })
}

# ================================================================ analyst role
# A ready-to-assume role for analysts to query the lakehouse through Athena with read-only access.

data "aws_iam_policy_document" "analyst_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${data.aws_partition.current.partition}:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "analyst" {
  name               = "${var.name}-analyst"
  assume_role_policy = data.aws_iam_policy_document.analyst_assume.json
}

data "aws_iam_policy_document" "analyst" {
  statement {
    sid = "UseWorkgroup"
    actions = [
      "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
      "athena:GetQueryResultsStream", "athena:StopQueryExecution", "athena:GetWorkGroup",
      "athena:ListQueryExecutions", "athena:BatchGetQueryExecution",
      "athena:ListNamedQueries", "athena:GetNamedQuery", "athena:BatchGetNamedQuery",
    ]
    resources = [aws_athena_workgroup.lakehouse.arn]
  }

  statement {
    sid       = "BrowseCatalogs"
    actions   = ["athena:ListWorkGroups", "athena:ListDataCatalogs", "athena:GetDataCatalog", "athena:ListDatabases", "athena:ListTableMetadata", "athena:GetTableMetadata"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadCatalog"
    actions   = var.iam_access.glue_read_actions
    resources = var.iam_access.glue_catalog_arns
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadS3Tables"
    actions   = var.iam_access.s3tables_read_actions
    resources = var.iam_access.table_arns
  }

  dynamic "statement" {
    for_each = var.iam_access.kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt"]
      resources = [var.iam_access.kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "analyst" {
  name   = "athena-read-only"
  role   = aws_iam_role.analyst.id
  policy = data.aws_iam_policy_document.analyst.json
}
