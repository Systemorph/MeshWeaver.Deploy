#!/usr/bin/env bash
# The chart: nothing by default, the seven objects when enabled, the rendered shape that matters, and every
# refusal. Needs helm and python3 with PyYAML.   bash deploy/incoming-gate/test/chart/test-chart.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
c="$here/../../helm"
v="$here/ci-values.yaml"
err() { echo "::error::$*"; exit 1; }

off=$(helm template ig "$c")
[ -z "$(printf '%s' "$off" | grep -E '^kind:' || true)" ] || err "the chart rendered objects with enabled: false"
kinds=$(helm template ig "$c" -f "$v" | grep -E '^kind:' | sort | tr '\n' ' ')
[ "$kinds" = "kind: ConfigMap kind: Deployment kind: Ingress kind: NetworkPolicy kind: PersistentVolumeClaim kind: SecretProviderClass kind: Service " ] \
  || err "enabled chart rendered [$kinds]"
out=$(helm template ig "$c" -f "$v")
python3 - "$out" <<'PY'
import json, sys, yaml
docs = {d["kind"]: d for d in yaml.safe_load_all(sys.argv[1]) if d}
dep, ing, np, svc, spc, cm = (docs[k] for k in ("Deployment", "Ingress", "NetworkPolicy", "Service", "SecretProviderClass", "ConfigMap"))
pod = dep["spec"]["template"]["spec"]
ctr = pod["containers"][0]
assert ctr["image"] == "registry.example.com/incoming-gate@sha256:" + "0" * 64, ctr["image"]
assert dep["spec"]["replicas"] == 1 and dep["spec"]["strategy"]["type"] == "Recreate"
assert pod["automountServiceAccountToken"] is False
env = {e["name"]: e.get("value") for e in ctr["env"]}
assert not any("secret" in (val or "").lower() and "/var/run/secrets" not in (val or "") for val in env.values()), env
assert env["TS_AUTHKEY_FILE"] == "/var/run/secrets/incoming-gate/authkey", env
vols = {v["name"]: v for v in pod["volumes"]}
assert vols["data"]["persistentVolumeClaim"]["claimName"] == "ig-incoming-gate-data"
assert vols["secrets"]["csi"]["volumeAttributes"]["secretProviderClass"] == "ig-incoming-gate"
assert not any("secret" in v and v["name"] != "authkey" for v in pod["volumes"]), "a Kubernetes Secret volume besides the declared key"
# the public route: two prefixes, the allowlist, the body limit, the issuer, the public class
a = ing["metadata"]["annotations"]
assert a["nginx.ingress.kubernetes.io/whitelist-source-range"] == "192.0.2.0/24,2001:db8::/32", a
assert a["nginx.ingress.kubernetes.io/proxy-body-size"] == "25m"
assert a["cert-manager.io/cluster-issuer"] == "letsencrypt"
assert ing["spec"]["ingressClassName"] == "webapprouting.kubernetes.azure.com"
paths = [p["path"] for p in ing["spec"]["rules"][0]["http"]["paths"]]
assert paths == ["/github/", "/graph/"], paths
assert all(p["backend"]["service"]["port"]["name"] == "http" for p in ing["spec"]["rules"][0]["http"]["paths"])
# the status port is in no Service and admitted by no policy rule
assert [p["port"] for p in svc["spec"]["ports"]] == [8080], svc["spec"]["ports"]
rule = np["spec"]["ingress"]
assert len(rule) == 1 and rule[0]["ports"] == [{"port": "http", "protocol": "TCP"}], rule
assert rule[0]["from"] == [{"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "app-routing-system"}}}], rule
# the vault objects, by name, aliased to the files the config names
objs = yaml.safe_load(spc["spec"]["parameters"]["objects"])["array"]
objs = [yaml.safe_load(o) for o in objs]
aliases = {o["objectAlias"]: o["objectName"] for o in objs}
assert aliases == {"platform-builds.secret.0": "org-webhook-secret", "platform-builds.secret.1": "app-webhook-secret",
                   "app.secret.0": "app-webhook-secret", "mail.clientstate": "graph-mail-client-state",
                   "authkey": "incoming-gate-authkey"}, aliases
assert "secretObjects" not in spc["spec"]
cfg = json.loads(cm["data"]["config.json"])
files = set()
for t in cfg["targets"]:
    files.update(t.get("secretFiles", []))
    if "clientStateFile" in t:
        files.add(t["clientStateFile"])
assert files == {f"/var/run/secrets/incoming-gate/{a}" for a in aliases if a != "authkey"}, files
assert cfg["proxy"] == "127.0.0.1:1055" and cfg["hold"] is False
assert [t["repositories"] for t in cfg["targets"] if t["name"] == "app"] == [["acme/widgets"]]
print("chart: pinned by digest; one replica, Recreate, kept volume; two public prefixes behind the allowlist + 25m; "
      "status port in no Service and no policy rule; every secret a vault object mounted as the file the config names")
PY

# The declared key Secret instead of a vault object.
out=$(helm template ig "$c" -f "$v" --set network.authKey.keyVaultObject= --set network.authKey.existingSecret=hs-preauth-incoming-gate)
grep -q 'secretName: hs-preauth-incoming-gate' <<<"$out" || err "the declared key Secret is not mounted"
grep -q 'value: "/var/run/secrets/incoming-gate-key/authkey"' <<<"$out" || err "TS_AUTHKEY_FILE does not name the declared key's file"
grep -q 'objectAlias: authkey' <<<"$out" && err "the key is ALSO read from the vault"
# The hold from the values reaches the config.
helm template ig "$c" -f "$v" --set hold=true | grep -q '"hold": true' || err "hold: true does not reach the config"

# Each refusal must fail the render NAMING its reason (the second argument, a fixed string of the fail message),
# so a refusal cannot pass because some other value broke the render.
refuse() { local why="$1" says="$2"; shift 2
  local e
  if e=$(helm template ig "$c" "$@" 2>&1 >/dev/null); then err "rendered although $why"; fi
  grep -qF -- "$says" <<<"$e" || err "refused '$why', but not for that reason: $e"
  echo "refused: $why"; }
refuse "there are no targets" "targets is empty"                    -f "$v" --set 'targets=null'
refuse "a github target has no secret" "has no secret"           -f "$v" --set 'targets[0].name=a' --set 'targets[0].source=github' --set 'targets[0].url=https://control.net.example.com/x' --set 'targets[0].events={push}' --set 'targets[0].secrets=null'
refuse "a graph target has no clientState" "has no secret"       -f "$v" --set 'targets[0].name=m' --set 'targets[0].source=graph' --set 'targets[0].url=https://portal.net.example.com/x' --set 'targets[0].secrets=null' --set 'targets[0].events=null'
refuse "a github target admits no events" "admits no events"        -f "$v" --set 'targets[0].events=null'
refuse "a target url is not https" "must be https://"               -f "$v" --set 'targets[0].url=http://control.net.example.com/x'
refuse "a target delivers to the gate itself" "own public name"    -f "$v" --set 'targets[0].url=https://hooks.example.com/github/app'
refuse "a target name is not a DNS label" "is not a lower-case DNS label"        -f "$v" --set 'targets[0].name=Platform_Builds'
refuse "two targets share a name" "declared twice"                -f "$v" --set 'targets[1].name=platform-builds'
refuse "a target's source is unknown" "is not github or graph"            -f "$v" --set 'targets[0].source=gitlab'
refuse "a secret is not a vault object name" "is not a vault object name"     -f "$v" --set 'targets[0].secrets[0]=a/b'
refuse "the image has no digest" "is not an image digest"                 -f "$v" --set image.digest=
for d in "1.104.4-0000000" "sha256:abc" "latest" "sha256:$(printf 'A%.0s' {1..64})"; do
  refuse "image.digest is '$d', not a digest" "is not an image digest"    -f "$v" --set "image.digest=$d"
done
refuse "the repository carries a digest" "must not carry a digest"         -f "$v" --set "image.repository=registry.example.com/incoming-gate@sha256:$(printf '0%.0s' {1..64})"
refuse "image.tag is a moving tag" "is not an immutable"               -f "$v" --set image.tag=latest
refuse "there are no source ranges" "ingress.sourceRanges is required"              -f "$v" --set 'ingress.sourceRanges=null'
refuse "a source range is not a CIDR" "is not a CIDR"            -f "$v" --set 'ingress.sourceRanges[0]=github'
refuse "a source range is the whole internet" "admits the whole internet"    -f "$v" --set 'ingress.sourceRanges[0]=0.0.0.0/0'
refuse "an annotation overrides the allowlist" "the chart owns it"   -f "$v" --set 'ingress.annotations.nginx\.ingress\.kubernetes\.io/whitelist-source-range=0.0.0.0/0'
for h in "" "Hooks.Example.com" "hooks" "hooks.example.com." "-hooks.example.com" "hooks_1.example.com"; do
  refuse "host is '$h', not a lower-case DNS name" "must be a lower-case DNS name" -f "$v" --set "host=$h"
done
refuse "the ingress has no TLS source" "needs a TLS source"           -f "$v" --set ingress.clusterIssuer=
refuse "no vault is named" "keyVault.vaultName"                       -f "$v" --set keyVault.vaultName=
refuse "the login server is not https" "network.loginServer"           -f "$v" --set network.loginServer=http://hs.example.com
refuse "no pre-auth key source is named" "EXACTLY ONE"         -f "$v" --set network.authKey.keyVaultObject=
refuse "two pre-auth key sources are named" "EXACTLY ONE"      -f "$v" --set network.authKey.existingSecret=hs-preauth-incoming-gate
refuse "the policy admits any namespace" "networkPolicy.ingressNamespaces is required"         -f "$v" --set 'networkPolicy.ingressNamespaces=null'
echo "chart: nothing by default; enabled → $kinds; every refusal holds"
