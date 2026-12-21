{{/* Keep release-derived pool and Service names stable across upgrades. */}}
{{- define "phanmovie.name" -}}
{{- $name := .Release.Name -}}
{{- if .Values.fullnameOverride -}}
{{- $name = .Values.fullnameOverride -}}
{{- else if and .Values.nameOverride (not (contains .Values.nameOverride $name)) -}}
{{- $name = printf "%s-%s" $name .Values.nameOverride -}}
{{- end -}}
{{- if and (le (len $name) 30) (regexMatch "^[a-z][a-z0-9-]*$" $name) -}}
{{- $name -}}
{{- else -}}
{{- printf "pm-%s-%s" (replace "." "-" $name | trunc 18 | trimSuffix "-") (sha256sum $name | trunc 8) -}}
{{- end -}}
{{- end -}}

{{/* Keep explicit full image references from older offline deployments. */}}
{{- define "phanmovie.containerImage" -}}
{{- $values := .root.Values -}}
{{- $image := (index $values .component).image -}}
{{- $legacy := index ($values.images | default dict) .component -}}
{{- $tag := $image.tag | default .root.Chart.AppVersion -}}
image: {{ $legacy | default (printf "%s:%s" $image.repository $tag) | quote }}
imagePullPolicy: {{ $values.imagePullPolicy | default $image.pullPolicy }}
{{- end -}}

{{- define "phanmovie.poolName" -}}
{{ printf "%s-%s" (include "phanmovie.name" .root) (.pool | replace "_" "-") }}
{{- end -}}

{{- define "phanmovie.selector" -}}
app.kubernetes.io/name: phanmovie
app.kubernetes.io/instance: {{ .root.Release.Name | quote }}
app.kubernetes.io/component: {{ .component }}
{{- with .pool }}
phanmovie.io/pool: {{ . | quote }}
{{- end }}
{{- end -}}

{{/* Older values files used a replica count, with zero disabling the pool. */}}
{{- define "phanmovie.enabledPools" -}}
{{- $enabled := dict -}}
{{- range $name, $pool := .Values.pools -}}
{{- if kindIs "map" $pool -}}
{{/* --reuse-values may supply scalar defaults from the previous chart. */}}
{{- $pool = mergeOverwrite (dict "enabled" true "replicaCount" 1) $pool -}}
{{- else -}}
{{- $pool = dict "enabled" (gt (int $pool) 0) "replicaCount" $pool -}}
{{- end -}}
{{- if $pool.enabled -}}
{{- $_ := set $enabled $name $pool -}}
{{- end -}}
{{- end -}}
{{- if not $enabled -}}{{ fail "at least one workflow in pools must be enabled" }}{{- end -}}
{{- $enabled | toJson -}}
{{- end -}}

{{- define "phanmovie.routes" -}}
{{- if not .Values.server.enabled -}}
{{- required "server.enabled=false requires router.poolUrls" .Values.router.poolUrls | toJson -}}
{{- else -}}
{{- $routes := dict -}}
{{- range $pool, $_ := include "phanmovie.enabledPools" . | fromJson -}}
{{- $name := include "phanmovie.poolName" (dict "root" $ "pool" $pool) -}}
{{- $_ := set $routes $pool (list (printf "http://%s:%d" $name (int $.Values.server.service.port))) -}}
{{- end -}}
{{- $routes | toJson -}}
{{- end -}}
{{- end -}}

{{- define "phanmovie.workflowDefaults" -}}
- name: PHANMOVIE_REFERENCE_WORKFLOW
  value: {{ .Values.runtime.referenceWorkflow | quote }}
{{- end -}}

{{- define "phanmovie.runtimeEnv" -}}
{{- $v := .root.Values -}}
{{- $secret := include "phanmovie.dbSecretName" .root -}}
{{ include "phanmovie.workflowDefaults" .root }}
{{- if ne (dig "accessLog" "mode" "legacy" $v.AsMap) "legacy" }}
- name: PHANMOVIE_ACCESS_LOG_POD_NAME
  valueFrom: {fieldRef: {fieldPath: metadata.name}}
- name: PHANMOVIE_ACCESS_LOG_POD_UID
  valueFrom: {fieldRef: {fieldPath: metadata.uid}}
{{- end }}
- name: PHANMOVIE_DATABASE_URL
  valueFrom:
    secretKeyRef: {name: {{ $secret | quote }}, key: {{ include "phanmovie.dbSecretKey" .root | quote }}}
- name: PHANMOVIE_INTERNAL_TOKEN
  valueFrom:
    secretKeyRef: {name: {{ include "phanmovie.tokenSecretName" .root | quote }}, key: PHANMOVIE_INTERNAL_TOKEN}
- name: PHANMOVIE_POOL
  value: {{ .pool | quote }}
- name: PHANMOVIE_RECIPE_REVISION
  # Older containers read this at startup during the rolling upgrade.
  value: {{ $v.runtime.recipeRevision | default "phanmovie-0.0.1" | quote }}
- name: PHANMOVIE_OUTPUT_DIR
  value: {{ $v.sharedStorage.mountPath | quote }}
- name: PHANMOVIE_MODEL_ROOT
  value: {{ printf "%s/%s" .models.mountPath .models.root | clean | quote }}
- name: PHANMOVIE_MSR_LORA
  value: {{ printf "%s/%s" .models.mountPath .models.msrLora | clean | quote }}
- name: PHANMOVIE_EXECUTION_MODE
  value: dual_gpu_shared_dev
- name: PHANMOVIE_GPU_IDS
  value: "0,1"
- name: PHANMOVIE_DRAIN_SECONDS
  value: {{ .drainSeconds | quote }}
{{- $hasRetentionOverride := false }}
{{- range $v.runtime.extraEnv }}
{{- if eq .name "PHANMOVIE_RETENTION_HOURS" }}{{- $hasRetentionOverride = true }}{{- end }}
{{- end }}
{{- if not $hasRetentionOverride }}
- name: PHANMOVIE_RETENTION_HOURS
  value: {{ $v.runtime.retentionHours | default 24 | quote }}
{{- end }}
{{- /* Remove superseded shared settings from both containers. Only Server gets the replacement. */}}
{{- $serverEnhancer := $v.server.enhancerEnv | default dict }}
{{- range $v.runtime.extraEnv }}
{{- if not (hasKey $serverEnhancer .name) }}
{{ toYaml (list .) }}
{{- end }}
{{- end }}
{{- end -}}

{{- define "phanmovie.mounts" -}}
- {name: output, mountPath: {{ .root.Values.sharedStorage.mountPath | quote }}}
- {name: models, mountPath: {{ .models.mountPath | quote }}, readOnly: true}
{{- end -}}

{{/* Keep extra metadata out of selectors. Deployment selectors are immutable. */}}
{{- define "phanmovie.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | quote }}
app.kubernetes.io/name: phanmovie
app.kubernetes.io/instance: {{ .Release.Name | quote }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
{{- end -}}

{{- define "phanmovie.workloadLabels" -}}
{{- include "phanmovie.labels" .root }}
app.kubernetes.io/component: {{ .component }}
{{- with .pool }}
phanmovie.io/pool: {{ . | quote }}
{{- end }}
{{- end -}}

{{- define "phanmovie.route" -}}
{{- coalesce .Values.modelRoute.nginx.route .Values.serviceId .Values.modelRoute.route .Release.Name -}}
{{- end -}}

{{- define "phanmovie.publicBaseUrl" -}}
{{- $route := include "phanmovie.route" . -}}
{{- $base := .Values.server.config.publicBaseUrl -}}
{{- if $base -}}
{{- replace "__ROUTE__" $route $base | trimSuffix "/" -}}
{{- else -}}
{{- $url := trimSuffix "/" .Values.modelRoute.url -}}
{{- if and .Values.modelRoute.enabled $url (not (hasSuffix (printf "/%s" $route) $url)) -}}
{{- fail (printf "modelRoute.url must end in /%s" $route) -}}
{{- end -}}
{{- $url -}}
{{- end -}}
{{- end -}}

{{- define "phanmovie.entryService" -}}
{{- if .Values.router.enabled -}}
{{- printf "%s-router" (include "phanmovie.name" .) -}}
{{- else -}}
{{- $pools := include "phanmovie.enabledPools" . | fromJson -}}
{{- if ne (len $pools) 1 }}{{ fail "router.enabled=false requires one enabled pool" }}{{ end -}}
{{- include "phanmovie.poolName" (dict "root" . "pool" (first (keys $pools))) -}}
{{- end -}}
{{- end -}}

{{- define "phanmovie.entryPort" -}}
{{- ternary .Values.router.service.port .Values.server.service.port .Values.router.enabled -}}
{{- end -}}

{{- define "phanmovie.sharedClaim" -}}
{{- .Values.sharedStorage.existingClaim | default (printf "%s-output" (include "phanmovie.name" .)) -}}
{{- end -}}

{{- define "phanmovie.validate" -}}
{{- $v := .Values -}}
{{- if not (or $v.server.enabled $v.router.enabled) }}{{ fail "enable server or router" }}{{ end -}}
{{- if not $v.router.enabled }}{{ $_ := include "phanmovie.entryService" . }}{{ end -}}
{{- if and (not $v.server.enabled) (or $v.scaler.enabled $v.sloRequirement.enabled $v.serviceMonitor.enabled) -}}
{{- fail "pool autoscaling and monitoring require server.enabled=true" -}}
{{- end -}}
{{- if and $v.server.enabled $v.router.poolUrls }}{{ fail "router.poolUrls requires server.enabled=false" }}{{ end -}}
{{- if and (not $v.server.enabled) (not $v.router.poolUrls) }}{{ fail "server.enabled=false requires router.poolUrls" }}{{ end -}}
{{- if and $v.server.enabled (not $v.sharedStorage.create) (not $v.sharedStorage.existingClaim) -}}
{{- fail "sharedStorage.create=false requires sharedStorage.existingClaim" -}}
{{- end -}}
{{- if and $v.server.enabled (eq (include "phanmovie.databaseSource" .) "fromSecret") (.Capabilities.APIVersions.Has "v1/Secret") -}}
{{- $f := $v.database.fromSecret -}}
{{- if and (dig "createDatabase" true $f) (not $f.database) (not (.Capabilities.APIVersions.Has "postgresql.cnpg.io/v1/Database")) -}}
{{- fail "install the CloudNativePG Database CRD before deploying Phanmovie" -}}
{{- end -}}
{{- if and (dig "createDatabase" true $f) $f.database (not $f.host) (not (.Capabilities.APIVersions.Has "postgresql.cnpg.io/v1/Cluster")) -}}
{{- fail "the default read-write service for an existing database requires a CloudNativePG cluster" -}}
{{- end -}}
{{- end -}}
{{- if and (not $v.server.enabled) ($v.database.standalone).enabled -}}
{{- fail "database.standalone.enabled requires server.enabled=true" -}}
{{- end -}}
{{- $reserved := dict -}}
{{- range $env := $v.runtime.extraEnv -}}
{{- if hasKey $reserved $env.name }}{{ fail (printf "duplicate runtime.extraEnv entry %s" $env.name) }}{{ end -}}
{{- $_ := set $reserved $env.name true -}}
{{- end -}}
{{- /* The schema reserves other generated names. Only runtime.extraEnv may override retention. */ -}}
{{- $_ := set $reserved "PHANMOVIE_RETENTION_HOURS" true -}}
{{- range $role := list "router" "server" "executor" -}}
{{- $names := ternary (dict) (deepCopy $reserved) (eq $role "router") -}}
{{- range $env := (index $v $role).extraEnv -}}
{{- if or (hasKey $names $env.name) (and (eq $role "server") (hasKey $v.server.enhancerEnv $env.name)) -}}
{{- fail (printf "duplicate %s.extraEnv entry %s" $role $env.name) -}}
{{- end -}}
{{- $_ := set $names $env.name true -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* The pool shares one Pod. Per-pool scheduling overrides executor, server and global values. */}}
{{- define "phanmovie.scheduling" -}}
{{- $v := .root.Values -}}
{{- $pool := .pool | default dict -}}
{{- $component := .component -}}
{{- $server := .server | default dict -}}
{{- $settings := dict -}}
{{- range $key := list "schedulerName" "priorityClassName" "affinity" "nodeSelector" "tolerations" "runtimeClassName" -}}
{{- $value := coalesce (get $pool $key) (get $component $key) (get $server $key) (get $v.AsMap $key) -}}
{{- if $value }}{{ $_ := set $settings $key $value }}{{ end -}}
{{- end -}}
{{- with $v.imagePullSecrets }}{{ $_ := set $settings "imagePullSecrets" . }}{{ end -}}
{{- if $settings }}{{ toYaml $settings }}{{ end -}}
{{- end -}}

{{- define "phanmovie.executorResources" -}}
{{- $resources := deepCopy .Values.executor.resources -}}
{{- $key := .Values.model.gpuResource | default "nvidia.com/gpu" -}}
{{- $count := int (default 2 .Values.model.gpus) -}}
{{- if ne $count 2 }}{{ fail "model.gpus must be 2 per paired Pod" }}{{ end -}}
{{- range $section := list "limits" "requests" -}}
{{- $map := get $resources $section | default dict -}}
{{- if or (eq $section "limits") (hasKey $map "nvidia.com/gpu") (hasKey $map $key) -}}
{{- if and (hasKey $map $key) (ne (toString (get $map $key)) "2") }}{{ fail "executor GPU reservations must be 2" }}{{ end -}}
{{- $_ := unset $map "nvidia.com/gpu" -}}
{{- $_ := set $map $key $count -}}
{{- $_ := set $resources $section $map -}}
{{- end -}}
{{- end -}}
{{- toYaml $resources -}}
{{- end -}}
