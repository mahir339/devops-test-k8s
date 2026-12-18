#!/usr/bin/env bash
# K-6 Done When: "CronJob run history visible".
# A nightly schedule would need days to build a history, so for the demo the schedule is
# set to every minute until RUNS scheduled backups have succeeded, then the nightly
# schedule is restored from the YAML. Afterwards: backup files on the PVC, checksums,
# and a real restore of catalog_db into a scratch database.
# Output is saved to ../docs/evidence/k6-cronjob-backup.txt.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
CJ=postgres-backup
RUNS=${1:-3}
OUT=../docs/evidence/k6-cronjob-backup.txt
mkdir -p ../docs/evidence
exec > >(tee "$OUT") 2>&1

restore_schedule() { kubectl apply -f 05-backup-cronjob.yaml >/dev/null; }
trap restore_schedule EXIT
step() { echo; echo "=================== $(date '+%H:%M:%S')  $*"; }
succeeded() {
  kubectl -n "$NS" get jobs -l app.kubernetes.io/name="$CJ" \
    -o jsonpath='{range .items[?(@.status.succeeded==1)]}{.metadata.name}{"\n"}{end}' | grep -c . || true
}

echo "# K-6 backup CronJob run history   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
kubectl -n "$NS" get cronjob "$CJ"

step "1. Demo mode: schedule every minute until $RUNS scheduled runs succeeded"
kubectl -n "$NS" patch cronjob "$CJ" --type=merge -p '{"spec":{"schedule":"* * * * *"}}'
for _ in $(seq 1 60); do
  sleep 10
  n=$(succeeded)
  echo "  $(date '+%H:%M:%S')  successful runs: $n"
  [ "$n" -ge "$RUNS" ] && break
done
# let a run that may have just started finish, so the history is clean
for _ in $(seq 1 30); do
  [ -z "$(kubectl -n "$NS" get jobs -l app.kubernetes.io/name="$CJ" -o jsonpath='{.items[?(@.status.active==1)].metadata.name}')" ] && break
  sleep 3
done

step "2. Nightly schedule restored from 05-backup-cronjob.yaml"
restore_schedule
kubectl -n "$NS" get cronjob "$CJ"
echo "schedule: $(kubectl -n "$NS" get cronjob "$CJ" -o jsonpath='{.spec.schedule} ({.spec.timeZone})')"
echo "lastScheduleTime:   $(kubectl -n "$NS" get cronjob "$CJ" -o jsonpath='{.status.lastScheduleTime}')"
echo "lastSuccessfulTime: $(kubectl -n "$NS" get cronjob "$CJ" -o jsonpath='{.status.lastSuccessfulTime}')"

step "3. Run history (Jobs created by the CronJob)"
kubectl -n "$NS" get jobs -l app.kubernetes.io/name="$CJ" \
  -o custom-columns='JOB:.metadata.name,OWNER:.metadata.ownerReferences[0].kind,STATUS:.status.conditions[0].type,COMPLETIONS:.status.succeeded,START:.status.startTime,END:.status.completionTime'
echo
kubectl -n "$NS" get events --field-selector involvedObject.kind=CronJob,involvedObject.name="$CJ" \
  --sort-by=.lastTimestamp -o custom-columns='TIME:.lastTimestamp,REASON:.reason,MESSAGE:.message' | tail -n 12

step "4. Log of the latest backup run"
LAST=$(kubectl -n "$NS" get jobs -l app.kubernetes.io/name="$CJ" --sort-by=.status.startTime -o jsonpath='{.items[-1:].metadata.name}')
kubectl -n "$NS" logs "job/$LAST"

step "5. Backup files on the PVC"
kubectl -n "$NS" get pvc postgres-backups
kubectl -n "$NS" delete pod backup-inspect --ignore-not-found --wait=true >/dev/null
cat <<'EOF' | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: backup-inspect
  namespace: devops-store
  labels: {app.kubernetes.io/name: backup-inspect, app.kubernetes.io/part-of: devops-store}
spec:
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70}
  containers:
    - name: inspect
      image: postgres:17-alpine
      command: ["sleep", "600"]
      env:
        - {name: PGHOST, value: postgres}
        - {name: PGDATABASE, value: postgres}
        - name: PGUSER
          valueFrom: {secretKeyRef: {name: postgres-secrets, key: POSTGRES_USER}}
        - name: PGPASSWORD
          valueFrom: {secretKeyRef: {name: postgres-secrets, key: POSTGRES_PASSWORD}}
      volumeMounts: [{name: backups, mountPath: /backups, readOnly: true}]
      resources: {requests: {cpu: 50m, memory: 64Mi}, limits: {cpu: 500m, memory: 256Mi}}
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
  volumes:
    - name: backups
      persistentVolumeClaim: {claimName: postgres-backups, readOnly: true}
EOF
kubectl -n "$NS" wait --for=condition=Ready pod/backup-inspect --timeout=120s >/dev/null
X() { kubectl -n "$NS" exec backup-inspect -- sh -c "$1"; }
X 'ls -l /backups; echo; ls -l /backups/latest/'
echo
echo "-- checksums:"
X 'cd /backups/latest && sha256sum -c SHA256SUMS'
SUMS_OK=$?

step "6. Restore test: latest catalog_db.dump -> scratch database k6_restore_check"
X 'dropdb --if-exists k6_restore_check && createdb k6_restore_check'
X 'pg_restore --no-owner --no-privileges -d k6_restore_check /backups/latest/catalog_db.dump' \
  && echo "pg_restore: OK" || echo "pg_restore reported errors"
LIVE=$(X "psql -d catalog_db -Atc 'SELECT count(*) FROM products'")
RESTORED=$(X "psql -d k6_restore_check -Atc 'SELECT count(*) FROM products'")
echo "products in live catalog_db: $LIVE   products in restored copy: $RESTORED"
X "psql -d k6_restore_check -Atc 'SELECT id, name FROM products ORDER BY id LIMIT 3'"
X 'dropdb k6_restore_check' && echo "scratch database dropped"
kubectl -n "$NS" delete pod backup-inspect --wait=false >/dev/null

N=$(succeeded); SCHED=$(kubectl -n "$NS" get cronjob "$CJ" -o jsonpath='{.spec.schedule}')
echo
echo "Successful scheduled runs in history: $N   schedule now: '$SCHED'"
if [ "$N" -ge "$RUNS" ] && [ "$SCHED" = "0 2 * * *" ] && [ "$SUMS_OK" = 0 ] \
   && [ -n "$LIVE" ] && [ "$LIVE" = "$RESTORED" ]; then
  echo "RESULT: PASS - CronJob run history visible, backups on PVC verified, restore matches live data"
else
  echo "RESULT: FAIL"; exit 1
fi
