#!/usr/bin/env bash
# K-3 "Done When": data survives a pod delete.
#   PostgreSQL: write a row, delete postgres-0, read the row back.
#   RabbitMQ:   durable queue + persistent message, delete rabbitmq-0, message still there.
# Run with:  ./demo-data-persistence.sh | tee ../docs/evidence/k3-data-persistence.txt
set -euo pipefail
cd "$(dirname "$0")"
NS=devops-store
ENV_FILE=../../.env
ts() { echo; echo "### $(date '+%H:%M:%S') $*"; }
k() { kubectl -n "$NS" "$@"; }

pod_info() {  # name -> "uid=... node=... pvc=... pv=..."
  local uid node pv
  uid=$(k get pod "$1" -o jsonpath='{.metadata.uid}')
  node=$(k get pod "$1" -o jsonpath='{.spec.nodeName}')
  pv=$(k get pvc "data-$1" -o jsonpath='{.spec.volumeName}')
  echo "pod=$1 uid=$uid node=$node pvc=data-$1 pv=$pv"
}

wait_replaced() {  # name old_uid -> waits until a NEW pod with that name is Ready
  local name=$1 old=$2 uid ready
  for _ in $(seq 1 150); do
    uid=$(k get pod "$name" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)
    ready=$(k get pod "$name" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || true)
    if [ -n "$uid" ] && [ "$uid" != "$old" ] && [ "$ready" = "true" ]; then return 0; fi
    sleep 2
  done
  echo "Timed out waiting for $name to come back" >&2; return 1
}

psql_catalog() { k exec -i postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d catalog_db -v ON_ERROR_STOP=1 -P pager=off'; }

MQ_USER=$(grep -E '^RABBITMQ_DEFAULT_USER=' "$ENV_FILE" | cut -d= -f2-)
MQ_PASS=$(grep -E '^RABBITMQ_DEFAULT_PASS=' "$ENV_FILE" | cut -d= -f2-)
MQ_API=http://rabbitmq.localtest.me/api
mq() { curl -sf -u "$MQ_USER:$MQ_PASS" -H 'content-type: application/json' "$@"; }

MARK="written before pod delete at $(date '+%Y-%m-%d %H:%M:%S')"

echo "K-3 data persistence demo (namespace $NS)"

# ---------------------------------------------------------------- PostgreSQL
ts "POSTGRESQL 1/5: StatefulSet, pod and PVC before"
k get sts postgres; k get pod postgres-0 -o wide; k get pvc data-postgres-0
PG_BEFORE=$(pod_info postgres-0); echo "$PG_BEFORE"

ts "POSTGRESQL 2/5: write a marker row into catalog_db"
psql_catalog <<SQL
CREATE TABLE IF NOT EXISTS k3_proof (id serial PRIMARY KEY, note text NOT NULL, created_at timestamptz NOT NULL DEFAULT now());
INSERT INTO k3_proof (note) VALUES ('$MARK');
SELECT id, note, created_at FROM k3_proof ORDER BY id;
SQL

ts "POSTGRESQL 3/5: delete pod postgres-0"
OLD_UID=$(k get pod postgres-0 -o jsonpath='{.metadata.uid}')
k delete pod postgres-0
wait_replaced postgres-0 "$OLD_UID"

ts "POSTGRESQL 4/5: pod is back - same name, NEW uid, SAME PVC and PV"
k get pod postgres-0 -o wide
PG_AFTER=$(pod_info postgres-0)
echo "before: $PG_BEFORE"; echo "after:  $PG_AFTER"

ts "POSTGRESQL 5/5: read the marker row back + the 6 app databases"
psql_catalog <<'SQL'
SELECT id, note, created_at FROM k3_proof ORDER BY id;
SQL
k exec postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d postgres -Atc "select datname from pg_database where datname like '"'"'%_db'"'"' order by 1"'
if psql_catalog <<<"SELECT 1 FROM k3_proof WHERE note = '$MARK';" | grep -q '(1 row)'; then
  echo "RESULT: PostgreSQL row survived the pod delete ✔"
else
  echo "RESULT: PostgreSQL row NOT found ✘"; exit 1
fi

# ---------------------------------------------------------------- RabbitMQ
ts "RABBITMQ 1/5: StatefulSet, pod and PVC before"
k get sts rabbitmq; k get pod rabbitmq-0 -o wide; k get pvc data-rabbitmq-0
MQ_BEFORE=$(pod_info rabbitmq-0); echo "$MQ_BEFORE"
k exec rabbitmq-0 -- rabbitmqctl -q eval 'node().'

ts "RABBITMQ 2/5: declare DURABLE queue k3-proof and publish 1 PERSISTENT message (delivery_mode=2)"
mq -X DELETE "$MQ_API/queues/%2F/k3-proof" -o /dev/null || true
mq -X PUT "$MQ_API/queues/%2F/k3-proof" -d '{"durable":true,"auto_delete":false,"arguments":{"x-queue-type":"classic"}}' -o /dev/null
mq -X POST "$MQ_API/exchanges/%2F/amq.default/publish" \
   -d "{\"properties\":{\"delivery_mode\":2},\"routing_key\":\"k3-proof\",\"payload\":\"$MARK\",\"payload_encoding\":\"string\"}"
echo
sleep 2
k exec rabbitmq-0 -- rabbitmqctl -q list_queues name durable messages

ts "RABBITMQ 3/5: delete pod rabbitmq-0"
OLD_UID=$(k get pod rabbitmq-0 -o jsonpath='{.metadata.uid}')
k delete pod rabbitmq-0
wait_replaced rabbitmq-0 "$OLD_UID"

ts "RABBITMQ 4/5: pod is back - same name and node name, NEW uid, SAME PVC and PV"
k get pod rabbitmq-0 -o wide
MQ_AFTER=$(pod_info rabbitmq-0)
echo "before: $MQ_BEFORE"; echo "after:  $MQ_AFTER"
k exec rabbitmq-0 -- rabbitmqctl -q eval 'node().'

ts "RABBITMQ 5/5: queue and message still there (peek with requeue, message stays)"
k exec rabbitmq-0 -- rabbitmqctl -q list_queues name durable messages
BODY=$(mq -X POST "$MQ_API/queues/%2F/k3-proof/get" -d '{"count":1,"ackmode":"ack_requeue_true","encoding":"auto"}')
echo "$BODY" | grep -oE '"payload":"[^"]*"' || true
if echo "$BODY" | grep -q "$MARK"; then
  echo "RESULT: RabbitMQ message survived the pod delete ✔"
else
  echo "RESULT: RabbitMQ message NOT found ✘"; exit 1
fi

ts "DONE: data survived a pod delete for both StatefulSets"
k get sts,pods,pvc -l 'app.kubernetes.io/name in (postgres,rabbitmq)'
