#!/usr/bin/env bash
# K-5 Done When (2): rolling update + rollback with "kubectl rollout undo", on catalog,
# while a client keeps calling the store API through the Ingress (zero-downtime check).
#   v-good : config change (APP_RELEASE=k5-v2)             -> rolls out with no errors
#   v-bad  : image tag that does not exist                  -> rollout stalls, old pods keep serving
#   undo   : kubectl rollout undo                           -> back to v-good
#   undo   : kubectl rollout undo --to-revision=<baseline>  -> back to the repo manifest
# Output is saved to ../docs/evidence/k5-rolling-update-rollback.txt.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
D=catalog
URL=http://api.localtest.me/api/products/
OUT=../docs/evidence/k5-rolling-update-rollback.txt
mkdir -p ../docs/evidence
exec > >(tee "$OUT") 2>&1

rev()   { kubectl -n "$NS" get deploy "$D" -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}'; }
image() { kubectl -n "$NS" get deploy "$D" -o jsonpath='{.spec.template.spec.containers[0].image}'; }
state() {
  kubectl -n "$NS" get deploy "$D"
  kubectl -n "$NS" get rs -l app.kubernetes.io/name="$D" \
    -o custom-columns='REPLICASET:.metadata.name,REVISION:.metadata.annotations.deployment\.kubernetes\.io/revision,DESIRED:.spec.replicas,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image'
  kubectl -n "$NS" get pods -l app.kubernetes.io/name="$D"
}
step() { echo; echo "=================== $(date '+%H:%M:%S')  $*"; }

echo "# K-5 rolling update + rollback on deployment/$D   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
kubectl -n "$NS" rollout status "deploy/$D" --timeout=120s
BASE_REV=$(rev); GOOD_IMAGE=$(image)
echo "Strategy: $(kubectl -n "$NS" get deploy "$D" -o jsonpath='{.spec.strategy}')"
echo "Baseline revision: $BASE_REV   image: $GOOD_IMAGE"

# ---- client traffic through the Ingress for the whole demo (10 req/s) ----
LOG=$(mktemp); STOP=$(mktemp -u)
( while [ ! -e "$STOP" ]; do
    curl -s -o /dev/null -w '%{http_code}\n' --max-time 5 "$URL" >> "$LOG"
    sleep 0.1
  done ) &
TRAFFIC_PID=$!
echo "Client traffic started: GET $URL every 100ms"

step "1. Rolling update to a new release (config change APP_RELEASE=k5-v2)"
kubectl -n "$NS" set env "deploy/$D" APP_RELEASE=k5-v2
kubectl -n "$NS" annotate "deploy/$D" kubernetes.io/change-cause="K-5 release v2: APP_RELEASE=k5-v2" --overwrite
kubectl -n "$NS" rollout status "deploy/$D" --timeout=300s
V2_REV=$(rev)
state

step "2. Bad release: image tag that does not exist"
kubectl -n "$NS" set image "deploy/$D" catalog=ghcr.io/mahir339/catalog-api:k5-does-not-exist
kubectl -n "$NS" annotate "deploy/$D" kubernetes.io/change-cause="K-5 release v3: BAD image tag k5-does-not-exist" --overwrite
if kubectl -n "$NS" rollout status "deploy/$D" --timeout=60s; then
  echo "UNEXPECTED: bad rollout succeeded"
else
  echo ">> rollout is stuck, as expected (maxUnavailable=0: no old pod is removed)"
fi
state
echo
echo "-- why the new pod fails (events):"
BAD_POD=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name="$D" --no-headers | awk '$3 !~ /Running/ {print $1; exit}')
[ -n "$BAD_POD" ] && kubectl -n "$NS" get events --field-selector involvedObject.name="$BAD_POD" \
  --sort-by=.lastTimestamp -o custom-columns='REASON:.reason,MESSAGE:.message' | tail -6

step "3. History before rollback"
kubectl -n "$NS" rollout history "deploy/$D"

step "4. kubectl rollout undo  (back to the previous revision = release v2)"
kubectl -n "$NS" rollout undo "deploy/$D"
kubectl -n "$NS" rollout status "deploy/$D" --timeout=300s
state
echo "image now: $(image)"

step "5. kubectl rollout undo --to-revision=$BASE_REV  (back to the repo manifest state)"
kubectl -n "$NS" rollout undo "deploy/$D" --to-revision="$BASE_REV"
kubectl -n "$NS" rollout status "deploy/$D" --timeout=300s
kubectl -n "$NS" annotate "deploy/$D" kubernetes.io/change-cause- >/dev/null 2>&1 || true
state
kubectl -n "$NS" rollout history "deploy/$D"

# ---- stop traffic and summarise ----
sleep 3; touch "$STOP"; wait "$TRAFFIC_PID" 2>/dev/null
TOTAL=$(wc -l < "$LOG"); OK=$(grep -c '^200$' "$LOG"); BAD=$((TOTAL - OK))

step "Summary"
echo "Client requests during the whole demo: $TOTAL   200 OK: $OK   errors: $BAD"
[ "$BAD" -gt 0 ] && { echo "Non-200 codes:"; grep -v '^200$' "$LOG" | sort | uniq -c; }
FINAL_IMAGE=$(image)
HAS_ENV=$(kubectl -n "$NS" get deploy "$D" -o jsonpath='{.spec.template.spec.containers[0].env}')
echo "Final image: $FINAL_IMAGE"
echo "APP_RELEASE env present: ${HAS_ENV:-no}"
rm -f "$LOG" "$STOP"

if [ "$BAD" -eq 0 ] && [ "$FINAL_IMAGE" = "$GOOD_IMAGE" ] && [ -z "$HAS_ENV" ]; then
  echo "RESULT: PASS - zero failed requests through rolling update, bad release and 2x rollout undo"
else
  echo "RESULT: FAIL"
  exit 1
fi
