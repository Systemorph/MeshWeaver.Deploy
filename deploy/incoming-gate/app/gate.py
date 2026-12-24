"""incoming-gate — the ONE public intake for webhook deliveries (design: deploy/incoming-gate/README.md).

    internet → the public Ingress (POST /github/<target>, /graph/<target>; source ranges; 25 MiB)
             → :8080 here: verify (HMAC / Graph clientState) → durable queue (SQLite) → 202 at once
             → a worker per target forwards the ORIGINAL body and headers over the private network

    machine calls → their own Ingress (/<proxy target>/…; that target's source ranges, per-IP rate limit, body limit)
             → :8080 here: the caller's GitHub Actions OIDC token (requireGitHubOidc: off | log | enforce) and an
               explicit {method, path} allowlist → proxied SYNCHRONOUSLY over the private network to the target's
               upstream; the receiver still authenticates (HMAC / OIDC) on its own

Python standard library only (the image stays small and has nothing to patch but the interpreter).

🚨 Never log a secret, a signature or a body. Log lines carry the source, target, event kind, delivery id,
verdict and state, and nothing else from the request.
"""

from __future__ import annotations

import hmac
import hashlib
import http.client
import ipaddress
import json
import logging
import os
import random
import re
import shutil
import socket
import sqlite3
import ssl
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import github_oidc

LOG = logging.getLogger("incoming-gate")

MAX_BODY = 25 * 1024 * 1024  # GitHub's own payload cap (25 MiB)
TARGET_NAME = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
SOURCES = ("github", "graph")              # the webhook sources: each is a path prefix (/github/, /graph/)
PROXY = "proxy"                            # a synchronous machine-call target, served at /<target name>/…
ALL_SOURCES = SOURCES + (PROXY,)
DNS_NAME = re.compile(r"^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+$")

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

# ── The proxy's limits and header rules ──
PROXY_METHODS = ("GET", "HEAD", "POST", "PUT", "PATCH", "DELETE")
PROXY_MAX_BODY = 32 * 1024 * 1024          # seed blobs are PUT through it
PROXY_MAX_RESPONSE = 32 * 1024 * 1024
PROXY_TIMEOUT = 120.0
PROXY_MAX_CONCURRENT = 32                  # per target; one more is answered 503 + Retry-After
MAX_REQUEST_TARGET = 2048                  # a longer path + query is 414
CHUNK = 64 * 1024
# RFC 7230 §6.1 hop-by-hop headers (plus the legacy Proxy-Connection), never forwarded in either direction.
HOP_BY_HOP = frozenset({"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te",
                        "trailer", "trailers", "transfer-encoding", "upgrade"})
# Never sent upstream: what the gate sets itself (Host, Content-Length, X-Forwarded-*), what only a browser sends
# (Cookie), and Expect (the gate has already read the request line; the body follows).
# X-Gate-Authorization is the gate's OWN credential header (github_oidc.GATE_HEADER): checked here, never forwarded.
STRIP_REQUEST = HOP_BY_HOP | {"host", "content-length", "expect", "cookie", "forwarded", "x-real-ip", "x-gate-authorization"}
# Never returned to the caller: the receiver's Server banner, any cookie, and what the gate sets itself.
STRIP_RESPONSE = HOP_BY_HOP | {"server", "content-length", "date"}
# A raw path may hold only RFC 3986 path characters; a query only query characters. Everything else (a backslash,
# a space, a NUL, a raw non-ASCII byte, a '#') is refused before anything is matched.
RAW_PATH = re.compile(r"^/[A-Za-z0-9\-._~!$&'()*+,;=:@/%]*$")
RAW_QUERY = re.compile(r"^[A-Za-z0-9\-._~!$&'()*+,;=:@/?%]*$")

# Delivery states. `queued` is the only one the worker reads; every other one is terminal until an operator
# re-queues it (`incoming-gate redeliver`).
QUEUED, DELIVERED, FAILED, LOST, IGNORED, REFUSED = "queued", "delivered", "failed", "lost", "ignored", "refused"
# Proxied-request states (records only, never queued): the receiver answered (any status) | the gate answered.
PROXIED, HELD, SATURATED, UNREACHABLE, TIMEOUT, TRUNCATED = "proxied", "held", "saturated", "unreachable", "timeout", "truncated"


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
    # Where the TCP connection goes when it is not the url's own host: "<host>[:port]". TLS SNI, the certificate check
    # and the Host header still name the url's host. For a name the network serves through another member's TCP
    # forward (Headscale dns.extraRecords): tailscaled's userspace proxy resolves only peer names itself and sends
    # every other name to the system resolver, which may answer an address the network cannot route.
    connect_via: str = ""
    # proxy only (`url` is then the upstream's base, https://<host>[:port])
    routes: tuple["Route", ...] = ()         # the allowlist: anything else is 404 at the gate
    max_body_bytes: int = PROXY_MAX_BODY
    max_response_bytes: int = PROXY_MAX_RESPONSE
    timeout_seconds: float = PROXY_TIMEOUT
    max_concurrent: int = PROXY_MAX_CONCURRENT
    oidc: github_oidc.Policy = github_oidc.Policy()   # the caller's GitHub Actions token (off | log | enforce)
    # Callers that present no GitHub Actions token and are admitted by their OWN credential instead (`oidcAllow`):
    # a signature the gate verifies over the raw body, or a client address. Read only when the token did not verify.
    oidc_allow: tuple["AllowRule", ...] = ()

    @property
    def host_port(self) -> tuple[str, int, str]:
        u = urllib.parse.urlsplit(self.url)
        path = u.path or "/"
        if u.query:
            path += "?" + u.query
        return u.hostname or "", u.port or (443 if u.scheme == "https" else 80), path

    @property
    def dial(self) -> tuple[str, int]:
        """The host and port the TCP connection (or the proxy's CONNECT) goes to."""
        host, port, _ = self.host_port
        if not self.connect_via:
            return host, port
        h, _, p = self.connect_via.partition(":")
        return h, int(p) if p else port


@dataclass(frozen=True)
class Route:
    """One allowlisted machine call: an exact path, or a prefix when the path ends in '/'."""
    method: str
    path: str

    @property
    def prefix(self) -> bool:
        return self.path.endswith("/")

    def matches(self, method: str, path: str) -> bool:
        if method != self.method:
            return False
        return path.startswith(self.path) if self.prefix else path == self.path

    def __str__(self) -> str:
        return f"{self.method} {self.path}"


# The largest body a signature rule reads into memory to verify. Every admitted caller signs a small JSON event.
ALLOW_SIGNED_MAX_BODY = 1024 * 1024
SIGNATURE_HEADER = "X-Hub-Signature-256"
ALLOWED = "allowed"   # a proxy caller verdict: no verified token, admitted by an `oidcAllow` rule


@dataclass(frozen=True)
class AllowRule:
    """One caller admitted WITHOUT a GitHub Actions token (`oidcAllow`), on one route: by its signature
    (`X-Hub-Signature-256`, HMAC-SHA256 of the raw body with one of `secret_files`) or by its client address
    (`sources`). Exactly one of the two. Consulted only when the token is missing or invalid."""
    name: str
    route: Route
    secret_files: tuple[str, ...] = ()
    sources: tuple = ()
    max_body_bytes: int = ALLOW_SIGNED_MAX_BODY

    def matches(self, method: str, path: str) -> bool:
        return self.route.matches(method, path)

    def source_ok(self, client_ip: str) -> bool:
        try:
            ip = ipaddress.ip_address(client_ip)
        except ValueError:
            return False
        return any(ip.version == n.version and ip in n for n in self.sources)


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
    alert_volume_percent: float = 80.0
    backoff_base: float = 5.0
    backoff_max: float = 15 * 60
    forward_timeout: float = 30.0
    public_port: int = 8080
    admin_port: int = 8081
    admin_bind: str = "0.0.0.0"
    public_host: str = ""                    # the gate's public name: X-Forwarded-Host on every proxied request
    # Peers whose X-Real-IP names the real client (the public ingress controller). Any other peer IS the client.
    trusted_proxies: tuple = ()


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
        _need(source in ALL_SOURCES, f"target {name!r}: source {source!r} is not one of {ALL_SOURCES}")
        if source == PROXY:
            targets[name] = _proxy_target(name, t)
            continue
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
            connect_via=_connect_via(name, t),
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
        alert_volume_percent=float(a.get("volumePercent", 80)),
        backoff_base=float(q.get("backoffBaseSeconds", 5)),
        backoff_max=float(q.get("backoffMaxSeconds", 900)),
        forward_timeout=float(q.get("forwardTimeoutSeconds", 30)),
        public_port=int(raw.get("publicPort", 8080)),
        admin_port=int(raw.get("adminPort", 8081)),
        admin_bind=str(raw.get("adminBind") or "0.0.0.0"),
        public_host=str(raw.get("publicHost") or ""),
        trusted_proxies=tuple(_network(c) for c in (raw.get("trustedProxies") or [])),
    )
    if any(t.source == PROXY for t in targets.values()):
        _need(bool(DNS_NAME.match(cfg.public_host)), f"publicHost {cfg.public_host!r} must be the gate's public DNS name (proxy targets send it as X-Forwarded-Host)")
    _need(cfg.record_retention_seconds >= cfg.retention_seconds, "queue.recordRetentionDays is shorter than queue.retentionDays")
    if cfg.proxy:
        _need(bool(re.match(r"^[A-Za-z0-9.-]+:[0-9]{1,5}$", cfg.proxy)), f"proxy {cfg.proxy!r} is not host:port")
    return cfg


def _network(cidr) -> ipaddress.IPv4Network | ipaddress.IPv6Network:
    try:
        return ipaddress.ip_network(str(cidr), strict=True)
    except ValueError as e:
        raise ConfigError(f"trustedProxies entry {cidr!r} is not a CIDR: {e}") from None


CONNECT_VIA = re.compile(r"^(?P<host>[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+)(:(?P<port>[0-9]{1,5}))?$")


def _connect_via(name: str, t: dict) -> str:
    """`connectVia`: a lower-case DNS name with an optional port 1-65535, or absent. Never an address: the network
    renumbers members, and a name says which member carries the connection."""
    v = t.get("connectVia")
    if v in (None, ""):
        return ""
    m = CONNECT_VIA.match(str(v))
    _need(bool(m) and not m.group("host").rsplit(".", 1)[-1].isdigit()
          and (m.group("port") is None or 0 < int(m.group("port")) <= 65535),
          f"target {name!r}: connectVia {v!r} must be <dns-name>[:port]")
    return str(v)


def _proxy_target(name: str, t: dict) -> Target:
    """A synchronous machine-call target. Refused: a name that is a webhook prefix, a non-https upstream or one
    with a path/query, no routes, a route whose method or path is not one the matcher can hold exactly."""
    _need(name not in SOURCES, f"target {name!r}: a proxy target cannot be named like the webhook prefix /{name}/")
    upstream = str(t.get("upstream", ""))
    u = urllib.parse.urlsplit(upstream)
    try:
        port_ok = u.port is None or 0 < u.port   # urlsplit raises past 65535
    except ValueError:
        port_ok = False
    _need(port_ok, f"target {name!r}: upstream {upstream!r} has no valid port (1-65535)")
    _need(u.scheme == "https" and bool(u.hostname) and u.path in ("", "/") and not u.query and not u.fragment
          and u.username is None, f"target {name!r}: upstream {upstream!r} must be https://<host>[:port] (no path)")
    routes = []
    items = t.get("routes") or []
    _need(isinstance(items, list) and items, f"target {name!r}: no routes — a proxy target admits only an explicit allowlist")
    for r in items:
        _need(isinstance(r, dict), f"target {name!r}: route {r!r} is not {{method, path}}")
        method, path = str(r.get("method", "")), str(r.get("path", ""))
        _need(method in PROXY_METHODS, f"target {name!r}: route method {method!r} is not one of {PROXY_METHODS}")
        _need(path.startswith("/"), f"target {name!r}: route path {path!r} must start with '/'")
        _need(path != "/", f"target {name!r}: route {method} / admits every path — name the paths")
        _need(normalise_path(path) == path and "%" not in path,
              f"target {name!r}: route path {path!r} is not a normalised path (no '..', '.', '//', '%', '\\')")
        routes.append(Route(method, path))

    def positive(key, default, cast):
        v = t.get(key, default)
        whole = (isinstance(v, int) and not isinstance(v, bool)) or (isinstance(v, float) and v.is_integer())
        _need(whole and v > 0, f"target {name!r}: {key} {v!r} must be a positive whole number")
        return cast(v)

    max_body = positive("maxBodyBytes", PROXY_MAX_BODY, int)
    oidc = _oidc_policy(name, t)
    return Target(
        name=name,
        source=PROXY,
        url=f"https://{u.netloc}",
        insecure_skip_verify=bool(t.get("insecureSkipVerify", False)),
        connect_via=_connect_via(name, t),
        routes=tuple(routes),
        max_body_bytes=max_body,
        max_response_bytes=positive("maxResponseBytes", PROXY_MAX_RESPONSE, int),
        timeout_seconds=positive("timeoutSeconds", PROXY_TIMEOUT, float),
        max_concurrent=positive("maxConcurrent", PROXY_MAX_CONCURRENT, int),
        oidc=oidc,
        oidc_allow=_oidc_allow(name, t, oidc, tuple(routes), max_body),
    )


ALLOW_NAME = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")


def _oidc_allow(name: str, t: dict, oidc: github_oidc.Policy, routes: tuple[Route, ...], max_body: int) -> tuple[AllowRule, ...]:
    """`oidcAllow`: the callers admitted without a token. Refused: a list on a target that checks no token (it would
    admit nothing the target does not already admit), a rule whose route is not inside the target's own allowlist, a
    rule with both or neither of `secretFiles` / `sources`, a missing secret FILE, a source that is not a CIDR, and
    a source of the whole address space."""
    items = t.get("oidcAllow")
    if items in (None, []):
        return ()
    _need(isinstance(items, list), f"target {name!r}: oidcAllow must be a list")
    _need(oidc.mode != "off", f"target {name!r}: oidcAllow needs requireGitHubOidc log or enforce — with off every caller is admitted already")
    rules: list[AllowRule] = []
    for r in items:
        _need(isinstance(r, dict), f"target {name!r}: oidcAllow entry {r!r} is not an object")
        rn = str(r.get("name", ""))
        _need(bool(ALLOW_NAME.match(rn)), f"target {name!r}: oidcAllow name {rn!r} is not a lower-case DNS label")
        _need(rn not in {x.name for x in rules}, f"target {name!r}: oidcAllow {rn!r} is declared twice")
        method, path = str(r.get("method", "")), str(r.get("path", ""))
        _need(method in PROXY_METHODS, f"target {name!r}: oidcAllow {rn!r}: method {method!r} is not one of {PROXY_METHODS}")
        _need(path.startswith("/") and path != "/" and normalise_path(path) == path and "%" not in path,
              f"target {name!r}: oidcAllow {rn!r}: path {path!r} is not a normalised path below '/'")
        route = Route(method, path)
        _need(any(x.matches(method, path) and (not route.prefix or x.prefix) for x in routes),
              f"target {name!r}: oidcAllow {rn!r}: {route} is not inside the target's routes")
        secrets = r.get("secretFiles") or []
        sources = r.get("sources") or []
        _need(isinstance(secrets, list) and isinstance(sources, list), f"target {name!r}: oidcAllow {rn!r}: secretFiles / sources must be lists")
        _need(bool(secrets) != bool(sources), f"target {name!r}: oidcAllow {rn!r} names exactly one of secretFiles (a signature) or sources (an address)")
        for f in secrets:
            _need(os.path.isfile(str(f)), f"target {name!r}: oidcAllow {rn!r}: secret file {f} does not exist")
        nets = []
        for c in sources:
            try:
                n = ipaddress.ip_network(str(c), strict=True)
            except ValueError as e:
                raise ConfigError(f"target {name!r}: oidcAllow {rn!r}: source {c!r} is not a CIDR: {e}") from None
            _need(n.prefixlen > 0, f"target {name!r}: oidcAllow {rn!r}: source {c} admits every address")
            nets.append(n)
        _need(not (sources and "maxBodyBytes" in r), f"target {name!r}: oidcAllow {rn!r}: maxBodyBytes applies to a signature rule only — an address rule reads no body")
        for x in rules:
            _need(not (x.route.method == method and (x.route.matches(method, path) or route.matches(method, x.route.path))),
                  f"target {name!r}: oidcAllow {rn!r} overlaps {x.name!r} ({route} / {x.route}) — one request, one rule")
        mb = r.get("maxBodyBytes", ALLOW_SIGNED_MAX_BODY)
        _need(isinstance(mb, int) and not isinstance(mb, bool) and 0 < mb <= max_body,
              f"target {name!r}: oidcAllow {rn!r}: maxBodyBytes {mb!r} must be a positive whole number up to the target's {max_body}")
        rules.append(AllowRule(name=rn, route=route, secret_files=tuple(str(f) for f in secrets), sources=tuple(nets),
                               max_body_bytes=mb))
    return tuple(rules)


def _oidc_policy(name: str, t: dict) -> github_oidc.Policy:
    """`requireGitHubOidc`: off (default) | log (verify, record the verdict, forward anyway) | enforce (401 at the gate
    unless verified). Any mode but off needs the audiences a token may be minted for and the repository owners
    (by name, `oidcOwners`, or numeric id, `oidcOwnerIds`) whose workflows may call."""
    mode = str(t.get("requireGitHubOidc", "off"))
    _need(mode in github_oidc.MODES, f"target {name!r}: requireGitHubOidc {mode!r} is not one of {github_oidc.MODES}")
    auds = t.get("oidcAudiences") or []
    owners = t.get("oidcOwners") or []
    ids = t.get("oidcOwnerIds") or []
    _need(all(isinstance(x, list) for x in (auds, owners, ids)), f"target {name!r}: oidcAudiences / oidcOwners / oidcOwnerIds must be lists")
    for a in auds:
        u = urllib.parse.urlsplit(str(a))
        _need(isinstance(a, str) and u.scheme == "https" and bool(u.hostname), f"target {name!r}: oidc audience {a!r} must be an https URL")
    for o in owners:
        _need(isinstance(o, str) and bool(re.match(r"^[A-Za-z0-9]([A-Za-z0-9-]{0,38})$", o)), f"target {name!r}: oidc owner {o!r} is not a GitHub account name")
    for i in ids:
        _need((isinstance(i, int) and not isinstance(i, bool) and i > 0) or (isinstance(i, str) and i.isascii() and i.isdigit()),
              f"target {name!r}: oidc owner id {i!r} is not a number")
    if mode != "off":
        _need(bool(auds), f"target {name!r}: requireGitHubOidc {mode} needs oidcAudiences — the audiences callers mint tokens for")
        _need(bool(owners or ids), f"target {name!r}: requireGitHubOidc {mode} needs oidcOwners or oidcOwnerIds — whose workflows may call")
    return github_oidc.Policy(mode=mode, audiences=tuple(auds), owners=tuple(o.lower() for o in owners),
                              owner_ids=tuple(str(i) for i in ids))


def normalise_path(raw: str) -> str | None:
    """The DECODED path a route is matched against, or None when the raw path could be read two ways.

    Refused before anything is matched, so no route can be escaped into another: anything outside RFC 3986's path
    characters (a backslash, a NUL, a space, a raw non-ASCII byte); a malformed escape; an escape that encodes a
    character with structure ('/', '\\', '.', '%' — so neither %2f nor %2e%2e nor a double-encoded %252e survive)
    or a control character; an escape sequence that is not strict UTF-8 (overlong forms such as %c0%ae); an empty
    segment ('//'); a '.' or '..' segment (also as '..;x'). A trailing '/' is kept (a prefix is matched with it)."""
    if not RAW_PATH.match(raw):
        return None
    i = raw.find("%")
    while i != -1:
        pair = raw[i + 1:i + 3]
        if len(pair) != 2 or not all(c in "0123456789abcdefABCDEF" for c in pair):
            return None
        b = int(pair, 16)
        if b < 0x20 or b == 0x7F or chr(b) in "/\\.%":
            return None
        i = raw.find("%", i + 3)
    try:
        decoded = urllib.parse.unquote_to_bytes(raw).decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        return None
    segments = decoded.split("/")[1:]
    for k, seg in enumerate(segments):
        if seg == "" and k != len(segments) - 1:
            return None
        if seg.split(";", 1)[0] in (".", ".."):
            return None
    return decoded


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
    body            BLOB,               -- dropped once the delivery leaves the retention window
    duration_ms     REAL                -- proxied requests: from the request line to the last byte answered
);
CREATE INDEX IF NOT EXISTS deliveries_due ON deliveries(state, target, next_attempt_at);
CREATE INDEX IF NOT EXISTS deliveries_received ON deliveries(received_at);
-- NO index may be added here for an existing queue: this script runs before the servers listen, and building an index
-- reads every row of a filled queue. One did (deliveries_with_body) and outlasted the start-up probe; only the second
-- start got through. Building one later is no better: SQLite has one writer, so every intake would wait for it.
-- A queue that already has deliveries_with_body KEEPS it: the version that made it names it (INDEXED BY) and builds it
-- again when it is missing, so dropping it would stall a rollback to that version.
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""


BODIES_DROPPED_TO = "bodies_dropped_to"   # meta: JSON [received_at, id] of the last row whose body was dropped
STALE_FRONT = 200                         # waiting deliveries the alert looks at, per target: due, and awaiting a retry
DROP_BATCH = 200                          # rows per hold of the queue lock
DROP_SECONDS = 20.0                       # one pass's share of the minute; the next pass goes on where it stopped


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
        # a queue written by the webhook-only gate has no duration column yet
        cols = {r[1] for r in self._db.execute("PRAGMA table_info(deliveries)").fetchall()}
        if "duration_ms" not in cols:
            self._db.execute("ALTER TABLE deliveries ADD COLUMN duration_ms REAL")
        # a proxied request's caller verdict (requireGitHubOidc): '' when the target does not check
        if "auth" not in cols:
            self._db.execute("ALTER TABLE deliveries ADD COLUMN auth TEXT NOT NULL DEFAULT ''")
        # The probe's OWN connection and lock. Every other read and write shares `_lock`, and the monitor's
        # maintenance (expire) and an operator's /status scan the whole table under it; on a queue that holds a
        # week of bodies (~2 GB) one such pass outlasted the probe's timeout, so the kubelet killed a healthy gate
        # during start-up (2026-12-06). In WAL mode a reader never waits for a writer, so this answers at once.
        self._probe_lock = threading.Lock()
        self._probe = sqlite3.connect(path, check_same_thread=False, isolation_level=None, timeout=5)

    def close(self) -> None:
        with self._probe_lock:
            self._probe.close()
        with self._lock:
            self._db.close()

    def ping(self) -> None:
        """The liveness question — does the queue file answer? — on the probe's own connection, never behind
        `_lock`. Raises when the database cannot be read."""
        with self._probe_lock:
            self._probe.execute("SELECT 1 FROM deliveries LIMIT 1").fetchall()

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

    def record_proxied(self, *, target: str, route: str, verdict: str, state: str, status: int, duration_ms: float,
                       reason: str = "", auth: str = "") -> int:
        """A proxied request's record: method + route, verdict, state, the status answered, the duration and the
        caller verdict (`auth`: who called, or why the token did not verify). Never its body, its headers, its
        query or its token."""
        now = self.clock()
        cur = self._x(
            "INSERT INTO deliveries(source,target,event,delivery_id,received_at,verdict,state,reason,last_status,duration_ms,attempts,auth)"
            " VALUES (?,?,?,?,?,?,?,?,?,?,1,?)",
            (PROXY, target, route[:300], "", now, verdict, state, reason[:300], status, round(duration_ms, 1), auth[:400]),
        )
        return int(cur.lastrowid)

    def proxy_auth(self, target: str, since: float | None = None, limit: int = 100) -> dict:
        """The caller verdicts of one target: per route {verified, allowed, missing, invalid} and the distinct callers
        (the verdict label: repository + workflow when verified, the `oidcAllow` rule when allowed, the reason
        otherwise), newest first."""
        where, args = "source=? AND target=? AND auth<>''", [PROXY, target]
        if since is not None:
            where += " AND received_at>=?"
            args.append(since)
        by_route: dict[str, dict] = {}
        for route, auth, n in self._x(f"SELECT event, auth, COUNT(*) FROM deliveries WHERE {where} GROUP BY event, auth", args).fetchall():
            outcome = auth.split(" ", 1)[0].rstrip(":")
            r = by_route.setdefault(route, {github_oidc.VERIFIED: 0, ALLOWED: 0, github_oidc.MISSING: 0, github_oidc.INVALID: 0})
            r[outcome] = r.get(outcome, 0) + n
        callers = [{"route": route, "auth": auth, "count": n, "lastSeenAgeSeconds": round(self.clock() - last, 1)}
                   for route, auth, n, last in self._x(
                       f"SELECT event, auth, COUNT(*), MAX(received_at) FROM deliveries WHERE {where}"
                       " GROUP BY event, auth ORDER BY MAX(received_at) DESC LIMIT ?", args + [limit]).fetchall()]
        return {"byRoute": by_route, "callers": callers}

    def proxy_counts(self) -> dict[str, dict]:
        out: dict[str, dict] = {}
        for target, state, status, n in self._x(
                "SELECT target, state, last_status, COUNT(*) FROM deliveries WHERE source=? GROUP BY target, state, last_status",
                (PROXY,)).fetchall():
            t = out.setdefault(target, {"byState": {}, "byStatus": {}})
            t["byState"][state] = t["byState"].get(state, 0) + n
            key = f"{status // 100}xx" if isinstance(status, int) else "none"
            t["byStatus"][key] = t["byStatus"].get(key, 0) + n
        return out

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
        lost = self._drop_bodies(now - retention)
        self._x("DELETE FROM deliveries WHERE received_at<=?", (now - record_retention,))
        return lost

    def _drop_bodies(self, cutoff: float) -> list[tuple]:
        """Every row received up to `cutoff`, going on where the last pass stopped: still queued → `lost`, and its body
        dropped. The mark is what keeps a pass to the rows that crossed the line since: a pass that reads every older
        record, or every waiting one, holds the queue lock for as long as the disk needs, and the intake, the workers
        and the proxy wait behind it (MeshWeaver#9376). The first pass on an old queue has every older record to
        visit once, so the work is cut into batches that each hold the lock briefly, and a pass ends after
        DROP_SECONDS. Returns the rows marked lost."""
        mark = self.get_meta(BODIES_DROPPED_TO)
        at, rid = json.loads(mark) if mark else (0.0, 0)
        end = time.monotonic() + DROP_SECONDS
        lost: list[tuple] = []
        while True:
            # answered from deliveries_received alone (it holds the row id): no row is read to find the batch
            rows = self._x("SELECT received_at, id FROM deliveries WHERE (received_at, id) > (?, ?) AND received_at<=?"
                           " ORDER BY received_at, id LIMIT ?", (at, rid, cutoff, DROP_BATCH)).fetchall()
            if not rows:
                return lost
            ids = [r[1] for r in rows]
            these = f"id IN ({','.join('?' * len(ids))})"
            # `+state`: by row id, never through deliveries_due, which would walk every waiting delivery
            queued = self._x(f"SELECT id, target, event, delivery_id FROM deliveries WHERE {these} AND +state=?", ids + [QUEUED]).fetchall()
            for row in queued:
                # `state` again: a worker may have delivered it since the read
                if self._x("UPDATE deliveries SET state=?, next_attempt_at=NULL,"
                           " last_error=CASE WHEN last_error='' THEN 'undelivered for the whole retention window' ELSE last_error END"
                           " WHERE id=? AND +state=?", (LOST, row[0], QUEUED)).rowcount:
                    lost.append(row)
            self._x(f"UPDATE deliveries SET body=NULL WHERE {these} AND body IS NOT NULL", ids)
            at, rid = rows[-1]
            # after the bodies are gone, never before: a pod that dies in between repeats a batch and skips none
            self.set_meta(BODIES_DROPPED_TO, json.dumps([at, rid]))
            if len(rows) < DROP_BATCH or time.monotonic() >= end:
                return lost
            time.sleep(0.01)   # let a waiting intake take the lock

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

    def stale_undelivered(self, older_than: float, targets, limit: int = 20) -> list[tuple]:
        """Up to `limit` deliveries waiting longer than `older_than`, the oldest of those found first. Read from the FRONT
        of each target's queue (deliveries_due, in due order), a bounded number: sorting every waiting delivery read
        the whole backlog each minute under the queue lock, so a backlog slowed the very workers that drain it. A
        delivery never tried is due since it arrived, so a target that is behind has its oldest ones in front. One that
        waits for a scheduled retry is due in the FUTURE, behind every due one, so those are read on their own."""
        now = self.clock()
        found = []
        for t in targets:
            for due in ("next_attempt_at<=?", "next_attempt_at>?"):
                found += [r for r in self._x("SELECT received_at, target, event, delivery_id, attempts, last_error FROM deliveries"
                                             f" WHERE state=? AND target=? AND {due} ORDER BY next_attempt_at LIMIT ?",
                                             (QUEUED, t, now, STALE_FRONT)).fetchall()
                          if r[0] <= now - older_than]
        return [r[1:] for r in sorted(found, key=lambda r: r[0])[:limit]]

    def recent(self, limit: int = 50) -> list[dict]:
        rows = self._x("SELECT id, source, target, event, delivery_id, received_at, verdict, state, reason, attempts,"
                       " delivered_at, last_status, last_error, duration_ms, auth FROM deliveries ORDER BY id DESC LIMIT ?", (limit,)).fetchall()
        keys = ("id", "source", "target", "event", "deliveryId", "receivedAt", "verdict", "state", "reason", "attempts",
                "deliveredAt", "lastStatus", "lastError", "durationMs", "auth")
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

    def connection(self, target: Target, timeout: float) -> http.client.HTTPConnection:
        """A connection to the target's receiver: through the network's CONNECT proxy when one is configured, TLS
        (and SNI) to the receiver itself. Nothing is sent until the first request goes out."""
        host, _, _ = target.host_port
        dhost, dport = target.dial
        ctx = self._context(target)
        # load_config admits https:// only; the plain-HTTP branch exists for the in-image unit tests, which have
        # no certificate tooling (the e2e test proves the TLS path against a real receiver).
        tls = urllib.parse.urlsplit(target.url).scheme == "https"
        if self.cfg.proxy:
            phost, pport = self.cfg.proxy.rsplit(":", 1)
            conn = (_HTTPSConnection(phost, int(pport), sni=host, timeout=timeout, context=ctx) if tls
                    else http.client.HTTPConnection(phost, int(pport), timeout=timeout))
            conn.set_tunnel(dhost, dport)   # CONNECT through the network's proxy; TLS (and SNI) to the receiver
            return conn
        return (_HTTPSConnection(dhost, dport, sni=host, timeout=timeout, context=ctx) if tls
                else http.client.HTTPConnection(dhost, dport, timeout=timeout))

    def send(self, target: Target, headers: list[list[str]], body: bytes) -> Outcome:
        _, _, path = target.host_port
        try:
            conn = self.connection(target, self.cfg.forward_timeout)
            try:
                host, port, _ = target.host_port
                default_port = 443 if urllib.parse.urlsplit(target.url).scheme == "https" else 80
                conn.putrequest("POST", path, skip_host=True, skip_accept_encoding=True)
                conn.putheader("Host", host if port == default_port else f"{host}:{port}")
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
    """One per target, so a slow or unreachable receiver delays only its own deliveries.

    A forward's OUTCOME is written to the queue after the receiver answered. When that write fails (a full volume:
    SQLite "database or disk is full"), the outcome is KEPT in memory and the next step writes it before anything
    is sent again: the row is still `queued` and due on disk, so without this a delivered notification was sent
    again on the next pass, and a retry ignored its backoff — measured 2026-12-06, a full volume turned one
    undeliverable Graph notification into a forward every ~31 s (388 in 3.5 h) instead of every 15 min. A worker
    whose step keeps failing pauses with the same exponential backoff, never a fixed second. The kept outcome is in
    memory only: a restart while the volume is still full forwards that row once more (at-least-once, as before) — an
    on-disk in-flight mark cannot help, since the volume that refuses the outcome refuses the mark too."""

    def __init__(self, cfg: Config, queue: Queue, hold: Hold, target: Target, forwarder: Forwarder, stop: threading.Event):
        super().__init__(name=f"worker-{target.name}", daemon=True)
        self.cfg, self.queue, self.hold, self.target, self.forwarder, self.stop = cfg, queue, hold, target, forwarder, stop
        self.unrecorded: tuple | None = None   # (rid, attempts, event, delivery_id, Outcome) the queue did not take yet
        self.errors = 0                        # consecutive failed steps: the pause before the next one

    def step(self) -> bool:
        """Forward at most one due delivery; True if one was attempted (or an unrecorded outcome was written)."""
        if self.unrecorded is not None:
            self._record(*self.unrecorded)     # raises again while the queue still refuses it; nothing is re-sent
            self.unrecorded = None
            return True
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
        try:
            self._record(rid, attempts, event, delivery_id, out)
        except Exception:
            self.unrecorded = (rid, attempts, event, delivery_id, out)
            LOG.error("outcome NOT recorded %s/%s %s delivery=%s (%s): kept, written before anything is sent again",
                      self.target.source, self.target.name, event, delivery_id, out.kind)
            raise
        return True

    def _record(self, rid: int, attempts: int, event: str, delivery_id: str, out: Outcome) -> None:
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

    def pause(self, worked: bool, failed: bool) -> float:
        """Seconds to wait before the next step: none after work, 1 s when idle, backoff after consecutive failures."""
        if failed:
            self.errors += 1
            return backoff(self.errors, self.cfg.backoff_base, self.cfg.backoff_max)
        self.errors = 0
        return 0.0 if worked else 1.0

    def run(self) -> None:
        while not self.stop.is_set():
            try:
                wait = self.pause(self.step(), failed=False)
            except Exception:  # a worker that dies silently is a queue that holds silently
                wait = self.pause(False, failed=True)
                LOG.exception("worker %s: unexpected error — next step in %.0fs", self.target.name, wait)
            if wait:
                self.stop.wait(wait)


# ── Status and the loud hold ──────────────────────────────────────────────────────────────────────────────


def queue_volume(db_path: str) -> dict | None:
    """The queue volume's usage: a full volume makes every queue write fail (SQLite "database or disk is full"),
    so it is an alert well before it is full. None when it cannot be read."""
    try:
        u = shutil.disk_usage(os.path.dirname(os.path.abspath(db_path)))
    except OSError:
        return None
    return {"totalBytes": u.total, "freeBytes": u.free, "usedPercent": round(100.0 * (u.total - u.free) / u.total, 1) if u.total else 0.0}


def alerts(cfg: Config, queue: Queue, hold: Hold, volume: dict | None = None) -> list[dict]:
    """The alerts alone: indexed reads only (the due index, the hold, the volume). The monitor asks this every
    minute, so it must never scan the table — the proxy counts of `status` do, and on a queue holding a week of
    bodies that scan ran for longer than the probe waits."""
    now = queue.clock()
    on = hold.on()
    since = hold.since()
    found = []
    stale = queue.stale_undelivered(cfg.alert_undelivered_seconds, cfg.targets)
    if stale:
        found.append({
            "kind": "undelivered",
            "message": f"{len(stale)}+ deliveries undelivered for more than {cfg.alert_undelivered_seconds / 60:.0f} min",
            "deliveries": [{"target": t, "event": e, "deliveryId": d, "attempts": a, "lastError": err} for t, e, d, a, err in stale],
        })
    if on and since is not None and now - since > cfg.alert_hold_seconds:
        found.append({"kind": "hold", "message": f"hold on for {(now - since) / 60:.0f} min (more than {cfg.alert_hold_seconds / 60:.0f})"})
    volume = volume if volume is not None else queue_volume(cfg.db_path)
    if volume is not None and volume["usedPercent"] >= cfg.alert_volume_percent:
        found.append({"kind": "volume", "message": f"queue volume {volume['usedPercent']:.0f}% used (alert at {cfg.alert_volume_percent:.0f}%):"
                       " a full volume refuses every delivery"})
    return found


def status(cfg: Config, queue: Queue, hold: Hold, in_flight=None, keys: "github_oidc.KeySet | None" = None) -> dict:
    now = queue.clock()
    on = hold.on()
    since = hold.since()
    oldest = queue.oldest_undelivered()
    volume = queue_volume(cfg.db_path)
    return {
        "counts": queue.counts(),
        "oldestUndeliveredAgeSeconds": round(now - oldest, 1) if oldest is not None else None,
        "hold": {"on": on, "sinceAgeSeconds": round(now - since, 1) if on and since is not None else None},
        "targets": {n: {"source": t.source, "url": t.url, **({"connectVia": t.connect_via} if t.connect_via else {})}
                    for n, t in cfg.targets.items()},
        "proxy": _proxy_status(cfg, queue, in_flight or {}),
        "volume": volume,
        **({"githubOidc": {"keySet": keys.status()}} if keys is not None else {}),
        "alerts": alerts(cfg, queue, hold, volume),
    }


class _HTTPSConnection(http.client.HTTPSConnection):
    """An HTTPS connection whose TLS server name (SNI and the certificate check) is fixed to the receiver's name,
    whatever host the TCP connection or the proxy's CONNECT goes to."""

    def __init__(self, host, port, *, sni: str, timeout, context):
        super().__init__(host, port, timeout=timeout, context=context)
        self._sni = sni

    def connect(self):
        http.client.HTTPConnection.connect(self)   # TCP, and the CONNECT tunnel when one is set
        self.sock = self._context.wrap_socket(self.sock, server_hostname=self._sni)


def _proxy_status(cfg: Config, queue: Queue, in_flight: dict) -> dict:
    counts = queue.proxy_counts()
    return {n: {"upstream": t.url, **({"connectVia": t.connect_via} if t.connect_via else {}), "routes": [str(r) for r in t.routes], "inFlight": in_flight.get(n, 0),
                "maxConcurrent": t.max_concurrent, **counts.get(n, {"byState": {}, "byStatus": {}}),
                "githubOidc": {"mode": t.oidc.mode, "audiences": list(t.oidc.audiences), "owners": list(t.oidc.owners),
                               "ownerIds": list(t.oidc.owner_ids),
                               "allow": [{"name": a.name, "route": str(a.route),
                                          "by": "signature" if a.secret_files else "source"} for a in t.oidc_allow],
                               **(queue.proxy_auth(n) if t.oidc.mode != "off" else {})}}
            for n, t in cfg.targets.items() if t.source == PROXY}


def check_alerts(cfg: Config, queue: Queue, hold: Hold) -> list[dict]:
    """The loud half (every minute): every alert is a WARNING line, and every delivery that turns `lost` an
    ERROR line naming it. TODO (README → *Follow-up: file Feedback on control*): also file a Feedback node."""
    for rid, target, event, delivery_id in queue.expire(cfg.retention_seconds, cfg.record_retention_seconds):
        LOG.error("LOST target=%s event=%s delivery=%s row=%d — undelivered for the whole retention window", target, event,
                  delivery_id, rid)
    found = alerts(cfg, queue, hold)
    for a in found:
        ids = ",".join(d["deliveryId"] for d in a.get("deliveries", [])[:10])
        LOG.warning("ALERT %s: %s%s", a["kind"], a["message"], f" deliveries={ids}" if ids else "")
    return found


# ── HTTP ──────────────────────────────────────────────────────────────────────────────────────────────────


def client_address(cfg: Config, peer: str, headers) -> str:
    """The address X-Forwarded-For names: the SOCKET peer — unless that peer is a trusted proxy (the public ingress
    controller, `trustedProxies`), whose own X-Real-IP then names the client. A header from any other peer is the
    client's own claim and is ignored."""
    try:
        ip = ipaddress.ip_address(peer)
    except ValueError:
        return peer
    if any(ip.version == n.version and ip in n for n in cfg.trusted_proxies):
        try:
            return str(ipaddress.ip_address((headers.get("X-Real-IP") or "").strip()))
        except ValueError:
            pass
    return str(ip)


def _connection_tokens(headers) -> set[str]:
    return {t.strip().lower() for v in (headers.get_all("Connection") or []) for t in str(v).split(",") if t.strip()}


def proxy_request_headers(headers, client_ip: str, public_host: str) -> list[tuple[str, str]]:
    """Everything the caller sent, unchanged (an HMAC signature, `Authorization: Bearer <OIDC>`, the content type)
    — except hop-by-hop headers and those named in Connection, Host, Content-Length, Expect, Cookie, and every
    forwarding header the CLIENT claimed (X-Forwarded-*, Forwarded, X-Real-IP), which the gate sets itself."""
    named = _connection_tokens(headers)
    out = [(k, v) for k, v in headers.items()
           if k.lower() not in STRIP_REQUEST and k.lower() not in named and not k.lower().startswith("x-forwarded-")]
    out += [("X-Forwarded-For", client_ip), ("X-Forwarded-Proto", "https"), ("X-Forwarded-Host", public_host)]
    return out


def proxy_response_headers(headers: list[tuple[str, str]]) -> list[tuple[str, str]]:
    """The receiver's answer headers, minus hop-by-hop ones (and those its Connection names), Server, Date and
    Content-Length (the gate sets those itself) and anything named Set-Cookie."""
    named = {t.strip().lower() for k, v in headers if k.lower() == "connection" for t in v.split(",") if t.strip()}
    return [(k, v) for k, v in headers
            if k.lower() not in STRIP_RESPONSE and k.lower() not in named and not k.lower().startswith("set-cookie")]


def answer(h, code: int, body: bytes, extra=(), ctype: str = "text/plain") -> None:
    h.send_response(code)
    h.send_header("Content-Type", ctype)
    h.send_header("X-Content-Type-Options", "nosniff")
    for k, v in extra:
        h.send_header(k, v)
    h.send_header("Content-Length", str(len(body)))
    h.send_header("Connection", "close")
    h.end_headers()
    h.wfile.write(body)
    h.close_connection = True


def end_answer(h) -> None:
    """End the answer now: nothing more is sent on this connection. An answer relayed without a Content-Length ends
    only when the connection does, so whatever runs before the handler returns would keep the caller waiting."""
    h.close_connection = True
    try:
        h.wfile.flush()
        h.connection.shutdown(socket.SHUT_WR)
    except OSError:
        pass   # the caller is already gone


class _CallerGone(Exception):
    pass


class Gate:
    def __init__(self, cfg: Config, queue: Queue, forwarder: "Forwarder | None" = None,
                 verifier: "github_oidc.Verifier | None" = None):
        self.cfg, self.queue = cfg, queue
        self.hold = Hold(cfg, queue)
        self.forwarder = forwarder or Forwarder(cfg)
        self.verifier = verifier or github_oidc.Verifier()
        self._slots = {n: threading.BoundedSemaphore(t.max_concurrent) for n, t in cfg.targets.items() if t.source == PROXY}
        self._flight_lock = threading.Lock()
        self._in_flight = {n: 0 for n in self._slots}

    def in_flight(self) -> dict[str, int]:
        with self._flight_lock:
            return dict(self._in_flight)

    # ── Proxy targets ──

    def proxy_target_for(self, raw_target: str) -> Target | None:
        """The proxy target whose prefix the RAW request target names exactly (`/<name>/…`), else None."""
        seg = raw_target.split("?", 1)[0].split("/")
        if len(seg) >= 3 and seg[0] == "":
            t = self.cfg.targets.get(seg[1])
            if t is not None and t.source == PROXY:
                return t
        return None

    def proxy(self, h, method: str, target: Target) -> None:
        """Proxy ONE allowlisted request synchronously and answer the caller with the receiver's answer.

        `h` is the request handler (path, headers, rfile, client_address, and the response methods). The gate checks
        the CALLER (requireGitHubOidc: its GitHub Actions token) and narrows: the route, the size, the time, the
        concurrency, the hold. The receiver still authenticates every route itself, so `Authorization` travels on
        unchanged (control ignores a Bearer that is not its own `mw_` token, and its webhook inbox stores no
        Authorization). Every request is a record (method + route, status, duration, caller verdict)."""
        t0 = time.monotonic()
        label = f"{method} (no route)"
        auth = ""

        def record(verdict: str, state: str, code: int, reason: str = "") -> None:
            ms = (time.monotonic() - t0) * 1000
            # The answer ENDS before the record: the record waits for the queue's one lock, and a maintenance pass can
            # hold that for a minute. The receiver's inbox answers without a length, so its callers had the whole
            # answer and still timed out waiting for its end (MeshWeaver#10054).
            end_answer(h)
            # The record follows the answer: a queue that cannot be written (a full volume) loses the record, never
            # the request — the caller already has its answer, and a second answer would corrupt the connection.
            try:
                self.queue.record_proxied(target=target.name, route=label, verdict=verdict, state=state, status=code,
                                          duration_ms=ms, reason=reason, auth=auth)
            except sqlite3.Error as e:
                LOG.error("proxy %s %s: record not written (%s: %s)", target.name, label, type(e).__name__, e)
            log = LOG.info if state == PROXIED else LOG.warning
            log("proxy %s %s → %s %s %.0fms%s%s", target.name, label, code, state, ms, f": {reason}" if reason else "",
                f" [oidc {auth}]" if auth else "")

        def refuse(code: int, reason: str, state: str = REFUSED, extra=(), drain: int = 0) -> None:
            if drain:
                _drain(h.rfile, drain)
            msg = {401: b"unauthorized\n", 404: b"not found\n", 503: b"unavailable\n"}.get(code, b"refused\n")
            answer(h, code, msg, extra)
            record("refused", state, code, reason)

        # The body's length first, so EVERY refusal can read (and drop) a body it may hold before answering: a
        # caller still sending its body when the gate closes would see a reset instead of the refusal.
        lengths = h.headers.get_all("Content-Length") or []
        # ASCII digits only: str.isdigit() is true for U+00B2 (which int() refuses) and for non-ASCII decimals
        # (which int() accepts), and this runs before every refusal, so a bad header must never raise here.
        first = str(lengths[0]).strip() if lengths else ""
        one = len(set(lengths)) == 1 and first.isascii() and first.isdigit()
        drainable = int(first) if one and int(first) <= target.max_body_bytes else 0

        raw = h.path
        if len(raw) > MAX_REQUEST_TARGET:
            return refuse(414, "request target too long", drain=drainable)
        raw_path, has_query, raw_query = raw.partition("?")
        decoded = normalise_path(raw_path)
        if decoded is None:
            return refuse(404, "path not normalised", drain=drainable)
        if has_query and not RAW_QUERY.match(raw_query):
            return refuse(400, "query not well formed", drain=drainable)
        rest_raw, rest = raw_path[len(target.name) + 1:], decoded[len(target.name) + 1:]
        route = next((r for r in target.routes if r.matches(method, rest)), None)
        if route is not None:
            label = str(route)
        # The caller's identity BEFORE the allowlist answers: under `enforce` an unauthenticated caller learns
        # nothing (401 for every path, listed or not) and nothing of its request reaches the upstream.
        # A caller without a verified token may still be ADMITTED by its own credential (`oidcAllow`): its client
        # address now, its signature once the body is read (below). Under `log` the same verdict is recorded, so
        # /status says who `enforce` would refuse before it does.
        signed: AllowRule | None = None
        enforce = target.oidc.mode == "enforce"
        unauthorised = [("WWW-Authenticate", 'Bearer realm="incoming-gate"')]
        if target.oidc.mode != "off":
            v = self.verifier.verify_request(h.headers, target.oidc)
            auth = v.label() if v.ok else f"{v.label()} ua={str(h.headers.get('User-Agent') or '')[:80]}"
            admitted = v.ok
            rule = None if v.ok else next((a for a in target.oidc_allow if a.matches(method, rest)), None)
            if rule is not None and rule.sources:
                if rule.source_ok(client_address(self.cfg, h.client_address[0], h.headers)):
                    auth, admitted = f"allowed: {rule.name} by source; {auth}", True
                else:
                    auth = f"{auth} [allow {rule.name}: source not listed]"
            elif rule is not None:
                signed = rule   # decided once the body is read
            if not admitted and signed is None and enforce:
                return refuse(401, "no verified GitHub Actions token", extra=unauthorised, drain=drainable)
        if route is None:
            return refuse(404, "no route", drain=drainable)

        te = (h.headers.get("Transfer-Encoding") or "").strip().lower()
        malformed = te not in ("", "identity") or len(set(lengths)) > 1 or (lengths and not str(lengths[0]).strip().isdigit())
        # A caller a signature rule has not admitted yet is decided FIRST under `enforce`: it learns nothing the
        # unverified caller does not (no 411/400/413, no hold), exactly the 401 every other unverified caller gets.
        if signed is not None and enforce and (malformed or int(lengths[0] if lengths else 0) > signed.max_body_bytes):
            auth = (f"{auth} [allow {signed.name}: " + ("body length not readable" if malformed else
                    f"body {lengths[0]} bytes over {signed.max_body_bytes}, not verified") + "]")
            return refuse(401, "no verified GitHub Actions token", extra=unauthorised, drain=0 if malformed else drainable)
        if te not in ("", "identity"):
            return refuse(411, "chunked request body (send Content-Length)")
        if len(set(lengths)) > 1 or (lengths and not str(lengths[0]).strip().isdigit()):
            return refuse(400, "Content-Length not one number")
        length = int(lengths[0]) if lengths else 0
        body = None
        if signed is not None:
            if length > signed.max_body_bytes:   # `log` only: `enforce` answered above
                auth = f"{auth} [allow {signed.name}: body {length} bytes over {signed.max_body_bytes}, not verified]"
            else:
                try:
                    body = _read_exact(h.rfile, length)
                except _CallerGone as e:
                    return refuse(400, f"caller's body incomplete: {e}")
                header = h.headers.get(SIGNATURE_HEADER)
                if verify_github_signature(body, header, [read_secret(f) for f in signed.secret_files]):
                    auth = f"allowed: {signed.name} by signature; {auth}"
                else:
                    why = "no signature" if not header else "signature does not match"
                    auth = f"{auth} [allow {signed.name}: {why}]"
                    if enforce:
                        return refuse(401, "no verified GitHub Actions token", extra=unauthorised)
        unread = 0 if body is not None else length   # a body the gate already read is not drained again
        if length > target.max_body_bytes:
            return refuse(413, f"body {length} bytes over {target.max_body_bytes}")
        if self.hold.on():
            return refuse(503, "hold on", HELD, [("Retry-After", "30")], drain=unread)
        slot = self._slots[target.name]
        if not slot.acquire(blocking=False):
            return refuse(503, f"{target.max_concurrent} requests in flight", SATURATED, [("Retry-After", "5")], drain=unread)
        with self._flight_lock:
            self._in_flight[target.name] += 1
        try:
            self._proxy(h, method, target, rest_raw + (("?" + raw_query) if has_query else ""), length,
                        bool(lengths) or method in ("POST", "PUT", "PATCH"), t0, record, body)
        finally:
            with self._flight_lock:
                self._in_flight[target.name] -= 1
            slot.release()

    def _proxy(self, h, method, target, upstream_target, length, send_length, t0, record, body=None) -> None:
        """`body`: the request body when the gate already read it (a signature rule); else it is streamed."""
        deadline = t0 + target.timeout_seconds
        host, port, _ = target.host_port
        default_port = 443 if urllib.parse.urlsplit(target.url).scheme == "https" else 80
        fwd = proxy_request_headers(h.headers, client_address(self.cfg, h.client_address[0], h.headers), self.cfg.public_host)
        conn = self.forwarder.connection(target, target.timeout_seconds)
        try:
            try:
                conn.putrequest(method, upstream_target, skip_host=True, skip_accept_encoding=True)
                conn.putheader("Host", host if port == default_port else f"{host}:{port}")
                for k, v in fwd:
                    conn.putheader(k, v)
                if send_length:
                    conn.putheader("Content-Length", str(length))
                conn.endheaders()
                remaining = 0 if body is not None else length
                if body is not None:
                    conn.send(body)
                while remaining:
                    try:
                        chunk = h.rfile.read(min(CHUNK, remaining))
                    except OSError as e:
                        raise _CallerGone(type(e).__name__) from None
                    if not chunk:
                        raise _CallerGone("body shorter than its Content-Length")
                    conn.send(chunk)
                    remaining -= len(chunk)
                    if time.monotonic() > deadline:
                        raise TimeoutError("request timeout")
                resp = conn.getresponse()
            except _CallerGone as e:
                return record("refused", REFUSED, 400, f"caller's body incomplete: {e}")
            except TimeoutError:
                answer(h, 504, b"receiver timed out\n")
                return record("proxied", TIMEOUT, 504, f"no answer within {target.timeout_seconds:.0f}s")
            except (OSError, http.client.HTTPException) as e:
                answer(h, 502, b"receiver unreachable\n")
                return record("proxied", UNREACHABLE, 502, f"{type(e).__name__}: {e}"[:300])

            status = resp.status
            declared = resp.getheader("Content-Length")
            n_declared = int(declared) if declared and declared.strip().isdigit() else None
            if n_declared is not None and n_declared > target.max_response_bytes:
                answer(h, 502, b"receiver's answer too large\n")
                return record("proxied", TRUNCATED, 502, f"answer {n_declared} bytes over {target.max_response_bytes}")
            no_body = method == "HEAD" or status in (204, 304) or 100 <= status < 200
            try:
                h.send_response(status, resp.reason)
                for k, v in proxy_response_headers(resp.getheaders()):
                    h.send_header(k, v)
                if n_declared is not None and (method == "HEAD" or not no_body):
                    h.send_header("Content-Length", str(n_declared))
                h.send_header("Connection", "close")   # an answer without a length ends when the connection does
                h.end_headers()
                h.close_connection = True
                total = 0
                while not no_body:
                    try:
                        chunk = resp.read(CHUNK)
                    except TimeoutError:
                        return record("proxied", TRUNCATED, status, "receiver stalled mid-answer; connection cut")
                    except (OSError, http.client.HTTPException) as e:
                        return record("proxied", TRUNCATED, status, f"receiver's answer cut: {type(e).__name__}")
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > target.max_response_bytes:
                        return record("proxied", TRUNCATED, status, f"answer over {target.max_response_bytes} bytes; connection cut")
                    h.wfile.write(chunk)
                    if time.monotonic() > deadline:
                        return record("proxied", TRUNCATED, status, "request timeout mid-answer; connection cut")
                h.wfile.flush()
            except OSError as e:
                return record("proxied", PROXIED, status, f"caller went away: {type(e).__name__}")
            return record("proxied", PROXIED, status)
        finally:
            conn.close()

    # ── Webhook targets ──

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


def _read_exact(rfile, n: int) -> bytes:
    """Exactly `n` bytes of the request body, or _CallerGone."""
    parts, remaining = [], n
    while remaining:
        try:
            chunk = rfile.read(min(CHUNK, remaining))
        except OSError as e:
            raise _CallerGone(type(e).__name__) from None
        if not chunk:
            raise _CallerGone("body shorter than its Content-Length")
        parts.append(chunk)
        remaining -= len(chunk)
    return b"".join(parts)


def _drain(rfile, n: int) -> None:
    """Read (and drop) a body the gate refuses, so the caller reads the answer instead of a reset connection."""
    try:
        while n > 0:
            chunk = rfile.read(min(CHUNK, n))
            if not chunk:
                return
            n -= len(chunk)
    except OSError:
        pass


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

        def send_response(self, code, message=None):
            self.answered = True   # from here on the caller has (the start of) an answer: never write a second one
            super().send_response(code, message)

        def _proxied(self, method: str) -> bool:
            target = gate.proxy_target_for(self.path)
            if target is None:
                return False
            self.answered = False
            try:
                gate.proxy(self, method, target)
            except Exception:
                LOG.exception("unexpected error proxying a request to %s", target.name)
                if not self.answered:
                    try:
                        self._answer(500, "text/plain", b"error\n")
                    except OSError:
                        pass
            self.close_connection = True
            return True

        def do_POST(self):
            if self._proxied("POST"):
                return
            u = urllib.parse.urlsplit(self.path)
            try:
                code, ctype, body = gate.handle_post(u.path, u.query, self.headers, _reader(self.rfile, self.headers))
            except sqlite3.Error as e:   # the queue cannot take the delivery: the sender must see a failure
                LOG.error("delivery NOT accepted: the queue is not writable (%s: %s)", type(e).__name__, e)
                code, ctype, body = 503, "text/plain", b"queue unavailable\n"
            except Exception:
                LOG.exception("unexpected error answering a delivery")
                code, ctype, body = 500, "text/plain", b"error\n"
            self._answer(code, ctype, body)

        def _other(method):
            def handle(self):
                if not self._proxied(method):
                    self._answer(404, "text/plain", b"not found\n")
            return handle

        do_GET, do_PUT, do_DELETE, do_PATCH, do_HEAD = _other("GET"), _other("PUT"), _other("DELETE"), _other("PATCH"), _other("HEAD")

        def do_OPTIONS(self):
            self._answer(404, "text/plain", b"not found\n")

    return Public


def make_admin_handler(cfg: Config, queue: Queue, hold: Hold, in_flight=lambda: {}, keys=None):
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
                    queue.ping()
                    self._json(200, {"ok": True})
                except Exception as e:
                    self._json(503, {"ok": False, "error": type(e).__name__})
            elif p == "/status":
                doc = status(cfg, queue, hold, in_flight(), keys)
                doc["recent"] = queue.recent(50)
                self._json(200, doc)
            else:
                self._json(404, {"error": "not found"})

    return Admin


def serve(cfg: Config) -> None:
    queue = Queue(cfg.db_path)
    gate = Gate(cfg, queue, Forwarder(cfg))
    stop = threading.Event()
    fwd = Forwarder(cfg)
    for t in cfg.targets.values():
        if t.source != PROXY:   # a proxied request is answered synchronously; nothing of it is queued
            Worker(cfg, queue, gate.hold, t, fwd, stop).start()

    def monitor():
        # The first pass runs at once, but on this thread — never before the servers listen: on a full queue it
        # is the slowest thing the gate does, and the probe and the senders must not wait for it.
        while True:
            try:
                check_alerts(cfg, queue, gate.hold)
            except Exception:
                LOG.exception("monitor: unexpected error")
            if stop.wait(60):
                return

    public = ThreadingHTTPServer(("0.0.0.0", cfg.public_port), make_public_handler(gate))
    checks = any(t.oidc.mode != "off" for t in cfg.targets.values())
    admin = ThreadingHTTPServer((cfg.admin_bind, cfg.admin_port),
                                make_admin_handler(cfg, queue, gate.hold, gate.in_flight, gate.verifier.keys if checks else None))
    if checks:   # the key set is fetched before the first caller needs it (a failure is retried on use)
        threading.Thread(target=lambda: gate.verifier.keys.key(""), name="jwks", daemon=True).start()
    public.daemon_threads = admin.daemon_threads = True
    threading.Thread(target=admin.serve_forever, name="admin", daemon=True).start()
    LOG.info("listening: deliveries :%d, status :%d; targets: %s; hold: %s", cfg.public_port, cfg.admin_port,
             ", ".join(f"{t.source}/{t.name}" + (f" (oidc {t.oidc.mode})" if t.oidc.mode != "off" else "")
                       for t in cfg.targets.values()), gate.hold.on())
    threading.Thread(target=monitor, name="monitor", daemon=True).start()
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
