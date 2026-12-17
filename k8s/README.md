# DevOps Test Store on Kubernetes (kind) — Variant M

Kubernetes track for the Test Store, run on a local 3-node kind cluster.
All manifests are plain YAML written by hand (no Helm).

| Task | Folder | Status |
|---|---|---|
| K-1 Cluster, ingress-nginx, metrics-server | [`k1-cluster/`](k1-cluster) | Done |
| K-2 Core objects (gateway + store frontend) | [`k2-core/`](k2-core) | Done |
| K-3 StatefulSets: PostgreSQL + RabbitMQ | [`k3-stateful/`](k3-stateful) | Done |
| K-4 Gateway, Catalog, Identity + FE | — | To do |
| K-5 HPA, rolling update, rollback, PDB | — | To do |
| K-6 Migration Job + backup CronJob | — | To do |
| K-7 Troubleshooting drill | — | To do |

## Architecture (after K-2)

```mermaid
flowchart LR
    user([Browser / curl])

    subgraph host["Ubuntu (WSL) host"]
        p80["localhost:80 / :443"]
    end

    subgraph kind["kind cluster: devops-store"]
        subgraph cp["control-plane node (ingress-ready=true)"]
            ing["ingress-nginx controller<br/>hostPort 80/443"]
        end

        subgraph ns["namespace: devops-store"]
            ingress{{"Ingress devops-store<br/>store.localtest.me<br/>api.localtest.me"}}

            svcFe["Service store-frontend<br/>ClusterIP :80 → 8080"]
            svcGw["Service gateway<br/>ClusterIP :80 → 10001"]

            subgraph feDep["Deployment store-frontend (2 replicas)"]
                fe1["pod nginx<br/>Angular store app"]
                fe2["pod nginx"]
            end

            subgraph gwDep["Deployment gateway (2 replicas)"]
                gw1["pod gateway<br/>.NET YARP"]
                gw2["pod gateway"]
            end

            cmFe[/"ConfigMap store-frontend-config<br/>config.json + nginx default.conf"/]
            cmGw[/"ConfigMap gateway-config<br/>Jwt issuer/audience, CORS, routes"/]
            sec[/"Secret gateway-secrets<br/>Jwt__SigningKey"/]
        end

        ms["metrics-server<br/>(kube-system)"]
    end

    user -->|"Host: store.localtest.me<br/>Host: api.localtest.me"| p80 --> ing --> ingress
    ingress -->|store.localtest.me| svcFe --> fe1 & fe2
    ingress -->|api.localtest.me| svcGw --> gw1 & gw2
    cmFe -. volume mount .-> fe1 & fe2
    cmGw -. envFrom .-> gw1 & gw2
    sec -. envFrom .-> gw1 & gw2
    fe1 -. "browser calls API at<br/>http://api.localtest.me" .-> ingress
```

How a request flows:

1. `*.localtest.me` is public DNS that always resolves to `127.0.0.1`, so no `/etc/hosts` edits are needed.
2. Port 80 on the host is mapped by kind (`extraPortMappings`) into the control-plane node, where the ingress-nginx controller listens with `hostPort: 80`.
3. The Ingress picks the Service by the `Host` header, and the Service load-balances to Ready pods only.
4. The store app loads `config.json` (from a ConfigMap) and then calls the gateway at `http://api.localtest.me`. The gateway's CORS list allows `http://store.localtest.me`.
5. The gateway will route `/api/auth`, `/api/products` and so on to the `identity-api` and `catalog-api` Services. Those arrive in K-4, so for now those routes answer `502`.

## K-1: cluster

```bash
cd k8s/k1-cluster
./setup.sh    # creates cluster "devops-store", installs ingress-nginx + metrics-server
./verify.sh   # nodes, ingress pod, kubectl top, curl localhost
```

- [`kind-config.yaml`](k1-cluster/kind-config.yaml): 1 control-plane and 2 workers. Ports 80/443 are mapped to the control-plane node, which is labelled `ingress-ready=true`. That label is what the official ingress-nginx kind manifest selects on, so no patching is needed.
- [`setup.sh`](k1-cluster/setup.sh): pinned ingress-nginx `controller-v1.12.1` and metrics-server `v0.7.2`. metrics-server gets `--kubelet-insecure-tls`, because kind kubelets use self-signed certificates.

**Done When:** 3 `Ready` nodes in `kubectl get nodes`; `curl http://localhost/` returns `404` from nginx (the controller is answering, no rule matched); `kubectl top nodes` shows numbers.

## K-2: core objects

```bash
cd k8s/k2-core
./apply.sh                # namespace, secret, configmaps, deployments, services, ingress
./verify.sh               # objects + probes/resources + curl through the Ingress
./demo-self-heal.sh       # delete a pod, watch it come back
./demo-broken-probe.sh    # break liveness, watch RESTARTS climb, then rollout undo
```

| File | Object | Notes |
|---|---|---|
| `00-namespace.yaml` | Namespace `devops-store` | Everything for the app lives here |
| `01-gateway-configmap.yaml` | ConfigMap `gateway-config` | Non-secret settings as env vars (`Jwt__Issuer`, CORS origins, YARP cluster addresses) |
| `02-gateway-secret.example.yaml` | Secret `gateway-secrets` (shape only) | **Not applied.** `apply.sh` creates the real Secret from `JWT_SIGNING_KEY` in the git-ignored `.env`, or from a random key, so no secret is committed |
| `03-gateway-deployment.yaml` | Deployment `gateway` | 2 replicas, non-root (10001), requests/limits, startup/readiness/liveness probes |
| `04-gateway-service.yaml` | Service `gateway` | ClusterIP `:80` → named port `http` (10001) |
| `05-store-frontend-configmap.yaml` | ConfigMap `store-frontend-config` | `config.json` and the nginx `default.conf`, mounted as files |
| `06-store-frontend-deployment.yaml` | Deployment `store-frontend` | 2 replicas, non-root (101), requests/limits, all three probes |
| `07-store-frontend-service.yaml` | Service `store-frontend` | ClusterIP `:80` → 8080 |
| `08-ingress.yaml` | Ingress `devops-store` | `store.localtest.me` → frontend, `api.localtest.me` → gateway |

Images come from this repo's CI (`.github/workflows/security-checks.yml`) on GHCR. They are pinned to the commit tag `multiarch-<sha>`, never to a moving tag.

### Probes

| Container | startupProbe | readinessProbe | livenessProbe |
|---|---|---|---|
| gateway | `/health/live`, every 2s, up to 60s | `/health/ready` (dependency checks) | `/health/live` (process only) |
| store-frontend | `/healthz` | `/config.json` (the app is actually served) | `/healthz` |

- The **startup** probe holds off the other two until the app has booted, so slow starts aren't killed.
- **Readiness** failing removes the pod from the Service endpoints; nothing restarts.
- **Liveness** failing 3 times in a row restarts the container.

### Frontend image fix (done in Kubernetes, image unchanged)

The `devops-client` image ships nginx's default config. Its `/` shows the "Welcome to nginx" page, the Angular build sits in `devops-client/browser/`, and there is no `config.json`. The ConfigMap supplies:
- a `default.conf` with the right `root` and an SPA fallback to `index.html`;
- the `config.json` the app needs.

Both are mounted with `subPath`. The real fix belongs in `client/Dockerfile` later.

### Done When: evidence

- **YAML in repo:** `k8s/k2-core/`. **Diagram:** above.
- **Pod deleted, self-heals:** [`docs/evidence/k2-self-heal.txt`](docs/evidence/k2-self-heal.txt). The ReplicaSet created a replacement within 2s, and it was Ready 12s later.
  - During the delete, 39 of 40 requests through the Ingress succeeded. The one failure came from the gap before ingress-nginx dropped the dying pod's endpoint. K-5 handles this with a `preStop` delay and a PodDisruptionBudget.
- **Broken probe, restart count:** [`docs/evidence/k2-broken-probe.txt`](docs/evidence/k2-broken-probe.txt).
  - The liveness path was set to `/broken-on-purpose`. After 75s both pods showed `RESTARTS 2`, with the events `Liveness probe failed: HTTP probe failed with statuscode: 404` and `Container gateway failed liveness probe, will be restarted`.
  - `kubectl rollout undo` put it back to `/health/live`.

## K-3: stateful workloads (PostgreSQL + RabbitMQ)

```bash
cd k8s/k3-stateful
./apply.sh                    # Secrets from .env, both StatefulSets, Services, Ingress
./verify.sh                   # sts/pods/pvc/pv + pg_isready, 6 databases, RabbitMQ ping/users/UI
./demo-data-persistence.sh    # write data, delete each pod, read the data back
```

The same images, settings and init SQL as `docker-compose.yml`, translated to Kubernetes. The Services keep the Compose names `postgres` and `rabbitmq`, so in K-4 the apps use their existing connection strings unchanged:

```
Host=postgres;Port=5432;Database=catalog_db;Username=...;Password=...
amqp://USER:PASS@rabbitmq:5672/%2F
```

### Architecture (K-3 part)

```mermaid
flowchart LR
    subgraph ns["namespace: devops-store"]
        subgraph pg["StatefulSet postgres (1 replica)"]
            pg0["pod postgres-0<br/>postgres:17-alpine<br/>uid 70"]
        end
        subgraph mq["StatefulSet rabbitmq (1 replica)"]
            mq0["pod rabbitmq-0<br/>rabbitmq:4-management-alpine<br/>node rabbit@rabbitmq-0"]
        end

        svcPg["Service postgres :5432"]
        svcPgH["Service postgres-headless<br/>clusterIP: None"]
        svcMq["Service rabbitmq :5672 / :15672"]
        svcMqH["Service rabbitmq-headless<br/>clusterIP: None"]
        ingMq{{"Ingress rabbitmq.localtest.me"}}

        pvcPg[("PVC data-postgres-0<br/>2Gi standard")]
        pvcMq[("PVC data-rabbitmq-0<br/>1Gi standard")]

        secPg[/"Secret postgres-secrets"/]
        secMq[/"Secret rabbitmq-secrets"/]
        cmInit[/"ConfigMap postgres-init<br/>creates 6 databases"/]

        apps["K-4: identity, catalog, ...<br/>(not deployed yet)"]
    end

    apps -.-> svcPg --> pg0
    apps -.-> svcMq --> mq0
    ingMq --> svcMq
    svcPgH --- pg0
    svcMqH --- mq0
    pg0 --> pvcPg
    mq0 --> pvcMq
    secPg -. envFrom .-> pg0
    cmInit -. /docker-entrypoint-initdb.d .-> pg0
    secMq -. envFrom .-> mq0
```

### Objects

| File | Object | Notes |
|---|---|---|
| `00-*-secret.example.yaml` | Secret shapes | **Not applied.** `create-secrets.sh` builds `postgres-secrets` and `rabbitmq-secrets` from `.env` |
| `01-postgres-init-configmap.yaml` | ConfigMap `postgres-init` | Generated from `infrastructure/postgres/init/01-create-databases.sql` (one source of truth) |
| `02-postgres-services.yaml` | Services `postgres-headless`, `postgres` | Headless for the StatefulSet's stable DNS; `postgres` for the apps |
| `03-postgres-statefulset.yaml` | StatefulSet `postgres` | uid 70, `PGDATA` in a subfolder, `pg_isready` probes, PVC template 2Gi |
| `04-rabbitmq-services.yaml` | Services `rabbitmq-headless`, `rabbitmq` | AMQP 5672 + management 15672 |
| `05-rabbitmq-statefulset.yaml` | StatefulSet `rabbitmq` | uid 100, `RABBITMQ_NODENAME=rabbit@$(POD_NAME)`, diagnostics probes, PVC template 1Gi |
| `06-rabbitmq-ingress.yaml` | Ingress | Management UI at http://rabbitmq.localtest.me |

### Why the data survives

- `volumeClaimTemplates` creates one PVC per pod (`data-postgres-0`, `data-rabbitmq-0`). The PVC is a separate object, so deleting the pod doesn't delete it, and neither does `kubectl delete statefulset`.
- A StatefulSet recreates the pod with the **same name**, and the same name means the same PVC is mounted again.
- **PostgreSQL:** the data directory is on the PVC. The init SQL runs only when that directory is empty, so it doesn't run again after a restart.
- **RabbitMQ:** messages live under `mnesia/<node name>`. The node name is built from the stable pod name (`rabbit@rabbitmq-0`), so the new pod finds the old data. The queue must be **durable** and the message **persistent** (`delivery_mode=2`), otherwise RabbitMQ keeps them only in memory.
- **When is data really lost?** Only when the **PVC** is deleted: the `standard` (local-path) class has reclaim policy `Delete`.
- **Node pinning:** a local-path volume is a folder on one node, so `postgres-0` always returns to `devops-store-worker2` and `rabbitmq-0` to `devops-store-worker`. Production clusters use network storage that can follow the pod.

### Done When: evidence

[`docs/evidence/k3-data-persistence.txt`](docs/evidence/k3-data-persistence.txt):

| | Before delete | After delete | Data |
|---|---|---|---|
| PostgreSQL | uid `4649cd43…`, PV `pvc-ae82bbc8…` | uid `605f9622…`, **same PV**, Ready in 9s | Row in `catalog_db.k3_proof` still there ✔ |
| RabbitMQ | uid `37aff48c…`, PV `pvc-4bfd5207…` | uid `dab273e2…`, **same PV**, Ready in 18s, node still `rabbit@rabbitmq-0` | Queue `k3-proof`: durable, `messages = 1`, same payload ✔ |
