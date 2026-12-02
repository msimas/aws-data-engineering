# Batch jobs on ECS Fargate, all from ONE container image (../../../container):
#
#   lakehouse ingest   TLC public files -> raw bucket                    (loader task definition)
#   lakehouse load     raw bucket -> curated.* Iceberg (PyIceberg)       (loader task definition)
#   lakehouse dbt ...  curated.* -> analytics.*, marts.* (dbt-athena)    (dbt task definition)
#
# Two task definitions share the image but get different roles (least privilege) and sizes.
# The image is built and pushed OUTSIDE Terraform (container/build.sh or CI). Terraform only
# references it by var.container_image_tag; ECS pulls it when a task starts, so the tag may be
# pushed after `terraform apply`, as long as it exists before the pipeline runs.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  container_image   = "${aws_ecr_repository.jobs.repository_url}:${var.container_image_tag}"
  dbt_artifacts_uri = "s3://${var.assets_bucket.id}/dbt/runs"

  log_config = {
    logDriver = "awslogs"
    options = {
      awslogs-group         = aws_cloudwatch_log_group.tasks.name
      awslogs-region        = local.region
      awslogs-stream-prefix = "jobs"
    }
  }
}

# ---------------------------------------------------------------- image registry

resource "aws_ecr_repository" "jobs" {
  name                 = "${var.name}-jobs"
  image_tag_mutability = "MUTABLE" # build.sh tags uncommitted builds "<sha>-dirty" and may re-push them
  force_delete         = var.force_destroy

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "jobs" {
  repository = aws_ecr_repository.jobs.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the 20 most recent images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 20 }
      action       = { type = "expire" }
    }]
  })
}

# ---------------------------------------------------------------- networking
# The tasks only make outbound HTTPS calls (ECR, S3, Glue, Athena, Lake Formation, Logs and
# the public TLC CloudFront distribution). Default: the account's default VPC with a public IP.
# For private subnets pass subnet_ids + assign_public_ip = false and provide a NAT gateway
# (ingest needs the internet; the other steps could use VPC endpoints).

data "aws_vpc" "default" {
  count   = var.subnet_ids == null ? 1 : 0
  default = true
}

data "aws_subnets" "default" {
  count = var.subnet_ids == null ? 1 : 0
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.default[0].id]
  }
  filter {
    name   = "default-for-az"
    values = ["true"]
  }
}

locals {
  subnet_ids = var.subnet_ids == null ? sort(data.aws_subnets.default[0].ids) : var.subnet_ids
}

data "aws_subnet" "first" {
  id = local.subnet_ids[0]
}

resource "aws_security_group" "tasks" {
  name        = "${var.name}-jobs"
  description = "Lakehouse Fargate jobs: egress only"
  vpc_id      = data.aws_subnet.first.vpc_id

  egress {
    description = "HTTPS to AWS APIs, ECR and the TLC download site"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# ---------------------------------------------------------------- cluster + logs

resource "aws_ecs_cluster" "jobs" {
  name = "${var.name}-jobs"

  setting {
    name  = "containerInsights"
    value = "disabled" # short batch tasks; enable ("enhanced") for per-task metrics
  }
}

resource "aws_cloudwatch_log_group" "tasks" {
  name              = "/ecs/${var.name}-jobs"
  retention_in_days = 30
}

# ---------------------------------------------------------------- task definitions

# ingest + load: PyArrow + PyIceberg, one month in memory at a time (~1-3 GB peak per month).
resource "aws_ecs_task_definition" "loader" {
  family                   = "${var.name}-loader"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.loader_cpu
  memory                   = var.loader_memory
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.loader_task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "app"
    image     = local.container_image
    essential = true
    command   = ["load"] # the pipeline overrides this per step (ingest / load)
    environment = [
      { name = "AWS_REGION", value = local.region },
      { name = "AWS_ACCOUNT_ID", value = local.account_id },
      { name = "RAW_BUCKET", value = var.raw_bucket.id },
      { name = "TAXI_MONTHS", value = join(",", var.taxi_months) },
      { name = "TLC_BASE_URL", value = var.tlc_base_url },
      { name = "TABLE_BUCKET", value = var.table_bucket_name },
      { name = "CURATED_NAMESPACE", value = var.namespaces["curated"] },
    ]
    logConfiguration = local.log_config
  }])
}

# dbt: Athena does the compute, so the container is small.
resource "aws_ecs_task_definition" "dbt" {
  family                   = "${var.name}-dbt"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.dbt_cpu
  memory                   = var.dbt_memory
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.dbt_task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "app"
    image     = local.container_image
    essential = true
    command   = ["dbt", "build"]
    environment = [
      { name = "AWS_REGION", value = local.region },
      { name = "AWS_DEFAULT_REGION", value = local.region },
      { name = "DBT_TABLE_CATALOG", value = var.athena_catalog },
      { name = "DBT_SCHEMA", value = var.namespaces["marts"] },
      { name = "DBT_ATHENA_WORKGROUP", value = var.athena_workgroup.name },
      { name = "DBT_ARTIFACTS_URI", value = local.dbt_artifacts_uri },
    ]
    logConfiguration = local.log_config
  }])
}
