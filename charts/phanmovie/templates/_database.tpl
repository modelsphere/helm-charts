{{- define "phanmovie.dbSecretName" -}}
{{- printf "%s-db" (include "phanmovie.name" .) -}}
{{- end -}}

{{- define "phanmovie.databaseName" -}}
{{- if .Values.database.fromSecret.database -}}
{{- .Values.database.fromSecret.database -}}
{{- else -}}
{{- $hash := printf "%s/%s" .Release.Namespace .Release.Name | sha256sum | trunc 8 -}}
{{- $base := regexReplaceAll "[^a-z0-9_]" (printf "phanmovie_%s_%s" .Release.Namespace .Release.Name | lower) "_" -}}
{{- printf "%s_%s" (trunc 54 $base | trimSuffix "_") $hash -}}
{{- end -}}
{{- end -}}

{{/* Only the CNPG read-write Service can be the database endpoint. */}}
{{- define "phanmovie.databaseUrl" -}}
{{- $source := .root.Values.database.fromSecret -}}
{{- $data := .secret.data | default dict -}}
{{- if and $data.username (ne (b64dec $data.username) $source.user) -}}
{{- fail (printf "database.fromSecret.user does not match the username in CNPG Secret %s/%s" $source.namespace $source.name) -}}
{{- end -}}
{{- $encoded := required (printf "CNPG Secret %s/%s needs key %s" $source.namespace $source.name $source.passwordKey) (get $data $source.passwordKey) -}}
{{- $password := required "empty CloudNativePG password" (b64dec $encoded) -}}
{{- $user := $source.user | urlquery | replace "+" "%20" -}}
{{- $pass := $password | urlquery | replace "+" "%20" -}}
{{- $db := include "phanmovie.databaseName" .root | urlquery | replace "+" "%20" -}}
{{- printf "postgresql://%s:%s@%s-rw.%s.svc.cluster.local:%d/%s" $user $pass $source.cluster $source.namespace (int $source.port) $db -}}
{{- end -}}
