# Integrates S3 Tables with the AWS Glue Data Catalog. This is the Terraform form of
# `aws glue create-catalog --name s3tablescatalog ...`.
#
# Each table bucket appears as a child catalog `s3tablescatalog/<bucket>`, each namespace
# as a database and each table as a Glue table. Athena, Glue/EMR Spark, Redshift, QuickSight
# and any Iceberg REST client (via https://glue.<region>.amazonaws.com/iceberg) then see the
# same tables.
#
# Access control uses IAM (the IAM_ALLOWED_PRINCIPALS defaults), so Lake Formation grants are
# not required. Switch to Lake Formation when you need column/row/cell-level security or
# cross-account sharing.
#
# The catalog is a SINGLETON per account + region. See var.manage_s3tables_catalog_integration.

resource "aws_glue_catalog" "s3tables" {
  count = var.manage_s3tables_catalog_integration ? 1 : 0

  name        = local.s3tables_catalog_name
  description = "Federated catalog for Amazon S3 Tables (managed by ${local.name})"

  federated_catalog {
    identifier      = "arn:${local.partition}:s3tables:${local.region}:${local.account_id}:bucket/*"
    connection_name = "aws:s3tables"
  }

  allow_full_table_external_data_access = "True"

  create_database_default_permissions {
    permissions = ["ALL"]
    principal {
      data_lake_principal_identifier = "IAM_ALLOWED_PRINCIPALS"
    }
  }

  create_table_default_permissions {
    permissions = ["ALL"]
    principal {
      data_lake_principal_identifier = "IAM_ALLOWED_PRINCIPALS"
    }
  }

  lifecycle {
    # This catalog covers every table bucket in the region, not only this stack's, so
    # destroying it would cut off other workloads.
    prevent_destroy = false # set to true once other teams share the account
  }
}
