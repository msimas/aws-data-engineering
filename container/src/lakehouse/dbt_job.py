"""Run dbt in-process, then copy its run artifacts to S3.

Arguments are passed to dbt unchanged (default `build`), so the Step Functions task or
`aws ecs run-task --overrides` can run any dbt command, e.g. ["dbt", "build", "--select", "hourly_demand+"].

When DBT_ARTIFACTS_URI is set, manifest.json, run_results.json and dbt.log go to
<DBT_ARTIFACTS_URI>/<UTC timestamp>/ for debugging and lineage tools.
"""

import os
import sys
from datetime import UTC, datetime
from pathlib import Path

import boto3

ARTIFACTS = ["target/manifest.json", "target/run_results.json", "logs/dbt.log"]


def project_dir() -> Path:
    return Path(os.environ.get("DBT_PROJECT_DIR", Path.cwd() / "dbt")).resolve()


def upload_artifacts(base_uri: str, project: Path) -> None:
    bucket, _, prefix = base_uri.removeprefix("s3://").partition("/")
    run_id = datetime.now(UTC).strftime("%Y%m%dT%H%M%SZ")
    s3 = boto3.client("s3")
    for rel in ARTIFACTS:
        path = project / rel
        if path.exists():
            key = "/".join(p for p in (prefix.rstrip("/"), run_id, path.name) if p)
            s3.upload_file(str(path), bucket, key)
            print(f"uploaded s3://{bucket}/{key}", flush=True)


def run(args: list[str]) -> int:
    from dbt.cli.main import dbtRunner  # heavy import; only when needed

    project = project_dir()
    args = args or ["build"]
    full = [
        *args,
        "--project-dir",
        str(project),
        "--profiles-dir",
        os.environ.get("DBT_PROFILES_DIR", str(project)),
    ]
    print("dbt", " ".join(full), flush=True)

    os.chdir(project)  # dbt writes target/ and logs/ relative to the project
    result = dbtRunner().invoke(full)

    if uri := os.environ.get("DBT_ARTIFACTS_URI"):
        try:
            upload_artifacts(uri, project)
        except Exception as exc:  # noqa: BLE001 - artifacts are best effort; never mask dbt's result
            print(f"artifact upload failed: {exc}", file=sys.stderr, flush=True)

    if result.exception is not None:
        print(f"dbt error: {result.exception}", file=sys.stderr, flush=True)
        return 2
    return 0 if result.success else 1
