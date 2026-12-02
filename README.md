# NYC Taxi Lakehouse on AWS: S3 Tables + Fargate + dbt + Athena

A Terraform sample of a serverless lakehouse built on current AWS products (late 2026):

- It ingests the public **NYC TLC yellow-taxi** trip records.
- It stores them as **Apache Iceberg tables in Amazon S3 Tables**.
- It catalogs them in the **AWS Glue Data Catalog**.
- Every batch step runs as an **ECS Fargate task** from one container image (`container/`): a Python
  ingest/load (PyArrow + PyIceberg) and a **dbt** project (dbt-athena).
- You query the tables with **Amazon Athena**, or with any Iceberg engine through the Glue Iceberg REST endpoint.

```
             ┌──────────────────── Step Functions (STANDARD, JSONata) ── optional EventBridge Scheduler ─────────────────────┐
             │        one image in ECR (container/), three Fargate steps, each followed by an exit-code check              │
 TLC public  │  ① lakehouse ingest     ② lakehouse load (PyIceberg)        ③ lakehouse dbt build (dbt-athena)   ④ Athena    │
 CloudFront ─┼─▶ S3 raw bucket ──▶  curated.yellow_trips   ──▶  Athena  ──▶  analytics.daily_trip_summary     smoke test  │
 (parquet,   │   (bronze, versioned,  curated.taxi_zones          CTAS        marts.borough_flows_monthly                   │
  csv)       │    Intelligent-Tiering) (clean, typed,                         marts.hourly_demand                           │
             │                         idempotent per month)                  marts.zone_monthly_kpis   (+ data tests)      │
             └─────────────────────────────────────── all in the S3 TABLE BUCKET ──────────────────────────────────────────────┘
                                                  ▲
                         Glue Data Catalog: federated catalog  s3tablescatalog/<table-bucket>
                         (Lake Formation mode; Iceberg REST at https://glue.<region>.amazonaws.com/iceberg)
```

## Repository layout

```
container/                  the jobs image (built separately, see below)
  Dockerfile  build.sh  pyproject.toml  uv.lock
  src/lakehouse/            `lakehouse ingest | load | dbt` CLI
  dbt/                      dbt project (dbt-athena)
terraform/                  main stack (root module): wires the modules together
  main.tf  variables.tf  outputs.tf  versions.tf  terraform.tfvars.example
  bootstrap/                bootstrap stack (separate state): the ECR repository for the jobs image
  modules/
    storage/                raw + assets buckets, S3 table bucket, namespaces, taxi_zones table
    catalog/                s3tablescatalog (Lake Formation mode), LF registration + admin, every LF grant
    query/                  Athena workgroup, saved queries (sql/), read-only analyst role
    jobs/                   ECS cluster, Fargate task definitions + task roles, egress-only SG
    pipeline/               Step Functions (ingest → load → dbt → Athena check), its role, optional schedule
  scripts/athena-query.sh   run SQL from the CLI
  smus/                     optional SageMaker Unified Studio stack (separate state)
```

| Module | What's in it |
|---|---|
| `storage` | Table bucket (SSE-S3 or KMS, unreferenced-file cleanup), namespaces `curated`, `analytics` and `marts`, Terraform-managed `taxi_zones` table with compaction and snapshot policies. Raw and assets buckets block public access, enforce TLS only and use bucket-owner ownership. With `force_destroy`, destroy also deletes the job-created tables so their namespaces can go |
| `catalog` | The S3 Tables ↔ Glue Data Catalog integration in **Lake Formation mode**, the LF registration, the Terraform caller as LF admin, and explicit LF grants for every principal, declared in `terraform/main.tf` (see [Permissions model](#permissions-model)). Also outputs the IAM ARNs and action lists the other modules' roles use |
| `query` | Athena workgroup (engine v3, managed query results, a per-query scan cap), the 8 saved queries in `terraform/modules/query/sql/`, and the read-only **analyst** role |
| `jobs` | ECS cluster, the `loader` and `dbt` task definitions (same image, different roles and sizes), task roles and networking. It references the image as `<repository>:<container_image_tag>`; the repository comes from the bootstrap stack and the image is built outside Terraform |
| `pipeline` | Step Functions state machine with an exit-code check after every Fargate step, its role, and an optional EventBridge schedule |

## Deploy

There are three Terraform roots, each with its own state, applied in this order:

| Stack | Holds | Apply |
|---|---|---|
| `terraform/bootstrap/` | ECR repository for the jobs image | once, before anything else |
| `terraform/` | the lakehouse (main stack) | after an image tag is chosen; again for every new image |
| `terraform/smus/` | optional SageMaker Unified Studio | after the main stack |

The ECR repository lives in its own stack so an image can be built and pushed **before** the main stack exists, which
is what CI needs. It also means destroying the lakehouse keeps your images. The main stack finds the repository by
name (`<project_name>-<environment>-jobs`, or set `ecr_repository_name`). Until bootstrap is applied, the main stack's
plan fails with `reading ECR Repository (...): couldn't find resource`.

Prerequisites:
- Terraform ≥ 1.7. Tested with 1.17.
  The three roots each download the AWS provider. To share one copy, set
  `plugin_cache_dir = "$HOME/.terraform.d/plugin-cache"` in `~/.terraformrc` (and create the directory).
- The AWS CLI and `python3` on the machine running Terraform. A few Lake Formation calls go through the CLI (see [Terraform workarounds](#terraform-workarounds)).
- **Docker** (with BuildKit) wherever you build the image: a laptop or CI. Terraform itself doesn't need it.
- A default VPC, or set `task_subnet_ids` (see [Batch jobs](#batch-jobs-one-image-on-fargate)).
- AWS credentials with admin-level rights in a sandbox account. `terraform apply` makes the caller a **Lake Formation data lake administrator**.
- A region where S3 Tables, Fargate and Athena are available. The default is `us-east-1`.

**Every command in this README runs from the repository root.** Terraform commands pick their stack with
`-chdir`: `terraform -chdir=terraform/bootstrap ...` for bootstrap, `terraform -chdir=terraform ...` for the main stack, and
`terraform -chdir=terraform/smus ...` for SMUS.

```bash
# 1. bootstrap: the ECR repository (once). Use the same aws_region / project_name / environment as the main stack.
cp terraform/bootstrap/terraform.tfvars.example terraform/bootstrap/terraform.tfvars
terraform -chdir=terraform/bootstrap init
terraform -chdir=terraform/bootstrap apply

# 2. build + push the image (see "Build and push the container image" below)
TAG=$(git rev-parse --short=12 HEAD)
container/build.sh "$(terraform -chdir=terraform/bootstrap output -raw repository_url)" "$TAG"

# 3. the lakehouse, pointing at that image
cp terraform/terraform.tfvars.example terraform/terraform.tfvars   # adjust; set container_image_tag here to skip -var
terraform -chdir=terraform init
terraform -chdir=terraform apply -var container_image_tag=$TAG

# 4. run the pipeline (~5-10 min for 3 months, ~10M trips)
$(terraform -chdir=terraform output -raw run_pipeline_command)
```

### Build and push the container image

The jobs image is built from `container/` and pushed to the bootstrap stack's ECR
repository (`<account>.dkr.ecr.<region>.amazonaws.com/<project>-<env>-jobs`). You need Docker with BuildKit (the
default since Docker 23), the AWS CLI, and credentials allowed to push to that repository. The repository only has to
exist, so you can push at any time, before or after the main stack is applied.

**With the helper script.** It logs in to ECR, builds and pushes:

```bash
REPO=$(terraform -chdir=terraform/bootstrap output -raw repository_url)

container/build.sh "$REPO"            # tag = git commit (12 chars), "-dirty" if container/ has uncommitted changes
container/build.sh "$REPO" v1.2.0     # or an explicit tag
PLATFORM=linux/arm64 container/build.sh "$REPO"   # Graviton; pair with task_cpu_architecture = "ARM64"
```

**With plain CLI commands.** These are the same steps the script runs:

```bash
REPO=$(terraform -chdir=terraform/bootstrap output -raw repository_url)   # e.g. 123456789012.dkr.ecr.us-east-1.amazonaws.com/nyctaxi-lake-dev-jobs
REGION=$(echo "$REPO" | cut -d. -f4)                 # region is the 4th dot-separated field of the registry host
TAG=$(git rev-parse --short=12 HEAD)

# 1. authenticate Docker to the registry (the token lasts 12 hours)
aws ecr get-login-password --region "$REGION" \
  | docker login --username AWS --password-stdin "${REPO%%/*}"

# 2. build for the platform the tasks run on (linux/amd64 for X86_64, linux/arm64 for ARM64)
docker build --platform linux/amd64 -t "$REPO:$TAG" container

# 3. push, then check that ECR has it
docker push "$REPO:$TAG"
aws ecr describe-images --region "$REGION" --repository-name "${REPO#*/}" --image-ids imageTag="$TAG"
```

**Point the tasks at the new image.** Apply the main stack with the same tag. It registers new task definition
revisions, which the pipeline uses from its next run:

```bash
terraform -chdir=terraform apply -var container_image_tag="$TAG"
```

In CI this becomes: build and push on every change to `container/`, then `terraform -chdir=terraform apply -var container_image_tag=<sha>`.
Bootstrap only changes when the repository settings do.

Notes:
- On an x86 machine, building for `linux/arm64` needs QEMU emulation (`docker run --privileged --rm tonistiigi/binfmt --install arm64`)
  or `docker buildx` with an arm64 builder.
- The repository keeps the 20 most recent images (`image_retention_count` in bootstrap) and scans each push for vulnerabilities:
  `aws ecr describe-image-scan-findings --repository-name "${REPO#*/}" --image-id imageTag="$TAG"`.
- To try the image locally before pushing: `docker run --rm "$REPO:$TAG" --help`.

Then open the Athena console:
1. Choose the workgroup `nyctaxi-lake-dev-lakehouse`.
2. Open the **Saved queries** tab, or run `terraform -chdir=terraform output -raw sample_query`.

Tables are addressed as:

```sql
SELECT * FROM "s3tablescatalog/nyctaxi-lake-dev-tables"."curated"."yellow_trips" LIMIT 10;
```

> **The catalog integration already exists.** `s3tablescatalog` is one per account and region, and its
> access mode (IAM or Lake Formation) applies to **every table bucket in the region**. If you enabled the
> integration before, set `manage_s3tables_catalog_integration = false`, or adopt it with
> `terraform -chdir=terraform import 'module.catalog.aws_glue_catalog.s3tables[0]' s3tablescatalog`. If it was created in IAM mode, it must
> be recreated to switch: `terraform -chdir=terraform apply -replace='module.catalog.aws_glue_catalog.s3tables[0]'`.

To backfill more months, change `taxi_months` and re-apply (it's passed to the loader as `TAXI_MONTHS`). Each run
overwrites only the month partitions it loads, so re-runs are idempotent.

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

<a id="batch-jobs-one-image-on-fargate"></a>
**Batch jobs: one image on Fargate.**
- `container/` builds one image whose entrypoint is the `lakehouse` CLI:

  | Command | Does | Task definition |
  |---|---|---|
  | `lakehouse ingest [--months ..] [--force]` | Streams TLC files into the raw bucket | `loader` (2 vCPU / 8 GB) |
  | `lakehouse load [--months ..]` | Raw files → `curated.*` Iceberg tables | `loader` |
  | `lakehouse dbt [args]` | dbt-athena: `curated` → `analytics`, `marts` (defaults to `build`) | `dbt` (1 vCPU / 2 GB) |

- There are two task definitions so each role is **least privilege**. `loader` can write the raw bucket and `curated`; `dbt`
  can only read `curated` and owns `analytics` and `marts`. The pipeline picks the command with a container override.
- **Python dependencies are managed with uv.** `pyproject.toml` and `uv.lock` pin everything, and the Dockerfile runs
  `uv sync --locked` in a build stage. The runtime image keeps only the virtualenv (no uv, no build cache).
- **The image is built outside Terraform** (`container/build.sh <repo> [tag]`, or CI) and pushed to the bootstrap stack's
  repository. The main stack only references `container_image_tag`. `build.sh` defaults to the git commit and appends `-dirty` for uncommitted changes. To build for
  Graviton, set `PLATFORM=linux/arm64` and `task_cpu_architecture = "ARM64"` together.
- Every Step Functions task is followed by a **Choice on the container exit code**, so a failed ingest, load, dbt model or
  dbt test always fails the execution, and the smoke test never runs on bad data. Logs are in CloudWatch under `/ecs/<name>-jobs`.
- To run one job on its own: `terraform -chdir=terraform output -json run_task_commands`. Each entry is an `aws ecs run-task` command; edit the
  `command` array to pass other arguments (`["load","--months","2025-02"]`, `["dbt","build","--select","hourly_demand"]`).
- Networking defaults to the default VPC with a public IP, because the tasks only make outbound HTTPS calls. For private
  subnets set `task_subnet_ids` and `task_assign_public_ip = false`, and provide a NAT gateway (ingest downloads from the internet).

**Load: PyArrow + PyIceberg instead of Spark.**
- One TLC month is ~3-4M rows (~60 MB parquet). One Fargate task loads it in seconds, so a Spark cluster isn't worth
  its start-up time or cost here. Tested locally on real 2024-01 and 2025-01 files: about 3-4 s per month.
- Raw files are kept unchanged in a versioned bucket. That makes the pipeline replayable, and you can audit what you loaded.
- PyIceberg writes through the **Glue Iceberg REST endpoint** (SigV4, LF-vended credentials). That same endpoint serves
  Spark, DuckDB, Trino, Snowflake and others.
- **Idempotent per month:** each month is an `overwrite` filtered to that month. The filter lines up with the
  `month(pickup_datetime)` partition, so the old files are dropped from metadata without any rewrite. (PyIceberg's
  `dynamic_partition_overwrite` only supports identity partitions.)
- **Tables are pinned to Iceberg format v2**, because Athena SQL cannot read v3 tables yet.
- The load handles **TLC schema drift** between releases: `Airport_fee` casing, int↔double changes, and the new 2025 `cbd_congestion_fee` column.
- `yellow_trips` is partitioned by **month** rather than day, because daily partitions would produce tiny files.
  Rows are sorted by pickup zone to improve min/max pruning.
- Money columns are `DECIMAL(10,2)`, and timestamps are Iceberg `timestamp`. TLC times are NYC local time, not UTC.
- If you outgrow a single task (years of history, many datasets), move `load` to **EMR Serverless** or Glue Spark. The tables don't change.

**Transformations: dbt-athena.**
- `container/dbt/` uses **dbt-athena 1.11**, which writes to S3 Tables natively. `catalogs.yml` declares an `s3_tables` write
  integration for `s3tablescatalog/<table-bucket>`, and the `analytics` and `marts` models set `catalog_name: lake`.
- dbt owns **`analytics`** (`daily_trip_summary`, same name and columns as before, partitioned by month) and **`marts`**
  (`borough_flows_monthly`, `hourly_demand`, `zone_monthly_kpis`). A `generate_schema_name` override uses a model's `schema`
  as the namespace name as-is. Staging models are `ephemeral` because Athena can't create views in `s3tablescatalog`.
- S3 Tables doesn't support `ALTER TABLE RENAME`, so a `table` model is **dropped and recreated** on each run rather than
  swapped in. Readers can see a short gap. Use `incremental` (Iceberg `merge`) for tables that must stay readable during a run.
- Each run uploads `manifest.json`, `run_results.json` and `dbt.log` to `terraform -chdir=terraform output -raw dbt_artifacts_uri`, kept 30 days.

**Develop locally** (needs [uv](https://docs.astral.sh/uv/) and AWS credentials with matching LF grants):

```bash
cd container
uv sync                                   # creates .venv from uv.lock
export AWS_REGION=us-east-1 AWS_ACCOUNT_ID=... RAW_BUCKET=... TABLE_BUCKET=nyctaxi-lake-dev-tables TAXI_MONTHS=2025-01
uv run lakehouse load --months 2025-01

export DBT_TABLE_CATALOG=$(terraform -chdir=../terraform output -raw athena_catalog) DBT_ATHENA_WORKGROUP=nyctaxi-lake-dev-lakehouse
export DBT_PROJECT_DIR=$PWD/dbt DBT_PROFILES_DIR=$PWD/dbt
uv run lakehouse dbt build --select hourly_demand
uv add <package>                          # add a dependency (updates pyproject.toml + uv.lock)
```

**SQL engine: Athena engine v3.**
- It is serverless and pay per TB scanned, so it is the natural default for ad-hoc SQL on S3 Tables.
- It supports Iceberg time travel and metadata tables (see `terraform/modules/query/sql/06` and `07`; run any of them with `terraform/scripts/athena-query.sh terraform/modules/query/sql/06-iceberg-snapshots.sql`). It can also write to S3 Tables with `CREATE TABLE` and `INSERT`, which is what dbt uses.
- **Managed query results** remove the results bucket entirely.
- The per-query scan cap (`athena_bytes_scanned_cutoff`) guards against runaway costs.
- Alternatives that work on the same tables with no data movement:
  - **Redshift Serverless** for high-concurrency BI and dashboards. It auto-mounts `s3tablescatalog`.
  - **EMR Serverless** for heavy Spark.
  - **Amazon SageMaker Unified Studio** if you want a notebook, SQL and governance workspace on top.
  - **DuckDB / PyIceberg** locally via the REST endpoint (`terraform -chdir=terraform output -raw iceberg_rest_endpoint`).

**Orchestration: Step Functions with `.sync` integrations.**
- You get retries, visual run history, and native ECS and Athena tasks.
- Set `pipeline_schedule_expression` to run monthly with EventBridge Scheduler.
- For many DAGs, consider Amazon MWAA (Airflow).

**Next steps for production:**
- Remote state with an S3 backend and `use_lockfile`. A commented block is in `terraform/versions.tf`.
- `force_destroy = false`, and `prevent_destroy` on the catalog.
- KMS for the table bucket.
- CI that builds and pushes the image on changes to `container/`, then applies Terraform with the new `container_image_tag`.
- Immutable ECR tags once every image comes from CI.
- More dbt tests (or **Glue Data Quality** rulesets) on `curated.yellow_trips`.
- CloudWatch alarms on Step Functions failures.
- CI that runs `terraform fmt -check`, `terraform validate`, `tflint`, `checkov`, `ruff` and `dbt parse`.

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

| Principal | IAM (modules `jobs`, `pipeline`, `query`; AWS-managed for SMUS) | Catalog | Databases (`curated`, `analytics`, `marts` unless noted) | Tables (wildcard, includes future tables) |
|---|---|---|---|---|
| `…-loader` (Fargate: ingest, load) | Raw bucket + Glue read/create table + `s3tables:*` read/write + `GetDataAccess` | `DESCRIBE` | `curated`: `ALL` (creates tables) | `curated`: `ALL` |
| `…-dbt` (Fargate: dbt → Athena) | Athena workgroup + Glue read/create/delete table + `s3tables:*` read/write + `GetDataAccess` | `DESCRIBE` | `curated`: `DESCRIBE`; `analytics`, `marts`: `ALL` | `curated`: `SELECT`, `DESCRIBE`; `analytics`, `marts`: `ALL` |
| `…-pipeline` (Step Functions → ECS tasks, Athena check) | `ecs:RunTask` + `iam:PassRole` for the task roles + Glue read + `s3tables` read + `GetDataAccess` + Athena | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| `…-analyst` (people, via Athena) | same as pipeline | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| SMUS project role `datazone_usr_role_<project>_<env>` | AWS-managed, see below | `DESCRIBE` | `DESCRIBE` | `SELECT`, `DESCRIBE` |
| Terraform caller | admin | LF data lake **administrator** | | |

- **Lakehouse roles** are granted by the `catalog` module, from the `principals` map in `terraform/main.tf`. Adding a principal or namespace there is all it takes.
- **The project role** is granted in `terraform/smus/lakeformation.tf`, which reads the catalog id from the root stack's outputs.
- **New table buckets, namespaces or principals get no access by default.** Grant them in Lake Formation, and give the principal IAM permission for `lakeformation:GetDataAccess`.

### Why it ended up this way

We got here by trial and error. Each row below is a failure we hit, so it doesn't need rediscovering.

| Symptom | Cause | Fix |
|---|---|---|
| SMUS project creation failed: `AmazonSageMakerProvisioning… is not authorized to perform: iam:AttachRolePolicy on … datazone_usr_role_…` | The domain module's `user_role_policy_arns` **replaces** the default project policy, and the AWS-managed provisioning role can only attach a fixed list of AWS-managed policies. | Don't pass custom policies to project roles. Grant data access through Lake Formation instead. |
| IAM policies can't give a SMUS project access to S3 Tables | Project roles carry `SageMakerStudioProjectUserRolePermissionsBoundary`. It allows **no** `s3tables:*` actions, and the managed project policy allows Glue reads only when `glue:LakeFormationPermissions = Enabled`, i.e. on LF-governed resources. | Data must come through Lake Formation. |
| After registering S3 Tables with LF, Athena failed: `CATALOG_NOT_FOUND: Catalog 's3tablescatalog/…' does not exist`, while the Glue job kept working | Registered locations are read through LF credential vending, which needs `lakeformation:GetDataAccess`. The Glue role had it; the Step Functions and analyst roles didn't. Athena reports this missing permission as "not found". | Every Athena-side role gets `lakeformation:GetDataAccess` (each module's role policy). |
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
| `aws_lakeformation_permissions` sends a nested catalog id (`<acct>:s3tablescatalog/<bucket>`) as the top-level `CatalogId`, and the API rejects it (`Catalog id must be a valid AWS account id`) | Catalog-level grants are `terraform_data` + `aws lakeformation grant-permissions` with `Resource.Catalog.Id` (`module.catalog.terraform_data.catalog_describe`, and `terraform_data.project_catalog_grant` in `terraform/smus/lakeformation.tf`). Database- and table-level grants use the resource normally. |
| `aws_lakeformation_data_lake_settings` overwrites the **whole** settings object, so it would drop the LF admins SMUS registers, and reset them on destroy | `terraform/modules/catalog/scripts/lf-add-admin.sh` reads the settings, appends the caller and writes them back. It never removes an admin. |
| In IAM mode, LF folds `IAM_ALLOWED_PRINCIPALS`' `ALL` into per-principal reads, so grants show endless drift | `ignore_changes = [permissions]` on the affected grants. |
| Grants don't survive a catalog recreate, and Glue kept the catalog's `create_time` across a replace | The root stack outputs `s3tables_catalog_generation`, a fresh id on every catalog replace. The `terraform/smus/` grants use `replace_triggered_by` on it. |
| `aws_lakeformation_resource` can't be imported | When moving the registration between stacks, deregister it in one and register it in the other. |
| DataZone adds a project's creator as owner automatically, so adding them again fails with `User is already in the project` | `terraform/smus/` only adds `extra_project_owners`. |

## Cost (rough, us-east-1, 3 months of data)

| Item | Cost |
|---|---|
| Fargate | ~$0.02 per pipeline run (2 vCPU / 8 GB and 1 vCPU / 2 GB for a few minutes each), plus a few cents a month of ECR storage |
| S3 Tables storage | well under $1/month for ~200 MB |
| Athena | $5/TB scanned. The sample queries scan MBs, and a dbt build scans a few hundred MB. |

Nothing runs while idle. To remove everything, destroy in reverse order: `terraform/smus/` (if used), then the main
stack, then bootstrap. The main stack's `terraform destroy` deletes table data and the tables the jobs created while
`force_destroy = true`. Bootstrap's destroy deletes the repository with its images while `force_delete = true`.

```bash
terraform -chdir=terraform/smus destroy                          # only if you deployed SMUS; empty its domain bucket first
terraform -chdir=terraform destroy -var container_image_tag=unused   # main stack (the tag is required but unused on destroy)
terraform -chdir=terraform/bootstrap destroy                     # ECR repository and images
```

## Optional: SageMaker Unified Studio (`terraform/smus/`)

This is a separate stack built on the official [`aws-ia/terraform-aws-sagemaker-unified-studio`](https://github.com/aws-ia/terraform-aws-sagemaker-unified-studio) module (v0.2.1). It needs Terraform ≥ 1.7.

It creates:
- An **IAM-based domain**, with no IAM Identity Center. Users sign in through the AWS console.
- A "Lakehouse SQL" project profile with a Glue database and Athena connection. On-demand Redshift Serverless can be enabled with `enable_redshift_serverless`.
- A `nyc-taxi-analytics` project. You, the Terraform caller, are its owner.

The project role reads this stack's tables through **Lake Formation**. `terraform/smus/lakeformation.tf` grants it catalog `DESCRIBE`, database `DESCRIBE`, and `SELECT` + `DESCRIBE` on all tables in `curated`, `analytics` and `marts`. That only works because the root stack runs the catalog in Lake Formation mode. See [Permissions model](#permissions-model) for why.

Deploy **bootstrap and the main stack first**: SMUS reads the main stack's outputs (`lakeformation_catalog_id`,
`s3tables_catalog_generation`) from its local state, `terraform/terraform.tfstate` (`lakehouse_state_path`, default `../terraform.tfstate`).

```bash
terraform -chdir=terraform/smus init
terraform -chdir=terraform/smus apply                   # reads terraform/terraform.tfstate for the table bucket
terraform -chdir=terraform/smus output -raw domain_url  # open while signed in to the console
```

In the project: **Data → Catalogs → s3tablescatalog → nyctaxi-lake-dev-tables** shows the tables, and the **Query Editor** (Athena connection) runs
`SELECT * FROM "s3tablescatalog/nyctaxi-lake-dev-tables"."curated"."yellow_trips" LIMIT 10;`.

Destroy SMUS **before** the main stack (see the destroy order above). Empty the domain's S3 bucket first, because the module doesn't force-delete it.
