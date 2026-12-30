#!/usr/bin/env python3
"""Execute the certificate alert rules of values.observability.yaml with `promtool test rules`.

check-observability-values.py proves an alert RENDERS; this proves what it does (Deploy #793). The
rules are read from the values file, never restated here. Needs `promtool` on PATH, of the version
the pinned loki-stack chart installs (2.41.0); without it this fails, it does not skip.
"""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

VALUES = Path(__file__).with_name('values.observability.yaml')
DAY = 86400
EVAL = 2 * 3600  # the rules wait an hour; judged at two


def certificate(name, *, ready=True, expires_in=None, renews_in=None, renewal_series=True):
    """The series cert-manager exports for one Certificate; an unset time is exported as 0."""
    labels = f'name="{name}",namespace="shop",issuer_name="example",issuer_kind="ClusterIssuer"'

    def at(days):
        return 0 if days is None else EVAL + int(days * DAY)

    series = {f'certmanager_certificate_ready_status{{condition="True",{labels}}}': int(ready),
              f'certmanager_certificate_ready_status{{condition="False",{labels}}}': int(not ready),
              f'certmanager_certificate_expiration_timestamp_seconds{{{labels}}}': at(expires_in)}
    if renewal_series:
        series[f'certmanager_certificate_renewal_timestamp_seconds{{{labels}}}'] = at(renews_in)
    return series


class CertificateRules(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which('promtool'):
            raise RuntimeError('promtool is not on PATH, so no rule was executed')
        groups = yaml.safe_load(VALUES.read_text())['prometheus']['serverFiles']['alerting_rules.yml']['groups']
        cls.group = next(g for g in groups if g['name'] == 'certificates')

    def assertFiring(self, expected, *certificates, at=EVAL):
        """Exactly the `expected` (alert, certificate name) pairs fire; every other rule is quiet."""
        checks = [{'expr': f'count by (name) (ALERTS{{alertname="{alert}",alertstate="firing"}})',
                   'eval_time': f'{at}s',
                   'exp_samples': [{'labels': f'{{name="{name}"}}' if name else '{}', 'value': 1}
                                   for fired, name in sorted(expected) if fired == alert]}
                  for alert in (rule['alert'] for rule in self.group['rules'])]
        test = {'rule_files': ['rules.yml'], 'evaluation_interval': '1m', 'tests': [{
            'interval': '1m', 'promql_expr_test': checks,
            'input_series': [{'series': series, 'values': f'{value}x200'}
                             for item in certificates for series, value in item.items()]}]}
        self.assertLessEqual({alert for alert, _ in expected}, {rule['alert'] for rule in self.group['rules']})
        with tempfile.TemporaryDirectory() as folder:
            Path(folder, 'rules.yml').write_text(json.dumps({'groups': [self.group]}))
            Path(folder, 'test.yml').write_text(json.dumps(test))
            result = subprocess.run(['promtool', 'test', 'rules', 'test.yml'], cwd=folder,
                                    capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_healthy_certificate_is_quiet(self):
        self.assertFiring(set(), certificate('healthy', expires_in=60, renews_in=30))

    def test_not_ready_fires_only_for_that_certificate(self):
        self.assertFiring({('CertificateNotReady', 'broken')},
                          certificate('broken', ready=False, expires_in=60, renews_in=30),
                          certificate('healthy', expires_in=60, renews_in=30))

    def test_never_issued_is_not_ready_and_not_expiring(self):
        self.assertFiring({('CertificateNotReady', 'pending')}, certificate('pending', ready=False))

    def test_first_issue_has_an_hour(self):
        self.assertFiring(set(), certificate('pending', ready=False), at=50 * 60)

    def test_failed_renewal_fires_while_still_ready(self):
        self.assertFiring({('CertificateExpiresSoon', 'overdue')},
                          certificate('overdue', expires_in=20, renews_in=-10))

    def test_overdue_with_more_than_21_days_left_is_quiet(self):
        self.assertFiring(set(), certificate('retrying', expires_in=22, renews_in=-8))

    def test_late_renewal_by_design_is_quiet_until_it_is_overdue(self):
        self.assertFiring(set(), certificate('late', expires_in=18, renews_in=3))
        self.assertFiring({('CertificateExpiresSoon', 'late')}, certificate('late', expires_in=14, renews_in=-1))

    def test_unknown_renewal_time_still_fires(self):
        for known in ({'renews_in': None}, {'renewal_series': False}):
            with self.subTest(known):
                self.assertFiring({('CertificateExpiresSoon', 'unknown')},
                                  certificate('unknown', expires_in=10, **known))

    def test_absent_metrics_are_said(self):
        self.assertFiring({('CertificateMetricsMissing', '')}, {'up{job="other"}': 1})

    def test_one_absent_metric_is_said(self):
        for missing in ('ready_status', 'expiration_timestamp'):
            with self.subTest(missing):
                series = certificate('healthy', expires_in=60, renews_in=30)
                self.assertFiring({('CertificateMetricsMissing', '')},
                                  {s: v for s, v in series.items() if missing not in s})


if __name__ == '__main__':
    unittest.main()
