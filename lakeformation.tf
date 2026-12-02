# Lake Formation governance for the S3 Tables lakehouse.
#
#   1. register S3 Tables (all table buckets in the region) with Lake Formation
#   2. make the Terraform caller an LF admin (append-only, so admins added by SMUS are kept)
#   3. grant this stack's roles explicit access, at catalog, database and table level
#
# Table wildcards cover tables created later too (e.g. the ones the loader and dbt create).

locals {
  table_catalog_id = "${local.account_id}:${local.s3tables_catalog_name}/${local.table_bucket_name}"

  # Who writes what: the loader task owns curated, dbt owns analytics + marts. Readers see all.
  dbt_databases = [local.analytics_namespace, local.marts_namespace]
  lf_databases  = [local.curated_namespace, local.analytics_namespace, local.marts_namespace]

  lf_readers = {
    pipeline = aws_iam_role.sfn.arn
    analyst  = aws_iam_role.analyst.arn
  }
}

data "aws_iam_session_context" "caller" {
  arn = data.aws_caller_identity.current.arn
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
  name               = "${local.name}-s3tables-lakeformation"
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

# ---------------------------------------------------------------- 3. grants

# Catalog-level DESCRIBE. aws_lakeformation_permissions puts a nested catalog id in the
# top-level CatalogId, which the API rejects, so the CLI makes this call (it is idempotent).
resource "terraform_data" "catalog_describe" {
  for_each = merge(local.lf_readers, { loader = aws_iam_role.loader_task.arn, dbt = aws_iam_role.dbt_task.arn })

  input = {
    region     = local.region
    account_id = local.account_id
    principal  = each.value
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
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }

  depends_on = [aws_glue_catalog.s3tables]
}

# Loader task (ingest/load): full control of curated (it creates yellow_trips).
resource "aws_lakeformation_permissions" "loader_db" {
  principal   = aws_iam_role.loader_task.arn
  permissions = ["ALL"]

  database {
    catalog_id = local.table_catalog_id
    name       = aws_s3tables_namespace.curated.namespace
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}

resource "aws_lakeformation_permissions" "loader_tables" {
  principal   = aws_iam_role.loader_task.arn
  permissions = ["ALL"]

  table {
    catalog_id    = local.table_catalog_id
    database_name = aws_s3tables_namespace.curated.namespace
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}

# Pipeline (Athena smoke test) and analyst: read-only.
locals {
  reader_db_pairs = {
    for pair in setproduct(keys(local.lf_readers), local.lf_databases) :
    "${pair[0]}/${pair[1]}" => { principal = local.lf_readers[pair[0]], database = pair[1] }
  }
}

resource "aws_lakeformation_permissions" "reader_db" {
  for_each = local.reader_db_pairs

  principal   = each.value.principal
  permissions = ["DESCRIBE"]

  database {
    catalog_id = local.table_catalog_id
    name       = each.value.database
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe, aws_s3tables_namespace.marts]
}

resource "aws_lakeformation_permissions" "reader_tables" {
  for_each = local.reader_db_pairs

  principal   = each.value.principal
  permissions = ["SELECT", "DESCRIBE"]

  table {
    catalog_id    = local.table_catalog_id
    database_name = each.value.database
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe, aws_s3tables_namespace.marts]
}

# dbt task: reads curated, owns analytics + marts (creates, drops and rewrites their tables).
resource "aws_lakeformation_permissions" "dbt_source_db" {
  principal   = aws_iam_role.dbt_task.arn
  permissions = ["DESCRIBE"]

  database {
    catalog_id = local.table_catalog_id
    name       = aws_s3tables_namespace.curated.namespace
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}

resource "aws_lakeformation_permissions" "dbt_source_tables" {
  principal   = aws_iam_role.dbt_task.arn
  permissions = ["SELECT", "DESCRIBE"]

  table {
    catalog_id    = local.table_catalog_id
    database_name = aws_s3tables_namespace.curated.namespace
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}

resource "aws_lakeformation_permissions" "dbt_owned_db" {
  for_each = toset(local.dbt_databases)

  principal   = aws_iam_role.dbt_task.arn
  permissions = ["ALL"]

  database {
    catalog_id = local.table_catalog_id
    name       = each.value
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe, aws_s3tables_namespace.marts]
}

resource "aws_lakeformation_permissions" "dbt_owned_tables" {
  for_each = toset(local.dbt_databases)

  principal   = aws_iam_role.dbt_task.arn
  permissions = ["ALL"]

  table {
    catalog_id    = local.table_catalog_id
    database_name = each.value
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe, aws_s3tables_namespace.marts]
}
