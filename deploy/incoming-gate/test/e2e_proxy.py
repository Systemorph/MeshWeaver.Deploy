"""Run INSIDE the gate's container by e2e.sh, after the gate has joined the network: one proxied GET and one
proxied PUT through the gate's public port to the member's HTTPS receiver, and one request off the allowlist.
Prints what it sent and got (JSON) for e2e.sh to compare with what the receiver recorded.

    python3 e2e_proxy.py
"""

import base64
import hashlib
import http.client
import json
import os


def call(method, path, body=None, headers=None):
    c = http.client.HTTPConnection("127.0.0.1", 8080, timeout=60)
    try:
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        return r.status, {k.lower(): v for k, v in r.getheaders()}, r.read()
    finally:
        c.close()


blob = os.urandom(3 * 1024 * 1024) + b"end"     # a seed blob: 3 MiB of random bytes
spoof = {"X-Forwarded-For": "6.6.6.6", "X-Real-IP": "6.6.6.6", "Forwarded": "for=6.6.6.6"}
g_code, g_hdrs, g_body = call("GET", "/control/api/version", headers=dict(spoof, Authorization="Bearer e2e-oidc"))
p_code, _, p_body = call("PUT", "/control/api/builds/seeds/blobs/sha256:e2e", blob,
                         dict(spoof, **{"Content-Type": "application/octet-stream", "X-Seed-Signature": "sha256=e2e"}))
n_code, _, _ = call("GET", "/control/api/admin")
print(json.dumps({
    "get": {"status": g_code, "body": g_body.decode(), "setCookie": "set-cookie" in g_hdrs, "server": g_hdrs.get("server", "")},
    "put": {"status": p_code, "body": p_body.decode(), "sha256": hashlib.sha256(blob).hexdigest(), "len": len(blob)},
    "offList": n_code,
    "blobHead": base64.b64encode(blob[:64]).decode(),
}))
