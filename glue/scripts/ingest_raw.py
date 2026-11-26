"""
Glue Python shell job: land the public NYC TLC files in the raw (bronze) bucket, unchanged.

Layout written:
  s3://<raw>/nyc_tlc/yellow_tripdata/year=YYYY/month=MM/yellow_tripdata_YYYY-MM.parquet
  s3://<raw>/nyc_tlc/taxi_zone_lookup/taxi_zone_lookup.csv

Idempotent: files already present are skipped unless --force true.
"""

import sys
import urllib.error
import urllib.request

import boto3
from awsglue.utils import getResolvedOptions

args = getResolvedOptions(sys.argv, ["raw_bucket", "months", "base_url", "force"])
RAW_BUCKET = args["raw_bucket"]
BASE_URL = args["base_url"].rstrip("/")
FORCE = args["force"].lower() == "true"
MONTHS = [m.strip() for m in args["months"].split(",") if m.strip()]

s3 = boto3.client("s3")


def exists(key: str) -> bool:
    try:
        s3.head_object(Bucket=RAW_BUCKET, Key=key)
        return True
    except s3.exceptions.ClientError as e:
        if e.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
            return False
        raise


def land(url: str, key: str) -> None:
    if not FORCE and exists(key):
        print(f"skip   s3://{RAW_BUCKET}/{key} (already landed)")
        return
    print(f"fetch  {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "aws-data-sample-ingest/1.0"})
    with urllib.request.urlopen(req, timeout=300) as resp:
        # Stream straight to S3 (multipart under the hood): nothing is held in memory or on disk.
        s3.upload_fileobj(
            resp,
            RAW_BUCKET,
            key,
            ExtraArgs={"Metadata": {"source-url": url}},
        )
    print(f"landed s3://{RAW_BUCKET}/{key}")


failures = []

land(f"{BASE_URL}/misc/taxi_zone_lookup.csv", "nyc_tlc/taxi_zone_lookup/taxi_zone_lookup.csv")

for month in MONTHS:
    year, mm = month.split("-")
    name = f"yellow_tripdata_{month}.parquet"
    try:
        land(f"{BASE_URL}/trip-data/{name}", f"nyc_tlc/yellow_tripdata/year={year}/month={mm}/{name}")
    except urllib.error.HTTPError as e:
        # Usually means TLC has not published that month yet.
        print(f"ERROR  {name}: HTTP {e.code}")
        failures.append(month)

if failures:
    raise RuntimeError(f"Could not download months: {failures}")

print("ingest complete")
