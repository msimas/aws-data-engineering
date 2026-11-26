# Integrates S3 Tables with the AWS Glue Data Catalog. This is the Terraform form of
# `aws glue create-catalog --name s3tablescatalog ...`.
#
# Each table bucket appears as a child catalog `s3tablescatalog/<bucket>`, each namespace
# as a database and each table as a Glue table. Athena, Glue/EMR Spark, Redshift, QuickSight,
# SageMaker Unified Studio and any Iceberg REST client
# (via https://glue.<region>.amazonaws.com/iceberg) then see the same tables.
#
# ACCESS MODE: Lake Formation. The catalog is created WITHOUT the IAM_ALLOWED_PRINCIPALS
# defaults, so every principal needs explicit Lake Formation grants (see lakeformation.tf).
# This is required for SageMaker Unified Studio: project roles can only read LF-governed catalogs.
# The access mode is fixed when the catalog is created. Changing it means recreating the catalog,
# which terraform_data.catalog_access_mode triggers. Table data lives in the table buckets and is
# not affected.
#
# The catalog is a SINGLETON per account + region and covers EVERY table bucket in the region.
# See var.manage_s3tables_catalog_integration.

resource "terraform_data" "catalog_access_mode" {
  input = "lakeformation"
}

resource "aws_glue_catalog" "s3tables" {
  count = var.manage_s3tables_catalog_integration ? 1 : 0

  name        = local.s3tables_catalog_name
  description = "Federated catalog for Amazon S3 Tables (managed by ${local.name}, Lake Formation mode)"

  federated_catalog {
    identifier      = "arn:${local.partition}:s3tables:${local.region}:${local.account_id}:bucket/*"
    connection_name = "aws:s3tables"
  }

  allow_full_table_external_data_access = "True"

  lifecycle {
    replace_triggered_by = [terraform_data.catalog_access_mode]
    prevent_destroy      = false # set to true once other teams share the account
  }

  # Lake Formation must govern the S3 Tables location and the caller must be an LF admin
  # before the catalog is created in LF mode.
  depends_on = [aws_lakeformation_resource.s3tables, terraform_data.lf_admin]
}

# A fresh id every time the catalog is replaced. smus/ re-creates its Lake Formation grants
# when this changes, because grants don't survive a catalog recreate. (The catalog's own
# create_time is NOT reliable for this: Glue kept the original timestamp across a replace.)
resource "terraform_data" "catalog_generation" {
  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
}
