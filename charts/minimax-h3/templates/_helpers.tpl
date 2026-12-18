{{- define "minimax-h3.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "minimax-h3.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "minimax-h3.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "minimax-h3.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{/*
  派生名统一走这里:先给后缀留位再截断基础名,保证结果 <= 63 且后缀不会被切掉。
  直接 `printf "%s-suffix" base | trunc 63` 是错的 ——
    * 后缀被切掉时,不同后缀会得到同一个名字(两个能力池撞名);
    * 或者拼完超过 63,k8s 直接拒(实测长 release 名下 <name>-server-api 到了 70 字符)。
  用法: include "minimax-h3.suffixed" (dict "root" . "suffix" "-server-api")
*/}}
{{/*
  数据库连接串。优先级:显式 database.url > 从 PG 的 Secret 自动拼。

  自动拼:PG chart 每次首装随机生成密码,人再手工抄一遍容易抄错、也会把密码带进
  values 和命令历史。这里直接 lookup PG 那个 Secret(跨 ns 读,需要装的人有该权限),
  取 <consumer>Password 拼出 DSN。lookup 在 `helm template`(不连集群)时返回空,
  那时会走下面的 fail —— 纯渲染请显式给 database.url。
*/}}
{{- define "minimax-h3.databaseUrl" -}}
{{- if .Values.database.url -}}
{{- .Values.database.url -}}
{{- else -}}
{{- $f := .Values.database.fromSecret -}}
{{- if and $f.name $f.namespace -}}
{{- $sec := lookup "v1" "Secret" $f.namespace $f.name -}}
{{- if and $sec $sec.data (hasKey $sec.data $f.passwordKey) -}}
{{- $host := include "minimax-h3.databaseHost" . -}}
{{- /* Escaped: a generated password may hold @ : / # %, which would otherwise split the URL. */ -}}
{{- $user := urlquery $f.user | replace "+" "%20" -}}
{{- $pass := urlquery (index $sec.data $f.passwordKey | b64dec) | replace "+" "%20" -}}
{{- printf "postgresql://%s:%s@%s:%v/%s" $user $pass $host $f.port (include "minimax-h3.databaseName" .) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
  The database the DSN built from fromSecret names:
  - fromSecret.database when set;
  - else the database this release already runs on, read from its own DSN Secret
    when that Secret points at the same host. An upgrade from 0.2, whose default
    was the shared minimaxh3, keeps its database and its tasks instead of moving
    to a new, empty one;
  - else this release's own (minimax-h3.ownDatabaseName).
*/}}
{{- define "minimax-h3.databaseName" -}}
{{- $f := .Values.database.fromSecret -}}
{{- if $f.database -}}
{{- $f.database -}}
{{- else -}}
{{- include "minimax-h3.priorDatabaseName" . | default (include "minimax-h3.ownDatabaseName" .) -}}
{{- end -}}
{{- end -}}

{{/*
  This release's own database: h3_<namespace>_<release>_<hash>, lowercase
  [a-z0-9_], at most 63 bytes (PostgreSQL's identifier limit). The hash is of
  "<namespace>/<release>": with - folded to _, h3_video_a_h3 would otherwise be
  both video-a/h3 and video/a-h3.
*/}}
{{- define "minimax-h3.ownDatabaseName" -}}
{{- $hash := printf "%s/%s" .Release.Namespace .Release.Name | sha256sum | trunc 8 -}}
{{- $n := regexReplaceAll "[^a-z0-9_]" (printf "h3_%s_%s" .Release.Namespace .Release.Name | lower) "_" -}}
{{- printf "%s_%s" (trunc 54 $n | trimSuffix "_") $hash -}}
{{- end -}}

{{/*
  The host the DSN points at: fromSecret.host, else the cluster's PgBouncer Pooler
  (<cluster>-pooler-rw.<namespace>), which the modelsphere installer applies with the
  CloudNativePG cluster. Derived rather than written out in values.yaml so that overriding
  fromSecret.namespace or fromSecret.cluster moves the host with them -- a host left pointing at
  another namespace's Pooler would read the password and create the Database in one cluster while
  connecting to a different one.

  The Pooler is only named when it is actually there. A cluster installed before the installer
  applied one would otherwise be sent, by a plain `helm upgrade` that changed no values, to a
  name that does not resolve. Both fallbacks are addresses that work: the primary's Service,
  which fromSecret.name is named after. The same applies when `lookup` returns nothing because
  there is no cluster to ask -- a plain `helm template`, or a `helm diff` without
  --dry-run=server -- so a render off-cluster shows the direct host; pass database.url there,
  as the rest of this chart's lookups already require.
*/}}
{{- define "minimax-h3.databaseHost" -}}
{{- $f := .Values.database.fromSecret -}}
{{- if $f.host -}}
{{- $f.host -}}
{{- else if and $f.cluster (lookup "v1" "Service" $f.namespace (printf "%s-pooler-rw" $f.cluster)) -}}
{{- printf "%s-pooler-rw.%s.svc.cluster.local" $f.cluster $f.namespace -}}
{{- else -}}
{{- printf "%s.%s.svc.cluster.local" $f.name $f.namespace -}}
{{- end -}}
{{- end -}}

{{/*
  The default <name>.<namespace> host, in any spelling in-cluster DNS resolves
  to that same Service: with .svc, with .svc.cluster.local, or with neither.
*/}}
{{- define "minimax-h3.defaultHostPattern" -}}
{{- $f := .Values.database.fromSecret -}}
{{- printf "^%s\\.%s(\\.svc(\\.cluster\\.local)?)?$" (regexQuoteMeta $f.name) (regexQuoteMeta $f.namespace) -}}
{{- end -}}

{{/*
  This cluster's own Services: CloudNativePG's <cluster>-{rw,ro,r} and a Pooler
  <cluster>-pooler-*. The suffixes are listed rather than matching <cluster>-*
  so that a different cluster whose name starts with this one (cnpg-archive
  next to cnpg) is not taken for it. A Pooler under some other name is simply
  not recognised: the release then gets its own database, as it did before.

  The DNS suffix is optional for the same reason as above. A host written
  cnpg-pooler-rw.middleware is the very Service cnpg-pooler-rw.middleware
  .svc.cluster.local names, and treating the short spelling as a different
  PostgreSQL is what this whole helper exists to prevent: the release would
  silently come up on a new, empty database.
*/}}
{{- define "minimax-h3.clusterHostPattern" -}}
{{- $f := .Values.database.fromSecret -}}
{{- printf "^%s-(rw|ro|r|pooler-[a-z0-9-]+)\\.%s(\\.svc(\\.cluster\\.local)?)?$" (regexQuoteMeta $f.cluster) (regexQuoteMeta $f.namespace) -}}
{{- end -}}

{{/*
  The database named in this release's own DSN Secret (database.create), when
  that DSN and the DSN now being rendered are on the same PostgreSQL; empty
  otherwise, and always empty in a plain render (lookup needs a live cluster).

  Carried over when the old host and the new one are the same, or when BOTH are
  this cluster's (see clusterHostPattern). Both sides matter: switching between
  cnpg-rw and the Pooler must keep the release on its database, while moving it
  to a different PostgreSQL must not take the old database name along -- that
  name means nothing there, and the release would silently use a foreign
  database or fail. Moving away gives the release its own database, as before.
*/}}
{{- define "minimax-h3.priorDatabaseName" -}}
{{- $f := .Values.database.fromSecret -}}
{{- if and (include "minimax-h3.ownsDbSecret" .) $f.name $f.namespace -}}
{{- $sec := lookup "v1" "Secret" .Release.Namespace (include "minimax-h3.dbSecretName" .) -}}
{{- if and $sec $sec.data (hasKey $sec.data "url") -}}
{{- $u := urlParse (index $sec.data "url" | b64dec) -}}
{{- /* One spelling: DNS is case-insensitive and a trailing dot is the same name. */ -}}
{{- $prior := regexReplaceAll ":[0-9]+$" $u.host "" | lower | trimSuffix "." -}}
{{- $target := include "minimax-h3.databaseHost" . | lower | trimSuffix "." -}}
{{- $re := include "minimax-h3.clusterHostPattern" . -}}
{{- $defRe := include "minimax-h3.defaultHostPattern" . -}}
{{- $priorHere := or (regexMatch $defRe $prior) (and $f.cluster (regexMatch $re $prior)) -}}
{{- $targetHere := or (regexMatch $defRe $target) (and $f.cluster (regexMatch $re $target)) -}}
{{- if or (eq $prior $target) (and $priorHere $targetHere) -}}
{{- trimPrefix "/" $u.path -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
  Whether to render the CloudNativePG Database: the DSN is built from fromSecret
  (no url, no existingSecret, database.create), for this release's own
  database, with createDatabase on. A database the release already runs on that
  is not its own (an upgrade from 0.2) is left as it is.
*/}}
{{- define "minimax-h3.createDatabase" -}}
{{- $f := .Values.database.fromSecret -}}
{{- if and (include "minimax-h3.ownsDbSecret" .) (not .Values.database.url) $f.name $f.namespace (not $f.database) $f.createDatabase -}}
{{- if eq (include "minimax-h3.databaseName" .) (include "minimax-h3.ownDatabaseName" .) -}}true{{- end -}}
{{- end -}}
{{- end -}}

{{- define "minimax-h3.suffixed" -}}
{{- $suffix := .suffix -}}
{{- $budget := int (sub 63 (len $suffix)) -}}
{{- printf "%s%s" (include "minimax-h3.fullname" .root | trunc $budget | trimSuffix "-") $suffix -}}
{{- end -}}

{{- define "minimax-h3.server.fullname" -}}
{{/* 留 4 给 "-api"(<name>-server-api 是最长的直接派生名) */}}
{{- include "minimax-h3.suffixed" (dict "root" . "suffix" "-server") | trunc 59 | trimSuffix "-" -}}
{{- end -}}
{{/* 某个能力池的工作负载名:<release>-server-<pool> */}}
{{- define "minimax-h3.pool.fullname" -}}
{{/*
  截断必须**先给后缀留位**,不能拼完再一刀切到 63:
    * 池名后缀(-fl2va / -ref2va)被切掉的话,两个池会得到同一个名字 —— 资源重名;
    * 后面还要接 "-svc" 做 Service 名,拼完再截会超过 k8s 的 63 字符上限。
  所以预算 = 63 - len(池后缀) - 4(留给 "-svc"),先按预算截基础名,再拼后缀。
*/}}
{{- $suffix := printf "-%s" .pool -}}
{{- $budget := int (sub 63 (add (len $suffix) 4)) -}}
{{- $base := include "minimax-h3.server.fullname" .root | trunc $budget | trimSuffix "-" -}}
{{- printf "%s%s" $base $suffix -}}
{{- end -}}
{{/* 启用的池名(有序) */}}
{{- define "minimax-h3.enabledPools" -}}
{{- $names := list -}}
{{- range $name, $pool := .Values.pools -}}
{{- if $pool.enabled -}}{{- $names = append $names $name -}}{{- end -}}
{{- end -}}
{{- join " " (sortAlpha $names) -}}
{{- end -}}
{{- define "minimax-h3.sglang.fullname" -}}{{ include "minimax-h3.suffixed" (dict "root" . "suffix" "-sglang") }}{{- end -}}
{{- define "minimax-h3.router.fullname" -}}{{ include "minimax-h3.suffixed" (dict "root" . "suffix" "-router") }}{{- end -}}
{{/*
  Whether the chart writes the DSN Secret itself: database.create, unless
  existingSecret names one and no url overrides it. Order: url, then
  existingSecret, then the DSN built from fromSecret.
*/}}
{{- define "minimax-h3.ownsDbSecret" -}}
{{- if and .Values.database.create (or .Values.database.url (not .Values.database.existingSecret)) -}}true{{- end -}}
{{- end -}}
{{- define "minimax-h3.dbSecretName" -}}
{{- if include "minimax-h3.ownsDbSecret" . -}}{{ include "minimax-h3.suffixed" (dict "root" . "suffix" "-db") }}{{- else -}}{{ required "database.existingSecret is required when database.create is false" .Values.database.existingSecret }}{{- end -}}
{{- end -}}
{{- define "minimax-h3.dbSecretKey" -}}
{{- if include "minimax-h3.ownsDbSecret" . -}}url{{- else -}}{{ .Values.database.existingSecretKey }}{{- end -}}
{{- end -}}

{{/* 共享资产盘的 PVC 名 */}}
{{- define "minimax-h3.sharedClaim" -}}
{{- if .Values.sharedStorage.create -}}{{ include "minimax-h3.suffixed" (dict "root" . "suffix" "-assets") }}{{- else -}}{{ required "sharedStorage.existingClaim is required when sharedStorage.create is false" .Values.sharedStorage.existingClaim }}{{- end -}}
{{- end -}}

{{/* Router 的后端地址:池的 ClusterIP Service。
     用 Service 而不是逐个 Pod 的 DNS —— k8s 只把流量发给 Ready 的 Pod,
     扩缩容也不用改 Router 的 env(改 replicaCount 不必重建 Router)。 */}}
{{- define "minimax-h3.poolUrls" -}}
{{- $root := .root -}}
{{- $pool := index $root.Values.pools .pool -}}
{{- if and $pool $pool.enabled -}}
{{- printf "http://%s-svc.%s.svc.cluster.local:%d"
      (include "minimax-h3.pool.fullname" (dict "root" $root "pool" .pool))
      $root.Release.Namespace ($root.Values.server.service.port | int) -}}
{{- end -}}
{{- end -}}

{{/* 校验 */}}
{{- define "minimax-h3.validate" -}}
{{/*
  router.enabled=false 且启用了多个能力池 —— 直接拒绝。
  此时对外只剩跨池共享的 <name>-server-api Service,它按 component=server 选中**所有**池的 Pod,
  k8s 会随机分发;而建任务接口只接受与本 Pod capability 相符的请求(server.py 里
  required_capability != capability 时返回 501),于是创建请求会间歇性 501。
  查询/删除/下载/Dashboard 走哪个 Pod 都一样(状态在库、文件在共享盘),只有"建任务"必须按能力分流。
*/}}
{{/* enabledPools 输出的是**空格**分隔;按逗号 split 会恒得到 1 个元素,拦截形同虚设 */}}
{{- $enabled := splitList " " (include "minimax-h3.enabledPools" .) -}}
{{- if and (not .Values.router.enabled) (gt (len $enabled) 1) -}}
{{- fail (printf "router.enabled=false 时只能启用一个能力池(当前启用 %d 个:%s)。跨池共享的 -api Service 会把建任务请求随机发给能力不符的 Pod,间歇性返回 501。要么开启 router 按能力分流,要么只留一个池。" (len $enabled) (include "minimax-h3.enabledPools" .)) -}}
{{- end -}}

{{- if .Values.server.enabled -}}
{{- if not (include "minimax-h3.enabledPools" .) -}}
{{- fail "pools 里至少要启用一个能力池(fl2va / ref2va)" -}}
{{- end -}}
{{- range $name, $pool := .Values.pools -}}
{{- if $pool.enabled -}}
{{- if not (has $name (list "fl2va" "ref2va")) -}}
{{- fail (printf "未知的能力池 %s:H3_SERVICE_CAPABILITY 只接受 fl2va / ref2va" $name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{/*
  逐池校验:工作负载用的是顶层 sglang 与 pools.<name>.sglang **合并后**的配置,
  只查 .Values.sglang 的话,池级覆盖(比如 pools.fl2va.sglang.preStop.lingerSeconds=1)
  能绕过全部校验。
*/}}
{{- $lease := int .Values.server.config.leaseSeconds -}}
{{- range $name, $pool := .Values.pools -}}
{{- if $pool.enabled -}}
{{- $sg := fromYaml (include "minimax-h3.poolSglang" (dict "root" $ "pool" $name)) -}}
{{- if eq $name "ref2va" -}}
{{- include "minimax-h3.ref2vaTurbo.validate" (dict "root" $ "pool" $pool "sglang" $sg) -}}
{{- end -}}
{{- if $sg.enabled -}}
{{- $gpus := $sg.gpuCount -}}
{{- if not (regexMatch "^[0-9]+$" (toString $gpus)) -}}
{{- fail (printf "pool %s: GPU count %q (model.gpus / sglang.gpuCount) must be a positive integer" $name (toString $gpus)) -}}
{{- end -}}
{{- $par := mul (int $sg.args.tpSize) (int $sg.args.ulyssesDegree) -}}
{{- if ne (int $gpus) (int $par) -}}
{{- fail (printf "pool %s: %d GPUs per Pod (model.gpus / sglang.gpuCount) must equal tpSize (%d) x ulyssesDegree (%d) = %d; set pools.%s.sglang.args or the GPU count so they agree" $name (int $gpus) (int $sg.args.tpSize) (int $sg.args.ulyssesDegree) (int $par) $name) -}}
{{- end -}}
{{- end -}}
{{- if and $sg.enabled $sg.preStop.enabled -}}
{{- $linger := int $sg.preStop.lingerSeconds -}}
{{- $deadline := int $sg.preStop.drainDeadlineSeconds -}}
{{- if le $linger $lease -}}
{{- fail (printf "池 %s:sglang.preStop.lingerSeconds (%d) 必须大于 server.config.leaseSeconds (%d) —— Server 排空超时放手后,在途任务要等租约到期由别的副本接管、并趁本 Pod IP 还在时取结果;linger 不够长就取不到,任务变僵尸" $name $linger $lease) -}}
{{- end -}}
{{/* grace 要盖住 preStop 的最坏路径:等排空到上限都没空,再 linger 一段,才发 SIGTERM */}}
{{- $grace := int $sg.terminationGracePeriodSeconds -}}
{{- $needed := add $deadline $linger -}}
{{- if le $grace $needed -}}
{{- fail (printf "池 %s:terminationGracePeriodSeconds (%d) 必须大于 preStop 最坏耗时 = drainDeadlineSeconds (%d) + lingerSeconds (%d) = %d;否则排空到一半就被 SIGKILL" $name $grace $deadline $linger $needed) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{/* 拼不出连接串就别往下走 —— 否则会渲染出 url: "" 的 Secret,H3 起来才报错 */}}
{{- if and .Values.database.create (not .Values.database.existingSecret) (not (include "minimax-h3.databaseUrl" .)) -}}
{{- if not .Values.database.fromSecret.name -}}
{{- fail "database: set database.url (postgresql://user:pass@host:5432/db), database.existingSecret, or database.fromSecret.namespace/name to read the password from the PostgreSQL chart's Secret" -}}
{{- end -}}
{{- fail (printf "database: no database.url, and no %q key could be read from Secret %s/%s (the default is the modelsphere installer's CloudNativePG cluster). lookup sees nothing under plain `helm template` or helm-diff without --dry-run=server: pass database.url or database.existingSecret there. On a live install, check that PostgreSQL is installed and that the installing identity can read that Secret" .Values.database.fromSecret.passwordKey .Values.database.fromSecret.namespace .Values.database.fromSecret.name) -}}
{{- end -}}
{{- if .Values.modelRoute.enabled -}}
{{- $route := include "minimax-h3.route" . -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" $route) -}}
{{- fail (printf "modelRoute: route name %q (modelRoute.nginx.route > serviceId > modelRoute.route) must be lowercase alphanumerics, '-' or '.', starting and ending alphanumeric: it is the ModelRoute's name and the external path prefix" $route) -}}
{{- end -}}
{{- /* Only the derived value is checked. An explicit server.config.publicBaseUrl is
       the operator's own statement -- a dedicated domain (https://h3.example.com)
       in front of the gateway is legitimate -- so it is taken as given. */}}
{{- if not .Values.server.config.publicBaseUrl -}}
{{- $base := include "minimax-h3.publicBaseUrl" . -}}
{{- if and $base (not (hasSuffix (printf "/%s" $route) $base)) -}}
{{- fail (printf "modelRoute.url %q must end in /%s, the route name: openresty strips that prefix and H3 adds it back to download URLs from this base. Fix modelRoute.url, or set server.config.publicBaseUrl explicitly" $base $route) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and (not .Values.sglang.enabled) (not .Values.server.externalSglangUrl) -}}
{{- fail "sglang.enabled=false 时必须设置 server.externalSglangUrl" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
  Effective SGLang config of a pool = shared sglang defaults + the pool's own
  sglang overrides, plus the values resolved from the top-level model.* and
  scheduling keys. Validation and the Deployment both read this, so the two can
  never disagree.

    model.hostPath     pool's own explicit hostPath > <model.localPath>/<modelSubdir>
                       > /data/models/MiniMax-H3/<modelSubdir> (the pre-0.3 default).
                       The shared sglang.model.hostPath is not read: the pool
                       defaults always overrode it.
    gpuCount           pool's own gpuCount > model.gpus > sglang.gpuCount
    gpuResource        sglang (pool or shared) > model.gpuResource > nvidia.com/gpu
    schedulerName,     sglang (pool or shared) > top-level value
    priorityClassName
    affinity           sglang (pool or shared) affinity, as is; else the top-level
                       affinity with sglang.gpuProduct ANDed into every required
                       nodeSelectorTerm (or a term of its own when there is none).
*/}}
{{- define "minimax-h3.poolSglang" -}}
{{- $root := .root -}}
{{- $pool := index $root.Values.pools .pool -}}
{{- $own := deepCopy (default (dict) $pool.sglang) -}}
{{- $merged := mergeOverwrite (deepCopy $root.Values.sglang) (deepCopy $own) -}}
{{- $model := default (dict) $root.Values.model -}}
{{- if not $merged.model -}}{{- $_ := set $merged "model" (dict) -}}{{- end -}}
{{- /* No path to derive when the weights come from a PVC or the pool runs no
       in-Pod SGLang (sglang.enabled false: an external backend). */}}
{{- if and $merged.enabled (not $merged.model.existingClaim) (not (default (dict) $own.model).hostPath) -}}
{{- $subdir := $pool.modelSubdir | default (get (dict "fl2va" "FL2VA" "ref2va" "Ref2VA") .pool) -}}
{{- if $subdir -}}
{{- $base := trimSuffix "/" ($model.localPath | default "/data/models/MiniMax-H3") -}}
{{- $_ := set $merged.model "hostPath" (printf "%s/%s" $base (trimPrefix "/" $subdir)) -}}
{{- else if not $root.Values.sglang.model.hostPath -}}
{{- fail (printf "pools.%s: set modelSubdir, sglang.model.hostPath or sglang.model.existingClaim" .pool) -}}
{{- end -}}
{{- /* A pool without a subdir keeps the shared sglang.model.hostPath from the merge. */}}
{{- end -}}
{{- if and (not (hasKey $own "gpuCount")) (ne (toString (default "" $model.gpus)) "") -}}
{{- $_ := set $merged "gpuCount" $model.gpus -}}
{{- end -}}
{{- $_ := set $merged "gpuResource" ($merged.gpuResource | default $model.gpuResource | default "nvidia.com/gpu") -}}
{{- $_ := set $merged "schedulerName" ($merged.schedulerName | default $root.Values.schedulerName) -}}
{{- $_ := set $merged "priorityClassName" ($merged.priorityClassName | default $root.Values.priorityClassName) -}}
{{- if not $merged.affinity -}}
{{- $aff := deepCopy (default (dict) $root.Values.affinity) -}}
{{- if $merged.gpuProduct -}}
{{- $expr := dict "key" "nvidia.com/gpu.product" "operator" "In" "values" $merged.gpuProduct -}}
{{- $na := default (dict) $aff.nodeAffinity -}}
{{- $req := default (dict) (get $na "requiredDuringSchedulingIgnoredDuringExecution") -}}
{{- $terms := list -}}
{{- range (default (list) $req.nodeSelectorTerms) -}}
{{- $t := deepCopy . -}}
{{- $_ := set $t "matchExpressions" (append (default (list) $t.matchExpressions) $expr) -}}
{{- $terms = append $terms $t -}}
{{- end -}}
{{- if not $terms -}}{{- $terms = list (dict "matchExpressions" (list $expr)) -}}{{- end -}}
{{- $_ := set $req "nodeSelectorTerms" $terms -}}
{{- $_ := set $na "requiredDuringSchedulingIgnoredDuringExecution" $req -}}
{{- $_ := set $aff "nodeAffinity" $na -}}
{{- end -}}
{{- $_ := set $merged "affinity" $aff -}}
{{- end -}}
{{- toYaml $merged -}}
{{- end -}}

{{/* Host path of the Ref2VA Turbo LoRA: explicit hostPath > <model.localPath>/<subdir> > the pre-0.3 default. */}}
{{- define "minimax-h3.turboLoraPath" -}}
{{- $lora := default (dict) (default (dict) .pool.turbo).lora -}}
{{- $model := default (dict) .root.Values.model -}}
{{- if $lora.hostPath -}}
{{- $lora.hostPath -}}
{{- else if $model.localPath -}}
{{- printf "%s/%s" (trimSuffix "/" $model.localPath) (trimPrefix "/" ($lora.subdir | default "Turbo")) -}}
{{- else -}}
/data/models/Minimax-h3-Turbo
{{- end -}}
{{- end -}}

{{/* Label generic deploy tooling (swiss) selects engine Pods by: app=<release>-<chart>. */}}
{{- define "minimax-h3.appLabel" -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
  Route name: modelRoute.nginx.route > serviceId > modelRoute.route (legacy).
  It is the external path prefix and the ModelRoute's name.
*/}}
{{- define "minimax-h3.route" -}}
{{- $mr := default (dict) .Values.modelRoute -}}
{{- coalesce (default (dict) $mr.nginx).route .Values.serviceId $mr.route "" -}}
{{- end -}}

{{/*
  Base of the download URLs H3 hands out: server.config.publicBaseUrl (with
  __ROUTE__ replaced by the route name) > modelRoute.url (the release's public
  URL through the gateway, as a deploy service writes it) > empty, where H3
  infers the base from the request headers.
*/}}
{{- define "minimax-h3.publicBaseUrl" -}}
{{- /* No trailing slash: H3 appends /v2/... to it, and a doubled slash misses the route. */ -}}
{{- $explicit := .Values.server.config.publicBaseUrl | default "" -}}
{{- if $explicit -}}
{{- $explicit | replace "__ROUTE__" (include "minimax-h3.route" .) | trimSuffix "/" -}}
{{- else -}}
{{- (default (dict) .Values.modelRoute).url | default "" | trimSuffix "/" -}}
{{- end -}}
{{- end -}}

{{/* Reject legacy overrides rather than silently detaching LoRA from sampling. */}}
{{- define "minimax-h3.ref2vaTurbo.validate" -}}
{{- $turbo := default (dict) .pool.turbo -}}
{{- if not (kindIs "bool" $turbo.enabled) -}}
{{- fail "pools.ref2va.turbo.enabled must be true or false" -}}
{{- end -}}
{{- range $key := list "ref2vaNumInferenceSteps" "ref2vaFlowShift" "ref2vaAudioFlowShift" -}}
{{- if hasKey $.root.Values.server.config $key -}}
{{- fail (printf "Legacy server.config.%s: migrate to pools.ref2va.turbo.sampling; use turbo.enabled=false for base Ref2VA" $key) -}}
{{- end -}}
{{- end -}}
{{- range .root.Values.server.extraEnv -}}
{{- if has .name (list "H3_REF2VA_NUM_INFERENCE_STEPS" "H3_REF2VA_FLOW_SHIFT" "H3_REF2VA_AUDIO_FLOW_SHIFT") -}}
{{- fail (printf "%s in server.extraEnv is managed by pools.ref2va.turbo.sampling; remove the duplicate" .name) -}}
{{- end -}}
{{- end -}}
{{- range .sglang.extraArgs -}}
{{- $flag := first (splitList "=" (toString .)) -}}
{{- if or (hasPrefix "--lora-" $flag) (has $flag (list "--warmup-mode" "--warmup-steps")) -}}
{{- fail (printf "%s in Ref2VA extraArgs is managed by the chart; migrate LoRA settings to pools.ref2va.turbo and remove warmup overrides" $flag) -}}
{{- end -}}
{{- end -}}
{{- range .sglang.extraVolumeMounts -}}
{{- if or (eq .name "ref2va-lora") (eq (trimSuffix "/" .mountPath) "/lora") -}}
{{- fail "Ref2VA /lora mount is managed by pools.ref2va.turbo; remove it from extraVolumeMounts" -}}
{{- end -}}
{{- end -}}
{{- range .sglang.extraVolumes -}}
{{- if eq .name "ref2va-lora" -}}
{{- fail "ref2va-lora volume is managed by pools.ref2va.turbo.lora.hostPath; remove it from extraVolumes" -}}
{{- end -}}
{{- end -}}
{{- if $turbo.enabled -}}
{{- if not .sglang.enabled -}}
{{- fail "pools.ref2va.turbo.enabled=true requires an in-Pod SGLang (sglang.enabled=true); external Turbo backends are not supported" -}}
{{- end -}}
{{- if not (hasPrefix "/" (include "minimax-h3.turboLoraPath" (dict "root" .root "pool" .pool))) -}}
{{- fail "pools.ref2va.turbo.lora.hostPath (or model.localPath) must be absolute" -}}
{{- end -}}
{{- $_ := required "pools.ref2va.turbo.lora.weightName is required" $turbo.lora.weightName -}}
{{- range $key := list "numInferenceSteps" "flowShift" "audioFlowShift" -}}
{{- $_ := required (printf "pools.ref2va.turbo.sampling.%s is required" $key) (index $turbo.sampling $key) -}}
{{- end -}}
{{- end -}}
{{- end -}}
