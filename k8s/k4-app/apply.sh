#!/usr/bin/env bash
# K-4: deploy Identity and Catalog next to the K-2 Gateway + store frontend (FE), using the
# K-3 PostgreSQL. The K-2 Ingress already publishes store.localtest.me (FE) and
# api.localtest.me (Gateway), and the Gateway routes to the Services created here.
# Requires K-2 and K-3 to be applied first. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store

kubectl -n "$NS" rollout status statefulset/postgres --timeout=120s   # K-3 dependency

./create-secrets.sh
kubectl apply -f 01-identity-configmap.yaml -f 04-catalog-configmap.yaml

# Since K-6 the DB migrations run as Jobs (they used to be initContainers); the apps
# refuse to start with pending migrations, so the Jobs must complete first.
../k6-jobs/run-migrations.sh

kubectl apply -f 02-identity-deployment.yaml -f 03-identity-service.yaml
kubectl apply -f 05-catalog-deployment.yaml  -f 06-catalog-service.yaml

for d in identity catalog gateway store-frontend; do
  kubectl -n "$NS" rollout status deployment/"$d" --timeout=300s
done
kubectl -n "$NS" get deploy,pods -o wide
