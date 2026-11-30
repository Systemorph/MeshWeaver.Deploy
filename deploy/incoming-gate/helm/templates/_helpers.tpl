{{/* Chart name, overridable via .Values.nameOverride. */}}
{{- define "incoming-gate.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{/* <release>-<chart>, or the release name if it already contains the chart name. */}}
{{- define "incoming-gate.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "incoming-gate.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "incoming-gate.selectorLabels" -}}
app.kubernetes.io/name: {{ include "incoming-gate.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "incoming-gate.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "incoming-gate.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end -}}

{{- define "incoming-gate.dnsName" -}}^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+${{- end -}}

{{/* Where the CSI volume mounts the vault objects, and where the declared key Secret mounts. */}}
{{- define "incoming-gate.secretDir" -}}/var/run/secrets/incoming-gate{{- end -}}
{{- define "incoming-gate.keySecretDir" -}}/var/run/secrets/incoming-gate-key{{- end -}}
{{- define "incoming-gate.dataDir" -}}/var/lib/incoming-gate{{- end -}}

{{- define "incoming-gate.authKeyFile" -}}
{{- if .Values.network.authKey.existingSecret -}}
{{ include "incoming-gate.keySecretDir" . }}/authkey
{{- else -}}
{{ include "incoming-gate.secretDir" . }}/authkey
{{- end -}}
{{- end -}}

{{/* The gate's config (app/gate.py → load_config), rendered from the values: file PATHS, never a value. */}}
{{- define "incoming-gate.config" -}}
{{- $dir := include "incoming-gate.secretDir" . -}}
{{- $data := include "incoming-gate.dataDir" . -}}
{{- $targets := list -}}
{{- range $t := .Values.targets -}}
{{- $o := dict "name" $t.name "source" $t.source "url" $t.url "insecureSkipVerify" (default false $t.insecureSkipVerify) -}}
{{- if eq (toString $t.source) "github" -}}
{{- $files := list -}}
{{- range $i, $s := $t.secrets -}}
{{- $files = append $files (printf "%s/%s.secret.%d" $dir $t.name $i) -}}
{{- end -}}
{{- $_ := set $o "secretFiles" $files -}}
{{- $_ := set $o "events" (default list $t.events) -}}
{{- $_ := set $o "repositories" (default list $t.repositories) -}}
{{- else -}}
{{- $_ := set $o "clientStateFile" (printf "%s/%s.clientstate" $dir $t.name) -}}
{{- end -}}
{{- $targets = append $targets $o -}}
{{- end -}}
{{- $cfg := dict "dbPath" (printf "%s/queue.db" $data) "holdFile" (printf "%s/HOLD" $data) "hold" .Values.hold "proxy" "127.0.0.1:1055" "publicPort" 8080 "adminPort" 8081 "queue" .Values.queue "alerts" .Values.alerts "targets" $targets -}}
{{- toPrettyJson $cfg -}}
{{- end -}}

{{/*
  Every refusal in one place, included by every template, so a values file the chart cannot run fails the
  render naming what is missing — never a pod that crash-loops, never a public name in front of nothing.
*/}}
{{- define "incoming-gate.validate" -}}
{{- if not .Values.image.repository }}
{{- fail "image.repository is required (<registry>/incoming-gate)" }}
{{- end }}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" (toString .Values.image.digest)) }}
{{- fail (printf "image.digest %q is not an image digest (sha256:<64 hex>) — the gate runs a pinned image only, never a tag" (toString .Values.image.digest)) }}
{{- end }}
{{- if contains "@" (toString .Values.image.repository) }}
{{- fail "image.repository must not carry a digest or tag — name it in image.digest" }}
{{- end }}
{{- if and .Values.image.tag (not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+-[0-9a-f]{7,40}$" (toString .Values.image.tag))) }}
{{- fail (printf "image.tag %q is not an immutable <line>-<short sha> tag (e.g. 1.104.4-0a81895)" (toString .Values.image.tag)) }}
{{- end }}
{{- $dns := include "incoming-gate.dnsName" . }}
{{- if not (regexMatch $dns (toString .Values.host)) }}
{{- fail (printf "host %q is required and must be a lower-case DNS name — the gate's public name" (toString .Values.host)) }}
{{- end }}
{{- if not .Values.ingress.className }}
{{- fail "ingress.className is required (the PUBLIC ingress controller's class)" }}
{{- end }}
{{- if not (or .Values.ingress.clusterIssuer .Values.ingress.tlsSecret) }}
{{- fail "ingress needs a TLS source: ingress.clusterIssuer or ingress.tlsSecret — deliveries are accepted over HTTPS only" }}
{{- end }}
{{- if not .Values.ingress.sourceRanges }}
{{- fail "ingress.sourceRanges is required — the CIDRs deliveries come from (GitHub's hooks ranges, Microsoft Graph's); the gate is never open to the whole internet" }}
{{- end }}
{{- range $r := .Values.ingress.sourceRanges }}
{{- if not (regexMatch "^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$|^[0-9a-fA-F:]+:[0-9a-fA-F:]*/[0-9]{1,3}$" (toString $r)) }}
{{- fail (printf "ingress.sourceRanges entry %q is not a CIDR" (toString $r)) }}
{{- end }}
{{- if or (eq (toString $r) "0.0.0.0/0") (eq (toString $r) "::/0") }}
{{- fail (printf "ingress.sourceRanges entry %q admits the whole internet" (toString $r)) }}
{{- end }}
{{- end }}
{{- range $k, $_ := .Values.ingress.annotations }}
{{- if has $k (list "nginx.ingress.kubernetes.io/whitelist-source-range" "nginx.ingress.kubernetes.io/proxy-body-size" "nginx.ingress.kubernetes.io/server-snippet" "nginx.ingress.kubernetes.io/configuration-snippet") }}
{{- fail (printf "ingress.annotations must not set %s — the chart owns it" $k) }}
{{- end }}
{{- end }}
{{- $kv := .Values.keyVault }}
{{- if not (and $kv.vaultName $kv.tenantId $kv.identityClientId) }}
{{- fail "keyVault.vaultName, keyVault.tenantId and keyVault.identityClientId are required — every secret is a vault object mounted as a file" }}
{{- end }}
{{- if not (hasPrefix "https://" (toString .Values.network.loginServer)) }}
{{- fail (printf "network.loginServer %q must be the control server's https URL" (toString .Values.network.loginServer)) }}
{{- end }}
{{- $ak := .Values.network.authKey }}
{{- if eq (and $ak.keyVaultObject $ak.existingSecret | empty) (or $ak.keyVaultObject $ak.existingSecret | empty) }}
{{- fail "network.authKey needs EXACTLY ONE of keyVaultObject (a vault object) or existingSecret (the control server's declared key Secret)" }}
{{- end }}
{{- if not .Values.targets }}
{{- fail "targets is empty — the gate would admit nothing; declare at least one github or graph target" }}
{{- end }}
{{- $seen := dict }}
{{- range $t := .Values.targets }}
{{- $n := toString $t.name }}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $n) }}
{{- fail (printf "target name %q is not a lower-case DNS label" $n) }}
{{- end }}
{{- if hasKey $seen $n }}
{{- fail (printf "target %q is declared twice" $n) }}
{{- end }}
{{- $_ := set $seen $n true }}
{{- if not (regexMatch "^https://[a-z0-9]([-a-z0-9.]*[a-z0-9])?(:[0-9]{1,5})?/" (toString $t.url)) }}
{{- fail (printf "target %q: url %q must be https://<lower-case host>[:port]/<path> on the network" $n (toString $t.url)) }}
{{- end }}
{{- if contains (printf "//%s/" $.Values.host) (toString $t.url) }}
{{- fail (printf "target %q delivers to the gate's own public name" $n) }}
{{- end }}
{{- if eq (toString $t.source) "github" }}
{{- if not $t.secrets }}
{{- fail (printf "target %q has no secret — name the vault object(s) of the webhook secret(s) in targets[].secrets" $n) }}
{{- end }}
{{- range $s := $t.secrets }}
{{- if not (regexMatch "^[0-9A-Za-z-]{1,127}$" (toString $s)) }}
{{- fail (printf "target %q: secret %q is not a vault object name" $n (toString $s)) }}
{{- end }}
{{- end }}
{{- if not $t.events }}
{{- fail (printf "target %q admits no events — name the X-GitHub-Event kinds in targets[].events" $n) }}
{{- end }}
{{- else if eq (toString $t.source) "graph" }}
{{- if not (regexMatch "^[0-9A-Za-z-]{1,127}$" (toString $t.clientState)) }}
{{- fail (printf "target %q has no secret — name the vault object of the subscription's clientState in targets[].clientState" $n) }}
{{- end }}
{{- else }}
{{- fail (printf "target %q: source %q is not github or graph" $n (toString $t.source)) }}
{{- end }}
{{- end }}
{{- if and .Values.networkPolicy.enabled (not .Values.networkPolicy.ingressNamespaces) }}
{{- fail "networkPolicy.ingressNamespaces is required — name the public ingress controller's namespace(s)" }}
{{- end }}
{{- end -}}
