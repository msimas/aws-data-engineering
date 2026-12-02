#!/usr/bin/env bash
# Run SQL against the lakehouse with Athena and print the result as a table.
#
#   terraform/scripts/athena-query.sh "SELECT * FROM marts.hourly_demand LIMIT 5"
#   terraform/scripts/athena-query.sh terraform/modules/query/sql/02-busiest-pickup-zones.sql
#
# Bare `namespace.table` names resolve against the S3 Tables catalog, so you can skip
# the "s3tablescatalog/<bucket>" prefix. ${catalog}/${curated}/${analytics} placeholders
# in the sql/ files are filled in from Terraform outputs.
set -euo pipefail

arg="${1:?usage: $0 <sql-string | path/to/file.sql>}"
# Read a file argument before changing directory, so paths are relative to where you ran this.
if [[ -f "$arg" ]]; then sql="$(cat "$arg")"; else sql="$arg"; fi

cd "$(dirname "$0")/.." # the root Terraform module, for `terraform output`

REGION="${AWS_REGION:-$(terraform output -raw run_pipeline_command | sed -E 's/.*--region ([^ ]+).*/\1/')}"
WORKGROUP="$(terraform output -raw athena_workgroup)"
CATALOG="$(terraform output -raw athena_catalog)"

sql="${sql//\$\{catalog\}/$CATALOG}"
sql="${sql//\$\{curated\}/curated}"
sql="${sql//\$\{analytics\}/analytics}"
sql="${sql%;*}" # Athena's API rejects a trailing semicolon

qid="$(aws athena start-query-execution \
  --region "$REGION" \
  --work-group "$WORKGROUP" \
  --query-execution-context "Catalog=$CATALOG" \
  --query-string "$sql" \
  --query QueryExecutionId --output text)"

echo "query $qid running..." >&2
while :; do
  state="$(aws athena get-query-execution --region "$REGION" --query-execution-id "$qid" \
    --query QueryExecution.Status.State --output text)"
  case "$state" in
    SUCCEEDED) break ;;
    FAILED | CANCELLED)
      aws athena get-query-execution --region "$REGION" --query-execution-id "$qid" \
        --query QueryExecution.Status.StateChangeReason --output text >&2
      exit 1 ;;
  esac
  sleep 1
done

aws athena get-query-execution --region "$REGION" --query-execution-id "$qid" \
  --query 'QueryExecution.Statistics.[DataScannedInBytes,TotalExecutionTimeInMillis]' \
  --output text | awk '{printf "scanned %.1f MB in %d ms\n", $1/1048576, $2}' >&2

# First row = header. Prints up to 1000 rows; use the console or UNLOAD for bigger results.
aws athena get-query-results --region "$REGION" --query-execution-id "$qid" --output json |
  python3 -c '
import json, sys
rows = [[c.get("VarCharValue", "") for c in r["Data"]] for r in json.load(sys.stdin)["ResultSet"]["Rows"]]
w = [max(len(r[i]) for r in rows) for i in range(len(rows[0]))] if rows else []
for n, r in enumerate(rows):
    print("  ".join(v.ljust(w[i]) for i, v in enumerate(r)))
    if n == 0:
        print("  ".join("-" * x for x in w))
'
