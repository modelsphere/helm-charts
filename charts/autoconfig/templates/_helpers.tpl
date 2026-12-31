{{- define "autoconfig.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "autoconfig.fullname" -}}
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

{{- define "autoconfig.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "autoconfig.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "autoconfig.selectorLabels" -}}
app.kubernetes.io/name: {{ include "autoconfig.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "autoconfig.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "autoconfig.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{/* ClusterRole/Binding 名:cluster-scoped,加 namespace 后缀避免多 release 冲突 */}}
{{- define "autoconfig.clusterRoleName" -}}
{{- printf "%s-%s" (include "autoconfig.fullname" .) .Release.Namespace | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/*
A gatewayPlugins value as the controller's flag takes it: a string, or a list joined with commas.
Empty is refused: it is usually a value that did not resolve, and reading it as the default
would grant the widest access there is.
Usage: include "autoconfig.pluginNames" (list "managed" .Values.gatewayPlugins.managed "all")
*/}}
{{- define "autoconfig.pluginNames" -}}
{{- $v := index . 1 -}}
{{- if kindIs "slice" $v }}{{ $v = join "," $v }}{{ end -}}
{{- $v = $v | default "" | toString | nospace -}}
{{- if not (trimAll "," $v) -}}
{{- fail (printf "gatewayPlugins.%s is empty: name the plugins, or set the default, %q (needed after --reuse-values from a chart without gatewayPlugins)" (index . 0) (index . 2)) -}}
{{- end -}}
{{- $v -}}
{{- end -}}

{{/*
Controller flags as a YAML list. A flag at its default is left out. The whole gatewayPlugins
block is absent after "helm upgrade --reuse-values" from an older chart: that is the default.
*/}}
{{- define "autoconfig.args" -}}
{{- $args := list -}}
{{- $gp := .Values.gatewayPlugins | default (dict "managed" "all" "extraAllowed" "any") -}}
{{- if not .Values.leaderElection }}{{ $args = append $args "--leader-elect=false" }}{{ end -}}
{{- $managed := include "autoconfig.pluginNames" (list "managed" $gp.managed "all") -}}
{{- if ne $managed "all" }}{{ $args = append $args (printf "--managed-plugins=%s" $managed) }}{{ end -}}
{{- $extra := include "autoconfig.pluginNames" (list "extraAllowed" $gp.extraAllowed "any") -}}
{{- if ne $extra "any" }}{{ $args = append $args (printf "--extra-plugins-allowed=%s" $extra) }}{{ end -}}
{{- if $args }}{{ toYaml $args }}{{ end -}}
{{- end -}}
