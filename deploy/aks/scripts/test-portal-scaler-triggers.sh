#!/usr/bin/env bash
#
# What the portal autoscaler scales on (deploy/aks/README.md → "Scale on load, not on memory"):
#
#   1. the chart defaults and the AKS overlay render a cpu trigger and NO memory trigger;
#   2. a declared keda.memoryTarget renders the memory trigger with exactly that value;
#   3. a declared floor and ceiling render unchanged;
#   4. NEGATIVE CONTROL: a chart whose memory trigger ignores the switch is caught by check 1.
#
# NO SKIP-TRAPDOOR: helm, python3 and PyYAML are asserted; a render without the scaler is RED.
set -uo pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SELF_DIR/../../.." && pwd)"
CHART="$REPO/deploy/helm"
fail=0

command -v helm >/dev/null 2>&1 || { echo "::error::helm is not on PATH"; exit 1; }
python3 -c "import yaml" >/dev/null 2>&1 || { echo "::error::python3 with PyYAML is required (pip install pyyaml)"; exit 1; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

# scaler <chart> <helm args…> → "<min>-<max> <type>=<value> …", or NOSCALER.
scaler() {
  local chart="$1"; shift
  # Two replicas need a shared /data; the claim name is a placeholder.
  helm template t "$chart" --set persistence.data.claimName=data "$@" >"$WORK/out" 2>"$WORK/err" || { cat "$WORK/err"; return 1; }
  python3 - "$WORK/out" <<'PY'
import sys, yaml
found = [d["spec"] for d in yaml.safe_load_all(open(sys.argv[1]))
         if isinstance(d, dict) and d.get("kind") == "ScaledObject" and d["metadata"]["name"] == "memex-portal-scaler"]
if len(found) != 1:
    print("NOSCALER")
else:
    s = found[0]
    print(f'{s["minReplicaCount"]}-{s["maxReplicaCount"]}', *(f'{t["type"]}={t["metadata"].get("value")}' for t in s["triggers"]))
PY
}

expect() {  # expect <what> <want> <got>
  if [ "$3" = "$2" ]; then echo "✅ $1: $3"; else echo "::error::$1: want '$2', got '$3'"; fail=1; fi
}

expect "defaults" "2-8 cpu=70" "$(scaler "$CHART" --set keda.enabled=true)"
expect "AKS overlay" "2-8 cpu=70" "$(scaler "$CHART" -f "$REPO/deploy/aks/values.aks.yaml")"
expect "declared memory target" "2-8 cpu=70 memory=150" "$(scaler "$CHART" --set keda.enabled=true --set keda.memoryTarget=150)"
expect "declared bounds" "3-3 cpu=70" "$(scaler "$CHART" --set keda.enabled=true --set keda.minReplicas=3 --set keda.maxReplicas=3)"

cp -R "$CHART" "$WORK/chart"
SO="$WORK/chart/templates/memex-portal/scaledobject.yaml"
sed 's/{{- if .Values.keda.memoryTarget }}/{{- if true }}/' "$SO" >"$WORK/so" && ! cmp -s "$SO" "$WORK/so" || { echo "::error::the negative control changed nothing"; exit 1; }
cp "$WORK/so" "$SO"
got="$(scaler "$WORK/chart" --set keda.enabled=true)"
if [ "$got" = "2-8 cpu=70 memory=0" ]; then echo "✅ negative control: an ignored switch is visible: $got"; else echo "::error::negative control: got '$got'"; fail=1; fi

exit "$fail"
