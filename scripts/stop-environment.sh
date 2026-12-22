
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

FINAL_SNAPSHOT="backstage-idp-final-$(date -u +%Y%m%d%H%M%S)"

echo "Final RDS snapshot: $FINAL_SNAPSHOT"
echo "Destroying temporary infrastructure..."

terraform -chdir=infrastructure/environment destroy \
  -var="eks_public_access_cidrs=[\"$MY_IP/32\"]" \
  -var="rds_final_snapshot_identifier=$FINAL_SNAPSHOT"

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
