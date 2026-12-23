#!/usr/bin/env bash
set -euo pipefail

REGION="us-east-1"
ACCOUNT="270641251514"
BACKUP="backstage-idp-restored-backup"

CURRENT_ACCOUNT="$(aws sts get-caller-identity \
  --query Account --output text)"

if [[ "$CURRENT_ACCOUNT" != "$ACCOUNT" ]]; then
  echo "ERROR: Wrong AWS account." >&2
  exit 1
fi

if [[ -n "${RDS_SNAPSHOT_ID:-}" ]]; then
  SNAPSHOT="$RDS_SNAPSHOT_ID"
else
  SNAPSHOT="$(aws rds describe-db-snapshots \
    --region "$REGION" \
    --snapshot-type manual \
    --output json |
    jq -r '
      [.DBSnapshots[]
        | select(
            .DBInstanceIdentifier == "backstage-idp-postgres"
            and (
              (.DBSnapshotIdentifier | startswith("backstage-idp-final-"))
              or
              (.DBSnapshotIdentifier | startswith("backstage-idp-safety-"))
            )
          )
      ]
      | sort_by(.SnapshotCreateTime)
      | last
      | .DBSnapshotIdentifier // empty
    ')"

  if [[ -z "$SNAPSHOT" ]]; then
    SNAPSHOT="$BACKUP"
  fi
fi

aws rds describe-db-snapshots \
  --region "$REGION" \
  --db-snapshot-identifier "$SNAPSHOT" \
  --output json |
  jq -e --arg backup "$BACKUP" '
    .DBSnapshots[0] |
    .Status == "available"
    and .Encrypted == true
    and .SnapshotType == "manual"
    and .Engine == "postgres"
    and (
      .DBInstanceIdentifier == "backstage-idp-postgres"
      or .DBSnapshotIdentifier == $backup
    )
  ' >/dev/null || {
    echo "ERROR: Snapshot $SNAPSHOT failed recovery validation." >&2
    exit 1
  }

echo "$SNAPSHOT"
