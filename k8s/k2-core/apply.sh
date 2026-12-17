#!/usr/bin/env bash
# K-2: apply the core objects for the gateway and the store frontend.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store
ENV_FILE=../../.env   # repo-root .env (git-ignored)

kubectl apply -f 00-namespace.yaml

# Secret: taken from .env when present, otherwise a random key. Never written to disk.
JWT_SIGNING_KEY=""
if [ -f "$ENV_FILE" ]; then
  JWT_SIGNING_KEY=$(grep -E '^JWT_SIGNING_KEY=' "$ENV_FILE" | cut -d= -f2- || true)
fi
if [ -z "$JWT_SIGNING_KEY" ] || [ "${#JWT_SIGNING_KEY}" -lt 32 ]; then
  echo "No usable JWT_SIGNING_KEY in .env; generating a random one."
  JWT_SIGNING_KEY=$(head -c 48 /dev/urandom | base64 | tr -d '\n')
fi
kubectl -n "$NS" create secret generic gateway-secrets \
  --from-literal=Jwt__SigningKey="$JWT_SIGNING_KEY" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - app.kubernetes.io/name=gateway app.kubernetes.io/part-of=devops-store -o yaml \
  | kubectl apply -f -

kubectl apply \
  -f 01-gateway-configmap.yaml \
  -f 03-gateway-deployment.yaml \
  -f 04-gateway-service.yaml \
  -f 05-store-frontend-configmap.yaml \
  -f 06-store-frontend-deployment.yaml \
  -f 07-store-frontend-service.yaml \
  -f 08-ingress.yaml

kubectl -n "$NS" rollout status deployment/gateway --timeout=300s
kubectl -n "$NS" rollout status deployment/store-frontend --timeout=300s
kubectl -n "$NS" get deploy,pods,svc,ingress -o wide
