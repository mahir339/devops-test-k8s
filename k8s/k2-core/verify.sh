#!/usr/bin/env bash
# K-2: check every object exists and the app answers through the Ingress.
set -uo pipefail
NS=devops-store

kubectl -n "$NS" get deploy,rs,pods,svc,endpoints,ingress,configmap,secret
echo
echo "== Probes and resources on each container"
kubectl -n "$NS" get deploy -o custom-columns='NAME:.metadata.name,REQ:.spec.template.spec.containers[0].resources.requests,LIM:.spec.template.spec.containers[0].resources.limits,STARTUP:.spec.template.spec.containers[0].startupProbe.httpGet.path,READY:.spec.template.spec.containers[0].readinessProbe.httpGet.path,LIVE:.spec.template.spec.containers[0].livenessProbe.httpGet.path'
echo
echo "== Through the Ingress"
for url in http://api.localtest.me/ http://api.localtest.me/health/ready http://store.localtest.me/ http://store.localtest.me/config.json; do
  code=$(curl -s -o /tmp/k2body -w '%{http_code}' "$url")
  echo "$url -> HTTP $code  $(head -c 110 /tmp/k2body | tr '\n' ' ')"
done
