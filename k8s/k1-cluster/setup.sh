#!/usr/bin/env bash
# K-1: create the kind cluster and install ingress-nginx + metrics-server.
# Safe to re-run: every step is idempotent.
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER=devops-store
INGRESS_NGINX_VERSION=controller-v1.12.1
METRICS_SERVER_VERSION=v0.7.2

# 1. Cluster
if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --config kind-config.yaml
fi
kubectl config use-context "kind-$CLUSTER"
kubectl wait --for=condition=Ready nodes --all --timeout=180s

# 2. ingress-nginx (kind provider: hostPort 80/443 on the ingress-ready=true node)
kubectl apply -f "https://raw.githubusercontent.com/kubernetes/ingress-nginx/${INGRESS_NGINX_VERSION}/deploy/static/provider/kind/deploy.yaml"
kubectl -n ingress-nginx rollout status deployment ingress-nginx-controller --timeout=300s

# 3. metrics-server. kind kubelets serve self-signed certs, so skip kubelet TLS verification.
kubectl apply -f "https://github.com/kubernetes-sigs/metrics-server/releases/download/${METRICS_SERVER_VERSION}/components.yaml"
if ! kubectl -n kube-system get deployment metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls; then
  kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'
fi
kubectl -n kube-system rollout status deployment metrics-server --timeout=300s

echo
kubectl get nodes -o wide
