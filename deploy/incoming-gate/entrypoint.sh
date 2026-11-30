#!/bin/sh
# incoming-gate — the ONE public intake for webhook deliveries, delivering over the private network.
#
#   the public Ingress → this pod :8080 (the gate: verify → queue → 202) ; worker → tailscaled's proxy → WireGuard → control
#
# The gate starts FIRST and keeps accepting while the network is down or still joining: a delivery is
# queued the moment it verifies, and forwarding retries until the network carries it. tailscaled runs in
# userspace (no TUN device, no capabilities) and exposes its outbound HTTP (CONNECT) proxy on loopback only;
# the gate's `proxy` setting points there. The pre-auth key is read from a FILE (TS_AUTHKEY_FILE), never the
# environment or an argv.
#
# Environment (all set by the chart):
#   GATE_CONFIG            the gate's config (default /etc/incoming-gate/config.json)
#   TS_LOGIN_SERVER        https URL of the network's control server                     (required)
#   TS_AUTHKEY_FILE        file holding the pre-auth key                                 (required)
#   TS_HOSTNAME            this gate's machine name                                      (default incoming-gate)
#   TS_STATE_DIR           tailscaled's state                                            (default /tmp/tailscale)
#   TS_PROXY_LISTEN        the outbound proxy's listen address  (default 127.0.0.1:1055 — the gate's `proxy`)
set -eu

die() { echo "incoming-gate: $*" >&2; exit 64; }
: "${TS_LOGIN_SERVER:?TS_LOGIN_SERVER is required}"
keyfile="${TS_AUTHKEY_FILE:?TS_AUTHKEY_FILE is required}"
case "$TS_LOGIN_SERVER" in https://*|http://*) ;; *) die "TS_LOGIN_SERVER must be a URL" ;; esac

python3 /opt/incoming-gate/cli.py serve &
gate=$!

state="${TS_STATE_DIR:-/tmp/tailscale}"
sock="$state/tailscaled.sock"
mkdir -p "$state"
tailscaled --tun=userspace-networking --statedir="$state" --socket="$sock" \
  --outbound-http-proxy-listen="${TS_PROXY_LISTEN:-127.0.0.1:1055}" &
tsd=$!
trap 'kill "$gate" "$tsd" 2>/dev/null' TERM INT

# Join, and keep trying: the gate is already answering, so a slow or absent network costs delay, not deliveries.
(
  for _ in $(seq 1 30); do [ -S "$sock" ] && break; sleep 1; done
  n=0
  while :; do
    if [ -s "$keyfile" ] && tailscale --socket="$sock" up --login-server="$TS_LOGIN_SERVER" --auth-key="file:$keyfile" \
         --hostname="${TS_HOSTNAME:-incoming-gate}" --accept-dns=true --timeout=120s; then
      echo "incoming-gate: joined the network as $(tailscale --socket="$sock" ip -4 2>/dev/null | head -n1)"
      break
    fi
    n=$((n + 1))
    [ -s "$keyfile" ] || echo "incoming-gate: WARNING no pre-auth key in $keyfile yet — deliveries are queued, not forwarded (try $n)" >&2
    echo "incoming-gate: WARNING could not join $TS_LOGIN_SERVER (try $n) — deliveries are queued, retrying in 30 s" >&2
    sleep 30
  done
) &

# Either process ending ends the pod: a gate without its queue answers nothing, one without the network forwards nothing.
while kill -0 "$gate" 2>/dev/null && kill -0 "$tsd" 2>/dev/null; do sleep 5; done
echo "incoming-gate: $(kill -0 "$gate" 2>/dev/null && echo tailscaled || echo the gate) exited" >&2
kill "$gate" "$tsd" 2>/dev/null || true
exit 1
