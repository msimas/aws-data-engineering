# Step Functions orchestrates the pipeline. Every step but the last is a Fargate task from
# the same image (ecs.tf):
#   IngestRaw (loader: ingest) -> LoadCurated (loader: load) -> TransformDbt (dbt: dbt build)
#   -> SmokeTestQuery (Athena)
# Each task is followed by an explicit exit-code check, so a failed job always fails the run.

locals {
  task_network_config = {
    AwsvpcConfiguration = {
      Subnets        = local.task_network.subnets
      SecurityGroups = local.task_network.security_groups
      AssignPublicIp = local.task_network.assign_public_ip ? "ENABLED" : "DISABLED"
    }
  }

  # name => task definition, container command, next state
  pipeline_tasks = {
    IngestRaw    = { task_definition = aws_ecs_task_definition.loader.arn, command = ["ingest"], next = "LoadCurated" }
    LoadCurated  = { task_definition = aws_ecs_task_definition.loader.arn, command = ["load"], next = "TransformDbt" }
    TransformDbt = { task_definition = aws_ecs_task_definition.dbt.arn, command = ["dbt", "build"], next = "SmokeTestQuery" }
  }

  pipeline_task_states = merge([
    for name, t in local.pipeline_tasks : {
      (name) = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::ecs:runTask.sync"
        Arguments = {
          Cluster              = aws_ecs_cluster.jobs.arn
          TaskDefinition       = t.task_definition
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.task_network_config
          Overrides = {
            ContainerOverrides = [{ Name = "app", Command = t.command }]
          }
        }
        Retry = [{
          # capacity / API hiccups only; job failures are caught by the exit-code check
          ErrorEquals     = ["ECS.AmazonECSException", "ECS.ServerException"]
          IntervalSeconds = 30
          MaxAttempts     = 2
          BackoffRate     = 2
        }]
        Output = {
          taskArn    = "{% $states.result.TaskArn %}"
          exitCode   = "{% $exists($states.result.Containers[0].ExitCode) ? $states.result.Containers[0].ExitCode : -1 %}"
          stopReason = "{% $exists($states.result.StoppedReason) ? $states.result.StoppedReason : '' %}"
        }
        Next = "${name}Succeeded"
      }
      "${name}Succeeded" = {
        Type = "Choice"
        Choices = [{
          Condition = "{% $states.input.exitCode = 0 %}"
          Next      = t.next
        }]
        Default = "${name}Failed"
      }
      "${name}Failed" = {
        Type  = "Fail"
        Error = "TaskExitedNonZero"
        Cause = "${name} failed; see CloudWatch Logs ${aws_cloudwatch_log_group.tasks.name} (stream prefix jobs/app)"
      }
    }
  ]...)
}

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
    Comment       = "NYC taxi lakehouse on Fargate: ingest -> load (Iceberg, S3 Tables) -> dbt -> Athena check"
    QueryLanguage = "JSONata"
    StartAt       = "IngestRaw"
    States = merge(local.pipeline_task_states, {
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
    })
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
