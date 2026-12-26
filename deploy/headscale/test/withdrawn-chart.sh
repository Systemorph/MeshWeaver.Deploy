#!/usr/bin/env bash
# The chart's render of WITHDRAWN pre-auth keys (values `preauthKeys.withdrawn`): the sidecar may get and delete exactly
# the withdrawn Secrets, never a Secret it was not named, and nothing of it renders while the list is empty.
# Needs helm and python3 with PyYAML.   withdrawn-chart.sh [chart dir]
set -euo pipefail
chart="${1:-$(cd "$(dirname "$0")/.." && pwd)/helm}"
err() { echo "::error::$*"; exit 1; }
base=(--set enabled=true --set image.repository=registry.example.com/headscale --set image.tag=0.29.9-0000000
      --set host=headscale.example.com --set ingress.className=nginx --set ingress.clusterIssuer=letsencrypt
      --set dns.baseDomain=tailnet.internal)
image=(--set preauthKeys.image.repository=registry.example.com/headscale-keys)
keys=("${image[@]}" --set preauthKeys.enabled=true --set 'preauthKeys.keys[0].name=bridge' --set 'preauthKeys.keys[0].user=u')
gone=(--set 'preauthKeys.withdrawn[0]=mac')
render() { helm template hs "$chart" "${base[@]}" "$@"; }

check() { # check <declared names, comma separated> <withdrawn names> <render>
  python3 - "$@" <<'PY'
import json, sys, yaml
declared, withdrawn = (["hs-headscale-preauth-" + n for n in a.split(",") if n] for a in sys.argv[1:3])
docs = [d for d in yaml.safe_load_all(sys.argv[3]) if d]
def of(kind): return [d for d in docs if d["kind"] == kind]
pod = of("Deployment")[0]["spec"]["template"]["spec"]
names = {c["name"] for c in pod["containers"]}
if not declared and not withdrawn:
    assert not (of("Role") or of("RoleBinding") or of("ServiceAccount") or of("Secret")), "keys objects rendered with nothing declared or withdrawn"
    assert names == {"headscale"} and pod["serviceAccountName"] == "default", (names, pod["serviceAccountName"])
    sys.exit()
want = []
if declared: want.append((["get", "patch", "update"], declared))
if withdrawn: want.append((["delete", "get"], withdrawn))
(role,) = of("Role")
for r in role["rules"]:
    # An empty or missing resourceNames is a grant on EVERY Secret of the namespace.
    assert r.get("resourceNames"), f"a rule names no Secret: {r}"
    assert r["apiGroups"] == [""] and r["resources"] == ["secrets"], r
got = [(sorted(r["verbs"]), r["resourceNames"]) for r in role["rules"]]
assert got == want, f"the keys Role grants {got}, expected {want}"
assert names == {"headscale", "keys"} and pod["serviceAccountName"] == pod["serviceAccount"] == "hs-headscale-keys", (names, pod["serviceAccountName"])
(binding,), (account,) = of("RoleBinding"), of("ServiceAccount")
assert binding["roleRef"]["name"] == role["metadata"]["name"] and [s["name"] for s in binding["subjects"]] == [account["metadata"]["name"]] == ["hs-headscale-keys"]
# A withdrawn Secret must not be rendered: helm would create it again after the sidecar deleted it.
assert [s["metadata"]["name"] for s in of("Secret")] == declared, f"rendered Secrets: {[s['metadata']['name'] for s in of('Secret')]}"
(cm,) = [c for c in of("ConfigMap") if "keys.json" in c["data"]]
assert [k["secret"] for k in json.loads(cm["data"]["keys.json"])] == declared, cm["data"]["keys.json"]
assert [k["secret"] for k in json.loads(cm["data"]["withdrawn.json"])] == withdrawn, cm["data"]["withdrawn.json"]
PY
}
check "" "" "$(render)"                                       || err "nothing declared, nothing withdrawn"
check bridge "" "$(render "${keys[@]}")"                      || err "declared only"
check bridge mac "$(render "${keys[@]}" "${gone[@]}")"        || err "declared and withdrawn"
check "" mac,old "$(render "${image[@]}" "${gone[@]}" --set 'preauthKeys.withdrawn[1]=old')" || err "withdrawn only, preauthKeys.enabled false"
check "" mac "$(render "${image[@]}" --set preauthKeys.enabled=true "${gone[@]}")"           || err "the last declared key withdrawn"
# The feature is off, its declaration still in the values: nothing is declared, so the name may be withdrawn.
check "" bridge "$(render "${keys[@]}" --set preauthKeys.enabled=false --set 'preauthKeys.withdrawn[0]=bridge')" || err "withdrawn while switched off"

# The sidecar reads the list at the start of a pass; a changed list is a changed pod.
sum() { render "$@" | grep 'checksum/preauth-keys'; }
[ "$(sum "${keys[@]}")" != "$(sum "${keys[@]}" "${gone[@]}")" ] || err "withdrawing a key does not change the pod template"

refuse() { # refuse <why> <text of the refusal> <args>: refused, and by the validation it names
  local why="$1" text="$2" out; shift 2
  if out=$(render "$@" 2>&1); then err "rendered although $why"; fi
  grep -qF -- "$text" <<<"$out" || { echo "$out"; err "$why was refused, but not by its own check"; }
}
refuse "a key is both declared and withdrawn" "is both declared in keys and named in withdrawn" "${keys[@]}" --set 'preauthKeys.withdrawn[0]=bridge'
refuse "a key is withdrawn without the keys image" "required when preauthKeys.withdrawn names a key" "${gone[@]}"
refuse "a key is withdrawn twice" "is named twice" "${image[@]}" "${gone[@]}" --set 'preauthKeys.withdrawn[1]=mac'
refuse "a withdrawn name is not a DNS label" "is not a short lower-case DNS label" "${image[@]}" --set 'preauthKeys.withdrawn[0]=Bad_Name'
refuse "a withdrawn name is empty" "is not a short lower-case DNS label" "${image[@]}" --set 'preauthKeys.withdrawn[0]='
echo "withdrawn keys: get/delete on exactly the withdrawn Secrets, nothing while the list is empty, every refusal holds"
