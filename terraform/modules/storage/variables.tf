variable "name" {
  description = "Resource name prefix, e.g. nyctaxi-lake-dev."
  type        = string
}

variable "namespaces" {
  description = "S3 Tables namespaces to create, keyed by logical name (e.g. curated = \"curated\")."
  type        = map(string)
}

variable "table_bucket_kms_key_arn" {
  description = "Optional KMS key ARN for the table bucket (SSE-KMS). Null = SSE-S3."
  type        = string
  default     = null
}

variable "force_destroy" {
  description = "Allow destroy to delete non-empty buckets, and delete job-created tables before their namespaces."
  type        = bool
  default     = false
}
