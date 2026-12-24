"""Unit tests of the gate (run in the Dockerfile's test stage; a failure fails the image build).

    PYTHONPATH=deploy/incoming-gate/app python3 -m unittest discover -s deploy/incoming-gate/test -v
"""

from __future__ import annotations

import dataclasses
import hashlib
import hmac
import http.client
import io
import json
import os
import socket
import sqlite3
import tempfile
import threading
import time
import unittest
import unittest.mock
import urllib.parse
from email.message import Message
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import gate

ORG_SECRET = b"org-webhook-secret"
REPO_SECRET = b"repo-webhook-secret"
CLIENT_STATE = b"graph-client-state"


def sign(body: bytes, secret: bytes) -> str:
    return "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest()


def headers(**kv) -> Message:
    m = Message()
    for k, v in kv.items():
        m[k.replace("_", "-")] = v
    return m


class Clock:
    def __init__(self, t: float = 1_800_000_000.0):
        self.t = t

    def __call__(self) -> float:
        return self.t


class Fixture(unittest.TestCase):
    """A temp dir with secret files, a config, a queue on a fake clock."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.files = {}
        for name, value in {"org": ORG_SECRET, "repo": REPO_SECRET + b"\n", "cs": CLIENT_STATE}.items():
            p = os.path.join(self.dir, name)
            with open(p, "wb") as f:
                f.write(value)
            self.files[name] = p
        self.hold_file = os.path.join(self.dir, "HOLD")
        self.db = os.path.join(self.dir, "q", "queue.db")
        self.raw = {
            "dbPath": self.db,
            "holdFile": self.hold_file,
            "targets": [
                {"name": "builds", "source": "github", "url": "https://control.example.com/api/hooks/Hosting/PlatformBuilds",
                 "secretFiles": [self.files["org"], self.files["repo"]], "events": ["push", "pull_request"]},
                {"name": "app", "source": "github", "url": "https://control.example.com/api/hooks/App",
                 "secretFiles": [self.files["org"]], "events": ["push"], "repositories": ["Acme/Widgets"]},
                {"name": "mail", "source": "graph", "url": "https://mail.example.com/api/email", "clientStateFile": self.files["cs"]},
            ],
        }
        self.cfg = self.load()
        self.clock = Clock()
        self.queue = gate.Queue(self.db, clock=self.clock)
        self.gate = gate.Gate(self.cfg, self.queue)

    def tearDown(self):
        self.queue.close()

    def load(self, **override) -> gate.Config:
        raw = dict(self.raw, **override)
        p = os.path.join(self.dir, "config.json")
        with open(p, "w") as f:
            json.dump(raw, f)
        return gate.load_config(p)

    def post(self, path: str, body: bytes, query: str = "", **hdrs):
        h = headers(Content_Length=str(len(body)), **hdrs)
        return self.gate.handle_post(path, query, h, gate._reader(io.BytesIO(body), h))

    def rows(self):
        return self.queue.recent(100)


# ── Signature verification ────────────────────────────────────────────────────────────────────────────────


class Signature(unittest.TestCase):
    body = b'{"zen":"Keep it logically awesome."}'

    def test_good_signature(self):
        self.assertTrue(gate.verify_github_signature(self.body, sign(self.body, ORG_SECRET), [ORG_SECRET]))

    def test_bad_signature(self):
        self.assertFalse(gate.verify_github_signature(self.body, sign(self.body, b"wrong"), [ORG_SECRET]))
        self.assertFalse(gate.verify_github_signature(self.body + b" ", sign(self.body, ORG_SECRET), [ORG_SECRET]))

    def test_missing_signature(self):
        self.assertFalse(gate.verify_github_signature(self.body, None, [ORG_SECRET]))
        self.assertFalse(gate.verify_github_signature(self.body, "", [ORG_SECRET]))
        # the legacy SHA-1 header alone is not accepted
        sha1 = "sha1=" + hmac.new(ORG_SECRET, self.body, hashlib.sha1).hexdigest()
        self.assertFalse(gate.verify_github_signature(self.body, sha1, [ORG_SECRET]))

    def test_multiple_secrets_any_matches(self):
        both = [ORG_SECRET, REPO_SECRET]
        self.assertTrue(gate.verify_github_signature(self.body, sign(self.body, ORG_SECRET), both))
        self.assertTrue(gate.verify_github_signature(self.body, sign(self.body, REPO_SECRET), both))
        self.assertFalse(gate.verify_github_signature(self.body, sign(self.body, b"third"), both))

    def test_empty_secret_never_matches(self):
        self.assertFalse(gate.verify_github_signature(self.body, sign(self.body, b""), [b""]))

    def test_uppercase_hex_accepted(self):
        self.assertTrue(gate.verify_github_signature(self.body, sign(self.body, ORG_SECRET).upper().replace("SHA256=", "sha256="), [ORG_SECRET]))


class GitHubIntake(Fixture):
    body = b'{"ref":"refs/heads/main","repository":{"full_name":"acme/widgets"}}'

    def test_signed_push_is_queued_and_answered_202(self):
        code, _, _ = self.post("/github/builds", self.body, X_GitHub_Event="push", X_GitHub_Delivery="d-1",
                               X_Hub_Signature_256=sign(self.body, ORG_SECRET), Content_Type="application/json")
        self.assertEqual(code, 202)
        r = self.rows()[0]
        self.assertEqual((r["verdict"], r["state"], r["event"], r["deliveryId"], r["target"]), ("accepted", "queued", "push", "d-1", "builds"))

    def test_second_secret_from_file_with_trailing_newline(self):
        code, _, _ = self.post("/github/builds", self.body, X_GitHub_Event="push", X_Hub_Signature_256=sign(self.body, REPO_SECRET))
        self.assertEqual(code, 202)

    def test_unsigned_is_refused_401_and_recorded_without_body(self):
        code, _, _ = self.post("/github/builds", self.body, X_GitHub_Event="push", X_GitHub_Delivery="d-2")
        self.assertEqual(code, 401)
        r = self.rows()[0]
        self.assertEqual((r["verdict"], r["state"], r["reason"]), ("refused", "refused", "no signature"))
        self.assertIsNone(self.queue._x("SELECT body FROM deliveries WHERE id=?", (r["id"],)).fetchone()[0])

    def test_bad_signature_is_refused_401(self):
        code, _, _ = self.post("/github/builds", self.body, X_GitHub_Event="push", X_Hub_Signature_256=sign(self.body, b"nope"))
        self.assertEqual(code, 401)
        self.assertEqual(self.rows()[0]["reason"], "signature does not match")

    def test_ping_accepted_even_when_not_listed(self):
        code, _, _ = self.post("/github/builds", b"{}", X_GitHub_Event="ping", X_Hub_Signature_256=sign(b"{}", ORG_SECRET))
        self.assertEqual(code, 202)
        self.assertEqual(self.rows()[0]["state"], "queued")

    def test_unknown_target_and_wrong_source_are_404(self):
        self.assertEqual(self.post("/github/nope", self.body)[0], 404)
        self.assertEqual(self.post("/graph/builds", self.body)[0], 404)
        self.assertEqual(self.post("/github/mail", self.body)[0], 404)
        self.assertEqual(self.post("/github/builds/extra", self.body)[0], 404)
        self.assertEqual(self.post("/status", self.body)[0], 404)
        self.assertEqual(self.rows(), [])

    def test_body_over_25_mib_is_413(self):
        h = headers(Content_Length=str(gate.MAX_BODY + 1), X_GitHub_Event="push")
        code, _, _ = self.gate.handle_post("/github/builds", "", h, gate._reader(io.BytesIO(b""), h))
        self.assertEqual(code, 413)

    def test_no_content_length_is_411(self):
        h = headers(X_GitHub_Event="push", Transfer_Encoding="chunked")
        code, _, _ = self.gate.handle_post("/github/builds", "", h, gate._reader(io.BytesIO(b"x"), h))
        self.assertEqual(code, 411)


# ── Admission policy ──────────────────────────────────────────────────────────────────────────────────────


class Admission(Fixture):
    def _post(self, target, event, body, ctype="application/json"):
        return self.post(f"/github/{target}", body, X_GitHub_Event=event, X_GitHub_Delivery="d",
                         X_Hub_Signature_256=sign(body, ORG_SECRET), Content_Type=ctype)

    def test_event_not_admitted_is_202_ignored_and_never_queued(self):
        code, _, msg = self._post("builds", "issues", b'{"repository":{"full_name":"acme/widgets"}}')
        self.assertEqual((code, msg), (202, b"ignored\n"))
        r = self.rows()[0]
        self.assertEqual((r["verdict"], r["state"]), ("ignored", "ignored"))
        self.assertIn("issues", r["reason"])

    def test_repository_allowlist_case_insensitive(self):
        self.assertEqual(self._post("app", "push", b'{"repository":{"full_name":"acme/widgets"}}')[2], b"accepted\n")
        self.assertEqual(self._post("app", "push", b'{"repository":{"full_name":"acme/other"}}')[2], b"ignored\n")
        self.assertEqual(self._post("app", "push", b'{"organization":{}}')[2], b"ignored\n")

    def test_form_encoded_payload_is_read_for_the_repository(self):
        body = urllib.parse.urlencode({"payload": json.dumps({"repository": {"full_name": "Acme/Widgets"}})}).encode()
        self.assertEqual(self._post("app", "push", body, "application/x-www-form-urlencoded")[2], b"accepted\n")

    def test_no_repository_filter_admits_any(self):
        self.assertEqual(self._post("builds", "push", b'{"repository":{"full_name":"x/y"}}')[2], b"accepted\n")

    def test_policy_function(self):
        t = self.cfg.targets["app"]
        self.assertEqual(gate.admit_github(t, "ping", b"{}", "")[0], True)
        self.assertEqual(gate.admit_github(t, "pull_request", b"{}", "")[0], False)


# ── Graph ─────────────────────────────────────────────────────────────────────────────────────────────────


class Graph(Fixture):
    def test_validation_token_echoed_url_decoded_before_anything_else(self):
        token = "Validation: Token with spaces & symbols/+="
        q = urllib.parse.urlencode({"validationToken": token})
        # no body, no Content-Length: the handshake is answered before the body is even looked at
        h = headers()
        code, ctype, body = self.gate.handle_post("/graph/mail", q, h, gate._reader(io.BytesIO(b""), h))
        self.assertEqual((code, body.decode()), (200, token))
        self.assertTrue(ctype.startswith("text/plain"))
        self.assertEqual(self.rows(), [])

    def test_validation_on_unknown_target_is_404(self):
        h = headers()
        self.assertEqual(self.gate.handle_post("/graph/nope", "validationToken=x", h, gate._reader(io.BytesIO(b""), h))[0], 404)

    def test_matching_client_state_queued(self):
        body = json.dumps({"value": [{"clientState": "graph-client-state", "resource": "r1"},
                                     {"clientState": "graph-client-state", "resource": "r2"}]}).encode()
        self.assertEqual(self.post("/graph/mail", body, Content_Type="application/json")[0], 202)
        self.assertEqual(self.rows()[0]["state"], "queued")

    def test_one_wrong_client_state_refuses_the_batch(self):
        body = json.dumps({"value": [{"clientState": "graph-client-state"}, {"clientState": "forged"}]}).encode()
        self.assertEqual(self.post("/graph/mail", body)[0], 401)
        self.assertEqual(self.rows()[0]["verdict"], "refused")

    def test_missing_client_state_empty_batch_or_bad_json_refused(self):
        for body in (b'{"value":[{"resource":"r"}]}', b'{"value":[]}', b"not json", b'["x"]'):
            self.assertEqual(self.post("/graph/mail", body)[0], 401, body)


# ── Hold ──────────────────────────────────────────────────────────────────────────────────────────────────


class FakeForwarder:
    def __init__(self, outcomes):
        self.outcomes = list(outcomes)
        self.calls = []

    def send(self, target, hdrs, body):
        self.calls.append((target.name, hdrs, body))
        return self.outcomes.pop(0) if self.outcomes else gate.Outcome("delivered", 200, "")


class HoldAndWorker(Fixture):
    def _queue_one(self, delivery="d-1"):
        body = b'{"ref":"x"}'
        self.post("/github/builds", body, X_GitHub_Event="push", X_GitHub_Delivery=delivery, X_Hub_Signature_256=sign(body, ORG_SECRET))

    def _worker(self, cfg=None, outcomes=()):
        cfg = cfg or self.cfg
        f = FakeForwarder(outcomes)
        w = gate.Worker(cfg, self.queue, gate.Hold(cfg, self.queue), cfg.targets["builds"], f, threading.Event())
        return w, f

    def test_hold_file_keeps_deliveries_queued(self):
        self._queue_one()
        open(self.hold_file, "w").close()
        w, f = self._worker()
        self.assertFalse(w.step())
        self.assertEqual(f.calls, [])
        self.assertEqual(self.rows()[0]["state"], "queued")
        os.remove(self.hold_file)
        self.assertTrue(w.step())
        self.assertEqual(self.rows()[0]["state"], "delivered")

    def test_hold_from_values(self):
        self._queue_one()
        w, f = self._worker(cfg=self.load(hold=True))
        self.assertFalse(w.step())
        self.assertEqual(f.calls, [])

    def test_held_deliveries_are_still_accepted(self):
        open(self.hold_file, "w").close()
        self._queue_one()
        self.assertEqual(self.rows()[0]["state"], "queued")

    def test_hold_over_an_hour_alerts_and_survives_restart(self):
        open(self.hold_file, "w").close()
        hold = gate.Hold(self.cfg, self.queue)
        self.assertTrue(hold.on())
        self.clock.t += 30 * 60
        self.assertEqual([a["kind"] for a in gate.status(self.cfg, self.queue, hold)["alerts"]], [])
        self.queue.close()
        self.queue = gate.Queue(self.db, clock=self.clock)       # a restart keeps the hold clock
        hold = gate.Hold(self.cfg, self.queue)
        self.clock.t += 31 * 60
        st = gate.status(self.cfg, self.queue, hold)
        self.assertEqual([a["kind"] for a in st["alerts"]], ["hold"])
        self.assertTrue(st["hold"]["on"])
        with self.assertLogs("incoming-gate", "WARNING") as logs:
            gate.check_alerts(self.cfg, self.queue, hold)
        self.assertTrue(any("ALERT hold" in line for line in logs.output))

    def test_undelivered_over_15_minutes_alerts_naming_the_delivery(self):
        self._queue_one("d-stale")
        hold = gate.Hold(self.cfg, self.queue)
        self.clock.t += 14 * 60
        self.assertEqual(gate.status(self.cfg, self.queue, hold)["alerts"], [])
        self.clock.t += 2 * 60
        st = gate.status(self.cfg, self.queue, hold)
        self.assertEqual(st["alerts"][0]["kind"], "undelivered")
        self.assertEqual(st["alerts"][0]["deliveries"][0]["deliveryId"], "d-stale")
        self.assertGreater(st["oldestUndeliveredAgeSeconds"], 15 * 60)
        with self.assertLogs("incoming-gate", "WARNING") as logs:
            gate.check_alerts(self.cfg, self.queue, hold)
        self.assertTrue(any("ALERT undelivered" in line and "d-stale" in line for line in logs.output))

    def test_retry_then_delivered(self):
        self._queue_one()
        w, f = self._worker(outcomes=[gate.Outcome("retry", 503, "HTTP 503")])
        self.assertTrue(w.step())
        r = self.rows()[0]
        self.assertEqual((r["state"], r["attempts"], r["lastStatus"]), ("queued", 1, 503))
        self.assertFalse(w.step())                      # not due yet (backoff)
        self.clock.t += 10
        self.assertTrue(w.step())
        r = self.rows()[0]
        self.assertEqual((r["state"], r["attempts"]), ("delivered", 2))

    def test_permanent_failure_recorded(self):
        self._queue_one()
        w, _ = self._worker(outcomes=[gate.Outcome("failed", 400, "HTTP 400")])
        with self.assertLogs("incoming-gate", "ERROR"):
            w.step()
        r = self.rows()[0]
        self.assertEqual((r["state"], r["lastStatus"]), ("failed", 400))
        self.assertEqual(self.queue.requeue(state="failed"), 1)
        self.assertEqual(self.rows()[0]["state"], "queued")

    def _refuse_writes(self, name):
        """The queue refuses one outcome write the way a full volume does; returns the switch that lifts it."""
        real = getattr(self.queue, name)
        full = {"on": True}

        def write(*a, **k):
            if full["on"]:
                raise sqlite3.OperationalError("database or disk is full")
            return real(*a, **k)
        setattr(self.queue, name, write)
        return full

    def test_a_delivered_outcome_the_queue_refused_is_never_sent_again(self):
        self._queue_one()
        full = self._refuse_writes("mark_delivered")
        w, f = self._worker()
        with self.assertLogs("incoming-gate", "ERROR"), self.assertRaises(sqlite3.OperationalError):
            w.step()
        self.assertEqual(len(f.calls), 1)
        self.assertEqual(self.rows()[0]["state"], "queued")          # still due on disk
        with self.assertRaises(sqlite3.OperationalError):
            w.step()                                                 # the volume is still full: write again, send nothing
        self.assertEqual(len(f.calls), 1)
        full["on"] = False
        self.assertTrue(w.step())                                    # the kept outcome is written…
        self.assertEqual(len(f.calls), 1)                            # …and the receiver saw the delivery ONCE
        r = self.rows()[0]
        self.assertEqual((r["state"], r["attempts"]), ("delivered", 1))
        self.assertFalse(w.step())

    def test_a_retry_outcome_the_queue_refused_keeps_its_backoff(self):
        self._queue_one()
        full = self._refuse_writes("mark_retry")
        w, f = self._worker(outcomes=[gate.Outcome("retry", None, "TimeoutError: timed out")])
        with self.assertLogs("incoming-gate", "ERROR"), self.assertRaises(sqlite3.OperationalError):
            w.step()
        for _ in range(3):
            with self.assertRaises(sqlite3.OperationalError):
                w.step()
        self.assertEqual(len(f.calls), 1)                            # never re-sent while the outcome is unrecorded
        full["on"] = False
        self.assertTrue(w.step())
        r = self.rows()[0]
        self.assertEqual((r["state"], r["attempts"]), ("queued", 1))
        self.assertFalse(w.step())                                   # not due: the backoff was written
        self.assertEqual(len(f.calls), 1)

    def test_consecutive_failures_back_off_instead_of_a_fixed_second(self):
        w, _ = self._worker(cfg=self.load(queue={"backoffBaseSeconds": 5, "backoffMaxSeconds": 900}))
        pauses = [w.pause(False, failed=True) for _ in range(12)]
        self.assertGreaterEqual(pauses[0], 5)
        self.assertGreater(pauses[3], pauses[0])
        self.assertTrue(all(900 <= p <= 990 for p in pauses[-3:]), pauses)
        self.assertEqual(w.pause(True, failed=False), 0.0)          # work resets it
        self.assertEqual(w.pause(False, failed=False), 1.0)
        self.assertLess(w.pause(False, failed=True), 6)


# ── Durability ────────────────────────────────────────────────────────────────────────────────────────────


class Durability(Fixture):
    def test_queued_delivery_survives_restart_with_its_bytes(self):
        body = b'{"ref":"refs/heads/main"}\n  '
        self.post("/github/builds", body, X_GitHub_Event="push", X_GitHub_Delivery="d-9", X_Hub_Signature_256=sign(body, ORG_SECRET))
        self.queue.close()
        q2 = gate.Queue(self.db, clock=self.clock)
        try:
            row = q2.next_due("builds")
            self.assertIsNotNone(row)
            self.assertEqual(bytes(row[2]), body)
            self.assertEqual(row[6], "d-9")
        finally:
            q2.close()
        self.queue = gate.Queue(self.db, clock=self.clock)

    def test_the_probe_answers_while_the_queue_lock_is_held(self):
        # 2026-12-06: the probe asked through the shared lock, which the start-up maintenance pass held while it
        # scanned a ~2 GB queue; every probe timed out and the kubelet killed a healthy gate. The probe has its
        # own connection now, so a long holder of the queue lock cannot starve it.
        server = ThreadingHTTPServer(("127.0.0.1", 0), gate.make_admin_handler(self.cfg, self.queue, gate.Hold(self.cfg, self.queue)))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            with self.queue._lock:                       # what a long maintenance pass or /status holds
                c = http.client.HTTPConnection("127.0.0.1", server.server_address[1], timeout=2)
                c.request("GET", "/healthz")
                r = c.getresponse()
                self.assertEqual((r.status, json.loads(r.read())), (200, {"ok": True}))
                c.close()
        finally:
            server.shutdown()
            server.server_close()

    def test_the_probe_reports_a_queue_that_cannot_be_read(self):
        self.queue.ping()                                # an open queue answers
        q = gate.Queue(os.path.join(self.dir, "q2", "queue.db"), clock=self.clock)
        q._probe.close()                                 # a connection that cannot read raises, so /healthz is 503
        with self.assertRaises(sqlite3.ProgrammingError):
            q.ping()
        q._probe = sqlite3.connect(":memory:")           # not part of the scenario: lets close() release it
        q.close()

    def test_alerts_never_scan_the_table(self):
        # The monitor runs every minute (and once at start). Its reads must be the indexed ones; the proxy
        # counts scan the whole table and belong to /status alone.
        def scan(*_a, **_k):
            raise AssertionError("the alert pass scanned the table")
        self.queue.proxy_counts = scan
        self.queue.proxy_auth = scan
        self.queue.counts = scan
        gate.check_alerts(self.cfg, self.queue, gate.Hold(self.cfg, self.queue))

    def test_wal_and_full_sync(self):
        self.assertEqual(self.queue._x("PRAGMA journal_mode").fetchone()[0], "wal")
        self.assertEqual(self.queue._x("PRAGMA synchronous").fetchone()[0], 2)   # FULL


# ── Classification, backoff, lost ─────────────────────────────────────────────────────────────────────────


class Classification(unittest.TestCase):
    def test_classes(self):
        self.assertEqual(gate.classify(200).kind, "delivered")
        self.assertEqual(gate.classify(202).kind, "delivered")
        self.assertEqual(gate.classify(204).kind, "delivered")
        for s in (500, 502, 503, 504, 429):
            self.assertEqual(gate.classify(s).kind, "retry", s)
        for s in (400, 401, 403, 404, 410, 422, 301, 302):
            self.assertEqual(gate.classify(s).kind, "failed", s)
        self.assertEqual(gate.classify(None, "ConnectionRefusedError").kind, "retry")

    def test_backoff_doubles_and_caps(self):
        no_jitter = lambda: 0.0
        self.assertEqual([gate.backoff(n, 5, 900, no_jitter) for n in (1, 2, 3, 4)], [5, 10, 20, 40])
        self.assertEqual(gate.backoff(30, 5, 900, no_jitter), 900)
        self.assertLessEqual(gate.backoff(1, 5, 900, lambda: 1.0), 5.5)


class Lost(Fixture):
    def test_seven_days_undelivered_becomes_lost_never_dropped(self):
        body = b"{}"
        self.post("/github/builds", body, X_GitHub_Event="push", X_GitHub_Delivery="d-old", X_Hub_Signature_256=sign(body, ORG_SECRET))
        self.clock.t += 7 * 86400 - 60
        self.assertEqual(self.queue.expire(self.cfg.retention_seconds, self.cfg.record_retention_seconds), [])
        self.assertEqual(self.rows()[0]["state"], "queued")
        self.clock.t += 120
        with self.assertLogs("incoming-gate", "ERROR") as logs:
            gate.check_alerts(self.cfg, self.queue, gate.Hold(self.cfg, self.queue))
        self.assertTrue(any("LOST" in line and "d-old" in line for line in logs.output))
        r = self.rows()[0]
        self.assertEqual(r["state"], "lost")
        self.assertIsNone(self.queue.next_due("builds"))
        self.assertEqual(self.queue.counts().get("lost"), 1)
        # the record stays (until the record window), the body is gone, so it cannot be re-queued blind
        self.assertEqual(self.queue.requeue(state="lost"), 0)
        self.clock.t += 30 * 86400
        self.queue.expire(self.cfg.retention_seconds, self.cfg.record_retention_seconds)
        self.assertEqual(self.rows(), [])

    def test_delivered_rows_keep_no_body_after_the_window(self):
        body = b"{}"
        self.post("/github/builds", body, X_GitHub_Event="push", X_Hub_Signature_256=sign(body, ORG_SECRET))
        rid = self.rows()[0]["id"]
        self.queue.mark_delivered(rid, 200)
        self.clock.t += 8 * 86400
        self.queue.expire(self.cfg.retention_seconds, self.cfg.record_retention_seconds)
        self.assertEqual(self.rows()[0]["state"], "delivered")
        self.assertIsNone(self.queue._x("SELECT body FROM deliveries WHERE id=?", (rid,)).fetchone()[0])


    def fill(self, n: int, age_days: float, body) -> None:
        self.queue._db.execute("BEGIN")
        for i in range(n):
            self.queue._db.execute(
                "INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,body)"
                " VALUES('github','builds','push','r',?,'accepted','delivered',?)",
                (self.clock.t - age_days * 86400 + i // 3, body))   # // 3: several rows share a received_at
        self.queue._db.execute("COMMIT")

    def bodies(self) -> int:
        return self.queue._x("SELECT COUNT(*) FROM deliveries WHERE body IS NOT NULL").fetchone()[0]

    def expire(self) -> None:
        self.queue.expire(self.cfg.retention_seconds, self.cfg.record_retention_seconds)

    def test_the_minute_pass_reads_only_rows_that_crossed_the_line(self):
        # MeshWeaver#9376: the pass must cost what crossed the window since the last one, not the records kept.
        def work_of_one_pass(old_records: int) -> int:
            self.queue._x("DELETE FROM deliveries")
            self.queue.set_meta(gate.BODIES_DROPPED_TO, None)
            self.fill(old_records, 20, None)
            self.expire()                        # the catch-up: visits the old records once
            self.fill(5, 7.001, b"x")
            steps = [0]

            def tick():
                steps[0] += 1
                return 0

            self.queue._db.set_progress_handler(tick, 10)
            try:
                self.expire()
            finally:
                self.queue._db.set_progress_handler(None, 0)
            self.assertEqual(self.bodies(), 0, "the bodies past the window are dropped")
            return steps[0]

        few, many = work_of_one_pass(100), work_of_one_pass(20000)
        self.assertLess(many, few * 3 + 10, f"the pass's work grew with the older records: {few} → {many} steps")

    def test_the_minute_pass_does_not_grow_with_the_backlog(self):
        # 2026-12-24: the lost check and the alert read (and sorted) every waiting delivery each minute, under the
        # queue lock, so a backlog blocked the intake, the proxy and the workers that had to drain it.
        def work_of_one_pass(waiting: int) -> int:
            self.queue._x("DELETE FROM deliveries")
            self.queue._db.execute("BEGIN")
            for i in range(waiting):
                at = self.clock.t - 86400 + i
                self.queue._db.execute(
                    "INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,next_attempt_at,body)"
                    " VALUES('github','builds','push',?,?,'accepted','queued',?,x'00')", (f"d{i}", at, at))
            self.queue._db.execute("COMMIT")
            steps = [0]

            def tick():
                steps[0] += 1
                return 0

            self.queue._db.set_progress_handler(tick, 10)
            try:
                with self.assertLogs("incoming-gate", "WARNING") as logs:
                    gate.check_alerts(self.cfg, self.queue, gate.Hold(self.cfg, self.queue))
            finally:
                self.queue._db.set_progress_handler(None, 0)
            self.assertTrue(any("undelivered" in line and "d0,d1," in line for line in logs.output), logs.output)
            return steps[0]

        few, many = work_of_one_pass(500), work_of_one_pass(20000)
        self.assertLess(many, few * 2, f"the pass's work grew with the backlog: {few} → {many} steps")

    def test_the_alert_sees_an_old_delivery_awaiting_its_retry_behind_a_full_front(self):
        # It is due in the future, so every due delivery sorts before it: more of them than the alert reads hid it.
        self.queue._db.execute("BEGIN")
        for i in range(gate.STALE_FRONT + 50):
            at = self.clock.t - 3600 + i
            self.queue._db.execute("INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,next_attempt_at,body)"
                                   " VALUES('github','builds','push',?,?,'accepted','queued',?,x'00')", (f"d{i}", at, at))
        self.queue._db.execute("INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,attempts,next_attempt_at,body)"
                               " VALUES('github','builds','push','stuck',?,'accepted','queued',9,?,x'00')",
                               (self.clock.t - 86400, self.clock.t + 600))
        self.queue._db.execute("COMMIT")
        found = self.queue.stale_undelivered(900, ["builds"])
        self.assertEqual((found[0][2], found[1][2], len(found)), ("stuck", "d0", 20))

    def test_the_batches_drop_every_expired_body_and_no_other(self):
        self.fill(2 * gate.DROP_BATCH + 7, 8, b"x")   # ends inside a batch and inside a group of equal times
        self.fill(4, 1, b"x")
        self.expire()
        self.assertEqual(self.bodies(), 4)

    def test_a_pass_stops_at_its_time_and_the_next_one_goes_on(self):
        self.fill(3 * gate.DROP_BATCH, 8, b"x")
        with unittest.mock.patch.object(gate, "DROP_SECONDS", 0.0):
            self.expire()
            self.assertEqual(self.bodies(), 2 * gate.DROP_BATCH, "one batch per pass when there is no time left")
            self.queue.close()                    # the mark survives a restart
            self.queue = gate.Queue(self.db, clock=self.clock)
            self.expire()
            self.expire()
        self.assertEqual(self.bodies(), 0)

    def test_finding_a_batch_reads_no_row(self):
        plan = " ".join(r[-1] for r in self.queue._x(
            "EXPLAIN QUERY PLAN SELECT received_at, id FROM deliveries WHERE (received_at, id) > (?, ?) AND received_at<=?"
            " ORDER BY received_at, id LIMIT ?", (0, 0, 1, 1)).fetchall())
        self.assertIn("COVERING INDEX deliveries_received", plan)
        self.assertNotIn("TEMP B-TREE", plan)

    def test_the_schema_adds_no_index(self):
        # SCHEMA runs before the servers listen, and a new index is built there by reading every row of an existing
        # queue. On 2026-12-24 one outlasted the start-up probe and the gate did not listen for ten minutes.
        found = {r[0] for r in self.queue._x("SELECT name FROM sqlite_master WHERE type='index' AND sql IS NOT NULL").fetchall()}
        self.assertEqual(found, {"deliveries_due", "deliveries_received"})


# ── Forwarding, byte for byte, through a CONNECT proxy ────────────────────────────────────────────────────


class Receiver(BaseHTTPRequestHandler):
    seen: list = []
    answer = 202

    def log_message(self, *a):
        pass

    def do_POST(self):
        n = int(self.headers["Content-Length"])
        raw_headers = [(k, v.encode("latin-1")) for k, v in self.headers.items()]
        Receiver.seen.append((self.path, raw_headers, self.rfile.read(n)))
        self.send_response(Receiver.answer)
        self.send_header("Content-Length", "0")
        self.end_headers()


class ConnectProxy(BaseHTTPRequestHandler):
    """A CONNECT-only proxy, as tailscaled's outbound HTTP proxy is."""
    tunnels: list = []

    def log_message(self, *a):
        pass

    def do_CONNECT(self):
        host, port = self.path.rsplit(":", 1)
        ConnectProxy.tunnels.append(self.path)
        try:
            up = socket.create_connection((host, int(port)))
        except OSError:
            self.send_response(502)    # as tailscaled answers a tunnel it cannot open
            self.end_headers()
            return
        self.send_response(200)
        self.end_headers()
        a, b = self.connection, up

        def pump(src, dst):
            try:
                while True:
                    data = src.recv(65536)
                    if not data:
                        break
                    dst.sendall(data)
            except OSError:
                pass
            finally:
                try:
                    dst.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        t = threading.Thread(target=pump, args=(b, a), daemon=True)
        t.start()
        pump(a, b)
        t.join(5)
        up.close()

    def do_POST(self):   # a plain absolute-URI request is NOT forwarded (tailscaled does not either)
        self.send_response(405)
        self.end_headers()


def _serve(handler):
    srv = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class Forwarding(Fixture):
    def setUp(self):
        super().setUp()
        Receiver.seen, Receiver.answer, ConnectProxy.tunnels = [], 202, []
        self.recv = _serve(Receiver)
        self.proxy = _serve(ConnectProxy)

    def tearDown(self):
        for srv in (self.recv, self.proxy):
            srv.shutdown()
            srv.server_close()
        super().tearDown()

    def _target(self):
        # the plain-HTTP receiver stands in for the TLS one (the e2e test proves TLS); load_config refuses http://
        return gate.Target(name="builds", source="github", url=f"http://localhost:{self.recv.server_port}/api/hooks/Hosting/PlatformBuilds?x=1",
                           secret_files=(self.files["org"],), events=("push",))

    def test_body_and_listed_headers_preserved_byte_for_byte_through_the_proxy(self):
        body = '{"ref":"refs/heads/main","msg":"café ✓"}\r\n\t '.encode("utf-8") + bytes(range(256))
        sig = sign(body, ORG_SECRET)
        sig1 = "sha1=" + hmac.new(ORG_SECRET, body, hashlib.sha1).hexdigest()
        original = {
            "Content-Type": "application/json; charset=utf-8",
            "User-Agent": "GitHub-Hookshot/abc123",
            "X-GitHub-Event": "push",
            "X-GitHub-Delivery": "72d3162e-cc78-11e3-81ab-4c9367dc0958",
            "X-GitHub-Hook-ID": "292430182",
            "X-GitHub-Hook-Installation-Target-Type": "organization",
            "X-GitHub-Hook-Installation-Target-ID": "79929171",
            "X-Hub-Signature-256": sig,
            "X-Hub-Signature": sig1,
        }
        self.post("/github/builds", body, Cookie="must-not-travel", Authorization="must-not-travel",
                  **{k.replace("-", "_"): v for k, v in original.items()})
        cfg = self.load(proxy=f"127.0.0.1:{self.proxy.server_port}")
        row = self.queue.next_due("builds")
        out = gate.Forwarder(cfg).send(self._target(), json.loads(row[1]), bytes(row[2]))
        self.assertEqual(out.kind, "delivered", out.error)
        self.assertEqual(ConnectProxy.tunnels, [f"localhost:{self.recv.server_port}"])
        path, got, got_body = Receiver.seen[0]
        self.assertEqual(path, "/api/hooks/Hosting/PlatformBuilds?x=1")
        self.assertEqual(got_body, body)
        got_map = {k.lower(): v for k, v in got}
        for k, v in original.items():
            self.assertEqual(got_map.get(k.lower()), v.encode("latin-1"), k)
        self.assertNotIn("cookie", got_map)
        self.assertNotIn("authorization", got_map)
        # the receiver's own HMAC check still verifies
        self.assertTrue(gate.verify_github_signature(got_body, got_map["x-hub-signature-256"].decode(), [ORG_SECRET]))

    def test_receiver_answers_are_classified(self):
        for answer, kind in ((503, "retry"), (429, "retry"), (404, "failed"), (302, "failed"), (200, "delivered")):
            Receiver.answer = answer
            out = gate.Forwarder(self.cfg).send(self._target(), [["Content-Type", "application/json"]], b"{}")
            self.assertEqual(out.kind, kind, answer)

    def test_connect_via_tunnels_to_the_via_host_and_keeps_the_receivers_name(self):
        # the receiver's name does not resolve; only the via host reaches it (a Headscale extraRecords name)
        t = gate.Target(name="memex", source="github", url="http://receiver.invalid/api/email",
                        secret_files=("x",), events=("push",), connect_via=f"localhost:{self.recv.server_port}")
        cfg = self.load(proxy=f"127.0.0.1:{self.proxy.server_port}")
        out = gate.Forwarder(cfg).send(t, [["Content-Type", "application/json"]], b"{}")
        self.assertEqual(out.kind, "delivered", out.error)
        self.assertEqual(ConnectProxy.tunnels, [f"localhost:{self.recv.server_port}"])
        path, got, _ = Receiver.seen[0]
        self.assertEqual(path, "/api/email")
        self.assertEqual({k.lower(): v for k, v in got}["host"], b"receiver.invalid")

    def test_connect_via_without_a_proxy_dials_the_via_host(self):
        t = gate.Target(name="memex", source="github", url="http://receiver.invalid/x",
                        secret_files=("x",), events=("push",), connect_via=f"localhost:{self.recv.server_port}")
        self.assertEqual(gate.Forwarder(self.cfg).send(t, [], b"{}").kind, "delivered")
        self.assertEqual({k.lower(): v for k, v in Receiver.seen[0][1]}["host"], b"receiver.invalid")

    def test_tls_through_the_tunnel_names_the_receiver_not_the_via_host(self):
        # the https branch: CONNECT to the via host through the proxy, then TLS with SNI = the receiver's name.
        # A recording context stands in for TLS (it returns the socket unwrapped, so the plain receiver answers).
        names = []

        class Recording:
            def wrap_socket(self, sock, server_hostname=None):
                names.append(server_hostname)
                return sock

        t = gate.Target(name="memex", source=gate.PROXY, url="https://receiver.invalid",
                        connect_via=f"localhost:{self.recv.server_port}")
        cfg = self.load(proxy=f"127.0.0.1:{self.proxy.server_port}")
        f = gate.Forwarder(cfg)
        f._context = lambda target: Recording()
        conn = f.connection(t, 5)
        self.assertIsInstance(conn, gate._HTTPSConnection)
        conn.request("POST", "/x", body=b"{}", headers={"Host": "receiver.invalid"})
        self.assertEqual(conn.getresponse().status, 202)
        conn.close()
        self.assertEqual(ConnectProxy.tunnels, [f"localhost:{self.recv.server_port}"])
        self.assertEqual(names, ["receiver.invalid"])

    def test_tls_without_connect_via_names_the_url_host(self):
        names = []

        class Recording:
            def wrap_socket(self, sock, server_hostname=None):
                names.append(server_hostname)
                return sock

        t = gate.Target(name="c", source=gate.PROXY, url=f"https://localhost:{self.recv.server_port}")
        f = gate.Forwarder(self.load(proxy=f"127.0.0.1:{self.proxy.server_port}"))
        f._context = lambda target: Recording()
        conn = f.connection(t, 5)
        conn.request("POST", "/x", body=b"{}")
        self.assertEqual(conn.getresponse().status, 202)
        conn.close()
        self.assertEqual((ConnectProxy.tunnels, names), ([f"localhost:{self.recv.server_port}"], ["localhost"]))

    def test_dial_defaults_to_the_url_port(self):
        t = gate.Target(name="m", source=gate.PROXY, url="https://systemorph.net.example.com",
                        connect_via="control.net.example.com")
        self.assertEqual(t.dial, ("control.net.example.com", 443))
        self.assertEqual(gate.Target(name="m", source=gate.PROXY, url="https://a.example.com:8443").dial,
                         ("a.example.com", 8443))

    def test_unreachable_receiver_is_retried(self):
        t = gate.Target(name="x", source="github", url="http://127.0.0.1:1/x", secret_files=("x",), events=("push",))
        self.assertEqual(gate.Forwarder(self.cfg).send(t, [], b"{}").kind, "retry")


# ── Config refusals ───────────────────────────────────────────────────────────────────────────────────────


class Config(Fixture):
    def _refused(self, **override):
        with self.assertRaises(gate.ConfigError):
            self.load(**override)

    def test_refusals(self):
        self._refused(targets=[])
        t = self.raw["targets"]
        self._refused(targets=[dict(t[0], secretFiles=[])])
        self._refused(targets=[dict(t[0], secretFiles=[os.path.join(self.dir, "absent")])])
        self._refused(targets=[dict(t[2], clientStateFile="")])
        self._refused(targets=[dict(t[0], url="http://control.example.com/x")])
        self._refused(targets=[dict(t[0], name="Bad_Name")])
        self._refused(targets=[t[0], t[0]])
        self._refused(targets=[dict(t[0], source="gitlab")])
        self._refused(targets=[dict(t[0], events=[])])
        self._refused(proxy="not a proxy")


# ── Proxy targets: synchronous machine calls to control ─────────────────────────────────────────────────


PROXY_ROUTES = [
    {"method": "GET", "path": "/api/version"},
    {"method": "GET", "path": "/health"},
    {"method": "PUT", "path": "/api/builds/seeds/"},
    {"method": "GET", "path": "/api/builds/channels/"},
    {"method": "POST", "path": "/api/hooks/Hosting/PlatformBuilds"},
    {"method": "GET", "path": "/api/slow"},
    {"method": "GET", "path": "/api/big"},
    {"method": "GET", "path": "/api/stream"},
    {"method": "GET", "path": "/api/block"},
    {"method": "HEAD", "path": "/api/version"},
]


def proxy_target(**kv):
    return dict({"name": "control", "source": "proxy", "upstream": "https://control.net.example.com", "routes": PROXY_ROUTES}, **kv)


class NormalisePath(unittest.TestCase):
    def test_plain_paths_pass_and_decode(self):
        self.assertEqual(gate.normalise_path("/control/api/version"), "/control/api/version")
        self.assertEqual(gate.normalise_path("/control/api/builds/seeds/blobs/sha256:ab12"), "/control/api/builds/seeds/blobs/sha256:ab12")
        self.assertEqual(gate.normalise_path("/control/api/builds/seeds/"), "/control/api/builds/seeds/")
        self.assertEqual(gate.normalise_path("/control/a%20b"), "/control/a b")
        self.assertEqual(gate.normalise_path("/control/caf%C3%A9"), "/control/café")

    def test_every_escape_attack_is_refused(self):
        for raw in ("/control/api/version/../../admin", "/control/api/../admin", "/control/./api/version", "/control/api/..",
                    "/control/api/..;/admin", "/control/%2e%2e/admin", "/control/%2E%2E/admin", "/control/.%2e/admin",
                    "/control/api%2fversion", "/control/api%2Fversion", "/control/api%5cversion", "/control/%252e%252e/admin",
                    "/control//api/version", "//control/api/version", "/control/api\\..\\admin", "/control/api\\version",
                    "/control/api\x00/version", "/control/api%00/version", "/control/api%0a/version", "/control/api%7f",
                    "/control/%c0%ae%c0%ae/admin", "/control/%c0%af", "/control/%e0%80%ae", "/control/%ff",
                    "/control/api%", "/control/api%2", "/control/api%zz", "/control/api version", "/control/apí",
                    "control/api/version", "http://evil.example.com/control/api/version", "*", "/control/api#frag"):
            self.assertIsNone(gate.normalise_path(raw), repr(raw))


class ProxyConfig(Fixture):
    def test_defaults(self):
        cfg = self.load(targets=[proxy_target()], publicHost="hooks.example.com")
        t = cfg.targets["control"]
        self.assertEqual((t.url, t.max_body_bytes, t.max_response_bytes, t.timeout_seconds, t.max_concurrent),
                         ("https://control.net.example.com", 32 * 1024 * 1024, 32 * 1024 * 1024, 120.0, 32))
        self.assertTrue(t.routes[2].prefix and not t.routes[0].prefix)

    def test_refusals(self):
        def refused(msg, **override):
            with self.assertRaises(gate.ConfigError) as e:
                self.load(**dict({"publicHost": "hooks.example.com"}, **override))
            self.assertIn(msg, str(e.exception))
        refused("no routes", targets=[proxy_target(routes=[])])
        refused("must start with '/'", targets=[proxy_target(routes=[{"method": "GET", "path": "api/version"}])])
        refused("not a normalised path", targets=[proxy_target(routes=[{"method": "GET", "path": "/api/../admin"}])])
        refused("not a normalised path", targets=[proxy_target(routes=[{"method": "GET", "path": "/api//x"}])])
        refused("not a normalised path", targets=[proxy_target(routes=[{"method": "GET", "path": "/api/%2e"}])])
        refused("admits every path", targets=[proxy_target(routes=[{"method": "GET", "path": "/"}])])
        refused("is not one of", targets=[proxy_target(routes=[{"method": "get", "path": "/api/version"}])])
        refused("is not one of", targets=[proxy_target(routes=[{"method": "CONNECT", "path": "/api/version"}])])
        refused("must be https://", targets=[proxy_target(upstream="http://control.net.example.com")])
        refused("must be https://", targets=[proxy_target(upstream="https://control.net.example.com/api")])
        refused("must be https://", targets=[proxy_target(upstream="https://user@control.net.example.com")])
        refused("webhook prefix", targets=[proxy_target(name="github")])
        refused("valid port", targets=[proxy_target(upstream="https://control.net.example.com:70000")])
        refused("valid port", targets=[proxy_target(upstream="https://control.net.example.com:0")])
        refused("positive whole number", targets=[proxy_target(maxBodyBytes=0)])
        refused("positive whole number", targets=[proxy_target(maxBodyBytes=1.5)])
        refused("positive whole number", targets=[proxy_target(timeoutSeconds=0.5)])
        refused("positive whole number", targets=[proxy_target(maxConcurrent="4")])
        refused("positive whole number", targets=[proxy_target(maxConcurrent=True)])
        refused("not a normalised path", targets=[proxy_target(routes=[{"method": "GET", "path": "/api/..;x"}])])
        refused("publicHost", targets=[proxy_target()], publicHost="")
        refused("not a CIDR", targets=[proxy_target()], trustedProxies=["10.0.0.1/8"])
        refused("connectVia", targets=[proxy_target(connectVia="https://control.net.example.com")])
        refused("connectVia", targets=[proxy_target(connectVia="Control.net.example.com")])
        refused("connectVia", targets=[proxy_target(connectVia="control.net.example.com:0")])
        refused("connectVia", targets=[proxy_target(connectVia="control.net.example.com:70000")])
        refused("connectVia", targets=[proxy_target(connectVia="10.42.0.11")])

    def test_connect_via_is_read_and_shown(self):
        cfg = self.load(targets=[proxy_target(connectVia="control.net.example.com")], publicHost="hooks.example.com")
        t = cfg.targets["control"]
        self.assertEqual((t.connect_via, t.dial), ("control.net.example.com", ("control.net.example.com", 443)))
        self.assertEqual(self.load(targets=[proxy_target()], publicHost="hooks.example.com").targets["control"].connect_via, "")


INBOX_ANSWER = b'{"status":"accepted","signature":"verified","sender":null}'


class Upstream(BaseHTTPRequestHandler):
    """The receiver behind a proxy target (plain HTTP in the unit tests; the e2e test proves TLS)."""
    server_version = "upstream-banner/1.0"
    sys_version = ""
    seen: list = []
    release = threading.Event()
    big = 1024
    on_request = None   # runs after the request was read, before it is answered

    def log_message(self, *a):
        pass

    def _record(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        Upstream.seen.append((self.command, self.path, [(k, v) for k, v in self.headers.items()], body))
        return body

    def do_GET(self):
        self._record()
        p = self.path.split("?")[0]
        if p == "/api/slow":
            time.sleep(2)
        if p == "/api/block":
            Upstream.release.wait(10)
        if p == "/api/stream":   # close-delimited, no Content-Length, larger than the cap
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"x" * (Upstream.big + 100))
            return
        body = b'{"version":"1.2.3"}' if p != "/api/big" else b"y" * (Upstream.big + 1)
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Set-Cookie", "session=must-not-travel")
        self.send_header("Set-Cookie", "second=must-not-travel")
        self.send_header("set-cookie2", "legacy=must-not-travel")
        self.send_header("Keep-Alive", "timeout=5")
        self.send_header("Connection", "X-Hop")
        self.send_header("X-Hop", "named by Connection")
        self.send_header("X-Request-Id", "kept")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    do_HEAD = do_GET

    def do_PUT(self):
        body = self._record()
        if Upstream.on_request:
            Upstream.on_request()
        if self.path == "/api/hooks/chunked":   # as the portal's inbox answers: chunked, no Content-Length
            self.protocol_version = "HTTP/1.1"
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.wfile.write(b"%x\r\n%s\r\n0\r\n\r\n" % (len(INBOX_ANSWER), INBOX_ANSWER))
            return
        out = hashlib.sha256(body).hexdigest().encode()
        self.send_response(201)
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_POST = do_PUT


class ProxyFixture(Fixture):
    """An upstream, a CONNECT proxy and the gate's public port — no tests of its own."""

    def setUp(self):
        super().setUp()
        Upstream.seen, ConnectProxy.tunnels = [], []
        Upstream.release = threading.Event()
        Upstream.on_request = None
        self.up = _serve(Upstream)
        self.tunnel = _serve(ConnectProxy)
        self.servers = [self.up, self.tunnel]
        self.start()

    def start(self, **target_override):
        cfg = self.load(targets=[proxy_target(**target_override)] + self.raw["targets"], publicHost="hooks.example.com",
                        proxy=f"127.0.0.1:{self.tunnel.server_port}", **getattr(self, "extra", {}))
        t = cfg.targets["control"]
        # load_config admits https:// only; the unit tests' receiver is plain HTTP (the e2e test proves TLS)
        targets = dict(cfg.targets, control=dataclasses.replace(t, url=f"http://localhost:{self.up.server_port}"))
        self.cfg = dataclasses.replace(cfg, targets=targets)
        self.gate = gate.Gate(self.cfg, self.queue, verifier=getattr(self, "verifier", None))
        if hasattr(self, "front"):
            self.front.shutdown()
            self.front.server_close()
            self.servers.remove(self.front)
        self.front = _serve(gate.make_public_handler(self.gate))
        self.servers.append(self.front)

    def tearDown(self):
        Upstream.release.set()
        for srv in self.servers:
            srv.shutdown()
            srv.server_close()
        super().tearDown()

    def call(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.front.server_port, timeout=10)
        try:
            c.request(method, path, body=body, headers=headers or {})
            r = c.getresponse()
            return r.status, {k.lower(): v for k, v in r.getheaders()}, r.read()
        finally:
            c.close()

    def send_raw(self, request_line: bytes):
        """A request sent byte for byte — http.client would refuse to send most of the attacks."""
        s = socket.create_connection(("127.0.0.1", self.front.server_port), timeout=10)
        try:
            s.sendall(request_line + b"\r\nHost: hooks.example.com\r\nContent-Length: 0\r\n\r\n")
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            return int(data.split(b" ", 2)[1])
        finally:
            s.close()

    def proxy_rows(self, n: int | None = None):
        """The proxied-request records. The gate writes a record right AFTER the answer's last byte (its duration
        includes the answer), so a caller that has its answer can be ahead of it: wait for the `n` expected."""
        rows = []
        for _ in range(200):
            rows = [r for r in self.rows() if r["source"] == "proxy"]
            if n is None or len(rows) >= n:
                break
            time.sleep(0.025)
        return rows


class Proxying(ProxyFixture):
    # the allowlist

    def test_exact_route_is_proxied_and_answered_with_the_receivers_answer(self):
        code, hdrs, body = self.call("GET", "/control/api/version?pretty=1&x=%2F")
        self.assertEqual((code, body), (200, b'{"version":"1.2.3"}'))
        method, path, _, _ = Upstream.seen[0]
        self.assertEqual((method, path), ("GET", "/api/version?pretty=1&x=%2F"))
        self.assertEqual(ConnectProxy.tunnels, [f"localhost:{self.up.server_port}"])

    def test_prefix_route_streams_the_body_byte_for_byte(self):
        body = bytes(range(256)) * 4096 + b"tail"   # 1 MiB + 4
        code, _, answer = self.call("PUT", "/control/api/builds/seeds/blobs/sha256:abc", body,
                                    {"Content-Type": "application/octet-stream", "X-Seed-Signature": "sha256=feed"})
        self.assertEqual((code, answer), (201, hashlib.sha256(body).hexdigest().encode()))
        self.assertEqual(Upstream.seen[0][3], body)

    def test_prefix_does_not_match_its_parent_or_a_sibling(self):
        self.assertEqual(self.call("PUT", "/control/api/builds/seeds", b"x")[0], 404)
        self.assertEqual(self.call("PUT", "/control/api/builds/seedsX/y", b"x")[0], 404)
        self.assertEqual(self.call("GET", "/control/api/version/extra")[0], 404)
        self.assertEqual(Upstream.seen, [])

    def test_method_mismatch_and_unlisted_paths_are_404_and_never_reach_the_receiver(self):
        for m, p in (("POST", "/control/api/version"), ("DELETE", "/control/api/builds/seeds/x"), ("GET", "/control/api/builds/seeds/x"),
                     ("GET", "/control/admin"), ("GET", "/control/"), ("GET", "/control"), ("PATCH", "/control/health"),
                     ("GET", "/nope/api/version")):
            self.assertEqual(self.call(m, p, b"" if m != "GET" else None)[0], 404, (m, p))
        self.assertEqual(Upstream.seen, [])
        # `/control` (no '/') and `/nope/…` name no proxy target: the webhook side answers them, unrecorded
        rows = self.proxy_rows(6)
        self.assertEqual(len(rows), 6)
        self.assertTrue(all(r["verdict"] == "refused" for r in rows))

    def test_a_refused_request_with_a_body_still_gets_its_answer(self):
        # off the allowlist with a 4 MiB body: the gate reads and drops the body, so the caller reads the 404
        big = b"z" * (4 * 1024 * 1024)
        self.assertEqual(self.call("POST", "/control/api/admin", big)[0], 404)
        self.assertEqual(self.call("PUT", "/control/api/../x", big)[0], 404)
        self.assertEqual(Upstream.seen, [])

    def test_a_content_length_that_is_not_ascii_digits_still_gets_the_refusal(self):
        # U+00B2 passes str.isdigit() and int() refuses it; a full-width digit int() would accept. Neither may
        # raise before the refusal: the caller reads the 404, never a reset.
        for value in ("\u00b2".encode(), "\uff11".encode()):
            s = socket.create_connection(("127.0.0.1", self.front.server_port), timeout=10)
            try:
                s.sendall(b"POST /control/api/admin HTTP/1.1\r\nHost: hooks.example.com\r\nContent-Length: " + value +
                          b"\r\nConnection: close\r\n\r\n")
                data = b""
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    data += chunk
            finally:
                s.close()
            self.assertTrue(data.startswith(b"HTTP/1."), data[:80])
            self.assertEqual(int(data.split(b" ", 2)[1]), 404)
        self.assertEqual(Upstream.seen, [])

    def test_every_normalisation_attack_is_404_at_the_gate(self):
        for target in (b"/control/api/version/../../admin", b"/control/api/builds/channels/../../../admin",
                       b"/control/api/builds/channels/%2e%2e/%2e%2e/admin", b"/control/api/builds/channels/..%2fadmin",
                       b"/control/api/builds/channels/x%2f..%2f..%2fadmin", b"/control/api/builds/channels//admin",
                       b"/control/api/builds/channels/..\\..\\admin", b"/control/api/builds/channels/x%00",
                       b"/control/api/builds/channels/%c0%ae%c0%ae/admin", b"/control/api/builds/channels/%252e%252e/admin",
                       b"/control/api/builds/channels/..;/admin", b"/%63ontrol/api/version"):
            self.assertEqual(self.send_raw(b"GET " + target + b" HTTP/1.1"), 404, target)
        self.assertEqual(self.send_raw(b"GET /control/api/version?" + b"a" * 3000 + b" HTTP/1.1"), 414)
        self.assertEqual(self.send_raw(b"GET /control/api/version?a=<b> HTTP/1.1"), 400)
        self.assertEqual(Upstream.seen, [])

    # headers, both directions

    def test_request_headers_pass_through_except_forwarding_hop_by_hop_and_cookie(self):
        self.call("POST", "/control/api/hooks/Hosting/PlatformBuilds", b'{"a":1}', {
            "Authorization": "Bearer oidc-token", "X-Signature-256": "sha256=abc", "Content-Type": "application/json",
            "X-Forwarded-For": "6.6.6.6", "X-Forwarded-Host": "evil.example.com", "X-Forwarded-Proto": "http",
            "X-Forwarded-Prefix": "/x", "Forwarded": "for=6.6.6.6", "X-Real-IP": "6.6.6.6", "Cookie": "session=1",
            "Connection": "close, X-Secret-Hop", "X-Secret-Hop": "1", "Keep-Alive": "300", "Proxy-Authorization": "Basic x",
            "Upgrade": "h2c", "TE": "trailers"})
        _, _, got, body = Upstream.seen[0]
        h = {}
        for k, v in got:
            h.setdefault(k.lower(), []).append(v)
        self.assertEqual(body, b'{"a":1}')
        self.assertEqual(h["authorization"], ["Bearer oidc-token"])
        self.assertEqual(h["x-signature-256"], ["sha256=abc"])
        self.assertEqual(h["content-type"], ["application/json"])
        self.assertEqual(h["x-forwarded-for"], ["127.0.0.1"])       # the socket peer, not the client's claim
        self.assertEqual(h["x-forwarded-proto"], ["https"])
        self.assertEqual(h["x-forwarded-host"], ["hooks.example.com"])
        self.assertEqual(h["host"], [f"localhost:{self.up.server_port}"])
        for gone in ("x-forwarded-prefix", "forwarded", "x-real-ip", "cookie", "x-secret-hop", "keep-alive",
                     "proxy-authorization", "upgrade", "te"):
            self.assertNotIn(gone, h)

    def test_a_trusted_proxys_real_ip_names_the_client_and_an_untrusted_one_is_ignored(self):
        self.extra = {"trustedProxies": ["127.0.0.0/8"]}
        self.start()
        self.call("GET", "/control/api/version", headers={"X-Real-IP": "203.0.113.7", "X-Forwarded-For": "6.6.6.6"})
        self.call("GET", "/control/api/version", headers={"X-Real-IP": "not an address"})
        self.extra = {"trustedProxies": ["10.0.0.0/8", "2001:db8::/32"]}
        self.start()
        self.call("GET", "/control/api/version", headers={"X-Real-IP": "203.0.113.7"})
        xff = [dict((k.lower(), v) for k, v in h)["x-forwarded-for"] for _, _, h, _ in Upstream.seen]
        self.assertEqual(xff, ["203.0.113.7", "127.0.0.1", "127.0.0.1"])

    def test_response_headers_drop_server_cookies_and_hop_by_hop(self):
        c = http.client.HTTPConnection("127.0.0.1", self.front.server_port, timeout=10)
        c.request("GET", "/control/api/version")
        names = [k.lower() for k, _ in c.getresponse().getheaders()]
        c.close()
        self.assertFalse([n for n in names if n.startswith("set-cookie")], names)   # every value, not only the first
        code, h, _ = self.call("GET", "/control/api/version")
        self.assertEqual(code, 200)
        self.assertEqual(h["x-request-id"], "kept")
        self.assertEqual(h["content-type"], "application/json")
        self.assertEqual(h["content-length"], str(len(b'{"version":"1.2.3"}')))
        self.assertEqual(h["server"].strip(), "incoming-gate")               # the gate's own banner, never the receiver's
        for gone in ("set-cookie", "set-cookie2", "keep-alive", "x-hop"):
            self.assertNotIn(gone, h)
        self.assertEqual(h["connection"], "close")

    def test_head_carries_the_length_and_no_body(self):
        code, h, body = self.call("HEAD", "/control/api/version")
        self.assertEqual((code, body, h.get("content-length")), (200, b"", str(len(b'{"version":"1.2.3"}'))))

    # limits and failures

    def test_request_body_over_the_cap_is_413_and_never_sent(self):
        self.start(maxBodyBytes=1000)
        self.assertEqual(self.call("PUT", "/control/api/builds/seeds/x", b"z" * 1001)[0], 413)
        self.assertEqual(self.call("PUT", "/control/api/builds/seeds/x", b"z" * 1000)[0], 201)
        self.assertEqual([len(b) for _, _, _, b in Upstream.seen], [1000])

    def test_chunked_request_body_is_411(self):
        self.assertEqual(self.send_raw(b"PUT /control/api/builds/seeds/x HTTP/1.1\r\nTransfer-Encoding: chunked"), 411)

    def test_response_over_the_cap(self):
        self.start(maxResponseBytes=Upstream.big)
        code, _, _ = self.call("GET", "/control/api/big")     # declared length over the cap → 502, nothing relayed
        self.assertEqual(code, 502)
        code, _, body = self.call("GET", "/control/api/stream")
        self.assertEqual(code, 200)                           # undeclared: relayed up to the cap, then cut
        self.assertLessEqual(len(body), Upstream.big)
        states = [r["state"] for r in self.proxy_rows(2)]
        self.assertEqual(states, ["truncated", "truncated"])

    def test_unreachable_receiver_is_502(self):
        cfg = self.cfg
        dead = dataclasses.replace(cfg.targets["control"], url="http://127.0.0.1:1")
        self.gate = gate.Gate(dataclasses.replace(cfg, targets=dict(cfg.targets, control=dead)), self.queue)
        self.front.RequestHandlerClass = gate.make_public_handler(self.gate)
        self.assertEqual(self.call("GET", "/control/api/version")[0], 502)
        self.assertEqual(self.proxy_rows(1)[0]["state"], "unreachable")

    def test_receiver_timeout_is_504(self):
        self.start(timeoutSeconds=1)
        self.assertEqual(self.call("GET", "/control/api/slow")[0], 504)
        self.assertEqual(self.proxy_rows(1)[0]["state"], "timeout")

    def test_hold_answers_503_with_retry_after_and_queues_nothing(self):
        open(self.hold_file, "w").close()
        code, h, _ = self.call("PUT", "/control/api/builds/seeds/x", b"abc")
        self.assertEqual((code, h.get("retry-after")), (503, "30"))
        self.assertEqual(Upstream.seen, [])
        self.assertEqual(self.proxy_rows(1)[0]["state"], "held")
        self.assertEqual(self.queue.counts().get("queued"), None)

    def test_saturation_answers_503_with_retry_after(self):
        self.start(maxConcurrent=1)
        first = {}
        t = threading.Thread(target=lambda: first.setdefault("code", self.call("GET", "/control/api/block")[0]))
        t.start()
        for _ in range(100):
            if self.gate.in_flight()["control"] == 1:
                break
            time.sleep(0.05)
        self.assertEqual(self.gate.in_flight()["control"], 1)
        code, h, _ = self.call("GET", "/control/api/version")
        self.assertEqual((code, h.get("retry-after")), (503, "5"))
        self.assertEqual(gate.status(self.cfg, self.queue, self.gate.hold, self.gate.in_flight())["proxy"]["control"]["inFlight"], 1)
        Upstream.release.set()
        t.join(10)
        self.assertEqual(first["code"], 200)
        for _ in range(100):    # the slot is released right after the answer's last byte
            if self.gate.in_flight()["control"] == 0:
                break
            time.sleep(0.05)
        self.assertEqual(self.gate.in_flight()["control"], 0)
        self.assertEqual(self.call("GET", "/control/api/version")[0], 200)

    # the record

    def test_every_request_is_a_record_without_body_headers_or_query(self):
        self.call("PUT", "/control/api/builds/seeds/blobs/b1?token=secret-query", b"secret-body", {"Authorization": "Bearer secret-token"})
        self.call("GET", "/control/admin")
        rows = self.proxy_rows(2)
        put, refused = rows[1], rows[0]
        self.assertEqual((put["event"], put["verdict"], put["state"], put["lastStatus"]), ("PUT /api/builds/seeds/", "proxied", "proxied", 201))
        self.assertIsInstance(put["durationMs"], float)
        self.assertEqual((refused["event"], refused["lastStatus"], refused["verdict"]), ("GET (no route)", 404, "refused"))
        stored = self.queue._x("SELECT headers, body FROM deliveries WHERE source='proxy'").fetchall()
        self.assertEqual(stored, [(None, None), (None, None)])
        dump = json.dumps(self.rows()) + repr(self.queue._x("SELECT * FROM deliveries").fetchall())
        for secret in ("secret-query", "secret-body", "secret-token"):
            self.assertNotIn(secret, dump)
        st = gate.status(self.cfg, self.queue, self.gate.hold, self.gate.in_flight())["proxy"]["control"]
        self.assertEqual((st["byState"], st["byStatus"]), ({"proxied": 1, "refused": 1}, {"2xx": 1, "4xx": 1}))
        self.assertEqual(st["inFlight"], 0)

    def test_webhook_paths_are_unchanged_beside_a_proxy_target(self):
        body = b'{"ref":"x"}'
        code, _, _ = self.call("POST", "/github/builds", body, {"X-GitHub-Event": "push", "X-Hub-Signature-256": sign(body, ORG_SECRET)})
        self.assertEqual(code, 202)
        self.assertEqual(self.call("GET", "/github/builds")[0], 404)
        self.assertEqual(Upstream.seen, [])

    def _raw_get(self, path: str) -> bytes:
        """Everything the gate writes on the connection, byte for byte, until it closes."""
        s = socket.create_connection(("127.0.0.1", self.front.server_port), timeout=10)
        try:
            s.sendall(f"GET {path} HTTP/1.1\r\nHost: hooks.example.com\r\n\r\n".encode())
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    return data
                data += chunk
        finally:
            s.close()

    def test_a_record_that_cannot_be_written_never_fails_the_answered_request(self):
        # the volume full: the record after the answer raises — the caller keeps the receiver's answer, and ONLY it
        def full(**_):
            raise sqlite3.OperationalError("database or disk is full")
        self.queue.record_proxied = full
        with self.assertLogs(gate.LOG, "ERROR") as logs:
            data = self._raw_get("/control/api/version")
        self.assertTrue(data.startswith(b"HTTP/1.0 200 ") or data.startswith(b"HTTP/1.1 200 "), data[:40])
        self.assertTrue(data.endswith(b'{"version":"1.2.3"}'), data[-80:])
        self.assertEqual(data.count(b"HTTP/1."), 1, data)
        self.assertTrue(any("record not written" in m and "disk is full" in m for m in logs.output), logs.output)
        # and a refusal (answered by the gate itself) is not turned into a 500 either
        self.assertEqual(self.call("GET", "/control/admin")[0], 404)

    def test_an_answer_without_a_length_ends_although_the_record_store_does_not_answer(self):
        # MeshWeaver#10054: the receiver stored the delivery and answered; the gate's own queue is busy (its one lock
        # is held from the moment the receiver has the request). The caller must see the END of the answer, not only
        # its bytes; the record is written once the queue answers again.
        self.start(routes=PROXY_ROUTES + [{"method": "POST", "path": "/api/hooks/chunked"}])
        lock = self.queue._lock
        Upstream.on_request = lock.acquire
        s = socket.create_connection(("127.0.0.1", self.front.server_port), timeout=5)
        try:
            s.sendall(b"POST /control/api/hooks/chunked HTTP/1.1\r\nHost: hooks.example.com\r\nContent-Length: 2\r\n\r\n{}")
            data, ended = b"", False
            try:
                while not ended:
                    chunk = s.recv(65536)
                    data += chunk
                    ended = not chunk
            except TimeoutError:
                pass
            self.assertTrue(lock.locked(), "the queue answered meanwhile: this proves nothing")
        finally:
            s.close()
            if lock.locked():
                lock.release()
        self.assertEqual(data.split(b"\r\n\r\n", 1)[1], INBOX_ANSWER)
        self.assertNotIn(b"content-length", data.lower())
        self.assertTrue(ended, "the whole answer arrived, but the connection stayed open behind the record")
        self.assertEqual([(r["state"], r["lastStatus"]) for r in self.proxy_rows(1)], [("proxied", 200)])
        self.assertEqual(len(Upstream.seen), 1)

    def test_an_error_after_the_answer_started_writes_no_second_response(self):
        def boom(*a, **k):
            raise RuntimeError("after the answer")
        self.gate.proxy = lambda h, method, target: (h.send_response(200), h.end_headers(), h.wfile.write(b"partial"), boom())
        with self.assertLogs(gate.LOG, "ERROR"):
            data = self._raw_get("/control/api/version")
        self.assertEqual(data.count(b"HTTP/1."), 1, data)
        self.assertNotIn(b"error\n", data)
        self.assertTrue(data.endswith(b"partial"), data)

    def test_an_error_before_any_answer_is_still_a_500(self):
        def boom(h, method, target):
            raise RuntimeError("before the answer")
        self.gate.proxy = boom
        with self.assertLogs(gate.LOG, "ERROR"):
            code, _, body = self.call("GET", "/control/api/version")
        self.assertEqual((code, body), (500, b"error\n"))

    def test_a_queue_that_cannot_take_a_delivery_answers_503_and_says_so(self):
        def full(**_):
            raise sqlite3.OperationalError("database or disk is full")
        self.queue.record = full
        body = b'{"ref":"x"}'
        with self.assertLogs(gate.LOG, "ERROR") as logs:
            code, _, answer = self.call("POST", "/github/builds", body,
                                        {"X-GitHub-Event": "push", "X-Hub-Signature-256": sign(body, ORG_SECRET)})
        self.assertEqual((code, answer), (503, b"queue unavailable\n"))
        self.assertTrue(any("NOT accepted" in m and "disk is full" in m for m in logs.output), logs.output)

    def test_a_nearly_full_queue_volume_is_an_alert(self):
        cfg = dataclasses.replace(self.cfg, alert_volume_percent=0.0)
        st = gate.status(cfg, self.queue, self.gate.hold)
        self.assertGreater(st["volume"]["totalBytes"], 0)
        self.assertIn("volume", [a["kind"] for a in st["alerts"]])
        self.assertNotIn("volume", [a["kind"] for a in gate.status(dataclasses.replace(self.cfg, alert_volume_percent=101.0),
                                                                    self.queue, self.gate.hold)["alerts"]])

    def test_a_queue_from_the_webhook_only_gate_gains_the_duration_column(self):
        self.queue.close()
        db = os.path.join(self.dir, "old.db")
        old = sqlite3.connect(db)
        old.executescript(gate.SCHEMA.replace(",\n    duration_ms     REAL                -- proxied requests: from the request line to the last byte answered", ""))
        old.close()
        self.queue = gate.Queue(db, clock=self.clock)
        self.queue.record_proxied(target="control", route="GET /api/version", verdict="proxied", state="proxied", status=200, duration_ms=1.0)
        self.assertEqual(self.queue.recent(1)[0]["durationMs"], 1.0)


if __name__ == "__main__":
    unittest.main()
