# packages — the package host

A standalone REST service for **consumer instances**: it checks the caller's licence with the
registry and serves the sealed publication bytes the caller is licensed for, and answers with a
distinct status code otherwise. It has no UI, no mesh and no portal dependency: it reads a
**read-only** mount of the published root and asks the registry one question per request.

Decided by the maintainer on 2026-11-30 (a dedicated public package host beside the registry
portal, which stays up); the estate's design record carries the decision and the rollout.

## Routes — only these

| Route | Purpose |
|---|---|
| `GET /healthz` | Anonymous. `200` when the published root is configured, present and enumerable; `503` otherwise. Every probe asks it. |
| `GET /v1/{identity}/{source}/index.json` | What the bundle-fetch client needs to materialise the publication: the generation, the bundles the caller is **granted** (never one it is not), and the sidecars. |
| `GET /v1/{identity}/{source}/{package}/{version}` | The sealed bundle (`<package>.zip`) for that framework identity. Strong `ETag` (publication generation + the bundle's SHA-256), `304` on `If-None-Match`. |
| `GET /v1/{identity}/{source}/{package}/{version}/module` | The package's sealed module (`<lower(package)>.module.nupkg`, listed in `modules/_index`), under the same rules. |

Anything else is `404`. The Ingress routes only `/v1` (Prefix) and `/healthz` (Exact); the chart
refuses any other path at render time.

## Status codes, in the order they are decided

| Code | Bundle / module route | Index route |
|---|---|---|
| `400` | A path segment that is not a bare name (`SealedLaneBundles.IsBareName`: no `/`, `\`, `:`, `.` or `..`). Decided before anything else, the registry is not asked. | same |
| `401` | No `Authorization: Bearer`, a credential that is not shaped `mwi_…`, an `mwa_` sync token (refused by name, never forwarded), or a key the registry answers `401` for. | same — also when the publication lists nothing (the key is still verified, see below) |
| `403` | The registry answers `denied`. Body: `package` (`plugins/Essentials`) and `missingLicence` (`plugins/Essentials or plugins/*`). An outcome this service does not know is treated as `denied` (fail closed). | never |
| `402` | The registry answers `plan-required`. Body: `package`, `packageTier`, `heldTier`. | never |
| `404` | Licensed, but no **complete** publication for `{identity}` lists the package at `{version}`. Complete is `SealedPublicationOf`'s rule — the seal present and every listed bundle on disk — so a publication without its seal (never sealed, or mid-replace) or torn is not complete. Body: `package`, `version`, `identity`, `sealedAtOtherVersion`, `sealedVersion`. Also: the grant names another publication source; the module route for a package with no sealed module. | never |
| `503` + `Retry-After` | The registry is unreachable, times out or answers anything but `200`/`400`/`401`; or a file the seal had just listed was gone at the open (the portal prebuilt route's `BeingRepublished`: `404` instead once the source directory itself is gone). | same |
| `502` | The registry refused this service's own request as malformed (`400`) — a defect here, never the caller's. | same |

**The licence comes before existence.** Nothing about the publication is read for a caller the
registry did not grant: an unlicensed caller asking for a package that does not exist reads `403`,
exactly as one asking for a package that does. Under a matching wildcard grant the registry answers
`granted` for an unknown name and the bundle route then answers `404`; that is the registry's
documented disclosure and is not special-cased here.

**The index never answers `403`/`402`/`404`.** It asks the registry about every bundle the complete
publication lists, in calls of at most 256 entries, and answers `200` with the granted subset. A
caller granted none of them receives exactly the answer a source with nothing sealed gets
(`generation: null`, no bundles, no sidecars) — the two are indistinguishable by design. When the
publication lists nothing at all, the index still asks the registry once, about the package id
`keycheck`, so that answer too is given only to a key the registry accepts; the outcome of that probe
is never read (any `200` proves the key). Version semantics: a bundle's `{version}` is the `version`
its entry in `sealed-packages.json` records, or the literal `unversioned` for a publication that
recorded none.

## Licensing: the registry decides, this service caches only `granted`

`POST {RegistryUrl}/api/instances/entitlement` with the caller's own key forwarded as
`Authorization: Bearer` and `{"packages":[{"source","package"}]}` (1..256). The service holds no
licence model of its own.

- Only `granted` is cached, for at most 60 s (`cacheSeconds`, refused above 60 by the chart and
  clamped by the service). Every `denied`, `plan-required`, `401` and registry error is asked again on
  the next request, so a new grant takes effect at once and a revocation within 60 s.
- The cache key is (SHA-256 of the presented key, source, package). The key itself is never stored.
- A decision binds a publication source (`publicationSource`): bytes are served only from that
  source's directory, matched case-insensitively.

## The platform is read, never copied

The seal, completeness and generation-pointer rules are core's: `PublishedBundleCatalogue.SealedPublicationOf`,
`SealedLaneBundles.Locate` / `IsBareName`, `PublishedBundleCatalogue.SealedModulesOf` and
`ServedModuleBytes.BundleNameFor`, all in `MeshWeaver.PluginCatalog`. The service references that
project from a Systemorph/MeshWeaver checkout (`Directory.Build.props`, `$(MeshWeaverRoot)`) — the same
way `test/MeshWeaver.Deploy.ChartGuards` references the platform — because no MeshWeaver package carrying
the reader is published to a feed (nuget.org has only the `3.0.0-rcN` line). The image build receives
the checkout as the named context `platform` at the ref `packages-image.yml` declares
(`MW_PACKAGES_PLATFORM_REF`, default `main`) and records the commit as the label
`org.meshweaver.platform-commit`. The portal's own platform version and compile state play no part.

What this service adds is only what serving needs: the package's sealed version (one field of
`sealed-packages.json`), content hashes for the ETag and the index, and the granted-subset listing.

## The consumer writes the seal (the sidecar choice)

A consumer that receives only its licensed subset must still read a **complete** publication with
the unchanged reader (`ShippedPrebuiltBundles` / `SealedPublicationIndex` / `PrebuiltAssemblySeeder`).
Their rules, read in core: `_complete` lists `.zip` bundles and every listed one must be on disk;
`sealed-packages.json`, when present, must name every bundle the seal lists (extra entries are
allowed); `modules/_index`, when present, must list only module files that are on disk, and its
absence means "predates module sealing"; the markers (`source-commit.txt`, `repository.txt`, …) are
read beside the seal.

So the index does **not** serve the publication's `_complete` or `modules/_index`. The client writes
both itself, listing exactly what it received — `_complete` the granted bundles, `modules/_index` the
granted packages' modules (written, possibly empty, only when the index says `modulesIndexed: true`) —
and writes them LAST, after every byte has landed and matched the index's `sha256`. The index serves,
base64-encoded:

- `sealed-packages.json` **narrowed to the granted entries** (every other member kept as published) —
  the full listing would name ungranted packages;
- `source-commit.txt`, `repository.txt`, `architecture.txt`, `platform-surface.json`,
  `platform-set.json`, byte for byte, when the publication carries them.

Why the client writes the seal rather than the server serving a rewritten one: a seal is a statement
about what is ON DISK, and only the writer of the disk can make it. A server-side "granted seal"
would claim files the client may not have fetched yet, and would be a second seal format to keep in
step with the publisher. The client's seal is the same one-name-per-line file the publisher writes,
so the consumer reads it with the unchanged reader. A consumer's materialised directory is therefore
a COMPLETE publication of its licensed subset — never the registry's whole publication — and its
generation (derived by the reader from the seal's write time and listing) is the consumer's own.

## The image

`meshweaver.azurecr.io/packages`, built by `.github/workflows/packages-image.yml` (PR: build + the
whole test suite inside the image build + the image's own entrypoint served as uid 10001 on a
read-only root + chart render checks; `main`: push as the publishing identity through the registry's
data plane, write-once).

| Tag | |
|---|---|
| `v1-<short sha>` | immutable — what an estate names as `image.tag`, together with `image.digest` (the publish run's step summary prints both) |
| `v1` | moving — a laptop `docker pull` only; the chart refuses it |

Local build: `docker build --build-context platform=../MeshWeaver -t packages:dev deploy/packages`.
Local tests: `dotnet build deploy/packages/test/MeshWeaver.PackageHost.Test -c Release -p:MeshWeaverRoot=<platform checkout>`
and run `bin/Release/net11.0/MeshWeaver.PackageHost.Test`.

## The chart (`deploy/packages/helm`)

Renders **nothing** unless `enabled: true`. Enabled: a Deployment (non-root uid 10001, read-only
root, no service-account token, probes on `/healthz`, the published root's claim mounted
read-only), a ClusterIP Service and a NetworkPolicy (egress only to the registry portal's pods and
DNS; ingress only from the named namespaces). The Ingress is off by default. Render checks:
`python3 deploy/packages/helm/check-chart.py`.

What an estate's values file declares (the reference values below are neutral samples):

```yaml
enabled: true
image:
  repository: meshweaver.azurecr.io/packages
  tag: v1-0a81895                 # the immutable tag a publish run printed
  digest: sha256:…                # and its digest
publishedRoot:
  claimName: registry-data        # the registry portal's claim holding the published root (same namespace)
  subPath: prebuilt-bundles       # the published root's directory inside that claim
registry:
  url: http://portal-service.registry.svc.cluster.local:8080
  namespace: registry             # the registry portal's namespace (NetworkPolicy egress)
  podSelector: {app.kubernetes.io/component: memex-portal}
networkPolicy:
  ingressNamespaces: [ingress-controller]   # the ingress controller's namespace
ingress:
  enabled: true
  host: packages.example.com
  className: <ingress class>
  clusterIssuer: <cert-manager ClusterIssuer>
  tlsSecretName: packages-example-tls       # this host's OWN TLS Secret
```

**Moving the host to another ingress controller:** `ingress.secondClassName` serves the same host, routes and TLS Secret
on a second class beside the first. Add that controller's namespace to `networkPolicy.ingressNamespaces`, test with
`curl --resolve <host>:443:<new address> https://<host>/healthz`, then change DNS.

**Then move the renewal, before the certificate's next one.** An HTTP-01 challenge is asked wherever DNS points, but the
solver runs on the class the ClusterIssuer names. The annotation
`acme.cert-manager.io/http01-ingress-ingressclassname: <second class>` in `ingress.annotations` changes that, and only for
a certificate created with it: cert-manager (read in v1.20.2) never adds it to an existing Certificate. **It needs
cert-manager v1.20.0 or later; an older one ignores it without an error**, so read the version before DNS changes
([how](../second-entry/README.md#moving-a-host)). Then have a new certificate issued beside the one in use:

1. Wait until DNS has named only the new controller for longer than the record's TTL: from this step until the new
   certificate is Ready, the FIRST controller has none for this host. Check that cert-manager runs without
   `--enable-certificate-owner-ref` (off by default) and that the Secret in use has no `ownerReferences`; with one, it
   would be deleted together with its Certificate. Then set the annotation, a NEW `ingress.tlsSecretName`, and
   `ingress.secondTlsSecretName` to the Secret served until now. The new certificate is issued through the new controller,
   which proves the renewal; the second controller keeps serving the old one.
   The old Certificate object is deleted, its Secret stays.

   **If a check fails, change none of these values yet.** Until they change, the certificate in use is untouched and still served.
   - *DNS still names the first controller, or its TTL has not passed:* wait. If the certificate in use would expire first, point
     DNS back at the first controller, let the certificate renew there, and start again.
   - *cert-manager runs with `--enable-certificate-owner-ref`, or the Secret has an `ownerReferences` entry for its Certificate:*
     remove the flag in cert-manager's own installation. It applies to every certificate it manages, so agree it with whoever
     runs it. cert-manager then takes its own reference off the Secret by itself (read in v1.20.2); taking it off by hand
     while the flag is on does not last, because cert-manager puts it back. Read the Secret again and go on only when no
     reference is left.
   - *The flag has to stay, or a reference remains:* do not move the renewal this way. Point DNS back at the first controller,
     where the certificate renews as before.
2. When the new Certificate is Ready, clear `ingress.secondTlsSecretName`.

Optional: `replicaCount` (2), `cacheSeconds` (60, at most 60), `retryAfterSeconds` (30),
`registry.port` (8080), `registry.timeoutSeconds` (10), `networkPolicy.dns`, `resources`, probes,
`imagePullSecrets`, `nodeSelector`/`tolerations`/`affinity`.

The service must run in the namespace that owns the published root's claim (a PVC is namespaced);
the claim is shared ReadWriteMany with the registry portal, which keeps writing it.
