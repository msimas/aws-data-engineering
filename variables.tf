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

# ---------------------------------------------------------------- Glue

variable "glue_version" {
  description = "Glue version for the Spark job. 6.0 = Spark 4.1 / Iceberg 1.11 (GA Aug 2026, ~30% cheaper than 5.x)."
  type        = string
  default     = "6.0"
}

variable "glue_worker_type" {
  description = "Glue Spark worker type."
  type        = string
  default     = "G.1X"
}

variable "glue_number_of_workers" {
  description = "Number of Glue Spark workers. 2 is plenty for a few months of yellow-taxi data."
  type        = number
  default     = 2
}

variable "glue_execution_class" {
  description = "STANDARD or FLEX. FLEX runs on spare capacity at a lower price, which suits batch jobs that are not time-critical."
  type        = string
  default     = "STANDARD"

  validation {
    condition     = contains(["STANDARD", "FLEX"], var.glue_execution_class)
    error_message = "glue_execution_class must be STANDARD or FLEX."
  }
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
