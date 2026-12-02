# The S3 Tables <-> Glue Data Catalog integration and its Lake Formation governance.
#
#   1. register S3 Tables (all table buckets in the region) with Lake Formation
#   2. make the Terraform caller an LF admin (append-only, so admins added by SMUS are kept)
#   3. create the federated `s3tablescatalog` in Lake Formation mode
#   4. grant every principal explicit access (grants.tf)
#
# Each table bucket appears as a child catalog `s3tablescatalog/<bucket>`, each namespace as a
# database and each table as a Glue table. Athena, Glue/EMR Spark, Redshift, QuickSight, SageMaker
# Unified Studio and any Iceberg REST client (https://glue.<region>.amazonaws.com/iceberg) then
# see the same tables.
#
# ACCESS MODE: Lake Formation. The catalog is created WITHOUT the IAM_ALLOWED_PRINCIPALS defaults,
# so every principal needs explicit LF grants. SageMaker Unified Studio needs this: project roles
# can only read LF-governed catalogs. The access mode is fixed when the catalog is created;
# changing it means recreating the catalog, which terraform_data.catalog_access_mode triggers.
#
# The catalog is a SINGLETON per account + region and covers EVERY table bucket in the region.

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}
data "aws_region" "current" {}

data "aws_iam_session_context" "caller" {
  arn = data.aws_caller_identity.current.arn
}

locals {
  account_id = data.aws_caller_identity.current.account_id
  partition  = data.aws_partition.current.partition
  region     = data.aws_region.current.region

  catalog_name     = "s3tablescatalog"
  table_catalog_id = "${local.account_id}:${local.catalog_name}/${var.table_bucket_name}" # LF / Glue / Iceberg REST warehouse
  athena_catalog   = "${local.catalog_name}/${var.table_bucket_name}"                     # how Athena and dbt address it
}

# ---------------------------------------------------------------- 1. registration

data "aws_iam_policy_document" "lf_s3tables_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:SetSourceIdentity", "sts:SetContext"]
    principals {
      type        = "Service"
      identifiers = ["lakeformation.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [local.account_id]
    }
  }
}

resource "aws_iam_role" "lf_s3tables" {
  name               = "${var.name}-s3tables-lakeformation"
  description        = "Lets Lake Formation vend credentials for S3 Tables in ${local.region}"
  assume_role_policy = data.aws_iam_policy_document.lf_s3tables_assume.json
}

resource "aws_iam_role_policy_attachment" "lf_s3tables" {
  role       = aws_iam_role.lf_s3tables.name
  policy_arn = "arn:${local.partition}:iam::aws:policy/service-role/AmazonS3TablesLakeFormationServiceRole"
}

resource "aws_lakeformation_resource" "s3tables" {
  arn                    = "arn:${local.partition}:s3tables:${local.region}:${local.account_id}:bucket/*"
  role_arn               = aws_iam_role.lf_s3tables.arn
  with_federation        = true
  with_privileged_access = true

  depends_on = [aws_iam_role_policy_attachment.lf_s3tables]
}

# ---------------------------------------------------------------- 2. caller as LF admin

resource "terraform_data" "lf_admin" {
  input = data.aws_iam_session_context.caller.issuer_arn

  provisioner "local-exec" {
    command = "${path.module}/scripts/lf-add-admin.sh ${local.region} ${self.input}"
  }
  # No destroy step: removing an LF admin can lock out grants others rely on.
}

# ---------------------------------------------------------------- 3. federated catalog

resource "terraform_data" "catalog_access_mode" {
  input = "lakeformation"
}

resource "aws_glue_catalog" "s3tables" {
  count = var.manage_s3tables_catalog_integration ? 1 : 0

  name        = local.catalog_name
  description = "Federated catalog for Amazon S3 Tables (managed by ${var.name}, Lake Formation mode)"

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
