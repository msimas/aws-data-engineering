# IAM for the Fargate jobs. IAM is the first gate; Lake Formation grants (catalog module) are the second.

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

# Execution role: ECS itself pulls the image and ships logs.
resource "aws_iam_role" "task_execution" {
  name               = "${var.name}-task-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "task_execution" {
  role       = aws_iam_role.task_execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# ---- loader: raw bucket read/write, curated tables write (LF grants: catalog module)

resource "aws_iam_role" "loader_task" {
  name               = "${var.name}-loader"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "loader_task" {
  statement {
    sid       = "RawBucket"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation", "s3:AbortMultipartUpload"]
    resources = [var.raw_bucket.arn, "${var.raw_bucket.arn}/*"]
  }

  # PyIceberg talks to the Glue Iceberg REST endpoint, which authorizes with these Glue actions.
  statement {
    sid       = "GlueCatalogForS3Tables"
    actions   = concat(var.iam_access.glue_read_actions, ["glue:CreateTable", "glue:UpdateTable"])
    resources = var.iam_access.glue_catalog_arns
  }

  statement {
    sid       = "S3TablesReadWrite"
    actions   = concat(var.iam_access.s3tables_read_actions, var.iam_access.s3tables_write_actions)
    resources = var.iam_access.table_arns
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  dynamic "statement" {
    for_each = var.iam_access.kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.iam_access.kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "loader_task" {
  name   = "ingest-load"
  role   = aws_iam_role.loader_task.id
  policy = data.aws_iam_policy_document.loader_task.json
}

# ---- dbt: Athena + catalog DDL; LF grants read curated and own analytics + marts

resource "aws_iam_role" "dbt_task" {
  name               = "${var.name}-dbt"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "dbt_task" {
  statement {
    sid = "UseWorkgroup"
    actions = [
      "athena:StartQueryExecution", "athena:GetQueryExecution", "athena:GetQueryResults",
      "athena:StopQueryExecution", "athena:GetWorkGroup", "athena:BatchGetQueryExecution",
      "athena:GetQueryRuntimeStatistics",
    ]
    resources = [var.athena_workgroup.arn]
  }

  statement {
    sid       = "BrowseCatalogs"
    actions   = ["athena:ListDataCatalogs", "athena:GetDataCatalog", "athena:ListDatabases", "athena:GetDatabase", "athena:ListTableMetadata", "athena:GetTableMetadata"]
    resources = ["*"]
  }

  # Athena runs DDL with the caller's credentials; dbt-athena also drops S3 Tables
  # relations through glue:DeleteTable (Athena DROP can't target a federated sub-catalog).
  statement {
    sid = "GlueCatalogForS3Tables"
    actions = concat(var.iam_access.glue_read_actions, [
      "glue:CreateTable", "glue:UpdateTable", "glue:DeleteTable",
      "glue:GetPartitions", "glue:BatchGetPartition",
    ])
    resources = var.iam_access.glue_catalog_arns
  }

  statement {
    sid       = "S3TablesReadWrite"
    actions   = concat(var.iam_access.s3tables_read_actions, var.iam_access.s3tables_write_actions, ["s3tables:DeleteTable"])
    resources = var.iam_access.table_arns
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  statement {
    sid       = "WriteRunArtifacts"
    actions   = ["s3:PutObject"]
    resources = ["${var.assets_bucket.arn}/dbt/runs/*"]
  }

  dynamic "statement" {
    for_each = var.iam_access.kms_key_arn == null ? [] : [1]
    content {
      sid       = "TableBucketKms"
      actions   = ["kms:Decrypt", "kms:GenerateDataKey"]
      resources = [var.iam_access.kms_key_arn]
    }
  }
}

resource "aws_iam_role_policy" "dbt_task" {
  name   = "dbt-athena-s3tables"
  role   = aws_iam_role.dbt_task.id
  policy = data.aws_iam_policy_document.dbt_task.json
}
