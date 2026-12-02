"""Job settings, read lazily from the environment (set by the ECS task definitions in ../../ecs.tf).

Each command only needs the variables it touches, e.g. `ingest` never reads TABLE_BUCKET.
"""

import os


def _env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name) or default
    if not value:
        raise SystemExit(f"missing required environment variable {name}")
    return value


class Settings:
    raw_prefix = "nyc_tlc"

    @property
    def region(self) -> str:
        return _env("AWS_REGION")

    @property
    def raw_bucket(self) -> str:
        return _env("RAW_BUCKET")

    @property
    def months(self) -> list[str]:
        return [m.strip() for m in _env("TAXI_MONTHS").split(",") if m.strip()]

    @property
    def tlc_base_url(self) -> str:
        return _env("TLC_BASE_URL", "https://d37ci6vzurychx.cloudfront.net").rstrip("/")

    @property
    def account_id(self) -> str:
        return _env("AWS_ACCOUNT_ID")

    @property
    def table_bucket(self) -> str:
        return _env("TABLE_BUCKET")

    @property
    def curated_namespace(self) -> str:
        return _env("CURATED_NAMESPACE", "curated")
