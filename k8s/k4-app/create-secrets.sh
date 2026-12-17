#!/usr/bin/env bash
# K-4: create the identity/catalog Secrets from the repo-root .env and refresh the
# gateway Secret so all three services share the SAME JWT signing key
# (identity signs tokens, gateway + catalog validate them).
# Values are never printed or written to disk. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store
ENV_FILE=../../.env

[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found (cp .env.example .env and set real values)." >&2; exit 1; }
get() { grep -E "^$1=" "$ENV_FILE" | head -n1 | cut -d= -f2- ; }
require() {
  if [ -z "$2" ] || [[ "$2" == replace_with* ]] || [ "${#2}" -lt "$3" ]; then
    echo "ERROR: $1 in .env is missing, a placeholder, or shorter than $3 chars." >&2; exit 1
  fi
}

PG_USER=$(get POSTGRES_USER);            require POSTGRES_USER "$PG_USER" 3
PG_PASS=$(get POSTGRES_PASSWORD);        require POSTGRES_PASSWORD "$PG_PASS" 16
JWT=$(get JWT_SIGNING_KEY);              require JWT_SIGNING_KEY "$JWT" 32
SEED0=$(get IDENTITY_SEED_PASSWORD_0);   require IDENTITY_SEED_PASSWORD_0 "$SEED0" 12
SEED1=$(get IDENTITY_SEED_PASSWORD_1);   require IDENTITY_SEED_PASSWORD_1 "$SEED1" 12

conn() { echo "Host=postgres;Port=5432;Database=$1;Username=$PG_USER;Password=$PG_PASS"; }

apply_secret() {  # name app-label --from-literal=... ...
  local name=$1 app=$2; shift 2
  kubectl -n "$NS" create secret generic "$name" "$@" --dry-run=client -o yaml \
    | kubectl label --local -f - app.kubernetes.io/name="$app" app.kubernetes.io/part-of=devops-store -o yaml \
    | kubectl apply -f -
}

apply_secret identity-secrets identity \
  --from-literal=ConnectionStrings__IdentityDb="$(conn identity_db)" \
  --from-literal=Jwt__SigningKey="$JWT" \
  --from-literal=Identity__SeedUsers__0__Password="$SEED0" \
  --from-literal=Identity__SeedUsers__1__Password="$SEED1"

apply_secret catalog-secrets catalog \
  --from-literal=ConnectionStrings__CatalogDb="$(conn catalog_db)" \
  --from-literal=Jwt__SigningKey="$JWT"

# Gateway (from K-2): same key. Env vars are read only at container start,
# so restart the gateway when its Secret actually changed.
BEFORE=$(kubectl -n "$NS" get secret gateway-secrets -o jsonpath='{.data.Jwt__SigningKey}' 2>/dev/null || true)
apply_secret gateway-secrets gateway --from-literal=Jwt__SigningKey="$JWT"
AFTER=$(kubectl -n "$NS" get secret gateway-secrets -o jsonpath='{.data.Jwt__SigningKey}')
if [ "$BEFORE" != "$AFTER" ]; then
  echo "gateway-secrets changed -> restarting the gateway so it picks up the shared JWT key"
  kubectl -n "$NS" rollout restart deployment/gateway
fi
