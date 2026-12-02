"""Land the public NYC TLC files in the raw (bronze) bucket, unchanged.

Layout written:
  s3://<raw>/nyc_tlc/yellow_tripdata/year=YYYY/month=MM/yellow_tripdata_YYYY-MM.parquet
  s3://<raw>/nyc_tlc/taxi_zone_lookup/taxi_zone_lookup.csv

Idempotent: files already present are skipped unless force=True.
"""

import urllib.error
import urllib.request

import boto3
from botocore.exceptions import ClientError

from lakehouse.config import Settings

USER_AGENT = "aws-data-sample-ingest/1.0"


def run(settings: Settings, months: list[str], force: bool = False) -> None:
    s3 = boto3.client("s3", region_name=settings.region)
    bucket = settings.raw_bucket

    def exists(key: str) -> bool:
        try:
            s3.head_object(Bucket=bucket, Key=key)
            return True
        except ClientError as e:
            if e.response["Error"]["Code"] in ("404", "NoSuchKey", "NotFound"):
                return False
            raise

    def land(url: str, key: str) -> None:
        if not force and exists(key):
            print(f"skip   s3://{bucket}/{key} (already landed)", flush=True)
            return
        print(f"fetch  {url}", flush=True)
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        with urllib.request.urlopen(req, timeout=300) as resp:
            # Stream straight to S3 (multipart under the hood): nothing is held in memory or on disk.
            s3.upload_fileobj(resp, bucket, key, ExtraArgs={"Metadata": {"source-url": url}})
        print(f"landed s3://{bucket}/{key}", flush=True)

    base = settings.tlc_base_url
    land(f"{base}/misc/taxi_zone_lookup.csv", f"{settings.raw_prefix}/taxi_zone_lookup/taxi_zone_lookup.csv")

    failures = []
    for month in months:
        year, mm = month.split("-")
        name = f"yellow_tripdata_{month}.parquet"
        try:
            land(
                f"{base}/trip-data/{name}",
                f"{settings.raw_prefix}/yellow_tripdata/year={year}/month={mm}/{name}",
            )
        except urllib.error.HTTPError as e:
            # Usually means TLC has not published that month yet.
            print(f"ERROR  {name}: HTTP {e.code}", flush=True)
            failures.append(month)

    if failures:
        raise RuntimeError(f"Could not download months: {failures}")
    print("ingest complete", flush=True)
