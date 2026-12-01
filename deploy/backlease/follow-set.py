#!/usr/bin/env python3
"""
FOLLOW THE SEALED PLATFORM SET — a leased Mac's build host never falls behind what main needs.

A leased Mac attaches once (first-attach.sh). From then on THIS agent keeps its runners on the platform set the fleet's
`latest` channel runs: the set CD sealed, armed and handed over into the control instance's deployment record
(`buildHostSets.latest`), read from control as one COMPLETE set — version and the tester, portal and runner digests
(`GET /api/builds/channels/<follow>/set`, MeshWeaver.Plugins). When the release runs a different set, it re-applies the
SAME chart through the same `helm upgrade` first-attach uses, changing only the four set values (`--reuse-values`).

Why the Mac pulls, and why from `latest` (MeshWeaver.Plugins Hosting/StandingBuildHosts, "A leased host follows the set"):
  • control cannot reach a leased Mac (behind its owner's NAT) — the host must pull, whatever decides;
  • `latest`'s handed-over set is exactly what main is built and tested against (a sealed set no main merge outruns for
    long), and the set a Mac must present to SERVE `latest`'s runs at all (ServesTheSet) — so following it is following
    what main needs, with nothing pinned anywhere;
  • the digests come from the authority: the Mac needs no registry read and no cloud CLI to know what to run.

Draining: nothing here waits or kills. The runners stop claiming on SIGTERM and finish the run in hand
(build-run.py `stop`; terminationGracePeriodSeconds = the run deadline), so the chart's own rollout IS the drain.

THE CHART AND THE MAC'S VALUES FOLLOW TOO (MeshWeaver.Plugins Hosting/OneBuildTree §7, "the follower re-applies only the
set"). Before, a chart or values change reached a Mac only on a re-attach. Now each pass also reads this repository's
`main` (public; `--source-repo`/`--source-ref`). When its newest commit is GREEN (the chart gate's REQUIRED_CHECKS succeeded; a red check OUTSIDE the gate is named, never a hold — 2026-11-11: an unrelated publish job red for hours held both Macs off the chart that fixed their readiness) and
changed `deploy/helm` or `deploy/backlease` (their git tree ids), the pass stages that commit's chart, `build-host-mac.values.yaml`
and this script beside the agent (the next pass runs the new script), then applies them: a FULL `helm upgrade` — the
chart's defaults, the Mac values, the estate values first-attach set (ESTATE_KEYS, read back from the release) and the set —
never `--reuse-values`, which keeps the old values and ignores a new chart's defaults. A red or pending commit, or one
GitHub cannot answer, changes nothing, said on every pass while it lasts. GitHub is asked ONE question per pass while
main's head stays the same commit (the trees and the verdict are kept in `head.json`), so two Macs behind one address stay
far under the unauthenticated limit (60 an hour).

A MOVED CONTROL INSTANCE (`memex-local fleet set-control`). The agent's own `--api` is the authority for where the runners
claim: `--set-control <origin>` re-points the installed agent (its plist's `--api`, path kept) and reloads it, and a pass
that finds the release's `buildHosts.apiUrl` naming another URL than `--api` moves it there (the set otherwise unchanged).
A release carrying no apiUrl is left alone.

Fails CLOSED — nothing is changed when control cannot be read, answers a set that is not complete or not well-formed,
the release cannot be read, or a helm operation on it is still pending. Every pass prints ONE line saying what it did.

Usage:
  follow-set.py --once   [--profile build] [--follow latest] [--chart DIR] [--dry-run]   one pass (launchd runs this)
  follow-set.py --install [--profile build] [--follow latest] [--interval 300]            copy chart + script to
                 ~/.memex-local/buildhost-follow/<profile>/ and load the launchd agent com.memex.local.buildhost-follow
  follow-set.py --uninstall [--profile build]
  follow-set.py --set-control https://<control host> [--profile build]   re-point the installed agent at a moved control
                 instance (its --api path kept; the next pass moves the release's buildHosts.apiUrl to it)
  follow-set.py --self-test
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from typing import Callable, Optional
from xml.sax.saxutils import escape as xml_escape

LABEL = "com.memex.local.buildhost-follow"
VERSION = re.compile(r"^\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?$")
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
FIELDS = ("platformVersion", "testerDigest", "portalDigest", "runnerDigest")
# The estate values first-attach.sh sets with --set-string beside the values files (the self-test reads them out of the
# script, so a new one there cannot be forgotten here): kept from the release on a full upgrade.
ESTATE_KEYS = ("apiUrl", "testerRepository", "portalRepository", "runnerRepository", "pluginsRegistry", "registry")
SOURCE_REPO = "Systemorph/MeshWeaver.Deploy"
SOURCE_REF = "main"
# The checks that GATE the chart and this follower: chart-gate renders the Mac values and runs this self-test, the
# chart guards check the chart against the platform. A commit is followed only when BOTH ran and succeeded and no check on
# it failed; a check still running elsewhere (the macOS installer, the runner image) does not hold it.
REQUIRED_CHECKS = ("Chart invariants", "Chart guards (vs platform)")
RED = ("failure", "timed_out", "startup_failure", "action_required", "cancelled")
VALUES_FILE = "build-host-mac.values.yaml"
SHA = re.compile(r"^[0-9a-f]{40}$")
HOME = os.environ.get("MEMEX_LOCAL_HOME") or os.path.join(os.path.expanduser("~"), ".memex-local")

Runner = Callable[[list], "tuple[int, str]"]


# ─── the launchd domain (the same rule as memex-local's share/launchd-agent.sh) ─────────────────────────────────
# A LaunchAgent in gui/<uid> exists only while the person is logged in at the CONSOLE. On an SSH-only fleet Mac
# `launchctl bootstrap gui/<uid>` answers "125: Domain does not support specified action" (control triage 2026-11-29),
# and the SAME plist in user/<uid> is refused ("5: Input/output error": a LaunchAgent defaults to the Aqua session).
# So without a console session the agent is loaded as a COPY with LimitLoadToSessionType=Background into user/<uid>,
# kept in <memex-local home>/launchd-bg — where the fleet bootstrap (root, hourly) also finds it after a reboot.
def bg_copy(dst: str) -> str:
    d = os.environ.get("MEMEX_LAUNCHD_BG_DIR") or os.path.join(HOME, "launchd-bg")
    return os.path.join(d, os.path.basename(dst))


def agent_unload(dst: str, sh: Runner) -> None:
    label = os.path.basename(dst)[: -len(".plist")] if dst.endswith(".plist") else os.path.basename(dst)
    uid = os.getuid()
    sh(["launchctl", "bootout", f"gui/{uid}/{label}"])
    sh(["launchctl", "bootout", f"user/{uid}/{label}"])
    try:
        os.remove(bg_copy(dst))
    except OSError:
        pass


def agent_load(dst: str, sh: Runner) -> "tuple[int, str, str]":
    """(rc, launchctl output, domain). Idempotent: the job leaves both domains first."""
    uid = os.getuid()
    agent_unload(dst, sh)
    if sh(["launchctl", "print", f"gui/{uid}"])[0] == 0:
        rc, out = sh(["launchctl", "bootstrap", f"gui/{uid}", dst])
        return rc, out, f"gui/{uid}"
    copy = bg_copy(dst)
    os.makedirs(os.path.dirname(copy), exist_ok=True)
    with open(dst, "rb") as fh:
        doc = plistlib.load(fh)
    doc["LimitLoadToSessionType"] = "Background"
    with open(copy + ".tmp", "wb") as fh:
        plistlib.dump(doc, fh)
    os.replace(copy + ".tmp", copy)
    rc, out = sh(["launchctl", "bootstrap", f"user/{uid}", copy])
    if rc != 0 and uid != 0 and sh(["sudo", "-n", "true"])[0] == 0:
        rc, out = sh(["sudo", "-n", "launchctl", "bootstrap", f"user/{uid}", copy])
    if rc != 0:
        out = (f"{out.strip()[:200]} — no console session; the Background copy {copy} stays written and the fleet bootstrap "
               f"(root, hourly) loads it, or by hand: sudo launchctl bootstrap user/{uid} {copy}")
    return rc, out, f"user/{uid}"
Fetcher = Callable[[str], "tuple[int, str]"]


def run(cmd: list) -> "tuple[int, str]":
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except (OSError, subprocess.SubprocessError) as e:
        return 127, str(e)


def fetch(url: str) -> "tuple[int, str]":
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"Accept": "application/json"}), timeout=60) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except (OSError, ValueError) as e:
        return 0, str(e)


def download_to(url: str, dest: str) -> int:
    try:
        with urllib.request.urlopen(url, timeout=120) as r, open(dest, "wb") as fh:
            shutil.copyfileobj(r, fh)
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except (OSError, ValueError):
        return 0


def desired_set(api: str, follow: str, get: Fetcher) -> "tuple[Optional[dict], str]":
    """The complete set `follow` runs, as control's record hands it over; (None, why) for anything else."""
    status, body = get(f"{api.rstrip('/')}/channels/{follow}/set")
    if status != 200:
        return None, f"control answered {status or 'nothing'} for channel {follow}'s set"
    try:
        doc = json.loads(body)
    except ValueError:
        return None, "control's answer is not JSON"
    if not isinstance(doc, dict) or doc.get("complete") is not True:
        return None, f"channel {follow} names no COMPLETE set"
    if doc.get("channel") != follow:
        return None, f"control answered channel {doc.get('channel')!r}'s set, not {follow!r}'s"
    s = {k: doc.get(k) for k in FIELDS}
    if not (isinstance(s["platformVersion"], str) and VERSION.match(s["platformVersion"])):
        return None, f"channel {follow}'s version {s['platformVersion']!r} is not a platform version"
    for k in FIELDS[1:]:
        if not (isinstance(s[k], str) and DIGEST.match(s[k])):
            return None, f"channel {follow}'s {k} {s[k]!r} is not sha256:<64 hex>"
    return s, "ok"


def deployed_set(release: str, ns: str, ctx: str, channel: str, sh: Runner, values_out: Optional[dict] = None
                 ) -> "tuple[Optional[dict], str]":
    """The set the release runs now ({} when it names none); None when the release cannot be read or is mid-operation.
    `values_out` receives the release's user-supplied values (for the estate keys of a full upgrade)."""
    rc, out = sh(["helm", "status", release, "-n", ns, "--kube-context", ctx, "-o", "json"])
    if rc != 0:
        return None, f"release {release} cannot be read (helm status exit {rc})"
    try:
        state = (json.loads(out).get("info") or {}).get("status")
    except ValueError:
        return None, "helm status is not JSON"
    if state != "deployed":
        return None, f"release {release} is {state!r}, not deployed — a pending operation is never overlapped"
    rc, out = sh(["helm", "get", "values", release, "-n", ns, "--kube-context", ctx, "-o", "json"])
    if rc != 0:
        return None, f"release {release}'s values cannot be read (exit {rc})"
    try:
        values = json.loads(out) or {}
    except ValueError:
        return None, "helm values are not JSON"
    if values_out is not None:
        values_out.update(values)
    ch = ((values.get("buildHosts") or {}).get(channel) or {})
    return {k: ch.get(k) for k in FIELDS}, "ok"


def source_head(get: Fetcher, repo: str = SOURCE_REPO, ref: str = SOURCE_REF, cache: Optional[str] = None
                ) -> "tuple[Optional[dict], str]":
    """The newest commit of `ref` with the git tree ids of `deploy/helm` and `deploy/backlease`, when it is GREEN; (None,
    why) otherwise. Read from GitHub's public API, unauthenticated. `cache` (a JSON file) keeps the head's trees and its
    green verdict, so an unchanged head costs ONE call per pass."""
    api = f"https://api.github.com/repos/{repo}"
    status, body = get(f"{api}/commits/{ref}")
    try:
        doc = json.loads(body) if status == 200 else None
        sha, tree = doc["sha"], doc["commit"]["tree"]["sha"]
    except (ValueError, TypeError, KeyError):
        return None, f"GitHub answered {status or 'nothing'} for {repo}@{ref}"
    if not (SHA.match(sha) and SHA.match(tree)):
        return None, f"{repo}@{ref} names no commit"
    seen = read_json(cache) if cache else {}
    if seen.get("sha") == sha and seen.get("green") is True and seen.get("helm") and seen.get("backlease"):
        return {"sha": sha, "helm": seen["helm"], "backlease": seen["backlease"]}, "ok"
    ids: dict = {}
    if seen.get("sha") == sha and seen.get("helm") and seen.get("backlease"):
        ids = {"helm": seen["helm"], "backlease": seen["backlease"]}
    else:
        for path, want in (("", ("deploy",)), ("deploy", ("helm", "backlease"))):
            status, body = get(f"{api}/git/trees/{tree if not path else ids['deploy']}")
            try:
                entries = {e["path"]: e["sha"] for e in json.loads(body)["tree"] if e.get("type") == "tree"} if status == 200 else {}
            except (ValueError, TypeError, KeyError):
                entries = {}
            for w in want:
                if w not in entries:
                    return None, f"{repo}@{sha[:12]} has no {('deploy/' if path else '') + w}"
                ids[w] = entries[w]
    status, body = get(f"{api}/commits/{sha}/check-runs?per_page=100")
    try:
        runs = json.loads(body)["check_runs"] if status == 200 else None
    except (ValueError, TypeError, KeyError):
        runs = None
    if runs is None:
        return None, f"the checks of {repo}@{sha[:12]} cannot be read ({status})"
    red = [r.get("name") for r in runs if r.get("status") == "completed" and r.get("conclusion") in RED]
    by_name: dict = {}
    for r in runs:
        by_name.setdefault(r.get("name"), []).append(r)
    missing = [n for n in REQUIRED_CHECKS
               if not any(r.get("status") == "completed" and r.get("conclusion") == "success" for r in by_name.get(n, []))]
    # Only the GATE decides: the checks that render the chart and run this follower's self-test. A red elsewhere (a
    # publish job, an image lane) says nothing about the chart and must not hold the hosts on an older one.
    gate_red = [n for n in red if n in REQUIRED_CHECKS]
    other_red = [n for n in red if n not in REQUIRED_CHECKS]
    green = not gate_red and not missing
    if cache:
        try:
            write_json(cache, {"sha": sha, "helm": ids["helm"], "backlease": ids["backlease"], "green": green})
        except OSError:
            pass
    if not green:
        return None, (f"{repo}@{sha[:12]} is not green yet — "
                      + (f"{len(gate_red)} gate check(s) red ({', '.join(map(str, gate_red[:3]))})" if gate_red else
                         f"the gate has not passed ({', '.join(missing)})"))
    src = {"sha": sha, "helm": ids["helm"], "backlease": ids["backlease"]}
    if other_red:
        src["outsideRed"] = sorted(set(map(str, other_red)))   # named on the pass line, never a hold
    return src, "ok"


def source_key(src: Optional[dict]) -> Optional[str]:
    return f"{src['helm']}/{src['backlease']}" if src else None


def read_json(path: str) -> dict:
    try:
        with open(path) as fh:
            doc = json.load(fh)
        return doc if isinstance(doc, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path: str, doc: dict) -> None:
    tmp = path + ".part"
    with open(tmp, "w") as fh:
        json.dump(doc, fh)
    os.replace(tmp, path)


def stage_source(repo: str, src: dict, agent: str, download: "Callable[[str, str], int]") -> Optional[str]:
    """Stage the chart, the Mac values and this script of commit `src['sha']` beside the agent (`<agent>/helm`,
    `<agent>/build-host-mac.values.yaml`, `<agent>/follow-set.py`), each replaced atomically; why it failed, or None.
    Only regular files under those three paths are taken from the archive, none through a link or `..`."""
    import tarfile
    work = tempfile.mkdtemp(prefix=".source-", dir=agent)
    try:
        tgz = os.path.join(work, "src.tar.gz")
        status = download(f"https://codeload.github.com/{repo}/tar.gz/{src['sha']}", tgz)
        if status != 200:
            return f"the archive of {repo}@{src['sha'][:12]} could not be downloaded ({status})"
        out = os.path.join(work, "x")
        wanted = {"helm": "deploy/helm/", "values": f"deploy/backlease/{VALUES_FILE}", "script": "deploy/backlease/follow-set.py"}
        got = set()
        with tarfile.open(tgz, "r:gz") as tar:
            for m in tar.getmembers():
                parts = m.name.split("/", 1)
                rel = parts[1] if len(parts) == 2 else ""
                if ".." in rel.split("/") or not (rel.startswith(wanted["helm"]) or rel in (wanted["values"], wanted["script"])):
                    continue
                if m.isdir():
                    continue
                if not m.isfile():
                    return f"the archive carries a non-file at {rel} — refused"
                dest = os.path.join(out, rel)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with tar.extractfile(m) as src_fh, open(dest, "wb") as fh:
                    shutil.copyfileobj(src_fh, fh)
                got.add("helm" if rel.startswith(wanted["helm"]) else "values" if rel == wanted["values"] else "script")
        if not os.path.isfile(os.path.join(out, "deploy", "helm", "Chart.yaml")) or got != {"helm", "values", "script"}:
            return f"the archive of {repo}@{src['sha'][:12]} lacks the chart, the Mac values or the follower"
        chart = os.path.join(agent, "helm")
        shutil.rmtree(chart + ".old", ignore_errors=True)
        if os.path.isdir(chart):
            os.replace(chart, chart + ".old")
        os.replace(os.path.join(out, "deploy", "helm"), chart)
        shutil.rmtree(chart + ".old", ignore_errors=True)
        os.replace(os.path.join(out, wanted["values"]), os.path.join(agent, VALUES_FILE))
        script = os.path.join(agent, "follow-set.py")
        os.replace(os.path.join(out, wanted["script"]), script)
        os.chmod(script, 0o755)
        return None
    except (OSError, tarfile.TarError, ValueError) as e:
        return f"staging {repo}@{src['sha'][:12]} failed ({type(e).__name__}: {str(e)[:160]})"
    finally:
        shutil.rmtree(work, ignore_errors=True)


def estate_values(values: dict) -> dict:
    """The estate values (ESTATE_KEYS) of the release's user-supplied values, as a values document."""
    bh = values.get("buildHosts") or {}
    return {"buildHosts": {k: bh[k] for k in ESTATE_KEYS if k in bh}}


SIZING_FILE = "sizing.yaml"

# The Mac's back-lease file (`memex-local backlease enroll` writes it): its `Hosting__Deployment` is the machine's
# Deployments/<id> on control — the name every build host of this Mac carries in its claims (`buildHosts.machine`).
BACKLEASE_FILE = "backlease.yaml"
MACHINE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$")


def machine_of(home: str, chart: str) -> Optional[str]:
    """THIS MAC'S MACHINE NAME — the `Hosting__Deployment` of its back-lease file — when the chart can carry it
    (`buildHosts.machine` in its build-host template) and it is a DNS label; else None (the host keeps claiming as its pod).
    With it the claimed host is `<machine>-<pod>`, so the fleet's price list credits the Mac's runs to it by host prefix:
    two Macs on one queue are otherwise both `build-host-mac-…` and their work is credited to neither."""
    tpl = os.path.join(chart, "templates", "build-host", "_build-hosts.tpl")
    try:
        with open(tpl) as fh:
            if "$b.machine" not in fh.read():
                return None
        with open(os.path.join(home, BACKLEASE_FILE)) as fh:
            for raw in fh:
                key, _, value = raw.strip().partition(":")
                if key == "Hosting__Deployment":
                    v = value.strip().strip('"').strip("'")
                    return v if MACHINE.match(v) else None
    except OSError:
        return None
    return None


def sizing_file(agent: Optional[str], chart: str) -> Optional[str]:
    """THIS MAC'S SIZING (`memex-local buildhost apply` writes `<agent>/sizing.yaml`: runners, resources, stage slots, the
    cache budget from its build disk), when present and the chart can read it (a chart that predates
    `buildHosts.cache.sizeEnforced` would refuse a budget above the claim) — else None. Without it, every full upgrade
    put the Mac back to the values file's defaults (2026-11-11)."""
    if not agent:
        return None
    f = os.path.join(agent, SIZING_FILE)
    tpl = os.path.join(chart, "templates", "build-host", "_build-hosts.tpl")
    try:
        if not os.path.isfile(f):
            return None
        with open(tpl) as fh:
            return f if "sizeEnforced" in fh.read() else None
    except OSError:
        return None


def full_upgrade_cmd(release: str, ns: str, ctx: str, chart: str, values_file: str, estate_file: str, channel: str,
                     s: dict, sizing: Optional[str] = None, machine: Optional[str] = None) -> list:
    """A FULL upgrade: the chart's defaults, the Mac values, the estate values, this Mac's sizing, then the set — never
    --reuse-values."""
    cmd = ["helm", "upgrade", release, chart, "--kube-context", ctx, "-n", ns,
           "-f", os.path.join(chart, "values.yaml"), "-f", values_file, "-f", estate_file]
    if sizing:
        cmd += ["-f", sizing]
    for k in FIELDS:
        cmd += ["--set-string", f"buildHosts.{channel}.{k}={s[k]}"]
    if machine is not None:
        cmd += ["--set-string", f"buildHosts.machine={machine}"]
    return cmd + ["--wait=false"]


def upgrade_cmd(release: str, ns: str, ctx: str, chart: str, channel: str, s: dict, machine: Optional[str] = None,
                api: Optional[str] = None) -> list:
    cmd = ["helm", "upgrade", release, chart, "--kube-context", ctx, "-n", ns, "--reuse-values"]
    for k in FIELDS:
        cmd += ["--set-string", f"buildHosts.{channel}.{k}={s[k]}"]
    # None leaves the release's value alone; "" CLEARS it (--reuse-values would otherwise keep a stale machine name)
    if machine is not None:
        cmd += ["--set-string", f"buildHosts.machine={machine}"]
    # None leaves the release's apiUrl alone; a value re-points the runners' claims (a moved control instance)
    if api is not None:
        cmd += ["--set-string", f"buildHosts.apiUrl={api}"]
    return cmd + ["--wait=false"]


def api_moved(values: dict, api: str) -> bool:
    """Whether the release's runners claim from another control URL than the one this agent follows. The agent's `--api`
    is the authority (first-attach sets both from one value; `memex-local fleet set-control` re-points the agent with
    --set-control), so a release that carries a DIFFERENT apiUrl is moved to it. A release carrying none is left alone."""
    carried = (values.get("buildHosts") or {}).get("apiUrl")
    return isinstance(carried, str) and bool(carried) and carried.rstrip("/") != api.rstrip("/")


def follow_once(api: str, follow: str, release: str, ns: str, ctx: str, chart: str, channel: str,
                get: Fetcher, sh: Runner, dry_run: bool = False, agent: Optional[str] = None,
                download: "Optional[Callable[[str, str], int]]" = None, source_repo: str = SOURCE_REPO,
                source_ref: str = SOURCE_REF, home: Optional[str] = None) -> "tuple[str, int]":
    """One pass: (the line it prints, exit code). Exit 0 for current/applied/nothing-to-follow, 1 for a failed apply.
    With `agent` (the agent's directory) and `download`, the chart and the Mac values follow `source_ref` too."""
    want, why = desired_set(api, follow, get)
    if want is None:
        return f"follow-set: nothing applied — {why}", 0
    values: dict = {}
    have, why = deployed_set(release, ns, ctx, channel, sh, values)
    if have is None:
        return f"follow-set: nothing applied — {why}", 0
    notes = []
    source_changed = False
    if agent is not None and download is not None:
        src, swhy = source_head(get, source_repo, source_ref, cache=os.path.join(agent, "head.json"))
        staged = read_json(os.path.join(agent, "source.json"))
        if src is not None and src.get("outsideRed"):
            out = src["outsideRed"]
            notes.append(f"{len(out)} check(s) outside the chart gate red ({', '.join(out[:3])}) — not a hold")
        if src is None:
            notes.append(f"chart/values held — {swhy}")
        elif source_key(src) != staged.get("key"):
            if dry_run:
                notes.append(f"would stage the chart and Mac values of {source_repo}@{src['sha'][:12]}")
            else:
                err = stage_source(source_repo, src, agent, download)
                if err is not None:
                    return f"follow-set: nothing applied — {err}", 1
                write_json(os.path.join(agent, "source.json"), {"key": source_key(src), "sha": src["sha"]})
                staged = {"key": source_key(src), "sha": src["sha"]}
                notes.append(f"staged the chart and Mac values of {source_repo}@{src['sha'][:12]}")
        applied = read_json(os.path.join(agent, "applied.json"))
        source_changed = bool(staged.get("key")) and staged.get("key") != applied.get("key")
    note = f" ({'; '.join(notes)})" if notes else ""
    # `home` is the Mac's memex-local home (main passes it; a test passes its own, or none: then the follower leaves the
    # machine name as the release has it). `values` are the RELEASE's current user values (deployed_set), so a release
    # that already carries the name reads current; one without it is applied once; one whose name no longer holds (the Mac
    # un-enrolled, or its id is no DNS label) is cleared once, back to claiming as its pod.
    carried = ((values.get("buildHosts") or {}).get("machine") or None)
    machine = (machine_of(home, chart) or "") if home else None
    machine_changed = machine is not None and (machine or None) != carried
    if machine_changed:
        notes.append(f"the hosts claim as {machine}-<pod>" if machine else "the hosts claim as their pod again (no machine name)")
        note = f" ({'; '.join(notes)})"
    elif machine == "":
        machine = None   # nothing carried, nothing to clear: leave the value alone
    # a moved control instance: the runners claim from the api this agent follows (`fleet set-control` re-pointed it)
    api_changed = api_moved(values, api)
    if api_changed:
        notes.append(f"the runners claim from {api} (was {(values.get('buildHosts') or {}).get('apiUrl')})")
        note = f" ({'; '.join(notes)})"
    if have == want and not source_changed and not machine_changed and not api_changed:
        return f"follow-set: current — {release} runs {follow}'s set {want['platformVersion']}{note}", 0
    if not os.path.isfile(os.path.join(chart, "Chart.yaml")):
        return f"follow-set: nothing applied — no chart at {chart}", 0
    line = (f"{have.get('platformVersion') or 'none'} → {want['platformVersion']} (runner {want['runnerDigest'][7:19]})"
            + (" with the chart and Mac values of " + str(read_json(os.path.join(agent, "source.json")).get("sha", ""))[:12]
               if source_changed and agent else ""))
    if dry_run:
        return f"follow-set: would apply {line}{note}", 0
    values_file = os.path.join(agent, VALUES_FILE) if agent else ""
    if agent and os.path.isfile(values_file):
        estate = os.path.join(agent, "estate-values.json")
        ev = estate_values(values)
        if api_changed:
            ev["buildHosts"]["apiUrl"] = api
        write_json(estate, ev)
        rc, out = sh(full_upgrade_cmd(release, ns, ctx, chart, values_file, estate, channel, want, sizing_file(agent, chart), machine))
    else:
        rc, out = sh(upgrade_cmd(release, ns, ctx, chart, channel, want, machine, api if api_changed else None))
    if rc != 0:
        tail = out.strip().splitlines()[-1][:300] if out.strip() else ""
        return f"follow-set: FAILED to apply {line} (helm exit {rc}): {tail}{note}", 1
    if agent:
        write_json(os.path.join(agent, "applied.json"), read_json(os.path.join(agent, "source.json")))
    return f"follow-set: applied {line} — the runners drain their run in hand, then the new set claims{note}", 0


def agent_dir(profile: str) -> str:
    return os.path.join(HOME, "buildhost-follow", profile)


def plist(script: str, chart: str, a) -> str:
    args = [sys.executable or "/usr/bin/python3", script, "--once", "--profile", a.profile, "--channel", a.channel,
            "--follow", a.follow, "--api", a.api, "--chart", chart]
    items = "".join(f"<string>{xml_escape(x)}</string>" for x in args)
    log = xml_escape(os.path.join(agent_dir(a.profile), "follow.log"))
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>{xml_escape(LABEL + "." + a.profile)}</string>
    <key>ProgramArguments</key><array>{items}</array>
    <key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
    <key>StartInterval</key><integer>{a.interval}</integer>
    <key>RunAtLoad</key><true/>
    <key>StandardOutPath</key><string>{log}</string>
    <key>StandardErrorPath</key><string>{log}</string>
</dict>
</plist>
"""


def install(a, sh: Runner) -> int:
    d = agent_dir(a.profile)
    os.makedirs(d, exist_ok=True)
    chart = os.path.join(d, "helm")
    src_chart = a.chart or os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "helm")
    if not os.path.isfile(os.path.join(src_chart, "Chart.yaml")):
        print(f"ERROR: no chart at {src_chart}", file=sys.stderr)
        return 2
    # the chart first-attach applied, kept beside the agent: a re-attach refreshes both, a follow pass changes only the set
    staged = chart + ".new"
    shutil.rmtree(staged, ignore_errors=True)
    shutil.copytree(src_chart, staged)
    shutil.rmtree(chart, ignore_errors=True)
    os.replace(staged, chart)
    script = os.path.join(d, "follow-set.py")
    shutil.copyfile(os.path.abspath(__file__), script)
    os.chmod(script, 0o755)
    # the Mac values beside the chart, so a pass can apply a FULL upgrade (chart defaults + Mac values + estate + set)
    values_src = os.path.join(os.path.dirname(os.path.abspath(__file__)), VALUES_FILE)
    if os.path.isfile(values_src):
        shutil.copyfile(values_src, os.path.join(d, VALUES_FILE))
    agents = os.path.join(os.path.expanduser("~"), "Library", "LaunchAgents")
    os.makedirs(agents, exist_ok=True)
    dst = os.path.join(agents, f"{LABEL}.{a.profile}.plist")
    with open(dst, "w", encoding="utf-8") as fh:
        fh.write(plist(script, chart, a))
    rc, out, domain = agent_load(dst, sh)
    if rc != 0:
        print(f"ERROR: launchctl could not load {dst} ({domain}): {out.strip()[:400]}", file=sys.stderr)
        return 1
    print(f"   follow agent {LABEL}.{a.profile} loaded in {domain}: every {a.interval}s, channel {a.follow} → release build-host-{a.channel}")
    return 0


# The control instance's build API on its PRIVATE name — the default --api (hand-run passes; first-attach passes its own).
DEFAULT_ORIGIN = "https://control.net.meshweaver.cloud"
DEFAULT_API = DEFAULT_ORIGIN + "/api/builds"
# The incoming gate (hooks.meshweaver.cloud/control) proxies only READ routes of the build API for GitHub-hosted runners;
# the runners' claims are not on its list, so a gate base is refused with the reason rather than written as an origin.
GATE_HOST = "hooks.meshweaver.cloud"
ORIGIN = re.compile(r"^https://[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+(:[0-9]{1,5})?$")


def agent_plist(profile: str, home: Optional[str] = None) -> str:
    return os.path.join(home or os.path.expanduser("~"), "Library", "LaunchAgents", f"{LABEL}.{profile}.plist")


def set_control(profile: str, origin: str, sh: Runner, home: Optional[str] = None) -> "tuple[int, str]":
    """Re-points the installed agent at another control ORIGIN, keeping the path of its `--api` (a moved control
    instance — `memex-local fleet set-control`). Rewrites ONLY that argument of the agent's plist and reloads it the way
    --install does (bootout, bootstrap; RunAtLoad runs a pass at once, which moves the release's apiUrl — api_moved).
    (exit, line): 0 = already there / no agent, 10 = re-pointed, 1 = refused or failed — nothing changed, EXCEPT when only
    the reload failed: the plist then already names the new URL (the line says so) and the agent may be unloaded until
    launchd loads it again (the next login, or a re-run of --install)."""
    origin = origin.rstrip("/")
    if re.match(r"^https://" + re.escape(GATE_HOST) + r"(/|:|$)", origin):
        return 1, (f"follow-set: refused — {origin!r} is the incoming gate, which serves only the build API's read routes to "
                   f"GitHub-hosted runners (the runners' claims are not on its list); a Mac on the network follows control's "
                   f"private origin, {DEFAULT_ORIGIN}")
    if not ORIGIN.match(origin):
        return 1, f"follow-set: refused — {origin!r} is not an https origin with a lower-case host and no path"
    dst = agent_plist(profile, home)
    if not os.path.isfile(dst):
        return 0, f"follow-set: no follow agent for profile {profile} ({dst}) — nothing to re-point"
    try:
        with open(dst, "rb") as fh:
            doc = plistlib.load(fh)
    except (OSError, plistlib.InvalidFileException, ValueError) as e:
        return 1, f"follow-set: FAILED — {dst} cannot be read ({e}); nothing changed"
    args = doc.get("ProgramArguments")
    if not isinstance(args, list) or "--api" not in args or args.index("--api") + 1 >= len(args):
        return 1, f"follow-set: FAILED — {dst} carries no --api argument; nothing changed (re-install the agent)"
    i = args.index("--api") + 1
    old = str(args[i])
    m = re.match(r"^(https?://[^/?#]+)(.*)$", old)
    if not m:
        return 1, f"follow-set: FAILED — the agent's --api {old!r} is not a URL; nothing changed"
    new = origin + m.group(2)
    if new == old:
        return 0, f"follow-set: the follow agent already reads {old}"
    args[i] = new
    tmp = dst + ".new"
    with open(tmp, "wb") as fh:
        plistlib.dump(doc, fh)
    os.replace(tmp, dst)
    rc, out, domain = agent_load(dst, sh)
    if rc != 0:
        return 1, f"follow-set: re-pointed {dst} to {new} (was {old}) but launchctl could not load it in {domain}: {out.strip()[:400]}"
    return 10, f"follow-set: the follow agent now reads {new} (was {old}) — its next pass moves the runners' apiUrl"


def uninstall(a, sh: Runner) -> int:
    dst = os.path.join(os.path.expanduser("~"), "Library", "LaunchAgents", f"{LABEL}.{a.profile}.plist")
    if os.path.exists(dst):
        agent_unload(dst, sh)
        os.remove(dst)
    print(f"follow agent {LABEL}.{a.profile} removed")
    return 0


# ─── self-test ──────────────────────────────────────────────────────────────────────────────────────────────────
def self_test() -> int:
    fails = []

    def check(name: str, ok: bool, detail: object = "") -> None:
        if not ok:
            fails.append(f"{name}: {detail}")

    check("the default --api is control's private name, never the retired public one",
          DEFAULT_API == "https://control.net.meshweaver.cloud/api/builds", DEFAULT_API)

    V, T, P, R = "3.1.12784", "sha256:" + "a" * 64, "sha256:" + "b" * 64, "sha256:" + "c" * 64
    good = {"channel": "latest", "platformVersion": V, "testerDigest": T, "portalDigest": P, "runnerDigest": R, "complete": True}
    old = {"platformVersion": "3.1.12752", "testerDigest": T, "portalDigest": P, "runnerDigest": "sha256:" + "d" * 64}

    def control(answer: Optional[dict], status: int = 200) -> Fetcher:
        return lambda url: (status, json.dumps(answer) if answer is not None else "")

    class Helm:
        def __init__(self, values: dict, status: str = "deployed", upgrade_rc: int = 0):
            self.values, self.status, self.upgrade_rc, self.calls = values, status, upgrade_rc, []

        def __call__(self, cmd: list) -> "tuple[int, str]":
            self.calls.append(cmd)
            if cmd[:2] == ["helm", "status"]:
                return 0, json.dumps({"info": {"status": self.status}})
            if cmd[:3] == ["helm", "get", "values"]:
                return 0, json.dumps({"buildHosts": {"mac": self.values}})
            if cmd[:2] == ["helm", "upgrade"]:
                return self.upgrade_rc, "Error: boom" if self.upgrade_rc else "Release upgraded"
            return 1, "unexpected"

        def upgrades(self) -> list:
            return [c for c in self.calls if c[:2] == ["helm", "upgrade"]]

    with tempfile.TemporaryDirectory() as t:
        chart = os.path.join(t, "helm")
        os.makedirs(chart)
        open(os.path.join(chart, "Chart.yaml"), "w").close()
        go = lambda get, sh, **k: follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac",
                                              "colima-build", chart, "mac", get, sh, **k)

        h = Helm(old)
        line, rc = go(control(good), h)
        up = h.upgrades()
        check("a host BEHIND the followed set is upgraded to it", rc == 0 and len(up) == 1 and "applied 3.1.12752 → 3.1.12784" in line, (line, h.calls))
        check("the upgrade sets exactly the four set values and reuses every other value",
              up and "--reuse-values" in up[0] and f"buildHosts.mac.platformVersion={V}" in up[0]
              and f"buildHosts.mac.runnerDigest={R}" in up[0] and f"buildHosts.mac.testerDigest={T}" in up[0]
              and f"buildHosts.mac.portalDigest={P}" in up[0] and up[0][3] == chart and "--wait=false" in up[0], up)
        check("the upgrade is pinned to the profile's kube context, never the current one",
              up and up[0][up[0].index("--kube-context") + 1] == "colima-build", up)

        h = Helm({k: good[k] for k in FIELDS})
        line, rc = go(control(good), h)
        check("a host ON the followed set changes nothing (negative control)", rc == 0 and h.upgrades() == [] and "current" in line, line)

        for name, answer, status in [
            ("control unreachable", None, 0), ("control 503", good, 503),
            ("an incomplete set", {**good, "complete": False}, 200),
            ("no set named", {"channel": "latest", "platformVersion": None, "complete": False}, 200),
            ("a malformed digest", {**good, "runnerDigest": "sha256:xyz"}, 200),
            ("a malformed version", {**good, "platformVersion": "latest"}, 200),
        ]:
            h = Helm(old)
            line, rc = go(control(answer, status), h)
            check(f"{name}: nothing is applied (fail closed)", rc == 0 and h.upgrades() == [] and "nothing applied" in line, line)

        h = Helm(old, status="pending-upgrade")
        line, rc = go(control(good), h)
        check("a release mid-operation is never overlapped", h.upgrades() == [] and "pending" in line, line)

        h = Helm(old, upgrade_rc=1)
        line, rc = go(control(good), h)
        check("a failed upgrade is said and exits 1", rc == 1 and "FAILED" in line and "Error: boom" in line, line)

        h = Helm(old)
        line, rc = go(control(good), h, dry_run=True)
        check("--dry-run says what it would apply and applies nothing", rc == 0 and h.upgrades() == [] and "would apply" in line, line)

        h = Helm(old)
        line, rc = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                               os.path.join(t, "nochart"), "mac", control(good), h)
        check("no chart beside the agent: nothing applied", h.upgrades() == [] and "no chart" in line, line)

        h = Helm(old)
        line, rc = go(control({**good, "channel": "qa"}), h)
        check("an answer naming ANOTHER channel's set is never applied", h.upgrades() == [] and "not 'latest'" in line, line)

        seen = []
        follow_once("https://ops.example/api/builds/", "latest", "r", "n", "c", chart, "mac",
                    lambda url: (seen.append(url), (200, json.dumps(good)))[1], Helm(old))
        check("the set is read from control's complete-set route", seen == ["https://ops.example/api/builds/channels/latest/set"], seen)

        a = argparse.Namespace(profile="build", follow="latest", api="https://ops.example/api/builds", interval=300, channel="mac")
        p = plist("/x/follow-set.py", "/x/helm", a)
        check("the agent runs one pass every interval with the attach's api and chart",
              f"<string>{LABEL}.build</string>" in p and "<integer>300</integer>" in p and "<string>--once</string>" in p
              and "<string>https://ops.example/api/builds</string>" in p and "<string>/x/helm</string>" in p, p)
        a2 = argparse.Namespace(profile="build", follow="latest", api="https://ops.example/api/builds?a=1&b=<2>", interval=300, channel="lab")
        p2 = plist("/x/follow-set.py", "/x/helm", a2)
        check("the agent targets the channel it was installed for (--channel reaches the agent's arguments)",
              "<string>--channel</string><string>lab</string>" in p2, p2)
        check("plist values are XML-escaped (an & or < in --api never yields a plist launchd rejects)",
              "?a=1&amp;b=&lt;2&gt;" in p2 and "&b=<2>" not in p2, p2)
        import xml.dom.minidom
        try:
            xml.dom.minidom.parseString(p2.split("\n", 1)[1])
            parsed = True
        except Exception as e:  # noqa: BLE001 — any parse failure is the finding
            parsed = repr(e)
        check("the escaped plist is well-formed XML", parsed is True, parsed)

    # ── a moved control instance (memex-local fleet set-control) ──
    with tempfile.TemporaryDirectory() as t:
        chart = os.path.join(t, "helm")
        os.makedirs(chart)
        open(os.path.join(chart, "Chart.yaml"), "w").close()

        class ApiHelm(Helm):
            def __init__(self, values: dict, api: str):
                super().__init__(values)
                self.api = api

            def __call__(self, cmd: list) -> "tuple[int, str]":
                if cmd[:3] == ["helm", "get", "values"]:
                    self.calls.append(cmd)
                    return 0, json.dumps({"buildHosts": {"mac": self.values, "apiUrl": self.api}})
                return super().__call__(cmd)

        NEW = "https://control.new.example/api/builds"
        cur = {k: good[k] for k in FIELDS}
        h = ApiHelm(cur, "https://ops.example/api/builds")
        line, rc = follow_once(NEW, "latest", "build-host-mac", "build-mac", "colima-build", chart, "mac", control(good), h)
        up = h.upgrades()
        check("api: a release claiming from ANOTHER control than the agent follows is re-pointed (set unchanged)",
              rc == 0 and len(up) == 1 and f"buildHosts.apiUrl={NEW}" in up[0] and "the runners claim from" in line, (line, up))
        h = ApiHelm(cur, NEW + "/")
        line, rc = follow_once(NEW, "latest", "build-host-mac", "build-mac", "colima-build", chart, "mac", control(good), h)
        check("api: the same control (a trailing slash aside) is current — nothing applied", rc == 0 and not h.upgrades() and "current" in line, line)
        h = ApiHelm(old, NEW)
        follow_once(NEW, "latest", "build-host-mac", "build-mac", "colima-build", chart, "mac", control(good), h)
        check("api: a release already on the followed control gets no apiUrl override", h.upgrades() and not any("buildHosts.apiUrl" in x for x in h.upgrades()[0]), h.upgrades())

        home = os.path.join(t, "home")
        os.makedirs(os.path.join(home, "Library", "LaunchAgents"))
        a = argparse.Namespace(profile="build", follow="latest", api="https://ops.example/api/builds", interval=300, channel="mac")
        dst = agent_plist("build", home)
        with open(dst, "w") as fh:
            fh.write(plist("/x/follow-set.py", "/x/helm", a))
        calls: list = []
        fake = lambda cmd: (calls.append(cmd), (0, ""))[1]
        rc, line = set_control("build", "https://control.new.example", fake, home)
        with open(dst, "rb") as fh:
            got = plistlib.load(fh)["ProgramArguments"]
        check("set-control: the agent's --api is re-pointed, its path kept, every other argument untouched",
              rc == 10 and got[got.index("--api") + 1] == NEW and got[got.index("--chart") + 1] == "/x/helm"
              and got[got.index("--follow") + 1] == "latest", (rc, line, got))
        uid = os.getuid()
        check("set-control: the agent is reloaded (bootout of both domains, then bootstrap into the console session's gui domain)",
              [c[:3] for c in calls] == [["launchctl", "bootout", f"gui/{uid}/{LABEL}.build"], ["launchctl", "bootout", f"user/{uid}/{LABEL}.build"],
                                         ["launchctl", "print", f"gui/{uid}"], ["launchctl", "bootstrap", f"gui/{uid}"]], calls)
        # NO console session (an SSH-only fleet Mac): gui/<uid> answers 125 → a Background copy into user/<uid>
        bgd = os.path.join(t, "bg")
        os.environ["MEMEX_LAUNCHD_BG_DIR"] = bgd
        try:
            calls.clear()

            def headless(cmd: list) -> "tuple[int, str]":
                calls.append(cmd)
                if cmd[:2] == ["launchctl", "print"]:
                    return 125, "Domain does not support specified action"
                return 0, ""
            rc, out, dom = agent_load(dst, headless)
            copy = os.path.join(bgd, os.path.basename(dst))
            with open(copy, "rb") as fh:
                bg = plistlib.load(fh)
            with open(dst, "rb") as fh:
                orig = plistlib.load(fh)
            check("headless: loaded into user/<uid> from a Background copy (the original plist is untouched)",
                  rc == 0 and dom == f"user/{uid}" and ["launchctl", "bootstrap", f"user/{uid}", copy] in calls
                  and bg.get("LimitLoadToSessionType") == "Background" and "LimitLoadToSessionType" not in orig
                  and bg["ProgramArguments"] == orig["ProgramArguments"], (rc, dom, calls))
            calls.clear()

            def refused(cmd: list) -> "tuple[int, str]":
                calls.append(cmd)
                if cmd[:2] == ["launchctl", "print"]:
                    return 125, ""
                if cmd[:2] == ["launchctl", "bootstrap"] or cmd[:2] == ["sudo", "-n"]:
                    return 5, "Input/output error"
                return 0, ""
            rc, out, dom = agent_load(dst, refused)
            check("headless, bootstrap refused: non-zero, the copy stays for the fleet bootstrap, and the line names the root command",
                  rc != 0 and os.path.isfile(copy) and f"sudo launchctl bootstrap user/{uid} {copy}" in out, (rc, out))
            calls.clear()
            agent_unload(dst, headless)
            check("unload: boots the job out of BOTH domains and removes the Background copy",
                  ["launchctl", "bootout", f"gui/{uid}/{LABEL}.build"] in calls and ["launchctl", "bootout", f"user/{uid}/{LABEL}.build"] in calls
                  and not os.path.exists(copy), calls)
        finally:
            del os.environ["MEMEX_LAUNCHD_BG_DIR"]
        calls.clear()
        rc, line = set_control("build", "https://control.new.example/", fake, home)
        check("set-control: a second run is a no-op (nothing reloaded)", rc == 0 and not calls and "already reads" in line, (rc, line, calls))
        for bad in ("http://control.new.example", "https://control.new.example/api", "https://Control.New.example", "https://u@control.new.example"):
            rc, line = set_control("build", bad, fake, home)
            check(f"set-control: {bad!r} is refused", rc == 1 and "refused" in line, (rc, line))
        for gate in ("https://hooks.meshweaver.cloud/control", "https://hooks.meshweaver.cloud", "https://hooks.meshweaver.cloud:8443"):
            rc, line = set_control("build", gate, fake, home)
            check(f"set-control: the gate base {gate!r} is refused, naming the private origin instead",
                  rc == 1 and "incoming gate" in line and "https://control.net.meshweaver.cloud" in line, (rc, line))
        # the AGENT route (a full upgrade with the staged Mac values): the estate keeps every key, apiUrl moved or not
        ag = os.path.join(t, "agent")
        os.makedirs(ag)
        open(os.path.join(ag, VALUES_FILE), "w").close()

        class EstateHelm(ApiHelm):
            def __call__(self, cmd: list) -> "tuple[int, str]":
                if cmd[:3] == ["helm", "get", "values"]:
                    self.calls.append(cmd)
                    return 0, json.dumps({"buildHosts": {"mac": self.values, "apiUrl": self.api, "runnerRepository": "cr.example/r"}})
                return super().__call__(cmd)

        h = EstateHelm(old, "https://ops.example/api/builds")
        follow_once(NEW, "latest", "build-host-mac", "build-mac", "colima-build", chart, "mac", control(good), h, agent=ag)
        est = read_json(os.path.join(ag, "estate-values.json"))
        check("api (agent route): a FULL upgrade carries the moved apiUrl and keeps the other estate keys",
              h.upgrades() and "--reuse-values" not in h.upgrades()[0]
              and est == {"buildHosts": {"apiUrl": NEW, "runnerRepository": "cr.example/r"}}, (est, h.upgrades()))
        h = EstateHelm(old, NEW)
        follow_once(NEW, "latest", "build-host-mac", "build-mac", "colima-build", chart, "mac", control(good), h, agent=ag)
        est = read_json(os.path.join(ag, "estate-values.json"))
        check("api (agent route): an UNCHANGED apiUrl survives a full upgrade (never dropped)",
              est == {"buildHosts": {"apiUrl": NEW, "runnerRepository": "cr.example/r"}}, est)
        check("api: estate_values always carries a buildHosts mapping (the override never meets a KeyError)",
              estate_values({}) == {"buildHosts": {}}, estate_values({}))

        rc, line = set_control("lab", "https://control.new.example", fake, home)
        check("set-control: no agent installed → nothing to re-point (exit 0)", rc == 0 and "no follow agent" in line, (rc, line))

    # ── the chart and the Mac values follow the source repository's green main ──
    import io
    import tarfile
    SHA_C, TREE, DEP, HELM, BL = "1" * 40, "2" * 40, "3" * 40, "4" * 40, "5" * 40

    def github(checks: list, helm: str = HELM, status: int = 200, sha: str = SHA_C) -> Fetcher:
        def get(url: str) -> "tuple[int, str]":
            if url.endswith("/channels/latest/set"):
                return 200, json.dumps(good)
            if url.endswith(f"/commits/{SOURCE_REF}"):
                return status, json.dumps({"sha": sha, "commit": {"tree": {"sha": TREE}}})
            if url.endswith(f"/git/trees/{TREE}"):
                return 200, json.dumps({"tree": [{"path": "deploy", "type": "tree", "sha": DEP}]})
            if url.endswith(f"/git/trees/{DEP}"):
                return 200, json.dumps({"tree": [{"path": "helm", "type": "tree", "sha": helm}, {"path": "backlease", "type": "tree", "sha": BL}]})
            if "/check-runs" in url:
                return 200, json.dumps({"check_runs": checks})
            return 404, ""
        return get

    green = [{"name": n, "status": "completed", "conclusion": "success"} for n in REQUIRED_CHECKS] + [
        {"name": "b", "status": "completed", "conclusion": "skipped"}, {"name": "macOS pkg", "status": "in_progress"}]
    src, why = source_head(github(green))
    check("source: a green main names its commit and the two tree ids", src == {"sha": SHA_C, "helm": HELM, "backlease": BL}, (src, why))
    check("source: a check still running OUTSIDE the gate does not hold a commit whose gate passed", source_head(github(green))[0] is not None)
    for name, checks in (("a red GATE check", [{"name": REQUIRED_CHECKS[0], "status": "completed", "conclusion": "failure"},
                                                {"name": REQUIRED_CHECKS[1], "status": "completed", "conclusion": "success"}]),
                         ("a cancelled GATE check", [{"name": REQUIRED_CHECKS[0], "status": "completed", "conclusion": "success"},
                                                     {"name": REQUIRED_CHECKS[1], "status": "completed", "conclusion": "cancelled"}]),
                         ("the gate still running", [{"name": REQUIRED_CHECKS[0], "status": "in_progress"},
                                                     {"name": REQUIRED_CHECKS[1], "status": "completed", "conclusion": "success"}]),
                         ("the gate skipped (never ran)", [{"name": n, "status": "completed", "conclusion": "skipped"} for n in REQUIRED_CHECKS]),
                         ("only trivial checks", [{"name": "b", "status": "completed", "conclusion": "success"}]), ("no check at all", [])):
        src, why = source_head(github(checks))
        check(f"source: {name} holds the chart (nothing staged)", src is None and "not green" in why, why)
    src, why = source_head(github(green + [{"name": "Package seed: publish", "status": "completed", "conclusion": "failure"},
                                           {"name": "x", "status": "completed", "conclusion": "cancelled"}]))
    check("source: a red check OUTSIDE the gate (a publish job) does not hold the chart, and is named as data",
          src is not None and src.get("outsideRed") == ["Package seed: publish", "x"] and why == "ok", (src, why))
    src, why = source_head(github(green, status=403))
    check("source: GitHub refusing (a rate limit) holds it, said", src is None and "403" in why, why)
    with tempfile.TemporaryDirectory() as hc:
        calls: list = []
        gh_ = github(green)
        counting = lambda url: (calls.append(url), gh_(url))[1]
        cache_f = os.path.join(hc, "head.json")
        first = source_head(counting, cache=cache_f)[0]
        n_first = len(calls)
        again = source_head(counting, cache=cache_f)[0]
        check("source: an UNCHANGED green head costs ONE call on the next pass (trees and verdict kept)",
              first == again and n_first == 4 and len(calls) - n_first == 1, (n_first, calls[n_first:]))

    def tarball(files: dict) -> bytes:
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            for name, data in files.items():
                ti = tarfile.TarInfo(f"MeshWeaver.Deploy-{SHA_C}/{name}")
                ti.size = len(data)
                tar.addfile(ti, io.BytesIO(data))
        return buf.getvalue()
    full = {"deploy/helm/Chart.yaml": b"name: x", "deploy/helm/values.yaml": b"buildHosts: {}",
            "deploy/helm/templates/a.yaml": b"kind: X", f"deploy/backlease/{VALUES_FILE}": b"buildHosts: {rolloutStrategy: Recreate}",
            "deploy/backlease/follow-set.py": b"# new", "deploy/other/secret.txt": b"not taken"}

    def dl(data: bytes, status: int = 200):
        def do(url: str, dest: str) -> int:
            with open(dest, "wb") as fh:
                fh.write(data)
            return status
        return do

    with tempfile.TemporaryDirectory() as ag:
        os.makedirs(os.path.join(ag, "helm"))
        open(os.path.join(ag, "helm", "Chart.yaml"), "w").write("old")
        err = stage_source(SOURCE_REPO, {"sha": SHA_C, "helm": HELM, "backlease": BL}, ag, dl(tarball(full)))
        check("stage: the chart, the Mac values and the follower are staged, nothing else",
              err is None and open(os.path.join(ag, "helm", "Chart.yaml")).read() == "name: x"
              and os.path.isfile(os.path.join(ag, "helm", "templates", "a.yaml"))
              and "Recreate" in open(os.path.join(ag, VALUES_FILE)).read()
              and open(os.path.join(ag, "follow-set.py")).read() == "# new" and not os.path.exists(os.path.join(ag, "deploy")), err)
        bad = dict(full)
        bad.pop("deploy/backlease/follow-set.py")
        err2 = stage_source(SOURCE_REPO, {"sha": SHA_C, "helm": HELM, "backlease": BL}, ag, dl(tarball(bad)))
        check("stage: an archive missing a part stages nothing", err2 is not None and "lacks" in err2, err2)

    with tempfile.TemporaryDirectory() as ag:
        chart_a = os.path.join(ag, "helm")
        os.makedirs(chart_a)
        open(os.path.join(chart_a, "Chart.yaml"), "w").write("old")
        cur = {k: good[k] for k in FIELDS}

        class HelmV(Helm):
            def __call__(self, cmd: list) -> "tuple[int, str]":
                if cmd[:3] == ["helm", "get", "values"]:
                    self.calls.append(cmd)
                    return 0, json.dumps({"buildHosts": {"mac": self.values, "apiUrl": "https://ops.example/api/builds",
                                                         "runnerRepository": "cr.example/mw-build-host", "rolloutStrategy": "Recreate",
                                                         "registry": {"url": "https://reg.example"}}})
                return super().__call__(cmd)
        hv = HelmV(cur)
        line, rc = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                               chart_a, "mac", github(green), hv, agent=ag, download=dl(tarball(full)))
        up = hv.upgrades()
        check("values: a host ON its set whose chart/values changed on a green main is upgraded — and a FRESH install (no applied.json) counts as changed, so it applies the current chart once",
              rc == 0 and len(up) == 1 and "with the chart and Mac values of 111111111111" in line, (line, hv.calls))
        check("values: the upgrade is FULL — chart defaults, the Mac values, the estate values, then the set — never --reuse-values",
              up and "--reuse-values" not in up[0] and up[0][up[0].index("-f") + 1] == os.path.join(chart_a, "values.yaml")
              and os.path.join(ag, VALUES_FILE) in up[0] and os.path.join(ag, "estate-values.json") in up[0]
              and f"buildHosts.mac.runnerDigest={R}" in up[0], up)
        est = read_json(os.path.join(ag, "estate-values.json"))
        check("values: the estate values are kept from the release, and nothing else of it (a stale rolloutStrategy is not)",
              est == {"buildHosts": {"apiUrl": "https://ops.example/api/builds", "runnerRepository": "cr.example/mw-build-host",
                                     "registry": {"url": "https://reg.example"}}}, est)
        hv2 = HelmV(cur)
        line2, rc2 = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                 chart_a, "mac", github(green), hv2, agent=ag, download=dl(tarball(full)))
        check("values: the same green commit again changes nothing (applied is recorded)", hv2.upgrades() == [] and "current" in line2, line2)
        hv3 = HelmV(cur)
        line3, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                               chart_a, "mac", github(green, helm="9" * 40, sha="6" * 40), hv3, agent=ag, download=dl(tarball(full)), dry_run=True)
        check("values: --dry-run stages and applies nothing", hv3.upgrades() == [] and "would" in line3, line3)
        hv4 = HelmV(cur)
        line4, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                               chart_a, "mac", github([{"name": REQUIRED_CHECKS[0], "status": "completed", "conclusion": "failure"},
                                                        {"name": REQUIRED_CHECKS[1], "status": "completed", "conclusion": "success"}], helm="9" * 40, sha="7" * 40),
                               hv4, agent=ag, download=dl(tarball(full)))
        hv5 = HelmV(cur)
        line5, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                               chart_a, "mac", github(green + [{"name": "Package seed: publish", "status": "completed", "conclusion": "failure"}],
                                                      helm="8" * 40, sha="5" * 40), hv5, agent=ag, download=dl(tarball(full)))
        check("values: a red check OUTSIDE the gate does not hold — the changed chart is staged AND applied, the red named on the line",
              len(hv5.upgrades()) == 1 and "applied" in line5 and "Package seed: publish" in line5 and "not a hold" in line5, line5)
        check("values: a main whose chart GATE is red is never followed (the host stays as it is, said)", hv4.upgrades() == [] and "held" in line4, line4)
    with tempfile.TemporaryDirectory() as sz:
        ch = os.path.join(sz, "helm"); os.makedirs(os.path.join(ch, "templates", "build-host"))
        tpl = os.path.join(ch, "templates", "build-host", "_build-hosts.tpl")
        open(tpl, "w").write("old chart")
        open(os.path.join(sz, SIZING_FILE), "w").write("buildHosts: {cache: {maxGi: 80}}")
        check("sizing: a chart that cannot read sizeEnforced gets NO sizing file (it would refuse a budget above the claim)",
              sizing_file(sz, ch) is None)
        open(tpl, "w").write("... cache.sizeEnforced ...")
        cmd = full_upgrade_cmd("r", "n", "c", ch, "v.yaml", "e.json", "mac", good, sizing_file(sz, ch))
        check("sizing: this Mac's sizing.yaml is layered AFTER the Mac and estate values, BEFORE the set",
              cmd[cmd.index("e.json") + 1:cmd.index("e.json") + 3] == ["-f", os.path.join(sz, SIZING_FILE)]
              and cmd.index(os.path.join(sz, SIZING_FILE)) < cmd.index("--set-string"), cmd)
        os.remove(os.path.join(sz, SIZING_FILE))
        check("sizing: no sizing.yaml (a Mac never sized) → the Mac values alone", sizing_file(sz, ch) is None)
    # THE MACHINE NAME (buildHosts.machine): read from the Mac's back-lease file, carried only by a chart that reads it,
    # passed on both upgrade forms, and a release without it is applied once even on an unchanged set
    with tempfile.TemporaryDirectory() as mh:
        mchart = os.path.join(mh, "chart")
        os.makedirs(os.path.join(mchart, "templates", "build-host"))
        with open(os.path.join(mchart, "Chart.yaml"), "w") as fh:
            fh.write("name: memex\n")
        tplf = os.path.join(mchart, "templates", "build-host", "_build-hosts.tpl")
        with open(tplf, "w") as fh:
            fh.write("{{- $machine := ($b.machine | default \"\") -}}")
        with open(os.path.join(mh, BACKLEASE_FILE), "w") as fh:
            fh.write('Hosting__ReportTo: "https://ops.example"\nHosting__Deployment: "studio-1"\n')
        check("machine: the back-lease deployment names the machine", machine_of(mh, mchart) == "studio-1", machine_of(mh, mchart))
        full = full_upgrade_cmd("r", "n", "c", mchart, "v.yaml", "e.json", "mac", good, None, "studio-1")
        short = upgrade_cmd("r", "n", "c", mchart, "mac", good, "studio-1")
        check("machine: both upgrade forms set buildHosts.machine",
              "buildHosts.machine=studio-1" in full and "buildHosts.machine=studio-1" in short, (full, short))
        check("machine: no machine → no buildHosts.machine",
              not any("buildHosts.machine" in x for x in upgrade_cmd("r", "n", "c", mchart, "mac", good)))
        hm = Helm(dict(good))
        line_m, rc_m = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                   mchart, "mac", control(good), hm, home=mh)
        check("machine: a release without the machine is applied once on an unchanged set",
              rc_m == 0 and len(hm.upgrades()) == 1 and "buildHosts.machine=studio-1" in hm.upgrades()[0] and "studio-1-<pod>" in line_m,
              (line_m, hm.upgrades()))
        class Carried(Helm):
            def __init__(self, values: dict, machine: str):
                super().__init__(values)
                self.machine = machine

            def __call__(self, cmd: list) -> "tuple[int, str]":
                if cmd[:3] == ["helm", "get", "values"]:
                    self.calls.append(cmd)
                    return 0, json.dumps({"buildHosts": {"mac": self.values, "machine": self.machine}})
                return super().__call__(cmd)
        hs = Carried(dict(good), "studio-1")
        line_s, rc_s = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                   mchart, "mac", control(good), hs, home=mh)
        check("machine: a release that already carries the name reads current — applied ONCE, not every pass",
              rc_s == 0 and hs.upgrades() == [] and line_s.startswith("follow-set: current"), (line_s, hs.upgrades()))
        hr = Carried(dict(good), "studio-9")
        line_r, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                mchart, "mac", control(good), hr, home=mh)
        check("machine: a renamed machine is applied once", len(hr.upgrades()) == 1 and "buildHosts.machine=studio-1" in hr.upgrades()[0], line_r)
        line_n, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                mchart, "mac", control(good), Helm(dict(good)))
        check("machine: without a home nothing changes on an unchanged set", line_n.startswith("follow-set: current"), line_n)
        with open(os.path.join(mh, BACKLEASE_FILE), "w") as fh:
            fh.write('Hosting__Deployment: "Studio_1"\n')
        check("machine: a deployment that is not a DNS label names no machine", machine_of(mh, mchart) is None)
        hc = Carried(dict(good), "studio-1")
        line_c, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                mchart, "mac", control(good), hc, home=mh)
        check("machine: a name that no longer holds is CLEARED once (the short form would keep it)",
              len(hc.upgrades()) == 1 and "buildHosts.machine=" in hc.upgrades()[0] and "their pod again" in line_c, (line_c, hc.upgrades()))
        hq = Helm(dict(good))
        line_q, _ = follow_once("https://ops.example/api/builds", "latest", "build-host-mac", "build-mac", "colima-build",
                                mchart, "mac", control(good), hq, home=mh)
        check("machine: nothing carried and nothing named → current, nothing applied", hq.upgrades() == [] and line_q.startswith("follow-set: current"), line_q)
        with open(tplf, "w") as fh:
            fh.write("{{- /* an older chart */ -}}")
        with open(os.path.join(mh, BACKLEASE_FILE), "w") as fh:
            fh.write('Hosting__Deployment: "studio-1"\n')
        check("machine: a chart that cannot read it gets none", machine_of(mh, mchart) is None)
        check("machine: no back-lease file → none", machine_of(os.path.join(mh, "nowhere"), mchart) is None)
    # first-attach's estate --set-string keys are exactly what a full upgrade keeps
    attach = os.path.join(os.path.dirname(os.path.abspath(__file__)), "first-attach.sh")
    if os.path.isfile(attach):
        keys = set(re.findall(r"--set-string buildHosts\.([A-Za-z]+)[.=]", open(attach).read())) - {"mac"}
        check("estate: every buildHosts key first-attach.sh sets is kept on a full upgrade (ESTATE_KEYS)",
              keys and keys <= set(ESTATE_KEYS), (sorted(keys), ESTATE_KEYS))

    if fails:
        for f in fails:
            print(f"SELF-TEST FAILED: {f}")
        return 1
    print("follow-set self-test: all cases passed (behind → upgraded with exactly the four set values and --reuse-values, "
          "pinned context; current → nothing; unreachable/503/incomplete/unnamed/malformed → nothing (fail closed); "
          "another channel's answer refused; pending release never overlapped; failed upgrade red; dry-run; no chart; the complete-set route; "
          "the agent plist names its channel and escapes every value; a moved control re-points the agent and the release's apiUrl; the chart and Mac values follow a GREEN main only, staged "
          "whole and applied by a FULL upgrade keeping exactly the estate values)")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--once", action="store_true")
    mode.add_argument("--install", action="store_true")
    mode.add_argument("--uninstall", action="store_true")
    mode.add_argument("--self-test", action="store_true")
    mode.add_argument("--set-control", metavar="ORIGIN", help="re-point the installed agent at another control origin "
                      "(https://<host>, its --api path kept); exit 0 unchanged, 10 re-pointed, 1 refused/failed")
    ap.add_argument("--profile", default="build")
    ap.add_argument("--channel", default="mac", help="the host's own channel (release build-host-<channel>)")
    ap.add_argument("--follow", default="latest", help="the channel whose sealed set this host follows")
    # control's PRIVATE name (the Macs are on the Headscale network): the public control.systemorph.com loses its machine
    # routes (owner, 2026-11-30: "no more public access at all"). first-attach.sh passes --api explicitly; this is the
    # fallback for a hand-run pass.
    ap.add_argument("--api", default=DEFAULT_API)
    ap.add_argument("--chart", default=None)
    ap.add_argument("--interval", type=int, default=300)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--source-repo", default=SOURCE_REPO, help="where the chart and the Mac values are followed from (public)")
    ap.add_argument("--source-ref", default=SOURCE_REF)
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    if a.install:
        return install(a, run)
    if a.uninstall:
        return uninstall(a, run)
    if a.set_control:
        rc, line = set_control(a.profile, a.set_control, run)
        print(line, flush=True)
        return rc
    agent = agent_dir(a.profile)
    chart = a.chart or os.path.join(agent, "helm")
    os.makedirs(agent_dir(a.profile), exist_ok=True)
    # one pass at a time: launchd never overlaps a pass, but a hand-run one could
    with open(os.path.join(agent_dir(a.profile), ".lock"), "a+") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print("follow-set: nothing applied — another pass is running")
            return 0
        line, rc = follow_once(a.api, a.follow, f"build-host-{a.channel}", f"build-{a.channel}", f"colima-{a.profile}",
                               chart, a.channel, fetch, run, dry_run=a.dry_run,
                               agent=agent if os.path.realpath(chart) == os.path.realpath(os.path.join(agent, "helm")) else None,
                               download=download_to,
                               source_repo=a.source_repo, source_ref=a.source_ref, home=HOME)
    print(line, flush=True)
    return rc


if __name__ == "__main__":
    sys.exit(main())
