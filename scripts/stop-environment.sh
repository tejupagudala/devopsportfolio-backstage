
#!/usr/bin/env bash
set -euo pipefail

REGION="us-east-1"
CLUSTER="backstage-idp"
ACCOUNT="270641251514"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "Checking AWS account..."
CURRENT_ACCOUNT="$(aws sts get-caller-identity \
  --query Account --output text)"

if [[ "$CURRENT_ACCOUNT" != "$ACCOUNT" ]]; then
  echo "ERROR: Wrong AWS account."
  exit 1
fi

echo "Checking latest recovery snapshot..."

BACKUP="$(RDS_SNAPSHOT_ID="" bash scripts/select-recovery-snapshot.sh)"

echo "Recovery snapshot verified: $BACKUP"

read -r -p \
  "Type DESTROY to shut down the Backstage environment: " \
  CONFIRM

if [[ "$CONFIRM" != "DESTROY" ]]; then
  echo "Cancelled."
  exit 0
fi

echo "Connecting to EKS..."

aws eks update-kubeconfig \
  --region "$REGION" \
  --name "$CLUSTER"

VPC_ID="$(terraform -chdir=infrastructure/environment output -raw vpc_id)"

echo "Checking load balancers in VPC: $VPC_ID"

ALB_ARNS="$(aws elbv2 describe-load-balancers \
  --region "$REGION" \
  --query "LoadBalancers[?VpcId=='${VPC_ID}'].LoadBalancerArn" \
  --output text)"

FINAL_SNAPSHOT="$(terraform -chdir=infrastructure/environment show -json |
  jq -er '.values.root_module.resources[]
    | select(.address == "aws_db_instance.backstage")
    | .values.final_snapshot_identifier
    | select(type == "string" and length > 0)')"

if [[ "$FINAL_SNAPSHOT" != backstage-idp-final-* ]]; then
  echo "ERROR: Invalid final snapshot identifier."
  exit 1
fi

echo "Final RDS snapshot: $FINAL_SNAPSHOT"

SNAPSHOT_COUNT="$(aws rds describe-db-snapshots \
  --region "$REGION" \
  --snapshot-type manual \
  --query "length(DBSnapshots[?DBSnapshotIdentifier=='${FINAL_SNAPSHOT}'])" \
  --output text)"

if [[ "$SNAPSHOT_COUNT" != "0" ]]; then
  echo "ERROR: Final snapshot name already exists."
  exit 1
fi

echo "Final snapshot name verified and available."

echo "Checking Argo CD synchronization policy..."

kubectl get application backstage -n argocd -o json |
  jq -e '
    .spec.syncPolicy.automated == null
    and .operation == null
  ' >/dev/null || {
    echo "ERROR: Argo CD automation or sync operation active."
    exit 1
  }

echo "Gracefully stopping Backstage..."

kubectl scale deployment backstage \
  -n backstage --replicas=0

kubectl wait --for=delete pod \
  -n backstage \
  -l app=backstage \
  --timeout=300s

POD_COUNT="$(kubectl get pods -n backstage \
  -l app=backstage -o json |
  jq '.items | length')"

if [[ "$POD_COUNT" != "0" ]]; then
  echo "ERROR: Backstage pods still exist."
  exit 1
fi

SAFETY_SNAPSHOT="backstage-idp-safety-$(date -u +%Y%m%d%H%M%S)"

echo "Creating fresh safety snapshot: $SAFETY_SNAPSHOT"

aws rds create-db-snapshot \
  --region "$REGION" \
  --db-instance-identifier backstage-idp-postgres \
  --db-snapshot-identifier "$SAFETY_SNAPSHOT" \
  --query 'DBSnapshot.DBSnapshotIdentifier' \
  --output text

echo "Waiting for safety snapshot..."

aws rds wait db-snapshot-available \
  --region "$REGION" \
  --db-snapshot-identifier "$SAFETY_SNAPSHOT"

aws rds describe-db-snapshots \
  --region "$REGION" \
  --db-snapshot-identifier "$SAFETY_SNAPSHOT" \
  --output json |
  jq -e '
    .DBSnapshots[0] |
    .Status == "available"
    and .Encrypted == true
    and .DBInstanceIdentifier == "backstage-idp-postgres"
  ' >/dev/null

echo "Fresh encrypted recovery snapshot verified."
echo "Safety snapshot: $SAFETY_SNAPSHOT"
echo "Removing Backstage Ingress resources..."

kubectl delete ingress --all \
  --namespace backstage \
  --wait=true --timeout=10m

for ALB_ARN in $ALB_ARNS; do
  if [[ "$ALB_ARN" != "None" ]]; then
    echo "Waiting for load balancer deletion: $ALB_ARN"

    aws elbv2 wait load-balancers-deleted \
      --region "$REGION" \
      --load-balancer-arns "$ALB_ARN"
  fi
done

REMAINING="$(aws elbv2 describe-load-balancers \
  --region "$REGION" \
  --query "length(LoadBalancers[?VpcId=='${VPC_ID}'])" \
  --output text)"

if [[ "$REMAINING" != "0" ]]; then
  echo "ERROR: Load balancers remain in the environment VPC."
  exit 1
fi

echo "ALB cleanup completed."

MY_IP="$(curl -4 -fsS https://checkip.amazonaws.com \
  | tr -d '\n')"


echo "Destroying temporary infrastructure..."

umask 077
PLAN_FILE="$(mktemp /tmp/backstage-destroy.XXXXXX)"
trap 'rm -f "$PLAN_FILE"' EXIT

terraform -chdir=infrastructure/environment plan \
  -destroy \
  -out="$PLAN_FILE" \
  -var="eks_public_access_cidrs=[\"$MY_IP/32\"]" \
  -var="rds_final_snapshot_identifier=$FINAL_SNAPSHOT"

echo "Validating destruction plan..."

terraform -chdir=infrastructure/environment show -json "$PLAN_FILE" |
  jq -e --arg snapshot "$FINAL_SNAPSHOT" '
    [.resource_changes[] | select(.mode == "managed")] as $resources
    | ($resources | length > 0)
    and ($resources | all(.change.actions == ["delete"]))
    and ($resources | any(
      .address == "aws_db_instance.backstage"
      and .change.before.skip_final_snapshot == false
      and .change.before.final_snapshot_identifier == $snapshot
    ))
  ' >/dev/null

echo "Destruction plan validation passed."

read -r -p "Type APPLY to execute the destruction plan: " APPROVAL

if [[ "$APPROVAL" != "APPLY" ]]; then
  echo "Destruction cancelled. Backstage remains stopped."
  echo "Safety snapshot: $SAFETY_SNAPSHOT"
  exit 0
fi

terraform -chdir=infrastructure/environment apply "$PLAN_FILE"

echo "Terraform destroy command finished."

echo "Waiting for final RDS snapshot..."

aws rds wait db-snapshot-available \
  --region "$REGION" \
  --db-snapshot-identifier "$FINAL_SNAPSHOT"

echo "Verifying final recovery snapshot..."

aws rds describe-db-snapshots \
  --region "$REGION" \
  --db-snapshot-identifier "$FINAL_SNAPSHOT" \
  --query 'DBSnapshots[0].{Snapshot:DBSnapshotIdentifier,Status:Status,Encrypted:Encrypted}' \
  --output table

LATEST="$(RDS_SNAPSHOT_ID="" bash scripts/select-recovery-snapshot.sh)"

if [[ "$LATEST" != "$FINAL_SNAPSHOT" ]]; then
  echo "ERROR: Latest recovery snapshot does not match final snapshot."
  exit 1
fi

echo "Verifying infrastructure removal..."

STATE_RESOURCES="$(terraform -chdir=infrastructure/environment state list)"

if [[ -n "$STATE_RESOURCES" ]]; then
  echo "ERROR: Terraform state still contains resources."
  echo "$STATE_RESOURCES"
  exit 1
fi

VPC_COUNT="$(aws ec2 describe-vpcs \
  --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --query 'length(Vpcs)' \
  --output text)"

if [[ "$VPC_COUNT" != "0" ]]; then
  echo "ERROR: Environment VPC still exists."
  exit 1
fi

NAT_COUNT="$(aws ec2 describe-nat-gateways \
  --region "$REGION" \
  --filter "Name=vpc-id,Values=$VPC_ID" \
  --query "length(NatGateways[?State!='deleted'])" \
  --output text)"

if [[ "$NAT_COUNT" != "0" ]]; then
  echo "ERROR: NAT Gateway cleanup is incomplete."
  exit 1
fi

echo "Infrastructure removal checks passed."

echo "Shutdown completed."
echo "Verified recovery snapshot: $FINAL_SNAPSHOT"
echo "Previous recovery snapshot retained: $BACKUP"
