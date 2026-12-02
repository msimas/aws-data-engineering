# Amazon S3 Tables: a purpose-built bucket type for Apache Iceberg. AWS runs compaction,
# snapshot expiry and unreferenced-file cleanup, so no OPTIMIZE/VACUUM jobs are needed.

resource "aws_s3tables_table_bucket" "lake" {
  name          = local.table_bucket_name
  force_destroy = var.force_destroy

  encryption_configuration = var.table_bucket_kms_key_arn == null ? {
    sse_algorithm = "AES256"
    kms_key_arn   = null
    } : {
    sse_algorithm = "aws:kms"
    kms_key_arn   = var.table_bucket_kms_key_arn
  }

  maintenance_configuration = {
    iceberg_unreferenced_file_removal = {
      status = "enabled"
      settings = {
        unreferenced_days = 3
        non_current_days  = 10
      }
    }
  }
}

resource "aws_s3tables_namespace" "curated" {
  namespace        = local.curated_namespace
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn
}

resource "aws_s3tables_namespace" "analytics" {
  namespace        = local.analytics_namespace
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn
}

# dbt owns every table in here and in analytics (it drops and recreates them on each run).
resource "aws_s3tables_namespace" "marts" {
  namespace        = local.marts_namespace
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn
}

# Two ways to define tables are shown here:
#   1. Declarative (below): a small dimension table whose schema Terraform owns.
#   2. Created by the jobs: `curated.yellow_trips` (loader, PyIceberg) and `analytics.*` /
#      `marts.*` (dbt). They need Iceberg partition specs and sort orders, which this resource
#      does not expose yet.
resource "aws_s3tables_table" "taxi_zones" {
  name             = "taxi_zones"
  namespace        = aws_s3tables_namespace.curated.namespace
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn
  format           = "ICEBERG"

  metadata {
    iceberg {
      schema {
        field {
          name     = "location_id"
          type     = "int"
          required = true
        }
        field {
          name = "borough"
          type = "string"
        }
        field {
          name = "zone"
          type = "string"
        }
        field {
          name = "service_zone"
          type = "string"
        }
      }
    }
  }

  maintenance_configuration = {
    iceberg_compaction = {
      status = "enabled"
      settings = {
        target_file_size_mb = 128
      }
    }
    iceberg_snapshot_management = {
      status = "enabled"
      settings = {
        max_snapshot_age_hours = 168
        min_snapshots_to_keep  = 3
      }
    }
  }
}
