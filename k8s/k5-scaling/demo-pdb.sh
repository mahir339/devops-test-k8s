#!/usr/bin/env bash
# K-5: show the PodDisruptionBudget at work. Uses the Eviction API (what "kubectl drain"
# calls) on both gateway pods, back to back: the first eviction is allowed, the second is
# refused with 429 because it would leave the gateway with no available pod.
# Output is saved to ../docs/evidence/k5-pdb.txt.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
APP=${1:-gateway}
OUT=../docs/evidence/k5-pdb.txt
mkdir -p ../docs/evidence
exec > >(tee "$OUT") 2>&1

evict() {
  printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$1" "$NS" \
    | kubectl create --raw "/api/v1/namespaces/$NS/pods/$1/eviction" -f - >/dev/null
}

echo "# K-5 PodDisruptionBudget demo on $APP   $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
kubectl -n "$NS" rollout status "deploy/$APP" --timeout=120s
# wait until the budget allows exactly the configured disruption again
for _ in $(seq 1 30); do
  [ "$(kubectl -n "$NS" get pdb "$APP" -o jsonpath='{.status.disruptionsAllowed}')" -ge 1 ] && break; sleep 2
done
echo; echo "== Budgets"; kubectl -n "$NS" get pdb
echo; echo "== $APP pods"; kubectl -n "$NS" get pods -l app.kubernetes.io/name="$APP" -o wide
read -r -a PODS <<< "$(kubectl -n "$NS" get pods -l app.kubernetes.io/name="$APP" -o jsonpath='{.items[*].metadata.name}')"

echo; echo "== Eviction 1: ${PODS[0]}"
if evict "${PODS[0]}"; then FIRST=ok; echo ">> allowed (budget had 1 disruption left)"; else FIRST=refused; fi

echo; echo "== Eviction 2 (immediately): ${PODS[1]}"
if evict "${PODS[1]}"; then SECOND=allowed; echo ">> UNEXPECTED: allowed"; else SECOND=refused; echo ">> refused by the PodDisruptionBudget"; fi

echo; echo "== Budget right after"; kubectl -n "$NS" get pdb "$APP"
kubectl -n "$NS" get pods -l app.kubernetes.io/name="$APP"

echo; echo "== Replacement pod comes up, budget recovers"
kubectl -n "$NS" rollout status "deploy/$APP" --timeout=180s
for _ in $(seq 1 30); do
  [ "$(kubectl -n "$NS" get pdb "$APP" -o jsonpath='{.status.disruptionsAllowed}')" -ge 1 ] && break; sleep 2
done
kubectl -n "$NS" get pdb "$APP"
kubectl -n "$NS" get pods -l app.kubernetes.io/name="$APP" -o wide

if [ "$FIRST" = ok ] && [ "$SECOND" = refused ]; then
  echo "RESULT: PASS - PDB allowed 1 eviction and blocked the 2nd ($APP stayed available)"
else
  echo "RESULT: FAIL (first=$FIRST second=$SECOND)"; exit 1
fi
