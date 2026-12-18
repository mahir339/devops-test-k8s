#!/usr/bin/env bash
# K-5: roll out the updated Deployments (RollingUpdate strategy + preStop), then create
# the HPAs, PDBs and the k6 script ConfigMap. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store

echo "== metrics-server (from K-1) must be serving metrics for the HPA"
kubectl -n kube-system rollout status deploy/metrics-server --timeout=120s

echo "== Deployments: zero-downtime RollingUpdate strategy + preStop (files from K-2 / K-4)"
kubectl apply \
  -f ../k2-core/03-gateway-deployment.yaml \
  -f ../k2-core/06-store-frontend-deployment.yaml \
  -f ../k4-app/02-identity-deployment.yaml \
  -f ../k4-app/05-catalog-deployment.yaml
for d in gateway store-frontend identity catalog; do
  kubectl -n "$NS" rollout status "deploy/$d" --timeout=300s
done

echo "== HPA, PodDisruptionBudgets, k6 script"
kubectl apply -f 01-hpa.yaml -f 02-pdb.yaml -f 03-k6-script-configmap.yaml

kubectl -n "$NS" get hpa,pdb
kubectl -n "$NS" get deploy -o wide
echo "Next: ./verify.sh, then ./demo-hpa-loadtest.sh, ./demo-rolling-update.sh, ./demo-pdb.sh"
