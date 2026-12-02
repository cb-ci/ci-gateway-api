#! /bin/bash
set -eo pipefail

source .env
source ./_net-guard-lib.sh

# The EKS public endpoint must be restricted (default would be 0.0.0.0/0).
# Fails before eksctl runs; the machine running this must be inside one of the CIDRs.
ng_validate_cidrs EKS_PUBLIC_ACCESS_CIDRS "${EKS_PUBLIC_ACCESS_CIDRS:-}"

envsubst < eksctl-config.yaml.tpl > eksctl-config.yaml
eksctl create cluster \
    -f eksctl-config.yaml
eksctl utils migrate-to-pod-identity --cluster=$CLUSTER_NAME --region=$AWS_DEFAULT_REGION --approve
aws eks update-kubeconfig --region $AWS_DEFAULT_REGION --name $CLUSTER_NAME
kubectl get nodes
