# DevOps Test Store on Kubernetes (kind) — Variant M

Kubernetes track for the Test Store, run on a local 3-node kind cluster.
All manifests are plain YAML written by hand (no Helm).

| Task | Folder | Status |
|---|---|---|
| K-1 Cluster, ingress-nginx, metrics-server | [`k1-cluster/`](k1-cluster) | Done |
| K-2 Core objects (gateway + store frontend) | [`k2-core/`](k2-core) | Done |
| K-3 StatefulSets: PostgreSQL + RabbitMQ | [`k3-stateful/`](k3-stateful) | Done |
| K-4 Gateway, Catalog, Identity + FE | [`k4-app/`](k4-app) | Done |
| K-5 HPA, rolling update, rollback, PDB | [`k5-scaling/`](k5-scaling) | Done |
| K-6 Migration Job + backup CronJob | [`k6-jobs/`](k6-jobs) | Done |
| K-7 Troubleshooting drill | [`k7-troubleshooting/`](k7-troubleshooting) | Done |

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
5. The gateway routes `/api/auth`, `/api/users` and `/api/products` to the `identity-api` and `catalog-api` Services, which are deployed in K-4 (see the K-4 section for the full picture).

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

        apps["K-4: identity, catalog<br/>(see the K-4 section)"]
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

## K-4: the Test Store app (Gateway, Catalog, Identity + FE)

Task: deploy the real app on kind. **Done When:** reachable via Ingress hostnames (`*.localtest.me`).

```bash
cd k8s/k4-app
./apply.sh    # Secrets from .env, migration Jobs (k6-jobs/run-migrations.sh), Identity + Catalog, waits for rollouts
./verify.sh   # pods, Services, Ingress, health, products, login, JWT on both services, CORS, DB rows
```

Requires K-2 (Gateway, FE, Ingress) and K-3 (PostgreSQL) to be applied first.

### What K-4 adds

| Object | Name | Details |
|---|---|---|
| Secret | `identity-secrets` | `ConnectionStrings__IdentityDb`, `Jwt__SigningKey`, 2 seed-user passwords (built from `.env`) |
| Secret | `catalog-secrets` | `ConnectionStrings__CatalogDb`, `Jwt__SigningKey` |
| Secret | `gateway-secrets` (from K-2) | re-created with the **same** `Jwt__SigningKey` from `.env`; the gateway is restarted only if the key changed |
| ConfigMap | `identity-config`, `catalog-config` | JWT issuer/audience, migrations off at startup, `Cache__Enabled=false` (catalog) |
| Deployment | `identity` | 2 replicas, port 10007, probes, requests/limits, uid 10001 (K-4 had an initContainer `migrate`; since K-6 a Job runs the migration) |
| Deployment | `catalog` | 2 replicas, port 10001, probes, requests/limits, uid 10001 (migration: same as identity) |
| Service | `identity-api`, `catalog-api` | ClusterIP `:80` — exactly the names the K-2 gateway ConfigMap already routes to |

The Gateway, the FE (`store-frontend`) and the Ingress (`store.localtest.me`, `api.localtest.me`) come from K-2, and PostgreSQL from K-3. K-4 completes the chain behind the gateway, so no Ingress change is needed.

### Architecture (whole app after K-4)

```mermaid
flowchart LR
    user([Browser / curl]) -->|"store.localtest.me<br/>api.localtest.me"| ing["ingress-nginx<br/>(control-plane, :80)"]

    subgraph ns["namespace: devops-store"]
        ingress{{"Ingress devops-store"}}
        fe["Deployment store-frontend (FE)<br/>2 pods, nginx :8080"]
        gw["Deployment gateway<br/>2 pods, YARP :10001<br/>validates JWT, routes"]
        idsvc["Service identity-api :80"]
        catsvc["Service catalog-api :80"]
        id["Deployment identity<br/>2 pods :10007<br/>(migrated by Job, K-6)"]
        cat["Deployment catalog<br/>2 pods :10001<br/>(migrated by Job, K-6)"]
        pg[("StatefulSet postgres (K-3)<br/>identity_db, catalog_db<br/>PVC data-postgres-0")]
        sec[/"Secrets identity-, catalog-, gateway-secrets<br/>one shared Jwt__SigningKey (from .env)"/]
    end

    ing --> ingress
    ingress -->|store.localtest.me| fe
    ingress -->|api.localtest.me| gw
    gw -->|"/api/auth, /api/users"| idsvc --> id
    gw -->|"/api/products"| catsvc --> cat
    id -->|"Service postgres:5432"| pg
    cat -->|"Service postgres:5432"| pg
    sec -. envFrom .-> gw & id & cat
    fe -. "browser calls http://api.localtest.me" .-> ingress
```

### Design decisions

- **One JWT signing key.** Identity signs the tokens, and both the gateway and catalog validate them, so all three Secrets carry the same `JWT_SIGNING_KEY` from `.env`. The K-2 gateway Secret previously had a random key, so `create-secrets.sh` replaces it and restarts the gateway once.
- **Migrations in an initContainer.** The image refuses to start with pending migrations (`FailOnPendingMigrations=true`). The same image with `--migrate` runs first and exits, and the app container starts only after it succeeds. Re-running is a no-op ("schema is up to date"). **K-6 moved this into separate migration Jobs** (see the K-6 section), and the initContainers were removed.
- **No Redis.** Redis is not part of Variant M. `Cache__Enabled=false` makes catalog read straight from PostgreSQL, using a switch the app itself supports.
- **Readiness = `/health/ready`.** It includes the PostgreSQL check, so a pod without a database gets no traffic. Liveness and startup use `/health/live`.
- **Seed users.** The emails and roles come from the image's `appsettings.json`, and only the passwords come from the Secret (`Identity__SeedUsers__N__Password`).
- **Scope.** K-4 is Gateway, Catalog and Identity plus the FE. FE pages that need customers, orders or inventory call services outside this task, so the gateway has no backend for them yet. The product list and login work end to end.

### Done When: evidence

[`docs/evidence/k4-verify.txt`](docs/evidence/k4-verify.txt): **13 passed, 0 failed.**

| Check (all through the Ingress) | Result |
|---|---|
| `http://store.localtest.me/` and `/config.json` (FE) | 200, `apiBaseUrl` = `http://api.localtest.me` |
| `http://api.localtest.me/health/ready` (gateway) | 200 |
| `/status/identity/health/ready`, `/status/catalog/health/ready` | 200 (gateway → service → PostgreSQL) |
| `GET /api/products` (anonymous) | 200, 6 products |
| `/api/auth/me` and `POST /api/products` without a token | 401 |
| `POST /api/auth/login` (admin seed user) | token issued; `/api/auth/me` → `admin@example.com`, roles admin + staff |
| `GET /api/users` with the token (identity validates the JWT) | 200 |
| `POST` + `DELETE /api/products` with the token (catalog validates the JWT) | created id 100, then deleted (204) |
| PostgreSQL | `identity_db`: migration `InitialCreate`, 2 users; `catalog_db`: migration `InitialCreate`, 6 products |
| CORS preflight from `http://store.localtest.me` | allowed |

## K-5: HPA, rolling update, rollback, PodDisruptionBudget

Task: CPU-based HPA, rolling update, `kubectl rollout undo`, PodDisruptionBudget.
**Done When:** a load test (hey/k6) triggers HPA scaling; rollback demonstrated.

```bash
cd k8s/k5-scaling
./apply.sh                 # Deployments get RollingUpdate strategy + preStop; creates HPAs, PDBs, k6 script
./demo-hpa-loadtest.sh     # k6 Job (40 VUs, 4 min) -> HPA scales out, then back in   (~8 min)
./demo-rolling-update.sh   # good update, bad image, rollout undo x2, with live traffic (~3 min)
./demo-pdb.sh              # Eviction API: 1st eviction allowed, 2nd refused by the PDB
./verify.sh                # HPA metrics, strategy, preStop, PDBs, evidence files
```

Requires K-1 (metrics-server) and K-2..K-4 to be applied first.

### What K-5 adds

| Object | Name | Details |
|---|---|---|
| HorizontalPodAutoscaler (`autoscaling/v2`) | `gateway`, `catalog` | CPU 50% of the 100m request, **min 2 / max 6**; scale up +2 pods / 15s with no delay, scale down -1 pod / 30s after 60s below target |
| PodDisruptionBudget (`policy/v1`) | `gateway`, `catalog`, `identity`, `store-frontend` | `maxUnavailable: 1` (still correct when the HPA has 6 pods) |
| Deployment strategy (K-2/K-4 files) | all 4 Deployments | `RollingUpdate` `maxSurge: 1`, `maxUnavailable: 0`, `minReadySeconds: 5`, `revisionHistoryLimit: 10` |
| `preStop` (K-2/K-4 files) | all 4 Deployments | native `sleep: 5s` so the pod leaves the Service/Ingress endpoints before it stops |
| ConfigMap + Job | `k6-loadtest-script`, `k6-loadtest` | official `grafana/k6:2.4.0`, runs in the cluster against `http://gateway/api/products/` |

### How it fits together

```mermaid
flowchart LR
    k6["Job k6-loadtest<br/>40 virtual users"] -->|"GET /api/products/"| gwsvc["Service gateway"]
    gwsvc --> gw["Deployment gateway<br/>2 → 6 pods"]
    gw --> catsvc["Service catalog-api"] --> cat["Deployment catalog<br/>2 → 6 pods"]
    cat --> pg[("postgres / catalog_db")]
    ms["metrics-server (K-1)"] -. "pod CPU every 15s" .-> hpa1 & hpa2
    hpa1["HPA gateway<br/>target 50% CPU"] -. "scale 2..6" .-> gw
    hpa2["HPA catalog<br/>target 50% CPU"] -. "scale 2..6" .-> cat
    pdb["PDBs: maxUnavailable 1"] -. "limits drain / eviction" .-> gw & cat
```

### Design decisions

- **Which services autoscale.** Gateway and catalog handle every product request (the gateway proxies, catalog queries PostgreSQL), so they get HPAs. Identity mostly serves logins, which the gateway rate-limits, so CPU load doesn't build up there the same way. It gets a PDB and the rolling strategy, but no HPA.
- **minReplicas 2.** Keeps one pod per worker node, and lets the PDB always allow one disruption. `replicas: 2` stays in the Deployment files on purpose: it equals `minReplicas`, so re-applying a file never drops below what the HPA allows (the HPA restores its own count within 15s).
- **maxUnavailable 0 + readiness.** During a rollout a new pod must be Ready (DB check included) for 5s before an old one is removed. A broken release therefore never takes capacity away; it just stalls (demonstrated with a non-existent image tag).
- **preStop sleep.** This fixes the one failed request seen in the K-2 self-heal demo. The pod keeps serving for 5s while ingress-nginx and kube-proxy remove its endpoint.
- **Load test inside the cluster.** The k6 Job needs nothing installed on the laptop, and the official image runs as non-root.
- **Observation.** kube-proxy balances *connections*, not requests, and k6 and YARP reuse keep-alive connections. Load is therefore spread unevenly over new pods (some sit at 4m CPU while others are at 495m). The average still drives the HPA correctly.
- **Rollback and `kubectl apply`.** `rollout undo` doesn't update the `last-applied-configuration` annotation (kubectl prints a warning). The demo therefore finishes with `undo --to-revision=<baseline>`, which is the exact template from the repo file, so a later `kubectl apply` causes no drift.

### Done When: evidence

**1. Load test triggers HPA scaling.** [`docs/evidence/k5-hpa-loadtest.txt`](docs/evidence/k5-hpa-loadtest.txt): PASS

| | gateway | catalog |
|---|---|---|
| Before (idle) | 2 pods | 2 pods |
| Peak CPU vs target | 152% / 50% | 251% / 50% |
| HPA events | 2 → 4 → 6 | 2 → 3 → 5 → 6 (within 30s) |
| After load (cool-down) | 6 → 5 → 4 → 3 → 2 | 6 → 5 → 4 → 3 → 2 |

k6: **206,362 requests in 4 min (~860 req/s), 0.00% failed**, p95 = 101.75 ms, even while pods were being added and removed.

**2. Rolling update and rollback.** [`docs/evidence/k5-rolling-update-rollback.txt`](docs/evidence/k5-rolling-update-rollback.txt): PASS

| Step | Revision | Result |
|---|---|---|
| Baseline (repo manifest) | 3 | 2/2 Ready |
| Rolling update, `APP_RELEASE=k5-v2` | 4 | new pods one at a time, old ones removed after Ready |
| Bad release, image `catalog-api:k5-does-not-exist` | 5 | new pod `ErrImagePull` / `ImagePullBackOff`, rollout times out, **old pods keep serving** |
| `kubectl rollout undo` | 6 (= rev 4) | back to v2, all Ready |
| `kubectl rollout undo --to-revision=3` | 7 (= rev 3) | back to the repo manifest (original image, no `APP_RELEASE`) |

A client called `http://api.localtest.me/api/products/` every 100 ms during all five steps: **954 requests, 954 × 200, 0 errors.**

**3. PodDisruptionBudget.** [`docs/evidence/k5-pdb.txt`](docs/evidence/k5-pdb.txt): PASS
Two gateway pods, both evicted back to back through the Eviction API (what `kubectl drain` uses): the 1st was allowed, and the 2nd was refused with `Error from server (TooManyRequests): Cannot evict pod as it would violate the pod's disruption budget.` The budget returned to 1 once the replacement pod was Ready.

**4. `verify.sh`.** [`docs/evidence/k5-verify.txt`](docs/evidence/k5-verify.txt): **19 passed, 0 failed.**

## K-6: DB migration Job + nightly backup CronJob

Task: a DB migration Job and a nightly backup CronJob that writes to a PVC.
**Done When:** Job completes; CronJob run history visible.

```bash
cd k8s/k6-jobs
./apply.sh                   # migration Jobs -> Deployments without initContainer -> backup PVC + CronJob
./demo-migration-job.sh      # migration Job on an EMPTY database: schema + 6 seed products created
./demo-cronjob-history.sh    # 3 scheduled backup runs, files on the PVC, checksums, restore test
./verify.sh                  # 13 checks
./run-migrations.sh          # on its own: re-run the migrations before a release
```

Requires K-3 (PostgreSQL) and K-4 (identity/catalog ConfigMaps and Secrets). `k4-app/apply.sh` now calls `run-migrations.sh` before it rolls out the Deployments.

### What K-6 adds

| Object | Name | Details |
|---|---|---|
| Job | `identity-db-migrate`, `catalog-db-migrate` | app image with `--migrate`; `backoffLimit: 3`, `activeDeadlineSeconds: 300`, `restartPolicy: Never`, kept 24h (`ttlSecondsAfterFinished`), non-root |
| Deployment (changed) | `identity`, `catalog` | the `migrate` initContainer is removed; the Jobs own migrations |
| PersistentVolumeClaim | `postgres-backups` | 2Gi, `standard`, separate from `data-postgres-0` |
| ConfigMap | `postgres-backup-script` | `backup.sh`: `pg_dumpall --globals-only` + `pg_dump -Fc` per database, `pg_restore --list` check, SHA256SUMS, keeps 7 |
| CronJob | `postgres-backup` | `0 2 * * *` `Asia/Kolkata` (02:00 nightly), `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 3600`, history 3 successful / 3 failed |

### How it fits together

```mermaid
flowchart LR
    subgraph release["Before each release (run-migrations.sh)"]
        mj1["Job identity-db-migrate<br/>identity-api --migrate"]
        mj2["Job catalog-db-migrate<br/>catalog-api --migrate"]
    end
    mj1 -->|"EF Core migrations"| pg[("postgres-0 (K-3)<br/>6 databases")]
    mj2 --> pg
    release -->|"Complete, then roll out"| dep["Deployments identity, catalog<br/>(refuse to start if migrations are pending)"]
    cj["CronJob postgres-backup<br/>02:00 Asia/Kolkata, Forbid"] -->|"creates a Job each night"| bj["Job postgres-backup-&lt;n&gt;<br/>postgres:17-alpine, backup.sh"]
    bj -->|"pg_dump each DB"| pg
    bj -->|"write"| pvc[("PVC postgres-backups<br/>/backups/&lt;timestamp&gt;/*.dump<br/>SHA256SUMS, latest, keep 7")]
```

### Design decisions

- **Migrations are a Job, not an initContainer.** With an initContainer, every pod start (each replica, each HPA scale-out, each restart) ran the migration again, so 2–6 pods raced for the same schema. A Job runs **once per release**, has its own retries (`backoffLimit`) and timeout, and keeps the result and logs as a record. The apps keep `FailOnPendingMigrations=true`, so they still refuse to start against a schema that is not migrated.
- **Delete and re-create.** A Job's pod template can't be changed, so `run-migrations.sh` deletes the previous run and creates a new one. It waits for `Complete`, and stops early if the Job `Failed`.
- **Backup on its own PVC.** If `data-postgres-0` is lost, the backups survive. Note that `standard` (local-path) keeps the data on one kind node and its reclaim policy is `Delete`. That is enough for this task; in production, backups go off the cluster (object storage).
- **Consistent, checkable dumps.** `pg_dump --format=custom` per database (consistent snapshot, compressed, restorable table by table), plus `pg_dumpall --globals-only --no-role-passwords` for roles, without password hashes. Each dump is checked with `pg_restore --list`, and a SHA256SUMS file is written.
- **Only complete backups are published.** A run writes to `.tmp-<ts>` and renames it at the end. A failed run exits non-zero (it shows as a failed Job in the history) and leaves no half backup.
- **Nightly, but safe.** An explicit `timeZone` (02:00 IST), `Forbid` (never two backups at once), and `startingDeadlineSeconds: 3600` (if the laptop or cluster was off at 02:00, it still runs within an hour). The credentials come from the K-3 `postgres-secrets`.
- **Demo of the run history.** A nightly schedule needs days to build a history, so the demo sets the schedule to every minute until 3 *scheduled* runs succeeded, then re-applies the YAML (back to `0 2 * * *`). The Jobs are real CronJob runs (owner = CronJob), not manual `create job --from`.

### Done When: evidence

**1. Job completes.** [`docs/evidence/k6-migration-jobs.txt`](docs/evidence/k6-migration-jobs.txt), [`docs/evidence/k6-migration-job-demo.txt`](docs/evidence/k6-migration-job-demo.txt): PASS

| Job | Database | Result |
|---|---|---|
| `identity-db-migrate` | `identity_db` (already migrated) | Complete 1/1 in 7s: "IdentityDbContext: database schema is up to date" |
| `catalog-db-migrate` | `catalog_db` (already migrated) | Complete 1/1 in 5s: "CatalogDbContext: database schema is up to date" |
| `catalog-db-migrate-demo` | **empty** database `k6_migration_check` | Complete 1/1 in 7s: "applying 1 migration(s): 20261110105649_InitialCreate", then tables `products` + `__EFMigrationsHistory` and **6 seed products** (the scratch DB is dropped afterwards) |

The identity and catalog Deployments then rolled out without the initContainer, still 2/2 Ready, and K-4's `verify.sh` still passes (13/13).

**2. CronJob run history visible.** [`docs/evidence/k6-cronjob-backup.txt`](docs/evidence/k6-cronjob-backup.txt): PASS

```
JOB                        OWNER     STATUS               COMPLETIONS   START                  END
postgres-backup-29959648   CronJob   SuccessCriteriaMet   1             2026-12-18T07:28:00Z   2026-12-18T07:28:09Z
postgres-backup-29959649   CronJob   SuccessCriteriaMet   1             2026-12-18T07:29:00Z   2026-12-18T07:29:04Z
postgres-backup-29959650   CronJob   SuccessCriteriaMet   1             2026-12-18T07:30:00Z   2026-12-18T07:30:04Z
```

- The events show `SuccessfulCreate` and `SawCompletedJob` for each run, and the CronJob status has `lastSuccessfulTime: 2026-12-18T07:30:04Z`. The schedule is back to `0 2 * * *` (Asia/Kolkata).
- The PVC `postgres-backups` is Bound and holds 3 timestamped backups plus `latest`. Each contains `globals.sql` and the dumps of all 6 databases, and `sha256sum -c` gives OK for all 7 files.
- **Restore test:** the latest `catalog_db.dump` was restored into a scratch database. It has **6 products, the same as the live `catalog_db`**, and the scratch DB was dropped afterwards.

**3. `verify.sh`.** [`docs/evidence/k6-verify.txt`](docs/evidence/k6-verify.txt): **13 passed, 0 failed.**

## K-7: troubleshooting drill

Task: five faults are injected (bad image, wrong selector, missing secret, OOMKilled, port mismatch).
**Done When:** one RCA per issue using describe/logs/events/exec, without recreating the cluster.

**Result:** all 5 were diagnosed and fixed on the live cluster. The RCAs are in **[`k7-troubleshooting/RCA.md`](k7-troubleshooting/RCA.md)**, and the evidence is in [`docs/evidence/k7-drill1..5.txt`](docs/evidence).
After the drill the live objects were identical to Git (`kubectl diff` empty), and K-4/K-5/K-6 `verify.sh` passed 13/13, 19/19 and 13/13.

| # | Fault | Status seen | Decisive evidence | Fix |
|---|---|---|---|---|
| 1 | Bad image | `ImagePullBackOff` | `describe` event: `devops-client:v2.0.1: not found` (code NotFound) | `kubectl rollout undo` |
| 2 | Wrong selector | 502, pods healthy | `describe svc`: **Endpoints empty**; selector `name=catalog-api` vs label `name=catalog` | apply Service from Git |
| 3 | Missing secret | `CreateContainerConfigError` | event: `secret "identity-secret" not found` (only `identity-secrets` exists) | apply Deployment from Git |
| 4 | OOMKilled | `CrashLoopBackOff` | `Last State: OOMKilled`, exit 137, limit 40Mi; `top` = 72Mi; `logs --previous` simply stop | apply Deployment from Git |
| 5 | Port mismatch | 502 on the whole API | endpoints `:8080` vs `containerPort` 10001; `port-forward` to the pod = 200; nginx log `connect() failed ... :8080` | apply Service + ingress-nginx resync |

Two findings worth remembering:
- **K-5 paid off.** With `maxUnavailable: 0` + readiness probes, faults 1, 3 and 4 only stalled the rollout, and users were never affected. Only the Service-level faults (2, 5) caused errors.
- **Fixed is not the same as working.** In fault 5 the Service was correct after the fix, but ingress-nginx still proxied to `:8080` (stale cache, seen in its logs and in `/dbg backends`). Re-testing the user-facing URL caught it, and touching the Ingress forced a resync.

**Drill kit for practice** (not part of the app):

```bash
cd k8s/k7-troubleshooting
./break.sh 3     # inject fault 1..5; prints only the "ticket"
#   ...diagnose with get / describe / logs / get events / exec...
./reset.sh       # re-apply everything from Git, resync ingress-nginx, check 200s + kubectl diff
```
