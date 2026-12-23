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

  MEMORY   the rendered prometheus-server container must carry the declared memory request and
           limit, with request <= limit. Without a limit its growth is NODE memory pressure on the
           shared system pool (2026-12-18), not an OOMKill of Prometheus alone.

  SCRAPE   the rendered scrape config must be BOUNDED (Deploy #735, Memex#1399): the API server and kubelet jobs keep only
           their read metrics, one retired ReplicaSet's pods are dropped, the cAdvisor job keeps only
           the metrics something reads (Hosting's samples and every cAdvisor name an alert rule
           uses) and drops the ones nothing reads; the cAdvisor and pod jobs take no target on a CI
           pool; and every job equals the chart's own default (a second render, with no values
           file) apart from exactly those amendments — the values must restate the whole list,
           so a job lost or mis-copied there is red here.

Reports EVERY finding, never just the first, so one run tells you the whole story.

Exit 0 = every leaf examined arrives unaltered AND the rendered Loki config is valid.
Exit 1 = an orphaned/altered key, an invalid config, or too little examined to report a pass.
"""
import base64
import posixpath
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
    elif posixpath.normpath(path) != (path.rstrip('/') or '/'):
        # `/data/../etc` starts with `/data/` and lands off the claim: compare normalized paths only.
        findings.append('Prometheus storage.tsdb.path must be a normalized path (no `..`, `.` or `//`)')
        path = None
    # The TSDB may sit AT a mount or in a directory BELOW it (`server.storagePath`, Memex#1399: a fresh
    # TSDB beside the one whose WAL cannot be replayed). The deepest mount holding the path is the one
    # the data lands on; `/database` is not under `/data`.
    def holds(mount_path):
        root = str(mount_path or '').rstrip('/')
        here = path.rstrip('/')
        return bool(root) and (here == root or here.startswith(root + '/'))
    holding = [m for m in container.get('volumeMounts', [])
               if path and path.startswith('/') and holds(m.get('mountPath'))]
    deepest = max((len(str(m.get('mountPath', '')).rstrip('/')) for m in holding), default=-1)
    mounts = [m for m in holding if len(str(m.get('mountPath', '')).rstrip('/')) == deepest]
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


def memory_bytes(value):
    """Kubernetes memory quantities (Ki/Mi/Gi…, K/M/G…, plain bytes)."""
    return storage_bytes(value)


def verify_prometheus_memory(documents, values):
    """The rendered prometheus-server container must be memory-BOUNDED as declared."""
    deployments = [d for d in documents if d.get('kind') == 'Deployment'
                   and d.get('metadata', {}).get('name') == 'loki-prometheus-server']
    if len(deployments) != 1:
        return []  # verify_prometheus_storage already reports the missing workload
    pod = deployments[0].get('spec', {}).get('template', {}).get('spec', {})
    containers = [c for c in pod.get('containers', []) if c.get('name') == 'prometheus-server']
    if len(containers) != 1:
        return []
    rendered = containers[0].get('resources') or {}
    declared = values.get('prometheus', {}).get('server', {}).get('resources') or {}
    findings = []
    for kind in ('requests', 'limits'):
        want = (declared.get(kind) or {}).get('memory')
        got = (rendered.get(kind) or {}).get('memory')
        if want is None:
            findings.append(f'declare prometheus.server.resources.{kind}.memory explicitly — an '
                            f'unbounded Prometheus turns its growth into node memory pressure')
        elif str(got) != str(want):
            findings.append(f'rendered Prometheus memory {kind} {got!r} does not match the '
                            f'declared prometheus.server.resources.{kind}.memory {want!r}')
    if findings:
        return findings
    try:
        if memory_bytes(rendered['requests']['memory']) > memory_bytes(rendered['limits']['memory']):
            findings.append('Prometheus memory request must not exceed its memory limit')
    except ValueError as error:
        findings.append(str(error))
    return findings


def verify_prometheus_placement(documents, values):
    """The rendered prometheus-server pod must be PLACED as declared: its nodeSelector and affinity.

    A placement that does not reach the pod spec (a mis-nested key, a chart that drops it) leaves
    Prometheus on whichever node the scheduler scores best — on 2026-12-19 that was a system node
    whose pod network was dead, and Prometheus sat ContainerCreating for days.
    """
    deployments = [d for d in documents if d.get('kind') == 'Deployment'
                   and d.get('metadata', {}).get('name') == 'loki-prometheus-server']
    if len(deployments) != 1:
        return []  # verify_prometheus_storage already reports the missing workload
    pod = deployments[0].get('spec', {}).get('template', {}).get('spec', {})
    declared = values.get('prometheus', {}).get('server', {})
    findings = []
    for key in ('nodeSelector', 'affinity'):
        want = declared.get(key) or {}
        got = pod.get(key) or {}
        if want != got:
            findings.append(f'rendered Prometheus {key} {got!r} does not match the declared '
                            f'prometheus.server.{key} {want!r}')
    if (declared.get('nodeSelector') or {}).get('agentpool') != 'system':
        findings.append('prometheus.server.nodeSelector must keep `agentpool: system` — observability '
                        'stays off the portal pool it observes')
    return findings


def verify_loki_placement(documents, values):
    """A declared Loki affinity must reach the StatefulSet's pod template (Memex#1399)."""
    want = (values.get('loki') or {}).get('affinity') or {}
    if not want:
        return []
    sets = [d for d in documents if d.get('kind') == 'StatefulSet'
            and d.get('metadata', {}).get('name') == 'loki']
    if len(sets) != 1:
        return [f'loki.affinity is declared, but the render holds {len(sets)} StatefulSet/loki '
                f'(expected exactly one) — the placement is not verified']
    got = sets[0].get('spec', {}).get('template', {}).get('spec', {}).get('affinity') or {}
    if got != want:
        return [f'rendered Loki affinity {got!r} does not match the declared loki.affinity {want!r}']
    return []


def verify_alert_rules(documents, values):
    """Every alert the values declare must arrive in the rendered Prometheus rule file, unaltered.

    `prometheus.serverFiles` is merged by the prometheus subchart, so an alert that is mis-nested,
    dropped by a chart bump or overridden reads as declared while watching nothing — the shape of
    2026-09-01, when the live Prometheus answered `rule groups: 0` for rules merged a week earlier.
    Compared by alert name: expr, for and severity must render exactly as declared.
    """
    declared_file = (values.get('prometheus', {}).get('serverFiles', {}) or {}).get('alerting_rules.yml')
    if not declared_file:
        # Deploy #720: an absent rule file is the same failure as one that holds no alert — the
        # stack would watch nothing — so it is a finding, never a silent pass on nothing examined.
        return ['prometheus.serverFiles.alerting_rules.yml is absent from the values — the stack '
                'would run with no alert at all, and there is nothing here to verify armed']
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


# 🚨 THE BOUNDED SCRAPE (Deploy #735). Prometheus's memory is its head series, and the chart's
# default cAdvisor job hands it every metric cAdvisor exports from every node, the CI pools'
# churning build pods included — on 2026-12-15..18 that grew to ~11 GB and took a system node down
# (Systemorph/Memex#1399). The keep-list and the CI-pool drops in values.observability.yaml bound it;
# this is what stops them silently disappearing, and what stops the keep-list starving a reader.
#
# The cAdvisor metrics something READS. A reader of a new one adds it here and to the keep-list in
# the same change. Every cAdvisor name an alert rule uses is required on top of these (read from
# the rendered rule file), so an alert can never be armed against a metric the scrape discards.
CADVISOR_READ = (
    # MeshWeaver.Plugins Hosting/InstanceAction/Source/ObservationQueries.cs (release + resource
    # samples) and the estate's Grafana dashboards:
    'container_memory_working_set_bytes',
    'container_cpu_usage_seconds_total',
    # ObservationQueries.cs, the node-pool capacity of a resource sample:
    'machine_cpu_cores',
    'machine_memory_bytes',
)
# cAdvisor names nothing reads, among the highest-cardinality ones (per interface, per device,
# per state). A keep-list that lets these through bounds nothing.
CADVISOR_UNREAD = (
    'container_network_receive_bytes_total',
    'container_fs_reads_bytes_total',
    'container_memory_rss',
    'container_tasks_state',
    'container_blkio_device_usage_total',
)
# The other jobs' ONE metric_relabel rule (Memex#1399), exactly as declared. Compared whole, so a rule
# that is widened, narrowed or lost is red.
RETIRED_PODS = r'monitoring;loki-prometheus-server-78cd68884f-.+'
JOB_RULES = {
    'kubernetes-apiservers': {'action': 'keep', 'source_labels': ['__name__'],
                              'regex': 'apiserver_requested_deprecated_apis'},
    'kubernetes-nodes': {'action': 'keep', 'source_labels': ['__name__'], 'regex': 'kubelet_volume_stats_.+'},
    'kubernetes-service-endpoints': {'action': 'drop', 'source_labels': ['namespace', 'pod'],
                                     'regex': RETIRED_PODS},
}
# The metric prefix an alert can only read through that job.
KEEP_JOB_PREFIX = {'kubernetes-apiservers': 'apiserver', 'kubernetes-nodes': 'kubelet'}
CI_POOLS = ('cibuildu24', 'cibuildv6', 'cidind')
CADVISOR_JOB = 'kubernetes-nodes-cadvisor'
# The jobs that must take no target on a CI pool, and the target each one discovers.
CI_FREE_JOBS = {
    CADVISOR_JOB: 'node',
    'kubernetes-pods': 'pod',
    'kubernetes-pods-slow': 'pod-slow',
}
# The only relabel rule the amendment adds to a job: a drop that tests ONE placement label for
# exactly the CI pools. Keyed by that label, the shape its regex has around the pool alternation.
CI_DROP_SHAPE = {
    '__meta_kubernetes_node_label_agentpool': r'([^()]*)',
    '__meta_kubernetes_pod_node_name': r'aks-\(([^()]*)\)-\.\+',
}


def relabel(labels, configs):
    """Prometheus relabelling of one label set; None when a keep/drop discards it.

    Only what decides SURVIVAL is modelled: keep, drop and replace (a replace can feed a later
    keep/drop). labelmap/labeldrop/labelkeep/hashmod cannot discard a set, so they are skipped.
    Regexes are fully anchored, as in Prometheus."""
    labels = dict(labels)
    for config in configs or []:
        action = config.get('action', 'replace')
        value = config.get('separator', ';').join(labels.get(s, '') for s in config.get('source_labels') or [])
        pattern = config.get('regex', '(.*)')
        # The chart writes `regex: true` unquoted: PyYAML reads a bool, Prometheus the string.
        regex = re.compile(str(pattern).lower() if isinstance(pattern, bool) else str(pattern))
        match = regex.fullmatch(value)
        if action == 'keep' and not match:
            return None
        if action == 'drop' and match:
            return None
        if action == 'replace' and match and config.get('target_label'):
            replacement = re.sub(r'\$\{?(\d+)\}?', r'\\g<\1>', str(config.get('replacement', '$1')))
            labels[config['target_label']] = match.expand(replacement)
    return labels


def sample_target(kind, pool):
    """A discovered target on a node of `pool`, carrying what the chart's relabelling reads."""
    node = f'aks-{pool}-12345678-vmss000000'
    if kind == 'node':
        return {'__address__': '10.0.0.4:10250', '__meta_kubernetes_node_name': node,
                '__meta_kubernetes_node_label_agentpool': pool}
    return {'__address__': '10.1.0.9:8080', '__meta_kubernetes_pod_node_name': node,
            '__meta_kubernetes_namespace': 'sample', '__meta_kubernetes_pod_name': 'sample-0',
            '__meta_kubernetes_pod_phase': 'Running',
            '__meta_kubernetes_pod_annotation_prometheus_io_port': '8080',
            '__meta_kubernetes_pod_ip': '10.1.0.9',
            ('__meta_kubernetes_pod_annotation_prometheus_io_scrape_slow' if kind == 'pod-slow'
             else '__meta_kubernetes_pod_annotation_prometheus_io_scrape'): 'true'}


def scrape_jobs(documents):
    """The rendered scrape_configs, or None when the render carries no prometheus.yml."""
    maps = [d for d in documents if d.get('kind') == 'ConfigMap'
            and d.get('metadata', {}).get('name') == 'loki-prometheus-server']
    if len(maps) != 1 or 'prometheus.yml' not in (maps[0].get('data') or {}):
        return None, maps
    return (yaml.safe_load(maps[0]['data']['prometheus.yml']) or {}).get('scrape_configs') or [], maps


def is_ci_pool_drop(rule):
    """Whether a relabel rule drops the CI pools and NOTHING else.

    The regex is read, not only the label: a drop on a placement label that names a further pool
    (or a wildcard) unsamples that pool, and no sample target can enumerate every pool name."""
    labels = rule.get('source_labels') or []
    if rule.get('action') != 'drop' or len(labels) != 1 or labels[0] not in CI_DROP_SHAPE:
        return False
    match = re.fullmatch(CI_DROP_SHAPE[labels[0]], str(rule.get('regex', '')))
    return match is not None and sorted(match[1].split('|')) == sorted(CI_POOLS)


# PromQL's three string forms.
PROMQL_STRING = r'"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])*\'|`[^`]*`'


# Read once, left to right (Deploy #751): a string and a `#` comment are consumed whole, so a
# `__name__=~...` spelled inside either is text, and only a `__name__` matcher outside both is
# yielded. Masking first (as `expression_metrics` does) would lose the matcher's own quoted value, and
# a `#` inside a string or a quote inside a comment would open the wrong span.
NAME_MATCHER_SCAN = re.compile(
    rf'(?P<skip>{PROMQL_STRING}|#[^\n]*)'
    rf'|__name__\s*(?P<operator>=~|!~|!=|=)\s*(?P<quoted>{PROMQL_STRING})')


def unresolved_name_matchers(expr):
    """The `__name__` matchers whose cAdvisor metrics cannot be listed from the expression.

    `{__name__=~"container_.*"}` names no metric, so what it reads could never be demanded on the
    keep-list. A pattern that cannot reach a container_/machine_ name is nobody's business here. A `__name__` pattern spelled inside a string or a `#` comment is
    text, not a matcher."""
    found = []
    for match in NAME_MATCHER_SCAN.finditer(expr):
        if match['skip']:
            continue  # inside a string or a comment: text, not a matcher
        operator, quoted = match['operator'], match['quoted']
        value = quoted[1:-1]
        if operator in ('!=', '!~'):
            found.append(f'__name__{operator}{quoted}')
            continue
        for alternative in value.split('|') if operator == '=~' else ():
            literal = re.match(r'[\w:]*', alternative)[0]
            if literal != alternative and any(
                    literal.startswith(p) or p.startswith(literal) for p in ('container_', 'machine_')):
                found.append(f'__name__{operator}{quoted}')
                break
    return found


def expression_metrics(expr, prefixes='container|machine'):
    """The metric NAMES with one of `prefixes` (cAdvisor's by default) a PromQL expression selects.

    Only selector positions count: a label of the same shape (`container_name` in a matcher, a
    grouping or an `on (...)` list) is not a scraped metric, and demanding it on the keep-list
    would be a red nothing can satisfy."""
    token = rf'(?<![\w:])(?:{prefixes})_\w+(?![\w:])'
    # A metric can be named through the `__name__` label, so read those values before they go.
    names = {n for value in re.findall(rf'__name__\s*=~?\s*({PROMQL_STRING})', expr) for n in re.findall(token, value)}
    expr = re.sub(PROMQL_STRING, '""', expr)
    expr = re.sub(r'#.*', '', expr)
    expr = re.sub(r'\{[^{}]*\}', '', expr)
    expr = re.sub(r'\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^()]*\)', '', expr)
    return names | set(re.findall(token, expr))


def without_amendments(job):
    """A job with the #735 amendments taken out, to compare with the chart's default."""
    job = dict(job)
    name = job.get('job_name')
    if name == CADVISOR_JOB:
        # Excuse exactly the ONE keep-list rule, never the whole block: any other metric_relabel
        # rule (a drop on `namespace`, say) would discard real samples that the keep-list
        # simulation, which sees only `__name__`, cannot notice — so it must differ, and red.
        rules = job.get('metric_relabel_configs') or []
        if len(rules) == 1 and rules[0].get('action') == 'keep' and rules[0].get('source_labels') == ['__name__']:
            job.pop('metric_relabel_configs')
    if name in JOB_RULES and job.get('metric_relabel_configs') == [JOB_RULES[name]]:
        job.pop('metric_relabel_configs')
    if name in CI_FREE_JOBS:
        job['relabel_configs'] = [
            r for r in job.get('relabel_configs') or [] if not is_ci_pool_drop(r)]
    return job


def verify_prometheus_scrape(documents, default_documents):
    """The rendered scrape config must be bounded as Deploy #735 declares, and otherwise default."""
    jobs, maps = scrape_jobs(documents)
    if jobs is None:
        why = (f'the render holds {len(maps)} ConfigMap/loki-prometheus-server (expected exactly one)'
               if len(maps) != 1 else
               'the rendered ConfigMap/loki-prometheus-server carries no `prometheus.yml`')
        return [f'{why} — the scrape bound was not checked']
    findings = []
    by_name = {j.get('job_name'): j for j in jobs}

    # 1. Nothing lost or mis-copied: the values restate the chart's whole list.
    defaults, _ = scrape_jobs(default_documents)
    if not defaults:
        findings.append('the chart-defaults render carries no scrape job, so the scrape config could not '
                        'be compared with the chart\'s own')
    else:
        want = [j.get('job_name') for j in defaults]
        got = [j.get('job_name') for j in jobs]
        if got != want:
            findings.append(f'the rendered scrape jobs {got} are not the chart\'s own {want} — a job was '
                            f'lost, added or reordered where the values restate the list')
        for default in defaults:
            name = default.get('job_name')
            if name in by_name and without_amendments(by_name[name]) != default:
                findings.append(f'scrape job `{name}` differs from the chart\'s default by more than the '
                                f'declared amendments (a drop of exactly the CI pools '
                                f'{", ".join(CI_POOLS)}; the cAdvisor keep-list; the one rule of each job in JOB_RULES)')

    # 2. The keep-list.
    cadvisor = by_name.get(CADVISOR_JOB)
    if cadvisor is None:
        findings.append(f'no `{CADVISOR_JOB}` job renders — the keep-list has nothing to bound')
    else:
        metric_relabels = cadvisor.get('metric_relabel_configs') or []
        alert_names = set()
        rule_text = (maps[0].get('data') or {}).get('alerting_rules.yml') or ''
        for group in (yaml.safe_load(rule_text) or {}).get('groups', []) or []:
            for rule in group.get('rules', []) or []:
                expr = str(rule.get('expr', ''))
                alert_names |= expression_metrics(expr)
                for matcher in unresolved_name_matchers(expr):
                    findings.append(f'alert `{rule.get("alert") or rule.get("record")}` selects metrics by '
                                    f'`{matcher}`, so the cAdvisor metrics it reads cannot be checked against '
                                    f'the keep-list — name them')
        required = sorted(set(CADVISOR_READ) | alert_names)
        for metric in required:
            if relabel({'__name__': metric, 'container': 'sample'}, metric_relabels) is None:
                findings.append(f'`{CADVISOR_JOB}` discards `{metric}`, which '
                                + ('an alert rule reads' if metric in alert_names else 'Hosting reads')
                                + ' — add it to the keep-list')
        let_through = [m for m in CADVISOR_UNREAD
                       if relabel({'__name__': m, 'container': 'sample'}, metric_relabels) is not None]
        if let_through:
            findings.append(f'`{CADVISOR_JOB}` keeps {", ".join(let_through)}, which nothing reads — its '
                            f'metric_relabel_configs must keep ONLY the read metrics (Deploy #735)')

    # 2b. The other jobs' one rule, and every alert metric those jobs must still deliver.
    for name, rule in JOB_RULES.items():
        configs = (by_name.get(name) or {}).get('metric_relabel_configs')
        if configs != [rule]:
            findings.append(f'`{name}` does not carry exactly its declared metric_relabel rule '
                            f'({rule["action"]} {rule["regex"]}) — its series are not bounded as declared (Memex#1399)')
    for group in (yaml.safe_load((maps[0].get('data') or {}).get('alerting_rules.yml') or '') or {}).get('groups', []) or []:
        for alert in group.get('rules', []) or []:
            for name, prefix in KEEP_JOB_PREFIX.items():
                for metric in sorted(expression_metrics(str(alert.get('expr', '')), prefix)):
                    if relabel({'__name__': metric}, (by_name.get(name) or {}).get('metric_relabel_configs')) is None:
                        findings.append(f'`{name}` discards `{metric}`, which an alert rule reads — widen its keep rule')

    # 3. No CI-pool target; the same target on the system pool must survive (the positive control
    #    that the drop is the CI pool's, not something else's).
    for name, kind in CI_FREE_JOBS.items():
        job = by_name.get(name)
        if job is None:
            findings.append(f'no `{name}` job renders — its CI-pool drop was not checked')
            continue
        configs = job.get('relabel_configs') or []
        if relabel(sample_target(kind, 'system'), configs) is None:
            findings.append(f'`{name}` drops a target on the system pool — the CI-pool drop is too wide, '
                            f'or this check\'s sample target no longer matches the job')
        kept = [p for p in CI_POOLS if relabel(sample_target(kind, p), configs) is not None]
        if kept:
            findings.append(f'`{name}` still scrapes targets on the CI pool(s) {", ".join(kept)} '
                            f'(Deploy #735)')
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


def render(chart, version, values_paths, extra=()):
    command = ["helm", "template", "loki", chart, "--namespace", "monitoring"]
    if version:
        command += ["--version", version]
    for path in values_paths:
        command += ["-f", path]
    command += list(extra)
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
    findings += verify_prometheus_memory(documents, effective_values)
    findings += verify_prometheus_placement(documents, effective_values)
    findings += verify_loki_placement(documents, effective_values)
    findings += verify_alert_rules(documents, effective_values)
    # The chart's own defaults, rendered beside the values: the baseline the restated scrape list
    # is compared with. Prometheus is off by default in loki-stack, hence the one --set.
    default_documents = [d for d in yaml.safe_load_all(
        render(chart, version, [], ["--set", "prometheus.enabled=true"])) if d]
    findings += verify_prometheus_scrape(documents, default_documents)

    # The binary half. Unconditional: it does not ask whether anyone set `loki.config`, because the
    # defaults the chart supplies are just as capable of being invalid as anything we add.
    if "loki" not in rendered_text:
        findings.append(
            "the render contains no Secret/loki carrying `loki.yaml`, so the Loki configuration "
            "could not be validated against the binary at all.")
    else:
        findings += verify_with_binary(rendered_text["loki"], loki_app_version(chart, version))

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
          f"declared; its memory request and limit and its placement render as declared; the scrape "
          f"is bounded (cAdvisor keep-list, no CI-pool target) and otherwise the chart's default.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
