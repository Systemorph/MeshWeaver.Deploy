"""The image's in-build smoke: the SHIPPED gate started as the entrypoint starts it (`incoming-gate serve`), and
real HTTP requests against both ports. Every check can fail; exits with the failure count, printing
`N failure(s)`. Forwarding over the network is the e2e test's job (test/e2e.sh).

    python3 smoke.py [<app dir>]     (default /opt/incoming-gate — the negative control passes a mutated copy)
"""

import hashlib
import hmac
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

app = sys.argv[1] if len(sys.argv) > 1 else "/opt/incoming-gate"
fail = 0


def check(ok, what):
    global fail
    print(("PASS " if ok else "FAIL ") + what)
    if not ok:
        fail += 1


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


w = tempfile.mkdtemp()
secret = b"smoke-secret"
with open(f"{w}/gh", "wb") as f:
    f.write(secret)
with open(f"{w}/cs", "wb") as f:
    f.write(b"smoke-client-state")
pub, adm = free_port(), free_port()
cfg = {
    "dbPath": f"{w}/data/queue.db", "holdFile": f"{w}/data/HOLD", "publicPort": pub, "adminPort": adm, "adminBind": "127.0.0.1",
    "queue": {"backoffBaseSeconds": 60},
    "targets": [
        {"name": "builds", "source": "github", "url": "https://127.0.0.1:1/api/hooks/x", "secretFiles": [f"{w}/gh"], "events": ["push"]},
        {"name": "mail", "source": "graph", "url": "https://127.0.0.1:1/api/email", "clientStateFile": f"{w}/cs"},
    ],
}
with open(f"{w}/config.json", "w") as f:
    json.dump(cfg, f)

# a config the gate cannot run is refused at start, naming why
bad = dict(cfg, targets=[dict(cfg["targets"][0], secretFiles=[])])
with open(f"{w}/bad.json", "w") as f:
    json.dump(bad, f)
r = subprocess.run([sys.executable, f"{app}/cli.py", "--config", f"{w}/bad.json", "serve"], capture_output=True, text=True, timeout=30)
check(r.returncode == 64 and "no secret" in r.stdout, f"a target with no secret refuses to start (exit {r.returncode})")

log = open(f"{w}/gate.log", "w")
proc = subprocess.Popen([sys.executable, f"{app}/cli.py", "--config", f"{w}/config.json", "serve"], stdout=log, stderr=subprocess.STDOUT)


def req(method, port, path, body=None, headers=None):
    r = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=body, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(r, timeout=10) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except OSError:
        return None, b""


try:
    for _ in range(100):
        if req("GET", adm, "/healthz")[0] == 200:
            break
        time.sleep(0.1)
    check(req("GET", adm, "/healthz")[0] == 200, "health answers on the status port")

    body = b'{"ref":"refs/heads/main","repository":{"full_name":"acme/widgets"}}'
    sig = "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest()
    gh = {"Content-Type": "application/json", "X-GitHub-Event": "push", "X-GitHub-Delivery": "smoke-1"}
    t0 = time.monotonic()
    code, _ = req("POST", pub, "/github/builds", body, dict(gh, **{"X-Hub-Signature-256": sig}))
    check(code == 202 and time.monotonic() - t0 < 2, f"a signed delivery is answered 202 at once (got {code})")
    code, _ = req("POST", pub, "/github/builds", body, gh)
    check(code == 401, f"an unsigned delivery is refused 401 (got {code})")
    code, _ = req("POST", pub, "/github/builds", body, dict(gh, **{"X-Hub-Signature-256": "sha256=" + "0" * 64}))
    check(code == 401, f"a wrongly signed delivery is refused 401 (got {code})")
    code, _ = req("POST", pub, "/github/builds", body, dict(gh, **{"X-GitHub-Event": "issues", "X-Hub-Signature-256": sig}))
    check(code == 202, f"an event outside the policy is answered 202 (ignored) (got {code})")
    for m, p in (("GET", "/github/builds"), ("GET", "/status"), ("GET", "/healthz"), ("POST", "/status"), ("POST", "/github/unknown"),
                 ("PUT", "/github/builds"), ("POST", "/"), ("GET", "/")):
        code, _ = req(m, pub, p, b"{}" if m != "GET" else None)
        check(code == 404, f"{m} {p} on the delivery port answers 404 (got {code})")
    code, tok = req("POST", pub, "/graph/mail?validationToken=Validation%3A%20Token%2B1", b"")
    check(code == 200 and tok == b"Validation: Token+1", f"the Graph handshake echoes the decoded token (got {code} {tok!r})")
    code, _ = req("POST", pub, "/graph/mail", json.dumps({"value": [{"clientState": "forged"}]}).encode(), {"Content-Type": "application/json"})
    check(code == 401, f"a Graph notification with the wrong clientState is refused 401 (got {code})")

    code, st = req("GET", adm, "/status")
    doc = json.loads(st or b"{}")
    counts = doc.get("counts", {})
    check(code == 200 and counts.get("queued") == 1 and counts.get("refused") == 3 and counts.get("ignored") == 1,
          f"/status counts by state (got {counts})")
    check(doc.get("hold", {}).get("on") is False, "/status reports the hold off")
    r = subprocess.run([sys.executable, f"{app}/cli.py", "--config", f"{w}/config.json", "hold", "on"], capture_output=True, text=True, timeout=30)
    check(r.returncode == 0 and json.loads(req("GET", adm, "/status")[1])["hold"]["on"] is True, "`incoming-gate hold on` turns the hold on")

    log.flush()
    text = open(f"{w}/gate.log").read()
    check(sig[7:] not in text and "refs/heads/main" not in text and "smoke-secret" not in text,
          "the log carries no signature, body or secret")
finally:
    proc.terminate()
    proc.wait(10)

# the queue survives the restart
proc = subprocess.Popen([sys.executable, f"{app}/cli.py", "--config", f"{w}/config.json", "serve"], stdout=log, stderr=subprocess.STDOUT)
try:
    for _ in range(100):
        if req("GET", adm, "/healthz")[0] == 200:
            break
        time.sleep(0.1)
    code, st = req("GET", adm, "/status")
    check(code == 200 and json.loads(st)["counts"].get("queued") == 1, "the queued delivery survives a restart")
finally:
    proc.terminate()
    proc.wait(10)

print(f"{fail} failure(s)")
sys.exit(fail)
