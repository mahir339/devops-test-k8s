#!/usr/bin/env bash
# K-1 "Done When": 3 Ready nodes, and the Ingress controller answers on localhost.
set -uo pipefail

echo "== Nodes"
kubectl get nodes
echo
echo "== ingress-nginx"
kubectl -n ingress-nginx get pods -o wide
echo
echo "== metrics-server (kubectl top works only when it is healthy)"
kubectl top nodes
echo
echo "== Ingress on localhost (404 from nginx = controller is answering, no rule matched yet)"
curl -s -o /dev/null -w "http://localhost/ -> HTTP %{http_code}\n" http://localhost/
