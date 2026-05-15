#!/usr/bin/env bash
set -euo pipefail

DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" >/dev/null 2>&1 && pwd )"
cd "$DIR"

CLUSTER_NAME=$(terraform output -raw cluster_name)
REGION=$(terraform output -raw aws_region)

# Configure kubectl to point at the newly created cluster.
aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$REGION"

# Fix EFS root directory permissions so pods can write to the shared volume.
kubectl apply --wait -f fix-efs-file-permissions-job.yaml
kubectl delete --wait -f fix-efs-file-permissions-job.yaml

# Release any stale PV claim ref so the volume can be re-bound.
kubectl patch pv efs-pv --patch '{"spec":{"claimRef": null}}' 2>/dev/null || true
