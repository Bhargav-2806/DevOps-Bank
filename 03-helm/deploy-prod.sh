#!/usr/bin/env bash
# Deploy devops-bank to the bank-prod cluster. Extra args go to helm, e.g. --set networkPolicy.enabled=false
set -euo pipefail
cd "$(dirname "$0")"
kubectl config use-context kind-bank-prod >/dev/null

# Namespace with Pod Security "restricted" enforced (created outside the chart on purpose)
kubectl create namespace bank --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl label namespace bank pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest --overwrite >/dev/null

# DB password: created once, never in git or values files. EKS: AWS Secrets Manager + Secrets Store CSI.
if ! kubectl -n bank get secret bank-db >/dev/null 2>&1; then
  kubectl -n bank create secret generic bank-db --from-literal=password="$(openssl rand -hex 16)"
fi

helm lint devops-bank -f devops-bank/values-prod.yaml
helm upgrade --install devops-bank devops-bank -n bank \
  -f devops-bank/values-prod.yaml --atomic --wait --timeout 5m "$@"
helm -n bank history devops-bank
