#!/usr/bin/env bash
# K-5 Done When (1): a k6 load test makes the HPA scale gateway + catalog OUT,
# and after the load stops the HPA scales them back IN to minReplicas (2).
# Output is saved to ../docs/evidence/k5-hpa-loadtest.txt.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
OUT=../docs/evidence/k5-hpa-loadtest.txt
mkdir -p ../docs/evidence
exec > >(tee "$OUT") 2>&1

replicas() { kubectl -n "$NS" get deploy "$1" -o jsonpath='{.spec.replicas}'; }
snap() {
  echo
  echo "===== $(date '+%H:%M:%S')  $1"
  kubectl -n "$NS" get hpa gateway catalog
  kubectl -n "$NS" top pods -l 'app.kubernetes.io/name in (gateway,catalog)' 2>/dev/null || true
}

echo "# K-5 HPA load test   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
echo "# k6 Job: 40 virtual users, GET http://gateway/api/products/ (30s ramp, 3m hold, 30s ramp-down)"
snap "BEFORE: idle"

kubectl -n "$NS" delete job k6-loadtest --ignore-not-found --wait=true >/dev/null
kubectl apply -f 03-k6-script-configmap.yaml -f 04-k6-loadtest-job.yaml

MAX_GW=$(replicas gateway); MAX_CAT=$(replicas catalog)
while true; do
  sleep 15
  snap "UNDER LOAD"
  g=$(replicas gateway); c=$(replicas catalog)
  [ "$g" -gt "$MAX_GW" ] && MAX_GW=$g
  [ "$c" -gt "$MAX_CAT" ] && MAX_CAT=$c
  done_=$(kubectl -n "$NS" get job k6-loadtest -o jsonpath='{.status.succeeded}{.status.failed}')
  [ -n "$done_" ] && break
done

echo
echo "===== Pods at the end of the load test"
kubectl -n "$NS" get pods -l 'app.kubernetes.io/name in (gateway,catalog)' -o wide

echo
echo "===== k6 summary"
kubectl -n "$NS" logs job/k6-loadtest | sed -n '/THRESHOLDS/,$p'
K6_OK=$(kubectl -n "$NS" get job k6-loadtest -o jsonpath='{.status.succeeded}')

echo
echo "===== HPA scaling events"
kubectl -n "$NS" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler \
  --sort-by=.lastTimestamp -o custom-columns='TIME:.lastTimestamp,HPA:.involvedObject.name,REASON:.reason,MESSAGE:.message'

echo
echo "===== Cool-down: waiting for scale-in back to minReplicas (60s window, -1 pod / 30s)"
for _ in $(seq 1 30); do
  sleep 15
  snap "COOL-DOWN"
  [ "$(replicas gateway)" -le 2 ] && [ "$(replicas catalog)" -le 2 ] && break
done

echo
echo "===== Final HPA events"
kubectl -n "$NS" get events --field-selector involvedObject.kind=HorizontalPodAutoscaler \
  --sort-by=.lastTimestamp -o custom-columns='TIME:.lastTimestamp,HPA:.involvedObject.name,REASON:.reason,MESSAGE:.message'

echo
echo "Max replicas during load: gateway=$MAX_GW catalog=$MAX_CAT (min 2, max 6)"
echo "After cool-down:          gateway=$(replicas gateway) catalog=$(replicas catalog)"
if [ "$MAX_GW" -gt 2 ] && [ "$MAX_CAT" -gt 2 ] && [ "$K6_OK" = "1" ] \
   && [ "$(replicas gateway)" -le 2 ] && [ "$(replicas catalog)" -le 2 ]; then
  echo "RESULT: PASS - load scaled both Deployments out, k6 thresholds passed, HPA scaled back in"
else
  echo "RESULT: FAIL - see above (k6 succeeded=${K6_OK:-0})"
  exit 1
fi
