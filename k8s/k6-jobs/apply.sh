#!/usr/bin/env bash
# K-6: migration Jobs first, then the identity/catalog Deployments without the old
# migrate initContainer, then the nightly backup CronJob with its PVC. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store

echo "== 1. DB migration Jobs"
./run-migrations.sh

echo "== 2. identity/catalog Deployments (migrations no longer in an initContainer)"
kubectl apply -f ../k4-app/02-identity-deployment.yaml -f ../k4-app/05-catalog-deployment.yaml
kubectl -n "$NS" rollout status deploy/identity --timeout=300s
kubectl -n "$NS" rollout status deploy/catalog --timeout=300s

echo "== 3. Backup PVC, script and nightly CronJob"
kubectl apply -f 03-backup-pvc.yaml -f 04-backup-script-configmap.yaml -f 05-backup-cronjob.yaml

kubectl -n "$NS" get jobs,cronjob,pvc
echo "The PVC stays Pending until the first backup runs (WaitForFirstConsumer)."
echo "Next: ./demo-cronjob-history.sh  (or a one-off backup:"
echo "  kubectl -n $NS create job --from=cronjob/postgres-backup postgres-backup-manual-\$(date +%s))"
