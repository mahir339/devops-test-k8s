#!/usr/bin/env bash
# K-7 drill kit: put everything the drills touch back to the Git state, then check it.
# Re-applying from Git is the fix for all 5 faults (rollout undo also works for 1, 3, 4).
set -euo pipefail
cd "$(dirname "$0")/.."
NS=devops-store

kubectl apply \
  -f k2-core/03-gateway-deployment.yaml -f k2-core/04-gateway-service.yaml \
  -f k2-core/06-store-frontend-deployment.yaml \
  -f k4-app/02-identity-deployment.yaml -f k4-app/05-catalog-deployment.yaml -f k4-app/06-catalog-service.yaml
for d in store-frontend identity catalog gateway; do
  kubectl -n $NS rollout status deploy/$d --timeout=300s
done

# ingress-nginx can keep a stale copy of a Service it saw change (RCA 5): force a resync.
kubectl -n $NS annotate ingress devops-store k7-resync="$(date +%s)" --overwrite >/dev/null
sleep 5
kubectl -n $NS annotate ingress devops-store k7-resync- >/dev/null

echo "store:    $(curl -s -o /dev/null -w '%{http_code}' http://store.localtest.me/)"
echo "api:      $(curl -s -o /dev/null -w '%{http_code}' http://api.localtest.me/health/ready)"
echo "products: $(curl -s -o /dev/null -w '%{http_code}' http://api.localtest.me/api/products/)"
echo "diff vs Git (empty = identical):"
kubectl diff -f k2-core/04-gateway-service.yaml -f k4-app/06-catalog-service.yaml \
  -f k2-core/06-store-frontend-deployment.yaml -f k4-app/02-identity-deployment.yaml \
  -f k4-app/05-catalog-deployment.yaml >/dev/null && echo "  identical" || echo "  (differences shown by: kubectl diff -f ...)"
