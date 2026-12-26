# Traefik: an ingress controller with post-quantum TLS

Serves HTTPS with the hybrid key exchange `X25519MLKEM768`, so traffic recorded today cannot be decrypted by a
later quantum computer. Clients that do not know the hybrid fall back to X25519. The certificate and its signature
stay classical: they only matter while a connection is being made.

It reads ingress-nginx annotations, so an Ingress moves here by changing `ingressClassName`, and back the same way.
It runs beside the existing controller and is never the default class.

## Values

| Value | Meaning |
|---|---|
| `ingressClass` | the class it serves; an nginx class is refused |
| `namespaces` | the only namespaces it reads. It has no cluster-wide permission on Secrets. A namespace must exist first; adding one restarts the pods |
| `service.type`, `service.annotations` | public or internal load balancer, or `ClusterIP` |
| `readTimeout` | how long a client may be silent while sending (3600 s; Traefik's default is 60 s) |
| `hstsSeconds` | `Strict-Transport-Security` on every HTTPS answer (one year, with subdomains, as ingress-nginx sends by default); 0 sends none |

## It cannot require the hybrid

Traefik 3.8 gives every host it reads from nginx annotations its own TLS options with the defaults, so a global
`curvePreferences: [X25519MLKEM768]` is accepted and then refuses nobody (measured on 3.8.3). The chart therefore
offers no such value.

## Differences from nginx

- `affinity-mode` and `session-cookie-change-on-failure` are not read. The test measures what a session does
  instead: it stays on its pod, also when pods are added, and moves once to a live pod when its own goes away.
- Traefik adds no `Strict-Transport-Security` by itself; the chart does (`hstsSeconds`). It also removes the backend's
  `Server` header, as nginx does.
- `proxy-body-size` is applied only together with `proxy-request-buffering: "on"`, which spools every upload to the
  controller first. Without it nothing here limits an upload (measured on 3.8.3): the application must, as the portal
  does (Kestrel's 30 MB, and its own limit on each upload route).
- nginx marks the session cookie `Secure` on an HTTPS request by itself; Traefik only with
  `session-cookie-secure: "true"`, so an Ingress that moves needs that annotation.
- The session cookie is Traefik's own, so a host's open sessions are re-assigned once when it moves.

## Moving a host

1. Apply the chart beside the current controller. Add its namespace to the backend's `NetworkPolicy`, where one
   names the ingress namespace.
2. **Certificates:** cert-manager's HTTP-01 challenge must be answered by the controller the host's DNS points at.
   Give the host an issuer whose solver uses this class (or DNS-01) before its next renewal.
3. Add a second Ingress for the host with this class, and test it against the new address without touching DNS:
   `curl --resolve <host>:443:<new address> https://<host>/`.
4. Point the host's DNS at the new address. Going back is the old DNS value; keep the old Ingress until then.
5. Check: `openssl s_client -connect <host>:443 -groups X25519MLKEM768` (OpenSSL 3.5 or newer).

`test/run.sh` runs all of the behaviour above on a throwaway cluster in CI.
