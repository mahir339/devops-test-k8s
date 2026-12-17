#!/usr/bin/env bash
# K-3 Step 1: create the PostgreSQL and RabbitMQ Secrets from the repo-root .env.
# Values are never written to disk or printed. Safe to re-run (create --dry-run | apply).
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store
ENV_FILE=../../.env

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found. Run: cp .env.example .env and set real values." >&2; exit 1; }

# Read KEY=value from .env without 'source' (so odd characters can't run as shell code).
get() { grep -E "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- ; }

require() {
  local name=$1 value=$2 min=$3
  if [ -z "$value" ] || [[ "$value" == replace_with* ]] || [ "${#value}" -lt "$min" ]; then
    echo "ERROR: $name in .env is missing, still a placeholder, or shorter than $min chars." >&2
    exit 1
  fi
}

PG_USER=$(get POSTGRES_USER);            require POSTGRES_USER "$PG_USER" 3
PG_PASS=$(get POSTGRES_PASSWORD);        require POSTGRES_PASSWORD "$PG_PASS" 16
MQ_USER=$(get RABBITMQ_DEFAULT_USER);    require RABBITMQ_DEFAULT_USER "$MQ_USER" 3
MQ_PASS=$(get RABBITMQ_DEFAULT_PASS);    require RABBITMQ_DEFAULT_PASS "$MQ_PASS" 16
MQ_COOKIE=$(get RABBITMQ_ERLANG_COOKIE); require RABBITMQ_ERLANG_COOKIE "$MQ_COOKIE" 32

kubectl get namespace "$NS" >/dev/null   # fails clearly if K-2's namespace is missing

kubectl -n "$NS" create secret generic postgres-secrets \
  --from-literal=POSTGRES_USER="$PG_USER" \
  --from-literal=POSTGRES_PASSWORD="$PG_PASS" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - app.kubernetes.io/name=postgres app.kubernetes.io/part-of=devops-store -o yaml \
  | kubectl apply -f -

kubectl -n "$NS" create secret generic rabbitmq-secrets \
  --from-literal=RABBITMQ_DEFAULT_USER="$MQ_USER" \
  --from-literal=RABBITMQ_DEFAULT_PASS="$MQ_PASS" \
  --from-literal=RABBITMQ_ERLANG_COOKIE="$MQ_COOKIE" \
  --dry-run=client -o yaml \
  | kubectl label --local -f - app.kubernetes.io/name=rabbitmq app.kubernetes.io/part-of=devops-store -o yaml \
  | kubectl apply -f -

echo "Secrets ready in namespace $NS:"
kubectl -n "$NS" get secret postgres-secrets rabbitmq-secrets
