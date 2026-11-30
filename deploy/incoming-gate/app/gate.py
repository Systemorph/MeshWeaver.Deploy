"""incoming-gate — the ONE public intake for webhook deliveries (design: deploy/incoming-gate/README.md).

    internet → the public Ingress (POST /github/<target>, /graph/<target>; source ranges; 25 MiB)
             → :8080 here: verify (HMAC / Graph clientState) → durable queue (SQLite) → 202 at once
             → a worker per target forwards the ORIGINAL body and headers over the private network

Python standard library only (the image stays small and has nothing to patch but the interpreter).

🚨 Never log a secret, a signature or a body. Log lines carry the source, target, event kind, delivery id,
verdict and state, and nothing else from the request.
"""

from __future__ import annotations

import hmac
import hashlib
import http.client
import json
import logging
import os
import random
import re
import sqlite3
import ssl
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOG = logging.getLogger("incoming-gate")

MAX_BODY = 25 * 1024 * 1024  # GitHub's own payload cap (25 MiB)
TARGET_NAME = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
SOURCES = ("github", "graph")

# What a GitHub delivery carries to the receiver, unchanged. The receiver keeps its own HMAC check, so the
# signature headers travel with the body they sign; the gate re-signs nothing.
GITHUB_FORWARD_HEADERS = (
    "Content-Type",
    "User-Agent",
    "X-GitHub-Event",
    "X-GitHub-Delivery",
    "X-GitHub-Hook-ID",
    "X-GitHub-Hook-Installation-Target-Type",
    "X-GitHub-Hook-Installation-Target-ID",
    "X-Hub-Signature-256",
    "X-Hub-Signature",
)
GRAPH_FORWARD_HEADERS = ("Content-Type", "User-Agent")

# Delivery states. `queued` is the only one the worker reads; every other one is terminal until an operator
# re-queues it (`incoming-gate redeliver`).
QUEUED, DELIVERED, FAILED, LOST, IGNORED, REFUSED = "queued", "delivered", "failed", "lost", "ignored", "refused"


class ConfigError(Exception):
    pass


@dataclass(frozen=True)
class Target:
    name: str
    source: str
    url: str
    secret_files: tuple[str, ...] = ()       # github: one or more HMAC secrets
    client_state_file: str = ""              # graph: the subscription's clientState
    events: tuple[str, ...] = ()             # github: admitted X-GitHub-Event kinds (ping is always admitted)
    repositories: tuple[str, ...] = ()       # github: admitted repository.full_name (empty = any), lower-case
    insecure_skip_verify: bool = False       # the receiver's certificate is not verified (WireGuard authenticates the peer)

    @property
    def host_port(self) -> tuple[str, int, str]:
        u = urllib.parse.urlsplit(self.url)
        path = u.path or "/"
        if u.query:
            path += "?" + u.query
        return u.hostname or "", u.port or (443 if u.scheme == "https" else 80), path


@dataclass(frozen=True)
class Config:
    targets: dict[str, Target]
    db_path: str
    hold: bool = False
    hold_file: str = ""
    proxy: str = ""                          # host:port of the network's outbound HTTP (CONNECT) proxy
    ca_file: str = ""                        # extra CA bundle the receivers' certificates chain to
    retention_seconds: float = 7 * 86400     # a delivery is kept (and retried) this long, then `lost`
    record_retention_seconds: float = 30 * 86400
    alert_undelivered_seconds: float = 15 * 60
    alert_hold_seconds: float = 60 * 60
    backoff_base: float = 5.0
    backoff_max: float = 15 * 60
    forward_timeout: float = 30.0
    public_port: int = 8080
    admin_port: int = 8081
    admin_bind: str = "0.0.0.0"


def _need(cond: bool, msg: str) -> None:
    if not cond:
        raise ConfigError(msg)


def load_config(path: str) -> Config:
    """The chart renders this file (ConfigMap). Every refusal names what is wrong; a gate that cannot verify
    a target must not start, so a missing secret FILE is a refusal too."""
    with open(path, encoding="utf-8") as f:
        raw = json.load(f)
    _need(isinstance(raw, dict), "the config is not a JSON object")
    targets: dict[str, Target] = {}
    items = raw.get("targets") or []
    _need(isinstance(items, list) and items, "no targets: the gate would admit nothing")
    for t in items:
        name = str(t.get("name", ""))
        _need(bool(TARGET_NAME.match(name)), f"target name {name!r} is not a lower-case DNS label")
        _need(name not in targets, f"target {name!r} is declared twice")
        source = str(t.get("source", ""))
        _need(source in SOURCES, f"target {name!r}: source {source!r} is not one of {SOURCES}")
        url = str(t.get("url", ""))
        u = urllib.parse.urlsplit(url)
        _need(u.scheme == "https" and bool(u.hostname), f"target {name!r}: url {url!r} must be https://<host>[:port]/<path>")
        secrets = tuple(str(s) for s in (t.get("secretFiles") or []))
        client_state = str(t.get("clientStateFile") or "")
        if source == "github":
            _need(bool(secrets), f"target {name!r}: no secret — an unsigned delivery could not be told from a signed one")
            for s in secrets:
                _need(os.path.isfile(s), f"target {name!r}: secret file {s} does not exist")
        else:
            _need(bool(client_state), f"target {name!r}: no clientState — a forged notification could not be refused")
            _need(os.path.isfile(client_state), f"target {name!r}: clientState file {client_state} does not exist")
        targets[name] = Target(
            name=name,
            source=source,
            url=url,
            secret_files=secrets,
            client_state_file=client_state,
            events=tuple(str(e) for e in (t.get("events") or [])),
            repositories=tuple(str(r).lower() for r in (t.get("repositories") or [])),
            insecure_skip_verify=bool(t.get("insecureSkipVerify", False)),
        )
        if source == "github":
            _need(bool(targets[name].events), f"target {name!r}: no events admitted — name the X-GitHub-Event kinds")
    q = raw.get("queue") or {}
    a = raw.get("alerts") or {}
    cfg = Config(
        targets=targets,
        db_path=str(raw.get("dbPath") or "/var/lib/incoming-gate/queue.db"),
        hold=bool(raw.get("hold", False)),
        hold_file=str(raw.get("holdFile") or ""),
        proxy=str(raw.get("proxy") or ""),
        ca_file=str(raw.get("caFile") or ""),
        retention_seconds=float(q.get("retentionDays", 7)) * 86400,
        record_retention_seconds=float(q.get("recordRetentionDays", 30)) * 86400,
        alert_undelivered_seconds=float(a.get("undeliveredMinutes", 15)) * 60,
        alert_hold_seconds=float(a.get("holdMinutes", 60)) * 60,
        backoff_base=float(q.get("backoffBaseSeconds", 5)),
        backoff_max=float(q.get("backoffMaxSeconds", 900)),
        forward_timeout=float(q.get("forwardTimeoutSeconds", 30)),
        public_port=int(raw.get("publicPort", 8080)),
        admin_port=int(raw.get("adminPort", 8081)),
        admin_bind=str(raw.get("adminBind") or "0.0.0.0"),
    )
    _need(cfg.record_retention_seconds >= cfg.retention_seconds, "queue.recordRetentionDays is shorter than queue.retentionDays")
    if cfg.proxy:
        _need(bool(re.match(r"^[A-Za-z0-9.-]+:[0-9]{1,5}$", cfg.proxy)), f"proxy {cfg.proxy!r} is not host:port")
    return cfg


def read_secret(path: str) -> bytes:
    """A mounted secret FILE, read on every use so a rotated value is picked up without a restart. A trailing
    newline is an artefact of how files are written, never part of a webhook secret."""
    with open(path, "rb") as f:
        return f.read().rstrip(b"\r\n")


# ── Verification ──────────────────────────────────────────────────────────────────────────────────────────


def verify_github_signature(body: bytes, header: str | None, secrets: list[bytes]) -> bool:
    """`X-Hub-Signature-256: sha256=<hex>` — HMAC-SHA256 of the RAW body, constant-time compared against every
    secret the target accepts (e.g. the org webhook's and the repositories' own)."""
    if not header or not header.startswith("sha256="):
        return False
    given = header[len("sha256="):].strip().lower().encode("ascii", "replace")
    ok = False
    for secret in secrets:
        if not secret:
            continue
        want = hmac.new(secret, body, hashlib.sha256).hexdigest().encode("ascii")
        # every secret is compared (no early exit), so the timing says nothing about which one matched
        ok = hmac.compare_digest(want, given) or ok
    return ok


def graph_client_states_ok(body: bytes, expected: bytes) -> bool:
    """Every notification in `value[]` must carry the subscription's clientState; an empty batch is refused."""
    try:
        doc = json.loads(body)
    except (ValueError, UnicodeDecodeError):
        return False
    values = doc.get("value") if isinstance(doc, dict) else None
    if not isinstance(values, list) or not values or not expected:
        return False
    ok = True
    for v in values:
        cs = v.get("clientState") if isinstance(v, dict) else None
        if not isinstance(cs, str) or not hmac.compare_digest(cs.encode("utf-8"), expected):
            ok = False
    return ok


def github_repository(body: bytes, content_type: str) -> str | None:
    """`repository.full_name`, from a JSON or a form-encoded (`payload=`) delivery; None when there is none."""
    try:
        if content_type.split(";")[0].strip().lower() == "application/x-www-form-urlencoded":
            payload = urllib.parse.parse_qs(body.decode("utf-8")).get("payload", [""])[0]
            doc = json.loads(payload)
        else:
            doc = json.loads(body)
    except (ValueError, UnicodeDecodeError):
        return None
    repo = doc.get("repository") if isinstance(doc, dict) else None
    name = repo.get("full_name") if isinstance(repo, dict) else None
    return name.lower() if isinstance(name, str) else None


def admit_github(target: Target, event: str, body: bytes, content_type: str) -> tuple[bool, str]:
    """The target's admission policy. `ping` (a webhook proving its path) is always admitted."""
    if event == "ping":
        return True, "ping"
    if event not in target.events:
        return False, f"event {event!r} is not admitted"
    if target.repositories:
        repo = github_repository(body, content_type)
        if repo is None:
            return False, "no repository in the delivery, and the target admits named repositories only"
        if repo not in target.repositories:
            return False, f"repository {repo!r} is not admitted"
    return True, "admitted"


# ── The queue ─────────────────────────────────────────────────────────────────────────────────────────────

SCHEMA = """
CREATE TABLE IF NOT EXISTS deliveries (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    source          TEXT NOT NULL,
    target          TEXT NOT NULL,
    event           TEXT NOT NULL,
    delivery_id     TEXT NOT NULL,
    received_at     REAL NOT NULL,
    verdict         TEXT NOT NULL,      -- accepted | ignored | refused
    state           TEXT NOT NULL,      -- queued | delivered | failed | lost | ignored | refused
    reason          TEXT NOT NULL DEFAULT '',
    attempts        INTEGER NOT NULL DEFAULT 0,
    next_attempt_at REAL,
    delivered_at    REAL,
    last_error      TEXT NOT NULL DEFAULT '',
    last_status     INTEGER,
    headers         TEXT,               -- JSON [[name, value], ...] of the forwarded headers
    body            BLOB                -- dropped once the delivery leaves the retention window
);
CREATE INDEX IF NOT EXISTS deliveries_due ON deliveries(state, target, next_attempt_at);
CREATE INDEX IF NOT EXISTS deliveries_received ON deliveries(received_at);
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""


class Queue:
    """SQLite in WAL mode with synchronous=FULL: a delivery is answered 202 only after its row is on disk, so a
    pod that dies right after answering still forwards it on the next start."""

    def __init__(self, path: str, clock=time.time):
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)
        self.clock = clock
        self._lock = threading.Lock()
        self._db = sqlite3.connect(path, check_same_thread=False, isolation_level=None, timeout=30)
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.execute("PRAGMA synchronous=FULL")
        self._db.executescript(SCHEMA)

    def close(self) -> None:
        with self._lock:
            self._db.close()

    def _x(self, sql: str, args=()):
        with self._lock:
            return self._db.execute(sql, args)

    def record(self, *, source, target, event, delivery_id, verdict, state, reason="", headers=None, body=None) -> int:
        now = self.clock()
        cur = self._x(
            "INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,reason,next_attempt_at,headers,body)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,?)",
            (source, target, event, delivery_id, now, verdict, state, reason,
             now if state == QUEUED else None,
             json.dumps(headers) if headers is not None else None,
             sqlite3.Binary(body) if body is not None else None),
        )
        return int(cur.lastrowid)

    def next_due(self, target: str):
        row = self._x(
            "SELECT id, headers, body, attempts, received_at, event, delivery_id FROM deliveries"
            " WHERE state=? AND target=? AND next_attempt_at<=? ORDER BY next_attempt_at, id LIMIT 1",
            (QUEUED, target, self.clock()),
        ).fetchone()
        return row

    def mark_delivered(self, rid: int, status: int) -> None:
        self._x("UPDATE deliveries SET state=?, attempts=attempts+1, delivered_at=?, last_status=?, last_error='', next_attempt_at=NULL"
                " WHERE id=?", (DELIVERED, self.clock(), status, rid))

    def mark_failed(self, rid: int, status: int | None, error: str) -> None:
        self._x("UPDATE deliveries SET state=?, attempts=attempts+1, last_status=?, last_error=?, next_attempt_at=NULL WHERE id=?",
                (FAILED, status, error[:500], rid))

    def mark_retry(self, rid: int, status: int | None, error: str, next_at: float) -> None:
        self._x("UPDATE deliveries SET attempts=attempts+1, last_status=?, last_error=?, next_attempt_at=? WHERE id=?",
                (status, error[:500], next_at, rid))

    def expire(self, retention: float, record_retention: float) -> list[tuple]:
        """Undelivered past the retention window → `lost` (a record, never a silent drop); every body past the
        window is dropped; records past the record window are deleted. Returns the rows marked lost."""
        now = self.clock()
        cutoff = now - retention
        lost = self._x("SELECT id, target, event, delivery_id FROM deliveries WHERE state=? AND received_at<=?",
                       (QUEUED, cutoff)).fetchall()
        if lost:
            self._x("UPDATE deliveries SET state=?, next_attempt_at=NULL,"
                    " last_error=CASE WHEN last_error='' THEN 'undelivered for the whole retention window' ELSE last_error END"
                    " WHERE state=? AND received_at<=?", (LOST, QUEUED, cutoff))
        self._x("UPDATE deliveries SET body=NULL WHERE body IS NOT NULL AND received_at<=?", (cutoff,))
        self._x("DELETE FROM deliveries WHERE received_at<=?", (now - record_retention,))
        return lost

    def requeue(self, *, rid: int | None = None, delivery_id: str | None = None, state: str | None = None) -> int:
        """Operator re-delivery: back to `queued`, due now. Only a row that still holds its body can go."""
        where, args = [], []
        if rid is not None:
            where.append("id=?"); args.append(rid)
        if delivery_id is not None:
            where.append("delivery_id=?"); args.append(delivery_id)
        if state is not None:
            where.append("state=?"); args.append(state)
        if not where:
            raise ValueError("name a row id, a delivery id or a state")
        sql = ("UPDATE deliveries SET state=?, next_attempt_at=?, last_error='' WHERE body IS NOT NULL AND verdict='accepted'"
               " AND state<>? AND " + " AND ".join(where))
        return self._x(sql, [QUEUED, self.clock(), QUEUED] + args).rowcount

    def get_meta(self, key: str) -> str | None:
        r = self._x("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return r[0] if r else None

    def set_meta(self, key: str, value: str | None) -> None:
        if value is None:
            self._x("DELETE FROM meta WHERE key=?", (key,))
        else:
            self._x("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (key, value))

    def counts(self) -> dict[str, int]:
        return {s: n for s, n in self._x("SELECT state, COUNT(*) FROM deliveries GROUP BY state").fetchall()}

    def oldest_undelivered(self):
        return self._x("SELECT MIN(received_at) FROM deliveries WHERE state=?", (QUEUED,)).fetchone()[0]

    def stale_undelivered(self, older_than: float, limit: int = 20) -> list[tuple]:
        return self._x("SELECT target, event, delivery_id, attempts, last_error FROM deliveries WHERE state=? AND received_at<=?"
                       " ORDER BY received_at LIMIT ?", (QUEUED, self.clock() - older_than, limit)).fetchall()

    def recent(self, limit: int = 50) -> list[dict]:
        rows = self._x("SELECT id, source, target, event, delivery_id, received_at, verdict, state, reason, attempts,"
                       " delivered_at, last_status, last_error FROM deliveries ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
        keys = ("id", "source", "target", "event", "deliveryId", "receivedAt", "verdict", "state", "reason", "attempts",
                "deliveredAt", "lastStatus", "lastError")
        return [dict(zip(keys, r)) for r in rows]


# ── Hold ──────────────────────────────────────────────────────────────────────────────────────────────────


class Hold:
    """On when the values say so (`hold: true`) OR the hold file exists (the operator's switch on the volume).
    The moment it turned on is kept in the queue's meta table, so a restart does not reset the clock."""

    def __init__(self, cfg: Config, queue: Queue):
        self.cfg, self.queue = cfg, queue

    def on(self) -> bool:
        on = self.cfg.hold or bool(self.cfg.hold_file and os.path.exists(self.cfg.hold_file))
        since = self.queue.get_meta("hold_since")
        if on and since is None:
            self.queue.set_meta("hold_since", repr(self.queue.clock()))
            LOG.warning("hold ON — deliveries stay queued and are not forwarded")
        elif not on and since is not None:
            self.queue.set_meta("hold_since", None)
            LOG.info("hold OFF — forwarding resumes")
        return on

    def since(self) -> float | None:
        v = self.queue.get_meta("hold_since")
        return float(v) if v is not None else None


# ── Forwarding ────────────────────────────────────────────────────────────────────────────────────────────


@dataclass
class Outcome:
    kind: str            # delivered | retry | failed
    status: int | None
    error: str


def classify(status: int | None, error: str = "") -> Outcome:
    """2xx delivered; a network error, 5xx or 429 is retried; every other answer (3xx, 4xx) is permanent —
    the receiver understood the request and refused it, and repeating it would be refused again."""
    if status is None:
        return Outcome("retry", None, error or "network error")
    if 200 <= status < 300:
        return Outcome("delivered", status, "")
    if status == 429 or status >= 500:
        return Outcome("retry", status, error or f"HTTP {status}")
    return Outcome("failed", status, error or f"HTTP {status}")


def backoff(attempts: int, base: float, cap: float, rnd=random.random) -> float:
    """Exponential: base·2^(attempts-1), capped, with up to 10 % jitter so retries of one outage spread out."""
    delay = min(cap, base * (2 ** max(0, attempts - 1)))
    return delay * (1 + 0.1 * rnd())


class Forwarder:
    def __init__(self, cfg: Config):
        self.cfg = cfg

    def _context(self, target: Target) -> ssl.SSLContext:
        ctx = ssl.create_default_context()
        if self.cfg.ca_file:
            ctx.load_verify_locations(cafile=self.cfg.ca_file)
        if target.insecure_skip_verify:
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
        return ctx

    def send(self, target: Target, headers: list[list[str]], body: bytes) -> Outcome:
        host, port, path = target.host_port
        ctx = self._context(target)
        # load_config admits https:// only; the plain-HTTP branch exists for the in-image unit tests, which have
        # no certificate tooling (the e2e test proves the TLS path against a real receiver).
        tls = urllib.parse.urlsplit(target.url).scheme == "https"
        try:
            if self.cfg.proxy:
                phost, pport = self.cfg.proxy.rsplit(":", 1)
                conn = (http.client.HTTPSConnection(phost, int(pport), timeout=self.cfg.forward_timeout, context=ctx) if tls
                        else http.client.HTTPConnection(phost, int(pport), timeout=self.cfg.forward_timeout))
                conn.set_tunnel(host, port)   # CONNECT through the network's proxy; TLS (and SNI) to the receiver
            else:
                conn = (http.client.HTTPSConnection(host, port, timeout=self.cfg.forward_timeout, context=ctx) if tls
                        else http.client.HTTPConnection(host, port, timeout=self.cfg.forward_timeout))
            try:
                conn.putrequest("POST", path, skip_accept_encoding=True)
                for name, value in headers:
                    conn.putheader(name, value)
                conn.putheader("Content-Length", str(len(body)))
                conn.endheaders(body)
                resp = conn.getresponse()
                resp.read(64 * 1024)
                return classify(resp.status)
            finally:
                conn.close()
        except (OSError, http.client.HTTPException, ssl.SSLError) as e:
            # never the response body or our request: the exception class and its message (no payload in either)
            return classify(None, f"{type(e).__name__}: {e}"[:300])


class Worker(threading.Thread):
    """One per target, so a slow or unreachable receiver delays only its own deliveries."""

    def __init__(self, cfg: Config, queue: Queue, hold: Hold, target: Target, forwarder: Forwarder, stop: threading.Event):
        super().__init__(name=f"worker-{target.name}", daemon=True)
        self.cfg, self.queue, self.hold, self.target, self.forwarder, self.stop = cfg, queue, hold, target, forwarder, stop

    def step(self) -> bool:
        """Forward at most one due delivery; True if one was attempted."""
        if self.hold.on():
            return False
        row = self.queue.next_due(self.target.name)
        if row is None:
            return False
        rid, headers_json, body, attempts, _received, event, delivery_id = row
        if body is None:   # cannot happen for a queued row inside the window; never forward an empty stand-in
            self.queue.mark_failed(rid, None, "body no longer held")
            return True
        out = self.forwarder.send(self.target, json.loads(headers_json or "[]"), bytes(body))
        if out.kind == "delivered":
            self.queue.mark_delivered(rid, out.status or 0)
            LOG.info("delivered %s/%s %s delivery=%s status=%s attempts=%d", self.target.source, self.target.name, event,
                     delivery_id, out.status, attempts + 1)
        elif out.kind == "failed":
            self.queue.mark_failed(rid, out.status, out.error)
            LOG.error("FAILED permanently %s/%s %s delivery=%s status=%s — the receiver refused it; re-deliver after fixing",
                      self.target.source, self.target.name, event, delivery_id, out.status)
        else:
            delay = backoff(attempts + 1, self.cfg.backoff_base, self.cfg.backoff_max)
            self.queue.mark_retry(rid, out.status, out.error, self.queue.clock() + delay)
            LOG.warning("retry %s/%s %s delivery=%s attempt=%d in %.0fs: %s", self.target.source, self.target.name, event,
                        delivery_id, attempts + 1, delay, out.error)
        return True

    def run(self) -> None:
        while not self.stop.is_set():
            try:
                worked = self.step()
            except Exception:  # a worker that dies silently is a queue that holds silently
                LOG.exception("worker %s: unexpected error", self.target.name)
                worked = False
            if not worked:
                self.stop.wait(1.0)


# ── Status and the loud hold ──────────────────────────────────────────────────────────────────────────────


def status(cfg: Config, queue: Queue, hold: Hold) -> dict:
    now = queue.clock()
    on = hold.on()
    since = hold.since()
    oldest = queue.oldest_undelivered()
    alerts = []
    stale = queue.stale_undelivered(cfg.alert_undelivered_seconds)
    if stale:
        alerts.append({
            "kind": "undelivered",
            "message": f"{len(stale)}+ deliveries undelivered for more than {cfg.alert_undelivered_seconds / 60:.0f} min",
            "deliveries": [{"target": t, "event": e, "deliveryId": d, "attempts": a, "lastError": err} for t, e, d, a, err in stale],
        })
    if on and since is not None and now - since > cfg.alert_hold_seconds:
        alerts.append({"kind": "hold", "message": f"hold on for {(now - since) / 60:.0f} min (more than {cfg.alert_hold_seconds / 60:.0f})"})
    return {
        "counts": queue.counts(),
        "oldestUndeliveredAgeSeconds": round(now - oldest, 1) if oldest is not None else None,
        "hold": {"on": on, "sinceAgeSeconds": round(now - since, 1) if on and since is not None else None},
        "targets": {n: {"source": t.source, "url": t.url} for n, t in cfg.targets.items()},
        "alerts": alerts,
    }


def check_alerts(cfg: Config, queue: Queue, hold: Hold) -> list[dict]:
    """The loud half (every minute): every alert is a WARNING line, and every delivery that turns `lost` an
    ERROR line naming it. TODO (README → *Follow-up: file Feedback on control*): also file a Feedback node."""
    for rid, target, event, delivery_id in queue.expire(cfg.retention_seconds, cfg.record_retention_seconds):
        LOG.error("LOST target=%s event=%s delivery=%s row=%d — undelivered for the whole retention window", target, event,
                  delivery_id, rid)
    alerts = status(cfg, queue, hold)["alerts"]
    for a in alerts:
        ids = ",".join(d["deliveryId"] for d in a.get("deliveries", [])[:10])
        LOG.warning("ALERT %s: %s%s", a["kind"], a["message"], f" deliveries={ids}" if ids else "")
    return alerts


# ── HTTP ──────────────────────────────────────────────────────────────────────────────────────────────────


class Gate:
    def __init__(self, cfg: Config, queue: Queue):
        self.cfg, self.queue = cfg, queue
        self.hold = Hold(cfg, queue)

    def handle_post(self, path: str, query: str, headers, read_body) -> tuple[int, str, bytes]:
        """Returns (status, content type, body). `read_body(limit)` reads the request body or raises ValueError."""
        parts = path.split("/")
        if len(parts) != 3 or parts[0] != "" or parts[1] not in SOURCES:
            return 404, "text/plain", b"not found\n"
        source, name = parts[1], parts[2]
        target = self.cfg.targets.get(name)
        if target is None or target.source != source:
            return 404, "text/plain", b"not found\n"

        if source == "graph":
            # The subscription handshake is answered by the gate itself, before anything else (Graph waits 10 s).
            token = urllib.parse.parse_qs(query, keep_blank_values=True).get("validationToken")
            if token is not None:
                tok = token[0]
                if len(tok) > 4096:
                    return 400, "text/plain", b"validationToken too long\n"
                LOG.info("graph/%s validation handshake answered", name)
                return 200, "text/plain; charset=utf-8", tok.encode("utf-8")

        try:
            body = read_body(MAX_BODY)
        except ValueError as e:
            code = int(str(e)) if str(e).isdigit() else 400
            return code, "text/plain", b"bad request body\n"

        if source == "github":
            return self._github(target, headers, body)
        return self._graph(target, headers, body)

    def _github(self, target: Target, headers, body: bytes):
        event = headers.get("X-GitHub-Event") or ""
        delivery = headers.get("X-GitHub-Delivery") or ""
        secrets = [read_secret(p) for p in target.secret_files]
        if not verify_github_signature(body, headers.get("X-Hub-Signature-256"), secrets):
            why = "no signature" if not headers.get("X-Hub-Signature-256") else "signature does not match"
            self.queue.record(source="github", target=target.name, event=event[:100], delivery_id=delivery[:100],
                              verdict="refused", state=REFUSED, reason=why)
            LOG.warning("REFUSED github/%s event=%s delivery=%s: %s", target.name, event[:100], delivery[:100], why)
            return 401, "text/plain", b"signature required\n"
        ok, why = admit_github(target, event, body, headers.get("Content-Type") or "")
        if not ok:
            self.queue.record(source="github", target=target.name, event=event, delivery_id=delivery, verdict="ignored",
                              state=IGNORED, reason=why)
            LOG.info("ignored github/%s event=%s delivery=%s: %s", target.name, event, delivery, why)
            return 202, "text/plain", b"ignored\n"
        fwd = [[h, headers[h]] for h in GITHUB_FORWARD_HEADERS if headers.get(h) is not None]
        rid = self.queue.record(source="github", target=target.name, event=event, delivery_id=delivery, verdict="accepted",
                                state=QUEUED, reason=why, headers=fwd, body=body)
        LOG.info("accepted github/%s event=%s delivery=%s row=%d", target.name, event, delivery, rid)
        return 202, "text/plain", b"accepted\n"

    def _graph(self, target: Target, headers, body: bytes):
        if not graph_client_states_ok(body, read_secret(target.client_state_file)):
            self.queue.record(source="graph", target=target.name, event="notification", delivery_id="", verdict="refused",
                              state=REFUSED, reason="clientState missing or wrong")
            LOG.warning("REFUSED graph/%s: clientState missing or wrong", target.name)
            return 401, "text/plain", b"clientState required\n"
        fwd = [[h, headers[h]] for h in GRAPH_FORWARD_HEADERS if headers.get(h) is not None]
        rid = self.queue.record(source="graph", target=target.name, event="notification", delivery_id=f"graph-{int(time.time() * 1000)}",
                                verdict="accepted", state=QUEUED, reason="clientState ok", headers=fwd, body=body)
        LOG.info("accepted graph/%s row=%d", target.name, rid)
        return 202, "text/plain", b"accepted\n"


def _reader(rfile, headers):
    def read(limit: int) -> bytes:
        if (headers.get("Transfer-Encoding") or "").lower() not in ("", "identity"):
            raise ValueError("411")
        length = headers.get("Content-Length")
        if length is None or not length.isdigit():
            raise ValueError("411")
        n = int(length)
        if n > limit:
            raise ValueError("413")
        body = rfile.read(n)
        if len(body) != n:
            raise ValueError("400")
        return body
    return read


def make_public_handler(gate: Gate):
    class Public(BaseHTTPRequestHandler):
        server_version = "incoming-gate"
        sys_version = ""
        timeout = 30   # a slow sender cannot hold a thread forever

        def log_message(self, fmt, *args):  # the access log would print query strings (a validationToken)
            pass

        def _answer(self, code: int, ctype: str, body: bytes) -> None:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True

        def do_POST(self):
            u = urllib.parse.urlsplit(self.path)
            try:
                code, ctype, body = gate.handle_post(u.path, u.query, self.headers, _reader(self.rfile, self.headers))
            except Exception:
                LOG.exception("unexpected error answering a delivery")
                code, ctype, body = 500, "text/plain", b"error\n"
            self._answer(code, ctype, body)

        def _not_found(self):
            self._answer(404, "text/plain", b"not found\n")

        do_GET = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = _not_found

    return Public


def make_admin_handler(cfg: Config, queue: Queue, hold: Hold):
    class Admin(BaseHTTPRequestHandler):
        server_version = "incoming-gate-admin"
        sys_version = ""
        timeout = 10

        def log_message(self, fmt, *args):
            pass

        def _json(self, code: int, doc) -> None:
            body = (json.dumps(doc, indent=2) + "\n").encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            p = urllib.parse.urlsplit(self.path).path
            if p == "/healthz":
                try:
                    queue.counts()
                    self._json(200, {"ok": True})
                except Exception as e:
                    self._json(503, {"ok": False, "error": type(e).__name__})
            elif p == "/status":
                doc = status(cfg, queue, hold)
                doc["recent"] = queue.recent(50)
                self._json(200, doc)
            else:
                self._json(404, {"error": "not found"})

    return Admin


def serve(cfg: Config) -> None:
    queue = Queue(cfg.db_path)
    gate = Gate(cfg, queue)
    stop = threading.Event()
    fwd = Forwarder(cfg)
    for t in cfg.targets.values():
        Worker(cfg, queue, gate.hold, t, fwd, stop).start()

    def monitor():
        while not stop.wait(60):
            try:
                check_alerts(cfg, queue, gate.hold)
            except Exception:
                LOG.exception("monitor: unexpected error")

    threading.Thread(target=monitor, name="monitor", daemon=True).start()
    public = ThreadingHTTPServer(("0.0.0.0", cfg.public_port), make_public_handler(gate))
    admin = ThreadingHTTPServer((cfg.admin_bind, cfg.admin_port), make_admin_handler(cfg, queue, gate.hold))
    public.daemon_threads = admin.daemon_threads = True
    threading.Thread(target=admin.serve_forever, name="admin", daemon=True).start()
    check_alerts(cfg, queue, gate.hold)
    LOG.info("listening: deliveries :%d, status :%d; targets: %s; hold: %s", cfg.public_port, cfg.admin_port,
             ", ".join(f"{t.source}/{t.name}" for t in cfg.targets.values()), gate.hold.on())
    try:
        public.serve_forever()
    finally:
        stop.set()


def main(argv: list[str]) -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s", stream=sys.stdout)
    path = argv[1] if len(argv) > 1 else os.environ.get("GATE_CONFIG", "/etc/incoming-gate/config.json")
    try:
        cfg = load_config(path)
    except (ConfigError, OSError, ValueError) as e:
        LOG.error("refusing to start: %s", e)
        return 64
    serve(cfg)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
