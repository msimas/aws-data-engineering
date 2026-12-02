"""Raw TLC files -> Iceberg tables in Amazon S3 Tables (silver layer), with PyArrow + PyIceberg.

  curated.taxi_zones    dimension (schema owned by Terraform), full overwrite
  curated.yellow_trips  cleaned + typed trips, partitioned by month(pickup_datetime)

Writes go through the AWS Glue Iceberg REST endpoint against the federated
`s3tablescatalog/<table-bucket>` catalog, so Athena, dbt, EMR, Redshift and DuckDB all see
the same tables. Gold tables (analytics.*, marts.*) are built by dbt afterwards.

Idempotent: each month is written with an overwrite filtered to that month. The filter lines
up with the month partition, so Iceberg drops the old files from metadata without rewriting
anything.

One month is ~3-4M rows (~60 MB parquet, ~1 GB in Arrow). Months are processed one at a time,
so memory stays bounded by the largest month.
"""

from datetime import UTC, date, datetime

import pyarrow as pa
import pyarrow.compute as pc
import pyarrow.csv as pacsv
import pyarrow.parquet as pq
from pyarrow import fs as pafs
from pyiceberg.catalog import Catalog, load_catalog
from pyiceberg.exceptions import NoSuchTableError
from pyiceberg.expressions import And, GreaterThanOrEqual, LessThan
from pyiceberg.partitioning import PartitionField, PartitionSpec
from pyiceberg.schema import Schema
from pyiceberg.table import Table
from pyiceberg.table.sorting import SortField, SortOrder
from pyiceberg.transforms import IdentityTransform, MonthTransform
from pyiceberg.types import (
    DecimalType,
    DoubleType,
    IntegerType,
    NestedField,
    StringType,
    TimestampType,
    TimestamptzType,
)

from lakehouse.config import Settings

MONEY = [
    "fare_amount", "extra", "mta_tax", "tip_amount", "tolls_amount",
    "improvement_surcharge", "total_amount", "congestion_surcharge",
    "airport_fee", "cbd_congestion_fee",
]  # fmt: skip

RENAMES = {
    "vendorid": "vendor_id",
    "tpep_pickup_datetime": "pickup_datetime",
    "tpep_dropoff_datetime": "dropoff_datetime",
    "ratecodeid": "ratecode_id",
    "pulocationid": "pu_location_id",
    "dolocationid": "do_location_id",
}

# Same layout the Glue Spark job used to create, so existing tables keep working.
# Iceberg `timestamp` = NYC local wall-clock time (TLC publishes local times); ingested_at is UTC.
_fields = [
    ("vendor_id", IntegerType()),
    ("pickup_datetime", TimestampType()),
    ("dropoff_datetime", TimestampType()),
    ("passenger_count", IntegerType()),
    ("trip_distance", DoubleType()),
    ("ratecode_id", IntegerType()),
    ("store_and_fwd_flag", StringType()),
    ("pu_location_id", IntegerType()),
    ("do_location_id", IntegerType()),
    ("payment_type", IntegerType()),
    *[(c, DecimalType(10, 2)) for c in MONEY],
    ("trip_duration_min", DoubleType()),
    ("source_file", StringType()),
    ("ingested_at", TimestamptzType()),
]
YELLOW_TRIPS_SCHEMA = Schema(
    *[NestedField(i, name, typ, required=False) for i, (name, typ) in enumerate(_fields, start=1)]
)
_ids = {name: i for i, (name, _) in enumerate(_fields, start=1)}
YELLOW_TRIPS_SPEC = PartitionSpec(
    PartitionField(
        source_id=_ids["pickup_datetime"],
        field_id=1000,
        transform=MonthTransform(),
        name="pickup_datetime_month",
    )
)
YELLOW_TRIPS_SORT = SortOrder(
    SortField(source_id=_ids["pu_location_id"], transform=IdentityTransform()),
    SortField(source_id=_ids["pickup_datetime"], transform=IdentityTransform()),
)
# Iceberg format v2 on purpose: Athena SQL cannot read v3 tables yet.
TABLE_PROPERTIES = {
    "format-version": "2",
    "write.parquet.compression-codec": "zstd",
    "write.target-file-size-bytes": str(256 * 1024 * 1024),
}

MAX_MONEY = 1e8  # DECIMAL(10,2) holds up to 99,999,999.99; larger values are garbage -> NULL


def lake_catalog(settings: Settings) -> Catalog:
    """PyIceberg REST catalog for the table bucket, through the Glue Iceberg endpoint (SigV4)."""
    return load_catalog(
        "lake",
        **{
            "type": "rest",
            "uri": f"https://glue.{settings.region}.amazonaws.com/iceberg",
            "warehouse": f"{settings.account_id}:s3tablescatalog/{settings.table_bucket}",
            "rest.sigv4-enabled": "true",
            "rest.signing-name": "glue",
            "rest.signing-region": settings.region,
        },
    )


# ---------------------------------------------------------------- transforms (pure, testable)


def normalize_trips(raw: pa.Table, month: str, source_file: str, ingested_at: datetime) -> pa.Table:
    """Normalize one TLC month to the curated schema and apply the data-quality filters.

    Handles the schema drift across TLC releases: column-name casing (Airport_fee), int/double
    type changes, and cbd_congestion_fee, which exists only from 2025.
    """
    raw = raw.rename_columns([RENAMES.get(c.lower(), c.lower()) for c in raw.column_names])
    n = raw.num_rows

    def col(name: str, typ: pa.DataType) -> pa.Array:
        if name not in raw.column_names:
            return pa.nulls(n, typ)
        return pc.cast(raw[name], typ, safe=False)  # like Spark CAST: truncate, don't fail

    def money(name: str) -> pa.Array:
        x = pc.round(col(name, pa.float64()), 2)
        x = pc.if_else(pc.less(pc.abs(x), MAX_MONEY), x, pa.scalar(None, pa.float64()))
        return pc.cast(x, pa.decimal128(10, 2))

    ts = pa.timestamp("us")
    pickup = col("pickup_datetime", ts)
    dropoff = col("dropoff_datetime", ts)
    duration_min = pc.divide(pc.cast(pc.subtract(dropoff, pickup), pa.int64()), 60_000_000.0)

    out = pa.table(
        {
            "vendor_id": col("vendor_id", pa.int32()),
            "pickup_datetime": pickup,
            "dropoff_datetime": dropoff,
            "passenger_count": col("passenger_count", pa.int32()),
            "trip_distance": col("trip_distance", pa.float64()),
            "ratecode_id": col("ratecode_id", pa.int32()),
            "store_and_fwd_flag": col("store_and_fwd_flag", pa.string()),
            "pu_location_id": col("pu_location_id", pa.int32()),
            "do_location_id": col("do_location_id", pa.int32()),
            "payment_type": col("payment_type", pa.int32()),
            **{c: money(c) for c in MONEY},
            "trip_duration_min": duration_min,
            "source_file": pa.array([source_file] * n, pa.string()),
            "ingested_at": pa.array([ingested_at] * n, pa.timestamp("us", tz="UTC")),
        }
    )

    start, end = month_bounds(month)
    t = out
    # Data-quality filters. The month window also stops stray out-of-month rows (TLC files
    # contain some) from landing in other months' partitions. NULLs fail every predicate.
    mask = pc.and_kleene(
        pc.and_kleene(
            pc.greater_equal(t["pickup_datetime"], pa.scalar(start, ts)),
            pc.less(t["pickup_datetime"], pa.scalar(end, ts)),
        ),
        pc.and_kleene(
            pc.and_kleene(
                pc.greater_equal(t["dropoff_datetime"], t["pickup_datetime"]),
                pc.less_equal(t["trip_duration_min"], 24 * 60.0),
            ),
            pc.and_kleene(
                pc.and_kleene(
                    pc.greater_equal(t["trip_distance"], 0.0),
                    pc.less_equal(t["trip_distance"], 500.0),
                ),
                pc.greater_equal(t["total_amount"], pa.scalar(0, pa.decimal128(10, 2))),
            ),
        ),
    )
    t = t.filter(mask)  # null mask entries are dropped
    # Sorted within files: improves min/max pruning on zone filters.
    return t.sort_by([("pu_location_id", "ascending"), ("pickup_datetime", "ascending")])


def normalize_zones(raw: pa.Table) -> pa.Table:
    t = pa.table(
        {
            "location_id": pc.cast(raw["LocationID"], pa.int32()),
            "borough": pc.cast(raw["Borough"], pa.string()),
            "zone": pc.cast(raw["Zone"], pa.string()),
            "service_zone": pc.cast(raw["service_zone"], pa.string()),
        }
    )
    return t.filter(pc.is_valid(t["location_id"]))


def month_bounds(month: str) -> tuple[datetime, datetime]:
    year, mm = (int(p) for p in month.split("-"))
    start = datetime(year, mm, 1)
    end = datetime(year + (mm == 12), mm % 12 + 1, 1)
    return start, end


# ---------------------------------------------------------------- IO


def _conform(df: pa.Table, table: Table) -> pa.Table:
    """Reorder/cast to the table's own Arrow schema (incl. required fields)."""
    target = table.schema().as_arrow()
    return df.select(target.names).cast(target)


def ensure_yellow_trips(catalog: Catalog, namespace: str) -> Table:
    ident = (namespace, "yellow_trips")
    try:
        return catalog.load_table(ident)
    except NoSuchTableError:
        print(f"creating {namespace}.yellow_trips", flush=True)
        return catalog.create_table(
            ident,
            schema=YELLOW_TRIPS_SCHEMA,
            partition_spec=YELLOW_TRIPS_SPEC,
            sort_order=YELLOW_TRIPS_SORT,
            properties=TABLE_PROPERTIES,
        )


def run(settings: Settings, months: list[str]) -> None:
    s3 = pafs.S3FileSystem(region=settings.region)
    catalog = lake_catalog(settings)
    ns = settings.curated_namespace
    raw_root = f"{settings.raw_bucket}/{settings.raw_prefix}"

    # dimension: taxi zones (table and schema are owned by Terraform)
    with s3.open_input_stream(f"{raw_root}/taxi_zone_lookup/taxi_zone_lookup.csv") as f:
        zones = normalize_zones(pacsv.read_csv(f))
    zones_tbl = catalog.load_table((ns, "taxi_zones"))
    zones_tbl.overwrite(_conform(zones, zones_tbl))
    print(f"taxi_zones: {zones.num_rows} rows", flush=True)

    # fact: yellow trips, one month (= one partition) per commit
    trips_tbl = ensure_yellow_trips(catalog, ns)
    ingested_at = datetime.now(UTC)
    for month in months:
        year, mm = month.split("-")
        prefix = f"{raw_root}/yellow_tripdata/year={year}/month={mm}"
        files = [
            i.path
            for i in s3.get_file_info(pafs.FileSelector(prefix, allow_not_found=True))
            if i.type == pafs.FileType.File and i.path.endswith(".parquet")
        ]
        if not files:
            raise RuntimeError(f"no raw files for {month} under s3://{prefix}/ (run `ingest` first)")

        parts = [
            normalize_trips(pq.read_table(p, filesystem=s3), month, f"s3://{p}", ingested_at) for p in files
        ]
        df = _conform(pa.concat_tables(parts), trips_tbl)

        start, end = month_bounds(month)
        trips_tbl.overwrite(
            df,
            overwrite_filter=And(
                GreaterThanOrEqual("pickup_datetime", start.isoformat()),
                LessThan("pickup_datetime", end.isoformat()),
            ),
            snapshot_properties={"lakehouse.month": month},
        )
        print(f"yellow_trips: {month} -> {df.num_rows} rows", flush=True)

    print(f"load complete: {months} ({date.today().isoformat()})", flush=True)
