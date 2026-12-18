#!/usr/bin/env bash
# K-5: check that HPA, rolling-update strategy and PDBs are in place and working.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
PASS=0; FAIL=0
ok()  { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad() { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }
jp()  { kubectl -n "$NS" get "$1" -o jsonpath="$2" 2>/dev/null; }

echo "== Objects"
kubectl -n "$NS" get hpa,pdb
kubectl -n "$NS" get deploy
kubectl -n "$NS" top pods 2>/dev/null || true
echo
echo "== Checks"

kubectl top nodes >/dev/null 2>&1 && ok "metrics-server serves metrics (kubectl top)" || bad "kubectl top fails"

for h in gateway catalog; do
  min=$(jp "hpa/$h" '{.spec.minReplicas}'); max=$(jp "hpa/$h" '{.spec.maxReplicas}')
  tgt=$(jp "hpa/$h" '{.spec.metrics[0].resource.target.averageUtilization}')
  cur=$(jp "hpa/$h" '{.status.currentMetrics[0].resource.current.averageUtilization}')
  if [ "$min" = 2 ] && [ "$max" = 6 ] && [ "$tgt" = 50 ] && [ -n "$cur" ]; then
    ok "hpa/$h: cpu ${cur}% / target ${tgt}%, replicas $min-$max"
  else
    bad "hpa/$h: min=$min max=$max target=$tgt current=${cur:-<unknown>}"
  fi
done

for d in gateway catalog identity store-frontend; do
  s=$(jp "deploy/$d" '{.spec.strategy.type} {.spec.strategy.rollingUpdate.maxSurge} {.spec.strategy.rollingUpdate.maxUnavailable}')
  p=$(jp "deploy/$d" '{.spec.template.spec.containers[0].lifecycle.preStop.sleep.seconds}')
  ready=$(jp "deploy/$d" '{.status.readyReplicas}'); want=$(jp "deploy/$d" '{.spec.replicas}')
  [ "$s" = "RollingUpdate 1 0" ] && [ "$p" = 5 ] && ok "deploy/$d: $s (maxSurge/maxUnavailable), preStop ${p}s" \
    || bad "deploy/$d: strategy='$s' preStop='$p'"
  [ -n "$ready" ] && [ "$ready" = "$want" ] && ok "deploy/$d: $ready/$want ready" || bad "deploy/$d: ${ready:-0}/$want ready"
  a=$(jp "pdb/$d" '{.spec.maxUnavailable} {.status.disruptionsAllowed}')
  [ "${a% *}" = 1 ] && [ "${a#* }" -ge 1 ] 2>/dev/null && ok "pdb/$d: maxUnavailable 1, disruptions allowed now ${a#* }" \
    || bad "pdb/$d: '$a'"
done

curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://api.localtest.me/api/products/ | grep -q 200 \
  && ok "store API still answers via Ingress (GET /api/products/ = 200)" || bad "GET /api/products/ via Ingress"

for f in k5-hpa-loadtest k5-rolling-update-rollback k5-pdb; do
  e=../docs/evidence/$f.txt
  [ -f "$e" ] && grep -q '^RESULT: PASS' "$e" && ok "evidence $f.txt: $(grep '^RESULT' "$e")" \
    || bad "evidence $f.txt missing or not PASS (run the demo-*.sh scripts)"
done

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
