#!/usr/bin/env bash
# K-6: run the DB migration Jobs (identity_db, catalog_db) and wait until both Complete.
# Run it before every release of identity/catalog. Also called by k4-app/apply.sh.
# Needs: PostgreSQL (K-3) and the identity/catalog ConfigMaps + Secrets (K-4).
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store
JOBS="identity-db-migrate catalog-db-migrate"

kubectl -n "$NS" rollout status statefulset/postgres --timeout=180s

# Jobs are immutable: delete the previous run, then create a fresh one.
for job in $JOBS; do
  kubectl -n "$NS" delete job "$job" --ignore-not-found --wait=true
done
kubectl apply -f 01-identity-migrate-job.yaml -f 02-catalog-migrate-job.yaml

# Wait for Complete, but stop early when a Job has Failed (all retries used up).
for job in $JOBS; do
  for _ in $(seq 1 150); do
    s=$(kubectl -n "$NS" get job "$job" -o jsonpath='{.status.succeeded}')
    f=$(kubectl -n "$NS" get job "$job" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}')
    [ "$s" = "1" ] && break
    if [ "$f" = "True" ]; then
      echo "ERROR: job/$job failed" >&2
      kubectl -n "$NS" describe job "$job" | tail -n 15 >&2
      kubectl -n "$NS" logs "job/$job" --tail=40 >&2 || true
      exit 1
    fi
    sleep 2
  done
  [ "$s" = "1" ] || { echo "ERROR: job/$job did not complete within 5 minutes" >&2; exit 1; }
done

kubectl -n "$NS" get jobs -l app.kubernetes.io/component=db-migration
for job in $JOBS; do
  echo "-- $job: $(kubectl -n "$NS" logs "job/$job" | grep -Eo '[A-Za-z]+DbContext: .*' | tail -n 1)"
done
