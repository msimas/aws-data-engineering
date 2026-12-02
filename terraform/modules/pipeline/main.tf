# Step Functions orchestrates the pipeline. Every step but the last is a Fargate task from
# the same image (jobs module):
#   IngestRaw (loader: ingest) -> LoadCurated (loader: load) -> TransformDbt (dbt: dbt build)
#   -> SmokeTestQuery (Athena)
# Each task is followed by an explicit exit-code check, so a failed job always fails the run.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region
}

locals {
  task_network_config = {
    AwsvpcConfiguration = {
      Subnets        = var.jobs.network.subnets
      SecurityGroups = var.jobs.network.security_groups
      AssignPublicIp = var.jobs.network.assign_public_ip ? "ENABLED" : "DISABLED"
    }
  }

  # name => task definition, container command, next state
  pipeline_tasks = {
    IngestRaw    = { task_definition = var.jobs.task_definitions["loader"].arn, command = ["ingest"], next = "LoadCurated" }
    LoadCurated  = { task_definition = var.jobs.task_definitions["loader"].arn, command = ["load"], next = "TransformDbt" }
    TransformDbt = { task_definition = var.jobs.task_definitions["dbt"].arn, command = ["dbt", "build"], next = "SmokeTestQuery" }
  }

  pipeline_task_states = merge([
    for name, t in local.pipeline_tasks : {
      (name) = {
        Type     = "Task"
        Resource = "arn:${local.partition}:states:::ecs:runTask.sync"
        Arguments = {
          Cluster              = var.jobs.cluster.arn
          TaskDefinition       = t.task_definition
          LaunchType           = "FARGATE"
          NetworkConfiguration = local.task_network_config
          Overrides = {
            ContainerOverrides = [{ Name = var.jobs.container_name, Command = t.command }]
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
        Cause = "${name} failed; see CloudWatch Logs ${var.jobs.log_group_name} (stream prefix jobs/app)"
      }
    }
  ]...)
}

resource "aws_cloudwatch_log_group" "sfn" {
  name              = "/aws/vendedlogs/states/${var.name}-pipeline"
  retention_in_days = 30
}

resource "aws_sfn_state_machine" "pipeline" {
  name     = "${var.name}-pipeline"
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
          WorkGroup   = var.athena_workgroup.name
          QueryString = "SELECT date_format(pickup_datetime, '%Y-%m') AS month, count(*) AS trips FROM ${var.smoke_test_table} GROUP BY 1 ORDER BY 1"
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
  count = var.schedule_expression == null ? 0 : 1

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
  count              = var.schedule_expression == null ? 0 : 1
  name               = "${var.name}-scheduler"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume[0].json
}

resource "aws_iam_role_policy" "scheduler" {
  count = var.schedule_expression == null ? 0 : 1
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
  count = var.schedule_expression == null ? 0 : 1

  name                         = "${var.name}-pipeline"
  schedule_expression          = var.schedule_expression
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
