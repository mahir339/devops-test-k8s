#!/usr/bin/env bash
# K-4 verification: every service is Ready and reachable through the Ingress hostnames.
# Logs in as the seeded admin (password read from .env, never printed) to prove
# Identity -> JWT -> Gateway -> Catalog works end to end.
set -uo pipefail
cd "$(dirname "$0")"
NS=devops-store
ENV_FILE=../../.env
PASS=0; FAIL=0
ok()   { echo "  PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL  $*"; FAIL=$((FAIL+1)); }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check() { local want=$1 label=$2; shift 2; local got; got=$(code "$@"); [ "$got" = "$want" ] && ok "$label -> HTTP $got" || bad "$label -> HTTP $got (want $want)"; }

echo "### Deployments / pods / services / ingress"
kubectl -n $NS get deploy,sts -o wide
kubectl -n $NS get pods -o wide
kubectl -n $NS get svc
kubectl -n $NS get ingress

echo; echo "### Migrations (initContainer logs)"
for app in identity catalog; do
  pod=$(kubectl -n $NS get pod -l app.kubernetes.io/name=$app -o jsonpath='{.items[0].metadata.name}')
  echo "-- $pod (migrate):"; kubectl -n $NS logs "$pod" -c migrate | grep -Eo '[A-Za-z]+DbContext: [^"]*' | head -3
done

echo; echo "### Through the Ingress"
check 200 "http://store.localtest.me/ (FE)"                         http://store.localtest.me/
check 200 "http://store.localtest.me/config.json (FE runtime config)" http://store.localtest.me/config.json
echo "  FE config.json: $(curl -s http://store.localtest.me/config.json)"
check 200 "http://api.localtest.me/health/ready (gateway)"          http://api.localtest.me/health/ready
check 200 "http://api.localtest.me/status/identity/health/ready"    http://api.localtest.me/status/identity/health/ready
check 200 "http://api.localtest.me/status/catalog/health/ready"     http://api.localtest.me/status/catalog/health/ready
check 200 "GET  /api/products (anonymous read via gateway->catalog)" http://api.localtest.me/api/products/
echo "  products returned: $(curl -s http://api.localtest.me/api/products/ | grep -o '"id":' | wc -l)"
check 401 "GET  /api/auth/me without token"                         http://api.localtest.me/api/auth/me
check 401 "POST /api/products without token (admin only)"           -X POST -H 'Content-Type: application/json' -d '{}' http://api.localtest.me/api/products/

echo; echo "### Login (identity issues JWT, gateway + catalog validate it)"
ADMIN_PW=$(grep -E '^IDENTITY_SEED_PASSWORD_0=' "$ENV_FILE" | cut -d= -f2-)
BODY=$(PW="$ADMIN_PW" python3 -c 'import json,os;print(json.dumps({"email":"admin@example.com","password":os.environ["PW"]}))')
LOGIN=$(curl -s -H 'Content-Type: application/json' -d "$BODY" http://api.localtest.me/api/auth/login)
TOKEN=$(echo "$LOGIN" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("accessToken",""))
except Exception: print("")')
if [ -n "$TOKEN" ]; then ok "POST /api/auth/login admin@example.com -> token issued (${#TOKEN} chars)"; else bad "login failed: $(echo "$LOGIN" | head -c 200)"; fi
if [ -n "$TOKEN" ]; then
  echo "  /api/auth/me -> $(curl -s -H "Authorization: Bearer $TOKEN" http://api.localtest.me/api/auth/me | python3 -c 'import json,sys;d=json.load(sys.stdin);print({k:d.get(k) for k in ("email","displayName","roles")})')"
  check 200 "GET  /api/users with admin token (identity validates JWT)" -H "Authorization: Bearer $TOKEN" http://api.localtest.me/api/users/
  # Catalog validates the same token itself: create a product as admin, then delete it again.
  NEW=$(curl -s -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
        -d '{"name":"K-4 verify product","category":"Test","price":1.00,"description":"created by verify.sh"}' \
        http://api.localtest.me/api/products/)
  NEW_ID=$(echo "$NEW" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("id",""))
except Exception: print("")')
  if [ -n "$NEW_ID" ]; then ok "POST /api/products with admin token (catalog validates JWT) -> created id $NEW_ID"; else bad "product create failed: $(echo "$NEW" | head -c 200)"; fi
  [ -n "$NEW_ID" ] && check 204 "DELETE /api/products/$NEW_ID with admin token (clean-up)" -X DELETE -H "Authorization: Bearer $TOKEN" http://api.localtest.me/api/products/$NEW_ID
fi

echo; echo "### Data in PostgreSQL (K-3) written by the K-4 services"
kubectl -n $NS exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d identity_db -tAc "SELECT '"'"'identity_db migrations: '"'"' || string_agg(\"MigrationId\", '"'"', '"'"') FROM \"__EFMigrationsHistory\"; SELECT '"'"'identity_db users: '"'"' || string_agg(email, '"'"', '"'"' ORDER BY email) FROM users;"'
kubectl -n $NS exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d catalog_db  -tAc "SELECT '"'"'catalog_db migrations: '"'"' || string_agg(\"MigrationId\", '"'"', '"'"') FROM \"__EFMigrationsHistory\"; SELECT '"'"'catalog_db products: '"'"' || count(*) FROM products;"'

echo; echo "### CORS preflight (FE in the browser -> API)"
o=http://store.localtest.me
h=$(curl -s -o /dev/null -D - -X OPTIONS -H "Origin: $o" -H 'Access-Control-Request-Method: POST' \
      -H 'Access-Control-Request-Headers: content-type,authorization' http://api.localtest.me/api/auth/login | tr -d '\r' | grep -i '^access-control-allow-origin')
[ -n "$h" ] && ok "$o allowed ($h)" || bad "$o not allowed"

echo; echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
