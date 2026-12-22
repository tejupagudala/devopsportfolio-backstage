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
    --query "sort_by(DBSnapshots[?starts_with(DBSnapshotIdentifier, 'backstage-idp-final-')], &SnapshotCreateTime)[-1].DBSnapshotIdentifier" \
    --output text)"

  if [[ -z "$SNAPSHOT" || "$SNAPSHOT" == "None" ]]; then
    SNAPSHOT="$BACKUP"
  fi
fi

STATUS="$(aws rds describe-db-snapshots \
  --region "$REGION" \
  --db-snapshot-identifier "$SNAPSHOT" \
  --query 'DBSnapshots[0].Status' \
  --output text)"

if [[ "$STATUS" != "available" ]]; then
  echo "ERROR: Snapshot $SNAPSHOT is not available." >&2
  exit 1
fi

echo "$SNAPSHOT"
