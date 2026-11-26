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
                         (Lake Formation mode; Iceberg REST at https://glue.<region>.amazonaws.com/iceberg)
```

## What gets deployed

| File | Resources |
|---|---|
| `s3tables.tf` | Table bucket (SSE-S3 or KMS, unreferenced-file cleanup), namespaces `curated` and `analytics`, Terraform-managed `taxi_zones` table with compaction and snapshot policies |
| `glue_catalog.tf` | `s3tablescatalog` federated catalog, which is the S3 Tables ↔ Glue Data Catalog integration, in **Lake Formation mode** |
| `lakeformation.tf` | S3 Tables registration with Lake Formation, the Terraform caller as LF admin, explicit LF grants for every role (see [Permissions model](#permissions-model)) |
| `s3.tf` | Raw landing bucket and an assets bucket (scripts, temp, Spark UI). Both block public access, enforce TLS only and use bucket-owner ownership |
| `glue_jobs.tf` | `ingest_raw` (Python shell) and `load_curated` (Glue 6.0 Spark, Iceberg) |
| `orchestration.tf` | Step Functions pipeline (ingest → load → Athena check) and an optional schedule |
| `athena.tf` | Workgroup (engine v3, managed query results, a per-query scan cap) and 8 saved queries from `sql/` |
| `iam.tf` | Least-privilege roles for Glue, Step Functions and a read-only **analyst** role (the IAM half of the permissions model) |
| `scripts/` | `athena-query.sh` (run SQL from the CLI) and `lf-add-admin.sh` (append an LF admin safely) |

## Deploy

Prerequisites:
- Terraform ≥ 1.7. `smus/` needs it, and the root stack has been tested with 1.17.
- The AWS CLI and `python3` on the machine running Terraform. A few Lake Formation calls go through the CLI (see [Terraform workarounds](#terraform-workarounds)).
- AWS credentials with admin-level rights in a sandbox account. `terraform apply` makes the caller a **Lake Formation data lake administrator**.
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

> **The catalog integration already exists.** `s3tablescatalog` is one per account and region, and its
> access mode (IAM or Lake Formation) applies to **every table bucket in the region**. If you enabled the
> integration before, set `manage_s3tables_catalog_integration = false`, or adopt it with
> `terraform import 'aws_glue_catalog.s3tables[0]' s3tablescatalog`. If it was created in IAM mode, it must
> be recreated to switch: `terraform apply -replace='aws_glue_catalog.s3tables[0]'`.

To backfill more months, change `taxi_months` and re-apply. Each run overwrites only the month partitions it
loads, so re-runs are idempotent.

## Design choices and recommendations

**Storage: S3 Tables rather than self-managed Iceberg on S3.**
- AWS runs compaction, snapshot expiry and orphan-file cleanup for you, so there are no OPTIMIZE or VACUUM jobs to schedule.
- Table buckets give higher TPS and table-level IAM policies.
- Two newer features to consider beyond this sample:
  - **Intelligent-Tiering** for table data (Dec 2025).
  - **Replication** across regions and accounts (`aws_s3tables_table_bucket_replication`), for DR or for data-sharing accounts.

**Catalog: Glue federated catalog in Lake Formation mode.**
- Every principal gets explicit Lake Formation grants, and nothing is allowed by default.
- This stack started in IAM mode, which is simpler and is the AWS console default. It had to move to Lake Formation mode because
  SageMaker Unified Studio can only read LF-governed catalogs. The full story is in [Permissions model](#permissions-model).
- Lake Formation mode also unlocks column, row and cell-level security, LF-Tags and cross-account sharing.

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

## Permissions model

Access to a table is decided in **two layers**, and a request must pass both:

1. **IAM** decides whether a principal may call the APIs at all (`glue:GetTable`, `s3tables:GetTableData`, `lakeformation:GetDataAccess`, …).
2. **Lake Formation** decides which catalogs, databases and tables that principal may see and read.

The `s3tablescatalog` integration runs in **Lake Formation mode**: created without the `IAM_ALLOWED_PRINCIPALS` defaults,
with the S3 Tables location (`arn:aws:s3tables:<region>:<account>:bucket/*`) registered with Lake Formation. Table data is
read through **LF credential vending**: Lake Formation's service role (`AmazonS3TablesLakeFormationServiceRole`) reads the
data and hands short-lived credentials to principals that hold an LF grant.

### Who can do what

Lake Formation grants are made at three levels. Catalog ids look like `<account>:s3tablescatalog/<table-bucket>`.

| Principal | IAM (`iam.tf`, AWS-managed for SMUS) | Catalog | Databases `curated`, `analytics` | Tables (wildcard, includes future tables) |
|---|---|---|---|---|
| `…-glue-job` (Spark load) | Glue + `s3tables:*` read/write + `GetDataAccess` | `DESCRIBE` | `ALL` (creates tables) | `ALL` |
| `…-pipeline` (Step Functions → Athena check) | Glue read + `s3tables` read + `GetDataAccess` + Athena | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| `…-analyst` (people, via Athena) | same as pipeline | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| SMUS project role `datazone_usr_role_<project>_<env>` | AWS-managed, see below | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| Terraform caller | admin | LF data lake **administrator** | | |

- **Lakehouse roles** are granted in `lakeformation.tf`.
- **The project role** is granted in `smus/lakeformation.tf`, which reads the catalog id from the root stack's outputs.
- **New table buckets, namespaces or principals get no access by default.** Grant them in Lake Formation, and give the principal IAM permission for `lakeformation:GetDataAccess`.

### Why it ended up this way

We got here by trial and error. Each row below is a failure we hit, so it doesn't need rediscovering.

| Symptom | Cause | Fix |
|---|---|---|
| SMUS project creation failed: `AmazonSageMakerProvisioning… is not authorized to perform: iam:AttachRolePolicy on … datazone_usr_role_…` | The domain module's `user_role_policy_arns` **replaces** the default project policy, and the AWS-managed provisioning role can only attach a fixed list of AWS-managed policies. | Don't pass custom policies to project roles. Grant data access through Lake Formation instead. |
| IAM policies can't give a SMUS project access to S3 Tables | Project roles carry `SageMakerStudioProjectUserRolePermissionsBoundary`. It allows **no** `s3tables:*` actions, and the managed project policy allows Glue reads only when `glue:LakeFormationPermissions = Enabled`, i.e. on LF-governed resources. | Data must come through Lake Formation. |
| After registering S3 Tables with LF, Athena failed: `CATALOG_NOT_FOUND: Catalog 's3tablescatalog/…' does not exist`, while the Glue job kept working | Registered locations are read through LF credential vending, which needs `lakeformation:GetDataAccess`. The Glue role had it; the Step Functions and analyst roles didn't. Athena reports this missing permission as "not found". | Every Athena-side role gets `lakeformation:GetDataAccess` (`iam.tf`). |
| SMUS showed `s3tablescatalog` but nothing inside it; queries got `CATALOG_NOT_FOUND`. CloudTrail: `glue:GetCatalog … AccessDenied` for the project role | The catalog was in **IAM mode**. On resources that carry `IAM_ALLOWED_PRINCIPALS`, LF ignores explicit grants, and the project role's IAM policy only works on LF-governed catalogs. | — |
| Hybrid access mode (opt-in) didn't help | Opt-ins work on databases and tables, but `CreateLakeFormationOptIn` on a **catalog** returns `Resource is not supported`. The block was at catalog level. | — |
| Revoking the catalog's `IAM_ALLOWED_PRINCIPALS` failed: `Cannot parse null string` | That entry isn't a real grant: it has no author or timestamp. LF generates it from the catalog's access mode, which is **fixed when the catalog is created**. | **Recreate `s3tablescatalog` in Lake Formation mode** and grant every principal explicitly. That's the current setup. |

**Lessons:**
- If SageMaker Unified Studio (or any LF-only consumer) might ever read your S3 Tables, **start in Lake Formation mode**. Switching later means recreating the region-wide catalog.
- `CATALOG_NOT_FOUND` from Athena is usually a permissions problem, not a missing catalog.
- When a principal fails, look it up in CloudTrail (`errorCode` on `glue:GetCatalog`, `glue:GetDatabase`, `lakeformation:GetDataAccess`). That pinpoints the denied call, and the Athena error never does.

### Terraform workarounds

| Problem | Workaround |
|---|---|
| `aws_lakeformation_permissions` sends a nested catalog id (`<acct>:s3tablescatalog/<bucket>`) as the top-level `CatalogId`, and the API rejects it (`Catalog id must be a valid AWS account id`) | Catalog-level grants are `terraform_data` + `aws lakeformation grant-permissions` with `Resource.Catalog.Id` (`terraform_data.catalog_describe`, `smus/…project_catalog_grant`). Database- and table-level grants use the resource normally. |
| `aws_lakeformation_data_lake_settings` overwrites the **whole** settings object, so it would drop the LF admins SMUS registers, and reset them on destroy | `scripts/lf-add-admin.sh` reads the settings, appends the caller and writes them back. It never removes an admin. |
| In IAM mode, LF folds `IAM_ALLOWED_PRINCIPALS`' `ALL` into per-principal reads, so grants show endless drift | `ignore_changes = [permissions]` on the affected grants. |
| Grants don't survive a catalog recreate, and Glue kept the catalog's `create_time` across a replace | The root stack outputs `s3tables_catalog_generation`, a fresh id on every catalog replace. `smus/` grants use `replace_triggered_by` on it. |
| `aws_lakeformation_resource` can't be imported | When moving the registration between stacks, deregister it in one and register it in the other. |
| DataZone adds a project's creator as owner automatically, so adding them again fails with `User is already in the project` | `smus/` only adds `extra_project_owners`. |

## Cost (rough, us-east-1, 3 months of data)

| Item | Cost |
|---|---|
| Glue | ~$0.30–0.60 per pipeline run (2 × G.1X for a few minutes, plus 1/16 DPU) |
| S3 Tables storage | well under $1/month for ~200 MB |
| Athena | $5/TB scanned. The sample queries scan MBs. |

Nothing runs while idle. `terraform destroy` removes everything, including table data, while `force_destroy = true`.

## Optional: SageMaker Unified Studio (`smus/`)

This is a separate stack built on the official [`aws-ia/terraform-aws-sagemaker-unified-studio`](https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio) module (v0.2.1). It needs Terraform ≥ 1.7.

It creates:
- An **IAM-based domain**, with no IAM Identity Center. Users sign in through the AWS console.
- A "Lakehouse SQL" project profile with a Glue database and Athena connection. On-demand Redshift Serverless can be enabled with `enable_redshift_serverless`.
- A `nyc-taxi-analytics` project. You, the Terraform caller, are its owner.

The project role reads this stack's tables through **Lake Formation**. `smus/lakeformation.tf` grants it catalog `DESCRIBE`, database `DESCRIBE`, and `SELECT` + `DESCRIBE` on all tables in `curated` and `analytics`. That only works because the root stack runs the catalog in Lake Formation mode. See [Permissions model](#permissions-model) for why.

Deploy the **root stack first**: `smus/` reads its outputs (`lakeformation_catalog_id`, `s3tables_catalog_generation`) from `../terraform.tfstate`.

```bash
cd smus
terraform init && terraform apply     # reads ../terraform.tfstate for the table bucket
terraform output domain_url           # open while signed in to the console
```

In the project: **Data → Catalogs → s3tablescatalog → nyctaxi-lake-dev-tables** shows the tables, and the **Query Editor** (Athena connection) runs
`SELECT * FROM "s3tablescatalog/nyctaxi-lake-dev-tables"."curated"."yellow_trips" LIMIT 10;`.

Destroy `smus/` **before** the lakehouse stack. Empty the domain's S3 bucket first, because the module doesn't force-delete it.
