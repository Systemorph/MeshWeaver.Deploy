# incoming-gate — the one public intake for webhook deliveries and machine calls

**Every delivery the internet sends the estate (GitHub webhooks, Microsoft Graph change notifications) enters
through this gate, on its own public name, and nothing else.** The gate verifies each delivery, writes it to a
durable queue, answers the sender at once, and delivers it with retries over the private network
(`deploy/headscale/`) to the target's private name. The receivers keep their own signature checks: the gate
forwards the original body and headers and re-signs nothing.

> **Owner decision, 2026-11-30:** no webhook or public route may reach the estate through any
> `*.systemorph.com` name. Every inbound delivery from the internet enters through ONE separate gate on its own
> public name (`hooks.meshweaver.cloud`), which *"we need to control dev process"*, and publishes over the
> private network to the control instance.
>
> Design of record: MeshWeaver.Plugins → `Hosting/ControlTailnetOnly.md` §7 (7.1 what still reaches the public
> names, 7.2 the gate, 7.3 hosted runners on the network, 7.4 the order of the move).

## The request flow

```mermaid
flowchart LR
    GH["GitHub<br/>org + App webhooks"] -- "POST /github/&lt;target&gt;" --> I
    MS["Microsoft Graph"] -- "POST /graph/&lt;target&gt;" --> I
    I["public ingress controller<br/>TLS · source ranges · 25 MiB<br/>/github/ and /graph/ only"] -- ":8080<br/>(ingress namespace only)" --> G
    subgraph P["incoming-gate pod (one replica)"]
        G["gate<br/>verify → queue → 202"] --> Q[("SQLite queue<br/>on a kept volume")]
        Q --> W["worker per target<br/>retry · backoff · 7 days"]
        W -- "CONNECT 127.0.0.1:1055" --> T["tailscaled<br/>userspace"]
    end
    T -- "WireGuard" --> C["control<br/>control.net.&lt;domain&gt;:443"]
    KV[("Key Vault")] -. "CSI: secrets as files" .-> G
```

1. **Front.** The chart's Ingress (class `webapprouting.kubernetes.azure.com`, the public controller, which sees
   real client addresses) routes only the prefixes `/github/` and `/graph/` of `host`, admits only
   `ingress.sourceRanges` (`whitelist-source-range`; anything else is the controller's 403), caps the body at
   25 MiB and takes its certificate from `ingress.clusterIssuer`. Every other path on the host is the
   controller's 404. The gate enforces the same again: only `POST /github/<target>` and `POST /graph/<target>`
   of a declared target are served, everything else is 404; a body over 25 MiB is 413, one without a
   `Content-Length` 411.
2. **Verify, then answer at once.**
   - GitHub: `X-Hub-Signature-256` (HMAC-SHA256 over the raw body) is compared in constant time against every
     secret the target accepts (e.g. the org webhook's and the App's). Missing or wrong → `401`, recorded as
     `refused`.
   - Graph: a request carrying `validationToken` is answered `200 text/plain` with the decoded token
     immediately, before anything else (the subscription handshake). Every other request must be JSON whose
     every `value[].clientState` equals the target's clientState, else `401`, recorded as `refused`.
   - A delivery that passes is written to the queue (WAL, `synchronous=FULL`: on disk before the answer) and
     answered `202`, in milliseconds — well inside GitHub's 10 s and Graph's 3 s.
3. **Admission.** Per GitHub target, `events` (the admitted `X-GitHub-Event` kinds; `ping` is always admitted,
   so a webhook's own test proves the whole path) and optionally `repositories` (`repository.full_name`,
   case-insensitive; JSON or form-encoded deliveries). A delivery outside the policy is answered `202 ignored`,
   recorded as `ignored`, and never forwarded.
4. **Deliver.** One worker per target forwards each queued delivery to the target's `url` through tailscaled's
   outbound proxy (a `CONNECT` tunnel; TLS and SNI to the receiver, whose certificate is verified unless the
   target sets `insecureSkipVerify`). It sends the original body and, when present, `Content-Type`,
   `User-Agent`, `X-GitHub-Event`, `X-GitHub-Delivery`, `X-GitHub-Hook-ID`,
   `X-GitHub-Hook-Installation-Target-Type`, `X-GitHub-Hook-Installation-Target-ID`, `X-Hub-Signature-256`,
   `X-Hub-Signature` (Graph: `Content-Type`, `User-Agent`) — byte for byte, nothing else (no cookie, no
   authorization header). Redirects are not followed.
   - `2xx` → `delivered`.
   - a network error, `5xx` or `429` → retried, exponential backoff from `queue.backoffBaseSeconds` (5 s),
     doubling, capped at `queue.backoffMaxSeconds` (15 min), with up to 10 % jitter.
   - any other answer (`3xx`, `4xx`) → `failed`, permanently, with the status recorded (the receiver
     understood the request and refused it; repeating it would be refused again).
   - still undelivered after `queue.retentionDays` (7) → `lost`: recorded, logged as an ERROR naming the
     delivery, never dropped silently. Every body is dropped at 7 days; the record (without body) stays
     `queue.recordRetentionDays` (30).
5. **Every delivery is a record:** source, target, event kind, delivery id, received at, verdict
   (`accepted` / `ignored` / `refused`), state, attempts, delivered at, last status and last error. Refused and
   ignored deliveries are recorded without their body.
6. **Loud when it holds.** Every minute: a delivery undelivered for more than `alerts.undeliveredMinutes` (15),
   or a hold on for more than `alerts.holdMinutes` (60), is a `WARNING ALERT …` log line naming the kind and
   the delivery ids, and an entry in `/status` → `alerts`.

## Proxy targets — synchronous machine calls to control

> **Owner decision, 2026-11-30:** *"no more public access at all"* — no public route reaches the control
> instance through any systemorph name. The public repositories (core and this one) cannot use the in-cluster
> runners (the runner group refuses public repositories), so their CD jobs on GitHub-hosted runners reach control
> **through this gate** (chosen over per-job network keys and over moving the jobs to a private repository).

A target with `source: proxy` is served at `/<name>/<path>` and proxied **synchronously** to
`<upstream><path>` over the network — through tailscaled's CONNECT proxy, TLS and SNI to the receiver, its
certificate verified against the public roots plus `receiverCa` unless the target sets `insecureSkipVerify`, exactly
as the webhook forwarder does. Nothing is queued: the caller gets the receiver's answer or the gate's own.

```mermaid
flowchart LR
    R["CD job on a hosted runner"] -- "PUT /control/api/builds/seeds/…<br/>X-Seed-Signature / Bearer OIDC" --> I2
    I2["its OWN Ingress<br/>this target's ranges · its body limit · timeout + 5 s"] --> G
    G["gate: normalise → allowlist → hold? → slot?"] -- "CONNECT 127.0.0.1:1055" --> T["tailscaled"] -- WireGuard --> C["control.net…:443"]
```

1. **The path is normalised BEFORE it is matched** (`gate.normalise_path`), so no route can be escaped into
   another. Refused with `404`: anything outside RFC 3986 path characters (backslash, NUL, space, raw non-ASCII),
   a malformed escape, an escape of `/` `\` `.` `%` (so `%2f`, `%2e%2e` and a double-encoded `%252e` all fail) or
   of a control character, an escape that is not strict UTF-8 (overlong `%c0%ae`), an empty segment (`//`), a
   `.` or `..` segment (also `..;x`), and a first segment that is not the target's name byte for byte. A request
   target over 2048 bytes is `414`; a malformed query `400`. Every refusal first reads and drops a body within
   `maxBodyBytes`, so a caller still sending one gets the refusal rather than a reset connection. The path forwarded is the RAW path that was matched,
   with its query unchanged.
2. **The allowlist.** `routes` is a list of `{method, path}`: an exact path, or a prefix when it ends in `/`
   (`PUT /api/builds/seeds/` admits `PUT /api/builds/seeds/blobs/<digest>`, not `PUT /api/builds/seeds`). A method
   that does not match is `404`, as is every unlisted path. A route of `/` alone is refused (it would admit all).
3. **The caller's identity: `requireGitHubOidc`** (per target; `off` by default). Every proxy caller is a GitHub
   Actions job, so the gate can check WHO calls before anything is forwarded: the job's OIDC token in
   `Authorization: Bearer <JWT>` must carry an RS256 signature by one of GitHub's published keys
   (`https://token.actions.githubusercontent.com/.well-known/jwks` — cached, refetched after an hour or when a
   token names an unknown `kid`, at most every 30 s; fetched DIRECTLY, never through the network's proxy), `iss`
   `https://token.actions.githubusercontent.com`, an `aud` in `oidcAudiences`, a live `exp` (and `nbf`/`iat`) with
   60 s leeway, and a `repository_owner` in `oidcOwners` or a `repository_owner_id` in `oidcOwnerIds`. The
   algorithm is fixed (RS256: `none`, HMAC and every other `alg` are refused), a header that names its own key
   (`jku`, `jwk`, `x5u`) or a `crit` is refused, and a key under 2048 bits is never used. The verifier is the
   standard library (`app/github_oidc.py`): RSASSA-PKCS1-v1_5 verification rebuilds the one encoding a SHA-256
   digest may have and compares it whole, so there is no lenient parser to forge against.
   - `log`: verify, RECORD the verdict, forward anyway — the mode a target runs in while its callers move to
     sending tokens. `/status` → `proxy.<target>.githubOidc` counts `verified` / `missing` / `invalid` per route
     and lists the distinct callers (the repository, workflow ref and event when verified; the reason and the
     `User-Agent` otherwise), newest first.
   - `enforce`: anything but a verified token is `401` + `WWW-Authenticate: Bearer` at the gate — for EVERY path,
     listed or not, so an unauthenticated caller learns nothing of the allowlist — and nothing reaches the
     upstream. A verified caller still meets the allowlist (`404` off it).
   - The check comes AFTER the request-target checks (`414`, an unnormalised path `404`, a malformed query
     `400`) and BEFORE the allowlist, the size and the hold.
   - `Authorization` then travels on UNCHANGED, and the receiver keeps authenticating every route itself (HMAC
     `X-Signature-*` / `X-Seed-Signature` / `X-Hub-Signature-256`, or the same OIDC token for the routes that read
     it — admission, combo verification, the build API). That is safe on control: its default scheme is the
     cookie, its Bearer readers act only on its own `mw_` API tokens and ignore any other Bearer, and its webhook
     inbox stores no `Authorization` (`WebhookInbox.DropHeader`). A caller that already sends `Authorization` of
     another kind (an `mw_` API token, Basic) sends the OIDC token in the gate's OWN header instead,
     `X-Gate-Authorization: Bearer <JWT>`: the gate reads it first and never forwards it (on every target, in
     every mode), so the receiver sees exactly the `Authorization` the caller meant for it. A caller with nothing
     of its own in `Authorization` may use either.
   - The token is never logged or recorded: a record carries the verdict label only.
   - **`oidcAllow` — callers that hold no GitHub Actions token** (an Azure DevOps pipeline, a portal outside the
     cluster, a job of another estate) are admitted by their OWN credential instead, one rule per route, and only
     when the token is missing or invalid. Each rule names one `{method, path}` inside the target's `routes` and
     exactly one of:
     - `signature: { secrets: [<vault object>…] }` — `X-Hub-Signature-256: sha256=<hex>`, HMAC-SHA256 of the RAW
       body with one of those secrets (the receiver's own pairing, e.g. control's platform webhook secret, so the
       caller changes nothing). The gate reads the body first — at most the rule's `maxBodyBytes`, default 1 MiB;
       a larger one is not verified — checks it, and forwards exactly those bytes with the signature header
       unchanged. The secrets are vault objects mounted as files like every other.
     - `sources: [<CIDR>…]` — the client address (the controller's `X-Real-IP` from `controllerCidrs`, never a
       header from anyone else); `/0` is refused.
     Under `enforce` a request the rule does not admit is `401` exactly as an unverified caller is — decided
     before the hold, the size limit and the framing checks, so it learns nothing more — and nothing reaches the
     upstream. Two rules whose routes overlap are refused (one request, one rule), and `maxBodyBytes` on an address
     rule is refused (it reads no body). Under `log` the same decision is RECORDED and everything is forwarded: `/status` →
     `proxy.<target>.githubOidc.byRoute` counts `allowed` apart from `missing` / `invalid`, `allow` lists the
     rules, and a caller a rule saw but did not admit carries `[allow <rule>: no signature | signature does not
     match | source not listed]` in its label — so the log says who `enforce` would refuse before it does. A
     rule on a target with `requireGitHubOidc: off` is refused (it would admit nothing new).
4. **Headers, towards the receiver:** everything the caller sent, except the hop-by-hop headers (and any the
   `Connection` header names), `Host` (set to the upstream's host), `Content-Length` (re-sent as read), `Expect`,
   `Cookie`, and every forwarding header the CLIENT claimed — `X-Forwarded-*`, `Forwarded`, `X-Real-IP`. The gate
   then adds `X-Forwarded-For: <client>`, `X-Forwarded-Proto: https` and `X-Forwarded-Host: <host>`. The client
   is the SOCKET peer; behind the ingress controller that is the controller, so `ingress.controllerCidrs` names
   the controller's pod range, and from a peer in it the gate takes the controller's own `X-Real-IP` instead.
   A header from any other peer is never believed.
5. **Headers, towards the caller:** the receiver's status and headers, minus hop-by-hop headers (and those its
   `Connection` names), `Server`, `Date`, `Content-Length` (set by the gate) and anything named `Set-Cookie`.
6. **Limits** (per target): `maxBodyBytes` (default 32 MiB; over it `413`; a chunked request body `411` — the
   ingress buffers bodies and sends a length), `maxResponseBytes` (default 32 MiB; a larger DECLARED answer is
   `502` and nothing is relayed; an answer without a length is relayed up to the cap and then the connection is
   cut, recorded `truncated`), `timeoutSeconds` (default 120; no answer in time `504`), `maxConcurrent` (default 32
   in flight; one more is answered `503` + `Retry-After: 5` at once, never queued). A receiver that cannot be
   reached (the network, the tunnel, TLS) is `502`. The request body and the answer are STREAMED in 64 KiB
   chunks, so memory does not grow with the body.
   The package seed is the one caller with large bodies: it splits a package into parts of at most 24 MiB
   (`.github/scripts/nuget-seed.py` `PART_BYTES`), and its self-test holds that at three quarters of
   `PROXY_MAX_BODY` — a part sized for control's former 100m public ingress (64 MiB) sent a 36 MiB package whole
   and was answered `413` on every seed run from 2026-12-07 to 2026-12-14.
7. **Hold:** while the hold is on (values or the file) every proxied route answers `503` + `Retry-After: 30` —
   they are synchronous, so nothing is queued for later.
8. **Every proxied request is a record** in the same table (`source: proxy`): method + matched route (or
   `(no route)`), verdict (`proxied` / `refused`), state (`proxied`, `refused`, `held`, `saturated`,
   `unreachable`, `timeout`, `truncated`), the status answered, the duration (`durationMs`) and the caller
   verdict (`auth`, under `requireGitHubOidc`). Never a body, a token, a
   header or a query. `/status` → `proxy.<target>` counts them by state and by status class, with `inFlight` and
   `maxConcurrent`; `recent[]` lists them beside the deliveries. The record is written AFTER the answer has ended:
   an answer without a length ends only with its connection, and a busy queue must not hold that open
   (MeshWeaver#10054).

**Sizing.** Measured ~85 000 `PUT /api/builds/seeds` a week from hosted runners — about 0.14 a second on average,
in bursts per CD run. The server is threaded (a thread per connection), each target holds at most
`maxConcurrent` requests in flight (32 by default), and bodies stream, so a burst costs threads and sockets, not
memory; one more than the bound is an immediate `503` the caller retries. The record is one SQLite row per
request (~85 000 a week, deleted at `queue.recordRetentionDays`).

**Its own Ingress, its own ranges.** nginx applies `whitelist-source-range` per Ingress object, so each proxy
target renders its OWN Ingress (`<fullname>-<target>`, path `/<target>/`) with its own `sourceRanges`, its own
`proxy-body-size` (= `maxBodyBytes`) and read/send timeouts (`timeoutSeconds` + 5), while the webhook prefixes
keep GitHub's and Graph's hook ranges on the main Ingress. The proxy Ingress names the same TLS secret but no
cert-manager issuer — the main Ingress's certificate fills it, and two Ingresses claiming one secret would fight
over its Certificate. Hosted runners come from all of Azure, so a target may instead set `allowAnySource: true`
with a required `reason` (rendered as the annotation `meshweaver.io/any-source-reason`): the receiver
authenticates every route by HMAC or OIDC, and `requireGitHubOidc: enforce` refuses every caller that is not a
declared owner's workflow at the gate, so the address check is **defence in depth**, never the authentication.
Without `allowAnySource`, a `/0` range is refused exactly as for webhooks.

**A rate limit per client address.** Every proxy Ingress carries nginx's `limit-rps`, `limit-burst-multiplier` and
`limit-connections` (chart default `proxyRateLimit`: 20 requests a second with a burst of 100, 32 connections;
a target's own `rateLimit` overrides any of the three). The controller keys them on the real client address and
answers an excess `503` before it costs the gate a thread — what a scanner or a flood meets first. The webhook
Ingress has no limit: GitHub does not redeliver a refused delivery.

### Who calls it

The callers on the default branches, all reaching control as `https://hooks.meshweaver.cloud/control/<path>`:

| Caller | Routes |
|---|---|
| core `main-cd.yml`: `portal-image-mirror`, `migration-image`, `control-promote`, `plugin-test-image`, `core-tests-image-mirror`, `promote`, `arm` | `POST /api/registry-maintenance/admission` (`registry-publish-admission.sh`) |
| core `main-cd.yml`: `control-first`, `first-instance-first` | admission, `GET /api/version`, `POST /api/hooks/Hosting/PlatformBuilds` |
| core `main-cd.yml`: `image-closure-record` | `POST /api/hooks/Admin/ImageClosures` |
| core `main-cd.yml` `arm`, `control-always-latest.yml` | `GET /api/version`, `GET /health` |
| core `node-repo-ci-failure.yml` (the report) | `POST /api/hooks/Hosting/PlatformBuilds` |
| core `dotnet-test` admission | `GET /api/builds/queue`, the hooks |
| core `build-follow`, `host-shard-results`, `host-build-outputs` | `GET /api/builds/…` with OIDC (audience = the API origin) |
| this repository `nuget-seed.yml` `seed` | `GET /api/builds/channels/{ch}/set`, `GET /api/builds/seeds/…`, `PUT /api/builds/seeds/blobs/*`, `PUT` the manifest |
| this repository `build-host.yml` `image` | admission |
| this repository `handover`, `build-host-stable.yml` | `POST /api/hooks/Hosting/…` |

Every caller takes its base from ONE place: core's `.github/control-instance.json` `url`
(`https://hooks.meshweaver.cloud/control`) or the variables `CONTROL_WEBHOOK_URL` / `BUILD_WEBHOOK_URL`
(`https://hooks.meshweaver.cloud/control/api/hooks/Hosting/PlatformBuilds`). The validators still require
https and pin the host AND the base path: core's `check-control-webhook-url.py` (exact equality with the
declaration), `ci-failure-ledger.py --expected-host` / `cap-debt-triage.py --control-webhook-host`
(`hooks.meshweaver.cloud/control`), and this repository's `case` guards in `build-host.yml`,
`build-host-stable.yml`, `nuget-seed.yml` and `build-host-deploy-test-switch.yml`. **The OIDC audience a job
requests is unchanged** — `https://control.systemorph.com`, control's identifier, not its address (core
`build-follow.py` `PROXY_AUDIENCES`): the receiver checks the audience it declares, and the gate passes the
`Authorization` header through untouched.

Not on the route list, so the gate answers them 404 (named, no workaround): `build-host-deploy-test-switch.yml`
`POST /api/builds/probes` (the lane is declared OFF in `.github/deploy-test-switch.json`); core's
`node-repo-cap-debt.yml`, which calls control's MCP (`<mesh-url>/mcp`) — its callers are private repositories;
and the human links a summary prints (`/Hosting/Builds/<repo>/<sha>`), which people open on
`control.net.meshweaver.cloud`.

The gate never logs a secret, a signature, a body or a query string (the access log is off: a
`validationToken` travels in the query). The network join is not a precondition for accepting: the gate starts
first and queues while tailscaled joins (or while the network is down); forwarding retries until it carries.

## What runs

| Object | Why |
|---|---|
| `Deployment` (one replica, `Recreate`) | the queue is one SQLite file on a `ReadWriteOnce` volume; the old pod releases it before the new one opens it. Ready when the queue answers, not when the network is joined. |
| `PersistentVolumeClaim` (`helm.sh/resource-policy: keep`) | the queue and the hold file; an uninstall keeps undelivered deliveries |
| `ConfigMap` | the gate's config: targets, policy, hold, retention — and the PATHS of the secret files, never a value |
| `SecretProviderClass` | every secret is a Key Vault object (by NAME in the values) mounted as a FILE; no `secretObjects`, so no value is synced into a Kubernetes Secret |
| `Service` | the delivery port 8080 only; the status port 8081 is in no Service |
| `Ingress` | the public name, the two prefixes, the source ranges, 25 MiB, cert-manager |
| `Ingress` per proxy target (only when one is declared) | `/<target>/`, that target's ranges (or none, with `allowAnySource` + `reason`), its body limit and timeouts, the main certificate's secret |
| `NetworkPolicy` | in: port 8080 from the public ingress controller's namespace only (no rule admits 8081); out: DNS, and HTTPS/HTTP/UDP to PUBLIC IPv4 addresses only (the control server, DERP relays, STUN, WireGuard peers) — deliveries and proxied requests leave only inside WireGuard. **IPv4 only, deliberately:** the reference cluster is single-stack IPv4 (`networkProfile.ipFamilies = ["IPv4"]`); a DUAL-STACK cluster also needs an IPv6 `ipBlock` (`::/0` except `fc00::/7`, `fe80::/10`, same ports) or the control server, DERP and STUN are unreachable over IPv6 |

The pod runs as uid 65532 on a read-only root with no capabilities and no service-account token. The image is
Python's standard library plus the stock Tailscale client (`tailscale/tailscale:v1.106.6`, the one
`tailnet-bridge` pins), both bases pinned by digest; the chart runs `image.repository@image.digest` only.

🚨 **Server first.** From client line 1.106 on, the control server must run **Headscale 0.29.8 or newer** before this
image is deployed: an older server leaves a 1.106 client and an older device unable to connect at all. Nothing in the
chart can check the server's version. Details: [`deploy/headscale/README.md`](../headscale/README.md), *Post-quantum handshakes*.

## The values

Reference values with neutral placeholders: [`helm/values.yaml`](helm/values.yaml). An installation's real
values (host, vault, identities, ranges, targets) live in the estate's private deployments repository.

| Value | Meaning |
|---|---|
| `image.repository`, `image.digest` (required), `image.tag` (optional, `<line>-<sha7>`) | the published image, run by digest |
| `host` | the public name (lower-case DNS name), e.g. `hooks.example.com` |
| `ingress.className` | default `webapprouting.kubernetes.azure.com` (the public controller) |
| `ingress.clusterIssuer` / `ingress.tlsSecret` | the certificate |
| `ingress.sourceRanges` | the CIDRs deliveries may come from: GitHub's `meta` API `hooks` ranges and Microsoft Graph's published ranges |
| `keyVault.vaultName`, `.tenantId`, `.identityClientId` | the vault and the CSI add-on's identity |
| `network.loginServer`, `network.hostname` | the control server and this gate's machine name (tag it `tag:incoming-gate`; the network policy's one rule is `tag:incoming-gate → tag:control-entry:443`) |
| `network.authKey.keyVaultObject` **or** `.existingSecret` | the pre-auth key: a vault object, or the control server's declared key Secret (`deploy/headscale` → `preauthKeys`, which its sidecar keeps valid; declare it reusable + ephemeral) |
| `targets[]` | `name` (path segment), `source` (`github` / `graph` / `proxy`), `url` (https on the network), `secrets[]` (github: vault object names; any may sign), `events[]`, `repositories[]`, `clientState` (graph: vault object name), `insecureSkipVerify`, `connectVia` (see below) |
| `targets[]` with `source: proxy` | `upstream` (`https://<host>[:port]`, no path), `routes[]` (`{method, path}`), `sourceRanges[]` **or** `allowAnySource: true` + `reason`, `maxBodyBytes` (32 MiB), `maxResponseBytes` (32 MiB), `timeoutSeconds` (120), `maxConcurrent` (32), `insecureSkipVerify` — see *Proxy targets* |
| `ingress.controllerCidrs` | the public controller's pod CIDR(s): the peers whose `X-Real-IP` names the client of a proxied request (empty: the socket peer) |
| `targets[].connectVia` | optional, any target: `<dns-name>[:port]` the TCP connection (tailscaled's CONNECT) goes to instead of the url's host. TLS SNI, the certificate check and the `Host` header still name the url's host. Use it for a name the network serves through ANOTHER member's TCP forward (Headscale `dns.extraRecords`, e.g. a second instance behind control's entry node): tailscaled's userspace proxy resolves only peer names itself and sends any other name to the system resolver, which may answer an address the network cannot route (measured 2026-12-01: `Tunnel connection failed: 500` for such a name). Never an address |
| `receiverCa.configMap`, `.key` | optional: a ConfigMap holding the PEM of a PRIVATE CA a receiver's certificate chains to; trusted in addition to the public roots, so the target keeps verifying instead of setting `insecureSkipVerify`. The CA is read when the pod starts and the chart never reads the ConfigMap's content, so the pod annotation `meshweaver.io/receiver-ca-ref` names WHICH ConfigMap and key it trusts — it is not a content checksum. **Rotating the CA needs a NEW ConfigMap name** (editing the old one in place reaches no running pod) |
| `hold` | `true` keeps every delivery queued |
| `queue.*`, `alerts.*` | retention (7 / 30 days), backoff (5 s → 15 min), forward timeout, alert thresholds (15 / 60 min) |
| `persistence.*`, `networkPolicy.ingressNamespaces`, `nodeSelector`, `tolerations`, `affinity`, `resources` | as named |

The chart refuses to render (naming why) when: there are no targets; a GitHub target has no secret or no
events; a Graph target has no clientState; a target URL is not https, or points at the gate itself; a target
name is not a DNS label or repeats; the image is not pinned by digest; there are no source ranges, or a range
is not a CIDR (octets 0–255, prefix ≤ 32; IPv6 lower-case, ≤ 8 groups, one `::`, prefix ≤ 128) or is the whole internet (any `/0`); an annotation overrides the allowlist or the body limit; the host is
not a lower-case DNS name; there is no TLS source, no vault, no https login server, not exactly one key source,
or no ingress namespace for the policy, or `networkPolicy.coordinationServer` is set with no `podLabels` or an
empty map (`matchLabels: {}` would admit egress to every pod of that namespace). For a proxy target, also when: it has no routes; a route's method is not
GET/HEAD/POST/PUT/PATCH/DELETE, its path has no leading `/`, is `/` alone or is not normalised (`..`, `.`, `//`,
`%`, `\`, a space, also `..;x` / `.;x` exactly as the gate refuses them); the upstream is not `https://<host>[:port]` without a path, its port is not 1–65535, or it is the gate itself; it is named
`github` or `graph`; it has no `sourceRanges` and no `allowAnySource`, a range is `/0` without `allowAnySource`,
or `allowAnySource` has no `reason`; a limit is not a positive whole number (the gate refuses the same at start); its
Ingress name `<fullname>-<target>` is over 63 characters; or an annotation overrides its body limit or timeouts,
or names a cert-manager issuer (`ingress.annotations` reaches every Ingress, and a second issuer on the shared
TLS secret would fight over its Certificate — the issuer is `ingress.clusterIssuer`, on the main Ingress only). Each refusal is tested (`test/chart/test-chart.sh`).

## The probes

`/healthz` on the admin port answers whether the queue file can be read, on a connection of its own: no
maintenance pass and no `/status` read can make it wait (WAL readers never wait for a writer). The start-up probe
allows five minutes (60 × 5 s, each answer within 5 s), because opening a queue that holds a week of bodies after an
unclean stop replays its write-ahead log first. The servers listen before the first maintenance pass runs; that pass
(expire, then the alerts) runs on the monitor thread, and the alerts read only indexed columns — the full-table
counts are computed for `/status` alone. Measured 2026-12-06 on a 1.9 GB queue: the old probe (1 s, 30 × 2 s,
answered behind the queue lock while start-up ran the alert pass with the full-table counts) killed a healthy gate
after 60 s; its restart listened 30 s after start.

The minute's pass holds the queue lock while it works, so each hold must stay short: every intake write waits behind
it. It drops the bodies that left the window from where the last pass stopped (`bodies_dropped_to` in `meta`), so it
visits only the rows that crossed the line since, in batches of 200 with the lock released in between, for at most
about 20 s a pass. The first pass on an existing queue has every older record to visit once and may need many minutes'
passes; until it is through, bodies stay a little past the window. The undelivered alert looks at the
front of each target's queue (200 due deliveries and 200 awaiting a retry), never at the whole backlog: until 2026-12-24 the pass read and sorted
every waiting delivery, so a backlog held the lock for more than a minute at a time and slowed the workers that had to
drain it. Before the mark, every pass read every older record
and held the lock for about 20 s of every 80, and GitHub recorded each delivery arriving meanwhile as failed after its
10 s, although the gate had queued and forwarded it (measured 2026-12-18; MeshWeaver#9376).

**Never add an index to the schema for this.** The schema runs when the queue opens, before the servers listen, and
building an index reads every row of a filled queue. A partial index over the bodies did that on 2026-12-24: the gate
did not answer within the five minutes, the kubelet stopped it, and only the second start got through. Building it after the start does
not help either: SQLite has one writer, so every delivery would wait for the build.

The queue file is not compacted, on purpose. Its size is the retention window: every accepted delivery keeps its
body for `queue.retentionDays` (re-delivery needs it), and the pages a body leaves when the window passes are reused
by new deliveries, so the file settles at about one window of traffic instead of growing. A `VACUUM` would rewrite
the whole file while holding the only writer, refusing deliveries for its duration; shortening the window for
delivered rows would remove the operator's re-delivery for them. Size the volume to the window instead
(`persistence.size`).

## Operator runbook

Operations on a running instance go through the control instance's Hosting API (`Hosting/InstanceAction`,
`ApplyChart` for a values change). The commands below run inside the pod (`kubectl exec deploy/<release>-incoming-gate -- …`)
and are the read and break-glass surface.

| Task | How |
|---|---|
| **Read the state** | `incoming-gate status` — counts by state, the oldest undelivered age, the hold and how long it has been on, the alerts, the 50 most recent records. The same JSON is `GET /status` on the pod's port 8081, which no Service and no network rule exposes. `/healthz` there is the probe. |
| **Hold** (control rolls or is paused) | the governed switch: `hold: true` in the values (an `ApplyChart`). The immediate switch: `incoming-gate hold on` (writes `HOLD` on the volume; survives a restart). Deliveries keep being accepted and queued. |
| **Release the hold** | `incoming-gate hold off` (removes the file) and/or `hold: false` in the values — either one on keeps the hold on. The queue drains in order of due time. |
| **Re-deliver** | `incoming-gate redeliver --delivery <X-GitHub-Delivery>`, `--row <id>`, or `--state failed` (also `lost`, `delivered`): back to `queued`, due now. Only an accepted delivery whose body is still held (inside the 7-day window) can be re-delivered. Past it, redeliver from the sender (GitHub → webhook → Recent Deliveries → Redeliver). |
| **A WARNING ALERT in the log** | read `incoming-gate status` → `alerts` and `recent[].lastError`: a network error (the gate has not joined, or the policy rule is missing) or a `5xx` (the receiver) is retried by itself; a `failed` delivery needs the receiver fixed, then `redeliver --state failed`. |
| **`volume` alert / `delivery NOT accepted: the queue is not writable`** | the queue volume is (nearly) full. Every accepted delivery keeps its body for `queue.retentionDays` whether delivered or not, so the volume must hold that many days of traffic (`persistence.size`; measured ≈ 350 MB a day, peak 550 MB). While full, every delivery is answered `503` and the sender does NOT retry by itself: grow `persistence.size` with an `ApplyChart` (the storage class must allow expansion), then redeliver the failed ones from the sender. A proxied request is still answered; only its record is lost (`record not written` in the log). A forward whose outcome cannot be written (`outcome NOT recorded` in the log) keeps it in memory and writes it before sending anything again, so while the process lives a delivered notification is not sent again and a retry keeps its backoff (the outcome is held in memory only: a restart while the volume is still full forwards that row once more, the ordinary at-least-once case every receiver already de-duplicates); a worker whose steps keep failing pauses with the same backoff (5 s → 15 min), not a fixed second. |
| **Rotate a webhook secret** | add the new vault object to the target's `secrets[]` first (both are accepted), switch the sender, then remove the old one. Files are re-read on every delivery; the CSI driver's rotation refreshes them. |

## Follow-up: file Feedback on control

*Not in v1 — named here so it is not forgotten.* §7.2 asks that a delivery still undelivered after 15 minutes,
or a hold longer than an hour, **files a `Feedback/Feedback` node on control** naming the source, kind and
delivery ids. v1 does the loud half only: the `WARNING ALERT` log line and `/status` → `alerts`
(`app/gate.py` → `check_alerts`, marked `TODO` there). The hook is `check_alerts`: it already computes every
alert with its delivery ids, once a minute. Filing needs a delivery path to control for the gate's own reports
and a credential that may create Feedback, which is a design decision for control, not for this chart.

## What is NOT in v1

- **Feedback filing on control** (above).
- **The source ranges are not refreshed automatically.** §7.2's scheduled job that reads GitHub's `meta` API
  (`hooks`) and Microsoft's Graph ranges and opens a pull request on change is a follow-up; until then
  `ingress.sourceRanges` is maintained in the estate's overlay.
- **Method filtering at the ingress.** The application-routing controller does not allow snippet annotations,
  so the controller forwards any method on the two prefixes and the gate answers everything but `POST` with
  404.
- **One replica.** The queue is one file; high availability would need a shared queue. A pod restart is a few
  seconds in which senders see connection errors and retry by themselves (GitHub: manual redelivery only).
- **No de-duplication.** A redelivery by the sender is forwarded again; the receivers are idempotent by
  delivery id where it matters.
- **No admission policy for Graph** beyond the clientState (a Graph target is one subscription's notifications).
- **Control's forward to the company instance** (§7.2, "GitHub goes to control only") is new code in control,
  not here.

## Tests

| Where | What |
|---|---|
| `test/test_gate.py` (image test stage), proxy | `normalise_path` against every escape (`../`, `%2e%2e`, `%2f`, `%5c`, `%252e`, `//`, backslash, NUL, overlong UTF-8, `..;`, absolute-URI and `*` forms); the allowlist (exact, prefix, prefix vs. parent and sibling, method mismatch → 404, never reaching the receiver) and the same attacks as raw requests; headers both ways (signature / OIDC / content type kept; client-claimed X-Forwarded-*, Forwarded, X-Real-IP, Cookie, hop-by-hop and Connection-named dropped; X-Forwarded-For the socket peer, a trusted controller's X-Real-IP, an untrusted peer's ignored; Server, Set-Cookie, Keep-Alive dropped on the way back); a 1 MiB body streamed byte for byte; HEAD; 413 / 411 / 414; response cap declared (502) and undeclared (cut); 502 unreachable, 504 timeout; hold 503 + Retry-After; saturation 503 + Retry-After and the slot released; the record (route, status, duration; no body, header or query) and `/status`; config refusals; a queue from the webhook-only gate gaining its column |
| `test/test_gate.py` (image test stage) | signatures (good, bad, missing, several secrets, the SHA-1 header alone refused), the Graph handshake and clientState, admission (events, repositories, form-encoded), hold (file, values, accepted while held, the 1-hour alert across a restart), the 15-minute alert, durability across a restart (the bytes), retry/backoff classification, the 7-day `lost` transition and the body/record windows, forwarding through a CONNECT proxy preserving the body and the listed headers byte for byte, config refusals |
| `test/test_github_oidc.py` (image test stage), caller identity | RS256 with fixed TEST keys and a stub key set (nothing reaches GitHub): a good token verifies and names the caller; another key's signature, a re-signed payload, a cut signature, `s ≥ n`, an e = 3 lenient-parse forgery refused; `alg` none / HS256 / ES256 / RS512 refused; `jku` / `jwk` / `x5u` / `crit` refused; unknown `kid`; issuer, audience (string and list), owner by name (case-insensitive) and by id; `exp` / `nbf` / `iat` with the leeway; garbage; no key set at all → refused; the key set cached, refetched on an unknown kid at most every 30 s, refetched when stale with a failure keeping the old keys, unusable keys skipped; on a real proxy target: `off` checks nothing, `log` forwards everything and counts each verdict per route, `enforce` answers 401 for every unverified caller and every path (listed or not, a body drained) with nothing reaching the upstream, a verified caller still 404 off the list, and the token never in the record; the config refusals; `oidcAllow`: a signed caller admitted under `enforce` with the body and signature forwarded byte for byte (either secret), a missing / wrong / `sha1=` / other-bytes signature refused with nothing upstream, a rule admitting its own route only, a body over the rule's limit refused unread, a verified token needing no signature, `log` forwarding all and counting `allowed` apart from `missing` with the reason in the label, a source rule admitting the listed address only, no signature in the record, and every rule refusal |
| `test/smoke.py` (image test stage) | the shipped gate started as the entrypoint starts it, real HTTP on both ports: 202 / 401 / 404 / 413-free intake, the handshake, `/status`, `hold on`, the log carries no secret or body, the queue survives a restart, a target with no secret refuses to start |
| CI negative control | the smoke and the unit tests re-run with signature verification disabled must go RED on the signature assertion; the unit tests re-run with the OIDC signature comparison disabled must go RED on `test_the_signature_must_be_the_keys` |
| `test/e2e.sh` (CI) | a real Headscale, a member serving HTTPS on the network only (its certificate from a CA the gate trusts — TLS is verified), the gate joining with a key from a file: a signed delivery 202, an unsigned one 401, the member receives the original body and headers byte for byte after a 503 retry, `/status` records it; then a proxied GET and a proxied 3 MiB PUT through the network (the receiver's answer back, Set-Cookie and Server dropped, X-Forwarded-For the socket peer although the client claimed another, the OIDC and seed-signature headers through), an off-list path that never reaches the member, `/status` counting them; the log leaks nothing |
| `test/chart/test-chart.sh` (CI) | the per-address rate limit on every proxy Ingress (default and a target's own) and none on the webhook Ingress; `requireGitHubOidc` and its audiences / owners reaching the config the gate loads, and their refusals; `oidcAllow` (a signature rule's vault object mounted as the file the rule names, an address rule's CIDRs) loaded by the shipped gate, and its refusals; nothing by default; the seven objects; digest pin, two prefixes, allowlist, body limit, status port unexposed, vault aliases = config files, the receiver-CA reference annotation; with proxy targets (`proxy-values.yaml`) one more Ingress each with its own ranges / body limit / timeouts and no second issuer, the webhook Ingress unchanged, and the rendered config LOADED by the shipped `gate.load_config`; every refusal, each by its own message |

```bash
PYTHONPATH=deploy/incoming-gate/app python3 -m unittest discover -s deploy/incoming-gate/test -p 'test_*.py'
python3 deploy/incoming-gate/test/smoke.py deploy/incoming-gate/app
bash deploy/incoming-gate/test/chart/test-chart.sh
docker build -t incoming-gate:dev deploy/incoming-gate          # runs both suites in the test stage
```
