# NYC taxi lakehouse: root module. It only wires the modules together; resources live in modules/.
#
#   storage   raw + assets buckets, S3 table bucket, namespaces, taxi_zones table
#   catalog   s3tablescatalog (Glue federated catalog, Lake Formation mode) + every LF grant
#   query     Athena workgroup, saved queries, analyst role
#   jobs      ECS cluster, Fargate task definitions (ingest/load, dbt) + their roles
#
# The ECR repository for the jobs image is NOT here: the bootstrap stack (bootstrap/) owns it, so
# an image can be pushed before this stack is applied. This stack looks it up by name.
#   pipeline  Step Functions: ingest -> load -> dbt -> Athena smoke test, optional schedule

locals {
  name = "${var.project_name}-${var.environment}"

  # Medallion layout inside the table bucket:
  #   raw (S3 general purpose, immutable source files) -> curated (cleaned, typed; loader task)
  #   -> analytics + marts (aggregates; dbt)
  namespaces = {
    curated   = "curated"
    analytics = "analytics"
    marts     = "marts"
  }

  # Lake Formation grants per principal and namespace (database perms / all-tables perms).
  read_all = {
    databases = { for ns in keys(local.namespaces) : ns => ["DESCRIBE"] }
    tables    = { for ns in keys(local.namespaces) : ns => ["SELECT", "DESCRIBE"] }
  }
}

# Created by bootstrap/. Fails at plan time with RepositoryNotFoundException if it hasn't been applied.
data "aws_ecr_repository" "jobs" {
  name = coalesce(var.ecr_repository_name, "${local.name}-jobs")
}

module "storage" {
  source = "./modules/storage"

  name                     = local.name
  namespaces               = local.namespaces
  table_bucket_kms_key_arn = var.table_bucket_kms_key_arn
  force_destroy            = var.force_destroy
}

module "catalog" {
  source = "./modules/catalog"

  name                                = local.name
  table_bucket_name                   = module.storage.table_bucket_name
  table_bucket_arn                    = module.storage.table_bucket_arn
  table_bucket_kms_key_arn            = var.table_bucket_kms_key_arn
  manage_s3tables_catalog_integration = var.manage_s3tables_catalog_integration
  namespaces                          = module.storage.namespaces

  principals = {
    # loader task: owns curated (creates yellow_trips, rewrites taxi_zones)
    loader = {
      arn       = module.jobs.role_arns["loader"]
      databases = { curated = ["ALL"] }
      tables    = { curated = ["ALL"] }
    }
    # dbt task: reads curated, owns analytics + marts (drops and recreates their tables)
    dbt = {
      arn       = module.jobs.role_arns["dbt"]
      databases = { curated = ["DESCRIBE"], analytics = ["ALL"], marts = ["ALL"] }
      tables    = { curated = ["SELECT", "DESCRIBE"], analytics = ["ALL"], marts = ["ALL"] }
    }
    # Step Functions (Athena smoke test) and people: read-only
    pipeline = merge(local.read_all, { arn = module.pipeline.role_arn })
    analyst  = merge(local.read_all, { arn = module.query.analyst_role_arn })
  }
}

module "query" {
  source = "./modules/query"

  name                 = local.name
  athena_catalog       = module.catalog.athena_catalog
  namespaces           = module.storage.namespaces
  iam_access           = module.catalog.iam_access
  bytes_scanned_cutoff = var.athena_bytes_scanned_cutoff
  force_destroy        = var.force_destroy
}

module "jobs" {
  source = "./modules/jobs"

  name                 = local.name
  image_repository_url = data.aws_ecr_repository.jobs.repository_url
  container_image_tag  = var.container_image_tag
  cpu_architecture     = var.task_cpu_architecture
  loader_cpu           = var.loader_task_cpu
  loader_memory        = var.loader_task_memory
  dbt_cpu              = var.dbt_task_cpu
  dbt_memory           = var.dbt_task_memory
  subnet_ids           = var.task_subnet_ids
  assign_public_ip     = var.task_assign_public_ip

  raw_bucket        = { id = module.storage.raw_bucket_id, arn = module.storage.raw_bucket_arn }
  assets_bucket     = { id = module.storage.assets_bucket_id, arn = module.storage.assets_bucket_arn }
  taxi_months       = var.taxi_months
  tlc_base_url      = var.tlc_base_url
  table_bucket_name = module.storage.table_bucket_name
  namespaces        = module.storage.namespaces
  athena_catalog    = module.catalog.athena_catalog
  athena_workgroup  = { name = module.query.workgroup_name, arn = module.query.workgroup_arn }
  iam_access        = module.catalog.iam_access
}

module "pipeline" {
  source = "./modules/pipeline"

  name                = local.name
  jobs                = module.jobs
  athena_workgroup    = { name = module.query.workgroup_name, arn = module.query.workgroup_arn }
  smoke_test_table    = "\"${module.catalog.athena_catalog}\".\"${module.storage.namespaces["curated"]}\".\"yellow_trips\""
  iam_access          = module.catalog.iam_access
  schedule_expression = var.pipeline_schedule_expression
}
