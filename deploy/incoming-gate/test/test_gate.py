"""Unit tests of the gate (run in the Dockerfile's test stage; a failure fails the image build).

    PYTHONPATH=deploy/incoming-gate/app python3 -m unittest discover -s deploy/incoming-gate/test -v
"""

from __future__ import annotations

import hashlib
import hmac
import io
import json
import os
import socket
import tempfile
import threading
import unittest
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
        up = socket.create_connection((host, int(port)))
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


if __name__ == "__main__":
    unittest.main()
