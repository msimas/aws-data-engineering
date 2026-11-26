locals {
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn

  # Glue Data Catalog ARNs for this table bucket inside the federated s3tablescatalog
  glue_s3tables_arns = [
    "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog",
    "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog/${local.s3tables_catalog_name}",
    "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog/${local.s3tables_catalog_name}/${local.table_bucket_name}",
    "arn:${local.partition}:glue:${local.region}:${local.account_id}:database/${local.s3tables_catalog_name}/${local.table_bucket_name}/*",
    "arn:${local.partition}:glue:${local.region}:${local.account_id}:table/${local.s3tables_catalog_name}/${local.table_bucket_name}/*/*",
  ]

  glue_read_actions = ["glue:GetCatalog", "glue:GetCatalogs", "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables"]

  # Since smus/ registers S3 Tables with Lake Formation, Athena reads table data through LF
  # credential vending, so every Athena-side principal also needs lakeformation:GetDataAccess
  # (granted separately below). The tables keep IAM_ALLOWED_PRINCIPALS, so IAM still governs who
  # may read them.
  s3tables_read_actions = [
    "s3tables:GetTableBucket",
    "s3tables:GetNamespace",
    "s3tables:ListNamespaces",
    "s3tables:GetTable",
    "s3tables:ListTables",
    "s3tables:GetTableMetadataLocation",
    "s3tables:GetTableData",
  ]

  s3tables_write_actions = [
    "s3tables:CreateNamespace",
    "s3tables:CreateTable",
    "s3tables:UpdateTableMetadataLocation",
    "s3tables:PutTableData",
  ]
}

# ================================================================ Glue job role

data "aws_iam_policy_document" "glue_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["glue.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "glue_job" {
  name               = "${local.name}-glue-job"
  assume_role_policy = data.aws_iam_policy_document.glue_assume.json
}

resource "aws_iam_role_policy_attachment" "glue_service" {
  role       = aws_iam_role.glue_job.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AWSGlueServiceRole"
}

data "aws_iam_policy_document" "glue_job" {
  statement {
    sid     = "RawAndAssetsBuckets"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket", "s3:GetBucketLocation"]
    resources = flatten([
      for b in aws_s3_bucket.this : [b.arn, "${b.arn}/*"]
    ])
  }

  statement {
    sid       = "GlueCatalogForS3Tables"
    actions   = ["glue:GetCatalog", "glue:GetCatalogs", "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables", "glue:CreateTable", "glue:UpdateTable"]
    resources = local.glue_s3tables_arns
  }

  statement {
    sid       = "S3TablesReadWrite"
    actions   = concat(local.s3tables_read_actions, local.s3tables_write_actions)
    resources = [local.table_bucket_arn, "${local.table_bucket_arn}/table/*"]
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"] # needed once S3 Tables is registered with Lake Formation (see smus/)
  }

  dynamic "statement" {
    for_each = var.table_bucket_kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.table_bucket_kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "glue_job" {
  name   = "lakehouse-access"
  role   = aws_iam_role.glue_job.id
  policy = data.aws_iam_policy_document.glue_job.json
}

# ================================================================ Step Functions role

data "aws_iam_policy_document" "sfn_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "sfn" {
  name               = "${local.name}-pipeline"
  assume_role_policy = data.aws_iam_policy_document.sfn_assume.json
}

data "aws_iam_policy_document" "sfn" {
  statement {
    sid     = "RunGlueJobs"
    actions = ["glue:StartJobRun", "glue:GetJobRun", "glue:GetJobRuns", "glue:BatchStopJobRun"]
    resources = [
      aws_glue_job.ingest_raw.arn,
      aws_glue_job.load_curated.arn,
    ]
  }

  # Smoke-test query at the end of the pipeline. Athena runs it with the caller's credentials.
  statement {
    sid       = "RunAthenaQuery"
    actions   = ["athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults", "athena:StopQueryExecution"]
    resources = [aws_athena_workgroup.lakehouse.arn]
  }

  statement {
    sid       = "ReadS3TablesViaCatalog"
    actions   = local.glue_read_actions
    resources = local.glue_s3tables_arns
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadS3Tables"
    actions   = local.s3tables_read_actions
    resources = [local.table_bucket_arn, "${local.table_bucket_arn}/table/*"]
  }

  statement {
    sid = "Logging"
    actions = [
      "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = var.table_bucket_kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt"]
      resources = [var.table_bucket_kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "sfn" {
  name   = "pipeline"
  role   = aws_iam_role.sfn.id
  policy = data.aws_iam_policy_document.sfn.json
}

# ================================================================ Analyst role (Athena)

# A ready-to-assume role for analysts to query the lakehouse through Athena with read-only access.
data "aws_iam_policy_document" "analyst_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "AWS"
      identifiers = ["arn:${local.partition}:iam::${local.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "analyst" {
  name               = "${local.name}-analyst"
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
    actions   = local.glue_read_actions
    resources = local.glue_s3tables_arns
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  statement {
    sid       = "ReadS3Tables"
    actions   = local.s3tables_read_actions
    resources = [local.table_bucket_arn, "${local.table_bucket_arn}/table/*"]
  }

  dynamic "statement" {
    for_each = var.table_bucket_kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt"]
      resources = [var.table_bucket_kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "analyst" {
  name   = "athena-read-only"
  role   = aws_iam_role.analyst.id
  policy = data.aws_iam_policy_document.analyst.json
}
