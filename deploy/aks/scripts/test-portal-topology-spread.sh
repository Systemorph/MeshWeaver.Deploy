#!/usr/bin/env bash
#
# The portal's BOUNDED co-location (Systemorph/Memex#1296): the portal Deployment carries a hostname
# topologySpreadConstraint that caps how many pods of one release share a node, checked the only ways
# that can fail without a cluster:
#
#   1. it is THERE, on the portal Deployment, with maxSkew 1, whenUnsatisfiable DoNotSchedule (a
#      ScheduleAnyway constraint is a score, which is what the preferred anti-affinity already was);
#   2. nodeAffinityPolicy AND nodeTaintsPolicy are Honor — with taints ignored, a tainted node of another
#      pool counts as an empty domain and every pod after the first per node stays Pending;
#   3. its labelSelector SELECTS the portal's own pods (every matchLabel is on the pod template, with the
#      same value) and names the release — a selector that matches nothing constrains nothing, silently;
#   4. it holds for a second release name;
#   5. it renders only on Kubernetes >= 1.26 (NodeInclusionPolicy); on 1.25 there is none at all;
#   6. it renders only with a DECLARED portal.nodeSelector (MeshWeaver.Deploy#699): without one, every
#      untainted node of every pool is a domain, the small ones hold no portal pod, and the surge pod
#      may only go to a node too small for it — every roll of that instance stalls Pending. With no
#      selector the chart renders none (the preferred anti-affinity alone).
#   7. it counts only pods of the SAME revision (matchLabelKeys: pod-template-hash) from Kubernetes 1.27 on:
#      otherwise a surge pod is refused the only node with room because an old pod runs there. On 1.26 the
#      key is not rendered.
#
# NO SKIP-TRAPDOOR: helm, python3 and PyYAML are asserted; a render that yields no portal Deployment is RED.
set -uo pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SELF_DIR/../../.." && pwd)"
CHART="$REPO/deploy/helm"
fail=0
report() { echo "::error::$1"; fail=1; }
ok() { echo "✅ $1"; }

command -v helm >/dev/null 2>&1 || { echo "::error::helm is not on PATH"; exit 1; }
python3 -c "import yaml" >/dev/null 2>&1 || { echo "::error::python3 with PyYAML is required (pip install pyyaml)"; exit 1; }

ERR="$(mktemp)"; trap 'rm -f "$ERR"' EXIT
render() { local rel="$1"; shift; helm template "$rel" "$CHART" "$@" 2>"$ERR" || { cat "$ERR"; return 1; }; }

# Prints OK, or the first thing wrong.
INSPECT='
import sys, yaml
release = sys.argv[1]
docs = [d for d in yaml.safe_load_all(sys.stdin.read()) if isinstance(d, dict)]
portal = [d for d in docs if d.get("kind") == "Deployment" and (d.get("metadata") or {}).get("name") == "memex-portal-deployment"]
if len(portal) != 1:
    print("NOPORTAL" if not portal else "DUPLICATE-PORTAL x%d" % len(portal)); sys.exit(0)
tmpl = portal[0]["spec"]["template"]
labels = (tmpl.get("metadata") or {}).get("labels") or {}
spread = [c for c in (tmpl["spec"].get("topologySpreadConstraints") or []) if c.get("topologyKey") == "kubernetes.io/hostname"]
if len(spread) != 1:
    print("expected ONE hostname topologySpreadConstraint, found %d" % len(spread)); sys.exit(0)
c = spread[0]
if len(sys.argv) > 2 and sys.argv[2] == "break-selector":
    c.setdefault("labelSelector", {}).setdefault("matchLabels", {})["app.kubernetes.io/component"] = "not-the-portal"
if len(sys.argv) > 2 and sys.argv[2] == "break-taints":
    c["nodeTaintsPolicy"] = "Ignore"
want = {"maxSkew": 1, "whenUnsatisfiable": "DoNotSchedule", "nodeAffinityPolicy": "Honor", "nodeTaintsPolicy": "Honor"}
for k, v in want.items():
    if c.get(k) != v:
        print("%s is %r, expected %r" % (k, c.get(k), v)); sys.exit(0)
want_keys = None if len(sys.argv) > 2 and sys.argv[2] == "every-revision" else ["pod-template-hash"]
if len(sys.argv) > 2 and sys.argv[2] == "break-revision":
    c.pop("matchLabelKeys", None)
if c.get("matchLabelKeys") != want_keys:
    print("matchLabelKeys is %r, expected %r" % (c.get("matchLabelKeys"), want_keys)); sys.exit(0)
match = ((c.get("labelSelector") or {}).get("matchLabels")) or {}
if not match:
    print("the constraint has no matchLabels"); sys.exit(0)
for k, v in match.items():
    if labels.get(k) != v:
        print("matchLabel %s=%r is not on the portal pod template (%r) — the constraint selects nothing" % (k, v, labels.get(k))); sys.exit(0)
if match.get("app.kubernetes.io/instance") != release:
    print("the selector does not name the release %r: %r" % (release, match.get("app.kubernetes.io/instance"))); sys.exit(0)
print("OK")
'
check() {
  local what="$1" rel="$2"; shift 2
  local out got
  out="$(render "$rel" "$@")" || { report "$what: the chart does not render: $out"; return; }
  got="$(printf '%s' "$out" | python3 -c "$INSPECT" "$rel")"
  if [ "$got" = "OK" ]; then ok "$what"; else report "$what: $got"; fi
}

SEL=(--set portal.nodeSelector.workload=silos)
check "a declared portal.nodeSelector carries a hostname spread: maxSkew 1, DoNotSchedule, Honor/Honor, selecting the release's portal pods" t --kube-version 1.34.0 "${SEL[@]}"
check "a second release name is selected by its own name" other-release --kube-version 1.34.0 "${SEL[@]}"

# The version gate: on an API server without NodeInclusionPolicy (< 1.26) both Honor fields would be dropped
# and tainted nodes would count as empty domains, so the chart renders NO constraint there; from 1.26 on it does.
NONE='
import sys, yaml
docs = [d for d in yaml.safe_load_all(sys.stdin.read()) if isinstance(d, dict)]
p = [d for d in docs if d.get("kind") == "Deployment" and (d.get("metadata") or {}).get("name") == "memex-portal-deployment"]
print("NOPORTAL" if len(p) != 1 else ("ABSENT" if "topologySpreadConstraints" not in p[0]["spec"]["template"]["spec"] else "PRESENT"))
'
# #699: no declared portal.nodeSelector → no constraint (it would count every untainted node of every pool
# as a domain and keep the surge pod Pending on an instance whose small nodes cannot host a portal).
out="$(render t)" || report "the chart does not render with the defaults"
got="$(printf '%s' "$out" | python3 -c "$NONE")"
[ "$got" = "ABSENT" ] && ok "no portal.nodeSelector: no topology spread rendered (the preferred anti-affinity alone)" || report "no portal.nodeSelector: expected no topologySpreadConstraints, got $got"
out="$(render t --set-json 'portal.nodeSelector={}')" || report "the chart does not render with an empty portal.nodeSelector"
got="$(printf '%s' "$out" | python3 -c "$NONE")"
[ "$got" = "ABSENT" ] && ok "an empty portal.nodeSelector: no topology spread rendered" || report "an empty portal.nodeSelector: expected no topologySpreadConstraints, got $got"

out="$(render t --kube-version 1.25.9 "${SEL[@]}")" || report "the chart does not render on 1.25"
got="$(printf '%s' "$out" | python3 -c "$NONE")"
[ "$got" = "ABSENT" ] && ok "Kubernetes 1.25: no topology spread rendered (the preferred anti-affinity alone)" || report "Kubernetes 1.25: expected no topologySpreadConstraints, got $got"
out="$(render t --kube-version 1.26.0 "${SEL[@]}")" || report "the chart does not render on 1.26"
got="$(printf '%s' "$out" | python3 -c "$INSPECT" t every-revision)"
[ "$got" = "OK" ] && ok "Kubernetes 1.26: the spread renders, without matchLabelKeys" || report "Kubernetes 1.26: $got"
check "Kubernetes 1.27: the spread counts one revision" t --kube-version 1.27.0 "${SEL[@]}"
check "Kubernetes 1.34 (the AKS pools' orchestratorVersion): the spread renders" t --kube-version 1.34.0 "${SEL[@]}"

# NEGATIVE CONTROLS: the inspection must go red on a constraint that selects nothing, and on taints ignored.
base="$(render t --kube-version 1.34.0 "${SEL[@]}")" || report "the chart does not render for the negative controls"
for brk in break-selector break-taints break-revision; do
  got="$(printf '%s' "$base" | python3 -c "$INSPECT" t "$brk")"
  if [ "$got" = "OK" ]; then report "negative control $brk: still read OK — the inspection proves nothing"
  else ok "negative control $brk is red ($got)"; fi
done

exit "$fail"
