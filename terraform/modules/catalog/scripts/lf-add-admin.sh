#!/usr/bin/env bash
# Adds a principal to the Lake Formation data lake administrators WITHOUT touching other settings.
# put-data-lake-settings replaces the whole settings object, so this reads it, appends, and writes it
# back. aws_lakeformation_data_lake_settings would overwrite the admins SMUS registered (and reset
# them on destroy), which is why that resource isn't used here.
set -euo pipefail
REGION="$1"
PRINCIPAL="$2"

current="$(aws lakeformation get-data-lake-settings --region "$REGION" --query DataLakeSettings --output json)"
updated="$(PRINCIPAL="$PRINCIPAL" python3 -c '
import json, os, sys
s = json.load(sys.stdin)
admins = s.setdefault("DataLakeAdmins", [])
p = os.environ["PRINCIPAL"]
if any(a.get("DataLakePrincipalIdentifier") == p for a in admins):
    print("UNCHANGED")
else:
    admins.append({"DataLakePrincipalIdentifier": p})
    print(json.dumps(s))
' <<<"$current")"

if [[ "$updated" == "UNCHANGED" ]]; then
  echo "$PRINCIPAL is already a Lake Formation admin"
else
  aws lakeformation put-data-lake-settings --region "$REGION" --data-lake-settings "$updated"
  echo "added $PRINCIPAL as a Lake Formation admin"
fi
