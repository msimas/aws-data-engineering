# Lake Formation access to the S3 Tables lakehouse for the SMUS project.
#
# The lakehouse stack (../lakeformation.tf, ../glue_catalog.tf) runs the S3 Tables catalog in
# Lake Formation mode. It owns the LF registration, the LF admin and the grants for its own
# roles. This stack only grants the project's user role read access.
#
# SMUS project roles carry the SageMakerStudioProjectUserRolePermissionsBoundary. Its Glue access
# works only on LF-governed catalogs, and data comes through LF credential vending, so this
# setup needs the catalog in LF mode.

locals {
  table_catalog_id = local.lake.lakeformation_catalog_id
  shared_databases = ["curated", "analytics", "marts"]
}

# Grants are attached to catalog objects. When the lakehouse recreates the catalog (e.g. an
# access-mode change), they vanish, so they are re-created whenever this value changes.
resource "terraform_data" "catalog_generation" {
  input = local.lake.s3tables_catalog_generation
}

# ---------------------------------------------------------------- project user role

# The Tooling environment creates the project's user role as datazone_usr_role_<projectId>_<envId>.
data "aws_iam_roles" "project_user" {
  name_regex = "^datazone_usr_role_${module.project.project_id}_"

  depends_on = [module.project]
}

locals {
  project_user_role_arn = one(data.aws_iam_roles.project_user.arns)
}

# ---------------------------------------------------------------- grants

# The catalog-level grant goes through the CLI because aws_lakeformation_permissions sends the
# nested catalog id as the top-level CatalogId, which the API rejects.
resource "terraform_data" "project_catalog_grant" {
  input = {
    region     = local.region
    account_id = local.account_id
    principal  = local.project_user_role_arn
    catalog    = local.table_catalog_id
  }

  provisioner "local-exec" {
    command = <<-EOT
      aws lakeformation grant-permissions --region ${self.input.region} --catalog-id ${self.input.account_id} \
        --principal DataLakePrincipalIdentifier=${self.input.principal} \
        --resource '{"Catalog":{"Id":"${self.input.catalog}"}}' --permissions DESCRIBE
    EOT
  }

  provisioner "local-exec" {
    when       = destroy
    on_failure = continue
    command    = <<-EOT
      aws lakeformation revoke-permissions --region ${self.input.region} --catalog-id ${self.input.account_id} \
        --principal DataLakePrincipalIdentifier=${self.input.principal} \
        --resource '{"Catalog":{"Id":"${self.input.catalog}"}}' --permissions DESCRIBE
    EOT
  }

  lifecycle {
    replace_triggered_by = [terraform_data.catalog_generation]
  }
}

resource "aws_lakeformation_permissions" "project_db" {
  for_each = toset(local.shared_databases)

  principal   = local.project_user_role_arn
  permissions = ["DESCRIBE"]

  database {
    catalog_id = local.table_catalog_id
    name       = each.value
  }

  lifecycle {
    replace_triggered_by = [terraform_data.catalog_generation]
    # While the catalog was in IAM mode, LF folded IAM_ALLOWED_PRINCIPALS' "ALL" into reads.
    ignore_changes = [permissions]
  }

  depends_on = [terraform_data.project_catalog_grant]
}

resource "aws_lakeformation_permissions" "project_tables" {
  for_each = toset(local.shared_databases)

  principal   = local.project_user_role_arn
  permissions = ["SELECT", "DESCRIBE"]

  table {
    catalog_id    = local.table_catalog_id
    database_name = each.value
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [terraform_data.catalog_generation]
  }

  depends_on = [terraform_data.project_catalog_grant]
}
