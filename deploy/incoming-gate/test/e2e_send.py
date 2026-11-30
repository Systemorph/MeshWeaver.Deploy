"""Run INSIDE the gate's container by e2e.sh: sends deliveries to the gate's public port the way GitHub and
Graph do, and prints what it sent (JSON) for e2e.sh to compare with what the receiver got.

    python3 e2e_send.py <secret file>
"""

import base64
import hashlib
import hmac
import json
import sys
import urllib.error
import urllib.request

secret = open(sys.argv[1], "rb").read().rstrip(b"\r\n")
body = json.dumps({"ref": "refs/heads/main", "repository": {"full_name": "acme/widgets"}, "note": "café"}).encode() + b"\n "
headers = {
    "Content-Type": "application/json",
    "User-Agent": "GitHub-Hookshot/e2e0001",
    "X-GitHub-Event": "push",
    "X-GitHub-Delivery": "e2e-0001-delivery",
    "X-GitHub-Hook-ID": "123456",
    "X-Hub-Signature-256": "sha256=" + hmac.new(secret, body, hashlib.sha256).hexdigest(),
    "X-Hub-Signature": "sha1=" + hmac.new(secret, body, hashlib.sha1).hexdigest(),
}


def post(path, data, hdrs):
    req = urllib.request.Request("http://127.0.0.1:8080" + path, data=data, method="POST", headers=hdrs)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code


out = {
    "signed": post("/github/builds", body, headers),
    "unsigned": post("/github/builds", body, {k: v for k, v in headers.items() if not k.startswith("X-Hub")}),
    "body": base64.b64encode(body).decode(),
    "headers": headers,
}
print(json.dumps(out))
