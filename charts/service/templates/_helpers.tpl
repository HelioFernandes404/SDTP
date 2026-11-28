{{/* Nome de todos os recursos: o da release (Deployment, contêiner, Service... "contador"). */}}
{{- define "service.fullname" -}}
{{- default .Release.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* Seletor: só o que nunca muda (selector do Deployment é imutável). */}}
{{- define "service.selectorLabels" -}}
app.kubernetes.io/name: {{ include "service.fullname" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "service.labels" -}}
{{ include "service.selectorLabels" . }}
app.kubernetes.io/version: {{ .Values.image.tag | trunc 63 | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "service.secretName" -}}
{{- printf "%s-secrets" (include "service.fullname" .) -}}
{{- end -}}

{{- define "service.tlsSecretName" -}}
{{- printf "%s-tls" (include "service.fullname" .) -}}
{{- end -}}

{{/*
Regras que o JSON Schema não expressa bem. Falham no helm template/lint, antes do cluster.
*/}}
{{- define "service.validate" -}}
{{- if and .Values.externalSecret.enabled .Values.automountServiceAccountToken (hasPrefix "/run/secrets" .Values.externalSecret.mountPath) -}}
{{- fail "externalSecret.mountPath em /run/secrets colide com o token da ServiceAccount (/var/run/secrets → /run/secrets): use automountServiceAccountToken: false ou outro mountPath" -}}
{{- end -}}
{{- if and .Values.externalSecret.enabled (not .Values.podSecurityContext.fsGroup) -}}
{{- fail "externalSecret precisa de podSecurityContext.fsGroup: os arquivos do Secret são 0440 (dono root, grupo = fsGroup)" -}}
{{- end -}}
{{- if and .Values.persistence.enabled (eq .Values.persistence.accessMode "ReadWriteOncePod") (gt (int .Values.replicas) 1) -}}
{{- fail "persistence.accessMode ReadWriteOncePod aceita um pod só: replicas > 1 nunca fica pronto" -}}
{{- end -}}
{{- end -}}
