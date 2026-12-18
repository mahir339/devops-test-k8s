#!/usr/bin/env bash
# K-6: migration Jobs completed, apps run without the initContainer, nightly backup
# CronJob configured with a visible run history and a bound backup PVC.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
PASS=0; FAIL=0
ok()  { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }
jp()  { kubectl -n "$NS" get "$1" -o jsonpath="$2" 2>/dev/null; }
# SQL goes in on stdin, so it needs no extra shell quoting inside the pod
psqlq() { printf '%s\n' "$2" | kubectl -n "$NS" exec -i postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$1" -At' _ "$1" 2>/dev/null; }

echo "== Objects"
kubectl -n "$NS" get jobs,cronjob,pvc
echo
echo "== Checks"

for j in identity-db-migrate catalog-db-migrate; do
  s=$(jp "job/$j" '{.status.succeeded}')
  [ "$s" = 1 ] && ok "job/$j: Complete 1/1 ($(kubectl -n "$NS" logs "job/$j" 2>/dev/null | grep -Eo '[A-Za-z]+DbContext: .*' | tail -n1))" \
    || bad "job/$j not complete (run ./run-migrations.sh)"
done

for db in identity_db catalog_db; do
  m=$(psqlq "$db" "SELECT string_agg(\"MigrationId\", ',') FROM \"__EFMigrationsHistory\"")
  [ -n "$m" ] && ok "$db __EFMigrationsHistory: $m" || bad "$db: no migrations recorded"
done

for d in identity catalog; do
  ic=$(jp "deploy/$d" '{.spec.template.spec.initContainers}')
  r=$(jp "deploy/$d" '{.status.readyReplicas}/{.spec.replicas}')
  [ -z "$ic" ] && ok "deploy/$d: no migrate initContainer (Job owns migrations), $r ready" || bad "deploy/$d still has initContainers"
done

c=$(jp cronjob/postgres-backup '{.spec.schedule}|{.spec.timeZone}|{.spec.concurrencyPolicy}|{.spec.suspend}')
[ "$c" = "0 2 * * *|Asia/Kolkata|Forbid|false" ] && ok "cronjob/postgres-backup: nightly 02:00 Asia/Kolkata, Forbid, not suspended" \
  || bad "cronjob/postgres-backup: '$c'"

last=$(jp cronjob/postgres-backup '{.status.lastSuccessfulTime}')
[ -n "$last" ] && ok "cronjob lastSuccessfulTime: $last" || bad "cronjob has never succeeded (run ./demo-cronjob-history.sh)"

hist=$(kubectl -n "$NS" get jobs -l app.kubernetes.io/name=postgres-backup -o jsonpath='{range .items[?(@.status.succeeded==1)]}{.metadata.name} {end}')
[ -n "$hist" ] && ok "run history: $(echo $hist | wc -w) successful Job(s): $hist" || bad "no successful backup Jobs in history"

p=$(jp pvc/postgres-backups '{.status.phase} {.spec.storageClassName} {.status.capacity.storage}')
[ "${p%% *}" = Bound ] && ok "pvc/postgres-backups: $p" || bad "pvc/postgres-backups: '$p'"

curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://api.localtest.me/api/products/ | grep -q 200 \
  && ok "app still serves GET /api/products/ via Ingress (200)" || bad "GET /api/products/ via Ingress"

for f in k6-migration-job-demo k6-cronjob-backup; do
  e=../docs/evidence/$f.txt
  [ -f "$e" ] && grep -q '^RESULT: PASS' "$e" && ok "evidence $f.txt: $(grep '^RESULT' "$e")" \
    || bad "evidence $f.txt missing or not PASS"
done

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
