variable "name" {
  description = "Resource name prefix, e.g. nyctaxi-lake-dev."
  type        = string
}

variable "athena_catalog" {
  description = "Catalog name for the table bucket: s3tablescatalog/<table-bucket>."
  type        = string
}

variable "namespaces" {
  description = "Namespace names keyed by logical name (curated, analytics, ...), substituted into sql/*.sql."
  type        = map(string)
}

variable "iam_access" {
  description = "The catalog module's iam_access output."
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

variable "bytes_scanned_cutoff" {
  description = "Per-query data-scanned guardrail for the workgroup, in bytes."
  type        = number
  default     = 10737418240 # 10 GiB
}

variable "force_destroy" {
  type    = bool
  default = false
}
