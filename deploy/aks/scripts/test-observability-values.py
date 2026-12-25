#!/usr/bin/env python3
"""Exercise check-observability-values.sh's verdicts without the network or a container runtime.

🚨 WHY THIS EXISTS. The checker it tests is itself a gate, and a gate that has quietly stopped
being able to fail is worse than no gate — it reports a tick nobody re-examines. That is not
hypothetical here: the FIRST version of check-observability-values.py did exactly that. It compared
the values against the rendered config and passed a deliberately mis-nested `ingestor:` key,
because loki-stack merges `loki.config` through VERBATIM, so an unknown key arrives in the render
intact. The check could not fail for the one component #3773 was about. That is what the binary
half is for, and this file is what stops the pair regressing to that state silently.

Every case below is a control that MUST be red. `test_clean_values_pass` is the positive control:
without it, a checker that failed everything would pass this file.

helm and docker are stubbed on PATH, so this runs anywhere, offline, in about a second — the same
technique as test-observability-storage.py. What it CANNOT tell you is whether the real chart still
renders these keys or the real Loki binary still accepts them; that is the gate itself, in CI.
"""
import base64
import copy
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest
import yaml

SCRIPT = Path(os.environ.get('CHECKER_UNDER_TEST',
                             Path(__file__).with_name('check-observability-values.sh'))).resolve()

# A minimal but STRUCTURALLY REAL render: the two Secrets the checker resolves, in the two
# different encodings loki-stack actually uses (loki base64 under `data`, promtail plaintext under
# `stringData`). A fixture that used one encoding for both would let an encoding bug pass.
LOKI_CONFIG = {
    'ingester': {'wal': {'enabled': True, 'dir': '/data/loki/wal', 'flush_on_shutdown': True}},
    'compactor': {'retention_enabled': True},
    'limits_config': {'retention_period': '720h'},
}
PROMTAIL_CONFIG = {'clients': [{'url': 'http://loki:3100/loki/api/v1/push'}]}
PROMETHEUS_SERVER = {
    'retention': '15d',
    'extraArgs': {'storage.tsdb.retention.size': '6GB'},
    'persistentVolume': {'enabled': True, 'size': '8Gi'},
    'resources': {'requests': {'cpu': '250m', 'memory': '2Gi'}, 'limits': {'memory': '4Gi'}},
    'nodeSelector': {'agentpool': 'system'},
    'affinity': {'nodeAffinity': {'requiredDuringSchedulingIgnoredDuringExecution': {
        'nodeSelectorTerms': [{'matchExpressions': [{
            'key': 'kubernetes.io/hostname', 'operator': 'NotIn',
            'values': ['aks-system-84391003-vmss000000']}]}]}}},
}


# The chart's default scrape jobs the bound touches, in the chart's own shape (its unquoted
# `regex: true` included, which YAML reads as a bool), and the same jobs as the values amend them.
LABELMAP = {'action': 'labelmap', 'regex': '__meta_kubernetes_node_label_(.+)'}
DEFAULT_JOBS = [
    {'job_name': 'kubernetes-nodes', 'relabel_configs': [LABELMAP]},
    {'job_name': 'kubernetes-nodes-cadvisor', 'relabel_configs': [LABELMAP]},
    {'job_name': 'kubernetes-pods', 'relabel_configs': [
        {'action': 'keep', 'regex': True,
         'source_labels': ['__meta_kubernetes_pod_annotation_prometheus_io_scrape']},
        {'action': 'drop', 'regex': True,
         'source_labels': ['__meta_kubernetes_pod_annotation_prometheus_io_scrape_slow']}]},
    {'job_name': 'kubernetes-pods-slow', 'relabel_configs': [
        {'action': 'keep', 'regex': True,
         'source_labels': ['__meta_kubernetes_pod_annotation_prometheus_io_scrape_slow']}]},
    {'job_name': 'kubernetes-apiservers', 'scheme': 'https'},
    {'job_name': 'kubernetes-service-endpoints', 'honor_labels': True},
]
# The one metric_relabel rule each of these jobs carries (Memex#1399), restated here on purpose: a
# change to the checker's own table must be made twice, knowingly.
JOB_RULES = {
    'kubernetes-apiservers': {'action': 'keep', 'regex': 'apiserver_requested_deprecated_apis',
                              'source_labels': ['__name__']},
    'kubernetes-nodes': {'action': 'keep', 'regex': 'kubelet_volume_stats_.+', 'source_labels': ['__name__']},
    'kubernetes-service-endpoints': {'action': 'drop', 'source_labels': ['namespace', 'pod'],
                                     'regex': 'monitoring;loki-prometheus-server-78cd68884f-.+'},
}
KEEP_LIST = ('container_cpu_usage_seconds_total|container_memory_working_set_bytes|'
             'container_spec_memory_limit_bytes|machine_cpu_cores|machine_memory_bytes')
CI = 'cibuildu24|cibuildv6|cidind'


def bounded_jobs(keep=KEEP_LIST, node_drop=CI, pod_drop=f'aks-({CI})-.+'):
    """DEFAULT_JOBS as values.observability.yaml amends them; None leaves that amendment out."""
    jobs = copy.deepcopy(DEFAULT_JOBS)
    for job in jobs:
        if job['job_name'] in JOB_RULES:
            job['metric_relabel_configs'] = [copy.deepcopy(JOB_RULES[job['job_name']])]
        if job['job_name'] == 'kubernetes-nodes-cadvisor':
            if node_drop is not None:
                job['relabel_configs'].insert(0, {'action': 'drop', 'regex': node_drop,
                                                  'source_labels': ['__meta_kubernetes_node_label_agentpool']})
            if keep is not None:
                job['metric_relabel_configs'] = [{'action': 'keep', 'regex': keep,
                                                  'source_labels': ['__name__']}]
        if job['job_name'] in ('kubernetes-pods', 'kubernetes-pods-slow') and pod_drop is not None:
            job['relabel_configs'].insert(0, {'action': 'drop', 'regex': pod_drop,
                                              'source_labels': ['__meta_kubernetes_pod_node_name']})
    return jobs


ALERT = {'alert': 'LokiStoreDiskLow', 'expr': 'free / capacity < 0.15', 'for': '15m',
         'labels': {'severity': 'warning'}}


def rules(*alerts):
    return {'groups': [{'name': 'g', 'rules': list(alerts)}]}


def manifest(loki_config=None, promtail_config=None, omit_loki=False,
             prometheus_args=None, prometheus_size='8Gi', omit_prometheus=False,
             prometheus_resources=None, rendered_rules=None, omit_rules=False,
             prometheus_placement=None, scrape_jobs=None, omit_scrape=False):
    documents = []
    if rendered_rules is None and not omit_rules:
        # The render of CLEAN: its one declared alert arrives in the rule file.
        rendered_rules = rules(ALERT)
    data = {}
    if rendered_rules is not None:
        data['alerting_rules.yml'] = yaml.safe_dump(rendered_rules)
    if not omit_scrape:
        # The render of CLEAN: the bounded scrape.
        data['prometheus.yml'] = yaml.safe_dump(
            {'scrape_configs': bounded_jobs() if scrape_jobs is None else scrape_jobs})
    if data:
        documents.append({'kind': 'ConfigMap', 'metadata': {'name': 'loki-prometheus-server'},
                          'data': data})
    if not omit_loki:
        documents.append({
            'kind': 'Secret', 'metadata': {'name': 'loki'},
            'data': {'loki.yaml': base64.b64encode(
                yaml.safe_dump(LOKI_CONFIG if loki_config is None else loki_config).encode()
            ).decode()},
        })
    documents.append({
        'kind': 'Secret', 'metadata': {'name': 'loki-promtail'},
        'stringData': {'promtail.yaml': yaml.safe_dump(
            PROMTAIL_CONFIG if promtail_config is None else promtail_config)},
    })
    if not omit_prometheus:
        documents.extend([
            {'kind': 'Deployment', 'metadata': {'name': 'loki-prometheus-server'},
             'spec': {'template': {'spec': {
                 **({k: PROMETHEUS_SERVER[k] for k in ('nodeSelector', 'affinity')}
                    if prometheus_placement is None else prometheus_placement),
                 'containers': [{'name': 'prometheus-server',
                                 'args': prometheus_args if prometheus_args is not None else [
                                     '--storage.tsdb.path=/data',
                                     '--storage.tsdb.retention.time=15d',
                                     '--storage.tsdb.retention.size=6GB'],
                                 'resources': (PROMETHEUS_SERVER['resources']
                                               if prometheus_resources is None
                                               else prometheus_resources),
                                 'volumeMounts': [{'name': 'storage-volume', 'mountPath': '/data'}]}],
                 'volumes': [{'name': 'storage-volume', 'persistentVolumeClaim': {
                     'claimName': 'loki-prometheus-server'}}],
             }}}},
            {'kind': 'PersistentVolumeClaim', 'metadata': {'name': 'loki-prometheus-server'},
             'spec': {'resources': {'requests': {'storage': prometheus_size}}}},
        ])
    return '\n---\n'.join(yaml.safe_dump(d) for d in documents)


class CheckerVerdictTest(unittest.TestCase):
    def run_checker(self, values, *, rendered=None, binary_valid=True, binary_exit=0,
                    app_version='2.9.3', defaults=None):
        values = {'prometheus': self.CLEAN['prometheus'], **values}
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'render.yaml').write_text(rendered if rendered is not None else manifest())
            # The chart's defaults — what `helm template` renders with no values file (`-f`).
            (root / 'defaults.yaml').write_text(
                defaults if defaults is not None else manifest(scrape_jobs=DEFAULT_JOBS))
            (root / 'helm').write_text(textwrap.dedent(f'''\
                #!/bin/sh
                case "$1" in
                  template) case " $* " in
                      *" -f "*) cat "{root}/render.yaml" ;;
                      *) cat "{root}/defaults.yaml" ;;
                    esac ;;
                  show) printf 'apiVersion: v2\\nname: loki-stack\\nversion: 2.10.3\\nappVersion: v{app_version}\\n' ;;
                  repo) exit 0 ;;
                  *) exit 0 ;;
                esac
                '''))
            # The docker stub CONSUMES stdin: the checker pipes the rendered config into the
            # container, and a stub that did not read it would leave the pipe unexamined and pass
            # a checker that had stopped sending anything.
            (root / 'docker').write_text(textwrap.dedent(f'''\
                #!/bin/sh
                case "$1" in
                  info) exit 0 ;;
                  run)
                    piped=$(cat)
                    [ -n "$piped" ] || {{ echo "stub: nothing was piped in" >&2; exit 3; }}
                    {'echo "level=info msg=\\"config is valid\\""' if binary_valid else 'echo "failed parsing config: field ingestor not found in type loki.ConfigWrapper" >&2'}
                    exit {binary_exit} ;;
                esac
                exit 0
                '''))
            for name in ('helm', 'docker'):
                (root / name).chmod(0o755)
            values_path = root / 'values.yaml'
            values_path.write_text(yaml.safe_dump(values))
            env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'])
            return subprocess.run(['bash', str(SCRIPT), str(values_path)], env=env,
                                  capture_output=True, text=True, timeout=60)

    # The values the repository actually ships, in shape: every leaf reaches the render.
    CLEAN = {'loki': {'config': LOKI_CONFIG},
             'prometheus': {'enabled': True, 'server': PROMETHEUS_SERVER,
                            'serverFiles': {'alerting_rules.yml': rules(ALERT)}}}

    def test_clean_values_pass(self):
        """POSITIVE CONTROL. Without this, a checker that failed everything would pass this file."""
        result = self.run_checker(self.CLEAN)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('Verified:', result.stdout)

    def test_orphaned_key_fails(self):
        """The promtail.config.wal shape: helm accepts the key, the chart templates nothing."""
        values = {'loki': {'config': LOKI_CONFIG},
                  'promtail': {'config': {'wal': {'enabled': True}}}}
        result = self.run_checker(values)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('reaches NOTHING', result.stdout)
        self.assertIn('promtail.config.wal.enabled', result.stdout)

    def test_overridden_value_fails(self):
        """Set, arrives, but the chart wins — invisible to a presence-only check."""
        overridden = json.loads(json.dumps(LOKI_CONFIG))
        overridden['limits_config']['retention_period'] = '24h'
        result = self.run_checker(self.CLEAN, rendered=manifest(loki_config=overridden))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('the chart overrode it', result.stdout)

    def test_binary_rejection_fails(self):
        """🚨 THE CASE THE RENDER CHECK CANNOT SEE — loki-stack merges `loki.config` verbatim, so a
        mis-nested key arrives intact and every leaf 'reaches' the render. Only the binary knows."""
        result = self.run_checker(self.CLEAN, binary_valid=False, binary_exit=1)
        self.assertEqual(result.returncode, 1, result.stdout)
        # On a GitHub runner the image is the GHCR mirror of grafana/loki (Doc/Architecture/DockerHubInCi).
        self.assertRegex(result.stdout, r'REJECTED by (ghcr\.io/systemorph/dockerhub/)?grafana/loki:')

    def test_binary_silence_fails(self):
        """Exit 0 without the verdict line means the validator never ran. Silence is not success."""
        result = self.run_checker(self.CLEAN, binary_valid=False, binary_exit=0)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('never said `config is valid`', result.stdout)

    def test_missing_loki_document_fails(self):
        """No Secret/loki means nothing was validated — that is a failure, not an empty pass."""
        result = self.run_checker(self.CLEAN, rendered=manifest(omit_loki=True))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('could not be validated against the binary', result.stdout)

    def test_empty_render_fails(self):
        """A render that produced nothing would make every key look present-by-absence."""
        result = self.run_checker(self.CLEAN, rendered='')
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('rendered NOTHING', result.stdout)

    def test_too_few_leaves_fails(self):
        """A values file that lost its config section must not report a pass on nothing."""
        result = self.run_checker({'loki': {'config': {'compactor': {'retention_enabled': True}}}})
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('is not evidence', result.stdout)

    def test_unknown_component_fails(self):
        """A component whose rendered config the checker cannot locate must not pass silently."""
        values = {'loki': {'config': LOKI_CONFIG}, 'grafana': {'config': {'anything': 1}}}
        result = self.run_checker(values)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('does not know where', result.stdout)

    def test_prometheus_missing_size_budget_fails(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('retention.size', result.stdout)

    def test_prometheus_budget_above_eighty_percent_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['extraArgs']['storage.tsdb.retention.size'] = '7GB'
        result = self.run_checker(values, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=7GB']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('80%', result.stdout)

    def test_prometheus_zero_budget_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['extraArgs']['storage.tsdb.retention.size'] = '0B'
        result = self.run_checker(values, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=0B']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('positive', result.stdout)

    def test_prometheus_budget_must_match_declared_value(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=5GB']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('does not match', result.stdout)

    def test_prometheus_missing_workload_fails(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(omit_prometheus=True))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('Deployment/loki-prometheus-server', result.stdout)

    def test_prometheus_capacity_must_match_declared_value(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_size='4Gi'))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('does not match', result.stdout)

    def test_prometheus_declared_budget_cannot_disappear(self):
        values = json.loads(json.dumps(self.CLEAN))
        del values['prometheus']['server']['extraArgs']
        result = self.run_checker(values)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('extraArgs', result.stdout)

    def test_prometheus_data_must_be_on_rendered_pvc(self):
        documents = list(yaml.safe_load_all(manifest()))
        deployment = next(d for d in documents if d['kind'] == 'Deployment')
        deployment['spec']['template']['spec']['volumes'][0] = {
            'name': 'storage-volume', 'emptyDir': {}}
        result = self.run_checker(self.CLEAN, rendered=yaml.safe_dump_all(documents))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('PVC', result.stdout)

    def test_prometheus_trailing_slash_matches_mount(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data/', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=6GB']))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_prometheus_path_below_the_mount_is_on_the_pvc(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data/tsdb-20261221', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=6GB']))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_prometheus_path_sharing_only_a_prefix_is_not_on_the_pvc(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/database', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=6GB']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('PVC', result.stdout)

    def test_prometheus_path_climbing_out_of_the_mount_fails(self):
        for path in ('/data/../etc', '/data//tsdb', '/data/./tsdb'):
            with self.subTest(path=path):
                result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_args=[
                    f'--storage.tsdb.path={path}', '--storage.tsdb.retention.time=15d',
                    '--storage.tsdb.retention.size=6GB']))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('normalized', result.stdout)

    def test_prometheus_path_below_an_emptydir_mount_is_not_on_the_pvc(self):
        documents = list(yaml.safe_load_all(manifest(prometheus_args=[
            '--storage.tsdb.path=/data/scratch/tsdb', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=6GB'])))
        deployment = next(d for d in documents if d['kind'] == 'Deployment')
        pod = deployment['spec']['template']['spec']
        pod['containers'][0]['volumeMounts'].append({'name': 'scratch', 'mountPath': '/data/scratch'})
        pod['volumes'].append({'name': 'scratch', 'emptyDir': {}})
        result = self.run_checker(self.CLEAN, rendered=yaml.safe_dump_all(documents))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('PVC', result.stdout)

    def test_prometheus_fractional_and_binary_units_are_valid(self):
        # The pinned Prometheus binary's alecthomas/units ParseUnit accepts fractional
        # values and both GB and GiB as binary quantities; keep our guard aligned.
        for size in ('5.5GB', '6GiB'):
            with self.subTest(size=size):
                values = json.loads(json.dumps(self.CLEAN))
                values['prometheus']['server']['extraArgs']['storage.tsdb.retention.size'] = size
                result = self.run_checker(values, rendered=manifest(prometheus_args=[
                    '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
                    f'--storage.tsdb.retention.size={size}']))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_prometheus_unknown_unit_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['extraArgs']['storage.tsdb.retention.size'] = '6G'
        result = self.run_checker(values, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=6G']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('unsupported storage quantity', result.stdout)

    def test_prometheus_fractional_byte_truncating_to_zero_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['extraArgs']['storage.tsdb.retention.size'] = '0.5B'
        result = self.run_checker(values, rendered=manifest(prometheus_args=[
            '--storage.tsdb.path=/data', '--storage.tsdb.retention.time=15d',
            '--storage.tsdb.retention.size=0.5B']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('positive', result.stdout)

    def test_prometheus_without_memory_limit_fails(self):
        """The 2026-12-18 shape: no limit, so growth became node pressure on the system pool."""
        values = json.loads(json.dumps(self.CLEAN))
        del values['prometheus']['server']['resources']['limits']
        result = self.run_checker(values, rendered=manifest(prometheus_resources={
            'requests': {'cpu': '250m', 'memory': '2Gi'}}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('limits.memory', result.stdout)

    def test_prometheus_limit_that_does_not_render_fails(self):
        """Declared but not reaching the container (a mis-nested key) is as unbounded as none."""
        result = self.run_checker(self.CLEAN, rendered=manifest(prometheus_resources={}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('does not match', result.stdout)

    def test_prometheus_request_above_limit_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['resources'] = {
            'requests': {'memory': '6Gi'}, 'limits': {'memory': '4Gi'}}
        result = self.run_checker(values, rendered=manifest(
            prometheus_resources=values['prometheus']['server']['resources']))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('must not exceed', result.stdout)

    # Placement (Memex#1399): Prometheus sat ContainerCreating on a system node with a dead pod network.
    def test_prometheus_affinity_that_does_not_render_fails(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(
            prometheus_placement={'nodeSelector': {'agentpool': 'system'}}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('rendered Prometheus affinity', result.stdout)

    def test_prometheus_node_selector_that_does_not_render_fails(self):
        result = self.run_checker(self.CLEAN, rendered=manifest(
            prometheus_placement={'affinity': PROMETHEUS_SERVER['affinity']}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('rendered Prometheus nodeSelector', result.stdout)

    def test_prometheus_off_the_system_pool_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['server']['nodeSelector'] = {'workload': 'silos'}
        result = self.run_checker(values, rendered=manifest(prometheus_placement={
            'nodeSelector': {'workload': 'silos'}, 'affinity': PROMETHEUS_SERVER['affinity']}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('must keep `agentpool: system`', result.stdout)

    def test_declared_loki_affinity_that_renders_passes(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['loki']['affinity'] = PROMETHEUS_SERVER['affinity']
        sts = {'kind': 'StatefulSet', 'metadata': {'name': 'loki'},
               'spec': {'template': {'spec': {'affinity': PROMETHEUS_SERVER['affinity']}}}}
        result = self.run_checker(values, rendered=manifest() + '\n---\n' + yaml.safe_dump(sts))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_declared_loki_affinity_that_does_not_render_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['loki']['affinity'] = PROMETHEUS_SERVER['affinity']
        sts = {'kind': 'StatefulSet', 'metadata': {'name': 'loki'},
               'spec': {'template': {'spec': {}}}}
        result = self.run_checker(values, rendered=manifest() + '\n---\n' + yaml.safe_dump(sts))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('rendered Loki affinity', result.stdout)

    def test_declared_loki_affinity_without_statefulset_fails(self):
        values = json.loads(json.dumps(self.CLEAN))
        values['loki']['affinity'] = PROMETHEUS_SERVER['affinity']
        result = self.run_checker(values)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('StatefulSet/loki', result.stdout)

    # The alert half (Deploy #675): a declared rule that does not render is watching nothing.
    def with_rules(self, *alerts):
        values = json.loads(json.dumps(self.CLEAN))
        values['prometheus']['serverFiles'] = {'alerting_rules.yml': rules(*alerts)}
        return values

    def test_declared_alert_that_renders_passes(self):
        """POSITIVE CONTROL for the alert check."""
        result = self.run_checker(self.with_rules(ALERT), rendered=manifest(rendered_rules=rules(ALERT)))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('every declared alert renders as declared', result.stdout)

    def test_declared_alert_absent_from_render_fails(self):
        result = self.run_checker(self.with_rules(ALERT), rendered=manifest(rendered_rules=rules()))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('`LokiStoreDiskLow` is declared but absent', result.stdout)

    def test_no_rule_file_in_render_fails(self):
        result = self.run_checker(self.with_rules(ALERT), rendered=manifest(omit_rules=True))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('none of them is verified armed', result.stdout)

    def test_altered_alert_expression_fails(self):
        altered = dict(ALERT, expr='free / capacity < 0.5')
        result = self.run_checker(self.with_rules(ALERT), rendered=manifest(rendered_rules=rules(altered)))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('`expr` renders differently', result.stdout)

    def test_altered_alert_severity_fails(self):
        altered = dict(ALERT, labels={'severity': 'info'})
        result = self.run_checker(self.with_rules(ALERT), rendered=manifest(rendered_rules=rules(altered)))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('severity renders differently', result.stdout)

    def test_duplicated_alert_name_fails(self):
        """Two copies of one alert must not collapse last-wins into a pass."""
        diverged = dict(ALERT, expr='free / capacity < 0.5')
        result = self.run_checker(self.with_rules(ALERT, diverged),
                                  rendered=manifest(rendered_rules=rules(ALERT, diverged)))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('appears more than once in the declared rule file', result.stdout)

    def test_duplicated_alert_name_on_rendered_side_only_fails(self):
        """One declared copy, two rendered: the rendered-side duplicate check alone must catch it."""
        diverged = dict(ALERT, expr='free / capacity < 0.5')
        result = self.run_checker(self.with_rules(ALERT),
                                  rendered=manifest(rendered_rules=rules(ALERT, diverged)))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('appears more than once in the rendered rule file', result.stdout)
        self.assertNotIn('appears more than once in the declared rule file', result.stdout)

    def test_absent_alerting_rules_file_fails(self):
        """Deleting the whole rule file from the values must not escape the check (Deploy #720)."""
        values = json.loads(json.dumps(self.CLEAN))
        del values['prometheus']['serverFiles']
        result = self.run_checker(values, rendered=manifest(omit_rules=True))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('alerting_rules.yml is absent from the values', result.stdout)

    # --- SCRAPE (Deploy #735): the bounded cAdvisor/pod scrape ---------------------------------

    def scrape(self, jobs, *, alerts=(ALERT,), defaults=None):
        values = {**self.CLEAN, 'prometheus': dict(self.CLEAN['prometheus'],
                                                   serverFiles={'alerting_rules.yml': rules(*alerts)})}
        return self.run_checker(values, rendered=manifest(scrape_jobs=jobs, rendered_rules=rules(*alerts)),
                                defaults=defaults)

    def test_bounded_scrape_passes(self):
        result = self.scrape(bounded_jobs())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('the scrape is bounded', result.stdout)

    def test_chart_default_scrape_fails(self):
        """The shape that grew to ~11 GB: no keep-list, every CI-pool target scraped."""
        result = self.scrape(copy.deepcopy(DEFAULT_JOBS))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('which nothing reads', result.stdout)
        for job in ('kubernetes-nodes-cadvisor', 'kubernetes-pods', 'kubernetes-pods-slow'):
            self.assertIn(f'`{job}` still scrapes targets on the CI pool(s) cibuildu24, cibuildv6, cidind',
                          result.stdout)

    def test_missing_keep_list_fails(self):
        result = self.scrape(bounded_jobs(keep=None))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('container_network_receive_bytes_total', result.stdout)

    def test_keep_list_that_keeps_everything_fails(self):
        result = self.scrape(bounded_jobs(keep='.+'))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('which nothing reads', result.stdout)

    def test_keep_list_missing_a_hosting_metric_fails(self):
        result = self.scrape(bounded_jobs(keep=KEEP_LIST.replace('|machine_memory_bytes', '')))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('discards `machine_memory_bytes`, which Hosting reads', result.stdout)

    def test_keep_list_missing_an_alert_metric_fails(self):
        """An alert armed against a cAdvisor metric the scrape discards could never fire."""
        alert = dict(ALERT, alert='DiskByCadvisor', expr='container_fs_usage_bytes > 0')
        result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('discards `container_fs_usage_bytes`, which an alert rule reads', result.stdout)

    def test_keep_list_carrying_an_alert_metric_passes(self):
        alert = dict(ALERT, alert='DiskByCadvisor', expr='container_fs_usage_bytes > 0')
        result = self.scrape(bounded_jobs(keep=KEEP_LIST + '|container_fs_usage_bytes'), alerts=(ALERT, alert))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_ci_pool_pods_scraped_fails(self):
        result = self.scrape(bounded_jobs(pod_drop=None))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('`kubernetes-pods` still scrapes targets on the CI pool(s)', result.stdout)
        self.assertNotIn('`kubernetes-nodes-cadvisor` still scrapes', result.stdout)

    def test_ci_pool_drop_missing_one_pool_fails(self):
        result = self.scrape(bounded_jobs(node_drop='cibuildu24|cibuildv6'))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('`kubernetes-nodes-cadvisor` still scrapes targets on the CI pool(s) cidind', result.stdout)

    def test_drop_that_also_drops_the_system_pool_fails(self):
        """Positive control on the drop: a rule that drops EVERY node is not a CI-pool drop."""
        result = self.scrape(bounded_jobs(node_drop='.+'))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('`kubernetes-nodes-cadvisor` drops a target on the system pool', result.stdout)

    def test_drop_widened_beyond_the_ci_pools_fails(self):
        """Deploy #747: a drop that also names a further pool, or a wildcard over CI-like names,
        unsamples that pool. The system-pool control cannot see it, so the regex itself is read."""
        for extra in ('spot', 'gpu', 'cibuild.*'):
            for change, job in ((dict(node_drop=f'{CI}|{extra}'), 'kubernetes-nodes-cadvisor'),
                                (dict(pod_drop=f'aks-({CI}|{extra})-.+'), 'kubernetes-pods'),
                                (dict(pod_drop=f'aks-({CI}|{extra})-.+'), 'kubernetes-pods-slow')):
                with self.subTest(job=job, extra=extra):
                    result = self.scrape(bounded_jobs(**change))
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn(f'scrape job `{job}` differs from the chart\'s default', result.stdout)

    def test_ci_pool_drop_in_another_order_passes(self):
        reordered = '|'.join(reversed(CI.split('|')))
        result = self.scrape(bounded_jobs(node_drop=reordered, pod_drop=f'aks-({reordered})-.+'))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_label_shaped_like_a_metric_is_not_required(self):
        """A label named container_* is not a scraped metric: demanding it is an unfixable red."""
        alert = dict(ALERT, alert='PortalMemory', expr=(
            'sum by (container_name) (container_memory_working_set_bytes{container_name="container_x"})'
            ' / on (container_name) group_left (machine_id) machine_memory_bytes > 1'))
        result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_metric_named_through_the_name_label_is_required(self):
        alert = dict(ALERT, alert='DiskByName', expr='{__name__="container_fs_usage_bytes"} > 0')
        result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('discards `container_fs_usage_bytes`, which an alert rule reads', result.stdout)

    def test_name_label_pattern_that_lists_no_metric_fails(self):
        """A wildcard over cAdvisor names reads metrics nobody can hold against the keep-list."""
        for matcher in ('=~"container_.*"', '=~"machine_memory_bytes|container_fs_.+"', '=~".+_bytes"', '!="up"'):
            with self.subTest(matcher=matcher):
                alert = dict(ALERT, alert='ByPattern', expr='{__name__%s} > 0' % matcher)
                result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('alert `ByPattern` selects metrics by', result.stdout)

    def test_name_label_pattern_that_can_be_resolved_passes(self):
        for matcher in ('=~"machine_cpu_cores|machine_memory_bytes"', '=~"kube_pod_.*"'):
            with self.subTest(matcher=matcher):
                alert = dict(ALERT, alert='ByPattern', expr='{__name__%s} > 0' % matcher)
                result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    # Deploy #751: `__name__=~...` spelled INSIDE a string or a `#` comment is text, not a matcher.
    # `unresolved_name_matchers` reads the expression string- and comment-aware, as `expression_metrics`
    # does; a rule that merely MENTIONS a pattern must not turn the gate red.
    def test_name_label_pattern_inside_a_string_or_a_comment_is_not_a_matcher(self):
        for where, expr in (
                ('a backtick string', 'up{note=`__name__=~"container_.*"`} > 0'),
                ('a double-quoted string', """up{note="__name__=~'container_.*'"} > 0"""),
                ('a single-quoted string', '''up{note='__name__=~"container_.*"'} > 0'''),
                ('a comment', 'up > 0  # __name__=~"container_.*"'),
                ('a comment above the next line', 'up > 0  # __name__=~"container_.*"\n and up > 1')):
            with self.subTest(inside=where):
                alert = dict(ALERT, alert='OnlyMentionsIt', expr=expr)
                result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn('selects metrics by', result.stdout)

    def test_name_label_pattern_beside_a_string_or_a_comment_is_still_a_matcher(self):
        """The reading must not hide a real matcher: outside a string and a comment it is still reported."""
        for where, expr in (
                ('after a string', 'up{job="x"} and {__name__=~"container_.*"}'),
                ('below a comment holding a quote', '''up > 0  # it's a note\n and {__name__=~"container_.*"}'''),
                ('holding a comment sign in its own pattern', '{__name__=~"container_.*#x"} > 0')):
            with self.subTest(matcher=where):
                alert = dict(ALERT, alert='ByPattern', expr=expr)
                result = self.scrape(bounded_jobs(), alerts=(ALERT, alert))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('alert `ByPattern` selects metrics by', result.stdout)

    def test_lost_default_job_fails(self):
        """The values restate the whole list: dropping kubernetes-nodes loses kubelet_volume_stats_*."""
        jobs = [j for j in bounded_jobs() if j['job_name'] != 'kubernetes-nodes']
        result = self.scrape(jobs)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('are not the chart\'s own', result.stdout)

    def test_default_job_altered_beyond_the_amendments_fails(self):
        jobs = bounded_jobs()
        jobs[0]['scrape_interval'] = '5m'
        result = self.scrape(jobs)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('scrape job `kubernetes-nodes` differs from the chart\'s default', result.stdout)

    def test_extra_cadvisor_metric_relabel_rule_fails(self):
        """Only the keep-list is excused: a further rule (here a drop on namespace) is a change."""
        jobs = bounded_jobs()
        cadvisor = next(j for j in jobs if j['job_name'] == 'kubernetes-nodes-cadvisor')
        cadvisor['metric_relabel_configs'].append(
            {'action': 'drop', 'regex': 'memex.*', 'source_labels': ['namespace']})
        result = self.scrape(jobs)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('scrape job `kubernetes-nodes-cadvisor` differs from the chart\'s default', result.stdout)

    # --- The other jobs' one rule (Memex#1399) ------------------------------------------------
    def with_job_rule(self, name, change):
        jobs = bounded_jobs()
        change(next(j for j in jobs if j['job_name'] == name))
        return self.scrape(jobs)

    def test_job_without_its_rule_fails(self):
        for name in JOB_RULES:
            with self.subTest(job=name):
                result = self.with_job_rule(name, lambda j: j.pop('metric_relabel_configs'))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(f'`{name}` does not carry exactly its declared metric_relabel rule', result.stdout)

    def test_pod_drop_widened_to_live_pods_fails(self):
        """The drop names ONE retired ReplicaSet: reaching any live pod would blind the fleet watch."""
        for regex in ('monitoring;.+', '.+;loki-prometheus-server-.+', '.+'):
            with self.subTest(regex=regex):
                result = self.with_job_rule('kubernetes-service-endpoints',
                                            lambda j: j['metric_relabel_configs'][0].update(regex=regex))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn('`kubernetes-service-endpoints` does not carry exactly', result.stdout)

    def test_second_rule_beside_the_declared_one_fails(self):
        result = self.with_job_rule('kubernetes-service-endpoints', lambda j: j['metric_relabel_configs'].append(
            {'action': 'drop', 'source_labels': ['__name__'], 'regex': 'kube_deployment_.+'}))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('scrape job `kubernetes-service-endpoints` differs from the chart\'s default', result.stdout)

    def test_alert_on_a_discarded_kubelet_or_apiserver_metric_fails(self):
        for job, metric in (('kubernetes-nodes', 'kubelet_running_pods'),
                            ('kubernetes-apiservers', 'apiserver_request_total')):
            with self.subTest(metric=metric):
                result = self.scrape(bounded_jobs(), alerts=(ALERT, dict(ALERT, alert='Other', expr=f'{metric} > 1')))
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(f'`{job}` discards `{metric}`, which an alert rule reads', result.stdout)

    def test_alert_on_a_kept_volume_metric_passes(self):
        result = self.scrape(bounded_jobs(), alerts=(
            ALERT, dict(ALERT, alert='Other', expr='kubelet_volume_stats_available_bytes{namespace="a"} < 1')))
        self.assertEqual(result.returncode, 0, result.stdout)

    def test_no_scrape_config_in_render_fails(self):
        values = {'prometheus': self.CLEAN['prometheus']}
        result = self.run_checker(values, rendered=manifest(omit_scrape=True))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('carries no `prometheus.yml` — the scrape bound was not checked', result.stdout)

    def test_no_chart_defaults_fails(self):
        result = self.scrape(bounded_jobs(), defaults=manifest(scrape_jobs=[]))
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('could not be compared with the chart\'s own', result.stdout)


if __name__ == '__main__':
    unittest.main()
