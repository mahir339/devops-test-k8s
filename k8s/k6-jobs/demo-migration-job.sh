#!/usr/bin/env bash
# K-6 Done When: "Job completes" - shown on a database that really needs migrating.
# The real catalog_db is already migrated (the Job then only logs "up to date"), so this
# demo creates an EMPTY scratch database, runs the same catalog migration Job image
# against it, and checks that the Job created the schema and the 6 seed products.
# The connection string is built inside the pod from the postgres-secrets keys
# ($(VAR) expansion), so no password appears in this script or its output.
# Output is saved to ../docs/evidence/k6-migration-job-demo.txt.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
DB=k6_migration_check
JOB=catalog-db-migrate-demo
OUT=../docs/evidence/k6-migration-job-demo.txt
mkdir -p ../docs/evidence
exec > >(tee "$OUT") 2>&1

PSQL() { printf '%s\n' "$2" | kubectl -n "$NS" exec -i postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$1" -At' _ "$1"; }
IMAGE=$(kubectl apply --dry-run=client -f 02-catalog-migrate-job.yaml -o jsonpath='{.spec.template.spec.containers[0].image}')

echo "# K-6 migration Job on an empty database   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "== 1. Create empty database $DB"
PSQL postgres "DROP DATABASE IF EXISTS $DB;" >/dev/null
PSQL postgres "CREATE DATABASE $DB;"
echo "tables before: $(PSQL "$DB" "SELECT count(*) FROM information_schema.tables WHERE table_schema='public'")"

echo; echo "== 2. Run the migration Job (same image + args as 02-catalog-migrate-job.yaml)"
kubectl -n "$NS" delete job "$JOB" --ignore-not-found --wait=true >/dev/null
cat <<EOF | kubectl apply -f -
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB
  namespace: $NS
  labels: {app.kubernetes.io/name: $JOB, app.kubernetes.io/component: db-migration, app.kubernetes.io/part-of: devops-store}
spec:
  backoffLimit: 1
  activeDeadlineSeconds: 300
  ttlSecondsAfterFinished: 600
  template:
    spec:
      restartPolicy: Never
      securityContext: {runAsNonRoot: true, runAsUser: 10001, runAsGroup: 10001}
      containers:
        - name: migrate
          image: $IMAGE
          args: ["--migrate"]
          envFrom:
            - configMapRef: {name: catalog-config}
          env:
            - name: PG_USER
              valueFrom: {secretKeyRef: {name: postgres-secrets, key: POSTGRES_USER}}
            - name: PG_PASS
              valueFrom: {secretKeyRef: {name: postgres-secrets, key: POSTGRES_PASSWORD}}
            - name: ConnectionStrings__CatalogDb
              value: "Host=postgres;Port=5432;Database=$DB;Username=\$(PG_USER);Password=\$(PG_PASS)"
          resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {cpu: 500m, memory: 384Mi}}
          securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
EOF
kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=180s
kubectl -n "$NS" get job "$JOB"
echo; echo "-- Job log (migration lines):"
kubectl -n "$NS" logs "job/$JOB" | grep 'Persistence.Migrations' | sed -E 's/^.*Migrations\[0\] //'
N=$(kubectl -n "$NS" logs "job/$JOB" | grep -c 'Failed executing DbCommand' || true)
echo "   (plus $N expected EF Core 'Failed executing DbCommand' lines: it first reads"
echo "    __EFMigrationsHistory, which does not exist yet in an empty database, then creates it)"

echo; echo "== 3. Result in $DB"
echo "tables after:   $(PSQL "$DB" "SELECT string_agg(table_name, ', ' ORDER BY table_name) FROM information_schema.tables WHERE table_schema='public'")"
echo "migrations:     $(PSQL "$DB" "SELECT string_agg(\"MigrationId\", ',') FROM \"__EFMigrationsHistory\"")"
COUNT=$(PSQL "$DB" "SELECT count(*) FROM products")
echo "seed products:  $COUNT"

echo; echo "== 4. Clean up"
kubectl -n "$NS" delete job "$JOB" --wait=false
PSQL postgres "DROP DATABASE $DB;" && echo "scratch database dropped"

if [ "$COUNT" = "6" ]; then
  echo "RESULT: PASS - migration Job completed and created the schema + 6 seed products in an empty database"
else
  echo "RESULT: FAIL (products=$COUNT)"; exit 1
fi
