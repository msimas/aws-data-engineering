# NYC Taxi Lakehouse on AWS: S3 Tables + Glue + Athena

A Terraform sample of a serverless lakehouse built on current AWS products (late 2026):

- It ingests the public **NYC TLC yellow-taxi** trip records.
- It stores them as **Apache Iceberg tables in Amazon S3 Tables**.
- It catalogs them in the **AWS Glue Data Catalog**.
- You query them with **Amazon Athena**, or with any Iceberg engine through the Glue Iceberg REST endpoint.

```
             ┌────────────── Step Functions (STANDARD, JSONata) ── optional EventBridge Scheduler ──────────────┐
             │                                                                                                 │
 TLC public  │  ① Glue Python shell          ② Glue 6.0 Spark (Iceberg 1.11, Spark 4.1)        ③ Athena smoke test │
 CloudFront ─┼─▶ ingest_raw  ──▶  S3 raw bucket  ──▶  load_curated  ──▶  S3 TABLE BUCKET  ◀── Athena engine v3    │
 (parquet,   │   (1/16 DPU)       (bronze, versioned,  (clean, type,      ├─ curated.yellow_trips   (managed results)│
  csv)       │                     Intelligent-Tiering) idempotent/month) ├─ curated.taxi_zones                      │
             │                                                          └─ analytics.daily_trip_summary           │
             └─────────────────────────────────────────────────────────────────────────────────────────────────┘
                                                  ▲
                         Glue Data Catalog: federated catalog  s3tablescatalog/<table-bucket>
                         (IAM-based access; Iceberg REST at https://glue.<region>.amazonaws.com/iceberg)
```

## What gets deployed

| File | Resources |
|---|---|
| `s3tables.tf` | Table bucket (SSE-S3 or KMS, unreferenced-file cleanup), namespaces `curated` and `analytics`, Terraform-managed `taxi_zones` table with compaction and snapshot policies |
| `glue_catalog.tf` | `s3tablescatalog` federated catalog, which is the S3 Tables ↔ Glue Data Catalog integration (IAM mode) |
| `s3.tf` | Raw landing bucket and an assets bucket (scripts, temp, Spark UI). Both block public access, enforce TLS only and use bucket-owner ownership |
| `glue_jobs.tf` | `ingest_raw` (Python shell) and `load_curated` (Glue 6.0 Spark, Iceberg) |
| `orchestration.tf` | Step Functions pipeline (ingest → load → Athena check) and an optional schedule |
| `athena.tf` | Workgroup (engine v3, managed query results, a per-query scan cap) and 8 saved queries from `sql/` |
| `iam.tf` | Least-privilege roles for Glue, Step Functions and a read-only **analyst** role |

## Deploy

Prerequisites:
- Terraform ≥ 1.5. Upgrading to the current 1.x release is recommended.
- AWS credentials with admin-level rights in a sandbox account.
- A region where S3 Tables and Glue 6.0 are available. The default is `us-east-1`.

```bash
cp terraform.tfvars.example terraform.tfvars   # adjust as needed
terraform init
terraform plan -out tfplan
terraform apply tfplan

# run the pipeline (~5-10 min for 3 months, ~10M trips)
$(terraform output -raw run_pipeline_command)
```

Then open the Athena console:
1. Choose the workgroup `nyctaxi-lake-dev-lakehouse`.
2. Open the **Saved queries** tab, or run `terraform output -raw sample_query`.

Tables are addressed as:

```sql
SELECT * FROM "s3tablescatalog/nyctaxi-lake-dev-tables"."curated"."yellow_trips" LIMIT 10;
```

> **The catalog integration already exists.** `s3tablescatalog` is one per account and region. If you enabled the
> integration in the console before, set `manage_s3tables_catalog_integration = false`, or adopt it with
> `terraform import 'aws_glue_catalog.s3tables[0]' s3tablescatalog`.

To backfill more months, change `taxi_months` and re-apply. Each run overwrites only the month partitions it
loads, so re-runs are idempotent.

## Design choices and recommendations

**Storage: S3 Tables rather than self-managed Iceberg on S3.**
- AWS runs compaction, snapshot expiry and orphan-file cleanup for you, so there are no OPTIMIZE or VACUUM jobs to schedule.
- Table buckets give higher TPS and table-level IAM policies.
- Two newer features to consider beyond this sample:
  - **Intelligent-Tiering** for table data (Dec 2025).
  - **Replication** across regions and accounts (`aws_s3tables_table_bucket_replication`), for DR or for data-sharing accounts.

**Catalog: Glue federated catalog with IAM-based access.**
- It follows the current AWS default (IAM_ALLOWED_PRINCIPALS), so you need no Lake Formation grants to get started.
- Move to **Lake Formation mode** when you need column, row or cell-level security, LF-Tags, or cross-account sharing.
  The Glue job role already allows `lakeformation:GetDataAccess` for credential vending.

**Ingestion: Glue Python shell to bronze, then Glue 6.0 Spark to Iceberg.**
- Raw files are kept unchanged in a versioned bucket. That makes the pipeline replayable, and you can audit what you loaded.
- Glue 6.0 (Spark 4.1.1, Iceberg 1.11) is about 30% cheaper than 5.x. Set `glue_execution_class = "FLEX"` for further savings on batch work.
- The Spark job talks to S3 Tables through the **Glue Iceberg REST endpoint** instead of a client-side catalog jar. That same endpoint
  serves PyIceberg, DuckDB, Trino, Snowflake and others.
- **Tables are pinned to Iceberg format v2.** Glue 6.0 can write v3, but Athena SQL cannot read v3 tables yet.
- The job handles **TLC schema drift** between releases: `Airport_fee` casing, int↔double changes, and the new 2025 `cbd_congestion_fee` column.
- `yellow_trips` is partitioned by **month** rather than day. A month is ~3-4M rows and ~60 MB, so daily partitions would produce tiny files.
  Files are sorted by pickup zone to improve min/max pruning.
- Money columns are `DECIMAL(10,2)`, and timestamps are Iceberg `timestamp`. TLC times are NYC local time, not UTC.

**SQL engine: Athena engine v3.**
- It is serverless and pay per TB scanned, so it is the natural default for ad-hoc SQL on S3 Tables.
- It supports Iceberg time travel and metadata tables (see `sql/06` and `sql/07`). It can also write to S3 Tables with `CREATE TABLE` and `INSERT`.
- **Managed query results** remove the results bucket entirely.
- The per-query scan cap (`athena_bytes_scanned_cutoff`) guards against runaway costs.
- Alternatives that work on the same tables with no data movement:
  - **Redshift Serverless** for high-concurrency BI and dashboards. It auto-mounts `s3tablescatalog`.
  - **EMR Serverless** for heavy Spark.
  - **Amazon SageMaker Unified Studio** if you want a notebook, SQL and governance workspace on top.
  - **DuckDB / PyIceberg** locally via the REST endpoint (`terraform output iceberg_rest_endpoint`).

**Orchestration: Step Functions with `.sync` integrations.**
- You get retries, visual run history and native Athena and Glue tasks, which Glue Workflows lack.
- Set `pipeline_schedule_expression` to run monthly with EventBridge Scheduler.
- For many DAGs, consider Amazon MWAA (Airflow).

**Next steps for production:**
- Remote state with an S3 backend and `use_lockfile`. A commented block is in `versions.tf`.
- `force_destroy = false`, and `prevent_destroy` on the catalog.
- KMS for the table bucket.
- **Glue Data Quality** rulesets on `curated.yellow_trips`.
- CloudWatch alarms on Step Functions failures.
- CI that runs `terraform fmt -check`, `terraform validate`, `tflint` and `checkov`.

## Cost (rough, us-east-1, 3 months of data)

| Item | Cost |
|---|---|
| Glue | ~$0.30–0.60 per pipeline run (2 × G.1X for a few minutes, plus 1/16 DPU) |
| S3 Tables storage | well under $1/month for ~200 MB |
| Athena | $5/TB scanned. The sample queries scan MBs. |

Nothing runs while idle. `terraform destroy` removes everything, including table data, while `force_destroy = true`.
