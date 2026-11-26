# Step Functions orchestrates the pipeline: ingest -> load -> Athena smoke test.
# It is preferred over Glue Workflows because it gives native .sync integrations, retries,
# visual run history and easy fan-out later on.

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/vendedlogs/states/${local.name}-pipeline"
  retention_in_days = 30
}

resource "aws_sfn_state_machine" "pipeline" {
  name     = "${local.name}-pipeline"
  role_arn = aws_iam_role.sfn.arn
  type     = "STANDARD"

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.sfn.arn}:*"
    include_execution_data = true
    level                  = "ERROR"
  }

  definition = jsonencode({
    Comment       = "NYC taxi lakehouse: raw ingest -> S3 Tables (Iceberg) -> Athena check"
    QueryLanguage = "JSONata"
    StartAt       = "IngestRaw"
    States = {
      IngestRaw = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::glue:startJobRun.sync"
        Arguments = {
          JobName = aws_glue_job.ingest_raw.name
        }
        Retry = [{
          ErrorEquals     = ["Glue.AWSGlueException", "Glue.ConcurrentRunsExceededException"]
          IntervalSeconds = 30
          MaxAttempts     = 2
          BackoffRate     = 2
        }]
        Next = "LoadCurated"
      }

      LoadCurated = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::glue:startJobRun.sync"
        Arguments = {
          JobName = aws_glue_job.load_curated.name
        }
        Next = "SmokeTestQuery"
      }

      SmokeTestQuery = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::athena:startQueryExecution.sync"
        Arguments = {
          WorkGroup   = aws_athena_workgroup.lakehouse.name
          QueryString = "SELECT date_format(pickup_datetime, '%Y-%m') AS month, count(*) AS trips FROM \"${local.athena_catalog}\".\"${local.curated_namespace}\".\"yellow_trips\" GROUP BY 1 ORDER BY 1"
        }
        Output = {
          queryExecutionId = "{% $states.result.QueryExecution.QueryExecutionId %}"
          state            = "{% $states.result.QueryExecution.Status.State %}"
          dataScannedBytes = "{% $states.result.QueryExecution.Statistics.DataScannedInBytes %}"
        }
        End = true
      }
    }
  })
}

# ---------------------------------------------------------------- optional schedule

data "aws_iam_policy_document" "scheduler_assume" {
  count = var.pipeline_schedule_expression == null ? 0 : 1

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  count              = var.pipeline_schedule_expression == null ? 0 : 1
  name               = "${local.name}-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume[0].json
}

resource "aws_iam_role_policy" "scheduler" {
  count = var.pipeline_schedule_expression == null ? 0 : 1
  name  = "start-pipeline"
  role  = aws_iam_role.scheduler[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "states:StartExecution"
      Resource = aws_sfn_state_machine.pipeline.arn
    }]
  })
}

resource "aws_scheduler_schedule" "pipeline" {
  count = var.pipeline_schedule_expression == null ? 0 : 1

  name                         = "${local.name}-pipeline"
  schedule_expression          = var.pipeline_schedule_expression
  schedule_expression_timezone = "UTC"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_sfn_state_machine.pipeline.arn
    role_arn = aws_iam_role.scheduler[0].arn
    input    = jsonencode({})
  }
}
