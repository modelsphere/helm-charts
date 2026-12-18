# minimax-h3

A self-hosted, MiniMax H3-compatible video generation service for the open-weight
MiniMax H3 models: the H3 Router, the H3 Server and SGLang in one release. Source and
API documentation: [modelsphere/minimax-h3-server](https://github.com/modelsphere/minimax-h3-server).

This is an independent project, not affiliated with or endorsed by MiniMax.

```
client ──► Router (Deployment, stateless, optional)
             │
             ├─► fl2va pool   Server Pod ×N ┐ each Pod: container server ──► container sglang (4 GPUs)
             │                              │   FL2VA weights, --tp-size 4 --ulysses-degree 1
             └─► ref2va pool  Server Pod ×M ┘   Ref2VA weights + Turbo LoRA, --warmup-mode request
                     │
                     └──── shared asset volume (RWX PVC) + PostgreSQL
```

- **Two capability pools, sized separately** (`pools.fl2va.replicaCount`,
  `pools.ref2va.replicaCount`). Pools differ only in `H3_SERVICE_CAPABILITY` (set from the
  pool name) and in the SGLang weights and parallelism; everything else comes from the shared
  `server:` / `sglang:` sections, which a pool's own `sglang:` overrides. Tasks carry their
  `required_capability`, so both pools share one database without picking up each other's work.
- **Server and SGLang share a Pod.** A Server has exactly one backend and one task worker,
  and SGLang runs one generation at a time, so one-to-one wastes nothing. **More concurrency
  means more replicas.**
- **`H3_SGLANG_URL` is the Pod IP, not 127.0.0.1.** The Server stores the backend URL with
  each task; when a lease expires another replica takes the task over and polls that URL. A
  localhost URL would send it to its own SGLang, where the job does not exist.
- **Shared asset volume.** Server and SGLang must see the same directory at the same path, so
  every Pod mounts one RWX PVC. A block volume (RWO) does not work: replicas run on different
  nodes. The PVC carries `helm.sh/resource-policy: keep`, so uninstalling the chart keeps the data.
- **The Router targets each pool's ClusterIP Service** (`<release>-server-<pool>-svc`), so only
  Ready Pods receive traffic and changing `replicaCount` needs no Router restart. Headless
  Services remain for the ServiceMonitor to scrape each Pod.
- **The Router is optional.** With `router.enabled: false`, the shared `<release>-server-api`
  Service serves directly (query, delete, download and dashboard work through any Server);
  only one pool may be enabled in that shape.
- **PostgreSQL is external.** By default the chart reads the password of the shared
  CloudNativePG cluster that the [modelsphere](https://github.com/modelsphere/modelsphere)
  installer creates (`middleware/cnpg-rw`, user `h3`) and gives each release a database of its
  own there, `h3_<namespace>_<release>_<hash>` (see [Database](#database)). Or point `database.url`
  at any PostgreSQL. Secrets cannot be
  referenced across namespaces, so the chart writes a DSN-only Secret in its own namespace.

## Prerequisites

| Dependency | Notes |
| --- | --- |
| PostgreSQL | The modelsphere installer's CloudNativePG cluster (zero-config default), or any reachable instance with a database for H3 |
| RWX StorageClass | CephFS, NFS or similar; `sharedStorage.storageClass` empty uses the cluster default |
| GPUs | 4 per SGLang replica (`nvidia.com/gpu: 4`), NVIDIA device plugin or GPU Operator |
| Weights | hostPath `<model.localPath>/{FL2VA,Ref2VA,Turbo}`, or `/data/models/MiniMax-H3/{FL2VA,Ref2VA}` + `/data/models/Minimax-h3-Turbo` without `model.localPath`, **synced to the GPU nodes first**; a PVC works too |

## Upgrading to 0.3

- **`pools.fl2va.replicaCount` now defaults to 1 (was 2).** A release that relied on the default
  shrinks to one FL2VA replica on upgrade. Set `replicaCount` explicitly to keep the old size.
- The per-pool model paths are no longer defaults in `values.yaml`. Without `model.localPath`
  they resolve to the same `/data/models/...` paths as before, and explicit `hostPath` values win.
- `database.fromSecret` now defaults to the modelsphere CNPG cluster, with a database of the
  release's own that the chart creates there. See [Database](#database). A release that gives
  `database.url` or `database.existingSecret` is unaffected. A 0.2 release that built its DSN
  from `database.fromSecret` ran on `minimaxh3`, 0.2's default: on upgrade the chart reads the
  database from the release's own DSN Secret and **stays on it**, creating nothing, so its tasks
  are kept. That needs the live cluster (`lookup`); a plain render cannot see it, so pin
  `database.fromSecret.database: minimaxh3` when you render offline or want it explicit.
- `helm upgrade --reuse-values` from 0.2 renders: it carries the 0.2 chart's values, which have
  none of the new maps, and those read as off (no scaler, no SLO requirement).
- `sloRequirement.queue.maxDepth` now applies to both pools when set; unset, the pools keep 5
  (FL2VA) and 2 (Ref2VA).

## Install

```bash
helm repo add modelsphere https://modelsphere.github.io/helm-charts
helm install h3 modelsphere/minimax-h3 -n minimax-h3 --create-namespace -f my-values.yaml
```

A typical `my-values.yaml`:

```yaml
database:
  url: postgresql://h3:<password>@postgresql.db.svc.cluster.local:5432/minimaxh3
sharedStorage:
  storageClass: cephfs
model:
  localPath: /srv/models/MiniMax-H3   # FL2VA/, Ref2VA/ and Turbo/ underneath
pools:                        # both pools are on by default; disable one you do not need
  fl2va:
    replicaCount: 2           # default 1
  ref2va:
    replicaCount: 1
    # an explicit path still wins over model.localPath:
    # turbo: {lora: {hostPath: /srv/models/Minimax-h3-Turbo}}
router:
  service:
    type: NodePort            # direct access for testing; keep ClusterIP behind a gateway
    nodePort: 30880
server:
  config:
    publicBaseUrl: https://h3.example.com   # see "Behind a gateway"
```

Without GPU quota, run the control plane only and point it at an existing SGLang:

```yaml
sglang:
  enabled: false
server:
  externalSglangUrl: http://sglang.example.internal:30010   # shared by every replica
pools:
  ref2va:
    turbo: {enabled: false}   # Turbo needs the in-Pod SGLang, see Ref2VA
```

## Behind a gateway

**Download URLs point back at H3** (`<base>/v2/video_generation/<task_id>/content`), not at
object storage. By default the base is built from the request's `Host`,
`X-Forwarded-Host` and `X-Forwarded-Proto`. Behind an API gateway, set
`server.config.publicBaseUrl`: the Host the Server sees is then an internal address the client
cannot reach, and when H3 sits under a gateway sub-path (`https://gw.example.com/h3`) the
derived base loses the prefix. The setting applies to existing tasks and callback payloads too.

The gateway must also:

- accept request bodies of at least 64 MiB (I2V accepts base64 images; the Router refuses
  larger bodies itself);
- pass the `Range` header through (downloads support HTTP ranges);
- allow long-lived downloads (no short read/send timeouts).

## Probes

| Probe | Endpoint | On failure |
| --- | --- | --- |
| liveness | `/healthz` | container restart |
| readiness | `/readyz` | removed from Service endpoints |
| startup | `/healthz` | holds the other two off until the process is up |

**`/readyz` reflects database health**: with the database unavailable it returns 503 and the
replica leaves the Service. Turn it off with `server.config.readinessChecksDatabase: false`.

| `readinessChecksDatabase` | `/readyz` during a DB outage | `/healthz` | task create | Pod restarts |
| --- | --- | --- | --- | --- |
| `true` (default) | **503** (out of the Service) | 200 | 500 | 0 |
| `false` | 200 | 200 | 500 | 0 |

With it on, a database blip makes **every replica NotReady at once**; with it off, requests keep
arriving and fail with 500. During a full outage the two behave the same. What it buys is that
replicas which alone cannot reach the database step aside, and that a wrong DSN stalls a
rolling update instead of replacing every replica with a broken one.

Two rules go the other way on purpose:

- **liveness does not check the database**, or an outage would restart every replica in a loop;
- **startup uses `/healthz`, not `/readyz`**, so a database still coming up during an install
  does not fail the Pod's startup window.

The SGLang container's probes check that the model is resident on the GPUs
(`files/sglang-model-loaded.py`), not just HTTP `/health`: after a CUDA OOM kills a diffusion
worker, the main process stays up and `/health` keeps answering 200.

## Termination and draining

Deleting a Pod or rolling an update keeps in-flight tasks by default:

```yaml
sglang:
  preStop: {enabled: true, drainDeadlineSeconds: 600, lingerSeconds: 360}
  terminationGracePeriodSeconds: 1200
server:
  config: {leaseSeconds: 300}
```

1. **SGLang's own graceful shutdown times out under diffusion.** On SIGTERM it asks the
   scheduler to drain, but a worker inside the denoising loop cannot answer within SGLang's
   fixed 5 s shutdown timeout, so it falls back to terminate and kill, losing the running job.
   The preStop hook therefore **waits until SGLang is idle and then sends SIGTERM itself**;
   an idle scheduler answers at once and shuts down cleanly.
2. **It lingers after draining.** The server container has no slow shutdown, so the bookkeeping
   for its in-flight task is finished by **another replica** that takes the lease over and polls
   the stored backend URL, which is this Pod's IP. The Pod must outlive that takeover, which
   happens at the latest when the lease expires: **`lingerSeconds` must exceed
   `leaseSeconds`**, and the template checks it.
3. **Leases are short (300 s).** A task runs for 70–170 s; a long lease would delay takeover
   past the life of the Pod.

The grace period must cover the worst preStop path, `drainDeadlineSeconds + lingerSeconds`;
the template checks that too.

Not covered: power loss, an OOM kill of the whole Pod, or `--force --grace-period=0`. A task in
flight then stays `running` briefly, and is bounded by `server.config.maxAttempts` (submissions
to SGLang, default 5, then `TooManyAttempts`) and `server.config.queueTimeoutSeconds` (the
task's total lifetime, default 86400 s).

The cost: with work in flight, each Pod takes `remaining generation time + linger` to exit,
and rolling updates are correspondingly slower.

## Monitoring

The Server exposes two Prometheus endpoints:

| Endpoint | Content |
| --- | --- |
| `/metrics` | Kept stable for existing dashboards: `h3_tasks{status}`, tasks created in the last 24 h and currently in that state |
| `/metrics/queue` | Live queue and backend gauges, all named `h3_queue_*`; this is what the ServiceMonitor scrapes |

| Metric | Labels | Meaning |
| --- | --- | --- |
| `h3_queue_tasks` | `status`, `capability` | Tasks per state. **Each Pod reports only its own capability**, so the Prometheus `service` label maps 1:1 to a pool |
| `h3_queue_oldest_queued_age_seconds` | — | Age of the oldest queued task |
| `h3_queue_oldest_running_age_seconds` | — | Age of the oldest running task; keeps climbing for a stuck one |
| `h3_queue_waiting_takeover` | — | Running tasks with an expired or empty lease, waiting for takeover; sustained `> 0` means every replica of that capability is down or stuck |
| `h3_queue_backend_unavailable` | — | Running tasks currently cut off from SGLang and retrying within their lease; sustained `> 0` means an SGLang problem |
| `h3_queue_running_on_instance` | `h3_instance` | Tasks this replica is executing |
| `h3_queue_completed_24h` | `status` | Tasks completed in the last 24 h |
| `h3_queue_backend_up` | `capability` | Whether this Pod's SGLang is reachable |
| `h3_queue_backend_jobs` | `capability`, `state` | Jobs on this Pod's SGLang, see below |
| `h3_queue_build_info` | `capability`, `h3_instance` | Always 1 |

### Label values

| Label | Values | Notes |
| --- | --- | --- |
| `status` | `queued` \| `running` \| `succeeded` \| `failed` \| `cancelled` | `queued`/`running` are backlog, the rest terminal. There is no `completed`: that is a `state` value |
| `capability` | `fl2va` \| `ref2va` | `fl2va` = text-to-video and first/last-frame image-to-video, `ref2va` = reference-media generation |
| `state` | `queued` \| `completed` \| `failed` | SGLang's own job states, not H3 task states |
| `h3_instance` | Server Pod name | |
| `service` | `<release>-server-<pool>` | Added by Prometheus at scrape time. The ServiceMonitor selects only headless Services labelled `minimax-h3/scrape=true`, so each Pod is scraped once. Use the full name in queries |

> For autoscaling use the backlog, `h3_queue_tasks{status=~"queued|running"}`, per pool with
> `max by (service) (...)`. `waiting_takeover` and `backend_unavailable` are failure alerts, not
> scaling signals.
>
> ⚠️ **An idle pool has no series, not a zero.** With `queued=0` and `running=0` its
> `h3_queue_tasks` rows do not exist, and HPA/KEDA read that as "no data". Fall back explicitly:
>
> ```promql
> max by (service) (h3_queue_tasks{status=~"queued|running"}) or vector(0)
> ```
>
> To tell an idle pool from a dead one, use `h3_queue_backend_up` or `h3_queue_build_info`, which
> exist whenever a Pod is up.

### What `h3_queue_backend_jobs` counts

**SGLang jobs, not H3 tasks**: the Server calls `GET /v1/videos` on its Pod's SGLang (SGLang
exposes no `/metrics` and no queue depth in `/stats`) and counts the jobs by `status`. The result
is cached for 5 s per Pod; with the backend unreachable only `h3_queue_backend_up 0` is reported.

| | `h3_queue_tasks` | `h3_queue_backend_jobs` |
| --- | --- | --- |
| Source | the PostgreSQL task table | this Pod's SGLang `GET /v1/videos` |
| Scope | **per capability**; replicas of a pool report the same value (use `max`, never `sum`) | **this Pod only** (`sum` is fine) |
| States | H3 task states | SGLang job states |

A task that is `running` in H3 has been submitted to SGLang, which runs one job at a time, so it
may still wait in SGLang's queue (`state="queued"`):

```promql
sum(h3_queue_backend_jobs{state="queued"})                          # backend backlog; sustained > 1 = add replicas
max(h3_queue_tasks{status="running"}) - sum(h3_queue_backend_jobs{state="queued"})   # actually on a GPU
```

High `h3_queue_tasks{status="queued"}` without a backend backlog means too few Server workers;
a backend backlog means too few GPUs. `/v1/videos` returns every job since SGLang started, so
`state="completed"` only grows: **only `state="queued"` is meaningful.**

### Two more pitfalls

- **The label is `h3_instance`, not `instance`**: Prometheus attaches its own `instance`
  (`IP:port`), `job`, `namespace` and `pod`, and would rename a clashing label to `exported_instance`.
- **Apart from `h3_queue_running_on_instance` and the two backend series, values are
  cluster-wide**: every replica reads the same database. Aggregate with `max()`; `sum()`
  multiplies by the replica count.

### Scraping

The ServiceMonitor needs the Prometheus Operator CRDs (e.g. kube-prometheus-stack):

```yaml
serviceMonitor:
  enabled: true
  labels:
    release: kube-prometheus-stack   # whatever your Prometheus's serviceMonitorSelector matches
```

**Do not drop the label.** kube-prometheus-stack selects ServiceMonitors by its release label;
without a match the object is created, looks fine in `kubectl get`, and is silently never
scraped. Find the selector, then check that targets really exist rather than just the object:

```bash
kubectl get prometheuses -A -o custom-columns=NS:.metadata.namespace,SEL:.spec.serviceMonitorSelector
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 19090:9090 &
curl -s 'http://localhost:19090/api/v1/targets?state=active' | grep -c minimax
curl -s 'http://localhost:19090/api/v1/query?query=h3_queue_tasks'
```

## Ref2VA (Turbo LoRA on by default)

Both pools are on by default. To serve one capability only, disable the other (at least one
must stay, or the render fails):

```yaml
pools:
  ref2va:
    enabled: false     # T2V/I2V only
```

The Ref2VA pool runs `lmsysorg/sglang:v0.5.19`. Reference media can be combined with
`first_frame` and `last_frame` images (at most one per frame role); such requests stay in the
Ref2VA pool and need SGLang v0.5.19 or newer. The Router points `H3_REF2VA_SERVICE_URLS` at
this pool automatically.

Ref2VA loads the LightX2V 8-step 768p LoRA by default. Download it on **every node that can run
Ref2VA**:

```bash
hf download lightx2v/Minimax-h3-Turbo \
  minimax_h3_ref2v_turbo_8step_v1.0_768p_bf16.safetensors \
  --local-dir /data/models/Minimax-h3-Turbo
```

`pools.ref2va.turbo` is the only place Turbo is configured:

```yaml
pools:
  ref2va:
    turbo:
      enabled: true
      lora:
        hostPath: /data/models/Minimax-h3-Turbo
        weightName: minimax_h3_ref2v_turbo_8step_v1.0_768p_bf16.safetensors
        scale: 1.0
        alpha: 8
      sampling:
        numInferenceSteps: 9
        flowShift: 6.0
        audioFlowShift: 3.0
```

From this switch the template renders the `--lora-*` arguments (`--lora-nickname h3-ref2va-turbo`
and `--lora-merge-mode auto` are fixed), a read-only `/lora` mount, and three Server environment
variables. The base Ref2VA weights stay mounted at `/model`. A missing directory or file keeps the
replica from starting; there is no silent fallback to the base model. If only some nodes carry the
LoRA, label them and set `nodeSelector` on the Ref2VA pool.

The sampling settings `9 / 6.0 / 3.0` go to the Ref2VA Server only. SGLang v0.5.19 counts the
trailing zero sigma as a step, so `9` means eight denoiser evaluations. Keep the LoRA and sampling
identical across Ref2VA replicas, and recheck the step convention when upgrading SGLang. FL2VA
keeps its image, parallelism and 50-step sampling. The API does not change and the public model
name stays `MiniMax-H3`.

To switch, pause new Ref2VA requests, drain queued and running tasks, update the whole pool and
resume. Base mode is one switch:

```yaml
pools:
  ref2va:
    turbo:
      enabled: false
```

Without Turbo the LoRA mount and sampling variables are gone, and Ref2VA requests omit
`num_inference_steps`, `flow_shift`, `audio_flow_shift` and `quality`, leaving SGLang's base
defaults. `--warmup-mode request --warmup-steps 2` stays in both modes: H3 needs both ends of
the sigma interval, so SGLang's default one-point warmup is invalid.

The chart owns all of these. The same keys in `extraArgs`, `extraEnv` or
`extraVolumes`/`extraVolumeMounts`, or the old `server.config.ref2va*` keys, fail the render
with a pointer to the setting that replaces them.

Turbo does not work with an external SGLang: `turbo.enabled: true` together with
`sglang.enabled: false` is refused. Base mode can use an external backend.

**Server image protocol.** In both Turbo states, Ref2VA Pods first run the `ref2va-config-check`
init container from **the same Server image**, which checks that the image declares Ref2VA config
protocol 1; an older image stops at initialization with an explicit error. FL2VA does not run it.

**Weights are on hostPath: label nodes, do not pin hostnames.** When only some machines carry the
weights, label them and select on the label, so scheduling and capacity stay with Kubernetes
(pinning a hostname leaves the Pod Pending when that node has no free GPUs):

```bash
kubectl label node <node> minimax-h3/model=present
```

```yaml
pools:
  ref2va:
    sglang:
      nodeSelector: {minimax-h3/model: present}
```

## Exposing through openresty (optional)

With [autoconfig](https://github.com/modelsphere/autoconfig) and
[llm-openresty](https://github.com/modelsphere/llm-openresty) in the cluster, the chart can
publish itself as a **video ModelRoute**; autoconfig renders the openresty route and reloads it,
and the service is reachable at `https://<host>/<modelRoute.route>/v2/...`:

```yaml
modelRoute:
  enabled: true
  route: minimax-h3            # or serviceId / nginx.route, see "Generic engine values"
  nginx:
    service: <ns>/openresty
    outputConfigMap: <ns>/openresty-conf
server:
  config:
    publicBaseUrl: https://<host>/minimax-h3   # openresty strips /<route>/; H3 adds it back to download URLs
```

The ModelRoute lives in the release's namespace (its references to openresty are `ns/name`), so it
is removed with the release and never points at a backend that is gone. Without autoconfig keep
`modelRoute.enabled: false`, the default; the render refuses a ModelRoute on a cluster that does
not serve the CRD.

| Value | Default | Notes |
| --- | --- | --- |
| `modelRoute.route` | `minimax-h3` | External path prefix when neither `modelRoute.nginx.route` nor `serviceId` is set. The tail of `server.config.publicBaseUrl` must match the resolved route (the render checks) |
| `modelRoute.values.rate_limit` | `200Mbps` | **Total** download bandwidth across all download connections. openresty is shared with other models, and a few concurrent video downloads can fill the NIC |
| `modelRoute.values.download_conn_limit` | `"20"` | Concurrent downloads across all clients; `rate_limit` is split evenly between them. Quote it: the CRD map is string-typed |
| `modelRoute.values.max_body_size` | `64m` | Request body limit |
| `modelRoute.values.auth` | on | Bearer API keys from openresty's key file; `auth: "false"` turns it off. `auth_public_paths` defaults to the download path, since `content.url` is handed to end users |

## Database

With no `database.*` values the chart connects to the CloudNativePG cluster from the
modelsphere installer (Cluster `middleware/cnpg`), whose bootstrap creates role `h3` and keeps
its password in Secret `middleware/cnpg-rw`. The chart `lookup`s that Secret and writes the DSN
`postgresql://h3:<pw>@cnpg-pooler-rw.middleware.svc.cluster.local:5432/<database>` into a Secret
of its own (user and password URL-escaped).

### Which host

Three values answer three different questions, so none of them replaces `host`:

| | answers |
| --- | --- |
| `fromSecret.namespace` + `.name` | which Kubernetes Secret holds the password |
| `fromSecret.cluster` | which CloudNativePG Cluster the `Database` object is created on |
| `fromSecret.host` | which address to connect to |

`host` empty resolves to `<cluster>-pooler-rw.<namespace>.svc.cluster.local`: the PgBouncer
Pooler the modelsphere installer applies with the Cluster. It is derived from `cluster` and
`namespace` rather than written into `values.yaml`, so overriding either moves the host with it.
With no `cluster` it falls back to `<name>.<namespace>.svc.cluster.local`.

Set `host` to `<cluster>-rw.<namespace>.svc.cluster.local` — the primary itself — for either of:

- a CloudNativePG install predating the Pooler, where `make pooler` was never run. Otherwise an
  upgrade repoints the DSN at a Service that does not resolve and the workers lose the database;
- a workload that needs a session of its own: plain `SET`, session advisory locks,
  `LISTEN`/`NOTIFY`, temporary tables. PgBouncer runs in transaction mode. H3 itself needs none
  of these — it claims tasks with `FOR UPDATE SKIP LOCKED` and takes only transaction-scoped
  advisory locks — so the Pooler is the default.

Changing `host` between this Cluster's own Services (`<cluster>-rw`, `-ro`, `-r`,
`<cluster>-pooler-*`) keeps the release on the database it already runs on. Pointing it at a
different PostgreSQL gives the release its own database there, so copy the data over first if it
should keep the old one. Any spelling in-cluster DNS resolves to the same Service counts as the
same host (with `.svc`, with `.svc.cluster.local`, or with neither), as do differences in case or
a trailing dot. `-ro` and `-r` count as the same database but the workers write, so do not point
`host` at them.

**Each release gets a database of its own**: `h3_<namespace>_<release>_<hash>` (lowercased,
other characters as `_`, cut to fit PostgreSQL's 63 bytes; `<hash>` is 8 hex of
`<namespace>/<release>`, so `video-a/h3` and `video/a-h3` stay apart although both fold to
`h3_video_a_h3`). A release that already runs on a database (its DSN Secret names one on the same
host, as after an upgrade from 0.2) keeps it and renders no `Database`. Otherwise the chart renders
a CloudNativePG `Database` in the Cluster's namespace that creates it, owned by `h3`:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata:
  name: h3-<namespace>-<release>-<hash>   # the database name with _ as -
  namespace: middleware
spec:
  cluster: {name: cnpg}
  name: h3_<namespace>_<release>_<hash>
  owner: h3
  ensure: present
  databaseReclaimPolicy: retain
```

`retain`: uninstalling the release deletes the `Database` object and keeps the database and its
data; drop it by hand when it is no longer wanted. The installing identity needs `get`, `create`
and `patch` on `databases.postgresql.cnpg.io` in that namespace.

| Value | Default | |
| --- | --- | --- |
| `database.fromSecret.namespace` / `.name` | `middleware` / `cnpg-rw` | Where the password is; set either to `""` to turn the lookup off |
| `database.fromSecret.database` | `""` | Empty: the database the release already runs on, else its own, created as above. A name (such as the bootstrap's `minimaxh3`) is used as it is and nothing is created |
| `database.fromSecret.createDatabase` | `true` | Off: the release's database must already exist |
| `database.fromSecret.cluster` | `cnpg` | The CloudNativePG Cluster the `Database` is created on, and whose Pooler the default host names |
| `database.fromSecret.host` | `""` | Empty: the Cluster's Pooler, `<cluster>-pooler-rw.<namespace>.svc.cluster.local`; see above |
| `database.fromSecret.user` / `.port` / `.passwordKey` | `h3` / `5432` / `password` | |
| `database.url` | `""` | Wins over everything; required for plain `helm template` |
| `database.existingSecret` | `""` | A DSN Secret you manage (key `existingSecretKey`). Used as given whether or not `create` is on: the chart then writes no DSN Secret and creates no database. Only `database.url` wins over it |

- `lookup` needs a live cluster. Plain `helm template`, and helm-diff without
  `--dry-run=server`, see nothing and the render fails: pass `database.url` or
  `database.existingSecret` there.

> [!WARNING]
> **Two releases must not share a database.** Workers claim any queued task of their
> capability, so two releases on one database run, and fail, each other's tasks. The default
> keeps them apart; naming a database in `database.fromSecret.database` or `database.url` puts
> that on you.

## Generic engine values (swiss)

**Upgrade swiss first.** swissd runs helm with its own ServiceAccount, and the swiss chart
grants only what the charts it deploys render. This chart renders kinds the LLM engine charts
do not, which swiss charts up to 0.7.4 do not grant:

- a `JobSLORequirement` per pool,
- the shared asset volume's `PersistentVolumeClaim`,
- the release's CloudNativePG `Database`, in the Cluster's namespace (when the chart creates
  one, see [Database](#database)).

Upgrade the swiss chart to 0.7.5 or later before installing or upgrading this chart through it; on an older swiss the install fails with `forbidden` on the first of them. With
swiss's default `rbac.scope: namespaced`, also list the Secret this chart reads with `lookup`,
which grants swiss that Secret and the `Database` in its namespace:

```yaml
# swiss values
rbac:
  lookupSecrets:
    - {namespace: middleware, name: cnpg-rw}   # database.fromSecret
```

That namespace must exist when swiss is installed. A release that sets `database.url` or
`database.existingSecret` looks nothing up and needs no entry.

The chart accepts the values a generic catalog deploy service such as
[swiss](https://github.com/modelsphere/swiss) writes, next to its own:

| Value | Effect |
| --- | --- |
| `serviceId` | Route name (unless `modelRoute.nginx.route` is set) |
| `model.localPath` | Weights at `<localPath>/<pools.<pool>.modelSubdir>` (`FL2VA`, `Ref2VA`) and the Turbo LoRA at `<localPath>/<pools.ref2va.turbo.lora.subdir>` (`Turbo`). An explicit `pools.<pool>.sglang.model.hostPath` / `pools.ref2va.turbo.lora.hostPath` wins |
| `model.gpus` | GPUs per pool Pod (string or int) unless the pool sets `sglang.gpuCount`; must equal `tpSize × ulyssesDegree` or the render fails |
| `model.gpuResource` | GPU resource name, default `nvidia.com/gpu` |
| `schedulerName`, `priorityClassName`, `affinity` | Pool Pods, when `sglang.*` / `pools.<pool>.sglang.*` leave them unset. A pool-level `sglang.affinity` replaces `affinity` entirely; `sglang.gpuProduct` is ANDed into each of its required node selector terms |
| `modelRoute.url` | Public base URL when `server.config.publicBaseUrl` is empty |
| `modelRoute.nginx.{service,outputConfigMap,selector,route}` | The ModelRoute; the older `modelRoute.openrestyService` / `modelRoute.outputConfigMap` are read when these are empty |
| `scaler.*`, `sloRequirement.*` | See [Autoscaling](#autoscaling) |
| `model.name`, `cart.*`, `cache.*`, `image.*`, `modelRoute.monitor.*` | Accepted and ignored (H3 has no CART tier or cache, and its images are `server.image` / `router.image` / `sglang.image`) |

Pool Pods carry `app: <release>-minimax-h3` (Pod template only; the Deployment selectors are
unchanged, they are immutable). The route name resolves `modelRoute.nginx.route` → `serviceId`
→ `modelRoute.route`. An explicit `server.config.publicBaseUrl` is used as given (a dedicated
domain is fine), with `__ROUTE__` in it replaced by the route name. When it is empty,
`modelRoute.url` (the release's public URL through the gateway, `<gateway>/<route>`, written by
swiss for video engines) is used instead, and that one must end in `/<route>`: openresty strips
the prefix and H3 adds it back to download URLs. With neither, H3 infers the base from the
request headers.

## Autoscaling

Off by default. Per enabled pool, keyed by the pool's Deployment name
(`<release>-server-<pool>`), which is the `serviceId` the decision server resolves the workload by:

- `scaler.enabled` renders an `LLMScaler` (`autoscaling.modelsphere.dev/v1alpha1`, Custom provider)
  targeting the pool Deployment and following the decision server at `scaler.serverAddress`.
  The operator owns the replica count and `pools.<pool>.replicaCount` is ignored. The chart
  still renders `spec.replicas`, as the **live** count of the existing Deployment (read with
  `lookup`), so an upgrade never resizes the pool: a dropped field would default to 1 and kill
  the extra Pods mid-task. Before the Deployment exists it starts at the scaler's `minReplicas`.
  Plain `helm template` and GitOps renders (no `lookup`) write `minReplicas`, and applying one
  resizes a running pool to it: render those with the scaler off, or set the counts yourself.
- `sloRequirement.enabled` renders a `JobSLORequirement` (`inference.modelsphere.dev/v1alpha1`)
  sizing the pool from its queue backlog.

| Value | Default | Per pool | |
| --- | --- | --- | --- |
| `scaler.serverAddress` | `http://decision-gen.llm-scaler.svc:80` | | Decision server |
| `scaler.minReplicas` / `maxReplicas` | `1` / `200` | `pools.<pool>.scaler.*` | Backstops; the SLO is the real bound |
| `scaler.scaleDown` | `CacheAware`, step 10, window 10s | | |
| `sloRequirement.minReplicas` | `1` | `pools.<pool>.sloRequirement.minReplicas` | `minimumDeployment` |
| `sloRequirement.maxReplicas` | empty | `pools.<pool>.sloRequirement.maxReplicas` | `maximumDeployment`; **empty = not scaled** |
| `sloRequirement.priority` | `10` | `pools.<pool>.sloRequirement.priority` | |
| `sloRequirement.queue.maxDepth` | empty: `5` (fl2va), `2` (ref2va) | `pools.<pool>.sloRequirement.queue.maxDepth` | Backlog per replica |
| `sloRequirement.queue.promql` | backlog of this pool | `pools.<pool>.sloRequirement.queue.promql` | `__SCOPE__` → `namespace, service, capability` of this pool |

**`sloRequirement.enabled` with `maxReplicas` empty renders the requirement without
`maximumDeployment`, which the decision server treats as unmanaged: the pool is not scaled.**
Set `maxReplicas` (shared or per pool) to turn scaling on.

The default query is scoped to this release's pool, so two releases in one Prometheus do not
read each other's queue:

```promql
sum(max by(status)(h3_queue_tasks{namespace="<ns>", service="<release>-server-<pool>", capability="<pool>", status=~"queued|running"})) or vector(0)
```

The default query reads the series the chart's ServiceMonitor scrapes off the pool's own Pods,
and a pool's Pods export only their own capability's backlog. So the render fails when:

- `sloRequirement.enabled` and `serviceMonitor.enabled: false`: the backlog would always read 0;
- a scaled pool (maximum set) has `minReplicas: 0`: at 0 replicas no Pod is left to report the
  backlog that should scale it back up.

A `promql` of your own lifts both checks.

Adopting hand-made objects of the same names: helm refuses to take over objects it did not
create. Delete (or label/annotate for helm adoption) existing `LLMScaler` / `JobSLORequirement`
objects named `<release>-server-<pool>` before turning these on.

## Scheduling

| Value | Default | Notes |
| --- | --- | --- |
| `sglang.schedulerName` | `""` | Set it to the scheduler your other GPU workloads use (e.g. `volcano`): two schedulers placing Pods on the same GPUs can double-book them. H3 needs no gang scheduling; each Pod is a self-contained 4-GPU unit |
| `sglang.priorityClassName` | `""` | Without one the Pods run at priority 0 and lose GPUs to higher-priority workloads. Top-level `schedulerName` / `priorityClassName` / `affinity` apply when these are unset |
| `router.priorityClassName` | `""` | The Router is the entry point; healthy backends are useless if it is preempted |
| `sglang.tolerations` | `nvidia.com/gpu` (any value) `NoSchedule` | For GPU nodes tainted for compute. The Router carries no toleration and stays on CPU nodes |
| `sglang.gpuProduct` | `[]` | Restrict to GPU models (`nvidia.com/gpu.product` values); `sglang.affinity`, when set, wins |
| `sglang.resources.*.ephemeral-storage` | `16Gi` | Local disk quota; without it the scheduler does not account for it and a full disk triggers DiskPressure eviction |
| `server.resources.requests.ephemeral-storage` | `1Gi` | Not capacity. kubelet ranks disk-pressure eviction by **pod** usage against the **pod** request (the sum of its containers), and pods over it go first. It matters for a server-only pod (`sglang.enabled=false`), whose pod request would otherwise be zero; in a pool pod the sglang container's `16Gi` already covers that |
| `router.resources.requests.ephemeral-storage` | `1Gi` | The router pod holds one container, so without this its pod request is zero. Same ranking rule as above |

Mixing GPU models in one pool makes latency unpredictable: the same 768P/4 s generation takes
about 2.5× longer on an A100 than on an H800. Split pools by model (one `gpuProduct` each) or
accept the long tail.

## Values worth knowing

`values.yaml` documents every block. The ones that bite:

| Value | Default | Notes |
| --- | --- | --- |
| `database.url` | `""` | Empty: read from `database.fromSecret` (default: the modelsphere CNPG cluster, see Database) |
| `pools.<pool>.replicaCount` | `1` | Ignored while `scaler.enabled` |
| `sharedStorage.storageClass` | `""` | Must be RWX; empty uses the cluster default class |
| `server.apiService.type` | `ClusterIP` | `NodePort` for direct access without the Router |
| `sglang.shmSize` | `64Gi` | `/dev/shm` as `emptyDir{medium: Memory}`; **counts against the container memory limit** |
| `sglang.resources.limits.memory` | `512Gi` | Loading peaks at roughly 350–380 GiB of host memory (steady state ~19 GiB); 256Gi gets OOM-killed. Lower `shmSize` with it on smaller nodes |
| `server.config.allowPrivateUrls` | `false` | Allow private-network image and callback URLs |
| `server.config.backendReadyTimeoutSeconds` | `2` | Timeout of the SGLang `/health` check before a worker claims a task; tasks wait in the queue while SGLang is not ready |
| `server.config.queueTimeoutSeconds` | `86400` | Upper bound on a task's **total** lifetime (queued, running, resubmitted, downloading). A shorter bound frees a stuck replica sooner but fails tasks that are merely slow |
| `server.config.maxAttempts` | `5` | Submissions to SGLang per task, the first included; then the task fails with `TooManyAttempts`. Failed status queries do not count |

## Checking a render

```bash
helm lint ./charts/minimax-h3 --set database.url=postgresql://u:p@db:5432/minimaxh3
helm template h3 ./charts/minimax-h3 -n minimax-h3 --set database.url=postgresql://u:p@db:5432/minimaxh3 \
  | kubectl apply --dry-run=server -f -
helm unittest ./charts/minimax-h3
python3 ./charts/minimax-h3/test-ref2va-config-check.py
```
