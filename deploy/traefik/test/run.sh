#!/usr/bin/env bash
# The chart on a real (throwaway) cluster: post-quantum TLS, sticky sessions, pod loss, long-lived sockets, and
# what it may NOT read. Needs kubectl on a disposable cluster, helm, docker and python3 + websocket-client.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); host=portal.example.com; failures=0
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; failures=$((failures + 1)); }
case $(kubectl config current-context) in kind-*) ;; *) echo "refusing: the current context is not a kind cluster"; exit 2 ;; esac
kubectl create namespace app; kubectl create namespace undeclared
tmp=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$tmp/k" -out "$tmp/c" -subj "/CN=$host" -addext "subjectAltName=DNS:$host" 2>/dev/null
kubectl -n app create secret tls tls --cert="$tmp/c" --key="$tmp/k"
kubectl apply -f "$here/app.yaml"
install() { helm upgrade --install edge "$here/../helm" -n edge --create-namespace --set enabled=true --set ingressClass=traefik \
  --set 'namespaces={app}' --set service.type=ClusterIP --set drainSeconds=5 --wait --timeout 180s "$@" >/dev/null; }
forward() { [ -z "${pf:-}" ] || { kill "$pf"; wait "$pf" 2>/dev/null || true; }
  kubectl -n edge port-forward svc/edge-traefik 18443:443 18080:80 >/dev/null & pf=$!
  for _ in $(seq 1 30); do curl -sk -o /dev/null --max-time 2 "https://127.0.0.1:18443/" && return; sleep 1; done; echo "SETUP no port-forward"; exit 2; }
req() { curl -sk --max-time 10 --resolve "$host:18443:127.0.0.1" "$@"; }
who() { req "$@" "https://$host:18443/" | sed -n 's/^Hostname: //p'; }
tls() { docker run --rm --network host alpine/openssl:3.5.4 s_client -connect 127.0.0.1:18443 -servername "$host" -groups "$1" </dev/null 2>&1; }
install; kubectl -n app rollout status deploy/who --timeout=120s >/dev/null; forward
for _ in $(seq 1 30); do [ -n "$(who)" ] && break; sleep 1; done

out=$(tls X25519MLKEM768 || true); grep -q 'Negotiated TLS1.3 group: X25519MLKEM768' <<<"$out" && ok "hybrid TLS negotiated" || { bad "hybrid TLS refused"; tail -5 <<<"$out"; }
out=$(tls X25519 || true); grep -qE '(Server Temp Key|Peer Temp Key): X25519|group: X25519$' <<<"$out" && ok "an older client still connects" || { bad "X25519 refused by default"; tail -15 <<<"$out"; }
code=$(curl -s -o /dev/null -w '%{http_code}' --resolve "$host:18080:127.0.0.1" "http://$host:18080/"); [ "$code" = 308 ] && ok "http redirects to https" || bad "http answered $code, expected 308"

req -D "$tmp/h" -o /dev/null "https://$host:18443/"; grep -qix $'strict-transport-security: max-age=31536000; includesubdomains\r*' "$tmp/h" && ok "https carries HSTS" || { bad "no HSTS on https"; cat "$tmp/h"; }
[ "$(grep -ci '^strict-transport-security:' "$tmp/h")" = 1 ] && ! grep -qi '^server:' "$tmp/h" && ok "one HSTS header, no Server header" || { bad "duplicate HSTS or a Server header"; cat "$tmp/h"; }

# A certificate's HTTP-01 challenge for a host that is live here. It is asked over plain http, and a redirect is followed
# to https without checking the certificate, which is what Let's Encrypt does.
kubectl -n app wait --for=condition=Ready pod/acme-solver --timeout=60s >/dev/null
acme() { curl -skL --max-time 10 --connect-to "$host:80:127.0.0.1:18080" --connect-to "$host:443:127.0.0.1:18443" "http://$host/.well-known/acme-challenge/$1" | sed -n 's/^Hostname: //p'; }
got=$(acme token); [ "$got" = acme-solver ] && ok "an ACME challenge reaches the solver" || bad "the ACME challenge was answered by '$got'"
got=$(acme other); [ -n "$got" ] && [ "$got" != acme-solver ] && ok "another path still reaches the app" || bad "another path was answered by '$got'"

# Without a cookie both pods answer: the control that makes the stickiness below mean something.
[ "$(for _ in $(seq 1 20); do who; done | sort -u | wc -l | tr -d ' ')" = 2 ] && ok "no cookie: both pods answer" || bad "no cookie: not both pods answer"
jar=$tmp/jar; first=$(who -c "$jar"); grep -q MEMEX_AFFINITY "$jar" && ok "the affinity cookie is set" || bad "no MEMEX_AFFINITY cookie"
same=$(for _ in $(seq 1 30); do who -b "$jar"; done | sort | uniq -c | awk '{print $1":"$2}' | xargs); [ "$same" = "30:$first" ] && ok "30 of 30 requests stay on the pod" || bad "sticky requests spread: $same"
kubectl -n app scale deploy/who --replicas=4 >/dev/null; kubectl -n app rollout status deploy/who --timeout=120s >/dev/null; sleep 3
same=$(for _ in $(seq 1 30); do who -b "$jar"; done | sort -u | xargs); [ "$same" = "$first" ] && ok "scaling up moves no session" || bad "scaling up moved the session: $same"

# --- deploy/second-entry: the portal's three Ingresses (web, MCP, gRPC) for one host, as an estate renders them.
r=routes.example.com
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$tmp/rk" -out "$tmp/rc" -subj "/CN=$r" -addext "subjectAltName=DNS:$r" 2>/dev/null
kubectl -n app create secret tls routes --cert="$tmp/rc" --key="$tmp/rk"
helm upgrade --install second "$here/../../second-entry/helm" -n app --set enabled=true --set className=traefik --set service.name=who \
  --set "hosts[0].host=$r,hosts[0].tlsSecret=routes,hosts[0].cookieName=PORTAL_AFFINITY" --set grpcPath=/grpcbin.GRPCBin/DummyBidirectionalStreamStream >/dev/null
rq() { curl -sk --max-time 60 --resolve "$r:18443:127.0.0.1" "$@"; }
name() { sed -n 's/^Hostname: //p'; }
# Three Ingresses: Traefik may load one before another, so wait for the web route as well as MCP's.
for _ in $(seq 1 30); do [ -n "$(rq "https://$r:18443/mcp" | name)" ] && [ -n "$(rq "https://$r:18443/" | name)" ] && break; sleep 1; done
[ "$(for _ in $(seq 1 20); do rq "https://$r:18443/" | name; done | sort -u | wc -l | tr -d ' ')" -gt 1 ] && ok "second entry: the web route spreads without a cookie" || bad "second entry: the web route did not spread"
rq -D - -o /dev/null "https://$r:18443/" | grep -i '^set-cookie: PORTAL_AFFINITY=' >"$tmp/ck" || true
grep -qi '; *Secure' "$tmp/ck" && grep -qi '; *HttpOnly' "$tmp/ck" && ok "its session cookie is Secure and HttpOnly" || bad "session cookie: $(sed 's/=[^;]*;/=*;/' "$tmp/ck")"
got=$(for _ in $(seq 1 10); do for p in /mcp /mcp/x /register /authorize /token; do rq "https://$r:18443$p" | name; done; done | sort | uniq -c | awk '{print $1}' | xargs)
[ "$got" = 50 ] && ok "MCP and its sign-in stay on one pod, with no cookie" || bad "MCP requests spread over pods: $got"
rq -H 'X-Forwarded-For: 203.0.113.9' -H 'X-Forwarded-Proto: http' -H 'X-Forwarded-Host: evil.example.com' "https://$r:18443/" >"$tmp/fw"
grep -qi '^X-Forwarded-Proto: https' "$tmp/fw" && ! grep -qE '203\.0\.113\.9|evil\.example\.com' "$tmp/fw" && ok "a client cannot forge the forwarded headers" || { bad "forged forwarded headers reached the app"; grep -i forwarded "$tmp/fw"; }
head -c 99000000 /dev/zero >"$tmp/under"
up() { rq -o /dev/null -w '%{http_code}' --data-binary "@$1" "https://$r:18443$2"; }
for p in / /mcp; do a=$(up "$tmp/under" $p); [ "$a" = 200 ] && ok "$p takes a 99 MB upload" || bad "$p answered $a to 99 MB"; done
for i in 1 2 3 4 5 6; do up "$tmp/under" / >"$tmp/up$i" & ups[i]=$!; done; for i in 1 2 3 4 5 6; do wait "${ups[i]}" || true; done
got=$(for i in 1 2 3 4 5 6; do cat "$tmp/up$i"; echo; done | sort -u | xargs); restarts=$(kubectl -n edge get pods -l app.kubernetes.io/name=traefik -o jsonpath='{.items[*].status.containerStatuses[*].restartCount}')
[ "$got" = 200 ] && [ "$(tr -d ' 0' <<<"$restarts")" = "" ] && ok "six 99 MB uploads at once, no controller restart" || bad "parallel uploads: answers $got, controller restarts $restarts"

# --- deploy/second-route: one host, two Services by path, bodies of any size.
g=registry.example.com
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "$tmp/gk" -out "$tmp/gc" -subj "/CN=$g" -addext "subjectAltName=DNS:$g" 2>/dev/null
kubectl -n app create secret tls registry --cert="$tmp/gc" --key="$tmp/gk"
helm upgrade --install plain "$here/../../second-route/helm" -n app --set enabled=true --set className=traefik --set host=$g --set tlsSecret=registry \
  --set 'routes[0].path=/auth,routes[0].service=acme-solver,routes[0].port=8089,routes[1].path=/,routes[1].service=who,routes[1].port=8080' >/dev/null
gq() { curl -sk --max-time 60 --resolve "$g:18443:127.0.0.1" "$@"; }
for _ in $(seq 1 30); do [ -n "$(gq "https://$g:18443/v2/" | name)" ] && break; sleep 1; done
got=$(gq "https://$g:18443/auth?service=x" | name); [ "$got" = acme-solver ] && ok "second route: /auth reaches its own Service" || bad "second route: /auth was answered by '$got'"
got=$(gq "https://$g:18443/v2/" | name); [ -n "$got" ] && [ "$got" != acme-solver ] && ok "second route: / reaches the other Service" || bad "second route: /v2/ was answered by '$got'"
# Sent in chunks with no length, as an image client sends a layer.
got=$(head -c 300000000 /dev/zero | gq -T - -o /dev/null -w '%{http_code}' "https://$g:18443/v2/"); [ "$got" = 200 ] && ok "second route: a 300 MB chunked upload" || bad "second route: 300 MB answered $got"

# Native gRPC on the same host: a two-way stream still answers after 75 s of silence.
python3 - "$r" "$tmp/rc" <<'PY' >"$tmp/grpc" 2>&1 & grpc=$!
import queue, sys, time, grpc
opts = [("grpc.ssl_target_name_override", sys.argv[1]), ("grpc.default_authority", sys.argv[1])]
raw, q = (lambda b: b), queue.Queue()
with grpc.secure_channel("127.0.0.1:18443", grpc.ssl_channel_credentials(open(sys.argv[2], "rb").read()), opts) as ch:
    call = ch.stream_stream("/grpcbin.GRPCBin/DummyBidirectionalStreamStream", raw, raw)(iter(q.get, None), timeout=120)
    q.put(b""); next(call); time.sleep(75); q.put(b""); next(call); q.put(None)
PY

# A socket stays open through 75 s of silence (Traefik's default would be 60 s) and still echoes.
python3 - "$host" <<'PY' && ok "a WebSocket survives 75 s of silence" || bad "the WebSocket did not survive 75 s of silence"
import socket, ssl, sys, time, websocket
ws = websocket.create_connection(f"wss://{sys.argv[1]}:18443/echo", socket=ssl._create_unverified_context().wrap_socket(
    socket.create_connection(("127.0.0.1", 18443), 10), server_hostname=sys.argv[1]), timeout=15)
ws.send("one"); assert ws.recv() in ("one", b"one"); time.sleep(75); ws.send("two"); assert ws.recv() in ("two", b"two")
PY

wait "$grpc" && ok "a gRPC stream on the same host survives 75 s of silence" || { bad "the gRPC stream did not survive"; tail -5 "$tmp/grpc"; }

# The pod goes away: the same cookie must reach a live pod, and then stay there.
kubectl -n app delete pod "$first" --wait=false >/dev/null; errors=0; next=""
for _ in $(seq 1 30); do next=$(who -b "$jar" -c "$jar" || true); [ -n "$next" ] || errors=$((errors + 1)); [ -n "$next" ] && [ "$next" != "$first" ] && break; sleep 0.5; done
[ -n "$next" ] && [ "$next" != "$first" ] && ok "after pod loss the session moves ($errors failed request(s))" || bad "after pod loss no other pod answered"
same=$(for _ in $(seq 1 30); do who -b "$jar"; done | sort -u | xargs); [ "$same" = "$next" ] && ok "and stays on the new pod" || bad "after pod loss the session wanders: $same"

code=$(curl -s -o /dev/null -w '%{http_code}' --resolve "other.example.com:18080:127.0.0.1" http://other.example.com:18080/); [ "$code" = 404 ] && ok "an undeclared namespace is not served" || bad "undeclared namespace answered $code"
sa=system:serviceaccount:edge:edge-traefik
[ "$(kubectl auth can-i list secrets -n app --as $sa)" = yes ] && ok "reads secrets in the declared namespace" || bad "cannot read the declared namespace"
[ "$(kubectl auth can-i list secrets -n kube-system --as $sa || true)" = no ] && ok "reads no other secrets" || bad "can read kube-system secrets"

[ "$failures" = 0 ] || { kubectl -n edge logs -l app.kubernetes.io/name=traefik --tail=30; }
echo "$failures failure(s)"; [ "$failures" -eq 0 ]
