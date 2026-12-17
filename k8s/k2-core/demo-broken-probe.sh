#!/usr/bin/env bash
# K-2 demo 2: point the gateway livenessProbe at a path that does not exist.
# The kubelet sees 3 failures in a row, kills the container and restarts it,
# so RESTARTS keeps climbing. Afterwards the change is rolled back.
set -uo pipefail
NS=devops-store
ts() { echo; echo "### $(date '+%H:%M:%S') $*"; }

ts "Breaking the liveness probe: /health/live -> /broken-on-purpose"
kubectl -n $NS patch deployment gateway --type=json \
  -p='[{"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/httpGet/path","value":"/broken-on-purpose"}]'
kubectl -n $NS rollout status deployment/gateway --timeout=180s

ts "Waiting 75s (probe every 10s, 3 failures = restart)..."
sleep 75
ts "Restart counts:"
kubectl -n $NS get pods -l app.kubernetes.io/name=gateway \
  -o custom-columns='NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount,LAST_STATE:.status.containerStatuses[0].lastState.terminated.reason,EXIT:.status.containerStatuses[0].lastState.terminated.exitCode'

P=$(kubectl -n $NS get pods -l app.kubernetes.io/name=gateway -o jsonpath='{.items[0].metadata.name}')
ts "kubectl describe pod $P (probe + restart count + events):"
kubectl -n $NS describe pod "$P" | grep -E "Liveness:|Restart Count|Unhealthy|Killing" | sed 's/^ *//'

ts "Fix: kubectl rollout undo (back to the previous ReplicaSet)"
kubectl -n $NS rollout undo deployment/gateway
kubectl -n $NS rollout status deployment/gateway --timeout=180s
kubectl -n $NS get deploy gateway -o jsonpath='liveness path now: {.spec.template.spec.containers[0].livenessProbe.httpGet.path}{"\n"}'
kubectl -n $NS get pods -l app.kubernetes.io/name=gateway \
  -o custom-columns='NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount'
