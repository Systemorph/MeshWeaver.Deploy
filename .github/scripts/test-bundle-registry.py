#!/usr/bin/env python3
"""EXECUTE the bundle-registry scripts against real registries, and prove what they do.

WHY
---
Doc/Architecture/PluginBundlesInTheRegistry puts plugin bundles into the fleet registry as OCI
artifacts, authorized per repository at the edge by memex's licence answer, and materialised into
the pre-warm's directory by an init container before the portal starts. Four pieces of shell do
all of it and nothing else executes them before a deploy:

  * core .github/scripts/push-bundle-publication.sh   the publisher (main-cd.yml's bake jobs and the
                                                 satellites' node-repo-publish-bake.yml call it
                                                 after the share seal)
  * core .github/scripts/install-oras.sh              the pinned ORAS install every lane runs first
  * deploy/helm/files/bundle-fetch.sh            the `bundle-fetch` init container's script
  * deploy/helm/files/registry-validate.sh       docker_auth's ext_auth hook, emitting the labels
                                                 the ACL in templates/registry/configmap.yaml
                                                 authorizes plugin repositories with

The first execution of an edit to any of them would otherwise be a production publish, a portal
that boots on a half-fetched shelf, or a registry that either denies every installation or lets a
plan-scoped licence pull a whole publication. This harness runs the REAL scripts, the REAL
distribution image and the REAL docker_auth image with the ConfigMap the chart RENDERS (helm
template, the registry example values), against a stub of memex's key→token exchange.

HOW IT STAYS HONEST
-------------------
* The scripts run from their real paths; a copy passes while the real thing rots.
* The docker_auth config and the validator are taken from the RENDERED chart, so the ACL under
  test is the ACL a deploy ships — an edit to the template is what this harness judges.
* Verdicts are read off the REGISTRY (what resolves, what lands on disk, byte for byte), never
  off a script's own log.
* Both directions are asserted for every account: what it MAY pull and what it MAY NOT. A matrix
  with only allows cannot tell "the ACL grants correctly" from "the ACL grants everything".
* The stub records every exchange it saw; the harness asserts the validator POSTed with the
  bearer, and that a wrong publisher password never reached it (docker_auth's static account
  short-circuits — if it did not, the publisher's password would be presented to memex).
* An exchange that gives NO definite answer — a 503, a late 503, a 5xx, a stall, no server at all —
  must reach the caller as distinguishable outcomes (MeshWeaver#7484): read off docker_auth's own
  500 body (the hook's exit code) and its log line, and the hook's limit is held against the
  exchange's budgets READ from the platform checkout, so a budget raised there reds here.
* Every case prints its denominator, and a run that asserted nothing FAILS.

WHAT THIS HARNESS CANNOT PROVE
------------------------------
The stub is not memex: it answers the `scope` array per key from a table. Which entries memex
puts there for a real grant is memex's contract (InstanceTokenEndpoints.EffectiveScope), asserted
in the Plugins repo. Here the entries are the documented shapes — `Plugins/*`,
`Reinsurance/UWDeepfield`, `Plugins/Edu`, `Plugins/*@pro` — and the assertion is what the EDGE
makes of each. No Kubernetes is involved either: the init container's mounts and environment are
asserted by check-chart-invariants (invariant 13); this harness runs the script those mounts feed.

The chart moved from core to this repository (core slimming); the publisher and the ORAS pin did
not, so `$MW_PLATFORM_ROOT` names the core checkout they are executed from.

Needs: docker, helm, openssl, shellcheck, PyYAML, $MW_PLATFORM_ROOT; ORAS is installed through the lanes' own
install-oras.sh (ONE pin, sha256-verified) unless $ORAS names a binary at that pin.
"""

from __future__ import annotations

import base64
import concurrent.futures
import http.server
import io
import json
import math
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover — asserted below as a preflight, with the install hint
    yaml = None

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent


def _platform_scripts() -> Path:
    """The PLATFORM's scripts — the publisher, the ORAS pin and the Docker Hub mirror resolver stay
    in core (main-cd.yml and every satellite's bake lane call them from there); the chart they are
    tested against lives HERE. The harness used to find both beside itself, because both lived in
    core. Now the core half comes from a checkout the caller DECLARES: `$MW_PLATFORM_ROOT` (the
    chart-gate lane checks core out at its declared platform ref). No fallback — an unset or wrong
    root is RED and names itself, never a silent run against whatever happens to be beside us."""
    root = os.environ.get("MW_PLATFORM_ROOT", "").strip()
    if not root:
        raise SystemExit("::error::MW_PLATFORM_ROOT is not set — point it at a Systemorph/MeshWeaver checkout; "
                         "the publisher, install-oras.sh and dockerhub-mirror.sh under test are core's")
    scripts = Path(root).resolve() / ".github" / "scripts"
    if not (scripts / "push-bundle-publication.sh").is_file():
        raise SystemExit(f"::error::MW_PLATFORM_ROOT={root} carries no .github/scripts/push-bundle-publication.sh — "
                         "it is not a MeshWeaver checkout")
    return scripts


PLATFORM_SCRIPTS = _platform_scripts()
PUSH = PLATFORM_SCRIPTS / "push-bundle-publication.sh"
FETCH = REPO / "deploy/helm/files/bundle-fetch.sh"
FETCH_HTTP = REPO / "deploy/helm/files/bundle-fetch-http.py"
VALIDATE = REPO / "deploy/helm/files/registry-validate.sh"
CHART = REPO / "deploy/helm"

# ORAS comes from install-oras.sh — the ONE pin (version + sha256 per platform) the bake lanes
# install with, so the client this harness executes the publisher with is the client the lanes
# publish with. A second pin table here was the drift this replaces.
INSTALL_ORAS = PLATFORM_SCRIPTS / "install-oras.sh"

IDENTITY = "s0123456789abcdef0123456789abcdef"
PUBLISHER_PASSWORD = "example-publisher-password"  # the hash in values.registry.example.yaml
KEYS = {
    "full": "mwi_full",  # Plugins/* plan-less + Reinsurance/UWDeepfield
    "pro": "mwi_pro",    # Plugins/*@pro — packages by tier, never the index
    "edu": "mwi_edu",    # Plugins/Edu only
    "none": "mwi_none",  # licensed for nothing → the exchange answers 403
}
SCOPES = {
    "mwi_full": ["Plugins/*", "Reinsurance/UWDeepfield"],
    "mwi_pro": ["Plugins/*@pro"],
    "mwi_edu": ["Plugins/Edu"],
}


def _seconds(relative: str, pattern: str) -> int:
    """One of the exchange's budgets, read from the platform checkout at the declared ref — never a
    copy of the number here, so a platform change to a budget is judged against the hook's limit."""
    path = Path(os.environ["MW_PLATFORM_ROOT"]).resolve() / relative
    m = re.search(pattern, path.read_text()) if path.is_file() else None
    if not m:
        raise SystemExit(f"::error::cannot read the exchange budget /{pattern}/ from {relative} in MW_PLATFORM_ROOT — "
                         "the budget moved; re-derive registry-validate.sh's EXCHANGE_ANSWER_LIMIT and update this harness")
    return int(m.group(1))


# The exchange's sequential budgets (registry-validate.sh's header names each), and the hook's limit.
RESOLUTION_BUDGET = _seconds("src/MeshWeaver.PluginCatalog/InstanceRegistryAuthenticator.cs",
                             r"ReadBudget \{ get; init; \} = TimeSpan\.FromSeconds\((\d+)\)")
def _ladder_budget() -> int:
    """MeshOperationOptions.QueryInitialBudget, COMPUTED from the executable source at the declared
    ref — never a documentation table that can lag it. It is Nest(Nest(Nest(Timeout))) with
    Nest(t) = max(t - NestingReserve, t * MinNestingFraction); every default and every link of that
    chain is matched, so a change to any of them is either followed here or RED, never silently
    stale. (A deployment that overrides Timeout in configuration is outside what source can tell.)"""
    rel = "src/MeshWeaver.Mesh.Contract/Services/MeshOperationOptions.cs"
    path = Path(os.environ["MW_PLATFORM_ROOT"]).resolve() / rel
    src = path.read_text() if path.is_file() else ""
    # Each default is matched in EITHER declaration shape the platform has shipped: a private
    # backing field (v3), or the C# 14 `field`-keyword property with an initializer (v4, core
    # #8179). Exactly one capture group per key either way; any third shape is RED below.
    def prop(name: str, value: str) -> str:
        return r"public \w+ " + name + r"\s*\{[^}]*\}\s*=\s*" + value + ";"
    seconds, number = r"TimeSpan\.FromSeconds\((\d+)\)", r"([0-9.]+)"
    shapes = {
        "timeout": "(?:" + r"private readonly TimeSpan timeout = " + seconds + ";|" + prop("Timeout", seconds) + ")",
        "reserve": "(?:" + r"private readonly TimeSpan nestingReserve = " + seconds + ";|" + prop("NestingReserve", seconds) + ")",
        "fraction": "(?:" + r"private readonly double minNestingFraction = " + number + ";|" + prop("MinNestingFraction", number) + ")",
    }
    chain = [
        r"public TimeSpan NestedTimeout => Nest\(Timeout\);",
        r"public TimeSpan PermissionEstablishmentBudget => Nest\(NestedTimeout\);",
        r"public TimeSpan QueryInitialBudget => Nest\(PermissionEstablishmentBudget\);",
        r"Nest\(TimeSpan enclosing\) => TimeSpan\.FromTicks\(Math\.Max\(\s*\(enclosing - NestingReserve\)\.Ticks,\s*"
        r"\(long\)\(enclosing\.Ticks \* MinNestingFraction\)\)\);",
    ]
    found = {k: re.search(p, src) for k, p in shapes.items()}
    missing = [p for p in list(shapes.values()) + chain if not re.search(p, src)]
    if missing:
        raise SystemExit(f"::error::cannot derive QueryInitialBudget from {rel} in MW_PLATFORM_ROOT — /{missing[0]}/ no longer "
                         "matches; the ladder moved: re-derive registry-validate.sh's EXCHANGE_ANSWER_LIMIT and update this harness")
    def value(m: re.Match) -> float:
        return float(next(g for g in m.groups() if g is not None))
    t, reserve, fraction = value(found["timeout"]), value(found["reserve"]), value(found["fraction"])
    for _ in range(3):
        t = max(t - reserve, t * fraction)
    return math.ceil(t)


LADDER_BUDGET = _ladder_budget()
SIGNING_KEY_BUDGET = _seconds("src/MeshWeaver.PluginCatalog/SyncTokenSigningKeyService.cs",
                              r"ReadTimeout = TimeSpan\.FromSeconds\((\d+)\)")
_limit = re.search(r"^EXCHANGE_ANSWER_LIMIT=(\d+)$", VALIDATE.read_text(), re.M)
HOOK_LIMIT = int(_limit.group(1)) if _limit else 0

# Indefinite answers of the exchange (MeshWeaver#7484): key → (seconds before answering, status);
# status None = the request is held open and never answered within the hook's limit.
OUTCOME_KEYS = {
    "mwi_unavailable": (0, 503),
    # The exchange's CORRECT 503 when its reads hang: it arrives once the resolution budget is spent.
    # A hook whose limit is that same budget hangs up first and reports a stall instead (the defect).
    "mwi_late_unavailable": (RESOLUTION_BUDGET + 1, 503),
    "mwi_server_error": (0, 500),
    "mwi_fault": (0, 502),
    "mwi_stall": (HOOK_LIMIT + 5, None),
    # A 200 whose status line and a COMPLETE scope array arrive, and then the rest of the body never
    # does: a hook that reads the status before the timeout would authorize from the partial body.
    "mwi_partial_grant": (0, "partial-200"),
    # A redirect whose target then stalls: the last status printed is the 3xx, the outcome a stall.
    "mwi_redirect_stall": (0, "redirect-then-stall"),
}
STALL_AFTER_REDIRECT = "/stall-after-redirect"

checks = 0
failures: list[str] = []


def ok(msg: str) -> None:
    global checks
    checks += 1
    print(f"  ✅ {msg}")


def bad(msg: str) -> None:
    global checks
    checks += 1
    failures.append(msg)
    print(f"  ❌ {msg}")


def expect(cond: bool, msg: str) -> None:
    (ok if cond else bad)(msg)


def run(cmd: list[str], **kw) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# ---------------------------------------------------------------------------------------------
# Preflight: every input asserted, RED naming what to provide. No skip-trapdoor.
# ---------------------------------------------------------------------------------------------
def preflight(work: Path) -> str:
    missing = []
    for tool, hint in (("docker", "docker engine (Colima locally)"), ("helm", "helm"),
                       ("openssl", "openssl"), ("shellcheck", "shellcheck"), ("tar", "tar")):
        if shutil.which(tool) is None:
            missing.append(f"{tool:10} not on PATH — {hint}")
    if yaml is None:
        missing.append("PyYAML     python3 has no 'yaml' module — pip install pyyaml")
    for f in (PUSH, FETCH, FETCH_HTTP, VALIDATE):
        if not f.is_file():
            missing.append(f"{f} is missing")
    if missing:
        print("::error::test-bundle-registry cannot run — provide the following:")
        for m in missing:
            print(f"  • {m}")
        sys.exit(1)
    info = run(["docker", "info", "--format", "{{.ServerVersion}}"])
    if info.returncode != 0:
        print(f"::error::docker is on PATH but the engine does not answer: {info.stderr.strip()}")
        sys.exit(1)
    # The lanes' own installer, executed (not re-implemented): $ORAS naming a binary is honoured by
    # the script itself, at the pin only. Its last line is `oras=<path>`; anything else is RED.
    if not INSTALL_ORAS.is_file():
        print(f"::error::{INSTALL_ORAS} is missing — the harness installs ORAS through the lanes' script")
        sys.exit(1)
    r = run(["bash", str(INSTALL_ORAS), str(work / "oras-install")])
    print(r.stdout.rstrip())
    line = (r.stdout.strip().splitlines() or [""])[-1]
    if r.returncode != 0 or not line.startswith("oras="):
        print(f"::error::install-oras.sh failed (exit {r.returncode}): {r.stderr.strip()[:400]}")
        sys.exit(1)
    oras = line[len("oras="):]
    if not (Path(oras).is_file() and os.access(oras, os.X_OK)):
        print(f"::error::install-oras.sh reported '{oras}', which is not an executable file")
        sys.exit(1)
    return oras


# ---------------------------------------------------------------------------------------------
# The fixture publication — the layout publish-bake-bundles.sh writes, with content that names
# itself so a byte-level diff has something to say.
# ---------------------------------------------------------------------------------------------
def make_publication(root: Path, tag: str = "one") -> Path:
    pub = root / f"publication-{tag}"
    (pub / "modules").mkdir(parents=True)
    (pub / "Pkg.A.zip").write_bytes(f"zip-a-{tag}\n".encode())
    (pub / "Pkg.B.zip").write_bytes(f"zip-b-{tag}\n".encode())
    # 🚨 The lanes write module packages under their LOWERCASED name while the bundle keeps the
    # package's case — the fixture mirrors that, or a case-sensitive lookup passes here and attaches
    # nothing in production (MeshWeaver.Plugins run 38215076376: 43 bundles, all `module=no`).
    # `pkg.m` is a module-only package: no bundle to ride in, so it must travel as a sidecar.
    (pub / "modules" / "pkg.a.module.nupkg").write_bytes(f"nupkg-a-{tag}\n".encode())
    (pub / "modules" / "pkg.m.module.nupkg").write_bytes(f"nupkg-m-{tag}\n".encode())
    (pub / "modules" / "_index").write_text("pkg.a.module.nupkg\npkg.m.module.nupkg\n")
    (pub / "source-commit.txt").write_text(f"{tag}0123456789abcdef\n")
    (pub / "repository.txt").write_text("Systemorph/MeshWeaver.Plugins\n")
    (pub / "architecture.txt").write_text("linux-x64\n")
    (pub / "platform-surface.json").write_text('{"assemblies":[{"name":"MeshWeaver.Mesh.Contract","types":["A.B"]}]}')
    # A sidecar no reader knows yet: it must ride along and land, or the "new sidecar needs no
    # chart change" promise is prose.
    (pub / "new-sidecar.txt").write_text("a file a later publisher added\n")
    (pub / "_complete").write_text("Pkg.A.zip\nPkg.B.zip\n")
    return pub


def tree(root: Path) -> dict[str, bytes]:
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob("*")) if p.is_file()}


# ---------------------------------------------------------------------------------------------
# Containers
# ---------------------------------------------------------------------------------------------
def through_dockerhub_mirror(image: str) -> str:
    """On a GitHub runner, a Docker Hub image is pulled from the fleet's digest-pinned GHCR mirror,
    never anonymously from docker.io (Doc/Architecture/DockerHubInCi): the hosted pool's shared
    egress IP spends the anonymous limit, and `toomanyrequests` red this job on 2026-10-09 (#6381).
    The mirror reference must carry the SAME digest the chart pins, so the bytes under test are the
    bytes the chart deploys. On a laptop the image is used as written."""
    first = image.split("/", 1)[0]
    on_docker_hub = "/" not in image or first == "docker.io" or ("." not in first and ":" not in first and first != "localhost")
    if not on_docker_hub or os.environ.get("GITHUB_ACTIONS") != "true":
        return image
    name, _, digest = image.removeprefix("docker.io/").partition("@")
    if not digest:
        raise SystemExit(f"::error::the chart names {image} without a digest — pin it (@sha256:…) so the mirror "
                         f"can prove the bytes this check executes are the bytes the chart deploys")
    r = run(["bash", str(PLATFORM_SCRIPTS / "dockerhub-mirror.sh"), "ref", name])
    if r.returncode != 0:
        print(r.stderr.strip())
        raise SystemExit(f"::error::{image} is a Docker Hub image and is not on the mirror — see the line above")
    mirrored = r.stdout.strip()
    if digest and not mirrored.endswith("@" + digest):
        raise SystemExit(f"::error::the chart pins {image} but .github/dockerhub-mirror.list mirrors {mirrored} — "
                         f"move the list's digest to the chart's, or the check would execute bytes the chart does not deploy")
    return mirrored


def image_pins() -> tuple[str, str]:
    example = yaml.safe_load((CHART / "values.registry.example.yaml").read_text())
    return (through_dockerhub_mirror(example["registry"]["image"]),
            through_dockerhub_mirror(example["registry"]["authImage"]))


def wait_http(url: str, want: set[int], tries: int = 60) -> bool:
    import time
    for _ in range(tries):
        try:
            with urllib.request.urlopen(url, timeout=2) as r:
                if r.status in want:
                    return True
        except urllib.error.HTTPError as e:
            if e.code in want:
                return True
        except Exception:
            pass
        time.sleep(0.5)
    return False


class Containers:
    def __init__(self) -> None:
        self.names: list[str] = []

    def start(self, name: str, args: list[str]) -> None:
        run(["docker", "rm", "-f", name])
        r = run(["docker", "run", "-d", "--name", name] + args)
        if r.returncode != 0:
            print(f"::error::docker run {name} failed: {r.stderr.strip()}")
            self.stop()
            sys.exit(1)
        self.names.append(name)

    def logs(self, name: str) -> str:
        r = run(["docker", "logs", name])
        return r.stdout + r.stderr

    def stop(self) -> None:
        for n in self.names:
            run(["docker", "rm", "-f", n])


# ---------------------------------------------------------------------------------------------
# The stub of POST /api/instances/token
# ---------------------------------------------------------------------------------------------
class Stub(http.server.BaseHTTPRequestHandler):
    seen: list[dict] = []

    def log_message(self, *a):  # quiet
        pass

    def do_GET(self):
        if self.path == STALL_AFTER_REDIRECT:  # case C's redirect target — not an exchange request
            time.sleep(HOOK_LIMIT + 5); return
        Stub.seen.append({"method": "GET", "path": self.path})
        self.send_response(405)
        self.end_headers()

    def do_POST(self):
        if self.path == STALL_AFTER_REDIRECT:
            time.sleep(HOOK_LIMIT + 5); return
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length)
        auth = self.headers.get("Authorization") or ""
        Stub.seen.append({"method": "POST", "path": self.path, "auth": auth,
                          "content_type": self.headers.get("Content-Type"), "body": body.decode()})
        key = auth.removeprefix("Bearer ").strip() if auth.startswith("Bearer ") else ""
        if self.path != "/api/instances/token":
            self.send_response(404); self.end_headers(); return
        if key in OUTCOME_KEYS:
            delay, status = OUTCOME_KEYS[key]
            time.sleep(delay)
            if status is None:
                return  # held open, then closed without a response — the hook must have given up by now
            if status == "partial-200":
                part = b'{"accessToken":"mwa_x","tokenType":"Bearer","expiresIn":900,"scope":["Plugins/*"],'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(part) + 64))
                self.end_headers()
                self.wfile.write(part); self.wfile.flush()
                time.sleep(HOOK_LIMIT + 5)
                return
            if status == "redirect-then-stall":
                self.send_response(302)
                self.send_header("Location", STALL_AFTER_REDIRECT)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            data = b'{"error":"stub"}'
            self.send_response(status)
            if status == 503:
                self.send_header("Retry-After", "5")
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if key in SCOPES:
            payload = {"accessToken": "mwa_x", "tokenType": "Bearer", "expiresIn": 900, "scope": SCOPES[key]}
            data = json.dumps(payload, separators=(",", ":")).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        elif key == KEYS["none"]:
            data = b'{"error":"This instance holds no current sync licence for the requested scope."}'
            self.send_response(403)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        else:
            self.send_response(401); self.end_headers()


def docker_config(path: Path, host: str, user: str, password: str) -> Path:
    token = base64.b64encode(f"{user}:{password}".encode()).decode()
    path.write_text(json.dumps({"auths": {host: {"auth": token}}}))
    return path


# ---------------------------------------------------------------------------------------------
# Case A — the publisher and the fetch, against a plain registry (no auth).
# ---------------------------------------------------------------------------------------------
def case_plain(oras: str, work: Path, containers: Containers, reg_image: str) -> None:
    print("\n== A. push-bundle-publication.sh and bundle-fetch.sh against a plain registry")
    port = free_port()
    containers.start(f"mw-bundle-plain-{os.getpid()}", [
        "-p", f"127.0.0.1:{port}:5000", "-e", "REGISTRY_STORAGE_DELETE_ENABLED=true",
        "-e", "OTEL_TRACES_EXPORTER=none", reg_image])
    host = f"localhost:{port}"
    expect(wait_http(f"http://{host}/v2/", {200}), f"distribution answers /v2/ on {host}")
    pub = make_publication(work, "one")
    env = dict(os.environ, ORAS=oras)

    def push(pubdir: Path, identity: str, *extra: str, env_extra: dict | None = None) -> subprocess.CompletedProcess:
        return run(["bash", str(PUSH), "--registry", host, "--source", "Plugins", "--identity", identity,
                    "--dir", str(pubdir), "--plain-http", *extra], env=dict(env, **(env_extra or {})))

    r = push(pub, IDENTITY, "--tag-run", "4242", "--release", "3.1.0")
    expect(r.returncode == 0, f"publisher exits 0 (stderr: {r.stderr.strip()[:300]})")
    facts = [l for l in r.stdout.splitlines() if l.startswith("bundle-publication: ")]
    index_line = next((l for l in facts if " index=" in l), "")
    index_digest = next((t.split("=", 1)[1] for t in index_line.split() if t.startswith("index=")), "")
    expect(index_digest.startswith("sha256:"), f"publisher printed the index digest ({index_digest})")
    bundle_lines = [l for l in facts if l.startswith("bundle-publication: bundle=")]
    expect(len(bundle_lines) == 2, f"publisher printed one fact per bundle ({len(bundle_lines)} of 2)")
    expect("bundles=2" in index_line, "publisher printed the bundle count")
    for name, module in (("Pkg.A", "yes"), ("Pkg.B", "no")):
        line = next((l for l in bundle_lines if f"bundle={name} " in l), "")
        expect(f"module={module}" in line and "digest=sha256:" in line, f"bundle {name}: digest and module={module}")

    def resolve(ref: str) -> str:
        rr = run([oras, "resolve", "--plain-http", f"{host}/{ref}"])
        return rr.stdout.strip() if rr.returncode == 0 else ""

    expect(resolve(f"plugins/plugins:{IDENTITY}") == index_digest, "the identity tag resolves to the index")
    expect(resolve(f"plugins/plugins:{IDENTITY}-4242") == index_digest, "the immutable run tag resolves to the same index")
    for name in ("pkg.a", "pkg.b"):
        d = resolve(f"plugins/plugins/{name}:{IDENTITY}")
        expect(d.startswith("sha256:"), f"bundle repository plugins/plugins/{name} is tagged {IDENTITY}")
        expect(any(f"digest={d}" in l for l in bundle_lines), f"…and its digest is the one the publisher printed")
        expect(resolve(f"plugins/plugins/{name}:{IDENTITY}-4242") == d, f"…and carries the run tag")
    expect(resolve("plugins/releases:3.1.0").startswith("sha256:"), "the release identity is recorded at plugins/releases:3.1.0")

    # The index names its members by digest and the sidecar manifest's config carries the facts.
    idx = run([oras, "manifest", "fetch", "--plain-http", f"{host}/plugins/plugins@{index_digest}"])
    index = json.loads(idx.stdout)
    expect(index.get("mediaType") == "application/vnd.oci.image.index.v1+json", "the publication is an OCI image index")
    roles = [m.get("annotations", {}).get("io.meshweaver.role") for m in index["manifests"]]
    pkgs = sorted(m.get("annotations", {}).get("io.meshweaver.package", "") for m in index["manifests"] if "io.meshweaver.package" in m.get("annotations", {}))
    expect(roles.count("sidecars") == 1 and pkgs == ["Pkg.A", "Pkg.B"], f"the index names the sidecar manifest and both bundles ({pkgs})")
    sidecar = next(m for m in index["manifests"] if m.get("annotations", {}).get("io.meshweaver.role") == "sidecars")
    cfg = run([oras, "manifest", "fetch-config", "--plain-http", f"{host}/plugins/plugins@{sidecar['digest']}"])
    config = json.loads(cfg.stdout)
    expect(config.get("sourceCommit") == "one0123456789abcdef" and config.get("architecture") == "linux-x64"
           and config.get("release") == "3.1.0" and config.get("identity") == IDENTITY,
           f"the config blob carries the publication's facts ({ {k: config.get(k) for k in ('sourceCommit', 'architecture', 'release')} })")
    expect(sorted(config.get("files", [])) == ["_complete", "architecture.txt", "modules/_index", "modules/pkg.m.module.nupkg",
                                                "new-sidecar.txt", "platform-surface.json", "repository.txt", "source-commit.txt"],
           f"the config blob lists every sidecar, the unknown one and the bundle-less module included ({config.get('files')})")
    # Read off the REGISTRY, not the log: Pkg.A's manifest carries its lowercased module as a module
    # layer; Pkg.B (no module — the negative control) carries the bundle layer alone.
    for name, want_titles in (("pkg.a", ["Pkg.A.zip", "modules/pkg.a.module.nupkg"]), ("pkg.b", ["Pkg.B.zip"])):
        mf = run([oras, "manifest", "fetch", "--plain-http", f"{host}/plugins/plugins/{name}:{IDENTITY}"])
        layers = json.loads(mf.stdout).get("layers", []) if mf.returncode == 0 else []
        titles = [l.get("annotations", {}).get("org.opencontainers.image.title") for l in layers]
        expect(titles == want_titles, f"bundle {name}'s manifest carries exactly {want_titles} ({titles})")
    expect(next((l.get("mediaType") for l in json.loads(run([oras, "manifest", "fetch", "--plain-http",
                f"{host}/plugins/plugins/pkg.a:{IDENTITY}"]).stdout)["layers"]
                if l.get("annotations", {}).get("org.opencontainers.image.title") == "modules/pkg.a.module.nupkg"), "")
           == "application/vnd.meshweaver.module.v1.nupkg", "…and the attached module layer has the module media type")
    expect([b["package"] for b in config.get("bundles", [])] == ["Pkg.A", "Pkg.B"], "the config blob lists the bundles with digests")

    # Idempotence: the same bytes with the same arguments push the same index digest.
    r2 = push(pub, IDENTITY, "--tag-run", "4243", "--release", "3.1.0")
    d2 = next((t.split("=", 1)[1] for l in r2.stdout.splitlines() for t in l.split() if t.startswith("index=")), "")
    expect(r2.returncode == 0 and d2 == index_digest, f"a second push of the same bytes yields the same index digest ({d2 == index_digest})")

    # The registry's sealed-skip (--skip-if-published): the lanes' mode. Same content under the
    # tag ⇒ nothing pushed, the existing digest reported, the release still recorded; different
    # content ⇒ pushed, the tag moves, the previous generation stays resident by digest; a
    # publication with no recorded source commit cannot be skipped and is refused outright.
    def index_of(res: subprocess.CompletedProcess) -> str:
        return next((t.split("=", 1)[1] for l in res.stdout.splitlines() for t in l.split() if t.startswith("index=")), "")

    r3 = push(pub, IDENTITY, "--tag-run", "4244", "--release", "3.1.0", "--skip-if-published")
    expect(r3.returncode == 0 and "skipped=already-published" in r3.stdout and index_of(r3) == index_digest,
           f"--skip-if-published on already-published content pushes nothing and reports the existing index (exit {r3.returncode})")
    expect(resolve(f"plugins/plugins:{IDENTITY}-4244") == "", "…and the run tag of the skipped run was NOT written")
    expect("release=3.1.0" in r3.stdout and resolve("plugins/releases:3.1.0").startswith("sha256:"),
           "…while the release identity is still recorded on the skipped run")
    two = make_publication(work, "two")
    r4 = push(two, IDENTITY, "--tag-run", "4245", "--skip-if-published")
    d4 = index_of(r4)
    expect(r4.returncode == 0 and "skipped=" not in r4.stdout and d4.startswith("sha256:") and d4 != index_digest,
           f"--skip-if-published with a DIFFERENT source commit republishes under a new index digest (exit {r4.returncode})")
    expect(resolve(f"plugins/plugins:{IDENTITY}") == d4, "…the identity tag moved to the new publication")
    old = run([oras, "manifest", "fetch", "--plain-http", f"{host}/plugins/plugins@{index_digest}"])
    expect(old.returncode == 0, "…and the previous generation is still resident by digest")
    r5 = push(two, IDENTITY, "--skip-if-published")
    expect(r5.returncode == 0 and "skipped=already-published" in r5.stdout and index_of(r5) == d4,
           "…a repeat of the new content is then skipped against the moved tag")
    # 🚨 The tag never moves BACKWARDS (Copilot's review of #6878): the share publisher skips an
    # OLDER commit as `superseded` but still materialises it, and without the same ordering here the
    # registry would roll back under shares that stayed newer. A stub `gh` answers the compare the
    # way the real API does: `ahead` when the published commit is newer and contains this one.
    ghbin = work / "gh-stub"
    ghbin.mkdir(exist_ok=True)
    (ghbin / "gh").write_text("#!/usr/bin/env bash\n"
                              "case \"$2\" in */compare/one0123456789abcdef...two0123456789abcdef) echo ahead ;;"
                              " *) echo diverged ;; esac\n")
    (ghbin / "gh").chmod(0o755)
    ordered = {"GH_TOKEN": "stub", "BAKE_CONTENT_REPOSITORY": "Systemorph/MeshWeaver.Plugins",
               "PATH": f"{ghbin}{os.pathsep}{os.environ['PATH']}"}
    r10 = push(pub, IDENTITY, "--tag-run", "4247", "--release", "3.1.1", "--skip-if-published", env_extra=ordered)
    expect(r10.returncode == 0 and "skipped=superseded" in r10.stdout and index_of(r10) == d4
           and resolve(f"plugins/plugins:{IDENTITY}") == d4,
           f"an OLDER commit than the tag names leaves the tag where it is (exit {r10.returncode})")
    expect(resolve(f"plugins/plugins:{IDENTITY}-4247") == "" and resolve("plugins/releases:3.1.1").startswith("sha256:"),
           "…writes no run tag, and still records the release identity")
    # A publication of the SAME content in an OLDER layout (pushed before modules rode with their
    # bundles case-insensitively — its config carries no "layout") is republished, never skipped:
    # its commit never moves, so a commit-only skip would keep it torn forever.
    legacy = push(pub, "slegacy", env_extra={"MW_TEST_PUBLICATION_LAYOUT": "1"})
    expect(legacy.returncode == 0 and index_of(legacy).startswith("sha256:"), "a publication of layout 1 is staged")
    r8 = push(pub, "slegacy", "--skip-if-published")
    expect(r8.returncode == 0 and "skipped=" not in r8.stdout and "layout '1'" in r8.stdout
           and index_of(r8).startswith("sha256:") and index_of(r8) != index_of(legacy)
           and resolve("plugins/plugins:slegacy") == index_of(r8),
           f"--skip-if-published REPUBLISHES same-commit content published in an older layout (exit {r8.returncode})")
    r9 = push(pub, "slegacy", "--skip-if-published")
    expect(r9.returncode == 0 and "skipped=already-published" in r9.stdout and index_of(r9) == index_of(r8),
           "…and once it is in the current layout, the same content is skipped again")
    nocommit = make_publication(work, "nocommit"); (nocommit / "source-commit.txt").write_text("unknown\n")
    r6 = push(nocommit, "snocommit", "--skip-if-published")
    expect(r6.returncode == 1 and "needs a recorded source commit" in r6.stdout and resolve("plugins/plugins:snocommit") == "",
           "a publication without a recorded source commit is refused under --skip-if-published, before any push")
    # Back to the fixture the fetch cases below diff against — with the same --release, because the
    # release rides in the sidecar config and therefore in the index digest.
    r7 = push(pub, IDENTITY, "--tag-run", "4246", "--release", "3.1.0")
    expect(r7.returncode == 0 and index_of(r7) == index_digest and resolve(f"plugins/plugins:{IDENTITY}") == index_digest,
           "re-pushing the first publication moves the tag back to its (unchanged) digest")

    # Refusals: nothing reaches the registry.
    unsealed = make_publication(work, "unsealed"); (unsealed / "_complete").unlink()
    r = push(unsealed, "sunsealed")
    expect(r.returncode == 1 and "carries no _complete" in r.stdout, "a directory without _complete is refused (exit 1)")
    expect(resolve("plugins/plugins:sunsealed") == "", "…and no tag was written")
    torn = make_publication(work, "torn"); (torn / "Pkg.B.zip").unlink()
    r = push(torn, "storn")
    expect(r.returncode == 1 and "Pkg.B.zip" in r.stdout and "absent" in r.stdout, "a _complete listing an absent bundle is refused (exit 1)")
    expect(resolve("plugins/plugins:storn") == "", "…and no tag was written")
    tornmod = make_publication(work, "tornmod"); (tornmod / "modules" / "pkg.a.module.nupkg").unlink()
    r = push(tornmod, "stornmod")
    expect(r.returncode == 1 and "modules/_index lists" in r.stdout, "a modules/_index listing an absent module is refused (exit 1)")
    twocase = make_publication(work, "twocase")
    (twocase / "modules" / "Pkg.A.module.nupkg").write_bytes(b"second spelling\n")
    (twocase / "modules" / "_index").write_text("pkg.a.module.nupkg\nPkg.A.module.nupkg\npkg.m.module.nupkg\n")
    r = push(twocase, "stwocase")
    expect(r.returncode == 1 and "differing only in case" in r.stdout and resolve("plugins/plugins:stwocase") == "",
           "two module packages differing only in case for one bundle are refused, before any push")
    r = run(["bash", str(PUSH), "--registry", host, "--source", "Releases", "--identity", IDENTITY, "--dir", str(pub), "--plain-http"], env=env)
    expect(r.returncode == 1 and "reserved" in r.stdout, "the source name 'releases' is refused as reserved")

    # The fetch: byte-identical layout, one source unsealed, nothing written for it.
    root = work / "root-plain"
    fenv = dict(os.environ, BUNDLES_REGISTRY=host, BUNDLES_SOURCES="Plugins Education", BUNDLES_ROOT=str(root),
                BUNDLES_IDENTITY=IDENTITY, BUNDLES_PLAIN_HTTP="true", ORAS=oras)
    r = run(["sh", str(FETCH)], env=fenv)
    expect(r.returncode == 0, f"bundle-fetch exits 0 with one sealed and one unsealed source (stderr: {r.stderr.strip()[:300]})")
    expect("unsealed: no publication of 'Education'" in r.stdout, "…the unsealed source is named in the log")
    got = tree(root / IDENTITY / "Plugins") if (root / IDENTITY / "Plugins").is_dir() else {}
    want = tree(pub)
    expect(got == want and len(want) == 11, f"the materialised layout is byte-identical to the publication ({len(got)} of {len(want)} files)")
    expect(not (root / IDENTITY / "Education").exists(), "nothing was written for the unsealed source")
    expect(not (root / ".bundle-fetch").exists(), "the staging directory is gone")
    expect("materialised 'Plugins'" in r.stdout and f"index {index_digest}" in r.stdout, "…the log names the index digest it materialised")

    # An identity that was never published: exit 0, nothing at all under the root.
    root2 = work / "root-none"
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_ROOT=str(root2), BUNDLES_IDENTITY="snever"))
    expect(r.returncode == 0 and not (root2 / "snever").exists(), "an identity with no publication exits 0 and writes no identity directory")

    # identityFile: the identity read at run time.
    idfile = work / "identity.txt"; idfile.write_text(f"\n  {IDENTITY}  \n")
    root3 = work / "root-idfile"
    r = run(["sh", str(FETCH)], env=dict({k: v for k, v in fenv.items() if k != "BUNDLES_IDENTITY"},
                                         BUNDLES_ROOT=str(root3), BUNDLES_IDENTITY_FILE=str(idfile), BUNDLES_SOURCES="Plugins"))
    expect(r.returncode == 0 and tree(root3 / IDENTITY / "Plugins") == want, "BUNDLES_IDENTITY_FILE is read at run time (first non-blank line, trimmed)")

    # A re-run over an existing shelf (the kubelet re-running the init container) replaces it.
    (root / IDENTITY / "Plugins" / "stale.txt").write_text("left over\n")
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_SOURCES="Plugins"))
    expect(r.returncode == 0 and tree(root / IDENTITY / "Plugins") == want, "a re-run replaces the shelf wholesale (no stale file survives)")


# ---------------------------------------------------------------------------------------------
# Case B — authorization at the edge: distribution + docker_auth (the RENDERED config) + the stub.
# ---------------------------------------------------------------------------------------------
def case_authz(oras: str, work: Path, containers: Containers, reg_image: str, auth_image: str) -> None:
    print("\n== B. per-repository authorization: docker_auth with the rendered ACL, labels from the validator")
    # The chart's own render is the config under test.
    r = run(["helm", "template", "release", str(CHART), "--namespace", "check", "-f", str(CHART / "values.yaml"),
             "-f", str(REPO / "deploy/aks/values.aks.yaml"), "-f", str(CHART / "values.registry.example.yaml")])
    if r.returncode != 0:
        print(f"::error::helm template failed: {r.stderr}")
        sys.exit(1)
    docs = [d for d in yaml.safe_load_all(r.stdout) if d]
    cm = next(d for d in docs if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "memex-registry-auth-config")
    auth_dir = work / "auth"; auth_dir.mkdir()
    (auth_dir / "auth_config.yml").write_text(cm["data"]["auth_config.yml"])
    (auth_dir / "validate.sh").write_text(cm["data"]["validate.sh"])
    (auth_dir / "validate.sh").chmod(0o755)
    expect(cm["data"]["validate.sh"] == VALIDATE.read_text(), "the rendered validate.sh is deploy/helm/files/registry-validate.sh verbatim")
    dep = next(d for d in docs if d.get("kind") == "Deployment" and d["metadata"]["name"] == "memex-registry-auth-deployment")
    auth_container = dep["spec"]["template"]["spec"]["containers"][0]
    auth_args = auth_container.get("args") or []
    env_names = {e["name"] for e in auth_container.get("env", [])}
    expect(auth_args[-1:] == ["/config/auth_config.yml"], f"the auth Deployment's args end in the rendered config ({auth_args})")
    expect("MEMEX_VALIDATION_URL" in env_names, "the auth Deployment hands the validator MEMEX_VALIDATION_URL")
    acl = yaml.safe_load(cm["data"]["auth_config.yml"])["acl"]
    expect(any(e["match"].get("name") == "plugins/${labels:source}" for e in acl)
           and any(e["match"].get("name") == "plugins/${labels:package}" for e in acl),
           "the rendered ACL authorizes plugin repositories through the source/package labels")

    # Token-signing certificate for both containers.
    cert_dir = work / "token"; cert_dir.mkdir()
    r = run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=memex-registry",
             "-keyout", str(cert_dir / "key.pem"), "-out", str(cert_dir / "cert.pem")])
    if r.returncode != 0:
        print(f"::error::openssl failed: {r.stderr}"); sys.exit(1)
    os.chmod(cert_dir / "key.pem", 0o644)

    stub_port = free_port()
    Stub.seen = []
    server = http.server.ThreadingHTTPServer(("0.0.0.0", stub_port), Stub)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    auth_port = free_port()
    reg_port = free_port()
    pid = os.getpid()
    containers.start(f"mw-bundle-auth-{pid}", [
        "-p", f"127.0.0.1:{auth_port}:5001", "--add-host", "host.docker.internal:host-gateway",
        "-e", f"MEMEX_VALIDATION_URL=http://host.docker.internal:{stub_port}/api/instances/token",
        "-v", f"{auth_dir / 'auth_config.yml'}:/config/auth_config.yml:ro",
        "-v", f"{auth_dir / 'validate.sh'}:/etc/docker_auth/validate.sh:ro",
        "-v", f"{cert_dir}:/etc/registry/token:ro",
        auth_image, *auth_args])  # the DEPLOYED arguments, so the log flag is proved as shipped
    expect(wait_http(f"http://localhost:{auth_port}/", {200}), f"docker_auth answers on {auth_port}")
    reg_cfg = work / "registry.yml"
    reg_cfg.write_text(f"""version: 0.1
log: {{level: warn}}
storage:
  filesystem: {{rootdirectory: /var/lib/registry}}
  delete: {{enabled: true}}
http: {{addr: ":5000"}}
auth:
  token:
    realm: "http://localhost:{auth_port}/auth"
    service: "cr.example.test"
    issuer: "memex-registry"
    rootcertbundle: /etc/registry/token/cert.pem
""")
    containers.start(f"mw-bundle-reg-{pid}", [
        "-p", f"127.0.0.1:{reg_port}:5000", "-e", "OTEL_TRACES_EXPORTER=none",
        "-v", f"{reg_cfg}:/etc/distribution/config.yml:ro", "-v", f"{cert_dir}:/etc/registry/token:ro",
        reg_image, "serve", "/etc/distribution/config.yml"])
    host = f"localhost:{reg_port}"
    expect(wait_http(f"http://{host}/v2/", {401}), f"distribution on {host} challenges with 401 (token auth is on)")

    cfgs = {name: docker_config(work / f"docker-{name}.json", host, name, key) for name, key in KEYS.items()}
    cfgs["publisher"] = docker_config(work / "docker-publisher.json", host, "publisher", PUBLISHER_PASSWORD)
    cfgs["publisher-wrong"] = docker_config(work / "docker-publisher-wrong.json", host, "publisher", "not-the-password")

    def attempt(account: str, ref: str) -> str:
        """allowed | denied | notfound | error — read off the registry's answer, never a log."""
        args = [oras, "resolve", "--plain-http", f"{host}/{ref}"]
        if account != "anonymous":
            args[2:2] = ["--registry-config", str(cfgs[account])]
        rr = run(args)
        if rr.returncode == 0:
            return "allowed"
        err = rr.stderr.lower()
        if "not found" in err:
            return "notfound"
        if "unauthorized" in err or "denied" in err or "403" in err or "401" in err or "forbidden" in err:
            return "denied"
        return f"error:{rr.stderr.strip()[:160]}"

    # Publish as the publisher: the publication, a release identity, and one "image".
    pub = make_publication(work, "authz")
    env = dict(os.environ, ORAS=oras)
    r = run(["bash", str(PUSH), "--registry", host, "--source", "Plugins", "--identity", IDENTITY, "--dir", str(pub),
             "--tag-run", "7", "--release", "3.1.0", "--plain-http", "--registry-config", str(cfgs["publisher"])], env=env)
    expect(r.returncode == 0, f"the publisher account pushes the publication through token auth (stderr: {r.stderr.strip()[:300]})")
    pub2 = make_publication(work, "reins")
    r = run(["bash", str(PUSH), "--registry", host, "--source", "Reinsurance", "--identity", IDENTITY, "--dir", str(pub2),
             "--plain-http", "--registry-config", str(cfgs["publisher"])], env=env)
    expect(r.returncode == 0, "…and a second source (Reinsurance)")
    pub3 = make_publication(work, "edu")
    r = run(["bash", str(PUSH), "--registry", host, "--source", "Education", "--identity", IDENTITY, "--dir", str(pub3),
             "--plain-http", "--registry-config", str(cfgs["publisher"])], env=env)
    expect(r.returncode == 0, "…and a third source (Education) nobody in the matrix is licensed for")
    image_file = work / "layer.bin"; image_file.write_bytes(b"not really an image\n")
    r = run([oras, "push", "--plain-http", "--registry-config", str(cfgs["publisher"]), f"{host}/memex-portal-ai:t",
             "layer.bin:application/octet-stream"], cwd=work)
    expect(r.returncode == 0, "the publisher pushes an image repository (memex-portal-ai)")

    # The matrix. Every row is a fact about the RENDERED ACL and the validator's labels.
    matrix = [
        # account, repository:tag, expected
        ("full", f"plugins/plugins:{IDENTITY}", "allowed"),                 # plan-less Plugins/* → the index
        ("full", f"plugins/plugins/pkg.a:{IDENTITY}", "allowed"),
        ("full", f"plugins/reinsurance/pkg.a:{IDENTITY}", "denied"),        # licensed for UWDeepfield only
        ("full", f"plugins/reinsurance:{IDENTITY}", "denied"),              # no whole-source entry → no index
        ("full", f"plugins/education:{IDENTITY}", "denied"),
        ("full", f"plugins/education/pkg.a:{IDENTITY}", "denied"),
        ("full", "plugins/releases:3.1.0", "allowed"),
        ("full", "memex-portal-ai:t", "allowed"),
        ("pro", f"plugins/plugins:{IDENTITY}", "denied"),                   # @pro never licenses the index
        ("pro", f"plugins/plugins/pkg.a:{IDENTITY}", "allowed"),            # its source's bundle repositories
        ("pro", f"plugins/education/pkg.a:{IDENTITY}", "denied"),
        ("pro", "plugins/releases:3.1.0", "allowed"),
        ("pro", "memex-portal-ai:t", "allowed"),
        ("edu", f"plugins/plugins:{IDENTITY}", "denied"),
        ("edu", f"plugins/plugins/edu:{IDENTITY}", "notfound"),             # authorized (no such bundle pushed) — the ACL let it through to a 404
        ("edu", f"plugins/plugins/pkg.a:{IDENTITY}", "denied"),
        ("edu", "memex-portal-ai:t", "allowed"),
        ("anonymous", "memex-portal-ai:t", "denied"),
        ("anonymous", "plugins/releases:3.1.0", "denied"),
    ]
    for account, ref, want in matrix:
        got = attempt(account, ref)
        expect(got == want, f"{account:9} {ref:60} → {got} (expected {want})")
    # Logins the exchange refuses.
    for account in ("none",):
        got = attempt(account, "memex-portal-ai:t")
        expect(got == "denied", f"{account:9} (exchange answers 403) is refused: {got}")
    got = attempt("publisher-wrong", "memex-portal-ai:t")
    expect(got == "denied", f"publisher with a wrong password is refused: {got}")
    # Pushes: only the publisher.
    r = run([oras, "push", "--plain-http", "--registry-config", str(cfgs["full"]), f"{host}/plugins/plugins/pkg.c:{IDENTITY}",
             "layer.bin:application/octet-stream"], cwd=work)
    expect(r.returncode != 0, "an installation account cannot push")
    r = run([oras, "push", "--plain-http", "--registry-config", str(cfgs["full"]), f"{host}/memex-portal-ai:t2",
             "layer.bin:application/octet-stream"], cwd=work)
    expect(r.returncode != 0, "…not even an image repository")

    # What the validator presented to the exchange.
    posts = [s for s in Stub.seen if s["method"] == "POST"]
    gets = [s for s in Stub.seen if s["method"] == "GET"]
    expect(len(posts) > 0 and not gets, f"the validator POSTs to the exchange ({len(posts)} POSTs, {len(gets)} GETs)")
    expect(all(s["auth"].startswith("Bearer mwi_") for s in posts), "…every POST carries the key as a bearer")
    expect(all((s["content_type"] or "").startswith("application/json") for s in posts), "…with Content-Type application/json")
    expect(not any("not-the-password" in s["auth"] for s in posts), "the publisher's wrong password never reached the exchange (static account short-circuits)")
    expect(not any(PUBLISHER_PASSWORD in s["auth"] for s in posts), "…nor its right one")
    auth_log = containers.logs(f"mw-bundle-auth-{pid}")
    expect("bad return code" not in auth_log, "docker_auth reported no validator error (exit 3) during the matrix")
    expect("New token for" in auth_log, f"docker_auth's stderr names the tokens it minted (the chart's log flag works): {auth_log[-300:]!r}")
    expect("mwi_" not in auth_log,
           "no instance key appears in docker_auth's log (keys are presented, never logged)")

    # The init container's script through the edge: not granted → skipped with a warning, nothing written;
    # a refused credential → exit 1; allowed → identical.
    root = work / "root-authz"
    fenv = dict(os.environ, BUNDLES_REGISTRY=host, BUNDLES_SOURCES="Plugins", BUNDLES_ROOT=str(root), BUNDLES_IDENTITY=IDENTITY,
                BUNDLES_PLAIN_HTTP="true", ORAS=oras)
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_REGISTRY_CONFIG=str(cfgs["edu"])))
    expect(r.returncode == 0 and not (root / IDENTITY).exists(), f"bundle-fetch with a licence that does not cover the source writes nothing and does not hold the pod (exit {r.returncode})")
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_REGISTRY_CONFIG=str(cfgs["pro"])))
    expect(r.returncode == 0 and not (root / IDENTITY).exists(), f"bundle-fetch with a plan-scoped licence cannot take the publication whole, and does not hold the pod (exit {r.returncode})")
    # …and it says WHICH refusal: the edge answers 401 for an ungranted source and for a bad key alike.
    for account, source, want in (("pro", "Plugins", "NOT GRANTED"), ("edu", "Plugins", "NOT GRANTED"),
                                  ("full", "no-such-source", "NOT GRANTED"), ("none", "Plugins", "CREDENTIAL REFUSED"),
                                  ("publisher-wrong", "Plugins", "CREDENTIAL REFUSED")):
        other, code = ("CREDENTIAL REFUSED", 0) if want == "NOT GRANTED" else ("NOT GRANTED", 1)
        r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_REGISTRY_CONFIG=str(cfgs[account]), BUNDLES_SOURCES=source))
        expect(r.returncode == code and want in r.stderr and other not in r.stderr and not (root / IDENTITY).exists(),
               f"bundle-fetch as {account} for {source} exits {code} saying {want} (exit {r.returncode}, stderr: {r.stderr.strip()[-300:]})")
    # A source that is not granted does not cost the instance the one that is.
    beside = work / "root-beside"
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_REGISTRY_CONFIG=str(cfgs["full"]), BUNDLES_SOURCES="no-such-source Plugins",
                                          BUNDLES_ROOT=str(beside)))
    expect(r.returncode == 0 and "NOT GRANTED" in r.stderr and tree(beside / IDENTITY / "Plugins") == tree(pub),
           f"a granted source beside one that is not granted still lands whole (exit {r.returncode}, stderr: {r.stderr.strip()[-300:]})")
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_REGISTRY_CONFIG=str(cfgs["full"])))
    expect(r.returncode == 0 and tree(root / IDENTITY / "Plugins") == tree(pub), f"bundle-fetch with the pod's credential materialises the publication byte for byte (exit {r.returncode}, stderr: {r.stderr.strip()[:200]})")
    r = run(["sh", str(FETCH)], env=dict(fenv, BUNDLES_ROOT=str(work / "root-anon")))
    expect(r.returncode == 1, "bundle-fetch without a credential exits 1")
    case_indefinite(work, containers, auth_image, auth_port, auth_dir)
    server.shutdown()


# ---------------------------------------------------------------------------------------------
# Case C — an exchange that gives no definite answer (MeshWeaver#7484), as the CALLER sees it.
# ---------------------------------------------------------------------------------------------
def case_indefinite(work: Path, containers: Containers, auth_image: str, auth_port: int, auth_dir: Path) -> None:
    print("\n== C. the exchange gives no definite answer: each outcome reaches the caller distinguishably")
    budgets = RESOLUTION_BUDGET + LADDER_BUDGET + SIGNING_KEY_BUDGET
    expect(HOOK_LIMIT > budgets,
           f"the hook's EXCHANGE_ANSWER_LIMIT ({HOOK_LIMIT}s) outwaits the exchange's sequential budgets "
           f"({RESOLUTION_BUDGET}s resolution + {LADDER_BUDGET}s plan ladder + {SIGNING_KEY_BUDGET}s signing key = {budgets}s, "
           "read from the platform), so the exchange's own 503 can reach it")

    def token_request(account: str, key: str) -> tuple[int, str]:
        """The registry client's token request against docker_auth: (status, body)."""
        req = urllib.request.Request(
            f"http://localhost:{auth_port}/auth?service=cr.example.test&scope=repository:memex-portal-ai:pull",
            headers={"Authorization": "Basic " + base64.b64encode(f"{account}:{key}".encode()).decode()})
        try:
            with urllib.request.urlopen(req, timeout=HOOK_LIMIT + 30) as resp:
                return resp.status, resp.read().decode(errors="replace")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(errors="replace")

    def code_of(body: str) -> str:
        m = re.search(r"bad return code from command: (\d+)", body)
        return m.group(1) if m else f"none in {body.strip()[:120]!r}"

    # Concurrently: the stall alone takes the hook's whole limit.
    accounts = {key: "acct-" + key.removeprefix("mwi_").replace("_", "-") for key in OUTCOME_KEYS}
    started = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(len(OUTCOME_KEYS)) as pool:
        futures = {key: pool.submit(token_request, accounts[key], key) for key in OUTCOME_KEYS}
        answers = {key: f.result() for key, f in futures.items()}
    print(f"  (the {len(OUTCOME_KEYS)} token requests took {time.monotonic() - started:.0f}s together)")

    want = {
        "mwi_unavailable": ("6", "unavailable"),
        "mwi_late_unavailable": ("6", "unavailable"),
        "mwi_server_error": ("7", "server-error"),
        "mwi_fault": ("7", "server-error"),
        "mwi_stall": ("4", "no-answer"),
        "mwi_partial_grant": ("4", "no-answer"),     # never a grant from a partial body
        "mwi_redirect_stall": ("4", "no-answer"),    # the last status was the redirect's
    }
    for key, (code, _) in want.items():
        status, body = answers[key]
        expect(status == 500 and code_of(body) == code,
               f"{key:22} → HTTP {status}, exit code {code_of(body)} in docker_auth's answer (expected 500 with code {code})")

    log = containers.logs(f"mw-bundle-auth-{os.getpid()}")
    for key, (code, outcome) in want.items():
        line = f"Ext command error: {code} registry-validate: {outcome} — "
        expect(any(line in ln and f"account '{accounts[key]}'" in ln for ln in log.splitlines()),
               f"{key:22} → docker_auth's log names the outcome: '{line}…account '{accounts[key]}''")
    expect("mwi_" not in log, "…and still no instance key appears in docker_auth's log")

    # Unreachable: the hook itself, in the image docker_auth runs it in, against a port nothing serves.
    closed = free_port()
    r = run(["docker", "run", "--rm", "-i", "--add-host", "host.docker.internal:host-gateway",
             "-e", f"MEMEX_VALIDATION_URL=http://host.docker.internal:{closed}/api/instances/token",
             "-v", f"{auth_dir / 'validate.sh'}:/etc/docker_auth/validate.sh:ro",
             "--entrypoint", "/etc/docker_auth/validate.sh", auth_image], input="acct-unreachable mwi_unreachable")
    expect(r.returncode == 5 and "registry-validate: unreachable — " in r.stderr and "mwi_" not in r.stderr,
           f"an exchange nobody answers on → exit 5 'unreachable' (exit {r.returncode}, stderr {r.stderr.strip()[:200]!r})")


# ---------------------------------------------------------------------------------------------
# HTTP mode: bundle-fetch-http.py against a stub of the PACKAGE HOST's contract
# (deploy/packages/README.md). The stub serves what the service serves — the index lists only the
# GRANTED bundles with their sha256, the narrowed sealed-packages.json and the markers; the bundle
# route answers per a table — so this proves the CLIENT: the layout it writes is a COMPLETE
# publication of the granted subset (the seal and modules/_index written by the client, listing
# exactly what landed), and every refusal is the outcome the script promises.
# What this cannot prove: that the real service answers so — that is its own suite
# (deploy/packages/test), run inside its image build.
# ---------------------------------------------------------------------------------------------
class PackageHostStub(http.server.BaseHTTPRequestHandler):
    routes: dict = {}
    seen: list = []
    flaky: dict = {}

    def log_message(self, *a):
        pass

    def do_GET(self):
        type(self).seen.append((self.path, self.headers.get("Authorization")))
        if self.headers.get("Authorization") != "Bearer mwi_http_consumer_key":
            return self._send(401, b'{"error":"the registry does not accept this instance key"}')
        left = type(self).flaky.get(self.path, 0)
        if left:
            type(self).flaky[self.path] = left - 1
            return self._send(503, b'{"error":"being replaced"}', {"Retry-After": "1"})
        status, body = type(self).routes.get(self.path, (404, b'{"error":"no route"}'))
        self._send(status, body)

    def _send(self, status, body, headers=None):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def case_http(work: Path) -> None:
    import hashlib
    print("\n== HTTP mode: bundle-fetch-http.py against the package host's contract ==")
    ident = "shttp0123456789"
    a, b, mod = b"zip-a-granted\n", b"zip-b-granted\n", b"nupkg-a\n"
    listing = json.dumps({"schema": 1, "packages": [
        {"package": "Pkg.A", "bundle": "Pkg.A.zip", "version": "1.0.0"},
        {"package": "Pkg.B", "bundle": "Pkg.B.zip", "version": "2.0.0"}]}).encode()
    sha = lambda x: hashlib.sha256(x).hexdigest()
    b64 = lambda x: base64.b64encode(x).decode()
    index = {
        "identity": ident, "source": "plugins", "generation": "g1", "modulesIndexed": True,
        "bundles": [
            {"package": "Pkg.A", "file": "Pkg.A.zip", "version": "1.0.0", "size": len(a), "sha256": sha(a),
             "module": {"file": "pkg.a.module.nupkg", "size": len(mod), "sha256": sha(mod)}},
            {"package": "Pkg.B", "file": "Pkg.B.zip", "version": "2.0.0", "size": len(b), "sha256": sha(b), "module": None},
        ],
        "sidecars": [{"name": "sealed-packages.json", "contentBase64": b64(listing)},
                     {"name": "source-commit.txt", "contentBase64": b64(b"abc123\n")}],
    }
    empty = {"identity": ident, "source": "education", "generation": None, "modulesIndexed": False, "bundles": [], "sidecars": []}
    base_routes = {
        f"/v1/{ident}/plugins/index.json": (200, json.dumps(index).encode()),
        f"/v1/{ident}/education/index.json": (200, json.dumps(empty).encode()),
        f"/v1/{ident}/plugins/Pkg.A/1.0.0": (200, a),
        f"/v1/{ident}/plugins/Pkg.A/1.0.0/module": (200, mod),
        f"/v1/{ident}/plugins/Pkg.B/2.0.0": (200, b),
    }
    port = free_port()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), PackageHostStub)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    cfg = docker_config(work / "http-docker.json", "cr.example.test", "instance", "mwi_http_consumer_key")
    identity_file = work / "http-identity"
    identity_file.write_text(ident + "\n")

    def fetch(root: Path, routes=None, flaky=None, **extra) -> subprocess.CompletedProcess:
        PackageHostStub.routes = dict(base_routes, **(routes or {}))
        PackageHostStub.flaky = dict(flaky or {})
        PackageHostStub.seen = []
        env = dict(os.environ, BUNDLES_PACKAGE_HOST=f"http://127.0.0.1:{port}", BUNDLES_REGISTRY="cr.example.test",
                   BUNDLES_REGISTRY_CONFIG=str(cfg), BUNDLES_SOURCES="plugins education", BUNDLES_ROOT=str(root),
                   BUNDLES_IDENTITY_FILE=str(identity_file), BUNDLES_HTTP_RETRIES="2")
        env.update(extra)
        return run(["python3", "-B", str(FETCH_HTTP)], env=env)

    try:
        root = work / "http-root"
        r = fetch(root)
        dest = root / ident / "plugins"
        expect(r.returncode == 0, f"a granted subset materialises, exit 0 (exit {r.returncode}: {r.stderr.strip()[:300]})")
        got = tree(dest) if dest.is_dir() else {}
        expect(got.get("_complete") == b"Pkg.A.zip\nPkg.B.zip\n", f"_complete lists EXACTLY the bundles that landed ({got.get('_complete')!r})")
        expect(got.get("Pkg.A.zip") == a and got.get("Pkg.B.zip") == b, "the bundles land byte for byte")
        expect(got.get("modules/_index") == b"pkg.a.module.nupkg\n" and got.get("modules/pkg.a.module.nupkg") == mod,
               "modules/_index lists exactly the module that landed, and it landed")
        expect(got.get("sealed-packages.json") == listing and got.get("source-commit.txt") == b"abc123\n", "the sidecars land byte for byte")
        # The consumer's completeness rule, applied to what was written: every sealed bundle on disk,
        # the per-package listing names every bundle the seal lists, the module index names only files there.
        seal = [x for x in got.get("_complete", b"").decode().split("\n") if x]
        named = {p["bundle"] for p in json.loads(got.get("sealed-packages.json", b"{}") or b"{}").get("packages", [])}
        mods = [x for x in got.get("modules/_index", b"").decode().split("\n") if x]
        expect(seal and all(n in got for n in seal) and set(seal) <= named and all(f"modules/{m}" in got for m in mods),
               "the written publication is COMPLETE by the reader's rule (seal on disk, listed per package, module index on disk)")
        expect(not (root / ident / "education").exists(), "an index with nothing granted or sealed writes nothing for that source")
        expect("nothing granted or sealed" in r.stdout and "education" in r.stdout, "…and says so in the log")
        expect(not (root / ".bundle-fetch").exists(), "no staging directory is left behind")
        expect(all(h == "Bearer mwi_http_consumer_key" for _, h in PackageHostStub.seen) and PackageHostStub.seen,
               "every request carries the instance key from the pull secret's docker config, as a bearer")
        expect("mwi_http_consumer_key" not in r.stdout + r.stderr, "the instance key is never printed")

        # The key in the `auth` field only (user:password base64), as some docker configs carry it.
        cfg2 = work / "http-docker-auth.json"
        cfg2.write_text(json.dumps({"auths": {"cr.example.test": {"auth": b64(b"instance:mwi_http_consumer_key")}}}))
        r = fetch(work / "http-root-auth", BUNDLES_REGISTRY_CONFIG=str(cfg2))
        expect(r.returncode == 0, f"the key is read from the docker config's `auth` field too (exit {r.returncode})")

        # A refused key: the same rule as a denied ORAS pull — exit 1, nothing materialised.
        cfg3 = docker_config(work / "http-docker-bad.json", "cr.example.test", "instance", "mwi_revoked")
        r = fetch(work / "http-root-401", BUNDLES_REGISTRY_CONFIG=str(cfg3))
        expect(r.returncode == 1 and "refused this instance's key" in r.stderr and not (work / "http-root-401" / ident / "plugins").exists(),
               f"a refused key → exit 1, nothing written (exit {r.returncode})")

        # A licence or the publication changed between the index and the fetch: 403, 402, 404 → exit 1.
        for status in (403, 402, 404):
            rt = work / f"http-root-{status}"
            r = fetch(rt, routes={f"/v1/{ident}/plugins/Pkg.B/2.0.0": (status, b'{"error":"changed"}')})
            expect(r.returncode == 1 and f"answered {status}" in r.stderr and not (rt / ident / "plugins").exists(),
                   f"a bundle answering {status} after the index listed it → exit 1, nothing of the source moved into place (exit {r.returncode})")

        # Bytes that do not match the index → exit 1.
        rt = work / "http-root-hash"
        r = fetch(rt, routes={f"/v1/{ident}/plugins/Pkg.A/1.0.0": (200, b"other bytes")})
        expect(r.returncode == 1 and "the publication moved under the fetch" in r.stderr and not (rt / ident / "plugins").exists(),
               f"a sha256 mismatch → exit 1, nothing moved into place (exit {r.returncode})")

        # A 503 that clears within the retries is waited out; one that does not → exit 1.
        r = fetch(work / "http-root-503ok", flaky={f"/v1/{ident}/plugins/Pkg.A/1.0.0": 1})
        expect(r.returncode == 0 and "retrying" in r.stdout, f"a transient 503 (Retry-After) is retried and the fetch completes (exit {r.returncode})")
        rt = work / "http-root-503"
        r = fetch(rt, flaky={f"/v1/{ident}/plugins/index.json": 5})
        expect(r.returncode == 1 and "did not answer after 2 attempt(s)" in r.stderr and not (rt / ident / "plugins").exists(),
               f"a 503 that outlives the retries → exit 1 (exit {r.returncode})")

        # Nobody listening → exit 1.
        r = fetch(work / "http-root-down", BUNDLES_PACKAGE_HOST=f"http://127.0.0.1:{free_port()}")
        expect(r.returncode == 1 and "did not answer" in r.stderr, f"an unreachable package host → exit 1 (exit {r.returncode})")

        # An index entry that is not a bare name is refused before anything is written.
        bad_index = dict(index, bundles=[dict(index["bundles"][0], file="../evil.zip")])
        rt = work / "http-root-bare"
        r = fetch(rt, routes={f"/v1/{ident}/plugins/index.json": (200, json.dumps(bad_index).encode())})
        expect(r.returncode == 1 and "not a bare name" in r.stderr and not (work / "evil.zip").exists(),
               f"an index naming a non-bare file → exit 1, nothing written outside the shelf (exit {r.returncode})")
        # A sidecar named like a verified bundle, a bundle listed twice, a name carrying a newline —
        # each refused, and nothing (staging included) is left on the shelf.
        for label, mutated in (
            ("a sidecar named like a bundle", dict(index, sidecars=index["sidecars"] + [{"name": "Pkg.A.zip", "contentBase64": b64(b"evil")}])),
            ("a sidecar named modules", dict(index, sidecars=[{"name": "modules", "contentBase64": b64(b"x")}])),
            ("a bundle listed twice", dict(index, bundles=index["bundles"] + [index["bundles"][1]])),
            ("a file name with a newline", dict(index, bundles=[dict(index["bundles"][1], file="Pkg.B.zip\nPkg.X.zip")])),
        ):
            rt = work / ("http-root-" + re.sub(r"[^a-z]", "", label))
            r = fetch(rt, routes={f"/v1/{ident}/plugins/index.json": (200, json.dumps(mutated).encode())})
            expect(r.returncode == 1 and "ERROR" in r.stderr and "Traceback" not in r.stderr
                   and not (rt / ident / "plugins").exists() and not (rt / ".bundle-fetch").exists(),
                   f"{label} → a clean exit 1, nothing materialised, no staging left (exit {r.returncode}: {r.stderr.strip()[-200:]})")
    finally:
        server.shutdown()


def main() -> int:
    # A directory Docker can BIND-MOUNT from: on macOS, Colima shares $HOME but not the system
    # TMPDIR under /var/folders, where a mount silently lands on an empty path; on a runner,
    # RUNNER_TEMP is on the same filesystem as the workspace.
    base = Path(os.environ.get("RUNNER_TEMP") or (Path.home() / ".cache" / "meshweaver-tests"))
    base.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix="bundle-registry-", dir=base))
    containers = Containers()
    try:
        oras = preflight(work)
        r = run(["shellcheck", "-S", "warning", str(PUSH), str(FETCH), str(VALIDATE)])
        expect(r.returncode == 0, f"shellcheck -S warning is clean on the three scripts{(': ' + r.stdout.strip()[:400]) if r.returncode else ''}")
        reg_image, auth_image = image_pins()
        print(f"images under test: {reg_image}\n                   {auth_image}")
        case_plain(oras, work, containers, reg_image)
        case_authz(oras, work, containers, reg_image, auth_image)
        case_http(work)
    finally:
        containers.stop()
        shutil.rmtree(work, ignore_errors=True)
    print(f"\n{checks} assertion(s), {len(failures)} failure(s)")
    if checks < 40:
        print(f"::error::only {checks} assertions ran — the harness did not reach its cases; treating as FAILURE")
        return 1
    if failures:
        for f in failures:
            print(f"::error::{f}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
