variable "name" {
  description = "Resource name prefix, e.g. nyctaxi-lake-dev."
  type        = string
}

variable "table_bucket_name" {
  type = string
}

variable "table_bucket_arn" {
  type = string
}

variable "table_bucket_kms_key_arn" {
  description = "KMS key of the table bucket, if any. Only used to build the iam_access output."
  type        = string
  default     = null
}

variable "manage_s3tables_catalog_integration" {
  description = "Create the account+region-wide s3tablescatalog. False if it already exists (console or another stack)."
  type        = bool
  default     = true
}

variable "namespaces" {
  description = "Namespace names keyed by logical name (pass the storage module's output so grants wait for the namespaces)."
  type        = map(string)
}

variable "principals" {
  description = <<-EOT
    Lake Formation grants, keyed by a short principal name. Every principal gets catalog DESCRIBE.
    databases / tables map a logical namespace (key of var.namespaces) to the permissions on the
    database and on all its tables (wildcard, so tables created later are covered too).
  EOT
  type = map(object({
    arn       = string
    databases = map(list(string))
    tables    = map(list(string))
  }))
}
