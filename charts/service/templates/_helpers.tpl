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
{{- /* label aceita 63 caracteres e precisa terminar em alfanumérico: tag longa cortada não pode acabar em - . _ */}}
app.kubernetes.io/version: {{ .Values.image.tag | trunc 63 | trimSuffix "-" | trimSuffix "." | trimSuffix "_" | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end -}}

{{- define "service.secretName" -}}
{{- printf "%s-secrets" (include "service.fullname" .) -}}
{{- end -}}

{{/*
Contêineres extras (sidecars, initContainers): o securityContext padrão da plataforma entra por baixo
(o que o item declarar vence, campo a campo). Desligar uma proteção fica escrito no values.
tpl: permite referenciar values, ex.: image: "repo:{{ .Values.image.tag }}".
*/}}
{{- define "service.extraContainers" -}}
{{- $root := index . 0 -}}
{{- range index . 1 }}
{{- /* Sem merge do sprig: ele trata false como vazio, e readOnlyRootFilesystem: false viraria true. */}}
{{- $sc := deepCopy $root.Values.securityContext }}
{{- range $k, $v := (.securityContext | default dict) }}
{{- $_ := set $sc $k $v }}
{{- end }}
{{- $c := set (deepCopy .) "securityContext" $sc }}
- {{ tpl (toYaml $c) $root | nindent 2 | trim }}
{{- end }}
{{- end -}}

{{- define "service.tlsSecretName" -}}
{{- printf "%s-tls" (include "service.fullname" .) -}}
{{- end -}}

{{/*
Regras que o JSON Schema não expressa bem. Falham no helm template/lint, antes do cluster.
*/}}
{{- define "service.validate" -}}
{{- /* Colide se o mountPath é o caminho do token da ServiceAccount, um pai dele ou algo dentro dele
       (/var/run é link para /run nas imagens Debian/Ubuntu, então os dois caminhos valem). */}}
{{- if and .Values.externalSecret.enabled .Values.automountServiceAccountToken -}}
{{- $mount := printf "%s/" (trimSuffix "/" .Values.externalSecret.mountPath) -}}
{{- range list "/var/run/secrets/kubernetes.io/serviceaccount/" "/run/secrets/kubernetes.io/serviceaccount/" -}}
{{- if or (hasPrefix $mount .) (hasPrefix . $mount) -}}
{{- fail (printf "externalSecret.mountPath %s colide com o token da ServiceAccount (%s): use automountServiceAccountToken: false ou outro mountPath" $.Values.externalSecret.mountPath .) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if and .Values.externalSecret.enabled (not .Values.podSecurityContext.fsGroup) -}}
{{- fail "externalSecret precisa de podSecurityContext.fsGroup: os arquivos do Secret são 0440 (dono root, grupo = fsGroup)" -}}
{{- end -}}
{{- $allowed := list "ConfigMap" "Service" "NetworkPolicy" "Ingress" "Certificate" "ExternalSecret" "PersistentVolumeClaim" "ServiceAccount" -}}
{{- range .Values.extraObjects -}}
{{- if not (has .kind $allowed) -}}
{{- fail (printf "extraObjects: kind %s não é permitido (só %s). Tipo novo: Role do deployer e AppProject primeiro" .kind (join ", " $allowed)) -}}
{{- end -}}
{{- if and .metadata.namespace (ne .metadata.namespace $.Release.Namespace) -}}
{{- fail (printf "extraObjects: %s/%s em outro namespace (%s): o serviço só cria no próprio (%s)" .kind .metadata.name .metadata.namespace $.Release.Namespace) -}}
{{- end -}}
{{- end -}}
{{- $main := include "service.fullname" . -}}
{{- range concat .Values.sidecars .Values.initContainers -}}
{{- if eq .name $main -}}
{{- fail (printf "sidecar/initContainer %s tem o nome do contêiner principal" .name) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.persistence.enabled (eq .Values.persistence.accessMode "ReadWriteOncePod") (gt (int .Values.replicas) 1) -}}
{{- fail "persistence.accessMode ReadWriteOncePod aceita um pod só: replicas > 1 nunca fica pronto" -}}
{{- end -}}
{{- end -}}
