#!/usr/bin/env bash
# Installs metrics-server and the F5 NGINX Ingress Controller on bank-prod. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
kubectl config use-context kind-bank-prod

# Images are pre-loaded into the nodes (EKS: pulled from ECR / bank registry)
for img in nginx/nginx-ingress:5.8.2 registry.k8s.io/metrics-server/metrics-server:v0.9.0 nginxinc/nginx-unprivileged:alpine postgres:16-alpine; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img"
  # Docker Desktop's containerd store keeps multi-arch metadata that KIND's `kind load docker-image` cannot import.
  # Saving only the arm64 layer and loading the archive avoids that.
  docker save --platform linux/arm64 -o "${TMPDIR:-/tmp}/img.tar" "$img"
  kind load image-archive "${TMPDIR:-/tmp}/img.tar" --name bank-prod
done
rm -f "${TMPDIR:-/tmp}/img.tar"

helm repo add nginx-stable https://helm.nginx.com/stable >/dev/null
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null
helm repo update >/dev/null

helm upgrade --install metrics-server metrics-server/metrics-server --version 3.14.0 \
  -n kube-system -f values-metrics-server.yaml --atomic --wait

# hostPort is not allowed by Pod Security "baseline/restricted", so this ONE namespace is "privileged"
kubectl create namespace nginx-ingress --dry-run=client -o yaml | kubectl apply -f -
kubectl label namespace nginx-ingress pod-security.kubernetes.io/enforce=privileged --overwrite

helm upgrade --install nginx-ic nginx-stable/nginx-ingress --version 2.9.2 \
  -n nginx-ingress -f values-nginx-ic.yaml --atomic --wait
