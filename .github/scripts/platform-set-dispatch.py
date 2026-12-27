#!/usr/bin/env python3
"""platform-set-dispatch.py — read the platform's sealed sets, and any hand-over of one, for this repository.

The platform's CD (Systemorph/MeshWeaver `main-cd.yml`) BUILDS and SEALS the product image set
and nothing else, and it dispatches to NO repository: the platform knows nothing about the
repositories that consume its sets (policy `dependents-verify-on-their-side`; core's guard
`PlatformReleaseNotifyGuard.CoreDispatchesToNoRepository`). So this repository PULLS: on its own
`schedule`, `build-host.yml` reads the platform's PUBLISHED, SEALED sets from the registry they
were sealed into (`discover`, below) and turns the newest one that still lacks a build-host runner
into a hand-over (`claim`). This repository owns what happens next: the build-host runner image for
the set, and the hand-over of the newest ARMED set to the standing build host `build-latest`.

The same contract is read for the two events that carry a hand-over explicitly: a
`workflow_dispatch` (a person re-running one) and a `repository_dispatch` of type
`platform-set-sealed` — the shape an event-based emitter (memex, which fans the platform's events
out — never the platform's CD itself) sends.

THE CONTRACT (schema 1) — `client_payload`:

    {
      "schema": 1,
      "run":   {"url": "<the CD run's URL>", "coreSha": "<40 hex: the commit the CD run ran>"},
      "set":   {"version": "<x.y.z>" | "", "coreSha": "<40 hex>" | ""},
      "armed": {"armed": true | false, "version": "<x.y.z>" | "",
                "coreSha": "<40 hex>" | "", "pluginsSha": "<40 hex>" | ""}
    }

  * `set` is the set THIS CD run published (its image version and the commit it was built from),
    or both empty when the run published nothing (a reconcile tick with nothing missing). An empty
    set is a statement, not an absence: the image job says so by name and builds nothing.
  * `armed` is what this CD run's `arm` job decided. It is a HINT, never the truth: the hand-over
    re-reads the newest armed set from the registry (`arm-promoted-set.py armed-state`, the same
    reading the platform makes) and uses `armed.coreSha`/`pluginsSha` only when `armed.version` IS
    that newest set — exactly what core's former `build-host-latest` job did with its `needs.arm`
    outputs.
  * `run.coreSha` is the platform commit whose scripts the jobs here fetch (acr-login.sh,
    arm-promoted-set.py, …): the scripts of the same vintage as the run that sent the event.

🚨 NOTHING IN THE PAYLOAD IS TRUSTED BY SHAPE ALONE. Every field is validated here (a malformed
payload is RED, naming the field), every commit is then checked to be on the platform's `main`
(`build-host.yml`, GitHub's compare API on the public repository), and every version is resolved
against the registry before anything is built or signed. A `workflow_dispatch` (a person re-running
a hand-over) goes through the same reader with the same rules.

    platform-set-dispatch.py read --event "$GITHUB_EVENT_PATH" --event-name "$GITHUB_EVENT_NAME"
        → GITHUB_OUTPUT lines: run_url, run_core_sha, set_version, set_core_sha, armed,
          armed_version, armed_core_sha, armed_plugins_sha, shas (space-separated, de-duplicated)
    platform-set-dispatch.py discover --tester t.json --portal p.json --runner r.json --majors 3 4
        (each `acr-data-plane.py manifests` JSON — the rows `az acr manifest list-metadata -o json` prints — of mw-plugin-test / memex-portal-ai /
        mw-build-host) → lines: promoted_version, promoted_core7, promoted_run_id, need_version,
        need_core7, need_run_id, backlog (retained sets in the window still lacking a runner), why
    platform-set-dispatch.py claim --run-url U --run-core-sha S [--set-version V --set-core-sha S]
        → the same lines `read` prints, for a hand-over this repository discovered itself
    platform-set-dispatch.py runner-key --repo <this repository's checkout, FULL history>
        → lines: inputs_commit (the newest commit touching the runner inputs), runner_rev (its
          ancestor count — the revision every runner built from those inputs is tagged with)
    platform-set-dispatch.py runner-choice --runner r.json --version V
        → lines: runner_tag, runner_digest, runner_rev, superseded (space-separated digests of the
          set's OLDER runners) — what the hand-over sends for set V
    platform-set-dispatch.py core-sha --core7 C --run-id N --version V --provenance-log L
        → line: core_sha — the set's full commit, read off its build's recorded provenance (the
          target line, any bake receipt for V); a 7-char lookup can be ambiguous, and the run's
          head_sha need not be the commit it built
    platform-set-dispatch.py --self-test

DISCOVERY (the pull). A set is PROMOTED when `mw-plugin-test` carries its version tag (main-cd
phase A) and ARMED when `memex-portal-ai` does (phase C). Both tags sit on the manifest the run's
own `staging-<core7>-<run id>` tag names, so the manifest says which platform commit and which CD
run the set is. `discover` picks the ONE set this tick builds a runner for:

  1. the newest ARMED set, when `mw-build-host:<version>` does not exist yet — the build-latest
     hand-over needs its runner NOW;
  2. otherwise the OLDEST retained PROMOTED set (an armed set is a promoted one) that still lacks
     its runner (BACKFILL). Every set `mw-plugin-test` still carries a version tag for is a
     candidate, not only the newest — the image job needs that tag, so a version only the portal
     still carries is not one:
     two sets that both arrive between two ticks (A, then B, so only B is ever the newest) would
     otherwise leave A without a runner forever, and a build-stable hand-over whose main-passed
     ceiling is A would fail on the missing `mw-build-host:A`.

THE BOUNDS. One runner image per tick (the `image` job builds exactly the one set named here; a tick
is 15 minutes). The backfill window is the retained sets NOT OLDER than the oldest set
`mw-build-host` still carries — a set older than every runner predates the runner lane, or its
runner aged out with the registry's retention, and is not rebuilt — and at most the
`BACKFILL_WINDOW` newest of them. A registry with no runner at all backfills nothing: only the
newest armed and the newest promoted set get one. A ceiling outside the window still gets its runner
— `build-host-stable.yml` builds it on demand before it hands the ceiling over.

THE RUNNER FOLLOWS DEPLOY'S MAIN (owner: "always latest everything is installed"). A set's runner is
built from TWO sources: the platform at the set's commit, and THIS repository's runner inputs
(`RUNNER_INPUTS`: `build-run.py`, `deploy/build-host/`, `deploy/helm/`). Keyed by the set alone, a
runner was built once and never again, so a Deploy change to the runner reached the host only when
the platform moved. A runner is therefore keyed by (set, runner revision):
`mw-build-host:<version>-r<rev>`, where `rev` is the ancestor count of the newest commit that touched
the runner inputs (`runner-key`) — monotone along `main`, unchanged by commits that do not touch
them. The plain `mw-build-host:<version>` tag is still written once (the first runner of the set),
for the lanes that hand over a version's ONE runner (build-host-stable.yml, the versioned
deploy-test-switch). A set that has keyed runners but NO plain tag (its retag failed after the keyed
push) still LACKS its runner for discovery, which names it again with its first runner
(`need_first_runner`), so the plain tag is repaired from the set's first runner (Deploy#62). `discover` adds a third reason to build, between the first two: the newest armed
set HAS a runner but none at Deploy main's current `rev` — a REFRESH. The hand-over sends one set per
platform major, so with `--majors` (the majors `.github/build-hosts.json` declares) the first reason and
the refresh hold for EACH major's newest armed set, the newest overall first: read for the newest alone,
a runner change reached the other line only when that line next armed a set (Deploy#671). The hand-over then sends the
set's highest-`rev` runner and names its older ones as superseded (`runner-choice`; the newest
MAX_SUPERSEDED of them, the receiver's bound — Deploy#60), read from the set's COMPLETE tag listing
(`acr-data-plane.py set-runners`), and the
receiver takes a runner for the SAME set only when it supersedes the runner held — so a re-run of an
old hand-over can never move the host's runner backwards (MeshWeaver.Plugins `BuildHostUpdates`).

The registry is the record: what a registry listing cannot place (a NEWEST version tag with no
staging tag, or naming two commits) is a Refusal, never a guess. An OLDER set it cannot place is
skipped from the backfill and named in `why` — one unreadable old manifest must not stop the newest
set from getting its runner.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

EVENT_TYPE = "platform-set-sealed"
SCHEMA = 1
SHA = re.compile(r"^[0-9a-f]{40}$")
VERSION = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?$")
URL = re.compile(r"^https://[^\s\"'`$\\]+$")
PLATFORM_RUNS = "https://github.com/Systemorph/MeshWeaver/actions/runs/"
# The platform's set names, read exactly as its `arm-promoted-set.py` `run_number_of` reads them
# (the run ordinal orders sets): `<x.y.z>[-pre]-ci.<run>` before line 3.1, the plain
# `<major>.<minor>.<run>` from 3.1 on (policy `platform-semver-versioning`). A zero patch is a floor
# or a release, never a CD run.
LEGACY_SET = re.compile(r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?[.-]ci\.(\d+)$")
SEMVER_SET = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
SEMVER_ERA_START = (3, 1)
STAGING_TAG = re.compile(r"^staging-([0-9a-f]{7})-([0-9]+)$")
# The backfill considers at most this many of the newest retained sets (see THE BOUNDS above). A
# ceiling older than that is built on demand by build-host-stable.yml.
BACKFILL_WINDOW = 60
# What of THIS repository a runner image is built from (deploy/build-host/Dockerfile copies exactly
# these: the runner, the prepared-cluster script, the Dockerfile itself, and the portal chart handed
# to stages as MW_DEPLOY_SOURCE). A commit touching none of them builds byte-identical runners.
RUNNER_INPUTS = (".github/scripts/build-run.py", "deploy/build-host", "deploy/helm")
# `<set version>-r<rev>`: a runner keyed by its set AND its runner revision. The plain `<version>`
# tag is revision 0 (the runner written before the key existed, or the set's first one).
RUNNER_REV_TAG = re.compile(r"^(.+)-r([1-9][0-9]{0,8})$")
DIGEST = re.compile(r"^sha256:[0-9a-f]{64}$")
# The receiver's bound on a hand-over's superseded list (MeshWeaver.Plugins BuildHostUpdates.MaxSupersededRunners,
# build-host-announcement.py MAX_SUPERSEDED). `runner_choice` names at most this many — the NEWEST older runners,
# by revision — so a set armed across more runner revisions still hands over (MeshWeaver.Deploy#60).
MAX_SUPERSEDED = 64


class Refusal(Exception):
    pass


def _sha(v: object, field: str, allow_empty: bool) -> str:
    s = "" if v is None else str(v).strip()
    if not s and allow_empty:
        return ""
    if not SHA.fullmatch(s):
        raise Refusal(f"{field} must be a full 40-hex commit sha, got {s!r}")
    return s


def _version(v: object, field: str) -> str:
    s = "" if v is None else str(v).strip()
    if s and not VERSION.fullmatch(s):
        raise Refusal(f"{field} must be a platform version (x.y.z[-pre]) or empty, got {s!r}")
    return s


def _bool(v: object, field: str) -> bool:
    if isinstance(v, bool):
        return v
    s = "" if v is None else str(v).strip().lower()
    if s in ("true", "false"):
        return s == "true"
    raise Refusal(f"{field} must be true or false, got {v!r}")


def read_payload(p: object) -> dict:
    """The validated hand-over. Raises Refusal naming the first field that is wrong."""
    if not isinstance(p, dict):
        raise Refusal("client_payload is not an object")
    if p.get("schema") != SCHEMA:
        raise Refusal(f"client_payload.schema must be {SCHEMA}, got {p.get('schema')!r} — "
                      "the sender and this reader disagree on the contract; change both together")
    run = p.get("run") if isinstance(p.get("run"), dict) else None
    st = p.get("set") if isinstance(p.get("set"), dict) else None
    armed = p.get("armed") if isinstance(p.get("armed"), dict) else None
    if run is None or st is None or armed is None:
        raise Refusal("client_payload must carry the objects run, set and armed")
    url = str(run.get("url") or "").strip()
    if not URL.fullmatch(url):
        raise Refusal(f"run.url must be an https URL, got {url!r}")
    out = {"run_url": url, "run_core_sha": _sha(run.get("coreSha"), "run.coreSha", False)}
    out["set_version"] = _version(st.get("version"), "set.version")
    out["set_core_sha"] = _sha(st.get("coreSha"), "set.coreSha", True)
    if bool(out["set_version"]) != bool(out["set_core_sha"]):
        raise Refusal("set.version and set.coreSha are both present or both empty — a version without "
                      "its commit (or a commit without its version) names no set")
    is_armed = _bool(armed.get("armed"), "armed.armed")
    out["armed"] = "true" if is_armed else "false"
    out["armed_version"] = _version(armed.get("version"), "armed.version")
    out["armed_core_sha"] = _sha(armed.get("coreSha"), "armed.coreSha", True)
    out["armed_plugins_sha"] = _sha(armed.get("pluginsSha"), "armed.pluginsSha", True)
    if is_armed and not (out["armed_version"] and out["armed_core_sha"] and out["armed_plugins_sha"]):
        raise Refusal("armed.armed is true but armed.version / coreSha / pluginsSha are not all present")
    if not is_armed and (out["armed_version"] or out["armed_core_sha"] or out["armed_plugins_sha"]):
        raise Refusal("armed.armed is false but the payload names an armed set — contradictory")
    # The core commits the workflow proves are on the platform's main (plugins_sha is a
    # MeshWeaver.Plugins commit the receiver records; it is not a platform commit).
    shas = [out["run_core_sha"], out["set_core_sha"], out["armed_core_sha"]]
    out["shas"] = " ".join(dict.fromkeys(s for s in shas if s))
    return out


def read_event(event: dict, event_name: str) -> dict:
    if event_name == "repository_dispatch":
        action = event.get("action")
        if action != EVENT_TYPE:
            raise Refusal(f"repository_dispatch of type {action!r} — this workflow reads only {EVENT_TYPE!r}")
        return read_payload(event.get("client_payload"))
    if event_name == "workflow_dispatch":
        i = event.get("inputs") or {}
        return read_payload({
            "schema": SCHEMA,
            "run": {"url": i.get("run_url"), "coreSha": i.get("run_core_sha")},
            "set": {"version": i.get("set_version"), "coreSha": i.get("set_core_sha")},
            # A person re-running a hand-over names no arming: the hand-over reads the newest
            # armed set from the registry, as it always does, and records no commits for it.
            "armed": {"armed": False},
        })
    raise Refusal(f"event {event_name!r} carries no hand-over (only repository_dispatch / workflow_dispatch do)")


def run_number_of(tag: str) -> int | None:
    """The CD run ordinal a set name carries, or None when the tag names no CD set."""
    m = LEGACY_SET.match(tag or "")
    if m:
        return int(m.group(1))
    m = SEMVER_SET.match(tag or "")
    if m and (int(m.group(1)), int(m.group(2))) >= SEMVER_ERA_START and int(m.group(3)) > 0:
        return int(m.group(3))
    return None


def _rows(manifests: object, what: str) -> list[list[str]]:
    if not isinstance(manifests, list):
        raise Refusal(f"the {what} manifest metadata is not a JSON list")
    out = []
    for row in manifests:
        tags = row.get("tags") if isinstance(row, dict) else None
        if isinstance(tags, list):
            out.append([str(t) for t in tags])
    return out


def _place(version: str, tags: list[str], what: str) -> dict:
    """{version, core7, run_id} of `version` from the staging tags on ITS manifest, or a Refusal."""
    staging = [m for t in tags if (m := STAGING_TAG.match(t))]
    cores = {m.group(1) for m in staging}
    if len(cores) != 1:
        raise Refusal(f"{what} {version} names {len(cores)} platform commits through its staging tags "
                      f"({tags}) — cannot say which commit the set is")
    run_id = max(int(m.group(2)) for m in staging)
    return {"version": version, "core7": next(iter(cores)), "run_id": str(run_id)}


def retained_sets(manifests: object, what: str) -> tuple[dict[str, dict], dict[str, str]]:
    """Every set a repository's manifests still carry a version tag for: ({version: {version, core7,
    run_id}}, {version: why it cannot be placed}). Nothing here is a Refusal per set — the caller
    decides whether an unplaceable set matters (the NEWEST one does; an older one is skipped)."""
    placed: dict[str, dict] = {}
    unplaced: dict[str, str] = {}
    for tags in _rows(manifests, what):
        for t in tags:
            if run_number_of(t) is None:
                continue
            try:
                placed[t] = _place(t, tags, what)
            except Refusal as e:
                unplaced[t] = str(e)
    return placed, unplaced


def newest_set(manifests: object, what: str) -> dict | None:
    """{version, core7, run_id} of the newest set a repository's manifests carry a version tag for,
    or None when none carries one. The commit and the run come from the SAME manifest's
    `staging-<core7>-<run id>` tag; a manifest that names no commit, or two, is a Refusal."""
    best: tuple[int, str, list[str]] | None = None
    for tags in _rows(manifests, what):
        for t in tags:
            n = run_number_of(t)
            if n is not None and (best is None or n > best[0]):
                best = (n, t, tags)
    if best is None:
        return None
    return _place(best[1], best[2], what)


def runner_tag(version: str, rev: int) -> str:
    """The tag of `version`'s runner at runner revision `rev`. Pure."""
    if run_number_of(version) is None:
        raise Refusal(f"{version!r} is no set version — refusing to name a runner for it")
    if rev < 1:
        raise Refusal(f"runner revision must be positive, got {rev}")
    return f"{version}-r{rev}"


def parse_runner_tag(tag: str) -> tuple[str, int] | None:
    """(set version, runner revision) a `mw-build-host` tag names — the plain `<version>` is revision 0 —
    or None for a tag that names no set's runner (a commit, `main`, …). Pure."""
    if run_number_of(tag) is not None:
        return tag, 0
    m = RUNNER_REV_TAG.match(tag or "")
    if m and run_number_of(m.group(1)) is not None:
        return m.group(1), int(m.group(2))
    return None


def runner_revisions(runner: object) -> dict[str, dict[int, str]]:
    """{set version: {runner revision: digest}} from the `mw-build-host` manifest metadata. A row with no
    digest still counts as a runner that EXISTS (its digest reads as ""). Pure."""
    out: dict[str, dict[int, str]] = {}
    for row in runner if isinstance(runner, list) else []:
        if not isinstance(row, dict) or not isinstance(row.get("tags"), list):
            continue
        digest = str(row.get("digest") or "")
        for t in row["tags"]:
            parsed = parse_runner_tag(str(t))
            if parsed is not None:
                out.setdefault(parsed[0], {})[parsed[1]] = digest
    return out


def runner_choice(runner: object, version: str) -> dict:
    """What the hand-over sends for set `version`: its HIGHEST-revision runner, and every older runner of
    the set (a different digest) named as superseded — so the receiver can tell a newer runner of the same
    set from a re-sent older one. An empty `runner_digest` when the set has no runner at all. Pure."""
    if not isinstance(runner, list):
        raise Refusal("the mw-build-host manifest metadata is not a JSON list")
    revs = runner_revisions(runner).get(version, {})
    if not revs:
        return {"runner_tag": "", "runner_digest": "", "runner_rev": "", "superseded": ""}
    top = max(revs)
    digest = revs[top]
    if not DIGEST.fullmatch(digest):
        raise Refusal(f"mw-build-host revision {top} of {version} carries no readable digest ({digest!r})")
    # The NEWEST older runners, by revision, at most MAX_SUPERSEDED of them (Deploy#60): a list the receiver
    # refuses made EVERY hand-over tick red until a newer set was armed. A host still holding a runner older
    # than the newest MAX_SUPERSEDED is refused the refresh by the receiver, and takes the next set's runner.
    older: list[str] = []
    for r in sorted(revs, reverse=True):
        d = revs[r]
        if r >= top or d == digest or d in older:
            continue
        if len(older) == MAX_SUPERSEDED:
            break
        if not DIGEST.fullmatch(d):
            raise Refusal(f"an older runner of {version} carries no readable digest ({d!r}) — refusing to "
                          "hand over a runner whose predecessors cannot all be named")
        older.append(d)
    return {"runner_tag": version if top == 0 else runner_tag(version, top), "runner_digest": digest,
            "runner_rev": str(top), "superseded": " ".join(sorted(older))}


def _git(repo: Path, *args: str) -> str:
    r = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise Refusal(f"git {' '.join(args)} failed in {repo}: {r.stderr.strip() or r.stdout.strip()}")
    return r.stdout.strip()


def runner_key(repo: Path) -> dict:
    """{inputs_commit, runner_rev} of the checkout at `repo`: the newest FIRST-PARENT commit (from HEAD)
    whose change against its first parent touched `RUNNER_INPUTS`, and its ancestor count. 🚨 First
    parent only: a plain path-limited `git log` simplifies a merge that is TREESAME to its feature-branch
    parent onto that parent, and a feature commit's ancestor count can equal (or trail) a revision main
    already published — different inputs would then reuse an old revision and never be built. Along
    main's first-parent chain every later commit has strictly more ancestors, so the revision is
    monotone. 🚨 A SHALLOW checkout is refused: its ancestor count is the clone depth, not the history,
    and would tag a runner with a revision that means nothing."""
    if _git(repo, "rev-parse", "--is-shallow-repository") != "false":
        raise Refusal(f"{repo} is a shallow clone — the runner revision is an ancestor count and needs the "
                      "full history (actions/checkout fetch-depth: 0)")
    commit = _git(repo, "log", "-1", "--first-parent", "--format=%H", "HEAD", "--", *RUNNER_INPUTS)
    if not SHA.fullmatch(commit):
        raise Refusal(f"no commit in {repo} touches the runner inputs {list(RUNNER_INPUTS)} — not this repository?")
    return {"inputs_commit": commit, "runner_rev": str(int(_git(repo, "rev-list", "--count", commit)))}


def set_major(version: str) -> int:
    """The platform major a set name carries (`3.1.13192` → 3). Pure."""
    return int(version.split(".", 1)[0])


def discover(tester: object, portal: object, runner: object, runner_rev: int | None = None,
             majors: list[int] | None = None) -> dict:
    """The newest PROMOTED set (mw-plugin-test's newest version tag) and the ONE set this tick builds a
    runner for: a LINE HEAD (the newest ARMED set, memex-portal-ai's, overall and of each platform major
    in `majors`) that lacks any runner, else — given Deploy main's `runner_rev` — a line head whose
    runners all predate that revision (a REFRESH: THE RUNNER FOLLOWS DEPLOY'S MAIN), the newest head
    first in both, else the OLDEST retained set in the backfill window
    that lacks one (module docstring, DISCOVERY and THE BOUNDS). A tester repository with no version tag at all is a Refusal: a registry that
    never promoted anything is not 'nothing to do', it is a reading that went wrong."""
    promoted = newest_set(tester, "mw-plugin-test")
    if promoted is None:
        raise Refusal("mw-plugin-test carries no set version tag at all — refusing to read that as "
                      "'nothing was promoted'")
    armed = newest_set(portal, "memex-portal-ai")
    _rows(runner, "mw-build-host")  # a listing that is not a list is refused, as before
    revisions = runner_revisions(runner)
    # A set HAS a runner when any revision of it exists — the plain tag or a keyed one.
    runners = set(revisions)

    # Every retained PROMOTED set, placed by its own mw-plugin-test manifest: the image job builds a
    # runner only for a set whose `mw-plugin-test:<version>` exists, so a version only the portal
    # still carries (its tester tag aged out) is no backfill candidate — selecting it would fail the
    # image job on every tick and stall the backfill behind it. The portal's placement is a CHECK: a
    # version both repositories carry must name the same commit in both, or it is unplaceable, never
    # a coin toss.
    sets, unplaced = retained_sets(tester, "mw-plugin-test")
    portal_sets, portal_unplaced = retained_sets(portal, "memex-portal-ai")
    for v, why in portal_unplaced.items():
        if v in sets:
            unplaced.setdefault(v, why)
    for v, cand in portal_sets.items():
        mine = sets.get(v)
        if mine is not None and mine["core7"] != cand["core7"]:
            unplaced[v] = (f"{v} is commit {mine['core7']} in mw-plugin-test but {cand['core7']} in "
                           "memex-portal-ai — cannot say which commit the set is")
    # The newest two are what discovery always guaranteed. One of them unplaceable is a Refusal —
    # never a runner built from whichever repository's commit happened to be read last.
    for c in (promoted, armed):
        if c is not None and c["version"] in unplaced:
            raise Refusal(f"the newest set {c['version']} is unplaceable: {unplaced[c['version']]}")
    for v in unplaced:
        sets.pop(v, None)
    sets[promoted["version"]] = promoted
    if armed is not None:
        sets[armed["version"]] = armed

    runner_ordinals = [n for t in runners if (n := run_number_of(t)) is not None]
    floor = min(runner_ordinals) if runner_ordinals else None
    ordered = sorted(sets.values(), key=lambda c: run_number_of(c["version"]) or 0)
    if floor is None:
        # No runner anywhere: nothing to backfill against — the newest armed and promoted sets only.
        window = [c for c in ordered if c["version"] in {promoted["version"], (armed or {}).get("version")}]
    else:
        window = [c for c in ordered if (run_number_of(c["version"]) or 0) >= floor][-BACKFILL_WINDOW:]
        for c in (promoted, armed):  # the newest two are never outside the window
            if c is not None and c not in window:
                window.append(c)
        window.sort(key=lambda c: run_number_of(c["version"]) or 0)
    # A set LACKS its runner when it has none at all — or when it has keyed runners but no plain
    # `<version>` tag (revision 0): the compatibility retag after the keyed push failed (Deploy#62), and
    # version-only consumers (build-host-stable.yml, the versioned deploy-test-switch) can never resolve it.
    # Without this the keyed runner made the set look complete and no tick ever retried the retag.
    missing = [c for c in window if c["version"] not in runners or 0 not in revisions[c["version"]]]

    # THE LINE HEADS: the newest armed set overall, then each declared major's own newest armed set — the
    # hand-over sends one set per major, so each of those runners must follow Deploy's main, not only the
    # newest line's (Deploy#671). The newest overall comes first, then by age: one runner per tick, so a
    # change reaches the lines on consecutive ticks. A head that is not buildable (no longer in
    # mw-plugin-test, or unplaceable) is NAMED and passed over: a quiet line must not stop the others, and
    # an older set of that line is not what the hand-over sends.
    heads = [armed] if armed is not None else []
    headless: list[str] = []
    armed_names = sorted({*portal_sets, *portal_unplaced}, key=lambda v: run_number_of(v) or 0, reverse=True)
    for version in armed_names:
        major = set_major(version)
        if major not in (majors or []) or any(set_major(v) == major for v in [h["version"] for h in heads] + headless):
            continue
        if version in sets:
            heads.append(sets[version])
        else:
            headless.append(version)

    def head(c: dict) -> str:
        return "the newest armed set" if c is armed else f"line {set_major(c['version'])}'s newest armed set"

    need, why, refresh = None, "", False
    unbuilt = [c for c in heads if c["version"] not in runners]
    stale = [c for c in heads if c["version"] in runners and runner_rev is not None
             and max(revisions[c["version"]]) < runner_rev]
    if unbuilt:
        need = unbuilt[0]
        why = f"{head(need)} {need['version']} has no mw-build-host image yet"
    elif stale:
        need, refresh = stale[0], True
        why = (f"runner refresh: {head(need)} {need['version']} has runners up to revision "
               f"{max(revisions[need['version']])}, Deploy main's runner inputs are revision {runner_rev} — "
               f"build mw-build-host:{runner_tag(need['version'], runner_rev)}")
        if len(stale) > 1:
            why += f" ({', '.join(c['version'] for c in stale[1:])} on the next tick(s))"
    elif missing:
        need = missing[0]
        label = "newest promoted" if need is promoted else "retained"
        if need["version"] in runners:
            why = (f"compatibility-tag repair: the oldest {label} set {need['version']} has keyed runners but no "
                   f"mw-build-host:{need['version']} — retag it from its FIRST runner "
                   f"{runner_tag(need['version'], min(revisions[need['version']]))}; {len(missing)} set(s) in the window still lack one")
        else:
            why = (f"the oldest {label} set without a runner is {need['version']} — "
                   f"backfill, {len(missing)} set(s) in the window still lack one")
    else:
        why = (f"every runner is there: newest promoted {promoted['version']}, newest armed "
               f"{armed['version'] if armed else '(none)'}, {len(window)} retained set(s) in the "
               f"backfill window — nothing to build")
    skipped = sorted(v for v in unplaced if floor is None or (run_number_of(v) or 0) >= floor)
    if skipped:
        why += f" (not backfilled, unplaceable: {', '.join(skipped)})"
    if headless:
        why += (f" (runner not refreshed for {', '.join(headless)}: the newest armed set of its line, but "
                "not buildable — its mw-plugin-test tag is gone or cannot be placed)")
    out = {f"promoted_{k}": v for k, v in promoted.items()}
    out.update({f"need_{k}": (need or {}).get(k, "") for k in ("version", "core7", "run_id")})
    out["backlog"] = str(len(missing))
    out["refresh"] = "true" if refresh else "false"
    # The set's FIRST runner (lowest revision), which the plain `<version>` tag names when it is (re)written —
    # empty when the set has no runner yet (then the run's own keyed tag is the first).
    nrevs = revisions.get((need or {}).get("version", ""), {})
    out["need_first_runner"] = (runner_tag(need["version"], min(nrevs)) if nrevs and min(nrevs) > 0 else "")
    out["why"] = why
    return out


def claim(run_url: str, run_core_sha: str, set_version: str, set_core_sha: str) -> dict:
    """A hand-over this repository discovered itself, read through the SAME contract as a received
    one. It names no arming: the hand-over reads the newest armed set from the registry, as it
    always does."""
    return read_payload({"schema": SCHEMA, "run": {"url": run_url, "coreSha": run_core_sha},
                         "set": {"version": set_version, "coreSha": set_core_sha},
                         "armed": {"armed": False}})


# The platform resolver's refusal for a freeze on a run that exists but is not sealed (core
# `resolve-platform.py`, `choose`: "the freeze names main-cd #N (core …), which is not a sealed set").
NOT_SEALED = "which is not a sealed set"


def seal_gate(version: str, exit_code: int, output: str) -> dict:
    """Whether the newest ARMED set may be handed to `build-latest`: only once the platform's own
    resolver calls it SEALED, read by `resolve-platform.py --no-registry --freeze <version>` — the
    exact reading every MeshWeaver.Plugins run makes of the `latest` channel's set (its freeze path:
    that set, sealed, or RED). Pure.

    WHY. Arming does not wait for the platform bake or `verify-images` (core `main-cd.yml`: `arm`
    needs `promote` and the ladder), so the newest armed set can be one the resolver does not call
    sealed — still sealing, or a bake that failed. Handed over, the channel would name a set every
    Plugins run then refuses. So the hand-over HOLDS: the receiver never moves a channel backwards,
    and build-latest keeps its previous sealed set until this one seals (a later tick re-reads).

      * exit 0 and `set=<version>` printed       → send
      * exit ≠ 0 and the resolver's NOT-SEALED refusal → hold, said (a later tick re-reads it)
      * anything else (no answer, another set, another refusal) → Refusal: "could not read" is
        never "sealed", and never a silent hold either."""
    version = _version(version, "--version")
    lines = output.splitlines()
    if exit_code == 0:
        if f"set={version}" in lines:
            return {"send": "true", "why": f"{version} is sealed (core's resolver, --freeze) — handed to build-latest"}
        named = next((ln[4:] for ln in lines if ln.startswith("set=")), "")
        raise Refusal(f"the resolver answered for {version} but named set {named or 'none'} — not this set's seal")
    if any(NOT_SEALED in ln for ln in lines):
        return {"send": "false",
                "why": f"{version} is armed but not sealed yet (core's resolver: not a sealed set) — build-latest "
                       "keeps its previous sealed set; a later tick hands this one over once it seals"}
    tail = " | ".join(ln.strip() for ln in lines[-3:] if ln.strip())[:400]
    raise Refusal(f"the resolver could not say whether {version} is sealed (exit {exit_code}): {tail or 'no output'}")


RECEIPT_LINE = re.compile(r"(?:^|\s)bake published:\s+(.*)$")
# What the run's "Resolve the target commit" job prints the moment it derives the staging tag
# (main-cd.yml: `echo "Target: $sha ($short), entered via …"`) — the image build's own provenance.
TARGET_LINE = re.compile(r"(?:^|\s)Target: ([0-9a-f]{40}) \(([0-9a-f]{7})\), entered via ")


def core_sha(core7: str, run_id: str, version: str, provenance_log: str) -> dict:
    """The FULL platform commit of a set, from the provenance its build RECORDED (Deploy#136).

    A set's manifest names its commit by seven characters (`staging-<core7>-<run id>`), and seven
    characters are NOT a name: GitHub's commits API answers 422 "No commit found" for an AMBIGUOUS
    abbreviation exactly as for an absent one (measured: `0a2e7e9` prefixes two commits of the
    platform repository, so set 3.1.12386 failed discovery on every tick and the lane stayed red).

    Nor is the CD run's `head_sha` the set's commit: `main-cd.yml` targets the newest commit CI has
    vouched for, which need not be the one that triggered the run. Two records name the commit the
    build actually took, and either suffices:

    * the image build's own line in the run the staging tag names — `Target: <40 hex> (<core7>),
      entered via …`, printed by the job that derived that very tag;
    * a bake RECEIPT for the set's release — `bake published: … source-sha=<40 hex> …
      release=<version>` (core Doc/Architecture/BakePublicationReceipt), from that run or from a
      later bake-only reconcile that repaired its bake under the same release.

    Every record read must name the SAME commit, and it must start with `core7`, which stays the
    check. No record, two different commits, or a prefix mismatch is a refusal — red, never a guess.
    A receipt for ANOTHER release is not this set's and is ignored.
    """
    if not re.fullmatch(r"[0-9a-f]{7}", core7 or ""):
        raise Refusal(f"core7 {core7!r} is not seven hex characters")
    if not re.fullmatch(r"[0-9]+", run_id or ""):
        raise Refusal(f"run id {run_id!r} is not a number")
    version = _version(version, "--version")
    shas: dict[str, str] = {}
    for line in provenance_log.splitlines():
        # The steps' scripts are echoed into the log (`[36;1m…`, with their variables) — never a record.
        if "[36;1m" in line or "$" in line:
            continue
        if (t := TARGET_LINE.search(line)) is not None:
            if not t.group(1).startswith(t.group(2)):
                raise Refusal(f"CD run {run_id}'s target line names {t.group(1)} as {t.group(2)}")
            shas.setdefault(t.group(1), "the image build's target line")
            continue
        m = RECEIPT_LINE.search(line)
        if not m:
            continue
        fields = dict(f.split("=", 1) for f in m.group(1).split() if "=" in f)
        if fields.get("release") != version:
            continue
        shas.setdefault(_sha(fields.get("source-sha"), f"source-sha of a receipt for {version}", allow_empty=False),
                        f"a bake receipt for {version}")
    if not shas:
        raise Refusal(f"neither CD run {run_id}'s target line nor any bake receipt for release {version} "
                      "was found — the set's source commit is not recorded")
    if len(shas) > 1:
        raise Refusal(f"set {version}'s records name {len(shas)} different commits: "
                      + ", ".join(f"{k} ({v})" for k, v in sorted(shas.items())))
    head = next(iter(shas))
    if not head.startswith(core7):
        raise Refusal(f"set {version}'s {shas[head]} records {head}, not the commit {core7} its staging tag names")
    return {"core_sha": head}


def _self_test() -> int:
    a, b, c = "a" * 40, "b" * 40, "c" * 40
    good = {"schema": 1, "run": {"url": "https://github.com/o/r/actions/runs/1", "coreSha": a},
            "set": {"version": "3.1.10412", "coreSha": a},
            "armed": {"armed": True, "version": "3.1.10400", "coreSha": b, "pluginsSha": c}}
    fails = []

    def check(name, fn, want):
        try:
            got = fn()
            ok = False if want is REFUSED else want(got)
        except Refusal as e:
            got, ok = f"Refusal: {e}", want is REFUSED
        except Exception as e:  # a crash is never a refusal
            got, ok = f"{type(e).__name__}: {e}", False
        if not ok:
            fails.append(f"{name}: {got}")

    REFUSED = object()

    def refuse(p):
        return lambda: read_payload(p)

    def mod(**kw):
        p = json.loads(json.dumps(good))
        for k, v in kw.items():
            sect, _, field = k.partition("__")
            if field:
                p[sect][field] = v
            else:
                p[sect] = v
        return p

    check("a good payload reads", lambda: read_payload(good),
          lambda o: o["set_version"] == "3.1.10412" and o["armed"] == "true" and o["shas"] == f"{a} {b}")
    check("an empty set is a statement", lambda: read_payload(mod(set__version="", set__coreSha="")),
          lambda o: o["set_version"] == "" and o["set_core_sha"] == "")
    check("not armed reads", lambda: read_payload(mod(armed={"armed": False})),
          lambda o: o["armed"] == "false" and o["armed_version"] == "")
    check("armed as the string 'true' reads", lambda: read_payload(mod(armed__armed="true")),
          lambda o: o["armed"] == "true")
    for name, p in [
        ("a wrong schema", mod(schema=2)),
        ("a missing run", {k: v for k, v in good.items() if k != "run"}),
        ("a short run sha", mod(run__coreSha="abc1234")),
        ("an http run url", mod(run__url="http://github.com/x")),
        ("a url with a shell metacharacter", mod(run__url="https://x/$(id)")),
        ("a version that is not a version", mod(set__version="latest")),
        ("a version without its commit", mod(set__coreSha="")),
        ("a commit without its version", mod(set__version="")),
        ("armed without its commits", mod(armed__pluginsSha="")),
        ("not armed but naming a set", mod(armed__armed=False)),
        ("armed that is not a boolean", mod(armed={"armed": "yes"})),
        ("an upper-case sha", mod(set__coreSha="A" * 40)),
    ]:
        check(f"refuses {name}", refuse(p), REFUSED)
    check("refuses another dispatch type",
          lambda: read_event({"action": "something-else", "client_payload": good}, "repository_dispatch"), REFUSED)
    check("reads its own dispatch type",
          lambda: read_event({"action": EVENT_TYPE, "client_payload": good}, "repository_dispatch"),
          lambda o: o["run_core_sha"] == a)
    check("a workflow_dispatch reads, never armed",
          lambda: read_event({"inputs": {"run_url": "https://github.com/o/r/actions/runs/2", "run_core_sha": a,
                                         "set_version": "3.1.1", "set_core_sha": a}}, "workflow_dispatch"),
          lambda o: o["armed"] == "false" and o["set_version"] == "3.1.1")
    check("refuses a push event", lambda: read_event({}, "push"), REFUSED)
    check("refuses a schedule event (a schedule DISCOVERS, it carries nothing)",
          lambda: read_event({}, "schedule"), REFUSED)

    # ── discovery: the pull from the registry ──
    tester = [{"tags": ["staging-aaaaaaa-901", "3.1.10412", "aaaaaaa", "main"]},
              {"tags": ["staging-bbbbbbb-800", "3.1.10400", "bbbbbbb"]},
              {"tags": ["staging-ccccccc-700", "3.0.0-ci.9000"]}]
    portal = [{"tags": ["staging-bbbbbbb-800", "3.1.10400", "arm-complete-3.1.10400"]},
              {"tags": ["staging-aaaaaaa-901", "aaaaaaa"]}]
    check("run ordinals: semver patch from 3.1, ci.<n> before, never a floor or a sha",
          lambda: [run_number_of(t) for t in ("3.1.10412", "3.0.0-ci.9000", "3.1.0", "3.0.5", "aaaaaaa", "main")],
          lambda o: o == [10412, 9000, None, None, None, None])
    check("the newest promoted set, its commit and run",
          lambda: newest_set(tester, "t"),
          lambda o: o == {"version": "3.1.10412", "core7": "aaaaaaa", "run_id": "901"})
    check("the armed set lacking a runner comes FIRST",
          lambda: discover(tester, portal, []),
          lambda o: o["need_version"] == "3.1.10400" and o["need_core7"] == "bbbbbbb"
          and o["promoted_version"] == "3.1.10412")
    check("then the promoted set lacking one",
          lambda: discover(tester, portal, [{"tags": ["3.1.10400"]}]),
          lambda o: o["need_version"] == "3.1.10412" and o["need_run_id"] == "901")
    check("every runner there: nothing to build, said so",
          lambda: discover(tester, portal, [{"tags": ["3.1.10400"]}, {"tags": ["3.1.10412"]}]),
          lambda o: o["need_version"] == "" and "nothing to build" in o["why"])
    check("nothing armed yet: the promoted set still gets its runner",
          lambda: discover(tester, [], []), lambda o: o["need_version"] == "3.1.10412")
    check("refuses a tester that never promoted anything",
          lambda: discover([{"tags": ["main"]}], portal, []), REFUSED)
    check("refuses a newest set with no staging tag",
          lambda: newest_set([{"tags": ["3.1.10412", "aaaaaaa"]}], "t"), REFUSED)
    check("refuses a newest set naming two commits",
          lambda: newest_set([{"tags": ["3.1.10412", "staging-aaaaaaa-1", "staging-bbbbbbb-2"]}], "t"), REFUSED)
    check("refuses metadata that is not a list", lambda: discover({}, portal, []), REFUSED)

    # ── backfill: every retained set gets its runner, not only the newest ──
    # THE REGRESSION (core #7196 review): two sets arrive between two ticks — A, then B — so both
    # the newest armed and the newest promoted set jump from Z straight to B. B gets its runner on
    # the first tick; A must get one on the next, or a build-stable hand-over whose main-passed
    # ceiling is A fails on the missing mw-build-host:A.
    z, a_, b_ = "3.1.10390", "3.1.10400", "3.1.10412"
    two_tester = [{"tags": ["staging-bbbbbbb-902", b_]}, {"tags": ["staging-aaaaaaa-901", a_]},
                  {"tags": ["staging-ccccccc-900", z]}]
    two_portal = [{"tags": ["staging-bbbbbbb-902", b_]}, {"tags": ["staging-aaaaaaa-901", a_]},
                  {"tags": ["staging-ccccccc-900", z]}]
    check("two sets arriving between ticks: the first tick builds the newest armed set B",
          lambda: discover(two_tester, two_portal, [{"tags": [z]}]),
          lambda o: o["need_version"] == b_ and o["need_run_id"] == "902" and o["backlog"] == "2")
    check("two sets arriving between ticks: A still gets its runner on the next tick",
          lambda: discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == a_ and o["need_core7"] == "aaaaaaa" and o["need_run_id"] == "901"
          and o["backlog"] == "1" and "backfill" in o["why"])
    check("two sets arriving between ticks: then nothing is left to build",
          lambda: discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [b_]}, {"tags": [a_]}]),
          lambda o: o["need_version"] == "" and o["backlog"] == "0" and "nothing to build" in o["why"])
    check("the same, promoted only (nothing armed): A after B, oldest first",
          lambda: discover(two_tester, [], [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == a_)
    check("backfill builds the OLDEST missing set first",
          lambda: discover(two_tester, two_portal[:1], [{"tags": [z]}]),
          lambda o: o["need_version"] == b_)  # the newest ARMED still comes first …
    check("… and with the armed set's runner there, the oldest missing retained set is next",
          lambda: discover([{"tags": ["staging-ddddddd-903", "3.1.10420"]}] + two_tester, two_portal[:1],
                           [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == a_ and o["backlog"] == "2")
    check("a set OLDER than every runner is not backfilled (it predates the runner lane)",
          lambda: discover(two_tester, two_portal, [{"tags": [a_]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == "" and o["backlog"] == "0")
    check("a registry with no runner at all backfills nothing older than the newest two",
          lambda: discover(two_tester, two_portal[1:], []),
          lambda o: o["need_version"] == a_ and o["backlog"] == "2")
    many = [{"tags": [f"staging-eeeeeee-{1000 + i}", f"3.1.{11000 + i}"]} for i in range(BACKFILL_WINDOW + 20)]
    check(f"the backfill window is the {BACKFILL_WINDOW} newest retained sets",
          lambda: discover(many, [], [{"tags": ["3.1.10000"]}]),
          lambda o: o["need_version"] == f"3.1.{11000 + 20}" and o["backlog"] == str(BACKFILL_WINDOW))
    check("an unplaceable OLDER set is skipped and named, never a refusal of the tick",
          lambda: discover([two_tester[0], {"tags": [a_, "aaaaaaa"]}, two_tester[2]], [],
                           [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == "" and a_ in o["why"] and "unplaceable" in o["why"])
    check("a set naming different commits in the two repositories is skipped, never guessed",
          lambda: discover(two_tester, [two_portal[0], {"tags": ["staging-fffffff-901", a_]}, two_portal[2]],
                           [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == "" and a_ in o["why"])
    check("a set only the portal still carries is NOT backfilled (its tester tag aged out; the image job could not build it)",
          lambda: discover([two_tester[0], two_tester[2]], two_portal, [{"tags": [z]}, {"tags": [b_]}]),
          lambda o: o["need_version"] == "" and o["backlog"] == "0")
    check("refuses a NEWEST armed set whose commit differs between the two repositories",
          lambda: discover(two_tester, [{"tags": ["staging-fffffff-902", b_]}] + two_portal[1:], [{"tags": [z]}]),
          REFUSED)
    check("refuses a NEWEST promoted set the portal places on another commit",
          lambda: discover(two_tester, [{"tags": ["staging-fffffff-902", b_, "x"]}], [{"tags": [z]}]),
          REFUSED)
    check("a discovered claim reads through the contract, never armed",
          lambda: claim("https://github.com/o/r/actions/runs/901", a, "3.1.10412", a),
          lambda o: o["set_version"] == "3.1.10412" and o["armed"] == "false" and o["shas"] == a)
    check("a discovered claim with nothing to build reads as an empty set",
          lambda: claim("https://github.com/o/r/actions/runs/901", a, "", ""),
          lambda o: o["set_version"] == "")
    check("a discovered claim with an abbreviated commit is refused",
          lambda: claim("https://github.com/o/r/actions/runs/901", a, "3.1.10412", "aaaaaaa"), REFUSED)

    # ── the runner follows Deploy's main: keyed by (set, runner revision) ──
    # THE DEFECT: once a set had `mw-build-host:<version>`, a Deploy change to the runner never reached
    # the host until the platform moved. Each case below that says "refresh" was "nothing to build" before.
    da, db, dc = ("sha256:" + ch * 64 for ch in "abc")
    armed_b = [{"tags": ["staging-bbbbbbb-902", b_]}]
    check("tags: the plain version is revision 0, a keyed one its revision, anything else none",
          lambda: [parse_runner_tag(t) for t in (b_, f"{b_}-r57", "main", "aaaaaaa", f"{b_}-r0", "x-r5", f"{b_}-rx")],
          lambda o: o == [(b_, 0), (b_, 57), None, None, None, None, None])
    check("refresh: the armed set's only runner is the plain (pre-key) tag → build it at Deploy main's revision",
          lambda: discover(two_tester, armed_b, [{"tags": [b_], "digest": da}], runner_rev=57),
          lambda o: o["need_version"] == b_ and o["refresh"] == "true" and f"{b_}-r57" in o["why"])
    check("refresh: an older keyed runner → build the current revision",
          lambda: discover(two_tester, armed_b, [{"tags": [b_, f"{b_}-r40"], "digest": da}], runner_rev=57),
          lambda o: o["need_version"] == b_ and o["refresh"] == "true")
    check("NEGATIVE CONTROL: the current revision is there → nothing to refresh",
          lambda: discover(two_tester, armed_b, [{"tags": [b_, f"{b_}-r40"], "digest": da}, {"tags": [f"{b_}-r57"], "digest": db},
                                                 {"tags": [a_]}, {"tags": [z]}], runner_rev=57),
          lambda o: o["need_version"] == "" and o["refresh"] == "false")
    check("NEGATIVE CONTROL: a NEWER revision is there (an old commit's tick) → never rebuilt backwards",
          lambda: discover(two_tester, armed_b, [{"tags": [b_, f"{b_}-r60"], "digest": da}, {"tags": [a_]}, {"tags": [z]}], runner_rev=57),
          lambda o: o["need_version"] == "" and o["refresh"] == "false")
    check("NEGATIVE CONTROL: no revision given (a person's dispatch path) → the old rule, nothing to refresh",
          lambda: discover(two_tester, armed_b, [{"tags": [b_]}, {"tags": [a_]}, {"tags": [z]}]),
          lambda o: o["need_version"] == "" and o["refresh"] == "false")
    check("an armed set with NO runner still comes first (and is no refresh)",
          lambda: discover(two_tester, armed_b, [{"tags": [z]}], runner_rev=57),
          lambda o: o["need_version"] == b_ and o["refresh"] == "false")
    check("a refresh comes before a backfill, a backfill after it",
          lambda: [discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [b_]}], runner_rev=57)["need_version"],
                   discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [b_, f"{b_}-r57"]}], runner_rev=57)["need_version"]],
          lambda o: o == [b_, a_])
    check("a keyed runner with its plain first-runner tag counts as the set HAVING a runner for the backfill",
          lambda: discover(two_tester, two_portal, [{"tags": [z, f"{z}-r3"]}, {"tags": [b_, f"{b_}-r57"]}, {"tags": [a_, f"{a_}-r9"]}], runner_rev=57),
          lambda o: o["need_version"] == "" and o["backlog"] == "0")
    # ── every declared line's runner follows Deploy's main, not only the newest line's (Deploy#671) ──
    # THE DEFECT: with line 4 the newest, a runner change refreshed 4.x and the 3.x channels kept the runner
    # built before it until a new 3.x set was armed. v3_ is OLDER than v4_ and armed; v3_old is armed too.
    v3_old, v3_, v4_ = "3.1.10390", "3.1.10400", "4.0.10412"
    l_tester = [{"tags": ["staging-bbbbbbb-902", v4_]}, {"tags": ["staging-aaaaaaa-901", v3_]},
                {"tags": ["staging-ccccccc-900", v3_old]}]
    l_portal = json.loads(json.dumps(l_tester))

    def runners_at(**revs: int) -> list[dict]:
        sets_ = {"v4": v4_, "v3": v3_, "old": v3_old}
        return [{"tags": [sets_[k], f"{sets_[k]}-r{r}"], "digest": da} for k, r in revs.items()]

    def lines(runner: object, majors: list[int] | None, portal: object = l_portal, tester: object = l_tester) -> dict:
        return discover(tester, portal, runner, runner_rev=57, majors=majors)

    check("lines: both lines stale → the newest set first, the other line named for the next tick",
          lambda: lines(runners_at(v4=40, v3=40, old=40), [3, 4]),
          lambda o: o["need_version"] == v4_ and o["refresh"] == "true" and v3_ in o["why"])
    check("lines: the newest line is current, line 3 is stale → line 3's newest armed set is refreshed",
          lambda: lines(runners_at(v4=57, v3=40, old=40), [3, 4]),
          lambda o: o["need_version"] == v3_ and o["need_core7"] == "aaaaaaa" and o["need_run_id"] == "901"
          and o["refresh"] == "true" and "line 3" in o["why"] and f"{v3_}-r57" in o["why"])
    check("lines: NEGATIVE CONTROL: without the declared majors the same registry has nothing to build (the defect)",
          lambda: lines(runners_at(v4=57, v3=40, old=40), None), lambda o: o["need_version"] == "")
    check("lines: a line no channel follows is never refreshed",
          lambda: lines(runners_at(v4=57, v3=40, old=40), [4]), lambda o: o["need_version"] == "")
    check("lines: both current → nothing to build; the line's OLDER armed set is not refreshed",
          lambda: lines(runners_at(v4=57, v3=57, old=40), [3, 4]),
          lambda o: o["need_version"] == "" and o["refresh"] == "false")
    check("lines: a line head with no runner comes before any refresh",
          lambda: lines(runners_at(v4=40, old=40), [3, 4]),
          lambda o: o["need_version"] == v3_ and o["refresh"] == "false")
    check("lines: a refresh of the other line comes before a backfill",
          lambda: discover([{"tags": ["staging-ddddddd-903", "4.0.10420"]}] + l_tester, l_portal,
                           runners_at(v4=57, v3=40, old=40), runner_rev=57, majors=[3, 4]),
          lambda o: o["need_version"] == v3_ and o["backlog"] == "1")
    check("lines: a head whose tester tag aged out is named and passed over — never an unbuildable pick, never its older set",
          lambda: lines(runners_at(v4=57, v3=40, old=40), [3, 4], tester=[l_tester[0], l_tester[2]]),
          lambda o: o["need_version"] == "" and v3_ in o["why"] and "not buildable" in o["why"])
    check("lines: a head the two repositories place on different commits is named and passed over",
          lambda: lines(runners_at(v4=57, v3=40, old=40), [3, 4],
                        portal=[l_portal[0], {"tags": ["staging-fffffff-901", v3_]}, l_portal[2]]),
          lambda o: o["need_version"] == "" and v3_ in o["why"] and "not buildable" in o["why"])
    check("lines: a declared line that armed nothing yet changes nothing",
          lambda: lines(runners_at(v4=57, v3=57, old=57), [3, 4, 5]), lambda o: o["need_version"] == "")
    rows = [{"tags": [b_, f"{b_}-r40"], "digest": da}, {"tags": [f"{b_}-r57"], "digest": db}, {"tags": [f"{a_}-r70"], "digest": dc}]
    check("choice: the highest revision, every older one named as superseded",
          lambda: runner_choice(rows, b_),
          lambda o: o == {"runner_tag": f"{b_}-r57", "runner_digest": db, "runner_rev": "57", "superseded": da})
    check("choice: a plain-only set hands over the plain runner, superseding nothing",
          lambda: runner_choice([{"tags": [b_], "digest": da}], b_),
          lambda o: o["runner_tag"] == b_ and o["runner_digest"] == da and o["superseded"] == "")
    check("choice: another set's revisions are never this set's",
          lambda: runner_choice(rows, a_), lambda o: o["runner_digest"] == dc and o["superseded"] == "")
    check("choice: the same digest under two revisions is never 'superseded' by itself",
          lambda: runner_choice([{"tags": [b_, f"{b_}-r57"], "digest": db}], b_),
          lambda o: o["runner_digest"] == db and o["superseded"] == "")
    check("choice: no runner → empty, never a guess", lambda: runner_choice(rows, z), lambda o: o["runner_digest"] == "")
    check("choice: refuses a newest runner with no readable digest",
          lambda: runner_choice([{"tags": [f"{b_}-r57"], "digest": ""}], b_), REFUSED)
    check("choice: refuses an older runner with no readable digest (it could not be named as superseded)",
          lambda: runner_choice([{"tags": [b_], "digest": "nope"}, {"tags": [f"{b_}-r57"], "digest": db}], b_), REFUSED)
    check("refuses naming a keyed runner for a non-set", lambda: runner_tag("main", 3), REFUSED)
    # Deploy#60: a set armed across MORE than the receiver's bound of runner revisions still hands over —
    # naming the NEWEST older runners — instead of a list the receiver refuses on every tick.
    many = [{"tags": [f"{b_}-r{r}"], "digest": "sha256:%064x" % r} for r in range(1, MAX_SUPERSEDED + 11)]
    check(f"choice: {MAX_SUPERSEDED + 9} older runners → the newest {MAX_SUPERSEDED} are named, the oldest dropped",
          lambda: runner_choice(many, b_),
          lambda o: (o["runner_rev"] == str(MAX_SUPERSEDED + 10) and len(o["superseded"].split()) == MAX_SUPERSEDED
                     and ("sha256:%064x" % (MAX_SUPERSEDED + 9)) in o["superseded"].split()
                     and ("sha256:%064x" % 1) not in o["superseded"].split()))
    check(f"choice: exactly {MAX_SUPERSEDED} older runners are all named (the bound is not off by one)",
          lambda: runner_choice(many[:MAX_SUPERSEDED + 1], b_),
          lambda o: len(o["superseded"].split()) == MAX_SUPERSEDED)
    # Deploy#62: the keyed tag was pushed and the plain `<version>` retag failed — the set looked complete, no
    # tick retried, and version-only consumers could never resolve it. It is a repair now, naming the FIRST runner.
    check("repair: keyed runners but no plain tag → the set is built again, retagged from its FIRST runner",
          lambda: discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [f"{b_}-r57"], "digest": db},
                                                    {"tags": [f"{a_}-r40"], "digest": da}, {"tags": [f"{a_}-r57"], "digest": dc}],
                           runner_rev=57),
          lambda o: (o["need_version"] == a_ and o["need_first_runner"] == f"{a_}-r40" and "repair" in o["why"]))
    check("NEGATIVE CONTROL: the plain tag is there → no repair, nothing to build",
          lambda: discover(two_tester, two_portal, [{"tags": [z]}, {"tags": [b_, f"{b_}-r57"], "digest": db},
                                                    {"tags": [a_, f"{a_}-r40"], "digest": da}], runner_rev=57),
          lambda o: o["need_version"] == "" and o["need_first_runner"] == "" and o["backlog"] == "0")
    check("a set with no runner at all names no first runner (the run's own keyed tag becomes it)",
          lambda: discover(two_tester, armed_b, [{"tags": [z]}], runner_rev=57),
          lambda o: o["need_version"] == b_ and o["need_first_runner"] == "")

    # runner-key over REAL git history: commits touching the inputs move the revision, others do not,
    # and a shallow clone (whose ancestor count is its depth) is refused.
    def git(repo: Path, *args: str) -> str:
        return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com",
                               "-c", "commit.gpgsign=false", *args], check=True, capture_output=True, text=True).stdout.strip()

    def commit(repo: Path, path: str, text: str) -> str:
        f = repo / path
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text(text)
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", path)
        return git(repo, "rev-parse", "HEAD")

    with tempfile.TemporaryDirectory() as tmp:
        repo = Path(tmp) / "deploy"
        repo.mkdir()
        git(repo, "init", "-q", "-b", "main")
        commit(repo, "README.md", "1")                                   # 1
        c2 = commit(repo, ".github/scripts/build-run.py", "runner v1")  # 2 — an input
        commit(repo, "deploy/ocr/x", "unrelated")                        # 3
        check("runner-key: an unrelated commit keeps the inputs' commit and revision",
              lambda: runner_key(repo), lambda o: o == {"inputs_commit": c2, "runner_rev": "2"})
        c4 = commit(repo, "deploy/helm/values.yaml", "chart")             # 4 — an input (the chart is copied in)
        check("runner-key: a chart change moves the revision", lambda: runner_key(repo),
              lambda o: o == {"inputs_commit": c4, "runner_rev": "4"})
        c5 = commit(repo, "deploy/build-host/Dockerfile", "FROM x")      # 5 — an input
        check("runner-key: a Dockerfile change moves it again — monotone along main", lambda: runner_key(repo),
              lambda o: o["inputs_commit"] == c5 and int(o["runner_rev"]) > 4)
        # A MERGE whose result equals its feature-branch parent (the feature's change won the conflict):
        # a plain path-limited log follows that parent and returns the feature commit, whose ancestor
        # count EQUALS the revision main already published — the merge must get a new revision instead.
        base = git(repo, "rev-parse", "HEAD")
        git(repo, "checkout", "-q", "-b", "feature")
        commit(repo, "deploy/helm/values.yaml", "feature chart")          # the feature's input change
        git(repo, "checkout", "-q", "main")
        published = commit(repo, "deploy/helm/values.yaml", "main chart")  # main moves the same input
        published_rev = runner_key(repo)["runner_rev"]
        check("runner-key: the main commit and the feature commit share an ancestor count (the trap's premise)",
              lambda: git(repo, "rev-list", "--count", "feature") == published_rev, lambda o: o is True)
        git(repo, "merge", "-q", "--no-ff", "--no-commit", "-X", "theirs", "feature")
        git(repo, "commit", "-q", "-m", "merge feature (its chart wins)")
        merged = git(repo, "rev-parse", "HEAD")
        check("runner-key: a merge adopting the feature's inputs gets a NEW, higher revision (first parent)",
              lambda: runner_key(repo),
              lambda o: o["inputs_commit"] == merged and int(o["runner_rev"]) > int(published_rev) and base != published)
        shallow = Path(tmp) / "shallow"
        subprocess.run(["git", "clone", "-q", "--depth", "1", f"file://{repo}", str(shallow)], check=True, capture_output=True)
        check("runner-key: refuses a shallow clone (its count is the depth, not the history)",
              lambda: runner_key(shallow), REFUSED)
        empty = Path(tmp) / "empty"
        empty.mkdir()
        git(empty, "init", "-q", "-b", "main")
        commit(empty, "README.md", "x")
        check("runner-key: refuses a repository no commit of which touches the inputs", lambda: runner_key(empty), REFUSED)

    # ── the seal gate: build-latest is handed only a set the resolver calls SEALED ──
    sealed_out = "freeze requested: set 3.1.11961\nsha=" + a + "\nset=3.1.11961\nrun-number=11961\n"
    check("seal-gate: a sealed armed set is handed over",
          lambda: seal_gate("3.1.11961", 0, sealed_out), lambda o: o["send"] == "true")
    # PROMOTED AND ARMED, BUT THE CD RUN WAS CANCELLED BEFORE IT SEALED: the resolver's own refusal text.
    cancelled = ("freeze requested: set 3.1.11970 (repo VARIABLE MW_PLATFORM_REF)\n"
                 "  skip main-cd #11970 (core e6c6d76c3): NOT sealed — the run itself was cancelled before any seal job ran\n"
                 "::error title=The released platform did not resolve::the freeze names main-cd #11970 (core e6c6d76c3), "
                 "which is not a sealed set (the run itself was cancelled before any seal job ran). A freeze is an "
                 "instruction, not a preference: refusing to substitute another set.\n")
    check("seal-gate: promoted+armed but the CD run was cancelled before the seal → HOLD (build-latest keeps its sealed set)",
          lambda: seal_gate("3.1.11970", 1, cancelled), lambda o: o["send"] == "false" and "keeps its previous sealed set" in o["why"])
    still_sealing = cancelled.replace("the run itself was cancelled before any seal job ran",
                                      "platform bake (`Bake platform content`) in progress — still sealing")
    check("seal-gate: armed while the platform bake still runs → HOLD",
          lambda: seal_gate("3.1.11970", 1, still_sealing), lambda o: o["send"] == "false")
    check("seal-gate: negative control — an unreachable resolver is RED, never a hold or a send",
          lambda: seal_gate("3.1.11970", 1, "::error::HTTP 502 from api.github.com\n"), REFUSED)
    check("seal-gate: negative control — a freeze that matched no run is RED",
          lambda: seal_gate("3.1.11970", 1, "::error::the freeze `3.1.11970` matched no main-cd.yml run\n"), REFUSED)
    check("seal-gate: negative control — exit 0 naming ANOTHER set is RED, never a send",
          lambda: seal_gate("3.1.11970", 0, sealed_out), REFUSED)
    check("seal-gate: negative control — exit 0 with no answer is RED", lambda: seal_gate("3.1.11970", 0, ""), REFUSED)

    # The CLI's refusal must reach the LOG: every caller redirects stdout into a file it parses, so a
    # refusal on stdout made the step red with no reason shown. It goes to stderr; stdout stays empty.
    def cli_refusal() -> dict:
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / "seal.log"
            empty.write_text("")
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = main(["seal-gate", "--version", "3.1.11970", "--exit", "0", "--output", str(empty)])
            return {"rc": rc, "out": out.getvalue(), "err": err.getvalue()}
    check("seal-gate CLI: a refusal is printed to STDERR (the log), never into the redirected answer file",
          cli_refusal, lambda o: o["rc"] == 1 and o["out"] == ""
          and "::error::the platform's hand-over is refused" in o["err"])

    full = "0a2e7e9b7fbf842deb61f11aff34553bc1dd2c3c"
    trigger = "8736992d186dba5030ce7d5e3e848de650eacbd9"

    def receipt(sha, release="3.1.12386", arch="linux-x64"):
        return (f"2026-11-01T21:38:39.5Z bake published: identity=c003e001 arch={arch} source=meshweaver-content "
                f"source-sha={sha} bundles=1 surface=true targets-published=2 release={release} release-markers=2")
    echoed = "2026-11-01T21:38:00.1Z \x1b[36;1m  echo \"bake published: source-sha=$SHA release=$RELEASE_VERSION\"\x1b[0m"
    check("core-sha: the receipt's full source-sha, when it starts with the tag's core7 (an AMBIGUOUS abbreviation resolves)",
          lambda: core_sha("0a2e7e9", "41350417088", "3.1.12386", receipt(full)), lambda o: o == {"core_sha": full})
    check("core-sha: a RECONCILE-selected set — the run was triggered by another commit, the receipt names the one it built",
          lambda: core_sha("0a2e7e9", "41350417088", "3.1.12386",
                           f"2026-11-01T21:15:35Z Target: {full} (0a2e7e9), entered via push (head {trigger})\n" + receipt(full)),
          lambda o: o == {"core_sha": full})
    check("core-sha: both architectures' receipts naming the one commit pass",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", receipt(full) + "\n" + receipt(full, arch="linux-arm64")),
          lambda o: o == {"core_sha": full})
    check("core-sha: a receipt whose commit is not the tag's core7 is refused",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", receipt(trigger)), REFUSED)
    check("core-sha: receipts naming two different commits are refused",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", receipt(full) + "\n" + receipt("0a2e7e9" + "e" * 33)), REFUSED)
    check("core-sha: a receipt for ANOTHER release is not this set's — refused when it is the only one",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", receipt(full, release="3.1.12385")), REFUSED)
    check("core-sha: the step's echoed script is never read as a receipt",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", echoed), REFUSED)
    check("core-sha: no receipt at all (the logs could not be read) is refused",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", ""), REFUSED)
    check("core-sha: a short source-sha is refused", lambda: core_sha("0a2e7e9", "1", "3.1.12386", receipt("0a2e7e9")), REFUSED)
    target = f"2026-11-01T21:15:35.6Z Target: {full} (0a2e7e9), entered via push (event workflow_run)."
    check("core-sha: the image build's target line alone suffices (a failed or skipped bake, repaired later or not)",
          lambda: core_sha("0a2e7e9", "41350417088", "3.1.12386", target), lambda o: o == {"core_sha": full})
    check("core-sha: a bake REPAIRED by a later reconcile — its receipt names the same release and commit",
          lambda: core_sha("0a2e7e9", "41350417088", "3.1.12386",
                           target + "\n" + receipt(full, release="3.1.12386")), lambda o: o == {"core_sha": full})
    check("core-sha: a repair receipt only (the original run's logs gone) still resolves",
          lambda: core_sha("0a2e7e9", "41350417088", "3.1.12386", receipt(full)), lambda o: o == {"core_sha": full})
    check("core-sha: a target line and a receipt that disagree are refused",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", target + "\n" + receipt("0a2e7e9" + "e" * 33)), REFUSED)
    check("core-sha: a target line whose commit is not the tag's core7 is refused",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", f"Target: {trigger} (8736992), entered via push"), REFUSED)
    check("core-sha: an echoed target line from the script is never read",
          lambda: core_sha("0a2e7e9", "1", "3.1.12386", '\x1b[36;1m  echo "Target: $sha ($short), entered via $reason"'), REFUSED)
    check("core-sha: a malformed core7 is refused", lambda: core_sha("0A2E7E9", "1", "3.1.12386", receipt(full)), REFUSED)
    check("core-sha: a non-numeric run id is refused", lambda: core_sha("0a2e7e9", "x", "3.1.12386", receipt(full)), REFUSED)

    if fails:
        print("platform-set-dispatch self-test FAILED:")
        for f in fails:
            print("  - " + f)
        return 1
    print("platform-set-dispatch self-test: all cases passed (the contract, every refusal, both events, the backfill, "
          "the runner refresh and its choice, runner-key over real history)")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--self-test", action="store_true")
    sub = ap.add_subparsers(dest="cmd")
    r = sub.add_parser("read")
    r.add_argument("--event", type=Path, required=True)
    r.add_argument("--event-name", required=True)
    d = sub.add_parser("discover")
    d.add_argument("--tester", type=Path, required=True)
    d.add_argument("--portal", type=Path, required=True)
    d.add_argument("--runner", type=Path, required=True)
    d.add_argument("--runner-rev", type=int, default=None,
                   help="Deploy main's runner revision (runner-key) — a newest armed set whose runners all predate it is REFRESHED")
    d.add_argument("--majors", type=int, nargs="*", required=True,
                   help="the platform majors the hand-over follows (build-host-announcement.py majors) — each one's newest armed set is kept refreshed")
    k = sub.add_parser("runner-key")
    k.add_argument("--repo", type=Path, required=True)
    rc = sub.add_parser("runner-choice")
    rc.add_argument("--runner", type=Path, required=True)
    rc.add_argument("--version", required=True)
    c = sub.add_parser("claim")
    c.add_argument("--run-url", required=True)
    c.add_argument("--run-core-sha", required=True)
    c.add_argument("--set-version", default="")
    c.add_argument("--set-core-sha", default="")
    cs = sub.add_parser("core-sha", help="the full platform commit of a set, from its CD run (never a 7-char lookup)")
    cs.add_argument("--core7", required=True)
    cs.add_argument("--run-id", required=True)
    cs.add_argument("--version", required=True, help="the set's version (the receipt's release=)")
    cs.add_argument("--provenance-log", type=Path, required=True, help="the target-line and bake job logs, concatenated")
    sg = sub.add_parser("seal-gate", help="whether the newest armed set may be handed to build-latest (sealed?)")
    sg.add_argument("--version", required=True)
    sg.add_argument("--exit", type=int, required=True, help="the resolver's exit code")
    sg.add_argument("--output", type=Path, required=True, help="the resolver's combined output")
    a = ap.parse_args(argv)
    if a.self_test:
        return _self_test()
    try:
        if a.cmd == "read":
            out = read_event(json.loads(a.event.read_text()), a.event_name)
        elif a.cmd == "discover":
            out = discover(*(json.loads(p.read_text()) for p in (a.tester, a.portal, a.runner)), runner_rev=a.runner_rev,
                           majors=a.majors)
        elif a.cmd == "runner-key":
            out = runner_key(a.repo)
        elif a.cmd == "runner-choice":
            out = runner_choice(json.loads(a.runner.read_text()), _version(a.version, "--version"))
        elif a.cmd == "claim":
            out = claim(a.run_url, a.run_core_sha, a.set_version, a.set_core_sha)
        elif a.cmd == "core-sha":
            out = core_sha(a.core7, a.run_id, a.version, a.provenance_log.read_text(encoding="utf-8", errors="replace"))
        elif a.cmd == "seal-gate":
            out = seal_gate(a.version, a.exit, a.output.read_text(encoding="utf-8", errors="replace"))
        else:
            ap.error("read, discover, claim, runner-key, runner-choice, core-sha, seal-gate or --self-test")
    # 🚨 A refusal goes to STDERR. Every caller redirects stdout into a file it parses (`> seal-gate`,
    # `> claim`, `> found`, `> runner-choice`), so an `::error::` printed there never reached the log:
    # the step went RED naming nothing (Copilot on Deploy#82). GitHub reads workflow commands on both.
    except (OSError, ValueError) as e:
        print(f"::error::the platform's sets cannot be read: {e}", file=sys.stderr)
        return 1
    except Refusal as e:
        print(f"::error::the platform's hand-over is refused: {e}", file=sys.stderr)
        return 1
    for k, v in out.items():
        print(f"{k}={v}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
