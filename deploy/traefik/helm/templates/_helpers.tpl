{{- define "traefik.fullname" -}}
{{- if contains "traefik" .Release.Name -}}{{ .Release.Name | trunc 50 | trimSuffix "-" }}{{- else -}}{{ printf "%s-traefik" (.Release.Name | trunc 42 | trimSuffix "-") }}{{- end -}}
{{- end -}}

{{- define "traefik.selectorLabels" -}}
app.kubernetes.io/name: traefik
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "traefik.labels" -}}
{{ include "traefik.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{/* Cluster-scoped names carry the namespace, so two releases never share one. */}}
{{- define "traefik.clusterName" -}}{{ printf "%s-%s" .Release.Namespace (include "traefik.fullname" .) }}{{- end -}}

{{- define "traefik.controller" -}}{{ printf "meshweaver.io/%s" (include "traefik.clusterName" .) }}{{- end -}}

{{/* Every refusal in one place: a values file the chart cannot run fails the render, naming what is missing. */}}
{{- define "traefik.validate" -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" (toString .Values.image.digest)) }}{{ fail "image.digest must be sha256:<64 hex> — a tag can be re-pointed" }}{{ end }}
{{- if not .Values.ingressClass }}{{ fail "ingressClass is required" }}{{ end }}
{{- if has .Values.ingressClass (list "nginx" "nginx-internal" "webapprouting.kubernetes.azure.com") }}{{ fail (printf "ingressClass %q belongs to an existing nginx controller — two controllers would fight over its hosts" .Values.ingressClass) }}{{ end }}
{{- if not .Values.namespaces }}{{ fail "namespaces is required — name each namespace whose Ingresses it serves" }}{{ end }}
{{- end -}}

{{/* What every HTTPS answer carries. ingress-nginx adds Strict-Transport-Security by itself, Traefik does not, and the
     applications behind it rely on their controller for it. An empty value removes the header. */}}
{{- define "traefik.headers" -}}
http:
  middlewares:
    response-headers:
      headers:
        customResponseHeaders:
          Server: ""
        {{- if gt (int .Values.hstsSeconds) 0 }}
        stsSeconds: {{ int .Values.hstsSeconds }}
        stsIncludeSubdomains: true
        {{- end }}
{{- end -}}
