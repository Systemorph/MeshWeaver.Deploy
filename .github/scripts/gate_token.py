#!/usr/bin/env python3
"""The job's GitHub Actions OIDC token for the incoming gate (MeshWeaver.Deploy deploy/incoming-gate → *Proxy
targets*, `requireGitHubOidc`; core `.github/scripts/gate-oidc.py` is the platform's copy for its own lanes,
MeshWeaver.Plugins `scripts/gate_token.py` that repository's).

The gate verifies every machine call to `https://hooks.meshweaver.cloud/<target>/…`: the caller's GitHub Actions
token must verify (GitHub's keys, the target's audience, a Systemorph repository), or, once the target enforces,
the gate answers 401 and nothing reaches the receiver. The token travels in the gate's OWN header,
`X-Gate-Authorization`, which the gate never forwards — the receiver's HMAC / Authorization checks are unchanged.

    from gate_token import gate_headers      # (loaded by path: _gate_headers() in each caller)
    headers.update(gate_headers(url))        # {} when not behind the gate or the job cannot mint (best effort)

    python3 .github/scripts/gate_token.py header-file <url> <file>   # `X-Gate-Authorization: …` (0600) or an EMPTY file,
                                                              # for `curl -H @<file>` — never the token in an argv
    python3 .github/scripts/gate_token.py --self-test

The job needs `permissions: id-token: write`.
"""

from __future__ import annotations

import json
import os
import sys
import time
import urllib.parse
import urllib.request

GATE_HEADER = "X-Gate-Authorization"
GATE_AUDIENCES = {
    "https://hooks.meshweaver.cloud/control": "https://control.systemorph.com",
    "https://hooks.meshweaver.cloud/memex": "https://memex.systemorph.com",
}


def audience_for(url: str) -> str | None:
    url = (url or "").strip()
    return next((a for b, a in GATE_AUDIENCES.items() if url == b or url.startswith(b + "/")), None)


REUSE_S = 120.0     # a GitHub OIDC token lives ~5 min: a run of PUTs mints once per window, never an expired one
_TOKENS: dict = {}  # audience → (minted at, token); this process only


def gate_headers(url: str, env: dict | None = None, opener=None, clock=time.monotonic) -> dict:
    """{GATE_HEADER: "Bearer <JWT>"} or {} — never raises; prints a ::notice:: when a gate URL gets none."""
    env = dict(os.environ) if env is None else env
    audience = audience_for(url)
    if audience is None:
        return {}
    cached = _TOKENS.get(audience)
    if cached and clock() - cached[0] < REUSE_S:
        return {GATE_HEADER: f"Bearer {cached[1]}"}
    req_url, bearer = env.get("ACTIONS_ID_TOKEN_REQUEST_URL", ""), env.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN", "")
    if not req_url or not bearer:
        print("::notice::no gate token: the job grants no `id-token: write` — the incoming gate refuses this call once it enforces",
              file=sys.stderr)
        return {}
    req = urllib.request.Request(req_url + ("&" if "?" in req_url else "?") + "audience=" + urllib.parse.quote(audience, safe=""),
                                 headers={"Authorization": f"bearer {bearer}", "Accept": "application/json"})
    try:
        with (opener or urllib.request.urlopen)(req, timeout=30) as r:
            value = json.loads(r.read().decode()).get("value")
    except Exception as e:  # noqa: BLE001 — best effort: the gate decides
        print(f"::notice::no gate token: GitHub refused the OIDC request ({type(e).__name__})", file=sys.stderr)
        return {}
    if not (isinstance(value, str) and value.count(".") == 2):
        return {}
    _TOKENS[audience] = (clock(), value)
    return {GATE_HEADER: f"Bearer {value}"}


def load():
    """gate_headers, for a sibling script that loads this file by path."""
    return gate_headers


def self_test() -> int:
    fails = []

    def check(ok, what):
        print(("PASS " if ok else "FAIL ") + what)
        if not ok:
            fails.append(what)

    class R:
        def __init__(self, b): self.b = b
        def __enter__(self): return self
        def __exit__(self, *a): return False
        def read(self): return self.b
    seen = []

    def opener(req, timeout):
        seen.append(req.full_url)
        return R(b'{"value":"h.p.s"}')
    env = {"ACTIONS_ID_TOKEN_REQUEST_URL": "https://token.example/t?x=1", "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "r"}
    check(gate_headers("https://hooks.meshweaver.cloud/control/api/builds/channels/latest", env, opener)
          == {GATE_HEADER: "Bearer h.p.s"}, "minted for the gate")
    gate_headers("https://hooks.meshweaver.cloud/control/api/builds/seeds/blobs/x", env, opener)
    check(len(seen) == 1, "a second call within the window reuses the token")
    _TOKENS.clear()
    check(seen[-1].endswith("audience=https%3A%2F%2Fcontrol.systemorph.com"), "with control's audience")
    check(gate_headers("https://hooks.meshweaver.cloud/memex/api/version", env, opener) == {GATE_HEADER: "Bearer h.p.s"}
          and seen[-1].endswith("audience=https%3A%2F%2Fmemex.systemorph.com"), "memex's audience")
    _TOKENS.clear()
    check(gate_headers("https://hooks.meshweaver.cloud/controlx/a", env, opener) == {} and len(seen) == 2, "a sibling prefix is not the gate")
    check(gate_headers("https://control.example.com/api", env, opener) == {}, "a direct URL gets nothing")
    _TOKENS.clear()
    check(gate_headers("https://hooks.meshweaver.cloud/control/x", {}, opener) == {}, "no permission: nothing, never a crash")

    def refuse(req, timeout):
        raise OSError("403")
    check(gate_headers("https://hooks.meshweaver.cloud/control/x", env, refuse) == {}, "a refused mint: nothing")
    import tempfile
    p = os.path.join(tempfile.mkdtemp(), "h")
    _TOKENS.clear()
    header_file("https://hooks.meshweaver.cloud/control/x", p, env, opener)
    check(open(p).read() == f"{GATE_HEADER}: Bearer h.p.s\n" and (os.stat(p).st_mode & 0o777) == 0o600, "the header file, 0600")
    _TOKENS.clear()
    header_file("https://hooks.meshweaver.cloud/control/x", p, {}, opener)
    check(open(p).read() == "", "no token: an EMPTY header file")
    print(f"{len(fails)} failure(s)")
    return 1 if fails else 0


def header_file(url: str, path: str, env: dict | None = None, opener=None) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        for k, v in gate_headers(url, env, opener).items():
            f.write(f"{k}: {v}\n")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.exit(self_test())
    if len(sys.argv) == 4 and sys.argv[1] == "header-file":
        header_file(sys.argv[2], sys.argv[3])
        sys.exit(0)
    print(__doc__, file=sys.stderr)
    sys.exit(2)
