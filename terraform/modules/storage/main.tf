# Storage for the lakehouse:
#   raw    - general-purpose bucket with the untouched TLC source files (the replayable "bronze" copy)
#   assets - general-purpose bucket for dbt run artifacts
#   lake   - S3 table bucket (Iceberg) with one namespace per layer, plus the Terraform-owned taxi_zones table

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id
  region     = data.aws_region.current.region

  # General-purpose bucket names are global, so they get the account id + region.
  gp_buckets = {
    raw    = "${var.name}-raw-${local.account_id}-${local.region}"
    assets = "${var.name}-assets-${local.account_id}-${local.region}"
  }

  # Table bucket names only need to be unique within the account + region.
  table_bucket_name = "${var.name}-tables"

  # Tables Terraform manages itself; everything else in a namespace was created by the jobs.
  managed_tables = { curated = ["taxi_zones"] }
}

# ================================================================ general-purpose buckets

resource "aws_s3_bucket" "this" {
  for_each = local.gp_buckets

  bucket        = each.value
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_ownership_controls" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_versioning" "raw" {
  bucket = aws_s3_bucket.this["raw"].id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "raw" {
  bucket = aws_s3_bucket.this["raw"].id

  rule {
    id     = "tier-and-expire-old-versions"
    status = "Enabled"
    filter {}

    # Source files are rarely re-read once curated. Let S3 move them between tiers.
    transition {
      days          = 0
      storage_class = "INTELLIGENT_TIERING"
    }

    noncurrent_version_expiration {
      noncurrent_days = 30
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.raw]
}

resource "aws_s3_bucket_lifecycle_configuration" "assets" {
  bucket = aws_s3_bucket.this["assets"].id

  rule {
    id     = "expire-dbt-run-artifacts"
    status = "Enabled"
    filter {
      prefix = "dbt/runs/"
    }
    expiration {
      days = 30
    }
  }
}

data "aws_iam_policy_document" "tls_only" {
  for_each = aws_s3_bucket.this

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [each.value.arn, "${each.value.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "this" {
  for_each = aws_s3_bucket.this
  bucket   = each.value.id
  policy   = data.aws_iam_policy_document.tls_only[each.key].json

  depends_on = [aws_s3_bucket_public_access_block.this]
}

# ================================================================ S3 table bucket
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

resource "aws_s3tables_namespace" "this" {
  for_each = var.namespaces

  namespace        = each.value
  table_bucket_arn = aws_s3tables_table_bucket.lake.arn
}

# Tables created by the jobs (loader: curated.yellow_trips; dbt: analytics.*, marts.*) are not
# in Terraform, and S3 Tables refuses to delete a namespace that still has tables. With
# force_destroy, this deletes them just before their namespace goes. It never runs on apply.
resource "terraform_data" "drop_job_tables" {
  for_each = var.force_destroy ? aws_s3tables_namespace.this : {}

  input = {
    region           = local.region
    table_bucket_arn = aws_s3tables_table_bucket.lake.arn
    namespace        = each.value.namespace
    keep             = join(" ", lookup(local.managed_tables, each.key, []))
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      keep=" ${self.input.keep} "
      for t in $(aws s3tables list-tables --region ${self.input.region} --table-bucket-arn ${self.input.table_bucket_arn} \
                   --namespace ${self.input.namespace} --query 'tables[].name' --output text); do
        [[ "$keep" == *" $t "* ]] && continue
        echo "deleting job-created table ${self.input.namespace}.$t"
        aws s3tables delete-table --region ${self.input.region} --table-bucket-arn ${self.input.table_bucket_arn} \
          --namespace ${self.input.namespace} --name "$t"
      done
    EOT
  }
}

# Two ways to define tables are shown here:
#   1. Declarative (below): a small dimension table whose schema Terraform owns.
#   2. Created by the jobs: curated.yellow_trips (loader, PyIceberg) and analytics.* / marts.*
#      (dbt). They need Iceberg partition specs and sort orders, which this resource does not
#      expose yet.
resource "aws_s3tables_table" "taxi_zones" {
  name             = "taxi_zones"
  namespace        = aws_s3tables_namespace.this["curated"].namespace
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
