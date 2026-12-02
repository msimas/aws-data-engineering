output "table_catalog_id" {
  description = "Lake Formation / Glue catalog id of the table bucket (also the Iceberg REST warehouse)."
  value       = local.table_catalog_id
}

output "athena_catalog" {
  description = "Catalog name for Athena and dbt: s3tablescatalog/<table-bucket>."
  value       = local.athena_catalog
}

output "catalog_generation" {
  description = "Changes whenever the s3tablescatalog is recreated. smus/ uses it to re-create its grants."
  value       = terraform_data.catalog_generation.id
}

output "iceberg_rest_endpoint" {
  value = "https://glue.${local.region}.amazonaws.com/iceberg"
}

# IAM building blocks for any role that reads or writes the table bucket. IAM is the first of
# two gates; the Lake Formation grants above are the second.
output "iam_access" {
  description = "Glue catalog ARNs and Glue / S3 Tables action lists for role policies."
  value = {
    table_bucket_arn = var.table_bucket_arn
    table_arns       = [var.table_bucket_arn, "${var.table_bucket_arn}/table/*"]
    kms_key_arn      = var.table_bucket_kms_key_arn

    glue_catalog_arns = [
      "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog",
      "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog/${local.catalog_name}",
      "arn:${local.partition}:glue:${local.region}:${local.account_id}:catalog/${local.catalog_name}/${var.table_bucket_name}",
      "arn:${local.partition}:glue:${local.region}:${local.account_id}:database/${local.catalog_name}/${var.table_bucket_name}/*",
      "arn:${local.partition}:glue:${local.region}:${local.account_id}:table/${local.catalog_name}/${var.table_bucket_name}/*/*",
    ]

    glue_read_actions = ["glue:GetCatalog", "glue:GetCatalogs", "glue:GetDatabase", "glue:GetDatabases", "glue:GetTable", "glue:GetTables"]

    s3tables_read_actions = [
      "s3tables:GetTableBucket", "s3tables:GetNamespace", "s3tables:ListNamespaces", "s3tables:GetTable",
      "s3tables:ListTables", "s3tables:GetTableMetadataLocation", "s3tables:GetTableData",
    ]

    s3tables_write_actions = [
      "s3tables:CreateNamespace", "s3tables:CreateTable", "s3tables:UpdateTableMetadataLocation", "s3tables:PutTableData",
    ]
  }
}
