data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  name = "${var.project_name}-${var.environment}"

  # General-purpose bucket names are global, so they get the account id + region.
  raw_bucket_name    = "${local.name}-raw-${local.account_id}-${local.region}"
  assets_bucket_name = "${local.name}-assets-${local.account_id}-${local.region}"

  # Table bucket names only need to be unique within the account + region.
  table_bucket_name = "${local.name}-tables"

  # Medallion-style layout inside the table bucket.
  #   raw (S3 general purpose, immutable source files) -> curated (cleaned, typed) -> analytics (aggregates)
  #   curated is written by the loader task; analytics and marts by dbt (ecs.tf, container/).
  curated_namespace   = "curated"
  analytics_namespace = "analytics"
  marts_namespace     = "marts"

  # How every engine addresses the table bucket through the Glue Data Catalog.
  s3tables_catalog_name = "s3tablescatalog"
  glue_catalog_id       = "${local.account_id}:${local.s3tables_catalog_name}/${local.table_bucket_name}"
  athena_catalog        = "${local.s3tables_catalog_name}/${local.table_bucket_name}"
}
