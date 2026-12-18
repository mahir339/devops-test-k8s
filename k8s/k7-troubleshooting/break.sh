#!/usr/bin/env bash
# K-7 drill kit: inject ONE of the 5 drill faults into the running Test Store, for practice.
#   ./break.sh 1   bad image        (store-frontend -> image tag that does not exist)
#   ./break.sh 2   wrong selector   (Service catalog-api selects no pods)
#   ./break.sh 3   missing secret   (identity references Secret "identity-secret")
#   ./break.sh 4   OOMKilled        (catalog memory limit 40Mi)
#   ./break.sh 5   port mismatch    (Service gateway targetPort 8080)
# Diagnose with get/describe/logs/events/exec, then repair with ./reset.sh.
# Prints only the "ticket", not the answer. See RCA.md for the solutions.
set -euo pipefail
NS=devops-store
case "${1:-}" in
  1)
    kubectl -n $NS set image deploy/store-frontend nginx=ghcr.io/mahir339/devops-client:v2.0.1 >/dev/null
    echo "TICKET: release v2.0.1 of the store frontend never finishes. Old version still serving. Why?" ;;
  2)
    kubectl -n $NS patch svc catalog-api --type=merge -p '{"spec":{"selector":{"app.kubernetes.io/name":"catalog-api"}}}' >/dev/null
    echo "TICKET: product list does not load, the site opens fine. Nobody deployed anything." ;;
  3)
    IDX=$(kubectl -n $NS get deploy identity -o jsonpath='{range .spec.template.spec.containers[0].envFrom[*]}{.secretRef.name}{"\n"}{end}' \
          | grep -n . | awk -F: '$2=="identity-secrets"{print $1-1}')
    kubectl -n $NS patch deploy identity --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/envFrom/$IDX/secretRef/name\",\"value\":\"identity-secret\"}]" >/dev/null
    echo "TICKET: after a config cleanup of identity the rollout never finishes. Login still works." ;;
  4)
    kubectl -n $NS set resources deploy/catalog -c catalog --requests=memory=32Mi --limits=memory=40Mi >/dev/null
    echo "TICKET: after a cost-saving resource change a new catalog pod keeps restarting." ;;
  5)
    kubectl -n $NS patch svc gateway --type=json -p '[{"op":"replace","path":"/spec/ports/0/targetPort","value":8080}]' >/dev/null
    echo "TICKET: the whole API is down (no login, no products). Store page opens, all pods green." ;;
  *)
    echo "usage: $0 <1-5>"; exit 1 ;;
esac
