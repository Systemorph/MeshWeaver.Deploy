#!/usr/bin/env python3
"""Assert the observability values produce a configuration the components actually read.

Driven by check-observability-values.sh (see that file for why this exists). Configuration checks
cover the components' different failure modes:

  RENDER   every `<component>.config.<KEY>` a values file sets must arrive, unaltered, in that
           component's rendered configuration. This is the check that matters for PROMTAIL, whose
           chart builds its config from named fields and silently drops anything else.

  BINARY   the rendered Loki configuration is handed to `loki -verify-config`. This is the check
           that matters for LOKI, whose chart merges `loki.config` into its defaults VERBATIM —
           so the render check is vacuous there (a typo'd `ingestor:` reaches the render intact
           and would pass). Only the binary knows that `ingestor` is not a field. Measured
           2026-09-09: the render check passes that typo, the binary rejects it with
           `field ingestor not found in type loki.ConfigWrapper`.

  STORAGE  Prometheus's actual CLI retention flags must match the declared budget, and its TSDB
           mount must resolve to a rendered PVC with at least 20% space outside that budget.

Reports EVERY finding, never just the first, so one run tells you the whole story.

Exit 0 = every leaf examined arrives unaltered AND the rendered Loki config is valid.
Exit 1 = an orphaned/altered key, an invalid config, or too little examined to report a pass.
"""
import base64
from decimal import Decimal
import os
import re
import subprocess
import sys

import yaml

# Where each chart component's rendered configuration actually lands, and which check is
# AUTHORITATIVE for it. Both are Secrets in loki-stack and they differ in encoding — `loki` uses
# base64 `data`, `promtail` uses `stringData` — the kind of detail a hand-written check gets wrong
# once and then reports a false pass forever. Resolved by kind+name, never by position.
#
# `verbatim_config` records that the chart merges the component's `config:` through untouched. For
# such a component the render check CANNOT fail on an unknown key, and saying so here is what stops
# the next reader treating its green as coverage it is not.
COMPONENT_DOCS = {
    "loki": {"kind": "Secret", "name": "loki", "key": "loki.yaml", "verbatim_config": True},
    "promtail": {"kind": "Secret", "name": "loki-promtail", "key": "promtail.yaml",
                 "verbatim_config": False},
}

# Below this, a "pass" is not evidence. The values file sets the ingester WAL (3 leaves), the
# compactor's retention switch and the retention period — so a run that examines fewer than five
# leaves has lost sight of its subject and must say so rather than render a tick.
MIN_LEAVES = 5


def merged_values(current, overlay):
    """Apply Helm's mapping overlays for the declared settings we compare."""
    result = dict(current)
    for key, value in overlay.items():
        result[key] = (merged_values(result[key], value)
                       if isinstance(value, dict) and isinstance(result.get(key), dict)
                       else value)
    return result


def storage_bytes(value, *, prometheus=False):
    """Prometheus Base2Bytes (GB/GiB) and Kubernetes storage quantities (Gi/G)."""
    units = ({'B': 1, **{f'{unit}{suffix}': 1024 ** power
                         for power, unit in enumerate('KMGTPE', 1)
                         for suffix in ('B', 'iB')}} if prometheus else
             {'': 1, **{f'{unit}i': 1024 ** power for power, unit in enumerate('KMGTPE', 1)},
              **{unit: 1000 ** power for power, unit in enumerate('KMGTPE', 1)}})
    match = re.fullmatch(r'(\d+(?:\.\d+)?)([A-Za-z]*)', str(value))
    if not match or match[2] not in units:
        raise ValueError(f'unsupported storage quantity {value!r}')
    parsed = Decimal(match[1]) * units[match[2]]
    # Base2Bytes truncates its parsed value to an integer byte count. In particular,
    # 0.5B becomes 0 (unlimited), not a positive storage budget.
    return int(parsed) if prometheus else parsed


def verify_prometheus_storage(documents, values):
    """Follow the actual TSDB mount to its PVC and bound retained bytes below capacity.

    Prometheus retention is a CLI flag, not a `.config` leaf. loki-stack accepts
    `server.retentionSize` without rendering it, so inspect the real arguments.
    """
    findings = []
    deployments = [d for d in documents if d.get('kind') == 'Deployment'
                   and d.get('metadata', {}).get('name') == 'loki-prometheus-server']
    if len(deployments) != 1:
        return ['expected one Deployment/loki-prometheus-server; the metric storage was not checked']
    pod = deployments[0].get('spec', {}).get('template', {}).get('spec', {})
    containers = [c for c in pod.get('containers', []) if c.get('name') == 'prometheus-server']
    if len(containers) != 1:
        return ['the Prometheus workload has no unique prometheus-server container']
    container = containers[0]
    args = container.get('args', [])

    def flag(name):
        found = [arg.split('=', 1)[1] for arg in args if arg.startswith(f'--{name}=')]
        if len(found) != 1:
            findings.append(f'Prometheus must render exactly one --{name}= value')
            return None
        return found[0]

    size = flag('storage.tsdb.retention.size')
    duration = flag('storage.tsdb.retention.time')
    path = flag('storage.tsdb.path')
    declared = values.get('prometheus', {}).get('server', {})
    expected_size = declared.get('extraArgs', {}).get('storage.tsdb.retention.size')
    if expected_size is None:
        findings.append('declare prometheus.server.extraArgs.storage.tsdb.retention.size explicitly')
    elif size != str(expected_size):
        findings.append('rendered Prometheus retention.size does not match the declared extraArgs value')
    if duration != str(declared.get('retention', '')):
        findings.append('rendered Prometheus retention.time does not match the declared retention')

    if not path or not path.startswith('/'):
        findings.append('Prometheus storage.tsdb.path must be an absolute path')
    mounts = [m for m in container.get('volumeMounts', [])
              if path and path.startswith('/')
              and str(m.get('mountPath', '')).rstrip('/') == path.rstrip('/')]
    volumes = [v for v in pod.get('volumes', [])
               if len(mounts) == 1 and v.get('name') == mounts[0].get('name')]
    claim = (volumes[0].get('persistentVolumeClaim', {}).get('claimName')
             if len(volumes) == 1 else None)
    pvcs = [d for d in documents if d.get('kind') == 'PersistentVolumeClaim'
            and claim and d.get('metadata', {}).get('name') == claim]
    if len(pvcs) != 1:
        return findings + ['the Prometheus TSDB path must resolve to one rendered PVC with known capacity']
    capacity = pvcs[0].get('spec', {}).get('resources', {}).get('requests', {}).get('storage')
    if str(capacity) != str(declared.get('persistentVolume', {}).get('size', '')):
        findings.append('rendered Prometheus PVC capacity does not match the declared persistentVolume.size')
    try:
        retained = storage_bytes(size, prometheus=True)
        available = storage_bytes(capacity)
        if retained <= 0 or available <= 0:
            findings.append('Prometheus retention.size and PVC capacity must both be positive')
        elif retained * 5 > available * 4:
            findings.append('Prometheus retention.size must be at most 80% of PVC capacity; reserve compaction space')
    except ValueError as error:
        findings.append(str(error))
    return findings


def verify_alert_rules(documents, values):
    """Every alert the values declare must arrive in the rendered Prometheus rule file, unaltered.

    `prometheus.serverFiles` is merged by the prometheus subchart, so an alert that is mis-nested,
    dropped by a chart bump or overridden reads as declared while watching nothing — the shape of
    2026-09-01, when the live Prometheus answered `rule groups: 0` for rules merged a week earlier.
    Compared by alert name: expr, for and severity must render exactly as declared.
    """
    declared_file = (values.get('prometheus', {}).get('serverFiles', {}) or {}).get('alerting_rules.yml')
    if not declared_file:
        return []
    def by_name(rule_file, side):
        """Alerts keyed by name; a name that appears twice is a finding, never last-wins."""
        found, dupes = {}, []
        for group in (rule_file or {}).get('groups', []) or []:
            for rule in group.get('rules', []) or []:
                if 'alert' in rule:
                    if rule['alert'] in found:
                        dupes.append(f'alert `{rule["alert"]}` appears more than once in the {side} rule file')
                    found[rule['alert']] = rule
        return found, dupes

    declared, findings = by_name(declared_file, 'declared')
    if not declared:
        return ['prometheus.serverFiles.alerting_rules.yml declares no alert at all']
    maps = [d for d in documents if d.get('kind') == 'ConfigMap'
            and d.get('metadata', {}).get('name') == 'loki-prometheus-server']
    if len(maps) != 1 or 'alerting_rules.yml' not in (maps[0].get('data') or {}):
        return findings + [f'{len(declared)} alert(s) are declared, but the render holds {len(maps)} '
                           f'ConfigMap/loki-prometheus-server (expected exactly one carrying '
                           f'`alerting_rules.yml`) — none of them is verified armed']
    rendered, dupes = by_name(yaml.safe_load(maps[0]['data']['alerting_rules.yml']), 'rendered')
    findings += dupes
    for name, rule in sorted(declared.items()):
        if name not in rendered:
            findings.append(f'alert `{name}` is declared but absent from the rendered rule file')
            continue
        for key in ('expr', 'for'):
            if str(rendered[name].get(key, '')).strip() != str(rule.get(key, '')).strip():
                findings.append(f'alert `{name}`: `{key}` renders differently from what is declared')
        if (rendered[name].get('labels') or {}).get('severity') != (rule.get('labels') or {}).get('severity'):
            findings.append(f'alert `{name}`: severity renders differently from what is declared')
    return findings


def leaves(node, prefix=()):
    """Every scalar leaf under a mapping, as (path tuple, value)."""
    if isinstance(node, dict):
        for key, value in node.items():
            yield from leaves(value, prefix + (str(key),))
    elif isinstance(node, list):
        # A list is compared whole: order and content both matter, and half a list reaching the
        # render is not a partial pass.
        yield prefix, node
    else:
        yield prefix, node


def dig(node, path):
    """Follow `path` through the rendered config; returns (found, value)."""
    for segment in path:
        if not isinstance(node, dict) or segment not in node:
            return False, None
        node = node[segment]
    return True, node


def run(command, stdin=None):
    return subprocess.run(command, input=stdin, capture_output=True, text=True)


def render(chart, version, values_paths):
    command = ["helm", "template", "loki", chart, "--namespace", "monitoring"]
    if version:
        command += ["--version", version]
    for path in values_paths:
        command += ["-f", path]
    result = run(command)
    if result.returncode != 0:
        print(f"::error::`{' '.join(command)}` failed — the chart could not be rendered, so NOTHING "
              f"was checked. This is a failure, not a skip.\n{result.stderr.strip()}")
        sys.exit(1)
    return result.stdout


def loki_app_version(chart, version):
    """The image tag whose binary must accept the config — taken from the PINNED chart, never
    hard-coded, so a chart bump moves the validator with the thing it validates."""
    result = run(["helm", "show", "chart", chart] + (["--version", version] if version else []))
    if result.returncode != 0:
        print(f"::error::`helm show chart {chart}` failed — cannot determine which Loki binary to "
              f"validate against, so the binary check would silently not happen.\n{result.stderr.strip()}")
        sys.exit(1)
    metadata = yaml.safe_load(result.stdout) or {}
    app_version = str(metadata.get("appVersion") or "").lstrip("v")
    if not app_version:
        print(f"::error::the pinned chart declares no appVersion — cannot pick a Loki image, and a "
              f"guessed tag would validate against a binary the cluster never runs.")
        sys.exit(1)
    return app_version


def loki_image(app_version):
    """`grafana/loki:<appVersion>` — on a GitHub runner from the fleet's digest-pinned GHCR mirror,
    never anonymously from Docker Hub (Doc/Architecture/DockerHubInCi): the hosted pool's shared
    egress IP spends the anonymous limit. A chart bump to an appVersion the mirror does not declare
    is RED here, naming the list to extend — never a silent fall back to docker.io. On a laptop
    the Docker Hub name is used as written."""
    name = f"grafana/loki:{app_version}"
    if os.environ.get("GITHUB_ACTIONS") != "true":
        return name
    # The resolver and its list are the PLATFORM's (they left nowhere: images the platform builds
    # read them too), so CI hands this script a declared platform checkout. No fallback.
    platform = os.environ.get("MW_PLATFORM_ROOT", "").strip()
    if not platform:
        print("::error::MW_PLATFORM_ROOT is not set — the Docker Hub mirror resolver "
              "(.github/scripts/dockerhub-mirror.sh) is the platform's; point it at a "
              "Systemorph/MeshWeaver checkout. This is a failure, not a skip.")
        sys.exit(1)
    mirror = os.path.join(platform, ".github", "scripts", "dockerhub-mirror.sh")
    result = run(["bash", mirror, "ref", name])
    if result.returncode != 0:
        print(result.stderr.strip())
        print(f"::error::the pinned chart's Loki ({name}) is not on the Docker Hub mirror, so the binary "
              f"check cannot run. This is a failure, not a skip.")
        sys.exit(1)
    return result.stdout.strip()


def verify_with_binary(config_text, app_version):
    """Hand the rendered config to the real Loki binary. Piped over stdin rather than bind-mounted:
    a mount depends on the host sharing the path with the container runtime (it does not, on a
    default macOS Docker Desktop), and a check that only runs on CI's filesystem is a check nobody
    can reproduce while fixing it."""
    image = loki_image(app_version)
    result = run(
        ["docker", "run", "-i", "--rm", "--entrypoint", "sh", image,
         "-c", "cat > /tmp/rendered.yaml && exec loki -config.file=/tmp/rendered.yaml -verify-config"],
        stdin=config_text)
    output = (result.stdout + result.stderr).strip()
    if result.returncode != 0:
        return [f"the rendered Loki configuration is REJECTED by {image}:\n"
                + "\n".join(f"      {line}" for line in output.splitlines()[-6:])]
    if "config is valid" not in output:
        return [f"{image} exited 0 but never said `config is valid` — the validator did not run, "
                f"so nothing was verified. Output:\n"
                + "\n".join(f"      {line}" for line in output.splitlines()[-6:])]
    return []


# Deploy#688: Loki's gRPC server refuses any internal message over its limit (default 4194304
# bytes) in BOTH directions -- live loki-0, 2026-12-17: `grpc: received message larger than max
# (23199056 vs. 4194304)` (querier -> frontend) and `trying to send message larger than max
# (8283584 vs. 4194304)` on /logproto.Querier/Query, retried five times, then a 500 to the client.
# `-verify-config` cannot see that; only asking the binary for a large answer can. The probe runs
# the pinned image on the RENDERED config, pushes PROBE_LINE_COUNT lines of ~2 KiB (about 6 MiB)
# and requires query_range to return every one of them. Every line carries the SAME second
# (distinct nanoseconds), so the query frontend's split by time interval, whose boundaries are
# whole seconds, can never cut the answer into parts below the limit: each run asks for one
# message over 4 MiB. Every wget has a read timeout (-T) because a refused answer never reaches
# the frontend, which then waits; busybox's default of 900 s would outlast the job's 20-minute
# cap and cancel the run instead of printing Loki's own `larger than max` line.
PROBE_LINE_COUNT = 3000
MESSAGE_PROBE = r'''cat > /tmp/r.yaml
loki -config.file=/tmp/r.yaml >/tmp/loki.log 2>&1 &
i=0
until wget -q -T 5 -O- http://127.0.0.1:3100/ready 2>/dev/null | grep -q ready; do
  i=$((i+1)); [ $i -gt 120 ] && { echo PROBE_NOT_READY; tail -n 20 /tmp/loki.log; exit 0; }
  sleep 1
done
echo PROBE_READY
now=$(date +%s)
for c in 0 1 2; do
  awk -v now=$now -v c=$c 'BEGIN{pad=sprintf("%2000s","");gsub(/ /,"x",pad);printf "{\"streams\":[{\"stream\":{\"job\":\"probe\"},\"values\":[";for(i=0;i<1000;i++){n=c*1000+i;printf "%s[\"%d%09d\",\"probe-line-%d %s\"]",(i?",":""),now-60,n,n,pad};printf "]}]}"}' > /tmp/p.json
  wget -q -T 30 -O- --header 'Content-Type: application/json' --post-file=/tmp/p.json http://127.0.0.1:3100/loki/api/v1/push || echo PROBE_PUSH_FAILED
  sleep 1
done
sleep 2
wget -q -T 60 -O /tmp/q.json "http://127.0.0.1:3100/loki/api/v1/query_range?query=%7Bjob%3D%22probe%22%7D&limit=5000&start=$(( (now-120)*1000000000 ))&end=$(( (now+60)*1000000000 ))" || { echo PROBE_QUERY_FAILED; grep -i 'larger than max' /tmp/loki.log | tail -n 3; }
echo PROBE_LINES=$(grep -o 'probe-line-' /tmp/q.json 2>/dev/null | wc -l)
echo PROBE_REFUSALS=$(grep -ci 'larger than max' /tmp/loki.log)
'''


def verify_message_limit(config_text, app_version):
    """Ask Loki, running on the rendered config, for one answer larger than 4 MiB (Deploy#688)."""
    image = loki_image(app_version)
    result = run(
        ["docker", "run", "-i", "--rm", "--user", "0", "--label", "probe-message-limit",
         "--entrypoint", "sh", image, "-c", MESSAGE_PROBE],
        stdin=config_text)
    output = (result.stdout + result.stderr).strip()
    tail = "\n".join(f"      {line}" for line in output.splitlines()[-6:])
    if "PROBE_READY" not in output:
        return [f"the message-size probe could not start {image} on the rendered config, so "
                f"Loki's answer size was not checked. This is a failure, not a skip:\n" + tail]
    if "PROBE_PUSH_FAILED" in output:
        return [f"the message-size probe could not push its lines into {image}, so nothing was "
                f"ingested and Loki's answer size was not checked. This is a failure of the probe, "
                f"not evidence about the gRPC limit:\n" + tail]
    match = re.search(r"PROBE_LINES=\s*(\d+)", output)
    returned = int(match[1]) if match else 0
    refused = re.search(r"PROBE_REFUSALS=\s*[1-9]", output) is not None
    if returned != PROBE_LINE_COUNT and not refused:
        return [f"Loki on the rendered config returned {returned} of {PROBE_LINE_COUNT} lines and "
                f"logged no `larger than max` refusal, so this is not the gRPC message limit; "
                f"read the probe's log:\n" + tail]
    if returned != PROBE_LINE_COUNT:
        return [f"Loki on the rendered config returned {returned} of {PROBE_LINE_COUNT} lines of a "
                f"query_range whose answer exceeds 4 MiB -- it refuses answers over its gRPC message "
                f"limit (server.grpc_server_max_send_msg_size / grpc_server_max_recv_msg_size, "
                f"default 4194304; Deploy#688):\n" + tail]
    return []


GRPC_DEFAULT_MESSAGE_LIMIT = 4194304

def verify_message_limit_control(config_text, app_version):
    """NEGATIVE CONTROL of the probe (Deploy#688): the same rendered config with both server gRPC
    limits pinned to Loki's default MUST be refused. A probe that passes there could never fail,
    and its pass on the real config would prove nothing."""
    control = yaml.safe_load(config_text) or {}
    server = control.get("server") or {}
    control["server"] = server
    server["grpc_server_max_recv_msg_size"] = GRPC_DEFAULT_MESSAGE_LIMIT
    server["grpc_server_max_send_msg_size"] = GRPC_DEFAULT_MESSAGE_LIMIT
    image = loki_image(app_version)
    result = run(
        ["docker", "run", "-i", "--rm", "--user", "0", "--label", "probe-message-limit-control",
         "--entrypoint", "sh", image, "-c", MESSAGE_PROBE],
        stdin=yaml.safe_dump(control))
    output = (result.stdout + result.stderr).strip()
    tail = "\n".join(f"      {line}" for line in output.splitlines()[-6:])
    if "PROBE_READY" not in output or "PROBE_PUSH_FAILED" in output:
        return [f"the message-size probe's negative control could not run on {image}, so the "
                f"probe was not shown able to fail. This is a failure, not a skip:\n" + tail]
    if re.search(r"PROBE_REFUSALS=\s*[1-9]", output) is None:
        return [f"the message-size probe was NOT refused on the rendered config with both server "
                f"gRPC limits pinned to Loki's default {GRPC_DEFAULT_MESSAGE_LIMIT}, so it cannot "
                f"detect Deploy#688 and its pass on the real config proves nothing:\n" + tail]
    print(f"Negative control: at the default {GRPC_DEFAULT_MESSAGE_LIMIT} bytes Loki refused the "
          f"probe's answer:\n" + tail)
    return []

def main():
    chart, version, *values_paths = sys.argv[1:]
    if not values_paths:
        print("::error::no values file given — usage: check-observability-values.py CHART VERSION VALUES...")
        return 1

    manifest = render(chart, version, values_paths)
    documents = [d for d in yaml.safe_load_all(manifest) if d]
    if not documents:
        print(f"::error::`helm template {chart}` rendered NOTHING. Every key would look orphaned, "
              f"so this is a FAILURE rather than a report on evidence that was never gathered.")
        return 1

    rendered: dict[str, dict] = {}
    rendered_text: dict[str, str] = {}
    for component, where in COMPONENT_DOCS.items():
        for document in documents:
            if (document.get("kind") != where["kind"]
                    or document.get("metadata", {}).get("name") != where["name"]):
                continue
            data = document.get("data") or {}
            string_data = document.get("stringData") or {}
            if where["key"] in string_data:
                text = string_data[where["key"]]
            elif where["key"] in data:
                text = base64.b64decode(data[where["key"]]).decode()
            else:
                continue
            rendered_text[component] = text
            rendered[component] = yaml.safe_load(text) or {}
            break

    findings: list[str] = []
    examined = 0
    effective_values = {}

    for path in values_paths:
        with open(path) as handle:
            values = yaml.safe_load(handle) or {}
        effective_values = merged_values(effective_values, values)
        for component, section in values.items():
            if not isinstance(section, dict) or "config" not in section:
                continue
            if component not in COMPONENT_DOCS:
                findings.append(
                    f"{path}: `{component}.config` is set, but this check does not know where "
                    f"{component}'s rendered configuration lands. Add it to COMPONENT_DOCS — an "
                    f"unknown component must not pass silently.")
                continue
            where = COMPONENT_DOCS[component]
            if component not in rendered:
                findings.append(
                    f"{path}: `{component}.config` is set, but the render contains no "
                    f"{where['kind']}/{where['name']} carrying `{where['key']}`. Either the chart "
                    f"moved or the component is disabled — either way nothing was verified.")
                continue
            for key_path, expected in leaves(section["config"]):
                examined += 1
                found, actual = dig(rendered[component], key_path)
                dotted = ".".join(key_path)
                if not found:
                    findings.append(
                        f"{path}: `{component}.config.{dotted}` reaches NOTHING — the rendered "
                        f"{component} configuration has no `{dotted}`. helm accepts the key and "
                        f"reports success, so this reads as configured while being inert.")
                elif str(actual) != str(expected):
                    findings.append(
                        f"{path}: `{component}.config.{dotted}` is set to {expected!r} but renders "
                        f"as {actual!r} — the chart overrode it.")

    findings += verify_prometheus_storage(documents, effective_values)
    findings += verify_alert_rules(documents, effective_values)

    # The binary half. Unconditional: it does not ask whether anyone set `loki.config`, because the
    # defaults the chart supplies are just as capable of being invalid as anything we add.
    if "loki" not in rendered_text:
        findings.append(
            "the render contains no Secret/loki carrying `loki.yaml`, so the Loki configuration "
            "could not be validated against the binary at all.")
    else:
        app_version = loki_app_version(chart, version)
        findings += verify_with_binary(rendered_text["loki"], app_version)
        findings += verify_message_limit(rendered_text["loki"], app_version)
        findings += verify_message_limit_control(rendered_text["loki"], app_version)

    if findings:
        print(f"::error::{len(findings)} observability configuration finding(s):")
        for finding in findings:
            print(f"  - {finding}")
        return 1

    if examined < MIN_LEAVES:
        print(f"::error::only {examined} config leaf/leaves examined (minimum {MIN_LEAVES}). A pass "
              f"on this little is not evidence — the values file lost its `config` sections, or the "
              f"components were renamed.")
        return 1

    verbatim = sorted(c for c, w in COMPONENT_DOCS.items() if w["verbatim_config"] and c in rendered)
    print(f"Verified: {examined} config leaf/leaves reach the rendered configuration of "
          f"{', '.join(sorted(rendered))}, and the rendered Loki configuration is accepted by the "
          f"Loki binary itself (the check that carries {', '.join(verbatim)}, whose chart merges "
          f"`config` through verbatim). Prometheus retention matches its declared CLI settings "
          f"and uses at most 80% of its rendered PVC capacity; every declared alert renders as "
          f"declared.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
