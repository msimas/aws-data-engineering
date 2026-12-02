# Step Functions execution role: run and track the Fargate tasks, run the Athena smoke test.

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
  name               = "${var.name}-pipeline"
  assume_role_policy = data.aws_iam_policy_document.sfn_assume.json
}

data "aws_iam_policy_document" "sfn" {
  # Pipeline steps are Fargate tasks: ecs:runTask.sync. Step Functions tracks each task
  # through a managed EventBridge rule, which it creates on first use.
  statement {
    sid     = "RunJobTasks"
    actions = ["ecs:RunTask"]
    resources = [
      for td in values(var.jobs.task_definitions) :
      "arn:${local.partition}:ecs:${local.region}:${local.account_id}:task-definition/${td.family}:*"
    ]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.jobs.cluster.arn]
    }
  }

  statement {
    sid       = "TrackJobTasks"
    actions   = ["ecs:StopTask", "ecs:DescribeTasks"]
    resources = ["arn:${local.partition}:ecs:${local.region}:${local.account_id}:task/${var.jobs.cluster.name}/*"]
  }

  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = values(var.jobs.role_arns)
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
    resources = [var.athena_workgroup.arn]
  }

  statement {
    sid       = "ReadS3TablesViaCatalog"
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

  statement {
    sid = "Logging"
    actions = [
      "logs:CreateLogDelivery", "logs:GetLogDelivery", "logs:UpdateLogDelivery", "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries", "logs:PutResourcePolicy", "logs:DescribeResourcePolicies", "logs:DescribeLogGroups",
    ]
    resources = ["*"]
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

resource "aws_iam_role_policy" "sfn" {
  name   = "pipeline"
  role   = aws_iam_role.sfn.id
  policy = data.aws_iam_policy_document.sfn.json
}
