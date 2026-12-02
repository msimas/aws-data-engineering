"""Container entrypoint.

  lakehouse ingest [--months 2025-01,2025-02] [--force]   TLC files -> raw bucket
  lakehouse load   [--months 2025-01,2025-02]             raw bucket -> curated.* (Iceberg, S3 Tables)
  lakehouse dbt    [dbt args...]                          curated.* -> analytics.*, marts.* (default: build)

--months defaults to $TAXI_MONTHS. A non-zero exit fails the ECS task, and so the Step Functions step.
"""

import argparse
import sys


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="lakehouse", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_ingest = sub.add_parser("ingest", help="download TLC files into the raw bucket")
    p_ingest.add_argument("--months", help="comma-separated YYYY-MM (default: $TAXI_MONTHS)")
    p_ingest.add_argument("--force", action="store_true", help="re-download files already landed")

    p_load = sub.add_parser("load", help="load raw files into curated Iceberg tables")
    p_load.add_argument("--months", help="comma-separated YYYY-MM (default: $TAXI_MONTHS)")

    p_dbt = sub.add_parser("dbt", help="run dbt (arguments are passed through)", add_help=False)
    p_dbt.add_argument("dbt_args", nargs=argparse.REMAINDER)

    args = parser.parse_args(argv)

    if args.command == "dbt":
        from lakehouse import dbt_job

        return dbt_job.run(args.dbt_args)

    from lakehouse.config import Settings

    settings = Settings()
    months = [m.strip() for m in args.months.split(",")] if args.months else settings.months

    if args.command == "ingest":
        from lakehouse import ingest

        ingest.run(settings, months, force=args.force)
    elif args.command == "load":
        from lakehouse import load

        load.run(settings, months)
    return 0


if __name__ == "__main__":
    sys.exit(main())
