#!/usr/bin/env bash
# ==============================================================
#  scripts/pre-destroy-cleanup.sh — Safe Pre-Teardown Script
# ==============================================================
#  Cleans up dynamic Kubernetes LoadBalancers, AWS ELBs, and
#  orphaned k8s-elb security groups before running Terraform
#  destroy or Jenkinsfile.infra.delete.
# ==============================================================
set -euo pipefail

REGION="${AWS_REGION:-ap-south-1}"
CLUSTER_NAME="${EKS_CLUSTER_NAME:-dcmusic-eks}"
PROJECT_NAME="${PROJECT_NAME:-dcmusic}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
VPC_NAME="${VPC_NAME:-${PROJECT_NAME}-${ENVIRONMENT}-vpc}"

echo "🧹 ====================================================="
echo "🧹  Starting Pre-Destroy Cleanup for ${CLUSTER_NAME}"
echo "🧹 ====================================================="

VPC_ID=""

# 1. Determine VPC ID from EKS cluster directly if cluster exists
if aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" >/dev/null 2>&1; then
    echo "🔧 Found active EKS cluster: ${CLUSTER_NAME}"
    VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" --query "cluster.resourcesVpcConfig.vpcId" --output text 2>/dev/null || echo "")
    echo "📌 VPC ID from EKS: ${VPC_ID}"

    echo "🔧 Connecting to EKS cluster via kubeconfig..."
    aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION" || true

    echo "🗑️ Deleting Kubernetes LoadBalancer services in ${PROJECT_NAME} & monitoring..."
    kubectl delete svc -n "${PROJECT_NAME}" --all --timeout=60s 2>/dev/null || true
    kubectl delete svc -n monitoring --all --timeout=60s 2>/dev/null || true

    echo "⏳ Waiting 25s for AWS to de-register Load Balancer ENIs..."
    sleep 25
else
    echo "ℹ️ Cluster ${CLUSTER_NAME} not found or already deleted. Skipping kubectl cleanup."
fi

# 2. Fallback VPC ID lookup if not obtained from EKS
if [ -z "$VPC_ID" ] || [ "$VPC_ID" = "None" ]; then
    echo "🔍 Looking up VPC by tag: Name=${VPC_NAME}..."
    VPC_ID=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${VPC_NAME}" --region "$REGION" --query "Vpcs[0].VpcId" --output text 2>/dev/null || echo "None")
fi

if [ -z "$VPC_ID" ] || [ "$VPC_ID" = "None" ]; then
    echo "🔍 Looking up VPC by wildcard: *${PROJECT_NAME}*..."
    VPC_ID=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=*${PROJECT_NAME}*" --region "$REGION" --query "Vpcs[0].VpcId" --output text 2>/dev/null || echo "None")
fi

# 3. Clean up any remaining Classic ELBs in the VPC
if [ -n "$VPC_ID" ] && [ "$VPC_ID" != "None" ]; then
    echo "🔍 Checking for active Classic Load Balancers in VPC ${VPC_ID}..."
    ELB_NAMES=$(aws elb describe-load-balancers --region "$REGION" --query "LoadBalancerDescriptions[?VPCId=='${VPC_ID}'].LoadBalancerName" --output text 2>/dev/null || echo "")

    if [ -n "$ELB_NAMES" ]; then
        for elb in $ELB_NAMES; do
            echo "   Deleting Classic Load Balancer: $elb"
            aws elb delete-load-balancer --load-balancer-name "$elb" --region "$REGION" 2>/dev/null || true
        done
        echo "⏳ Waiting 20s for Load Balancer ENIs to release..."
        sleep 20
    else
        echo "✅ No active Classic Load Balancers found."
    fi

    # 4. Clean up orphaned k8s-elb-* Security Groups
    echo "🔍 Checking for orphaned k8s-elb Security Groups in ${VPC_ID}..."
    SG_IDS=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" --region "$REGION" --query 'SecurityGroups[?starts_with(GroupName, `k8s-elb`)].GroupId' --output text 2>/dev/null || echo "")

    if [ -n "$SG_IDS" ]; then
        # Step 4a: Revoke self-referencing and inbound rules first
        for sg in $SG_IDS; do
            echo "   Revoking ingress rules for security group: $sg"
            aws ec2 revoke-security-group-ingress --group-id "$sg" --protocol -1 --source-group "$sg" --region "$REGION" 2>/dev/null || true
        done

        # Step 4b: Delete security groups with retries
        for sg in $SG_IDS; do
            echo "   Deleting security group: $sg"
            for attempt in {1..5}; do
                if aws ec2 delete-security-group --group-id "$sg" --region "$REGION" 2>/dev/null; then
                    echo "   ✅ Successfully deleted $sg"
                    break
                else
                    echo "   ⏳ Retrying deletion of $sg in 5s (attempt $attempt/5)..."
                    sleep 5
                fi
            done
        done
        echo "✅ Orphaned security groups cleanup completed."
    else
        echo "✅ No orphaned k8s-elb security groups found."
    fi
else
    echo "ℹ️ No VPC found matching ${VPC_NAME}. Skipping SG cleanup."
fi

echo ""
echo "✅ ====================================================="
echo "✅  Pre-destroy cleanup complete!"
echo "✅  Safe to run Jenkinsfile.infra.delete or terraform destroy"
echo "✅ ====================================================="
