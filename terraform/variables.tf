variable "aws_region" {
  description = "AWS region to deploy into. S3 Tables + Glue 6.0 + Athena must all be available there."
  type        = string
  default     = "us-east-1"
}

variable "project_name" {
  description = "Short name used as a prefix for every resource. Lowercase letters, digits and hyphens."
  type        = string
  default     = "nyctaxi-lake"

  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9-]{1,30}[a-z0-9]$", var.project_name))
    error_message = "project_name must be 3-32 chars of lowercase letters, digits and hyphens."
  }
}

variable "environment" {
  description = "Environment label (dev, stage, prod...)."
  type        = string
  default     = "dev"
}

variable "taxi_months" {
  description = "NYC TLC yellow-taxi months (YYYY-MM) to ingest. TLC publishes with roughly a 2-month lag."
  type        = list(string)
  default     = ["2025-01", "2025-02", "2025-03"]

  validation {
    condition     = alltrue([for m in var.taxi_months : can(regex("^20[0-9]{2}-(0[1-9]|1[0-2])$", m))])
    error_message = "Each entry in taxi_months must look like YYYY-MM."
  }
}

variable "tlc_base_url" {
  description = "Base URL of the public NYC TLC trip-record files."
  type        = string
  default     = "https://d37ci6vzurychx.cloudfront.net"
}

# ---------------------------------------------------------------- S3 Tables / catalog

variable "manage_s3tables_catalog_integration" {
  description = <<-EOT
    Create the account+region-wide `s3tablescatalog` federated catalog in the Glue Data Catalog.
    It is a singleton: set this to false if the integration was already enabled (console or another stack),
    or import it with: terraform import 'aws_glue_catalog.s3tables[0]' s3tablescatalog
  EOT
  type        = bool
  default     = true
}

variable "table_bucket_kms_key_arn" {
  description = "Optional KMS key ARN for the table bucket (SSE-KMS). Null = SSE-S3."
  type        = string
  default     = null
}

# ---------------------------------------------------------------- Athena

variable "athena_bytes_scanned_cutoff" {
  description = "Per-query data-scanned guardrail for the Athena workgroup, in bytes."
  type        = number
  default     = 10737418240 # 10 GiB
}

# ---------------------------------------------------------------- Fargate jobs

variable "container_image_tag" {
  description = <<-EOT
    Tag of the jobs image in the bootstrap stack's ECR repo, built and pushed with container/build.sh
    or CI (build.sh defaults to the 12-char git commit). ECS pulls it when a task starts, so it can
    also be pushed after apply, but it must exist before a run.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$", var.container_image_tag))
    error_message = "container_image_tag must be a valid Docker tag."
  }
}

variable "ecr_repository_name" {
  description = "Name of the jobs image repository (created by bootstrap/). Null = <project_name>-<environment>-jobs, the bootstrap default."
  type        = string
  default     = null
}

variable "task_cpu_architecture" {
  description = "X86_64 or ARM64 (Graviton, ~20% cheaper). Must match the image: build with PLATFORM=linux/arm64 for ARM64."
  type        = string
  default     = "X86_64"

  validation {
    condition     = contains(["X86_64", "ARM64"], var.task_cpu_architecture)
    error_message = "task_cpu_architecture must be X86_64 or ARM64."
  }
}

variable "loader_task_cpu" {
  description = "Fargate CPU units for the ingest/load task."
  type        = number
  default     = 2048
}

variable "loader_task_memory" {
  description = "Fargate memory (MiB) for the ingest/load task. One TLC month peaks at a few GB in Arrow."
  type        = number
  default     = 8192
}

variable "dbt_task_cpu" {
  description = "Fargate CPU units for the dbt task. Athena does the heavy lifting, so 0.5-1 vCPU is plenty."
  type        = number
  default     = 1024
}

variable "dbt_task_memory" {
  description = "Fargate memory (MiB) for the dbt task. Must be a valid pairing with dbt_task_cpu."
  type        = number
  default     = 2048
}

variable "task_subnet_ids" {
  description = "Subnets for the Fargate tasks. Null = the default VPC's default subnets (with task_assign_public_ip = true)."
  type        = list(string)
  default     = null
}

variable "task_assign_public_ip" {
  description = "Give tasks a public IP. Set false in private subnets with a NAT gateway (ingest downloads from the internet)."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------- Orchestration

variable "pipeline_schedule_expression" {
  description = "Optional EventBridge Scheduler expression for the pipeline, e.g. \"cron(0 6 5 * ? *)\" (06:00 UTC on the 5th of each month). Null = no schedule."
  type        = string
  default     = null
}

variable "force_destroy" {
  description = "Allow `terraform destroy` to delete non-empty buckets and table buckets. Fine for a sample; set false for real data."
  type        = bool
  default     = true
}
