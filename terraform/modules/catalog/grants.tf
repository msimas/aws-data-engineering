# Explicit Lake Formation grants for every principal (var.principals), at three levels:
# catalog (DESCRIBE), database, and all tables in a database (wildcard, includes future tables).
#
# Grants don't survive a catalog recreate, so they are replaced with it (replace_triggered_by
# can only reference resources in the same module, which is why the grants live here).

locals {
  db_grants = merge([
    for p, cfg in var.principals : {
      for ns, perms in cfg.databases : "${p}/${ns}" => { principal = cfg.arn, namespace = ns, permissions = perms }
    }
  ]...)

  table_grants = merge([
    for p, cfg in var.principals : {
      for ns, perms in cfg.tables : "${p}/${ns}" => { principal = cfg.arn, namespace = ns, permissions = perms }
    }
  ]...)
}

# Catalog-level DESCRIBE. aws_lakeformation_permissions puts a nested catalog id in the
# top-level CatalogId, which the API rejects, so the CLI makes this call (it is idempotent).
resource "terraform_data" "catalog_describe" {
  for_each = var.principals

  input = {
    region     = local.region
    account_id = local.account_id
    principal  = each.value.arn
    catalog    = local.table_catalog_id
  }

  # Right after the federated catalog is created, Lake Formation can reject grants on it for a
  # short while with "AccessDeniedException: Insufficient Glue permissions to access catalog"
  # (or EntityNotFoundException), even for an LF admin. Retry those with backoff (~2.5 min max);
  # fail immediately on anything else.
  provisioner "local-exec" {
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      for attempt in 1 2 3 4 5 6 7 8; do
        if out=$(aws lakeformation grant-permissions --region ${self.input.region} --catalog-id ${self.input.account_id} \
              --principal DataLakePrincipalIdentifier=${self.input.principal} \
              --resource '{"Catalog":{"Id":"${self.input.catalog}"}}' --permissions DESCRIBE 2>&1); then
          exit 0
        fi
        case "$out" in
          *"Insufficient Glue permissions"*|*EntityNotFoundException*)
            echo "catalog not visible to Lake Formation yet (attempt $attempt), retrying in $((attempt * 5))s" >&2
            sleep $((attempt * 5)) ;;
          *) echo "$out" >&2; exit 1 ;;
        esac
      done
      echo "$out" >&2
      exit 1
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

resource "aws_lakeformation_permissions" "database" {
  for_each = local.db_grants

  principal   = each.value.principal
  permissions = each.value.permissions

  database {
    catalog_id = local.table_catalog_id
    name       = var.namespaces[each.value.namespace]
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}

resource "aws_lakeformation_permissions" "tables" {
  for_each = local.table_grants

  principal   = each.value.principal
  permissions = each.value.permissions

  table {
    catalog_id    = local.table_catalog_id
    database_name = var.namespaces[each.value.namespace]
    wildcard      = true
  }

  lifecycle {
    replace_triggered_by = [aws_glue_catalog.s3tables]
  }
  depends_on = [terraform_data.catalog_describe]
}
