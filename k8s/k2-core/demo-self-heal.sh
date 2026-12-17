#!/usr/bin/env bash
# K-2 demo 1: delete a gateway pod and watch the ReplicaSet replace it,
# while a request loop shows the Service keeps answering from the other replica.
set -uo pipefail
NS=devops-store
ts() { echo; echo "### $(date '+%H:%M:%S') $*"; }

ts "Pods before:"
kubectl -n $NS get pods -l app.kubernetes.io/name=gateway -o wide

# Background traffic through the Ingress during the delete.
( ok=0; fail=0
  for i in $(seq 1 40); do
    if curl -sf -o /dev/null --max-time 2 http://api.localtest.me/health/live; then ok=$((ok+1)); else fail=$((fail+1)); fi
    sleep 0.25
  done
  echo "Traffic during delete: $ok OK, $fail failed" > /tmp/k2-traffic.txt ) &
LOOP=$!

VICTIM=$(kubectl -n $NS get pods -l app.kubernetes.io/name=gateway -o jsonpath='{.items[0].metadata.name}')
ts "Deleting pod $VICTIM"
kubectl -n $NS delete pod "$VICTIM" --wait=false
sleep 2
ts "2s later: the ReplicaSet has already created a replacement"
kubectl -n $NS get pods -l app.kubernetes.io/name=gateway -o wide
kubectl -n $NS wait --for=condition=Ready pod -l app.kubernetes.io/name=gateway --timeout=120s >/dev/null
wait $LOOP

ts "After: 2/2 Ready again, one pod has a new name"
kubectl -n $NS get pods -l app.kubernetes.io/name=gateway -o wide
kubectl -n $NS get deploy gateway
cat /tmp/k2-traffic.txt
ts "Events:"
kubectl -n $NS get events --sort-by=.lastTimestamp | grep gateway- | grep -E "SuccessfulCreate|Killing|Scheduled" | tail -4
