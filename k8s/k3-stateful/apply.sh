#!/usr/bin/env bash
# K-3: PostgreSQL + RabbitMQ as StatefulSets with persistent volumes.
# Safe to re-run: Secrets are re-created from .env, everything else is kubectl apply.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store

# 1. Secrets from the git-ignored .env (never written to disk)
./create-secrets.sh

# 2. PostgreSQL: init SQL, Services, StatefulSet (+ PVC data-postgres-0)
kubectl apply -f 01-postgres-init-configmap.yaml \
              -f 02-postgres-services.yaml \
              -f 03-postgres-statefulset.yaml

# 3. RabbitMQ: Services, StatefulSet (+ PVC data-rabbitmq-0), management UI Ingress
kubectl apply -f 04-rabbitmq-services.yaml \
              -f 05-rabbitmq-statefulset.yaml \
              -f 06-rabbitmq-ingress.yaml

kubectl -n "$NS" rollout status statefulset/postgres --timeout=300s
kubectl -n "$NS" rollout status statefulset/rabbitmq --timeout=300s

kubectl -n "$NS" get sts,pods,pvc -l 'app.kubernetes.io/name in (postgres,rabbitmq)' -o wide
