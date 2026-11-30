#!/usr/bin/env bash
# The gate END TO END, in docker: a real control server, a member machine serving HTTPS on the private network
# only (a certificate from a CA made here, so the gate VERIFIES it), and the gate joining with a pre-auth key
# from a FILE, accepting a signed GitHub delivery and forwarding it through tailscaled's proxy to the member.
#   e2e.sh <gate image> <headscale test image (deploy/headscale --target test)> <tailscale client image>
# Asserts: the signed delivery is answered 202 and an unsigned one 401; the member receives the ORIGINAL body
# and the forwarded headers byte for byte, after one retry (the member answers 503 first); /status records it
# delivered after retrying; the gate is one node of its key's user; a proxied GET and a proxied 3 MiB PUT reach
# the member through the network and come back with the receiver's answer (Set-Cookie and Server dropped,
# X-Forwarded-For the socket peer, never the client's claim), and a path off the allowlist never leaves the gate.
# Needs docker, openssl, jq, python3.
# KEEP=1 leaves the containers running for debugging.
set -euo pipefail
gate="$1" hs_image="$2" ts_image="$3"
here="$(cd "$(dirname "$0")" && pwd)"
net="ige2e-$$"
work="$(mktemp -d)"
docker network create "$net" >/dev/null
cleanup() {
  for c in ig-hs ig-mac ig-echo ig-gate; do docker logs "$c" 2>&1 | tail -n 20 | sed "s/^/[$c] /" || true; done
  docker rm -f ig-hs ig-mac ig-echo ig-gate >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  rm -rf "$work"
}
[ -n "${KEEP:-}" ] || trap cleanup EXIT
fail() { echo "::error::$*"; exit 1; }

# The control server: the in-build test config, reachable as http://ig-hs:8080.
docker run -d --name ig-hs --network "$net" --user root --entrypoint bash "$hs_image" -c '
  mkdir -p /tmp/hs
  sed -e "s#^server_url:.*#server_url: http://ig-hs:8080#" -e "s#^listen_addr:.*#listen_addr: 0.0.0.0:8080#" /test/config.yaml > /tmp/hs/c.yaml
  exec headscale serve -c /tmp/hs/c.yaml' >/dev/null
hc() { docker exec ig-hs headscale -c /tmp/hs/c.yaml "$@"; }
for _ in $(seq 1 60); do hc health >/dev/null 2>&1 && break; sleep 1; done
hc health >/dev/null 2>&1 || fail "the control server never answered"
hc users create owner >/dev/null; hc users create incoming-gate >/dev/null
uid() { hc users list -o json | jq -r --arg n "$1" '.[] | select(.name == $n) | .id'; }
mac_key=$(hc preauthkeys create -u "$(uid owner)" -e 10m -o json | jq -r .key)

# A CA and the member's certificate for its MagicDNS name.
# (Python's default context verifies strictly: the CA needs its key usages and both certificates their key ids.)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=e2e-ca -keyout "$work/ca.key" -out "$work/ca.crt" \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign -addext subjectKeyIdentifier=hash >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -subj /CN=mac.tailnet.example.com -keyout "$work/mac.key" -out "$work/mac.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:mac.tailnet.example.com\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid,issuer\n' > "$work/ext"
openssl x509 -req -in "$work/mac.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 1 -extfile "$work/ext" -out "$work/mac.crt" >/dev/null 2>&1

# The member: a stock client in userspace and the recording HTTPS receiver in the SAME network namespace,
# published nowhere but on the private network.
docker run -d --name ig-mac --network "$net" -e TS_AUTHKEY="$mac_key" -e TS_USERSPACE=true -e TS_STATE_DIR=/tmp \
  -e TS_HOSTNAME=mac -e TS_EXTRA_ARGS="--login-server=http://ig-hs:8080" "$ts_image" >/dev/null
docker create --name ig-echo --network "container:ig-mac" --user root --entrypoint python3 "$gate" \
  /e2e/echo_server.py /e2e/mac.crt /e2e/mac.key /tmp/seen.jsonl >/dev/null
docker cp "$work/." ig-echo:/e2e >/dev/null
docker cp "$here/echo_server.py" ig-echo:/e2e/echo_server.py >/dev/null
docker start ig-echo >/dev/null
for _ in $(seq 1 60); do
  [ "$(docker exec ig-mac tailscale status --json 2>/dev/null | jq -r .BackendState)" = Running ] && break; sleep 2
done
[ "$(docker exec ig-mac tailscale status --json | jq -r .BackendState)" = Running ] || fail "the member never joined"

# The gate: its config, secret and key as FILES (as the chart mounts them), the key ephemeral + reusable.
gate_key=$(hc preauthkeys create -u "$(uid incoming-gate)" -e 10m --reusable --ephemeral -o json | jq -r .key)
mkdir -p "$work/gate"
printf 'e2e-webhook-secret' > "$work/gate/builds.0"
printf '%s' "$gate_key" > "$work/gate/authkey"
cp "$work/ca.crt" "$work/gate/ca.crt"
cat > "$work/gate/config.json" <<JSON
{ "dbPath": "/tmp/data/queue.db", "holdFile": "/tmp/data/HOLD", "proxy": "127.0.0.1:1055", "caFile": "/run/gate/ca.crt",
  "publicHost": "hooks.example.com",
  "queue": { "backoffBaseSeconds": 1, "backoffMaxSeconds": 5 },
  "targets": [ { "name": "builds", "source": "github", "url": "https://mac.tailnet.example.com/api/hooks/Hosting/PlatformBuilds",
                 "secretFiles": ["/run/gate/builds.0"], "events": ["push"] },
               { "name": "control", "source": "proxy", "upstream": "https://mac.tailnet.example.com",
                 "routes": [ { "method": "GET", "path": "/api/version" }, { "method": "PUT", "path": "/api/builds/seeds/" } ] } ] }
JSON
docker create --name ig-gate --network "$net" -e GATE_CONFIG=/run/gate/config.json -e TS_LOGIN_SERVER=http://ig-hs:8080 \
  -e TS_AUTHKEY_FILE=/run/gate/authkey -e TS_STATE_DIR=/tmp/ts -e TS_HOSTNAME=incoming-gate "$gate" >/dev/null
docker cp "$work/gate/." ig-gate:/run/gate >/dev/null
docker cp "$here/e2e_send.py" ig-gate:/run/gate/e2e_send.py >/dev/null
docker cp "$here/e2e_proxy.py" ig-gate:/run/gate/e2e_proxy.py >/dev/null
docker start ig-gate >/dev/null

st() { docker exec ig-gate incoming-gate status 2>/dev/null || true; }
for _ in $(seq 1 30); do st | jq -e .counts >/dev/null 2>&1 && break; sleep 1; done
sent=$(docker exec ig-gate python3 /run/gate/e2e_send.py /run/gate/builds.0)
[ "$(jq -r .signed <<<"$sent")" = 202 ] && echo "PASS a signed delivery is answered 202" || fail "signed delivery answered $(jq -r .signed <<<"$sent")"
[ "$(jq -r .unsigned <<<"$sent")" = 401 ] && echo "PASS an unsigned delivery is refused 401" || fail "unsigned delivery answered $(jq -r .unsigned <<<"$sent")"

for _ in $(seq 1 90); do [ "$(st | jq -r '.counts.delivered // 0')" = 1 ] && break; sleep 2; done
status=$(st)
[ "$(jq -r '.counts.delivered // 0' <<<"$status")" = 1 ] || fail "the delivery never reached the member over the network: $(jq -c '.counts, .recent' <<<"$status")"
row=$(jq -c '[.recent[] | select(.deliveryId == "e2e-0001-delivery" and .verdict == "accepted")][0]' <<<"$status")
# >= 2: the member's 503 is one retry; an attempt made before the gate had joined the network is another.
[ "$(jq -r .attempts <<<"$row")" -ge 2 ] && [ "$(jq -r .lastStatus <<<"$row")" = 202 ] \
  && echo "PASS delivered over the network after retrying (the member answered 503 first): $(jq -r .attempts <<<"$row") attempts" || fail "unexpected record: $row"
[ "$(jq -r '.counts.refused // 0' <<<"$status")" = 1 ] && echo "PASS the refused delivery is recorded" || fail "refused not recorded: $(jq -c .counts <<<"$status")"

# The gate has joined (the delivery got through): now the synchronous proxy, over the same network.
proxied=$(docker exec ig-gate python3 /run/gate/e2e_proxy.py)
docker exec ig-echo cat /tmp/seen.jsonl > "$work/seen.jsonl"   # a file: the 3 MiB PUT is too large for an argv
python3 - "$sent" "$work/seen.jsonl" <<'PY'
import json, sys
sent = json.loads(sys.argv[1])
seen = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
seen = [s for s in seen if s["method"] == "POST"]
assert len(seen) == 2, f"the member got {len(seen)} request(s), expected 2 (503, then 202)"
for i, got in enumerate(seen):
    assert got["path"] == "/api/hooks/Hosting/PlatformBuilds", got["path"]
    assert got["body"] == sent["body"], f"request {i}: body differs"
    h = {k.lower(): v for k, v in got["headers"]}
    for k, v in sent["headers"].items():
        assert h.get(k.lower()) == v, f"request {i}: header {k} = {h.get(k.lower())!r}, sent {v!r}"
    assert h.get("host") == "mac.tailnet.example.com", h.get("host")
print("PASS the member received the original body and every forwarded header byte for byte (both attempts)")
PY
python3 - "$proxied" "$work/seen.jsonl" <<'PY'
import base64, hashlib, json, sys
got = json.loads(sys.argv[1])
seen = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
calls = [s for s in seen if s["method"] in ("GET", "PUT")]
assert [(s["method"], s["path"]) for s in calls] == [("GET", "/api/version"), ("PUT", "/api/builds/seeds/blobs/sha256:e2e")],     f"the member saw {[(s['method'], s['path']) for s in calls]} — the off-list path must never arrive"
g = got["get"]
assert (g["status"], g["body"]) == (200, '{"version":"e2e"}'), g
assert not g["setCookie"] and "receiver-banner" not in g["server"], g
p = got["put"]
assert (p["status"], p["body"]) == (201, p["sha256"]), p
assert hashlib.sha256(base64.b64decode(calls[1]["body"])).hexdigest() == p["sha256"], "the member received other bytes than were PUT"
assert got["offList"] == 404, got["offList"]
for s in calls:
    h = {}
    for k, v in s["headers"]:
        h.setdefault(k.lower(), []).append(v)
    assert h["host"] == ["mac.tailnet.example.com"], h["host"]
    assert h["x-forwarded-for"] == ["127.0.0.1"], h["x-forwarded-for"]     # the socket peer, not the client's 6.6.6.6
    assert h["x-forwarded-proto"] == ["https"] and h["x-forwarded-host"] == ["hooks.example.com"], h
    assert "forwarded" not in h and "x-real-ip" not in h, h
assert dict((k.lower(), v) for k, v in calls[0]["headers"])["authorization"] == "Bearer e2e-oidc"
assert dict((k.lower(), v) for k, v in calls[1]["headers"])["x-seed-signature"] == "sha256=e2e"
print(f"PASS a proxied GET and a proxied {p['len']}-byte PUT crossed the network with the receiver's answer; headers filtered both ways; the off-list path stayed at the gate")
PY
status=$(st)
pc=$(jq -c '.proxy.control.byState' <<<"$status")
[ "$(jq -r '.proxy.control.byState.proxied // 0' <<<"$status")" = 2 ] && [ "$(jq -r '.proxy.control.byState.refused // 0' <<<"$status")" = 1 ] \
  && echo "PASS /status counts the proxied requests: $pc" || fail "/status proxy counts: $pc"
n=$(hc nodes list -o json | jq -r '[.[] | select(.user.name == "incoming-gate")] | length')
[ "$n" = 1 ] && echo "PASS the gate is one node of user incoming-gate" || fail "user incoming-gate has $n node(s)"
! docker logs ig-gate 2>&1 | grep -qE 'e2e-webhook-secret|refs/heads/main|sha256=[0-9a-f]{64}|e2e-oidc' && echo "PASS the gate's log carries no secret, body or signature" || fail "the gate's log leaks a secret, body or signature"
echo "e2e: 9 checks passed"
