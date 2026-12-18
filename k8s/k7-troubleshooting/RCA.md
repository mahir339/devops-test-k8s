# K-7 Troubleshooting drill: Root Cause Analyses

**Date:** 18/12/2026, 08:25–09:34 UTC  **Cluster:** kind `devops-store` (not recreated)  **Namespace:** `devops-store`

Five faults were injected one at a time into the running Test Store. Each was diagnosed in
the Ubuntu terminal with `kubectl get` / `describe` / `logs` / `get events` / `exec`
(plus `top` and `port-forward`), fixed, and verified through the Ingress.
After the drill the live objects were identical to Git (`kubectl diff` empty), and the K-4,
K-5 and K-6 `verify.sh` scripts all passed (13/13, 19/19, 13/13).

| # | Fault | What the user saw | Key evidence | Root cause | Fix | Time to fix |
|---|---|---|---|---|---|---|
| 1 | Bad image | FE release never finishes | `ImagePullBackOff`; event `...devops-client:v2.0.1: not found` | Tag `v2.0.1` was never pushed | `kubectl rollout undo` | ~10 min |
| 2 | Wrong selector | `/api/products/` → 502 | Pods healthy, Service **Endpoints empty**; selector `name=catalog-api` ≠ label `name=catalog` | Service selector matches no pod | `kubectl apply` Service from Git | ~4 min |
| 3 | Missing secret | identity rollout hangs | `CreateContainerConfigError`; event `secret "identity-secret" not found` | Typo in `envFrom.secretRef` | `kubectl apply` Deployment from Git | ~38 min* |
| 4 | OOMKilled | catalog pod restarts in a loop | `CrashLoopBackOff`; `Last State: OOMKilled`, exit **137**, limit **40Mi**; `top` = 72Mi | Memory limit below normal usage | `kubectl apply` Deployment from Git | ~9 min |
| 5 | Port mismatch | **whole API** → 502 | Endpoints `…:8080`, `containerPort` 10001; pod direct = 200; nginx `connect() failed …:8080` | Service `targetPort` 8080, app listens on 10001 (+ stale ingress-nginx cache) | `kubectl apply` Service + Ingress resync | ~5 min |

\* Wall-clock time includes coaching and breaks; the diagnosis itself was 3 commands.

General method used every time, from wide to narrow:
`get pods` (what is unhealthy?) → `describe` (State, Last State, Events) → `get events`
(what changed?) → `logs` / `logs --previous` (what does the app say?) → `exec` / `port-forward`
(test from inside) → **fix from Git** → **re-test the user-facing symptom**.

---

## RCA 1: Bad image (store-frontend release stuck)

**Symptom.** "Release v2.0.1 of the store frontend never finished; the old version is still serving."

**Impact.** None for users. `maxUnavailable: 0` (K-5) kept the 2 old pods serving, and the store stayed at HTTP 200 the whole time.

**Timeline (UTC).** 08:25:38 new ReplicaSet `66f6576b97` scaled up → 08:28 `ErrImagePull` → `ImagePullBackOff` → 08:35:39 rolled back, broken ReplicaSet scaled to 0.

**Diagnosis.**
1. `kubectl get pods -l app.kubernetes.io/name=store-frontend` → `store-frontend-66f6576b97-gsd67 0/1 ImagePullBackOff`; the 2 old pods Running.
2. `kubectl describe pod store-frontend-66f6576b97-gsd67` → Events:
   `Failed to pull image "ghcr.io/mahir339/devops-client:v2.0.1": rpc error: code = NotFound ... not found`
   `code = NotFound` means the registry was reached and authentication worked, but the tag does not exist (not an auth or network problem).
3. `kubectl rollout history` + `get rs -o custom-columns=...IMAGE` → revision 4 = `v2.0.1` (0 ready); the last good revision (2 ready) = `multiarch-f72ec1d…`.

**Root cause.** The Deployment was updated to the image tag `v2.0.1`, which was never pushed to GHCR.

**Fix.** `kubectl -n devops-store rollout undo deploy/store-frontend` → "successfully rolled out", 2/2 Running, store `200`. Git already contains the good image, so no Git change was needed.

**Prevention.** Deploy only immutable commit-SHA tags produced by CI; have the pipeline check that the tag exists (`docker manifest inspect`) before `kubectl apply`; alert when a rollout exceeds `progressDeadlineSeconds`.

---

## RCA 2: Wrong selector (products return 502)

**Symptom.** "The product list does not load; the site itself opens. Nobody deployed anything."

**Impact.** `GET /api/products/` returned **502** for all users. The store page and login were unaffected.

**Diagnosis.**
1. `curl` store → `200`, `/api/products/` → `502`: the gateway is up but gets no answer from catalog.
2. `kubectl get pods -l app.kubernetes.io/name=catalog` → 2/2 `1/1 Running`, 0 restarts: the app is healthy.
3. `kubectl get endpointslices -l kubernetes.io/service-name=catalog-api` → `ENDPOINTS <unset>`.
4. `kubectl describe svc catalog-api` → `Selector: app.kubernetes.io/name=catalog-api`, `Endpoints:` (empty), `Events: <none>`.
5. `kubectl get pods --show-labels` → pods are labelled `app.kubernetes.io/name=catalog`.

**Root cause.** The Service `catalog-api` was changed to select `name=catalog-api` (the Service's name) instead of the pod label `name=catalog`. It therefore had zero endpoints, and the gateway had no backend for `/api/products`.

Why this is hard to spot: nothing is red. The pods are Running, there are no events, and the catalog logs show no errors (no traffic arrives). The only clue is the empty endpoints.

**Fix.** `kubectl apply -f k4-app/06-catalog-service.yaml` → selector `name=catalog`, endpoints `10.244.2.39:10001, 10.244.1.26:10001`, products `200`. A 2nd apply printed `unchanged` (idempotent).

**Prevention.** Change Services only via Git with review; alert on Services with 0 ready endpoints; run a post-deploy smoke test (`k4-app/verify.sh`).

---

## RCA 3: Missing secret (identity rollout stuck)

**Symptom.** "After a config cleanup of identity, the rollout never finishes; login still works."

**Impact.** None for users. The old identity pods kept running. Env vars from a Secret are read only when a container starts, so the running pods still had valid values.

**Timeline (UTC).** 08:40:50 ReplicaSet `587684947b` scaled up → repeated `secret "identity-secret" not found` → 09:18:38 broken ReplicaSet scaled to 0.

**Diagnosis.**
1. `kubectl get pods -l app.kubernetes.io/name=identity` → `identity-587684947b-kpjxf 0/1 CreateContainerConfigError`.
   This status means the image is fine but Kubernetes cannot build the container config, so the container never starts and `kubectl logs` is empty.
2. `kubectl describe pod identity-587684947b-kpjxf` → Events:
   `Pulled ... already present on machine` (image OK) and `Warning Failed (x17) Error: secret "identity-secret" not found`.
3. `kubectl get secrets` (names only) → only `identity-secrets` exists.
4. `kubectl get deploy identity -o jsonpath='{...envFrom}'` → `{"secretRef":{"name":"identity-secret"}}`.

**Root cause.** A typo in the Deployment: `envFrom.secretRef.name: identity-secret` instead of `identity-secrets`. The Secret itself was never deleted.

**Fix.** `kubectl apply -f k4-app/02-identity-deployment.yaml` → rollout complete. Because the template was identical to the last good one, the old ReplicaSet was simply kept and no new pods were needed. Identity health `200`.

**Prevention.** Review YAML in Git; check in CI that every referenced Secret/ConfigMap exists (`kubectl apply --dry-run=server` plus a reference check); alert on `CreateContainerConfigError` and stuck rollouts. Never `describe` or `-o yaml` a Secret during an incident.

---

## RCA 4: OOMKilled (catalog CrashLoopBackOff)

**Symptom.** "After someone tuned catalog's resources to save cost, a new catalog pod keeps restarting."

**Impact.** None for users. `maxUnavailable: 0` kept the 2 old catalog pods serving; products stayed `200`.

**Timeline (UTC).** 09:19:04 ReplicaSet `8464769886` scaled up → OOMKilled 6 times → 09:28:15 broken ReplicaSet scaled to 0.

**Diagnosis.**
1. `kubectl get pods -l app.kubernetes.io/name=catalog` → `catalog-8464769886-6tf2p 0/1 CrashLoopBackOff 5 (2m8s ago)`.
2. `kubectl describe pod catalog-8464769886-6tf2p`:
   ```
   State:       Waiting   Reason: CrashLoopBackOff
   Last State:  Terminated
     Reason:    OOMKilled
     Exit Code: 137            # 128 + 9 = SIGKILL from the kernel
     Started:   09:25:16   Finished: 09:25:21   (5 s)
   Limits:   memory: 40Mi
   Requests: memory: 32Mi
   ```
3. `kubectl logs catalog-8464769886-6tf2p --previous` → normal startup ("Now listening on http://[::]:10001", "Application started" at 09:25:19), then the log just stops. There is no app error, because the kernel killed it from outside.
4. `kubectl top pods -l app.kubernetes.io/name=catalog` → healthy pods use **72Mi**.

**Root cause.** The memory limit was lowered to 40Mi, below the app's normal working set of about 72Mi. The kernel OOM killer stopped the container about 2 s after each start, which shows up as CrashLoopBackOff.

**Fix.** `kubectl apply -f k4-app/05-catalog-deployment.yaml` (request 128Mi / limit 384Mi, about 5× the measured usage) → rollout complete, products `200`.

**Prevention.** Size limits from measured usage (`kubectl top` / monitoring) plus headroom, never from guesses; re-run the K-5 k6 load test after resource changes; alert on `OOMKilled` and restart counts.

---

## RCA 5: Port mismatch (whole API down)

**Symptom.** "The whole API is down: no login, no products. The store page opens and all pods look green."

**Impact.** Full API outage: every `api.localtest.me` request returned **502**. This was the only drill with real user impact, because the Service sits in front of all pods and the rolling-update protection does not apply to it.

**Diagnosis.**
1. `curl http://api.localtest.me/health/ready` → `502`; `get pods -l app.kubernetes.io/name=gateway` → 2/2 Running, 0 restarts.
2. `kubectl describe svc gateway` → `Port: http 80/TCP`, **`TargetPort: 8080/TCP`**, `Endpoints: 10.244.2.22:8080, 10.244.1.8:8080`.
   Unlike RCA 2, the endpoints exist (pod IPs correct) but on the wrong port.
3. `kubectl get pods ... -o jsonpath='{..ports}'` → `[{"containerPort":10001,"name":"http"}]`.
4. `kubectl port-forward pod/<gateway> 18080:10001` + curl → **`direct to pod: 200`**: the pod is healthy, so the fault is between the Ingress and the pod.
   (`kubectl exec … sh -c '/dev/tcp/…'` failed: the gateway image has only a minimal `sh`, without bash or curl, which is common for slim production images.)

**Root cause.** The Service `gateway` `targetPort` was changed from the named port `http` (= 10001) to `8080`. Nothing listens on 8080, so every connection was refused and ingress-nginx returned 502.

**Second finding during the fix.** After `kubectl apply -f k2-core/04-gateway-service.yaml` the Service was correct (`TargetPort: http`, endpoints `:10001`), but the API **still returned 502**.
- `kubectl -n ingress-nginx logs deploy/ingress-nginx-controller` → `connect() failed (111: Connection refused) ... upstream: "http://10.244.1.8:8080/api/products/"`.
- `kubectl -n ingress-nginx exec deploy/ingress-nginx-controller -- /dbg backends get devops-store-gateway-http` → the cached Service still had `"targetPort": 8080`.

ingress-nginx had picked up the change to 8080 but not the change back to the named port, so its own cache was stale.

**Fix.**
1. `kubectl apply -f k2-core/04-gateway-service.yaml` (targetPort `http` from Git).
2. Force an ingress-nginx resync: `kubectl annotate ingress devops-store k7-resync=<timestamp>` → API `200`. A controller `rollout restart` was also done; it was not needed, but it is harmless.
3. The helper annotation was removed again, so the Ingress matches Git.

**Prevention.** Always use named target ports (`targetPort: http`, as in Git) so Service and container cannot drift apart; change Services only via Git; check that endpoint ports match the `containerPort`; after any fix, re-test the user-facing URL, not just the Kubernetes object; alert on 5xx at the Ingress.

---

## Lessons from the drill

| Status / signal | First thing to check |
|---|---|
| `ImagePullBackOff` / `ErrImagePull` | `describe` Events: `NotFound` = tag/name, `unauthorized` = pull secret, `timeout`/`no such host` = network |
| `CreateContainerConfigError` | `describe` Events: a missing Secret/ConfigMap/key. `logs` is empty |
| `CrashLoopBackOff` | `describe` → `Last State` reason + exit code (137 = OOMKilled/SIGKILL), then `logs --previous` |
| 502/503 + healthy pods | `describe svc` / endpointslices: **empty** = selector, **wrong port** = targetPort |
| Fixed in K8s but still failing | the proxy's view: ingress-nginx logs / `/dbg backends` |

The rolling-update settings from K-5 (`maxUnavailable: 0` + readiness probes) turned three of
the five faults (1, 3, 4) into "release stuck, users unaffected" instead of outages.
