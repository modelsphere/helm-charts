{{/* Resolve a pool once for both replica ownership and the scaler resources. */}}
{{- define "phanmovie.scaling" -}}
{{- $v := .root.Values -}}
{{- $scaler := mergeOverwrite (deepCopy $v.scaler) (.config.scaler | default dict) -}}
{{- $slo := mergeOverwrite (deepCopy $v.sloRequirement) (.config.sloRequirement | default dict) -}}
{{- $old := .config.autoscaling | default dict -}}
{{- $legacy := default false $old.enabled -}}
{{- $prometheus := false -}}
{{- if $legacy -}}
  {{- if or $scaler.enabled $slo.enabled }}{{ fail (printf "%s: do not mix autoscaling with scaler or sloRequirement" .pool) }}{{ end -}}
  {{- if not $v.serviceMonitor.enabled }}{{ fail "pools autoscaling requires serviceMonitor.enabled" }}{{ end -}}
  {{- $prometheus = eq $v.autoscaling.provider "Prometheus" -}}
  {{- $scaler = dict "enabled" true "minReplicas" ($old.minReplicas | default 1) "maxReplicas" ($old.maxReplicas | default 2)
        "retryPeriodSeconds" $old.retryPeriodSeconds "deferTimeoutSeconds" $old.deferTimeoutSeconds
        "scaleDown" (dict "behavior" "None" "stabilizationWindowSeconds" ($old.scaleDownStabilizationSeconds | default 300)) -}}
  {{- if $prometheus -}}
    {{- $_ := set $scaler "serverAddress" (required "autoscaling.prometheusURL is required" $v.autoscaling.prometheusURL) -}}
    {{- $_ := set $scaler "readyJobsPerReplica" ($old.readyJobsPerReplica | default 1) -}}
  {{- else -}}
    {{- $_ := set $scaler "serverAddress" (required "autoscaling.decisionURL is required" $v.autoscaling.decisionURL) -}}
    {{- $_ := set $scaler "syncPeriodSeconds" 10 -}}
    {{- $opts := $old.jobSLO | default dict -}}
    {{- $slo = dict "enabled" true "priority" 10 "minReplicas" ($opts.minReplicas | default $scaler.minReplicas)
          "maxReplicas" ($opts.maxReplicas | default $scaler.maxReplicas)
          "queue" (dict "maxDepth" ($old.maxDepth | default 1) "holdWhileExecuting" (dig "holdWhileExecuting" true $opts)) -}}
  {{- end -}}
{{- end -}}
{{- if and $scaler.enabled (gt (int $scaler.minReplicas) (int $scaler.maxReplicas)) -}}
{{- fail (printf "%s: minReplicas must not exceed maxReplicas" .pool) -}}
{{- end -}}
{{- if $slo.enabled -}}
  {{- if and $slo.maxReplicas (gt (int $slo.minReplicas) (int $slo.maxReplicas)) -}}
  {{- fail (printf "%s: invalid sloRequirement bounds" .pool) -}}
  {{- end -}}
  {{- if and $scaler.enabled $slo.maxReplicas (or (lt (int $slo.minReplicas) (int $scaler.minReplicas)) (gt (int $slo.maxReplicas) (int $scaler.maxReplicas))) -}}
  {{- fail (printf "%s: SLO bounds must fit the scaler bounds" .pool) -}}
  {{- end -}}
  {{- if and (not $v.serviceMonitor.enabled) (or (not $slo.queue.promql) (contains "__SCOPE__" $slo.queue.promql)) -}}
  {{- fail "pool queue autoscaling requires serviceMonitor.enabled" -}}
  {{- end -}}
{{- end -}}
{{- dict "scaler" $scaler "slo" $slo "prometheus" $prometheus "legacy" $legacy | toJson -}}
{{- end -}}
