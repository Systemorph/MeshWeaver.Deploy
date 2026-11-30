#!/usr/bin/env python3
"""bundle-fetch, HTTP mode — the `bundle-fetch` init container when `bundles.packageHost` is set.

Materialises the sealed plugin publications the pre-warm reads (ShippedPrebuiltBundles,
`PreWarm:PrebuiltBundleRoot`) from the PACKAGE HOST (deploy/packages, e.g. packages.<fleet domain>)
instead of the OCI registry, BEFORE the portal starts, in exactly the layout bundle-fetch.sh writes:
`<root>/<identity>/<source>/…`, `_complete` gating it, one rename per source.

For every source in BUNDLES_SOURCES:
  1. GET {host}/v1/{identity}/{source}/index.json with the instance key. The index lists only the
     bundles this instance is GRANTED, each with its version, size and sha256 (and its sealed module),
     plus the sidecars (`sealed-packages.json` narrowed to the granted entries, the markers).
  2. GET {host}/v1/{identity}/{source}/{package}/{version} (and …/module) for every listed bundle into
     a staging directory, each byte stream checked against the index's sha256.
  3. Writes the sidecars, then `modules/_index` (only when the publication seals a module set) and
     `_complete` LAST, each listing EXACTLY what landed — so the consumer's unchanged reader sees a
     COMPLETE publication of its licensed subset (deploy/packages/README.md → "The consumer writes
     the seal").
  4. Moves the staging directory into place in one rename.

Outcomes — the same distinctions bundle-fetch.sh draws:
  * an index with NO bundles (nothing sealed for this identity, or nothing of it granted — the host
    answers both identically, by design) → log it, write nothing for that source, keep going, exit 0.
    The pre-warm then compiles that source, as for an ORAS tag that is absent.
  * a refused key (401 on the index) → exit 1, the same rule as a DENIED ORAS pull: the key the pod
    holds is not one the host accepts, and a pod must not start believing it has no bundles.
  * a per-bundle 403/402/404 after the index listed it (a licence or a publication changed between the
    two reads), a sha256 mismatch, a network error, a 503 that outlives its retries → exit 1 with the
    reason; nothing of that source is moved into place. The kubelet restarts this container.

The key is the INSTANCE KEY the pod already holds: the password the pull secret's docker config
carries for BUNDLES_REGISTRY (hosting-pull-secret writes the mwi_ key there) — no second secret. It is
sent as `Authorization: Bearer` and never printed.

Environment (rendered from `bundles.*`):
  BUNDLES_PACKAGE_HOST     https://packages.example.com                         required
  BUNDLES_REGISTRY         the docker config entry holding the instance key     required
  BUNDLES_REGISTRY_CONFIG  the mounted docker config.json                        required
  BUNDLES_SOURCES          space-separated source names                         required
  BUNDLES_ROOT             the directory the layout is written under            required
  BUNDLES_IDENTITY / BUNDLES_IDENTITY_FILE   the framework identity             one of the two
  BUNDLES_HTTP_RETRIES     attempts per request on 503/network (default 3)      optional
  BUNDLES_HTTP_TIMEOUT     seconds per request (default 60)                     optional
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PREFIX = "bundle-fetch"


class Fatal(Exception):
    pass


def log(msg: str) -> None:
    print(f"{PREFIX}: {msg}", flush=True)


def die(msg: str) -> None:
    raise Fatal(msg)


_BARE = re.compile(r"^[A-Za-z0-9._-]+$")


def bare(name: str) -> bool:
    """One path segment of the publisher's own alphabet — no separator, no control character (a
    newline would corrupt the newline-delimited seal), never `.` or `..`."""
    return bool(_BARE.match(name)) and name not in (".", "..")


def instance_key(config_path: str, registry: str) -> str:
    """The password the docker config holds for `registry` — the instance key. Never printed."""
    try:
        with open(config_path, encoding="utf-8") as f:
            config = json.load(f)
    except (OSError, ValueError) as e:
        die(f"BUNDLES_REGISTRY_CONFIG '{config_path}' cannot be read as a docker config ({type(e).__name__})")
    auths = config.get("auths") or {}
    entry = auths.get(registry) or auths.get(f"https://{registry}") or {}
    key = entry.get("password") or ""
    if not key and entry.get("auth"):
        try:
            key = base64.b64decode(entry["auth"]).decode("utf-8").split(":", 1)[1]
        except (ValueError, IndexError, UnicodeDecodeError):
            key = ""
    if not key:
        die(f"the docker config holds no credential for '{registry}' (auths: {sorted(auths)}) — the instance key is the pull secret's password")
    return key


class Client:
    def __init__(self, host: str, key: str, retries: int, timeout: int) -> None:
        self.host = host.rstrip("/")
        self.key = key
        self.retries = max(1, retries)
        self.timeout = timeout

    def get(self, path: str) -> tuple[int, bytes, dict]:
        """(status, body, headers) — retrying a 503 (honouring Retry-After, capped) or a network error."""
        url = self.host + path
        last = ""
        for attempt in range(1, self.retries + 1):
            request = urllib.request.Request(url, headers={"Authorization": f"Bearer {self.key}", "Accept": "*/*"})
            try:
                with urllib.request.urlopen(request, timeout=self.timeout) as r:
                    return r.status, r.read(), dict(r.headers)
            except urllib.error.HTTPError as e:
                body = e.read()
                if e.code != 503:
                    return e.code, body, dict(e.headers or {})
                last = f"503 {body[:300].decode('utf-8', 'replace')}"
                wait = _retry_after(e.headers.get("Retry-After") if e.headers else None)
            except (urllib.error.URLError, OSError) as e:
                last = f"{type(e).__name__}: {getattr(e, 'reason', e)}"
                wait = 2
            if attempt < self.retries:
                log(f"{path}: {last} — retrying in {wait}s (attempt {attempt}/{self.retries})")
                time.sleep(wait)
        die(f"{path} did not answer after {self.retries} attempt(s): {last}")
        raise AssertionError  # unreachable


def _retry_after(value: str | None) -> int:
    try:
        return max(1, min(30, int(value or "5")))
    except ValueError:
        return 5


def reason_of(body: bytes) -> str:
    try:
        return str(json.loads(body).get("error") or "")[:400]
    except (ValueError, AttributeError):
        return body[:400].decode("utf-8", "replace")


def fetch_source(client: Client, root: str, staging_root: str, identity: str, source: str) -> str:
    """'materialised' or 'empty'; raises Fatal otherwise."""
    q = urllib.parse.quote
    status, body, _ = client.get(f"/v1/{q(identity)}/{q(source)}/index.json")
    if status == 401:
        die(f"the package host refused this instance's key for '{source}' (401: {reason_of(body)}) — the same rule as a denied pull")
    if status != 200:
        die(f"the index of '{source}' answered {status}: {reason_of(body)}")
    try:
        index = json.loads(body)
        bundles = list(index.get("bundles") or [])
        sidecars = list(index.get("sidecars") or [])
    except (ValueError, AttributeError, TypeError):
        die(f"the index of '{source}' is not the package host's JSON")
    if not bundles:
        log(f"nothing granted or sealed: the package host lists no bundle of '{source}' for identity {identity} — nothing written; the pre-warm compiles this source")
        return "empty"

    staging = os.path.join(staging_root, source)
    shutil.rmtree(staging, ignore_errors=True)
    os.makedirs(os.path.join(staging, "modules"))
    landed: list[str] = []
    modules: list[str] = []
    for entry in bundles:
        package, version, file = entry.get("package"), entry.get("version"), entry.get("file")
        if not (bare(str(package)) and bare(str(version)) and bare(str(file)) and str(file).endswith(".zip")):
            die(f"the index of '{source}' lists a bundle that is not a bare name: {entry!r}")
        if file in landed:
            die(f"the index of '{source}' lists '{file}' twice")
        _download(client, f"/v1/{q(identity)}/{q(source)}/{q(package)}/{q(version)}",
                  os.path.join(staging, file), entry.get("sha256"), f"{source}/{package} {version}")
        landed.append(file)
        module = entry.get("module")
        if module:
            mfile = str(module.get("file") or "")
            if not bare(mfile) or mfile == "_index" or mfile in modules:
                die(f"the index of '{source}' lists a module that is not a bare, unique name: {module!r}")
            _download(client, f"/v1/{q(identity)}/{q(source)}/{q(package)}/{q(version)}/module",
                      os.path.join(staging, "modules", mfile), module.get("sha256"), f"{source}/{package} module")
            modules.append(mfile)

    for sidecar in sidecars:
        name = str(sidecar.get("name") or "")
        # A sidecar may never overwrite what was verified or what the client itself writes.
        if not bare(name) or name in ("_complete", "_current", "modules") or name in landed \
                or name.lower().endswith(".zip"):
            die(f"the index of '{source}' carries a sidecar that may not be written: {name!r}")
        try:
            data = base64.b64decode(sidecar.get("contentBase64") or "", validate=True)
        except ValueError:
            die(f"the sidecar '{name}' of '{source}' is not base64")
        with open(os.path.join(staging, name), "wb") as f:
            f.write(data)

    # The seal and the module index LAST, listing exactly what landed.
    if index.get("modulesIndexed"):
        with open(os.path.join(staging, "modules", "_index"), "w", encoding="utf-8") as f:
            f.write("".join(f"{m}\n" for m in sorted(modules)))
    else:
        if modules:
            die(f"the index of '{source}' lists modules but says the publication seals no module set")
        os.rmdir(os.path.join(staging, "modules"))
    with open(os.path.join(staging, "_complete"), "w", encoding="utf-8") as f:
        f.write("".join(f"{b}\n" for b in sorted(landed)))

    # The reader's own contract, before anything becomes visible.
    for name in landed:
        if not os.path.isfile(os.path.join(staging, name)):
            die(f"'{name}' is listed in the written seal but did not land — refusing to materialise '{source}'")

    dest_parent = os.path.join(root, identity)
    dest = os.path.join(dest_parent, source)
    os.makedirs(dest_parent, exist_ok=True)
    shutil.rmtree(dest, ignore_errors=True)
    os.rename(staging, dest)
    log(f"materialised '{source}' for identity {identity}: generation {index.get('generation')}, "
        f"{len(landed)} bundle(s), {len(modules)} module(s), {len(sidecars)} sidecar(s), at {dest}")
    return "materialised"


def _download(client: Client, path: str, target: str, sha256: str | None, what: str) -> None:
    status, body, _ = client.get(path)
    if status != 200:
        die(f"{what}: the package host answered {status} after the index listed it ({reason_of(body)}) — "
            "a licence or the publication changed between the two reads; nothing of this source is materialised")
    digest = hashlib.sha256(body).hexdigest()
    if not sha256 or digest != sha256:
        die(f"{what}: the bytes hash to {digest}, the index said {sha256} — the publication moved under the fetch")
    with open(target, "wb") as f:
        f.write(body)


def main() -> int:
    env = os.environ
    host = env.get("BUNDLES_PACKAGE_HOST", "")
    registry = env.get("BUNDLES_REGISTRY", "")
    config = env.get("BUNDLES_REGISTRY_CONFIG", "")
    sources = env.get("BUNDLES_SOURCES", "").split()
    root = env.get("BUNDLES_ROOT", "")
    identity = env.get("BUNDLES_IDENTITY", "")
    identity_file = env.get("BUNDLES_IDENTITY_FILE", "")
    try:
        for name, value in (("BUNDLES_PACKAGE_HOST", host), ("BUNDLES_REGISTRY", registry),
                            ("BUNDLES_REGISTRY_CONFIG", config), ("BUNDLES_ROOT", root)):
            if not value:
                die(f"{name} is not set")
        if not sources:
            die("BUNDLES_SOURCES is not set")
        if not identity:
            if not identity_file:
                die("neither BUNDLES_IDENTITY nor BUNDLES_IDENTITY_FILE is set")
            try:
                with open(identity_file, encoding="utf-8") as f:
                    identity = next((line.split()[0] for line in f if line.strip()), "")
            except OSError:
                die(f"BUNDLES_IDENTITY_FILE '{identity_file}' is not readable")
            if not identity:
                die(f"BUNDLES_IDENTITY_FILE '{identity_file}' holds no identity")
        if not bare(identity) or " " in identity:
            die(f"identity '{identity}' is not a single path segment")
        for s in sources:
            if not bare(s):
                die(f"source '{s}' is not a single path segment")

        client = Client(host, instance_key(config, registry),
                        int(env.get("BUNDLES_HTTP_RETRIES", "3")), int(env.get("BUNDLES_HTTP_TIMEOUT", "60")))
        os.makedirs(root, exist_ok=True)
        staging_root = os.path.join(root, ".bundle-fetch")
        shutil.rmtree(staging_root, ignore_errors=True)
        os.makedirs(staging_root)
        fetched = empty = 0
        try:
            for source in sources:
                if fetch_source(client, root, staging_root, identity, source) == "materialised":
                    fetched += 1
                else:
                    empty += 1
        finally:
            # Unconditional: a failed fetch leaves no partial staging directory on the shelf.
            shutil.rmtree(staging_root, ignore_errors=True)
        log(f"done: {fetched} source(s) materialised, {empty} with nothing granted or sealed, under {root}/{identity} (from {host})")
        return 0
    except Fatal as e:
        print(f"{PREFIX}: ERROR: {e}", file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
