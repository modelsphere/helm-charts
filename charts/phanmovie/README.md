# phanmovie

[Phanmovie](https://github.com/modelsphere/phanmovie) serves
[Phai M1](https://modelscope.cn/models/PhaiModelLab/Phai-M1), a video generation model
post-trained on **LTX-2.5**. The chart deploys a Router and four independently sized
workflow pools. Each pool has a Service and a Deployment. A Pod pairs one Server with
one Executor and reserves two GPUs. The default configuration uses eight GPUs.

```text
Client → Router ┬→ ti2vid_two_stages   Server + Executor × N
                ├→ msr_two_stages      Server + Executor × N
                ├→ dfr_high_quality    Server + Executor × N
                └→ dfr_msr             Server + Executor × N
                   shared output volume and one CloudNativePG database per release
```

## Prerequisites

| Resource | Requirement |
| --- | --- |
| Database | An existing CloudNativePG (CNPG) cluster, a login role and a matching password Secret. See [Database](#database). |
| Storage | An RWX StorageClass or `sharedStorage.existingClaim`. The chart requests 500 GiB by default and marks the claim for retention on uninstall. |
| Models | Stage the weights on each GPU node under `/data/models` or set `models.existingClaim` to a read-only model volume. The chart does not download weights. |
| GPUs | Two GPUs per pool Pod, with a device plugin exposing `nvidia.com/gpu` or the resource selected by `model.gpuResource`. |
| Images | Check that the nodes can pull `4pdosc/phanmovie-router`, `4pdosc/phanmovie-server` and `4pdosc/phanmovie-executor` at the version in [Chart.yaml](Chart.yaml). |

## Database

**Only CloudNativePG is supported.** The chart uses the existing cluster's read-write
Service, `<cluster>-rw.<namespace>.svc.cluster.local`. Set these fields under
`database.fromSecret` in [values.yaml](values.yaml).

| Field | Default | Purpose |
| --- | --- | --- |
| `namespace` / `cluster` | `middleware` / `cnpg` | Namespace and name of the existing CNPG Cluster |
| `name` / `passwordKey` | `cnpg-rw` / `password` | Source Secret and password key in the CNPG namespace |
| `user` / `port` | `phanmovie` / `5432` | Existing login role and read-write Service port |
| `database` | empty | Create a dedicated database, or supply the name of an existing CNPG database to skip creation |

Check the role before installing. The ModelSphere Secret named `cnpg-rw` may belong to
the H3 role. For a dedicated `phanmovie` login, provision the role on CNPG and point
`name` to its password Secret. If that Secret includes `username`, the chart checks
it against `user`. Helm needs permission to read the source Secret, manage Secrets
in the release namespace and manage Database resources in the CNPG namespace when
creating a database. Keep access to Helm release records and rendered Secrets restricted.

With `database` empty, the chart creates a
[CNPG Database](https://cloudnative-pg.io/docs/current/declarative_database_management/)
named `phanmovie_<namespace>_<release>_<hash>`, owned by the selected role. Long names
are truncated before adding the hash. The reclaim policy is `retain`. Uninstalling
removes the Database resource and keeps the data. Give each release its own database
so its workers only claim its own tasks.

On a connected install, Helm reads the password with `lookup` and builds a connection
URL in the release's `<release>-db` Secret. The Server and Executor read the URL from
its `url` key. Helm also generates an internal token and reuses it on upgrades.
To manage that token separately, set `runtime.existingSecret` to a Secret containing
`PHANMOVIE_INTERNAL_TOKEN` in the release namespace. Run a Helm upgrade after rotating
the CNPG password to refresh the local Secret and roll the pool Pods.

**Upgrading an existing deployment** — Back up the database and shared files first.
If the tasks already live on CNPG, pin `database.fromSecret.database` to that database
and select the matching cluster and role. Otherwise migrate the data to CNPG before
switching over. Leaving this field empty selects the release-specific database.
The chart does not copy old data. To keep the previous token during rollout, set
`runtime.existingSecret` to the previous runtime Secret (typically `<release>-runtime`).
Its old `PHANMOVIE_DATABASE_URL` key is ignored. Remove direct DSNs and previous
database Secret overrides from your values. Supply the updated values file on upgrade.

## Install a single pool

From the helm-charts repository root, save the following as `../video.local.yaml`.
Replace the Secret and claim names with those in your cluster. This example uses
two GPUs with one text/image-to-video replica.

```yaml
database:
  fromSecret:
    namespace: middleware
    cluster: cnpg
    name: phanmovie-credentials
    user: phanmovie
sharedStorage:
  existingClaim: video-output
models:
  existingClaim: video-models
pools:
  ti2vid_two_stages: {enabled: true, replicaCount: 1}
  msr_two_stages: {enabled: false}
  dfr_high_quality: {enabled: false}
  dfr_msr: {enabled: false}
```

```bash
helm lint --strict charts/phanmovie -f ../video.local.yaml
helm template movie charts/phanmovie -n video -f ../video.local.yaml
```

**Offline rendering is a preview.** Plain `helm template` cannot read the source
Secret and omits `movie-db`. The workloads still reference it. Applying the preview
with `kubectl apply` leaves the pools unable to start. Use cluster-connected Helm
for installation. Check your Kubernetes context before running these commands.

```bash
helm upgrade --install movie charts/phanmovie -n video --create-namespace -f ../video.local.yaml
kubectl -n video get deployments,pods,svc
kubectl -n video port-forward svc/movie-router 8080:8080
```

In another terminal, run `curl -fsS http://127.0.0.1:8080/readyz` and
`curl -fsS http://127.0.0.1:8080/api/v3/contents/generations/config`.
Once this chart version is published, add the repository with
`helm repo add modelsphere https://modelsphere.github.io/helm-charts` and replace
the local chart path with `modelsphere/phanmovie --version 0.1.0`.

## Configuration

- **Images** — Each of `router.image`, `server.image` and `executor.image` supports
  `repository`, `tag` and `pullPolicy`. Empty tags use `appVersion`. Use
  `imagePullSecrets` for private registries. For preloaded images, set the local
  repository, tag and `pullPolicy: Never`. The access log collector uses the Server image.
  Legacy `images.<component>` and `imagePullPolicy` take precedence if supplied.
- **Weights** — The default model mount is `/mnt/models`. Set `models.root` and
  `models.msrLora` relative to that directory. The default root is `LTX-2.5`.
  Set `root: "."` when the weights sit directly in the mount. A model PVC takes
  precedence over host paths. For host storage, `pools.<workflow>.models.hostPath`
  overrides `model.localPath`, which overrides `models.hostPath`.
- **Routing** — `pools.<workflow>.enabled: false` removes the pool and its route.
  With fixed replicas, `replicaCount: 0` keeps the route without ready Pods.
  `router.replicaCount` defaults to one. Legacy `router.replicas` takes precedence.
  With one active pool, `router.enabled: false` exposes its Service directly.
  For a Router alone, set `server.enabled: false` and provide `router.poolUrls`
  such as `{ti2vid_two_stages: ["http://pool:8000"]}`. This mode creates no database,
  storage or GPU workloads.
- **Scheduling** — For a paired Pod, the pool's `executor` settings take precedence
  over global `executor`, `server` and top-level scheduling settings, in that order.
  `model.gpus` is per Pod and must be 2. Swiss can discover pool Pods by their
  `app=<release>-phanmovie` label. Generic catalog keys for CART, cache and a
  single top-level image do not configure these workloads.
- **Prompt enhancement** — See the [Qwen4 deployment guide](https://github.com/modelsphere/phanmovie/tree/main/deploy/qwen4).
  To use the separate SGLang service, append `-f ../phanmovie/deploy/qwen4/client.yaml`.
  Use `server.enhancerEnv` with `valueFrom.secretKeyRef` for Server-only credentials.
  `runtime.extraEnv` is shared with the Executor.
- **Access logs** — During migration from `accessLog.mode: legacy`, switch to
  `shard` first. Enable `collect` once all legacy writers have exited.

## Autoscaling

By default, `pools.<workflow>.replicaCount` controls capacity. To scale dynamically,
choose one of the following overlays per pool. Both examples scale only
`ti2vid_two_stages` from one to three replicas. Each additional replica consumes
two GPUs. The Router and Qwen4 scale independently.

| Overlay | Behavior |
| --- | --- |
| [autoscaling.yaml](examples/autoscaling.yaml) | `scaler` creates an LLMScaler using the custom decision provider. `sloRequirement` creates a JobSLORequirement for the [decision service](https://github.com/modelsphere/helm-charts/tree/main/charts/llm-slo-decision-gen). Set `scaler.serverAddress` to its base URL. |
| [prometheus.yaml](examples/prometheus.yaml) | Direct Prometheus mode uses `autoscaling.prometheusURL` and per-pool `autoscaling`. It scales from ready jobs per replica and suppresses scale-down during execution. |

Install the [LLMScaler controller](https://github.com/modelsphere/helm-charts/tree/main/charts/llmscaleoperator),
the corresponding CRDs, Prometheus Operator, Prometheus and kube-state-metrics.
Set `serviceMonitor.labels` to match the Prometheus selector. Check that
`phanmovie_pool_ready_jobs`, `phanmovie_pool_executing_jobs` and Deployment metrics
are present. Preview either overlay by appending its `-f` argument to the install command.

```bash
helm template movie charts/phanmovie -n video -f ../video.local.yaml -f charts/phanmovie/examples/autoscaling.yaml
kubectl -n video get deployment,llmscaler,jobslorequirement
```

- Set `scaler` and `sloRequirement` globally or override either under
  `pools.<workflow>`. Set an explicit `sloRequirement.maxReplicas` to let the
  decision service manage the pool. Keep at least one replica to report queue metrics.
  A new pool with `scaler.enabled` starts at `minReplicas`. Connected upgrades retain
  the live replica count. Select a fixed `replicaCount` when handing control back.
- `queue.maxDepth` sets the target tasks per replica. With an upper bound and
  `queue.holdWhileExecuting` enabled, the default query holds capacity during
  execution unless demand exceeds capacity. It falls back to the configured maximum
  if replica metrics disappear. `queue.promql` overrides the query and expands
  `__SCOPE__` to the namespace, Service and pool labels.
- Legacy `pools.<workflow>.autoscaling` supports `Prometheus` and `JobSLO`.
  Use only one configuration style per pool. The legacy offline preview omits
  `spec.replicas` for autoscaled pools.

## ModelRoute

Enable [modelroute.yaml](examples/modelroute.yaml) only with the gateway controller
and its ModelRoute CRD installed. Replace `modelRoute.nginx.service` or provide
`modelRoute.nginx.selector`, set `modelRoute.nginx.outputConfigMap` to
`namespace/name` and set `modelRoute.url` to the public HTTPS URL ending in the route.
The route comes from `modelRoute.nginx.route`, then `serviceId`, then `modelRoute.route`.
`server.config.publicBaseUrl` overrides the download origin and supports `__ROUTE__`.
The older `modelRoute.openrestyService` and `modelRoute.outputConfigMap` are fallbacks.
Configure authentication and access control before exposing the service.

## Schema upgrades and cleanup

The Server checks the schema on startup. A single process initializes missing
tables under a transaction lock. The [cleanup worker](https://github.com/modelsphere/phanmovie/blob/main/app/cluster/cleanup.py)
uses a session lock across pools. Keep the direct CNPG read-write connection for
session affinity. Older cleanup workers can still run until the old Pods exit.

Every five minutes the worker marks expired jobs in batches of up to 100, commits,
then archives requests and removes files before deleting purged rows. An interrupted
batch resumes on a later pass. Jobs are retained for 24 hours by default. Request
archives contain user inputs. Restrict access to the shared volume. Archives cover
the current UTC day and the previous 30 days. To stop creating archives, add
`{name: PHANMOVIE_ARCHIVE_REQUESTS, value: "false"}` to `runtime.extraEnv`.
Existing archives still expire. Monitor `phanmovie_cleanup_*` using the maximum
across Server replicas per `kind` to avoid counting the same work twice.

```sql
SELECT kind, next_run, last_success, duration_s, runs, removed, failures, lock_timeouts
FROM pm_maintenance ORDER BY kind;
SELECT pid, state, xact_start, wait_event_type, wait_event
FROM pg_stat_activity WHERE application_name = 'phanmovie-cleanup';
```

## Tests

Run from the repository root with Helm, helm-unittest, pytest and PyYAML installed.
Install promtool to also exercise the queue queries.

```bash
helm unittest charts/phanmovie
python3 -m pytest -q charts/phanmovie/tests/test_chart.py
```
