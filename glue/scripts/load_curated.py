"""
Glue 6.0 Spark job: raw TLC files -> Iceberg tables in Amazon S3 Tables.

  curated.taxi_zones          dimension (schema owned by Terraform), full overwrite
  curated.yellow_trips        cleaned + typed trips, partitioned by month(pickup_datetime)
  analytics.daily_trip_summary  daily aggregates per pickup zone, partitioned by month(trip_date)

Writes go through the AWS Glue Iceberg REST endpoint against the federated
`s3tablescatalog/<table-bucket>` catalog. Every engine (Athena, EMR, Redshift, DuckDB, ...)
sees the same tables.

Idempotent: each run overwrites only the month partitions it loads (dynamic overwrite).
"""

import sys

from awsglue.context import GlueContext
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark import SparkConf
from pyspark.context import SparkContext
from pyspark.sql import DataFrame
from pyspark.sql import functions as F

args = getResolvedOptions(
    sys.argv,
    [
        "JOB_NAME",
        "raw_bucket",
        "months",
        "table_bucket",
        "curated_namespace",
        "analytics_namespace",
        "aws_region",
        "account_id",
    ],
)

CAT = "lake"  # Spark-side alias of the S3 Tables catalog
REGION = args["aws_region"]
CURATED = f"{CAT}.{args['curated_namespace']}"
ANALYTICS = f"{CAT}.{args['analytics_namespace']}"
RAW = f"s3://{args['raw_bucket']}/nyc_tlc"
MONTHS = [m.strip() for m in args["months"].split(",") if m.strip()]

# ---------------------------------------------------------------- Spark / Iceberg catalog
conf = (
    SparkConf()
    .set(f"spark.sql.catalog.{CAT}", "org.apache.iceberg.spark.SparkCatalog")
    .set(f"spark.sql.catalog.{CAT}.type", "rest")
    .set(f"spark.sql.catalog.{CAT}.uri", f"https://glue.{REGION}.amazonaws.com/iceberg")
    .set(f"spark.sql.catalog.{CAT}.warehouse", f"{args['account_id']}:s3tablescatalog/{args['table_bucket']}")
    .set(f"spark.sql.catalog.{CAT}.rest.sigv4-enabled", "true")
    .set(f"spark.sql.catalog.{CAT}.rest.signing-name", "glue")
    .set(f"spark.sql.catalog.{CAT}.rest.signing-region", REGION)
    .set(f"spark.sql.catalog.{CAT}.io-impl", "org.apache.iceberg.aws.s3.S3FileIO")
    .set(f"spark.sql.catalog.{CAT}.rest-metrics-reporting-enabled", "false")
    .set("spark.sql.sources.partitionOverwriteMode", "dynamic")
    .set("spark.sql.session.timeZone", "UTC")
)

sc = SparkContext.getOrCreate(conf=conf)
glue_context = GlueContext(sc)
spark = glue_context.spark_session
job = Job(glue_context)
job.init(args["JOB_NAME"], args)

# Iceberg format v2 on purpose: Glue 6.0 can write v3, but Athena SQL cannot read v3 tables yet.
TBLPROPS = """
  'format-version'                  = '2',
  'write.parquet.compression-codec' = 'zstd',
  'write.distribution-mode'         = 'hash',
  'write.target-file-size-bytes'    = '268435456'
"""

# ---------------------------------------------------------------- DDL (tables not owned by Terraform)
spark.sql(f"""
CREATE TABLE IF NOT EXISTS {CURATED}.yellow_trips (
  vendor_id             INT,
  pickup_datetime       TIMESTAMP_NTZ,
  dropoff_datetime      TIMESTAMP_NTZ,
  passenger_count       INT,
  trip_distance         DOUBLE,
  ratecode_id           INT,
  store_and_fwd_flag    STRING,
  pu_location_id        INT,
  do_location_id        INT,
  payment_type          INT,
  fare_amount           DECIMAL(10,2),
  extra                 DECIMAL(10,2),
  mta_tax               DECIMAL(10,2),
  tip_amount            DECIMAL(10,2),
  tolls_amount          DECIMAL(10,2),
  improvement_surcharge DECIMAL(10,2),
  total_amount          DECIMAL(10,2),
  congestion_surcharge  DECIMAL(10,2),
  airport_fee           DECIMAL(10,2),
  cbd_congestion_fee    DECIMAL(10,2),
  trip_duration_min     DOUBLE,
  source_file           STRING,
  ingested_at           TIMESTAMP
)
USING iceberg
PARTITIONED BY (months(pickup_datetime))
TBLPROPERTIES ({TBLPROPS})
""")

# Sort within files, which improves min/max pruning on zone filters.
spark.sql(f"ALTER TABLE {CURATED}.yellow_trips WRITE LOCALLY ORDERED BY pu_location_id, pickup_datetime")

spark.sql(f"""
CREATE TABLE IF NOT EXISTS {ANALYTICS}.daily_trip_summary (
  trip_date             DATE,
  pu_location_id        INT,
  pickup_borough        STRING,
  pickup_zone           STRING,
  trips                 BIGINT,
  passengers            BIGINT,
  total_distance_mi     DOUBLE,
  total_fare            DECIMAL(18,2),
  total_tips            DECIMAL(18,2),
  total_revenue         DECIMAL(18,2),
  avg_trip_minutes      DOUBLE,
  avg_tip_pct           DOUBLE,
  card_payment_share    DOUBLE
)
USING iceberg
PARTITIONED BY (months(trip_date))
TBLPROPERTIES ({TBLPROPS})
""")

# ---------------------------------------------------------------- dimension: taxi zones
zones = (
    spark.read.option("header", "true")
    .csv(f"{RAW}/taxi_zone_lookup/")
    .select(
        F.col("LocationID").cast("int").alias("location_id"),
        F.col("Borough").alias("borough"),
        F.col("Zone").alias("zone"),
        F.col("service_zone"),
    )
    .where(F.col("location_id").isNotNull())
)
zones.writeTo(f"{CURATED}.taxi_zones").overwritePartitions()  # unpartitioned -> full replace
print(f"taxi_zones: {zones.count()} rows")

# ---------------------------------------------------------------- fact: yellow trips
MONEY = [
    "fare_amount", "extra", "mta_tax", "tip_amount", "tolls_amount",
    "improvement_surcharge", "total_amount", "congestion_surcharge",
    "airport_fee", "cbd_congestion_fee",
]
RENAMES = {
    "vendorid": "vendor_id",
    "tpep_pickup_datetime": "pickup_datetime",
    "tpep_dropoff_datetime": "dropoff_datetime",
    "ratecodeid": "ratecode_id",
    "pulocationid": "pu_location_id",
    "dolocationid": "do_location_id",
}


def read_month(month: str) -> DataFrame:
    """Read one month and normalise the schema drift across TLC releases
    (column-name casing such as Airport_fee, int/double type changes, and cbd_congestion_fee from 2025)."""
    year, mm = month.split("-")
    path = f"{RAW}/yellow_tripdata/year={year}/month={mm}/"
    df = spark.read.parquet(path).withColumn("source_file", F.col("_metadata.file_path"))
    df = df.toDF(*[RENAMES.get(c.lower(), c.lower()) for c in df.columns])

    for c in MONEY:
        if c not in df.columns:
            df = df.withColumn(c, F.lit(None))

    month_start = F.to_timestamp(F.lit(f"{month}-01 00:00:00")).cast("timestamp_ntz")
    month_end = F.add_months(F.lit(f"{month}-01"), 1).cast("timestamp").cast("timestamp_ntz")

    out = df.select(
        F.col("vendor_id").cast("int").alias("vendor_id"),
        F.col("pickup_datetime").cast("timestamp_ntz").alias("pickup_datetime"),
        F.col("dropoff_datetime").cast("timestamp_ntz").alias("dropoff_datetime"),
        F.col("passenger_count").cast("int").alias("passenger_count"),
        F.col("trip_distance").cast("double").alias("trip_distance"),
        F.col("ratecode_id").cast("int").alias("ratecode_id"),
        F.col("store_and_fwd_flag").cast("string").alias("store_and_fwd_flag"),
        F.col("pu_location_id").cast("int").alias("pu_location_id"),
        F.col("do_location_id").cast("int").alias("do_location_id"),
        F.col("payment_type").cast("int").alias("payment_type"),
        *[F.col(c).cast("decimal(10,2)").alias(c) for c in MONEY],
        F.col("source_file"),
    )

    out = (
        out.withColumn(
            "trip_duration_min",
            (F.unix_timestamp(F.col("dropoff_datetime").cast("timestamp"))
             - F.unix_timestamp(F.col("pickup_datetime").cast("timestamp"))) / 60.0,
        )
        .withColumn("ingested_at", F.current_timestamp())
        # Data-quality filters. They also stop stray out-of-month rows (TLC files contain some)
        # from overwriting other months' partitions.
        .where((F.col("pickup_datetime") >= month_start) & (F.col("pickup_datetime") < month_end))
        .where(F.col("dropoff_datetime") >= F.col("pickup_datetime"))
        .where(F.col("trip_duration_min") <= 24 * 60)
        .where(F.col("trip_distance").between(0, 500))
        .where(F.col("total_amount") >= 0)
    )
    return out


target_cols = spark.table(f"{CURATED}.yellow_trips").columns
trips = None
for m in MONTHS:
    df = read_month(m)
    trips = df if trips is None else trips.unionByName(df)

trips = trips.select(*target_cols)
trips.writeTo(f"{CURATED}.yellow_trips").overwritePartitions()
print(f"yellow_trips: loaded months {MONTHS}")

# ---------------------------------------------------------------- gold: daily summary
loaded_months = ", ".join(f"'{m}'" for m in MONTHS)
summary = spark.sql(f"""
SELECT
  CAST(t.pickup_datetime AS DATE)                                   AS trip_date,
  t.pu_location_id,
  z.borough                                                         AS pickup_borough,
  z.zone                                                            AS pickup_zone,
  COUNT(*)                                                          AS trips,
  CAST(SUM(COALESCE(t.passenger_count, 0)) AS BIGINT)               AS passengers,
  SUM(t.trip_distance)                                              AS total_distance_mi,
  CAST(SUM(t.fare_amount)  AS DECIMAL(18,2))                        AS total_fare,
  CAST(SUM(t.tip_amount)   AS DECIMAL(18,2))                        AS total_tips,
  CAST(SUM(t.total_amount) AS DECIMAL(18,2))                        AS total_revenue,
  AVG(t.trip_duration_min)                                          AS avg_trip_minutes,
  AVG(CASE WHEN t.payment_type = 1 AND t.fare_amount > 0
           THEN CAST(t.tip_amount / t.fare_amount AS DOUBLE) END)   AS avg_tip_pct,
  AVG(CASE WHEN t.payment_type = 1 THEN 1.0 ELSE 0.0 END)           AS card_payment_share
FROM {CURATED}.yellow_trips t
LEFT JOIN {CURATED}.taxi_zones z ON z.location_id = t.pu_location_id
WHERE date_format(t.pickup_datetime, 'yyyy-MM') IN ({loaded_months})
GROUP BY 1, 2, 3, 4
""")
summary.writeTo(f"{ANALYTICS}.daily_trip_summary").overwritePartitions()
print("daily_trip_summary: refreshed")

job.commit()
