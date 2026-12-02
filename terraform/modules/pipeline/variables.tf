variable "name" {
  description = "Resource name prefix, e.g. nyctaxi-lake-dev."
  type        = string
}

variable "jobs" {
  description = "The jobs module's outputs needed to run tasks."
  type = object({
    cluster          = object({ arn = string, name = string })
    task_definitions = map(object({ arn = string, family = string }))
    container_name   = string
    role_arns        = map(string)
    network          = object({ subnets = list(string), security_groups = list(string), assign_public_ip = bool })
    log_group_name   = string
  })
}

variable "athena_workgroup" {
  type = object({ name = string, arn = string })
}

variable "smoke_test_table" {
  description = "Fully qualified Athena name of the table the final smoke-test query counts by month."
  type        = string
}

variable "iam_access" {
  description = "The catalog module's iam_access output (the smoke test reads through Athena)."
  type = object({
    table_bucket_arn       = string
    table_arns             = list(string)
    kms_key_arn            = string
    glue_catalog_arns      = list(string)
    glue_read_actions      = list(string)
    s3tables_read_actions  = list(string)
    s3tables_write_actions = list(string)
  })
}

variable "schedule_expression" {
  description = "Optional EventBridge Scheduler expression, e.g. \"cron(0 6 5 * ? *)\". Null = no schedule."
  type        = string
  default     = null
}
