#!/usr/bin/env bash
# K-3: check the StatefulSets, their PVCs, and that both services answer.
set -uo pipefail
NS=devops-store
SEL='app.kubernetes.io/name in (postgres,rabbitmq)'

echo "== StatefulSets, pods, PVCs"
kubectl -n "$NS" get sts,pods,pvc -l "$SEL" -o wide
echo
echo "== PersistentVolumes (StorageClass standard = local-path)"
kubectl get pv
echo
echo "== Services and Ingress"
kubectl -n "$NS" get svc,ingress -l "$SEL"
echo
echo "== PostgreSQL"
kubectl -n "$NS" exec postgres-0 -- sh -c 'pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d postgres'
echo "App databases:"
kubectl -n "$NS" exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d postgres -Atc "select datname from pg_database where datname like '"'"'%_db'"'"' order by 1"'
echo
echo "== RabbitMQ"
kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q eval 'node().'
kubectl -n "$NS" exec rabbitmq-0 -- rabbitmq-diagnostics -q ping
kubectl -n "$NS" exec rabbitmq-0 -- rabbitmqctl -q list_users
curl -s -o /dev/null -w "Management UI http://rabbitmq.localtest.me/ -> HTTP %{http_code}\n" http://rabbitmq.localtest.me/
