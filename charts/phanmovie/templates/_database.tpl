{{/* Standalone PostgreSQL uses its own credentials. For an external database,
     create=false requires a DSN Secret. Otherwise a direct URL wins. */}}
{{- define "phanmovie.databaseSource" -}}
{{- $db := .Values.database -}}
{{- if ($db.standalone).enabled -}}
{{- if or (not (dig "create" true $db)) $db.url $db.existingSecret -}}
{{- fail "database.standalone.enabled requires database.create=true and no database.url or database.existingSecret" -}}
{{- end -}}
standalone
{{- else if and (dig "create" true $db) $db.url -}}
url
{{- else if $db.existingSecret -}}
existingSecret
{{- else if not (dig "create" true $db) -}}
{{- fail "database.create=false requires database.existingSecret" -}}
{{- else if not (and $db.fromSecret.name $db.fromSecret.namespace) -}}
{{- fail "set database.url, database.existingSecret or a password Secret name and namespace in database.fromSecret" -}}
{{- else -}}
fromSecret
{{- end -}}
{{- end -}}

{{- define "phanmovie.dbSecretName" -}}
{{- if eq (include "phanmovie.databaseSource" .) "existingSecret" -}}
{{- .Values.database.existingSecret -}}
{{- else -}}
{{- printf "%s-db" (include "phanmovie.name" .) -}}
{{- end -}}
{{- end -}}

{{- define "phanmovie.dbSecretKey" -}}
{{- if eq (include "phanmovie.databaseSource" .) "existingSecret" -}}
{{- required "database.existingSecretKey is required" .Values.database.existingSecretKey -}}
{{- else -}}
url
{{- end -}}
{{- end -}}

{{/* Keep the token in the managed DB Secret for existing releases. Never
     write to a caller-owned DSN Secret. */}}
{{- define "phanmovie.tokenSecretName" -}}
{{- if .Values.runtime.existingSecret -}}
{{- .Values.runtime.existingSecret -}}
{{- else if eq (include "phanmovie.databaseSource" .) "existingSecret" -}}
{{- printf "%s-token" (include "phanmovie.name" .) -}}
{{- else -}}
{{- include "phanmovie.dbSecretName" . -}}
{{- end -}}
{{- end -}}

{{- define "phanmovie.internalToken" -}}
{{- $name := include "phanmovie.tokenSecretName" . -}}
{{- $current := lookup "v1" "Secret" .Release.Namespace $name | default dict -}}
{{- $token := get ($current.data | default dict) "PHANMOVIE_INTERNAL_TOKEN" -}}
{{- if and .Release.IsUpgrade (not $token) -}}
  {{- /* Switching between managed and external DSNs moves the generated token. */ -}}
  {{- $suffix := ternary "db" "token" (eq (include "phanmovie.databaseSource" .) "existingSecret") -}}
  {{- $priorName := printf "%s-%s" (include "phanmovie.name" .) $suffix -}}
  {{- if ne $priorName .Values.database.existingSecret -}}
    {{- $prior := lookup "v1" "Secret" .Release.Namespace $priorName | default dict -}}
    {{- if eq (dig "metadata" "annotations" "meta.helm.sh/release-name" "" $prior) .Release.Name -}}
      {{- $token = get ($prior.data | default dict) "PHANMOVIE_INTERNAL_TOKEN" -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- or $token (randAlphaNum 64 | b64enc) -}}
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

{{/* Read the source once per render so the local Secret and rollout digest use
     the same credentials even during a rotation. Keep this off .Values. */}}
{{- define "phanmovie.cnpgUrl" -}}
{{- if not (hasKey . "_phanmovieCnpgUrl") -}}
{{- $source := .Values.database.fromSecret -}}
{{- $secret := lookup "v1" "Secret" $source.namespace $source.name -}}
{{- $url := "" -}}
{{- if $secret -}}
{{- $url = include "phanmovie.databaseUrl" (dict "root" . "secret" $secret) -}}
{{- end -}}
{{- $_ := set . "_phanmovieCnpgUrl" $url -}}
{{- end -}}
{{- ._phanmovieCnpgUrl -}}
{{- end -}}

{{/* Build a URL only for the password Secret source. */}}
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
{{- $host := $source.host | default (printf "%s-rw.%s.svc.cluster.local" $source.cluster $source.namespace) -}}
{{- printf "postgresql://%s:%s@%s:%d/%s" $user $pass $host (int $source.port) $db -}}
{{- end -}}
