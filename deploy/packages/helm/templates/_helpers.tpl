{{/* Chart name, overridable via .Values.nameOverride. */}}
{{- define "packages.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* <release>-<chart>, or the release name if it already contains the chart name. */}}
{{- define "packages.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "packages.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "packages.selectorLabels" -}}
app.kubernetes.io/name: {{ include "packages.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "packages.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "packages.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{/*
The gate every template passes through when enabled: a half-declared block fails `helm template`
HERE, naming the key — never a pod that starts and answers 503 for want of a value.
*/}}
{{- define "packages.validate" -}}
{{- $v := .Values -}}
{{- if not $v.image.repository }}{{ fail "image.repository is required (<registry>/packages)" }}{{ end -}}
{{- if not (regexMatch "^v[0-9]+-[0-9a-f]{7,40}$" (toString $v.image.tag)) -}}
{{- fail (printf "image.tag %q is not an immutable v<line>-<short sha> tag (e.g. v1-0a81895) — a moving tag runs whatever build a node cached" (toString $v.image.tag)) -}}
{{- end -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" (toString $v.image.digest)) -}}
{{- fail (printf "image.digest %q is not a sha256:<64 hex> digest — the image is pinned by tag AND digest" (toString $v.image.digest)) -}}
{{- end -}}
{{- if not $v.publishedRoot.claimName }}{{ fail "publishedRoot.claimName is required — the existing PVC holding the published root, mounted read-only" }}{{ end -}}
{{- if not (hasPrefix "/" (toString $v.publishedRoot.mountPath)) }}{{ fail "publishedRoot.mountPath must be an absolute path" }}{{ end -}}
{{- if not (regexMatch "^https?://[^/]+/?$" (toString $v.registry.url)) -}}
{{- fail (printf "registry.url %q must be the registry's base URL (scheme and host only), e.g. http://memex-portal-service.<namespace>.svc.cluster.local:8080" (toString $v.registry.url)) -}}
{{- end -}}
{{- if gt (int $v.cacheSeconds) 60 }}{{ fail (printf "cacheSeconds %v exceeds 60 — a granted decision is cached for at most 60 s, so a revocation lands within that bound" $v.cacheSeconds) }}{{ end -}}
{{- if lt (int $v.cacheSeconds) 0 }}{{ fail "cacheSeconds must not be negative" }}{{ end -}}
{{- if $v.networkPolicy.enabled -}}
{{- if not $v.registry.namespace }}{{ fail "registry.namespace is required when networkPolicy.enabled — the egress to the registry is the policy's one rule" }}{{ end -}}
{{- if not $v.registry.podSelector }}{{ fail "registry.podSelector is required when networkPolicy.enabled — the registry portal's pod labels" }}{{ end -}}
{{- end -}}
{{- if $v.ingress.enabled -}}
{{- if not $v.ingress.host }}{{ fail "ingress.host is required when ingress.enabled" }}{{ end -}}
{{- if not $v.ingress.className }}{{ fail "ingress.className is required when ingress.enabled" }}{{ end -}}
{{- if eq (toString $v.ingress.className) (toString $v.ingress.secondClassName) }}{{ fail "ingress.secondClassName equals ingress.className — it names the OTHER controller the host is moving to" }}{{ end -}}
{{- if and $v.ingress.secondTlsSecretName (not $v.ingress.secondClassName) }}{{ fail "ingress.secondTlsSecretName is set without ingress.secondClassName — no Ingress would serve it" }}{{ end -}}
{{- if not $v.ingress.clusterIssuer }}{{ fail "ingress.clusterIssuer is required when ingress.enabled — the cert-manager ClusterIssuer that issues this host's certificate" }}{{ end -}}
{{- if not $v.ingress.tlsSecretName }}{{ fail "ingress.tlsSecretName is required when ingress.enabled — this host's OWN TLS Secret" }}{{ end -}}
{{- if not $v.ingress.paths }}{{ fail "ingress.paths is empty — the Ingress routes /v1 (Prefix) and /healthz (Exact)" }}{{ end -}}
{{- range $v.ingress.paths -}}
{{- $p := printf "%s %s" (toString .path) (toString .pathType) -}}
{{- if not (has $p (list "/v1 Prefix" "/healthz Exact")) -}}
{{- fail (printf "ingress.paths names %q — ONLY /v1 (Prefix) and /healthz (Exact) may be routed to the package host" $p) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if ne (toString $v.service.type) "ClusterIP" }}{{ fail "service.type must be ClusterIP — the public route is the Ingress" }}{{ end -}}
{{- end -}}
