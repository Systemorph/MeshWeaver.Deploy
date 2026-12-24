#!/usr/bin/env bash
# Old and new Tailscale clients on one Headscale: every pair must reach each other THROUGH WireGuard, and two
# new ones must do it with the hybrid post-quantum handshake (X25519 + ML-KEM-768).
#
#   mixed-clients.sh <headscale image> <config dir>     (docker and jq on the host; needs the internet for DERP)
#
# Why: Headscale before 0.29.8 told every client that its peers have the client's OWN capability version, so a
# v1.106 client offered the hybrid handshake to a v1.104 peer that cannot answer it, and the two never connected.
# Joining does not show that (all clients reach Running), so the test sends traffic. CI also runs it against
# 0.29.7, where it must go RED on exactly the mixed pairs.
#
# <config dir> is the chart's rendered config (config.yaml + the policy file); the server answers as http://hs:8080.
set -euo pipefail
image=$1 cfg=$(cd "$2" && pwd)
old=${TAILSCALE_CLIENT:-tailscale/tailscale:v1.104.4}
new=${TAILSCALE_CLIENT_HYBRID:-tailscale/tailscale:v1.106.6}   # `status --json` reports the protocol from v1.106.4
n=hsmix-$$
cleanup() { docker rm -f "$n-hs" "$n-old" "$n-newa" "$n-newb" >/dev/null 2>&1 || true; docker network rm "$n" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker network create "$n" >/dev/null
docker create --name "$n-hs" --network "$n" --network-alias hs -u 65532:65532 \
  --tmpfs /var/lib/headscale:uid=65532,gid=65532 --tmpfs /var/run/headscale:uid=65532,gid=65532 \
  "$image" serve -c /etc/headscale/config.yaml >/dev/null
docker cp -q "$cfg/." "$n-hs:/etc/headscale/"
docker start "$n-hs" >/dev/null
hc() { docker exec "$n-hs" headscale -c /etc/headscale/config.yaml "$@"; }
for _ in $(seq 1 30); do hc health >/dev/null 2>&1 && break; sleep 1; done
hc users create ci >/dev/null
uid=$(hc users list -o json | jq -r '.[] | select(.name == "ci") | .id')
key=$(hc preauthkeys create --user "$uid" --reusable --expiration 10m -o json | jq -r .key)
join() { docker run -d --name "$n-$1" --hostname "$1" --network "$n" -e TS_AUTHKEY="$key" -e TS_USERSPACE=true \
  -e TS_STATE_DIR=/tmp -e TS_EXTRA_ARGS=--login-server=http://hs:8080 "$2" >/dev/null; }
join old "$old"; join newa "$new"; join newb "$new"
for c in old newa newb; do
  state=""
  for _ in $(seq 1 60); do
    state=$(docker exec "$n-$c" tailscale status --json 2>/dev/null | jq -r .BackendState || true)
    [ "$state" = Running ] && break; sleep 1
  done
  [ "$state" = Running ] || { echo "SETUP $c never reached Running (last: '$state')"; docker logs "$n-hs" 2>&1 | tail -n 20; exit 2; }
done
failures=0
# --tsmp is answered inside the WireGuard session, so a pong proves a completed handshake (a disco ping does not).
reach() {
  local ip; ip=$(docker exec "$n-$2" tailscale ip -4)
  for _ in 1 2 3; do
    if docker exec "$n-$1" tailscale ping --tsmp --c 1 --timeout 5s "$ip" 2>&1 | grep -q '^pong'; then echo "ok   $1 -> $2"; return; fi
    sleep 2
  done
  echo "FAIL $1 -> $2: no answer through WireGuard"; failures=$((failures + 1))
}
protocol() {
  local got; got=$(docker exec "$n-$1" tailscale status --json \
    | jq -r --arg h "$2" '.Peer[] | select(.HostName == $h) | (.LastProtocol // .Protocol // "none")')
  if [ "$got" = "$3" ]; then echo "ok   $1 -> $2 handshake $got"
  else echo "FAIL $1 -> $2 handshake is '$got', expected '$3'"; failures=$((failures + 1)); fi
}
reach newa newb; reach newa old; reach old newb
protocol newa newb wg-v1-ts-pqh-v1
# The fallback is silent by design: with an older peer the session is classical, and only this field says so.
protocol newa old wg-v1
echo "$failures failure(s)"
[ "$failures" -eq 0 ]
