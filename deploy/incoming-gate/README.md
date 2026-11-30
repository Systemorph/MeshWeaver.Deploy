# incoming-gate — the one public intake for webhook deliveries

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
| `NetworkPolicy` | in: port 8080 from the public ingress controller's namespace only (no rule admits 8081); out: DNS, and HTTPS/HTTP/UDP to PUBLIC addresses only (the control server, DERP relays, STUN, WireGuard peers) — deliveries leave only inside WireGuard |

The pod runs as uid 65532 on a read-only root with no capabilities and no service-account token. The image is
Python's standard library plus the stock Tailscale client (`tailscale/tailscale:v1.104.4`, the one
`tailnet-bridge` pins), both bases pinned by digest; the chart runs `image.repository@image.digest` only.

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
| `targets[]` | `name` (path segment), `source` (`github` / `graph`), `url` (https on the network), `secrets[]` (github: vault object names; any may sign), `events[]`, `repositories[]`, `clientState` (graph: vault object name), `insecureSkipVerify` |
| `receiverCa.configMap`, `.key` | optional: a ConfigMap holding the PEM of a PRIVATE CA a receiver's certificate chains to; trusted in addition to the public roots, so the target keeps verifying instead of setting `insecureSkipVerify` |
| `hold` | `true` keeps every delivery queued |
| `queue.*`, `alerts.*` | retention (7 / 30 days), backoff (5 s → 15 min), forward timeout, alert thresholds (15 / 60 min) |
| `persistence.*`, `networkPolicy.ingressNamespaces`, `nodeSelector`, `tolerations`, `affinity`, `resources` | as named |

The chart refuses to render (naming why) when: there are no targets; a GitHub target has no secret or no
events; a Graph target has no clientState; a target URL is not https, or points at the gate itself; a target
name is not a DNS label or repeats; the image is not pinned by digest; there are no source ranges, or a range
is not a CIDR (octets 0–255, prefix ≤ 32; IPv6 lower-case, ≤ 8 groups, one `::`, prefix ≤ 128) or is the whole internet (any `/0`); an annotation overrides the allowlist or the body limit; the host is
not a lower-case DNS name; there is no TLS source, no vault, no https login server, not exactly one key source,
or no ingress namespace for the policy. Each refusal is tested (`test/chart/test-chart.sh`).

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
| `test/test_gate.py` (image test stage) | signatures (good, bad, missing, several secrets, the SHA-1 header alone refused), the Graph handshake and clientState, admission (events, repositories, form-encoded), hold (file, values, accepted while held, the 1-hour alert across a restart), the 15-minute alert, durability across a restart (the bytes), retry/backoff classification, the 7-day `lost` transition and the body/record windows, forwarding through a CONNECT proxy preserving the body and the listed headers byte for byte, config refusals |
| `test/smoke.py` (image test stage) | the shipped gate started as the entrypoint starts it, real HTTP on both ports: 202 / 401 / 404 / 413-free intake, the handshake, `/status`, `hold on`, the log carries no secret or body, the queue survives a restart, a target with no secret refuses to start |
| CI negative control | the smoke and the unit tests re-run with signature verification disabled must go RED on the signature assertion |
| `test/e2e.sh` (CI) | a real Headscale, a member serving HTTPS on the network only (its certificate from a CA the gate trusts — TLS is verified), the gate joining with a key from a file: a signed delivery 202, an unsigned one 401, the member receives the original body and headers byte for byte after a 503 retry, `/status` records it, the log leaks nothing |
| `test/chart/test-chart.sh` (CI) | nothing by default; the seven objects; digest pin, two prefixes, allowlist, body limit, status port unexposed, vault aliases = config files; every refusal, each by its own message |

```bash
PYTHONPATH=deploy/incoming-gate/app python3 -m unittest discover -s deploy/incoming-gate/test -p 'test_*.py'
python3 deploy/incoming-gate/test/smoke.py deploy/incoming-gate/app
bash deploy/incoming-gate/test/chart/test-chart.sh
docker build -t incoming-gate:dev deploy/incoming-gate          # runs both suites in the test stage
```
