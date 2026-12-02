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

  # S3 Tables is registered with Lake Formation, so table data is read through LF credential
  # vending: every principal also needs lakeformation:GetDataAccess (granted per role) plus
  # explicit LF grants (lakeformation.tf).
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
  # Pipeline steps are Fargate tasks: ecs:runTask.sync. Step Functions tracks each task
  # through a managed EventBridge rule, which it creates on first use.
  statement {
    sid     = "RunJobTasks"
    actions = ["ecs:RunTask"]
    resources = [
      for td in [aws_ecs_task_definition.loader, aws_ecs_task_definition.dbt] :
      "arn:${local.partition}:ecs:${local.region}:${local.account_id}:task-definition/${td.family}:*"
    ]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [aws_ecs_cluster.jobs.arn]
    }
  }

  statement {
    sid       = "TrackJobTasks"
    actions   = ["ecs:StopTask", "ecs:DescribeTasks"]
    resources = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:task/${aws_ecs_cluster.jobs.name}/*"]
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = [aws_iam_role.loader_task.arn, aws_iam_role.dbt_task.arn, aws_iam_role.task_execution.arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  statement {
    sid       = "EcsSyncEventRule"
    actions   = ["events:PutTargets", "events:PutRule", "events:DescribeRule"]
    resources = ["arn:${local.partition}:events:${local.region}:${local.account_id}:rule/StepFunctionsGetEventsForECSTaskRule"]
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
