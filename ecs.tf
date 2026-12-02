# Batch jobs on ECS Fargate, all from ONE container image (../container):
#
#   lakehouse ingest   TLC public files -> raw bucket                    (loader task definition)
#   lakehouse load     raw bucket -> curated.* Iceberg (PyIceberg)       (loader task definition)
#   lakehouse dbt ...  curated.* -> analytics.*, marts.* (dbt-athena)    (dbt task definition)
#
# Two task definitions share the image but get different roles (least privilege) and sizes.
# The image is built and pushed OUTSIDE Terraform (container/build.sh or CI). Terraform
# only references it by var.container_image_tag; ECS pulls it when a task starts, so the
# tag may be pushed after `terraform apply`, as long as it exists before the pipeline runs.

locals {
  container_image = "${aws_ecr_repository.jobs.repository_url}:${var.container_image_tag}"

  task_network = {
    subnets          = local.task_subnet_ids
    security_groups  = [aws_security_group.tasks.id]
    assign_public_ip = var.task_assign_public_ip
  }

  dbt_artifacts_uri = "s3://${aws_s3_bucket.this["assets"].id}/dbt/runs"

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
  name                 = "${local.name}-jobs"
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
# For private subnets set task_subnet_ids + task_assign_public_ip = false and provide a NAT
# gateway (ingest needs the internet; the other steps can use VPC endpoints).

data "aws_vpc" "default" {
  count   = var.task_subnet_ids == null ? 1 : 0
  default = true
}

data "aws_subnets" "default" {
  count = var.task_subnet_ids == null ? 1 : 0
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
  task_subnet_ids = var.task_subnet_ids == null ? sort(data.aws_subnets.default[0].ids) : var.task_subnet_ids
}

data "aws_subnet" "tasks_first" {
  id = local.task_subnet_ids[0]
}

resource "aws_security_group" "tasks" {
  name        = "${local.name}-jobs"
  description = "Lakehouse Fargate jobs: egress only"
  vpc_id      = data.aws_subnet.tasks_first.vpc_id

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
  name = "${local.name}-jobs"

  setting {
    name  = "containerInsights"
    value = "disabled" # short batch tasks; enable ("enhanced") for per-task metrics
  }
}

resource "aws_cloudwatch_log_group" "tasks" {
  name              = "/ecs/${local.name}-jobs"
  retention_in_days = 30
}

# ---------------------------------------------------------------- task definitions

# ingest + load: PyArrow + PyIceberg, one month in memory at a time (~1-3 GB peak per month).
resource "aws_ecs_task_definition" "loader" {
  family                   = "${local.name}-loader"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.loader_task_cpu
  memory                   = var.loader_task_memory
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.loader_task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.task_cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "app"
    image     = local.container_image
    essential = true
    command   = ["load"] # the pipeline overrides this per step (ingest / load)
    environment = [
      { name = "AWS_REGION", value = local.region },
      { name = "AWS_ACCOUNT_ID", value = local.account_id },
      { name = "RAW_BUCKET", value = aws_s3_bucket.this["raw"].id },
      { name = "TAXI_MONTHS", value = join(",", var.taxi_months) },
      { name = "TLC_BASE_URL", value = var.tlc_base_url },
      { name = "TABLE_BUCKET", value = local.table_bucket_name },
      { name = "CURATED_NAMESPACE", value = local.curated_namespace },
    ]
    logConfiguration = local.log_config
  }])
}

# dbt: Athena does the compute, so the container is small.
resource "aws_ecs_task_definition" "dbt" {
  family                   = "${local.name}-dbt"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.dbt_task_cpu
  memory                   = var.dbt_task_memory
  execution_role_arn       = aws_iam_role.task_execution.arn
  task_role_arn            = aws_iam_role.dbt_task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.task_cpu_architecture
  }

  container_definitions = jsonencode([{
    name      = "app"
    image     = local.container_image
    essential = true
    command   = ["dbt", "build"]
    environment = [
      { name = "AWS_REGION", value = local.region },
      { name = "AWS_DEFAULT_REGION", value = local.region },
      { name = "DBT_TABLE_CATALOG", value = local.athena_catalog },
      { name = "DBT_SCHEMA", value = local.marts_namespace },
      { name = "DBT_ATHENA_WORKGROUP", value = aws_athena_workgroup.lakehouse.name },
      { name = "DBT_ARTIFACTS_URI", value = local.dbt_artifacts_uri },
    ]
    logConfiguration = local.log_config
  }])
}

# ---------------------------------------------------------------- IAM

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
  name               = "${local.name}-task-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "task_execution" {
  role       = aws_iam_role.task_execution.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# ---- loader: raw bucket read/write, curated tables write (LF grants in lakeformation.tf)

resource "aws_iam_role" "loader_task" {
  name               = "${local.name}-loader"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

data "aws_iam_policy_document" "loader_task" {
  statement {
    sid       = "RawBucket"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetBucketLocation", "s3:AbortMultipartUpload"]
    resources = [aws_s3_bucket.this["raw"].arn, "${aws_s3_bucket.this["raw"].arn}/*"]
  }

  # PyIceberg talks to the Glue Iceberg REST endpoint, which authorizes with these Glue actions.
  statement {
    sid       = "GlueCatalogForS3Tables"
    actions   = concat(local.glue_read_actions, ["glue:CreateTable", "glue:UpdateTable"])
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
    resources = ["*"]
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

resource "aws_iam_role_policy" "loader_task" {
  name   = "ingest-load"
  role   = aws_iam_role.loader_task.id
  policy = data.aws_iam_policy_document.loader_task.json
}

# ---- dbt: Athena + catalog DDL; LF grants read curated and own analytics + marts

resource "aws_iam_role" "dbt_task" {
  name               = "${local.name}-dbt"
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
    resources = [aws_athena_workgroup.lakehouse.arn]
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
    actions = concat(local.glue_read_actions, [
      "glue:CreateTable", "glue:UpdateTable", "glue:DeleteTable",
      "glue:GetPartitions", "glue:BatchGetPartition",
    ])
    resources = local.glue_s3tables_arns
  }

  statement {
    sid       = "S3TablesReadWrite"
    actions   = concat(local.s3tables_read_actions, local.s3tables_write_actions, ["s3tables:DeleteTable"])
    resources = [local.table_bucket_arn, "${local.table_bucket_arn}/table/*"]
  }

  statement {
    sid       = "LakeFormationCredentialVending"
    actions   = ["lakeformation:GetDataAccess"]
    resources = ["*"]
  }

  statement {
    sid       = "WriteRunArtifacts"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.this["assets"].arn}/dbt/runs/*"]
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

resource "aws_iam_role_policy" "dbt_task" {
  name   = "dbt-athena-s3tables"
  role   = aws_iam_role.dbt_task.id
  policy = data.aws_iam_policy_document.dbt_task.json
}
