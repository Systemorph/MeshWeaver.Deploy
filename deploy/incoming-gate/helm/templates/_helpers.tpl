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
{{- $o := dict "name" $t.name "source" $t.source "insecureSkipVerify" (default false $t.insecureSkipVerify) -}}
{{- with $t.connectVia -}}
{{- if or (not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+(:[0-9]{1,5})?$" (toString .))) (regexMatch "\\.[0-9]+(:[0-9]+)?$" (toString .)) -}}
{{- fail (printf "target %q: connectVia %q must be <lower-case dns name>[:port]" $t.name (toString .)) -}}
{{- end -}}
{{- $vp := regexFind ":[0-9]+$" (toString .) | trimPrefix ":" -}}
{{- if and $vp (or (lt (atoi $vp) 1) (gt (atoi $vp) 65535)) -}}
{{- fail (printf "target %q: connectVia %q has no valid port (1-65535)" $t.name (toString .)) -}}
{{- end -}}
{{- $_ := set $o "connectVia" (toString .) -}}
{{- end -}}
{{- if eq (toString $t.source) "proxy" -}}
{{- $routes := list -}}
{{- range $r := $t.routes -}}
{{- $routes = append $routes (dict "method" $r.method "path" $r.path) -}}
{{- end -}}
{{- $_ := set $o "upstream" $t.upstream -}}
{{- $_ := set $o "routes" $routes -}}
{{- $l := include "incoming-gate.proxyLimits" $t | fromJson -}}
{{- range $k, $v := $l -}}{{- $_ := set $o $k $v -}}{{- end -}}
{{- with $t.requireGitHubOidc -}}{{- $_ := set $o "requireGitHubOidc" (toString .) -}}{{- end -}}
{{- with $t.oidcAudiences -}}{{- $_ := set $o "oidcAudiences" . -}}{{- end -}}
{{- with $t.oidcOwners -}}{{- $_ := set $o "oidcOwners" . -}}{{- end -}}
{{- with $t.oidcOwnerIds -}}{{- $_ := set $o "oidcOwnerIds" . -}}{{- end -}}
{{- with $t.oidcAllow -}}
{{- $allow := list -}}
{{- range $a := . -}}
{{- $r := dict "name" $a.name "method" $a.method "path" $a.path -}}
{{- with $a.signature -}}
{{- $files := list -}}
{{- range $j, $s := .secrets -}}
{{- $files = append $files (printf "%s/%s.allow-%s.%d" $dir $t.name $a.name $j) -}}
{{- end -}}
{{- $_ := set $r "secretFiles" $files -}}
{{- end -}}
{{- with $a.sources -}}{{- $_ := set $r "sources" . -}}{{- end -}}
{{- with $a.maxBodyBytes -}}{{- $_ := set $r "maxBodyBytes" (int64 .) -}}{{- end -}}
{{- $allow = append $allow $r -}}
{{- end -}}
{{- $_ := set $o "oidcAllow" $allow -}}
{{- end -}}
{{- else -}}
{{- $_ := set $o "url" $t.url -}}
{{- end -}}
{{- if eq (toString $t.source) "github" -}}
{{- $files := list -}}
{{- range $i, $s := $t.secrets -}}
{{- $files = append $files (printf "%s/%s.secret.%d" $dir $t.name $i) -}}
{{- end -}}
{{- $_ := set $o "secretFiles" $files -}}
{{- $_ := set $o "events" (default list $t.events) -}}
{{- $_ := set $o "repositories" (default list $t.repositories) -}}
{{- else if eq (toString $t.source) "graph" -}}
{{- $_ := set $o "clientStateFile" (printf "%s/%s.clientstate" $dir $t.name) -}}
{{- end -}}
{{- $targets = append $targets $o -}}
{{- end -}}
{{- $cfg := dict "dbPath" (printf "%s/queue.db" $data) "holdFile" (printf "%s/HOLD" $data) "hold" .Values.hold "proxy" "127.0.0.1:1055" "publicPort" 8080 "adminPort" 8081 "queue" .Values.queue "alerts" .Values.alerts "targets" $targets "publicHost" .Values.host "trustedProxies" (default list .Values.ingress.controllerCidrs) -}}
{{- if .Values.receiverCa.configMap -}}
{{- $_ := set $cfg "caFile" "/etc/incoming-gate-ca/ca.crt" -}}
{{- end -}}
{{- toPrettyJson $cfg -}}
{{- end -}}

{{/* A proxy target's limits with their defaults (JSON): the gate's config and the proxy Ingress read the same numbers. */}}
{{- define "incoming-gate.proxyLimits" -}}
{{- dict "maxBodyBytes" (int64 (default 33554432 .maxBodyBytes)) "maxResponseBytes" (int64 (default 33554432 .maxResponseBytes)) "timeoutSeconds" (int64 (default 120 .timeoutSeconds)) "maxConcurrent" (int64 (default 32 .maxConcurrent)) | toJson -}}
{{- end -}}

{{/* A proxy target's per-client-address rate limit (JSON): the chart default, then the target's own `rateLimit`. */}}
{{- define "incoming-gate.proxyRateLimit" -}}
{{- $root := index . 0 -}}
{{- $t := index . 1 -}}
{{- $d := $root.Values.proxyRateLimit | default dict -}}
{{- $o := $t.rateLimit | default dict -}}
{{- dict "rps" (int64 (default $d.rps $o.rps)) "burstMultiplier" (int64 (default $d.burstMultiplier $o.burstMultiplier)) "connections" (int64 (default $d.connections $o.connections)) | toJson -}}
{{- end -}}

{{/* The proxy targets, in declaration order. */}}
{{- define "incoming-gate.hasProxy" -}}
{{- range $t := .Values.targets }}{{- if eq (toString $t.source) "proxy" }}true{{- end }}{{- end -}}
{{- end -}}

{{/*
  One source range: an IPv4 CIDR (octets 0-255, prefix 0-32) or an IPv6 CIDR (lower-case hex groups of 1-4,
  at most eight, at most one "::", prefix 0-128). A prefix of 0 is the whole internet and is refused too.
*/}}
{{- define "incoming-gate.validateCidr" -}}
{{- $field := index . 0 }}
{{- $r := index . 1 }}
{{- $octet := "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])" }}
{{- $v4 := printf "^%s\\.%s\\.%s\\.%s/([0-9]|[12][0-9]|3[0-2])$" $octet $octet $octet $octet }}
{{- $ok := regexMatch $v4 $r }}
{{- if and (not $ok) (regexMatch "^[0-9a-f:]+/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])$" $r) }}
{{- $addr := index (splitList "/" $r) 0 }}
{{- $double := sub (len (splitList "::" $addr)) 1 }}
{{- if and (le $double 1) (not (contains ":::" $addr)) }}
{{- $groups := list }}
{{- range $g := splitList ":" $addr }}{{- if $g }}{{- $groups = append $groups $g }}{{- end }}{{- end }}
{{- $allHex := true }}
{{- range $g := $groups }}{{- if not (regexMatch "^[0-9a-f]{1,4}$" $g) }}{{- $allHex = false }}{{- end }}{{- end }}
{{- $edgesOk := and (or (not (hasPrefix ":" $addr)) (hasPrefix "::" $addr)) (or (not (hasSuffix ":" $addr)) (hasSuffix "::" $addr)) }}
{{- if and $allHex $edgesOk (or (and (eq $double 0) (eq (len $groups) 8)) (and (eq $double 1) (lt (len $groups) 8))) }}
{{- $ok = true }}
{{- end }}
{{- end }}
{{- end }}
{{- if not $ok }}
{{- fail (printf "%s entry %q is not a CIDR (IPv4 a.b.c.d/0-32, IPv6 lower-case /0-128)" $field $r) }}
{{- end }}
{{- if hasSuffix "/0" $r }}
{{- fail (printf "%s entry %q admits the whole internet" $field $r) }}
{{- end }}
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
{{- include "incoming-gate.validateCidr" (list "ingress.sourceRanges" (toString $r)) }}
{{- end }}
{{- range $r := .Values.ingress.controllerCidrs }}
{{- include "incoming-gate.validateCidr" (list "ingress.controllerCidrs" (toString $r)) }}
{{- end }}
{{- range $k, $_ := .Values.ingress.annotations }}
{{- if has $k (list "nginx.ingress.kubernetes.io/whitelist-source-range" "nginx.ingress.kubernetes.io/proxy-body-size" "nginx.ingress.kubernetes.io/proxy-read-timeout" "nginx.ingress.kubernetes.io/proxy-send-timeout" "nginx.ingress.kubernetes.io/limit-rps" "nginx.ingress.kubernetes.io/limit-rpm" "nginx.ingress.kubernetes.io/limit-burst-multiplier" "nginx.ingress.kubernetes.io/limit-connections" "nginx.ingress.kubernetes.io/limit-whitelist" "nginx.ingress.kubernetes.io/server-snippet" "nginx.ingress.kubernetes.io/configuration-snippet" "cert-manager.io/cluster-issuer" "cert-manager.io/issuer") }}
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
{{- if eq (toString $t.source) "proxy" }}
{{- include "incoming-gate.validateProxy" (list $ $t) }}
{{- else }}
{{- if not (regexMatch "^https://[a-z0-9]([-a-z0-9.]*[a-z0-9])?(:[0-9]{1,5})?/" (toString $t.url)) }}
{{- fail (printf "target %q: url %q must be https://<lower-case host>[:port]/<path> on the network" $n (toString $t.url)) }}
{{- end }}
{{- if contains (printf "//%s/" $.Values.host) (toString $t.url) }}
{{- fail (printf "target %q delivers to the gate's own public name" $n) }}
{{- end }}
{{- end }}
{{- if eq (toString $t.source) "proxy" }}
{{- else if eq (toString $t.source) "github" }}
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
{{- fail (printf "target %q: source %q is not github, graph or proxy" $n (toString $t.source)) }}
{{- end }}
{{- end }}
{{- if and .Values.receiverCa.configMap (not (regexMatch "^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$" (toString .Values.receiverCa.configMap))) }}
{{- fail (printf "receiverCa.configMap %q is not a ConfigMap name" (toString .Values.receiverCa.configMap)) }}
{{- end }}
{{- if and .Values.receiverCa.configMap (not (regexMatch "^[-._a-zA-Z0-9]+$" (toString .Values.receiverCa.key))) }}
{{- fail (printf "receiverCa.key %q is not a ConfigMap key" (toString .Values.receiverCa.key)) }}
{{- end }}
{{- with .Values.networkPolicy.coordinationServer }}
{{- if not (and (kindIs "map" .podLabels) (gt (len .podLabels) 0)) }}
{{- fail "networkPolicy.coordinationServer.podLabels must name at least one label of the ingress controller's pods — an empty selector (matchLabels: {}) would admit egress to EVERY pod in that namespace" }}
{{- end }}
{{- end }}
{{- if and .Values.networkPolicy.enabled (not .Values.networkPolicy.ingressNamespaces) }}
{{- fail "networkPolicy.ingressNamespaces is required — name the public ingress controller's namespace(s)" }}
{{- end }}
{{- end -}}

{{/*
  A proxy target (synchronous machine calls, served at /<name>/…): an https upstream with no path, an explicit
  route allowlist the gate can match exactly, its own source ranges (never the whole internet unless
  allowAnySource: true carries a reason), and positive limits.
*/}}
{{- define "incoming-gate.validateProxy" -}}
{{- $root := index . 0 }}
{{- $t := index . 1 }}
{{- $n := toString $t.name }}
{{- $ing := printf "%s-%s" (include "incoming-gate.fullname" $root) $n }}
{{- if gt (len $ing) 63 }}
{{- fail (printf "target %q: its Ingress name %q is longer than 63 characters — shorten the release or the target name" $n $ing) }}
{{- end }}
{{- if has $n (list "github" "graph") }}
{{- fail (printf "target %q: a proxy target cannot be named like the webhook prefix /%s/" $n $n) }}
{{- end }}
{{- if $t.url }}
{{- fail (printf "target %q: a proxy target names its receiver in upstream, not url" $n) }}
{{- end }}
{{- if not (regexMatch "^https://[a-z0-9]([-a-z0-9.]*[a-z0-9])?(:[0-9]{1,5})?/?$" (toString $t.upstream)) }}
{{- fail (printf "target %q: upstream %q must be https://<lower-case host>[:port] on the network, with no path" $n (toString $t.upstream)) }}
{{- end }}
{{- $port := regexFind ":[0-9]+/?$" (toString $t.upstream) | trimPrefix ":" | trimSuffix "/" }}
{{- if and $port (or (gt (atoi $port) 65535) (lt (atoi $port) 1)) }}
{{- fail (printf "target %q: upstream %q has no valid port (1-65535)" $n (toString $t.upstream)) }}
{{- end }}
{{- if contains (printf "//%s" $root.Values.host) (toString $t.upstream) }}
{{- fail (printf "target %q proxies to the gate's own public name" $n) }}
{{- end }}
{{- if not $t.routes }}
{{- fail (printf "target %q has no routes — a proxy target admits only an explicit {method, path} allowlist" $n) }}
{{- end }}
{{- range $r := $t.routes }}
{{- $m := toString $r.method }}
{{- $p := toString $r.path }}
{{- if not (has $m (list "GET" "HEAD" "POST" "PUT" "PATCH" "DELETE")) }}
{{- fail (printf "target %q: route method %q is not GET, HEAD, POST, PUT, PATCH or DELETE" $n $m) }}
{{- end }}
{{- if not (hasPrefix "/" $p) }}
{{- fail (printf "target %q: route path %q must start with '/'" $n $p) }}
{{- end }}
{{- if eq $p "/" }}
{{- fail (printf "target %q: route %s / admits every path — name the paths" $n $m) }}
{{- end }}
{{- if or (not (regexMatch "^(/[-A-Za-z0-9._~!$&'()*+,;=:@]+)+/?$" $p)) (regexMatch "(^|/)\\.\\.?(;[^/]*)?(/|$)" $p) }}
{{- fail (printf "target %q: route path %q is not a normalised path (no '..', '.', '..;x', '//', '%%', '\\', spaces)" $n $p) }}
{{- end }}
{{- end }}
{{- $mode := toString (default "off" $t.requireGitHubOidc) }}
{{- if not (has $mode (list "off" "log" "enforce")) }}
{{- fail (printf "target %q: requireGitHubOidc %q is not off, log or enforce" $n $mode) }}
{{- end }}
{{- if ne $mode "off" }}
{{- if not $t.oidcAudiences }}
{{- fail (printf "target %q: requireGitHubOidc %s needs oidcAudiences — the audiences callers mint their GitHub Actions tokens for" $n $mode) }}
{{- end }}
{{- if not (or $t.oidcOwners $t.oidcOwnerIds) }}
{{- fail (printf "target %q: requireGitHubOidc %s needs oidcOwners or oidcOwnerIds — whose workflows may call" $n $mode) }}
{{- end }}
{{- end }}
{{- if $t.oidcAllow }}
{{- if eq $mode "off" }}
{{- fail (printf "target %q: oidcAllow needs requireGitHubOidc log or enforce — with off every caller is admitted already" $n) }}
{{- end }}
{{- $an := dict }}
{{- range $a := $t.oidcAllow }}
{{- $nm := toString $a.name }}
{{- if or (not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $nm)) (hasKey $an $nm) }}
{{- fail (printf "target %q: oidcAllow name %q is not a lower-case DNS label, or is declared twice" $n $nm) }}
{{- end }}
{{- $_ := set $an $nm true }}
{{- $sig := and $a.signature $a.signature.secrets }}
{{- if eq (not $sig) (not $a.sources) }}
{{- fail (printf "target %q: oidcAllow %q names exactly one of signature.secrets (a signature) or sources (an address)" $n $nm) }}
{{- end }}
{{- if $sig }}
{{- range $s := $a.signature.secrets }}
{{- if not (regexMatch "^[0-9A-Za-z-]{1,127}$" (toString $s)) }}
{{- fail (printf "target %q: oidcAllow %q: secret %q is not a vault object name" $n $nm (toString $s)) }}
{{- end }}
{{- end }}
{{- end }}
{{- range $c := $a.sources }}
{{- include "incoming-gate.validateCidr" (list (printf "target %q oidcAllow %q sources" $n $nm) (toString $c)) }}
{{- end }}
{{- end }}
{{- end }}
{{- range $a := $t.oidcAudiences }}
{{- if not (regexMatch "^https://[^/\\s]+" (toString $a)) }}
{{- fail (printf "target %q: oidc audience %q must be an https URL" $n (toString $a)) }}
{{- end }}
{{- end }}
{{- $rl := include "incoming-gate.proxyRateLimit" (list $root $t) | fromJson }}
{{- range $k := list "rps" "burstMultiplier" "connections" }}
{{- if lt (int64 (index $rl $k)) 1 }}
{{- fail (printf "target %q: rateLimit.%s must be a positive whole number (proxyRateLimit holds the default)" $n $k) }}
{{- end }}
{{- end }}
{{- if $t.allowAnySource }}
{{- if not (regexMatch "[A-Za-z]" (toString (default "" $t.reason))) }}
{{- fail (printf "target %q: allowAnySource needs a reason — say why the address check is not wanted (the receiver authenticates every route)" $n) }}
{{- end }}
{{- else }}
{{- if not $t.sourceRanges }}
{{- fail (printf "target %q has no sourceRanges — name the CIDRs its callers come from, or set allowAnySource: true with a reason" $n) }}
{{- end }}
{{- range $r := $t.sourceRanges }}
{{- include "incoming-gate.validateCidr" (list (printf "targets[%s].sourceRanges (set allowAnySource: true with a reason to admit any source)" $n) (toString $r)) }}
{{- end }}
{{- end }}
{{- range $k := list "maxBodyBytes" "maxResponseBytes" "timeoutSeconds" "maxConcurrent" }}
{{- if hasKey $t $k }}
{{- $v := index $t $k }}
{{- if not (or (kindIs "float64" $v) (kindIs "int64" $v) (kindIs "int" $v)) }}
{{- fail (printf "target %q: %s %v must be a positive whole number" $n $k $v) }}
{{- end }}
{{- if or (le (float64 $v) 0.0) (ne (float64 (int64 $v)) (float64 $v)) }}
{{- fail (printf "target %q: %s %v must be a positive whole number" $n $k (index $t $k)) }}
{{- end }}
{{- end }}
{{- end }}
{{- end -}}
