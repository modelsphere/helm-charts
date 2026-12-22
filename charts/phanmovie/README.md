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
                   shared output volume and one PostgreSQL database per release
```

## Prerequisites

| Resource | Requirement |
| --- | --- |
| Database | For the default CloudNativePG (CNPG) setup, provision the login role and its matching password Secret first. The chart can create the database only. Alternatives include an existing PostgreSQL database or a standalone instance. See [Database](#database). |
| Storage | An RWX StorageClass or `sharedStorage.existingClaim`. The chart requests 500 GiB by default and marks the claim for retention on uninstall. |
| Models | Stage the weights on each GPU node under `/data/models` or set `models.existingClaim` to a read-only model volume. The chart does not download weights. |
| GPUs | Two GPUs per pool Pod, with a device plugin exposing `nvidia.com/gpu` or the resource selected by `model.gpuResource`. |
| Images | Check that the nodes can pull `4pdosc/phanmovie-router`, `4pdosc/phanmovie-server` and `4pdosc/phanmovie-executor` at the version in [Chart.yaml](Chart.yaml). |

## Install a single pool

From the helm-charts repository root, combine [examples/single-pool.yaml](examples/single-pool.yaml)
with a private values file outside the repository. The example runs one Router and
one two-GPU text/image-to-video Pod and requests 50 GiB of shared output storage.
Values in the last file take precedence. Supply both files on every upgrade.

### New installation with PostgreSQL

Start with [examples/standalone.yaml](examples/standalone.yaml). Copy it outside
the repository and adjust the model directory and storage classes for your cluster.

```bash
cp -n charts/phanmovie/examples/standalone.yaml ../video.local.yaml
```

- Set `models.hostPath` to the parent of the split model files. This example
  expects `/srv/video-models/diffusion_models/Phai-M1-22b-dev-transformer-bf16.safetensors`.
  Check the [required files](https://github.com/modelsphere/phanmovie/blob/main/env.md#model-files).
  For a different layout, adjust `models.root` and `PHANMOVIE_TRANSFORMER`.
  Helm replaces the entire `runtime.extraEnv` list on override.
- Set `executor.nodeSelector` if only some nodes have those files. For a model
  volume, use `models.existingClaim` instead of a node-local directory.
- If the default StorageClass cannot provision both volume types, specify
  `database.standalone.storageClass` for the ReadWriteOnce database and
  `sharedStorage.storageClass` for ReadWriteMany outputs.
- Override the [image settings](#configuration) when using a mirror.

### Existing PostgreSQL or CloudNativePG

For an existing database, replace the entire `database` block in your copy with the
following. The Secret must already contain the full PostgreSQL URL. Keep the same
Secret and release name when upgrading an existing installation.

```yaml
database:
  create: false
  existingSecret: video-postgres
  existingSecretKey: url
```

For CloudNativePG, omit the `database` block to use the [defaults](#cloudnativepg-defaults)
or configure `database.fromSecret` for the correct login role and cluster.

### Deploy and verify

Choose one database option before running the commands. Check your current context.
For a namespace-scoped account, use an existing namespace and omit `--create-namespace`.

```bash
chart=charts/phanmovie
helm upgrade --install movie "$chart" -n video --create-namespace \
  -f "$chart/examples/single-pool.yaml" -f ../video.local.yaml \
  --set strictClusterChecks=true --wait --timeout 30m
kubectl -n video get deployments,statefulsets,pods,svc,pvc
kubectl -n video port-forward svc/movie-router 8080:8080
```

In another terminal, run `curl -fsS http://127.0.0.1:8080/readyz` and
`curl -fsS http://127.0.0.1:8080/api/v3/contents/generations/config`.
[Submit a generation request](https://github.com/modelsphere/phanmovie/blob/main/api.md)
to verify the mounted weights. Model loading can happen on the first request.

For local validation, run
`helm lint --strict "$chart" -f "$chart/examples/single-pool.yaml" -f ../video.local.yaml`. Offline `helm template` cannot read
live credentials. It generates fresh credentials for standalone mode. Restrict
access to rendered Secrets and Helm release history.

### Connected Helm and offline rendering

Use `strictClusterChecks=true` with a connected Helm install, upgrade or
`--dry-run=server` preview. This checks the required CNPG and ModelRoute APIs
and fails when the configured CNPG password Secret cannot be read. The default
is `false` so offline tools can supply partial API lists with `--api-versions`.
API discovery alone cannot supply credentials.

When the CNPG lookup returns no data, a non-strict preview omits the generated
connection Secret. Pods need that Secret to start. A connected upgrade fails if
the source disappears while the release Secret still exists. A password Secret
with a mismatched username or missing password always fails validation.

For Argo CD, provision the database and two Secrets in advance. In the release
namespace, store the full database URL under `url` in the first Secret and a
stable `PHANMOVIE_INTERNAL_TOKEN` in the second. Reference them in your site values
to avoid cluster lookups for credentials and token changes on every render.

```yaml
database:
  existingSecret: movie-postgres
runtime:
  existingSecret: movie-token
```

## Database

### Standalone PostgreSQL

`database.standalone.enabled: true` starts a single PostgreSQL 16 StatefulSet,
a headless Service and a 10 GiB ReadWriteOnce claim in the release namespace.
This option is for testing and small deployments. It provides no replication or
automatic backup. It needs no CNPG operator, cross-namespace lookup, separate SQL
script or pre-created Secret. Keep `database.create: true`, leave `database.url`
and `database.existingSecret` empty and omit `database.fromSecret` overrides.

The chart generates separate admin and application passwords. An initialization
script creates the `phanmovie` login and database. Application Pods wait for the
login to work and receive only the application URL and internal token. Under
`database.standalone`, configure `image.repository`, `image.tag`, `image.pullPolicy`,
`storageClass`, `size`, `nodeSelector`, `tolerations` and `resources`. Use an image
compatible with the official `postgres:16-bookworm` initialization scripts and
data layout. Global `imagePullSecrets` also apply to PostgreSQL.

Keep the StatefulSet name, storage class and volume size stable across upgrades.
With the default resource names, uninstall retains `data-<release>-postgres-0`
and `<release>-postgres-auth`. Back them up together. Reinstall with the same name
and namespace to reuse them. Helm stops if it finds the data claim without its
credentials. Switching modes does not migrate an existing database.

### External database sources

Use a dedicated PostgreSQL database for each release. The role needs permission to
create tables. When standalone mode is disabled and `database.create: true`,
the chart selects the first configured source in the following order.

| Priority | Setting | Behavior |
| --- | --- | --- |
| 1 | `database.url` | Store a full PostgreSQL URL in `<release>-db`. Intended for explicit overrides and offline CI. |
| 2 | `database.existingSecret` | Read the URL directly from a Secret in the release namespace. `database.existingSecretKey` defaults to `url`. |
| 3 | `database.fromSecret` | Read a password with Helm `lookup` and build the connection URL. The default uses CloudNativePG. |

The first two options require an existing database and skip both the CNPG password
lookup and Database resource. For production, prefer a pre-created Secret so
credentials stay out of Helm values and command history. For example, use
`--set database.existingSecret=video-postgres --set database.existingSecretKey=dsn`.
Setting `database.create=false` forces the existing Secret option and requires
`database.existingSecret`. Keep `database.url` empty in that mode.

### CloudNativePG defaults

Set these fields under `database.fromSecret` in [values.yaml](values.yaml).

| Field | Default | Purpose |
| --- | --- | --- |
| `namespace` / `cluster` | `middleware` / `cnpg` | Namespace and name of the existing CNPG Cluster |
| `name` / `passwordKey` | `cnpg-rw` / `password` | Source Secret and password key in the CNPG namespace |
| `user` / `port` | `phanmovie` / `5432` | Existing login role and read-write Service port |
| `host` | empty | Defaults to `<cluster>-rw.<namespace>.svc.cluster.local`. Override for a different PostgreSQL host. |
| `database` | empty | Use the per-release name, or select an existing database by name. |
| `createDatabase` | `true` | Create a CNPG Database only when `database` is empty. Set to `false` for a pre-provisioned database. |

Check the role before installing. The ModelSphere Secret named `cnpg-rw` may belong to
the H3 role. For a dedicated `phanmovie` login, provision the role on CNPG and point
`name` to its password Secret. If that Secret includes `username`, the chart checks
it against `user`. Helm needs permission to read the source Secret, manage Secrets
in the release namespace and manage Database resources in the CNPG namespace when
creating a database. Keep access to Helm release records and rendered Secrets restricted.

With `database` empty and `createDatabase` enabled, the chart creates a
[CNPG Database](https://cloudnative-pg.io/docs/current/declarative_database_management/)
named `phanmovie_<namespace>_<release>_<hash>`, owned by the selected role. Long names
are truncated before adding the hash. The reclaim policy is `retain`. Uninstalling
removes the Database resource and keeps the data.

#### Access across releases

Separate database names keep each release's workers on its own task queue.
PostgreSQL roles apply across the cluster. Releases using the same login share
a trust boundary. The chart copies that role's credentials into each release's
connection Secret. Anyone who can read one of those Secrets and reach PostgreSQL
can use the role's permissions on every database it owns.

For independent tenants, provision a distinct login and password Secret for each
release. Set `database.fromSecret.user` and `database.fromSecret.name` accordingly,
restrict database grants and limit Secret access. Changing these settings on an
existing release requires a separate ownership and grants migration.

### Credentials and upgrades

The Server and Executor both receive `PHANMOVIE_DATABASE_URL` and
`PHANMOVIE_INTERNAL_TOKEN`. Helm generates a shared token and reuses it on connected
upgrades. It stores the token in `<release>-db` alongside a managed URL or in
`<release>-token` when using an external database Secret. To supply the token yourself,
set `runtime.existingSecret` to a Secret containing `PHANMOVIE_INTERNAL_TOKEN`.

After rotating a password in `database.fromSecret`, run a Helm upgrade to refresh
the local Secret and restart pool Pods. The rollout annotation tracks the connection
URL, so metadata-only edits to the source Secret leave Pods running.
If you rotate credentials directly in an externally managed Secret, restart the
pool Pods to reload their environment.

Back up the database and shared files before changing connection settings. Keep
the same database to retain tasks. The chart does not copy data between databases.
To reuse a previous runtime Secret with both values, set `database.existingSecret`
and `runtime.existingSecret` to its name and `database.existingSecretKey` to
`PHANMOVIE_DATABASE_URL`. Clear any higher-priority URL override.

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
  The Router and access log collector inherit top-level `schedulerName`,
  `priorityClassName`, `nodeSelector`, `tolerations`, `affinity` and `runtimeClassName`.
  Set overrides under `router` or `accessLog` for each component. Keep GPU-specific
  settings under `executor` to schedule the collector on CPU nodes.
  `model.gpus` is per Pod and must be 2. Swiss can discover pool Pods by their
  `app=<release>-phanmovie` label. Generic catalog keys for CART, cache and a
  single top-level image do not configure these workloads.
- **Executor memory** — Size `executor.resources.requests.memory` (default 64Gi)
  from measured peaks including shared memory. Kubernetes does not reserve the
  16Gi `executor.shmSize` separately. Set a memory limit if required by your cluster.
- **Prompt enhancement** — See the [Qwen4 deployment guide](https://github.com/modelsphere/phanmovie/tree/main/deploy/qwen4).
  To use the separate SGLang service, append `-f ../phanmovie/deploy/qwen4/client.yaml`.
  Use `server.enhancerEnv` with `valueFrom.secretKeyRef` for Server-only credentials.
  `runtime.extraEnv` is shared with the Executor. When a key also appears in
  `server.enhancerEnv`, the chart removes the shared entry from both containers
  and supplies the new value only to the Server. Use `runtime.retentionHours`
  or a shared `runtime.extraEnv` override for `PHANMOVIE_RETENTION_HOURS`.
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
  execution unless demand exceeds capacity. Install kube-state-metrics for this
  protection. The query uses `kube_deployment_spec_replicas` first, then a positive
  `kube_deployment_status_replicas_ready` count for the same Deployment. Without
  either count the query cannot hold current capacity. It reports visible positive
  demand, returns zero only when both job gauges confirm idle, and otherwise
  returns no sample. With the direct queue query, a single available metric
  contributes its count. When both are missing the query returns no sample.
  `queue.promql` overrides the query and expands
  `__SCOPE__` to the namespace, Service and pool labels.
- Legacy `pools.<workflow>.autoscaling` supports `Prometheus` and `JobSLO`.
  Use only one configuration style per pool. The legacy offline preview omits
  `spec.replicas` for autoscaled pools.

## ModelRoute

Enable [modelroute.yaml](examples/modelroute.yaml) only with the gateway controller
and its ModelRoute CRD installed. Replace `modelRoute.nginx.service` or provide
`modelRoute.nginx.selector`, set `modelRoute.nginx.outputConfigMap` to
`namespace/name` and set `modelRoute.url` to the public HTTPS URL ending in the route.
The route comes from `modelRoute.nginx.route`, then `serviceId`, then `modelRoute.route`,
and defaults to the Helm release name. If you previously used the implicit
`/phanmovie` path, set `modelRoute.route: phanmovie` to keep it. Choose distinct routes
when multiple namespaces share a gateway.
`server.config.publicBaseUrl` overrides the download origin and supports `__ROUTE__`.
The older `modelRoute.openrestyService` and `modelRoute.outputConfigMap` are fallbacks.
Configure authentication and access control before exposing the service.

## Rolling updates

Both containers receive the same drain timeout from `runtime.drainSeconds` or
the pool's `preStopDrainSeconds`. On SIGTERM the Server scheduler stops claiming
new tasks and keeps tracking its current attempt during the drain window. The
Executor publishes `result.json` atomically on shared storage. If the scheduler
exits before committing the result, another scheduler in the same pool can claim
the task after the lease expires and commit the saved result to PostgreSQL.
Keep the shared storage and database accessible across revisions.

## Schema upgrades and cleanup

The Server checks the schema on startup. A single process initializes missing
tables under a transaction lock. The [cleanup worker](https://github.com/modelsphere/phanmovie/blob/main/app/cluster/cleanup.py)
uses a session lock across pools. Use a direct PostgreSQL connection or a session pool for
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

CI runs Helm lint, template and helm-unittest. Run the additional Python tests
locally with pytest, PyYAML and promtool for the queue queries. Check more than
one Helm version when changing the schema. Run from the repository root.

```bash
helm version --short
helm lint --strict charts/phanmovie
helm template movie charts/phanmovie > /dev/null
helm unittest charts/phanmovie
python3 -m pytest -q charts/phanmovie/tests/test_chart.py
```
