variable "name" {
  description = "Resource name prefix, e.g. nyctaxi-lake-dev."
  type        = string
}

variable "container_image_tag" {
  description = "Tag of the jobs image in this module's ECR repo (built and pushed outside Terraform)."
  type        = string
}

variable "cpu_architecture" {
  description = "X86_64 or ARM64. Must match the image's platform."
  type        = string
  default     = "X86_64"
}

variable "loader_cpu" {
  type    = number
  default = 2048
}

variable "loader_memory" {
  type    = number
  default = 8192
}

variable "dbt_cpu" {
  type    = number
  default = 1024
}

variable "dbt_memory" {
  type    = number
  default = 2048
}

variable "subnet_ids" {
  description = "Subnets for the tasks. Null = the default VPC's default subnets."
  type        = list(string)
  default     = null
}

variable "assign_public_ip" {
  type    = bool
  default = true
}

# ---------------------------------------------------------------- what the jobs work on

variable "raw_bucket" {
  type = object({ id = string, arn = string })
}

variable "assets_bucket" {
  description = "Bucket for dbt run artifacts (written under dbt/runs/)."
  type        = object({ id = string, arn = string })
}

variable "taxi_months" {
  type = list(string)
}

variable "tlc_base_url" {
  type = string
}

variable "table_bucket_name" {
  type = string
}

variable "namespaces" {
  description = "Namespace names keyed by logical name; needs curated and marts."
  type        = map(string)
}

variable "athena_catalog" {
  type = string
}

variable "athena_workgroup" {
  type = object({ name = string, arn = string })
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

variable "force_destroy" {
  description = "Allow destroy to delete the ECR repository with images in it."
  type        = bool
  default     = false
}
