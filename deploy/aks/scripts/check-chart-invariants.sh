#!/usr/bin/env bash
#
# Does the chart DESCRIBE a shape that can actually work?
#
#   deploy/aks/scripts/check-chart-invariants.sh
#   exit 0 = every values combination in this repo renders a self-consistent deployment
#   exit 1 = a combination renders a contradiction, or nothing could be checked
#
# 🚨 WHY THIS EXISTS — the companion to check-chart-drift.sh, and the half that can actually run
# on every pull request.
#
# check-chart-drift.sh answers "does the CLUSTER run what the chart describes?" It needs cluster
# credentials and the private per-env values, so it cannot be a PR gate. But the production 503 of
# 2026-08-14 did not need a cluster to detect: the CHART ITSELF described an impossibility, in git,
# for a month, and no build ever looked.
#
#   deploy/aks/values.aks.yaml         keda.enabled: true, keda.minReplicas: 2, replicas.portal: 2
#   templates/…/scaledobject.yaml      minReplicaCount: 2          ← wants two pods
#   templates/…/pdb.yaml               maxUnavailable: 1           ← budgets for two pods
#   templates/…/deployment.yaml        replicas: 1   HARD-CODED    ← renders one pod
#
# Three files asking for HA and one line vetoing it. `replicas.portal: 2` was consumed by nothing.
# The rendered manifest set was internally contradictory and `helm template` was perfectly happy to
# emit it, because helm validates syntax, not sense.
#
# WHAT IT CHECKS (rendered objects — no cluster, no secrets, no network):
#   1. spec.replicas is ABSENT when a ScaledObject exists     helm and the HPA must not both own it
#   2. a replica floor > 1 implies AdoNet/AzureTables         Localhost clustering cannot span pods
#   3. a replica floor > 1 implies RWX on every portal claim  /data is shared state
#   4. AdoNet implies ConnectionStrings__orleans is emitted   the silo throws at startup without it
#   5. a PDB uses maxUnavailable, never minAvailable          minAvailable is not scale-invariant
#   6. a PDB implies a replica floor > 1                      over one pod it blocks all or evicts all
#   7. a ScaledObject implies strategy.maxUnavailable: 0      surge-first, or the roll drops traffic
#   8. every values key the platform must let a deploy set is actually RENDERED, and never blank
#   9. a key whose consumer parses it must never render BLANK   absent is fine; blank throws at bind
#  10. readiness and liveness probe DIFFERENT paths           one path cannot answer two questions
#  11. the platform pull secret is on BOTH pods or neither the migration and the portal pull one image
#  12. a chart-created PVC is sized, classed, kept, mounted    or the claim exists and nothing uses it
#  13. the bundle-fetch shelf is the pre-warm root, pod cred   or the portal reads a shelf nobody filled
#      (13c: HTTP mode runs the http script in its pinned       or the package host is asked by the ORAS
#      image against an https host, ORAS mode the sh script)    script, or the key travels in clear)
#  14. a replica floor > 1 implies a PDB                     or one node drain evicts every replica at once
#  15. a replica floor > 1 implies anti-affinity / spread    or every replica shares one node
#  16. wait-for-postgres probes EVERY host the pod's connection strings name  or Init:1/1 proves
#                                                             nothing about the connection that fails
#  17. no wait-for-postgres probes memex-postgres-service unless the chart renders it  or the gate
#                                                             spins forever on a name that never resolves
#  18. the operator EXECUTOR renders whatever `enabled` says  or Actions never reaches the pod that
#                                                             switched the operator Job off
#  19. an ingress naming a tlsSecret names an ISSUER for it   or the host is served another
#      (cert-manager, `none`, or a Key Vault certificate      instance's certificate (chart refusal)
#      synced by the CSI driver — never two of them)
#  20. a crash dump lands in <root>/$(MEMEX_POD_NAME)/ on a    or every roll deletes the dump (the
#      dedicated claim or /data, root normalised, and the     09-26 and 10-07 dumps were lost so)
#      retention script runs as init container AND postStart
#  22. additional trusted CAs: SSL_CERT_FILE only ever names  or a pod trusts only the estate's CA
#      the bundle trusted-ca-bundle wrote FIRST from the       (every public call fails) or nothing;
#      system CAs + the estate's, mounted; no SSL_CERT_DIR;    the migration's DB TLS diverges
#      the portal and the migration Job agree
#  21. /next renders ONE whole shape: bundled (portal config, or /next 503s, or a second
#      container + Service `next` ports, ingress to them, no     server is left behind by a roll
#      portal-next Deployment) or the override (its own         (policy portal-next-in-platform-image)
#      Deployment + Service on port 3000, ingress to it)
#
# NO SKIP-TRAPDOOR (AGENTS.md → "A gate NEVER tests its own inputs"). Every input is IN THIS REPO:
# the chart and the tracked values files. There is no secret to be absent, so there is no condition
# under which this check may decline to run — and it asserts a minimum number of rendered
# combinations before it is allowed to report success, so "checked nothing" can never read as
# "found nothing wrong".
set -uo pipefail

SELF_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$SELF_DIR/../../.." && pwd)"
CHART="$REPO/deploy/helm"
PVCS="$REPO/deploy/aks/manifests/portal-pvcs.yaml"

fail=0
summary() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$1" >> "$GITHUB_STEP_SUMMARY"; return 0; }
report()  { echo "::error::$1"; summary "- ❌ $1"; fail=1; }
ok()      { echo "$1";          summary "- ✅ $1"; }

# ---------------------------------------------------------------------------
# PREFLIGHT — assert the tools and files, and fail RED naming what is missing.
# ---------------------------------------------------------------------------
missing=()
command -v helm    >/dev/null 2>&1 || missing+=("helm      not on PATH — brew install helm / azure/setup-helm")
if ! command -v python3 >/dev/null 2>&1; then
  missing+=("python3   not on PATH — needed to parse the rendered manifests")
# PyYAML is a THIRD-PARTY module, not part of the standard library. It happens to be present on
# GitHub's hosted runners today, which is exactly why it is asserted here: an unstated dependency
# that works by luck breaks on a runner-image bump, and it would break as a Python traceback rather
# than as a preflight naming what to install. A gate's dependencies are inputs like any other.
elif ! python3 -c "import yaml" >/dev/null 2>&1; then
  missing+=("PyYAML    python3 has no 'yaml' module — pip install pyyaml (or apt-get install python3-yaml)")
fi
[ -d "$CHART" ] || missing+=("chart     not found at '$CHART'")
[ -f "$PVCS" ]  || missing+=("pvcs      not found at '$PVCS' — the RWX assertion reads it")
if [ ${#missing[@]} -gt 0 ]; then
  echo "::error::check-chart-invariants cannot run — provide the following:"
  for m in "${missing[@]}"; do echo "  • $m"; done
  exit 1
fi

# ---------------------------------------------------------------------------
# The values combinations this repo ships. Each is a real deployment shape someone installs, so
# each must render a coherent one. Per-env overlays (Entra ids, hosts, connection strings) live in
# the PRIVATE Systemorph/Memex repo and are NOT here — they can still break a namespace, which is
# what check-chart-drift.sh is for. These are the shapes git can prove on its own.
#
# name|values files (colon-separated, relative to the repo root)
# ---------------------------------------------------------------------------
COMBOS=(
  "self-host (neutral chart defaults)|deploy/helm/values.yaml"
  "AKS overlay (the layer every AKS install shares)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml"
  "memex-local (Colima k3s)|deploy/helm/values.yaml:deploy/homebrew/share/values.local.defaults.yaml"
  # 🚨 The layers `memex-local up` ACTUALLY passes (helm_deploy): chart defaults < tracked defaults
  # < [self-registry mode layer] < the overlay generated from share/values.local.yaml. The entry
  # above omits the overlay, and the overlay is what names `ingress.tlsSecret` — so when the chart
  # learned to refuse a tlsSecret with no issuer, every fresh `memex-local up` died at the helm step
  # and this gate stayed green (MeshWeaver#6019). The overlay is rendered as shipped: its
  # __PLACEHOLDER__ secrets are plain strings to helm. Both modes, because both are installed: registry
  # mode layers ~/.memex-local/registry.yaml (fixture: the shape write_registry_file writes), and
  # self-registry mode layers the tracked share/values.local.self-registry.yaml.
  "memex-local as installed: defaults + registry file + the generated overlay (registry consumer)|deploy/helm/values.yaml:deploy/homebrew/share/values.local.defaults.yaml:deploy/aks/scripts/testdata/values.memex-local-registry.yaml:deploy/homebrew/share/values.local.yaml"
  "memex-local as installed: defaults + self-registry + the generated overlay|deploy/helm/values.yaml:deploy/homebrew/share/values.local.defaults.yaml:deploy/homebrew/share/values.local.self-registry.yaml:deploy/homebrew/share/values.local.yaml"
  # A record-driven Provision of a MIRROR-CONSUMING instance (MeshWeaver#3353): the only combination
  # that switches on the pull secret, SelfUpdate__Registry and the chart-created PVCs. A fixture, not
  # an environment — without it those template branches render on nothing in this repo and a
  # regression in any of them is invisible until a real Provision fails.
  "mirror consumer (record-driven provision fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.mirror-consumer.yaml"
  # A hand-maintained overlay whose portal runs a NON-default repository on its self-update registry and
  # names no SelfUpdate__PortalRepository (MeshWeaver.Deploy#53): the repository must be derived from the
  # image, never left at the default the instance never deployed (invariant 9b).
  "a control-shaped image on its self-update registry, no repository named (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.self-update-own-repository.yaml"
  # The fleet registry (templates/registry/) renders NOTHING under the three shapes above — it is
  # off by default — so without this combination a broken registry template is invisible to every
  # pull request and surfaces as a failed `helm upgrade` in the deployment repo. The example
  # overlay sets every required key (object NAMES and a bcrypt HASH, no credential).
  "AKS overlay + a registry (values.registry.example.yaml)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/helm/values.registry.example.yaml"
  # A mirror consumer that ALSO materialises its plugin bundles from the fleet registry before the
  # portal starts (bundles.*, Doc/Architecture/PluginBundlesInTheRegistry): the only combination
  # that renders the `bundle-fetch` init container, its shelf, its script and the projected pull
  # secret. Invariant 13 asserts the shelf is the pre-warm's root and the credential is the pod's.
  "mirror consumer + bundles from the fleet registry (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.mirror-consumer.yaml:deploy/aks/scripts/testdata/values.bundle-fetch.yaml"
  # The same consumer fetching from the PACKAGE HOST instead (bundles.packageHost): the only combination
  # that renders the HTTP-mode client. Invariant 13c asserts its image, script, env and credential.
  "mirror consumer + bundles from the package host (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.mirror-consumer.yaml:deploy/aks/scripts/testdata/values.bundle-fetch.yaml:deploy/aks/scripts/testdata/values.bundle-fetch-http.yaml"
  # The memex.systemorph.com shape (MeshWeaver#3772): TWO PLAIN REPLICAS with KEDA OFF. Its lane
  # renders the vault values plus its own overlay — never values.aks.yaml — so this is the only
  # combination here with a replica floor above one and no ScaledObject. Until 2026-09-09 it
  # rendered NO PodDisruptionBudget (pdb.yaml was gated on keda.enabled) and invariants 14/15 did
  # not exist: an AKS node drain evicted both pods in the same second, 503 for ~90 s.
  "two plain replicas, KEDA off (the memex shape)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.two-replicas-no-keda.yaml"
  # 🚨 A DEDICATED orleans server (MeshWeaver#4173, #3780): the mesh database on one host, cluster
  # membership on another. Nothing else here renders that shape, and it is the one the start-up
  # gate was blind to — the probe read config.MEMEX_HOST while the boot opened two SECRET
  # connection strings naming neither. Invariant 16 asserts the probe covers both.
  "a dedicated orleans server (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.dedicated-orleans-host.yaml"
  # 🚨 The Key Vault case (fabrikam, 2026-09-15): an external database whose connection string comes
  # from a CSI SecretProviderClass, not from the values — the shape of EVERY record-driven Provision,
  # and the one no combination here rendered. #4173 derived the probe from the values' string, which
  # here is the chart's in-cluster default, and fabrikam's pods waited forever for memex-postgres-service.
  # Invariants 16 and 17 assert the probe is the record-rendered MEMEX_HOST and never that Service.
  "a Key Vault connection string, record-driven (the fabrikam shape, fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.keyvault-connection-string.yaml"
  # 🚨 A public host and its certificate (fabrikam, 2026-09-15). The ingress must ASK cert-manager for
  # the Secret it names in spec.tls; an ingress that names one nobody issues is served the
  # controller's fallback — another instance's certificate — and every browser refuses it. The
  # opt-out shape is here too, because "no issuer" must be a statement, never an omission.
  "a public host issued by cert-manager (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-issuer.yaml"
  "a host whose TLS Secret is pre-provisioned (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-preprovisioned.yaml"
  # MeshWeaver.Deploy#130: an estate on its own ingress-nginx, no app routing add-on. The TLS Secret
  # comes from a Key Vault certificate through the CSI driver — the only combination that renders
  # the ingress-tls SecretProviderClass; the evidence check below reads it by name.
  "a host whose TLS Secret is synced from Key Vault (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-tls-keyvault.yaml"
  # The same, with a certificate whose valid vault name reads as a YAML number. The evidence check
  # below asserts every objectName stays the string "2026" — unquoted it is an integer the API rejects.
  "a host whose TLS Secret is synced from a numeric-named Key Vault certificate (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-tls-keyvault-numeric-name.yaml"
  # 🚨 Cookie session affinity as the RECORD renders it (MeshWeaver#6825): HelmValues writes the typed
  # block under ingress.sessionAffinity.*, which the chart did not read, so a record-only render
  # dropped affinity from every multi-replica Blazor portal. The evidence check below the loop reads
  # both renders by name: enabled merges in order, disabled renders none of it.
  "cookie session affinity from the record's typed block (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-session-affinity.yaml"
  "cookie session affinity switched off (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-session-affinity-disabled.yaml"
  # 🚨 The instance's OWN database release (Doc/Architecture/InClusterDatabases): a CloudNativePG
  # Cluster beside the portal release, named by database.release. The only combination whose
  # connection strings are COMPOSED in the containers' env from a Secret the chart does not render.
  # Invariant 19 asserts the credentials are defined before the strings that expand them, and that
  # the gate probes the host those strings name.
  "the instance's own database release (the fabrikam shape after 2026-09-15, fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.incluster-db-release.yaml"
  # 🚨 The control instance on the ACTIONS executor (Plugins#1738): the operator Job OFF and the
  # executor switched to aks-ops.yml through the GitHub App. The only combination that sets
  # `hostingOperator.executor`, so without it the one render that must carry
  # `Hosting__Operator__Executor: "Actions"` beside `Hosting__Operator__Enabled: "false"` exists
  # nowhere. Invariant 18 checks the key in EVERY render; the evidence check below the loop
  # asserts that this one rendered Actions.
  "the Actions executor with the operator Job off (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.operator-actions-executor.yaml"
  # A whitespace-only maintainer: the one render where "only when set" can be observed failing, if
  # the template stops trimming. The evidence check asserts it renders NO maintainer key.
  "a whitespace-only operator maintainer (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.operator-maintainer-blank.yaml"
  # 🚨 The NodeType bake gate ARMED (MeshWeaver#4588, #5544). Invariant 10b asserts an armed gate is
  # read by the readinessProbe on /ready and by nothing that can kill the pod (policy
  # bake-gate-readiness-only), and no combination above arms it, so without this fixture that
  # invariant runs on nothing and reports clean. The evidence check below asserts this render really
  # does arm the gate, so "the invariant passed" and "the invariant had no subject" stay different
  # sentences.
  "the NodeType bake gate armed (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.bake-gate-armed.yaml"
  # Auth:GlobalAdmins (MeshWeaver#5217): a padded id, a blank one and a whitespace-only one. The
  # evidence check below asserts only the first renders, trimmed.
  "platform admins seeded by Auth:GlobalAdmins (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.global-admins.yaml"
  # EU-only AI processing (policy ai-eu-only-processing): the instance switch, a declared route per
  # catalog section, OpenRouter's endpoint and the OpenRouterEU section — set, blank and
  # whitespace-only values. The evidence check below asserts which of them render, trimmed.
  "EU-only AI processing keys (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.eu-ai-residency.yaml"
  # A git plugin source's OWN credential (Doc/Architecture/PluginSourceCredentials). Nothing else
  # here sets pluginCatalog.sources, so without this the TokenKey / InstallationOwner lines are
  # rendered by no combination — and the absent / null / blank / stated distinction, which decides
  # WHICH IDENTITY reads a private repository, could regress with every invariant green. The
  # evidence check below asserts each of the five shapes.
  "a plugin source's own credential, five shapes (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.plugin-source-credentials.yaml"
  # Crash dumps on a DEDICATED claim (persistence.dumps), on the AKS overlay: the only combination in
  # which invariant 20 sees the dedicated-claim branch, and invariant 12 a chart-created dump PVC.
  "AKS overlay + crash dumps on a dedicated claim (fixture)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/aks/scripts/testdata/values.crash-dumps-dedicated-claim.yaml"
  # 🚂 /next on the platform release train (policy `portal-next-in-platform-image`): BUNDLED in the portal image —
  # the normal shape — and the developer override (a separately built image). Nothing else here
  # turns portalNext on, so without these invariant 21 would only ever see /next OFF.
  "AKS overlay + /next bundled in the portal image (fixture)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/aks/scripts/testdata/values.portal-next-bundled.yaml"
  "AKS overlay + /next from a separately built image, the developer override (fixture)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/aks/scripts/testdata/values.portal-next-override.yaml"
  # The standing build hosts ON (Doc/Architecture/BuildHosts): the only combination that renders
  # templates/build-host/, so every portal invariant above also runs over a render that carries
  # the hosts — a build host must not perturb the portal's shape. Its own shape and refusals are
  # asserted by test-build-hosts.sh.
  "the standing build hosts, both channels (fixture)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.build-hosts.yaml"
  # MeshWeaver.Deploy#138: an estate with private hosts and an internal CA. The only combination that
  # renders the trusted-ca-bundle init container, so without it invariant 22 has no subject; the
  # evidence check below asserts which containers read the bundle.
  "AKS overlay + an internal CA trusted from all three sources (fixture)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/aks/scripts/testdata/values.trusted-ca.yaml"
)

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

rendered=0
for combo in "${COMBOS[@]}"; do
  name="${combo%%|*}"
  files="${combo#*|}"
  args=( template release "$CHART" --namespace check )
  bad_input=0
  IFS=':' read -r -a paths <<< "$files"
  for p in "${paths[@]}"; do
    if [ ! -f "$REPO/$p" ]; then
      report "combination '$name' names a values file that does not exist: $p"
      bad_input=1
    fi
    args+=( -f "$REPO/$p" )
  done
  [ "$bad_input" -eq 1 ] && continue

  out="$WORK/$(echo "$name" | tr -c 'a-zA-Z0-9' '-').yaml"
  if ! helm "${args[@]}" > "$out" 2> "$out.err"; then
    report "combination '$name' does not render at all — helm template FAILED:"
    sed 's/^/    /' "$out.err"
    continue
  fi
  rendered=$((rendered + 1))

  if python3 "$SELF_DIR/check-chart-invariants.py" "$name" "$out" "$PVCS"; then
    ok "$name — the rendered deployment is self-consistent"
  else
    fail=1
  fi
done

# The evidence assertion: a run that rendered (almost) nothing must not read as a pass.
if [ "$rendered" -lt "${#COMBOS[@]}" ]; then
  report "only $rendered of ${#COMBOS[@]} values combinations rendered — treating as FAILURE rather than reporting 'no contradictions' on partial evidence"
fi

# The executor evidence (Plugins#1738). Invariant 18 holds in every render, but it holds just as
# well if NO render ever says Actions, or if the maintainer always rendered a non-blank default. So
# three renders above are read by NAME (not re-rendered):
#   * the Actions fixture, written loosely on purpose (`actions`, a padded maintainer), must render
#     the canonical Executor "Actions" beside Enabled "false" and the TRIMMED maintainer exactly;
#   * the whitespace-only maintainer and the chart defaults must render NO maintainer key.
render_of() { echo "$WORK/$(echo "$1" | tr -c 'a-zA-Z0-9' '-').yaml"; }
actions_render="$(render_of "the Actions executor with the operator Job off (fixture)")"
executor_evidence=0
if [ -f "$actions_render" ] \
   && grep -q '^  Hosting__Operator__Executor: "Actions"$' "$actions_render" \
   && grep -q '^  Hosting__Operator__Enabled: "false"$' "$actions_render" \
   && grep -q '^  Hosting__Operator__Maintainer: "maintainer-id"$' "$actions_render" \
   && grep -q '^  Hosting__Operator__MaintainerSignsAlone: "true"$' "$actions_render"; then
  executor_evidence=$((executor_evidence + 1))
else
  report "the Actions fixture did not render Executor=\"Actions\", Enabled=\"false\", the trimmed Maintainer=\"maintainer-id\" and MaintainerSignsAlone=\"true\" — the executor switch, its maintainer or the sole-signer flag does not reach a pod that disabled the operator Job"
fi
for combo in "a whitespace-only operator maintainer (fixture)" "self-host (neutral chart defaults)"; do
  r="$(render_of "$combo")"
  if [ -f "$r" ] && ! grep -q '^  Hosting__Operator__Maintainer:' "$r" && ! grep -q '^  Hosting__Operator__MaintainerSignsAlone:' "$r"; then
    executor_evidence=$((executor_evidence + 1))
  else
    report "'$combo' renders a Hosting__Operator__Maintainer or Hosting__Operator__MaintainerSignsAlone key, or did not render at all — an unset or blank maintainer, and an unset sole-signer flag, must render NO key"
  fi
done
if [ "$executor_evidence" -eq 3 ]; then
  ok "the executor reaches the ConfigMap with the operator Job off; the maintainer renders trimmed, and only when set; MaintainerSignsAlone renders only when true"
fi

# The self-update repository evidence (MeshWeaver.Deploy#53). Read by NAME: the fixture's control-shaped
# images on their own self-update registry render BOTH repositories derived from the images, and the
# chart defaults (no registry) render neither — so invariant 9b had a subject, and a default install is
# unchanged.
own_repo_render="$(render_of "a control-shaped image on its self-update registry, no repository named (fixture)")"
if [ -f "$own_repo_render" ] && [ -f "$(render_of "self-host (neutral chart defaults)")" ] \
   && grep -q '^  SelfUpdate__PortalRepository: "memex-control"$' "$own_repo_render" \
   && grep -q '^  SelfUpdate__MigrationRepository: "memex-control-migration"$' "$own_repo_render" \
   && ! grep -q '^  SelfUpdate__\(Portal\|Migration\)Repository:' "$(render_of "self-host (neutral chart defaults)")"; then
  ok "the self-updater's repositories are derived from the images a release runs on its own registry, and only there"
else
  report "self-update repositories: the fixture must render SelfUpdate__PortalRepository=\"memex-control\" and SelfUpdate__MigrationRepository=\"memex-control-migration\" (derived from its images), and the chart defaults neither — an overlay naming no repository would otherwise poll one its instance never deployed"
fi

# The Auth:GlobalAdmins evidence (MeshWeaver#5217). Read by NAME: the fixture renders exactly the
# trimmed __0 and no __1/__2 (blank, whitespace), and the chart defaults render no such key at all —
# a regression to an unconditional or untrimmed line would otherwise pass every invariant above.
admins_render="$(render_of "platform admins seeded by Auth:GlobalAdmins (fixture)")"
defaults_render="$(render_of "self-host (neutral chart defaults)")"
if [ -f "$admins_render" ] && [ -f "$defaults_render" ] \
   && grep -q '^  Auth__GlobalAdmins__0: "admin-id"$' "$admins_render" \
   && ! grep -q '^  Auth__GlobalAdmins__[12]:' "$admins_render" \
   && ! grep -q '^  Auth__GlobalAdmins__' "$defaults_render"; then
  ok "Auth:GlobalAdmins reaches the ConfigMap trimmed, and only when set — a blank id renders no key"
else
  report "Auth:GlobalAdmins: the fixture must render exactly Auth__GlobalAdmins__0=\"admin-id\" (trimmed) and no __1/__2, and the chart defaults must render no Auth__GlobalAdmins key — a blank id reaching the pod would seed an Admin grant for the empty username"
fi

# The EU-only AI processing evidence (policy ai-eu-only-processing). Read by NAME: the fixture's set
# values render TRIMMED; its blank and whitespace-only ones render NO key (an "" endpoint would
# replace a section's default endpoint with nothing); OpenRouterEU renders no ApiKey (it takes the
# account key through credentialFrom); and the chart defaults render none of these keys, so a record
# that declares nothing changes nothing. A regression to an unconditional or untrimmed line would
# otherwise pass every invariant above.
eu_render="$(render_of "EU-only AI processing keys (fixture)")"
eu_keys='^  (AI__RequiredDataResidency|(Anthropic|AzureFoundry|OpenRouter|OpenRouterEU|AzureOpenAI|OpenAI|OpenAICompatible)__Data(Residency|Retention)|OpenRouter__Endpoint|OpenRouterEU__.*|Features__Ai__Providers__OpenRouterEU):'
if [ -f "$eu_render" ] && [ -f "$defaults_render" ] \
   && grep -q '^  AI__RequiredDataResidency: "Eu"$' "$eu_render" \
   && grep -q '^  Anthropic__DataResidency: "Global"$' "$eu_render" \
   && grep -q '^  OpenRouter__Endpoint: "https://openrouter.ai/api/v1"$' "$eu_render" \
   && grep -q '^  OpenRouter__DataResidency: "Global"$' "$eu_render" \
   && grep -q '^  OpenRouterEU__Endpoint: "https://eu.openrouter.ai/api/v1"$' "$eu_render" \
   && grep -q '^  OpenRouterEU__DataResidency: "Eu"$' "$eu_render" \
   && grep -q '^  OpenRouterEU__DataRetention: "ZDR"$' "$eu_render" \
   && grep -q '^  OpenRouterEU__Models__0: "z-ai/glm-5.3"$' "$eu_render" \
   && grep -q '^  OpenRouterEU__Models__15: "mistralai/mistral-large"$' "$eu_render" \
   && grep -q '^  AzureOpenAI__DataResidency: "Eu"$' "$eu_render" \
   && grep -q '^  OpenAI__DataResidency: "Global"$' "$eu_render" \
   && grep -q '^  OpenAICompatible__DataResidency: "Unknown"$' "$eu_render" \
   && grep -q '^  OpenAICompatible__DataRetention: "self-hosted"$' "$eu_render" \
   && grep -q '^  Features__Ai__Providers__OpenRouterEU: "true"$' "$eu_render" \
   && ! grep -q '^  Anthropic__DataRetention:' "$eu_render" \
   && ! grep -q '^  AzureFoundry__DataResidency:' "$eu_render" \
   && ! grep -q '^  OpenRouterEU__Models__1:' "$eu_render" \
   && ! grep -q 'OpenRouterEU__ApiKey' "$eu_render" \
   && ! grep -Eq "$eu_keys" "$defaults_render"; then
  ok "the EU-only AI keys reach the ConfigMap trimmed, and only when set — blank renders no key, OpenRouterEU carries no ApiKey, the defaults render none"
else
  report "EU-only AI keys: the fixture must render its set values trimmed (AI__RequiredDataResidency=\"Eu\", the {Section}__DataResidency/__DataRetention it declares, OpenRouter__Endpoint, OpenRouterEU__Endpoint/__Models__0/__Models__15, Features__Ai__Providers__OpenRouterEU), NO key for its blank or whitespace-only values, no OpenRouterEU__ApiKey, and the chart defaults must render none of these keys — a blank endpoint reaching the pod replaces the section's default endpoint with nothing"
fi

# The plugin-source credential evidence (Doc/Architecture/PluginSourceCredentials). Read by NAME:
# a stated tokenKey / installationOwner renders TRIMMED; a tokenKey stated and left BLANK renders
# BLANK (the portal refuses it by name — dropping it would fall back to the instance's App or an
# anonymous read); an absent or null one renders NO key; and the chart defaults render no such key
# at all. A regression to a truthiness guard, or to an unconditional line, passes every invariant.
source_render="$(render_of "a plugin source's own credential, five shapes (fixture)")"
if [ -f "$source_render" ] && [ -f "$defaults_render" ] \
   && grep -q '^  PluginCatalog__Sources__1__TokenKey: "PluginCatalog:SourceTokens:Extensions"$' "$source_render" \
   && grep -q '^  PluginCatalog__Sources__2__InstallationOwner: "fabrikam"$' "$source_render" \
   && grep -q '^  PluginCatalog__Sources__3__TokenKey: ""$' "$source_render" \
   && ! grep -Eq '^  PluginCatalog__Sources__[04]__(TokenKey|InstallationOwner):' "$source_render" \
   && ! grep -Eq '^  PluginCatalog__Sources__[13]__InstallationOwner:' "$source_render" \
   && ! grep -q '^  PluginCatalog__Sources__2__TokenKey:' "$source_render" \
   && [ "$(grep -Ec '^  PluginCatalog__Sources__[0-9]+__(TokenKey|InstallationOwner):' "$source_render")" -eq 3 ] \
   && ! grep -Eq '^  PluginCatalog__Sources__[0-9]+__(TokenKey|InstallationOwner):' "$defaults_render"; then
  ok "a plugin source's own credential reaches the ConfigMap by reference — stated renders trimmed, a blank tokenKey renders blank, absent and null render no key, the defaults render none"
else
  report "plugin source credentials: the fixture must render exactly Sources__1__TokenKey=\"PluginCatalog:SourceTokens:Extensions\" and Sources__2__InstallationOwner=\"fabrikam\" (trimmed), Sources__3__TokenKey=\"\" (a blank tokenKey is a DECLARATION the portal refuses — dropping it reads the repository with the instance's App or anonymously), NO credential key for the undeclared source 0 and the null tokenKey of source 4, and the chart defaults must render none"
fi

# The trusted-CA evidence (MeshWeaver.Deploy#138). Read by NAME: invariant 22 holds just as well when
# NO render carries the bundle, so the fixture must render it on the portal, the migration and its
# rehearsal, from all three sources, with the inline ConfigMap; and the chart defaults must render
# none of it, so an estate that declares nothing is unchanged.
ca_render="$(render_of "AKS overlay + an internal CA trusted from all three sources (fixture)")"
if [ -f "$ca_render" ] && [ -f "$defaults_render" ] && python3 - "$ca_render" "$defaults_render" <<'PY'
import sys, yaml
def docs(p):
    return [d for d in yaml.safe_load_all(open(p)) if d]
def pods(ds):
    out = {}
    for d in ds:
        comp = ((d.get("metadata") or {}).get("labels") or {}).get("app.kubernetes.io/component")
        if d.get("kind") in ("Deployment", "Job") and comp in ("memex-portal", "memex-migration") \
                and d["metadata"]["name"] != "portal-next-deployment":
            out[comp] = d["spec"]["template"]["spec"]
    return out
def readers(spec):
    return sorted(c["name"] for c in (spec.get("initContainers") or []) + spec["containers"]
                  if any(e.get("name") == "SSL_CERT_FILE" for e in (c.get("env") or [])))
on, off = docs(sys.argv[1]), docs(sys.argv[2])
p_on, p_off = pods(on), pods(off)
assert readers(p_on["memex-portal"]) == ["memex-portal"], readers(p_on["memex-portal"])
assert readers(p_on["memex-migration"]) == ["memex-migration", "memex-migration-rehearsal"], readers(p_on["memex-migration"])
for spec in p_on.values():
    vols = {v["name"]: v for v in spec["volumes"]}
    assert vols["trusted-ca-inline"]["configMap"]["name"] == "memex-trusted-ca", vols
    assert vols["trusted-ca-configmap"]["configMap"]["name"] == "estate-internal-ca", vols
    assert vols["trusted-ca-secret"]["secret"]["secretName"] == "estate-internal-ca-kv", vols
    assert "trusted-ca-bundle" in [c["name"] for c in spec["initContainers"]], spec["initContainers"]
cm = [d for d in on if d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "memex-trusted-ca"]
assert cm and "BEGIN CERTIFICATE" in cm[0]["data"]["ca.crt"], cm
for spec in p_off.values():
    names = [c["name"] for c in (spec.get("initContainers") or []) + spec["containers"]]
    assert "trusted-ca-bundle" not in names and not readers(spec), names
    assert not any(v["name"].startswith("trusted-ca") for v in (spec.get("volumes") or [])), spec.get("volumes")
assert not any(d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "memex-trusted-ca" for d in off)
PY
then
  ok "an internal CA reaches the portal, the migration and its rehearsal through ONE bundle built from the system CAs plus all three sources; the defaults render none of it"
else
  report "trustedCertificateAuthorities: the fixture must render the trusted-ca-bundle init container on the portal and the migration Job, SSL_CERT_FILE on memex-portal, memex-migration and memex-migration-rehearsal, a volume per source and the memex-trusted-ca ConfigMap — and the chart defaults none of it (MeshWeaver.Deploy#138)"
fi

# The migration deadline evidence (MeshWeaver.Deploy#650). The Job's activeDeadlineSeconds must
# outlast every in-process budget the pod runs — the rehearsal's AND the run container's — plus the
# startup allowance, so the process always names the step before Kubernetes kills the pod. Read from
# the chart DEFAULTS render: the rehearsal carries its own MIGRATION_BUDGET_MINUTES, the run container
# the run budget, and the deadline is their sum plus the allowance and a minute of grace.
if [ -f "$defaults_render" ] && python3 - "$defaults_render" "$CHART/values.yaml" <<'PY'
import sys, yaml
values = yaml.safe_load(open(sys.argv[2]))["migration"]
jobs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "Job"
        and ((d.get("metadata") or {}).get("labels") or {}).get("app.kubernetes.io/component") == "memex-migration"]
assert len(jobs) == 1, len(jobs)
spec = jobs[0]["spec"]
def budget(name):
    c = [c for c in (spec["template"]["spec"].get("initContainers") or []) + spec["template"]["spec"]["containers"] if c["name"] == name][0]
    return int([e["value"] for e in c["env"] if e["name"] == "MIGRATION_BUDGET_MINUTES"][0])
run, rehearsal = budget("memex-migration"), budget("memex-migration-rehearsal")
assert run == values["budgetMinutes"] and rehearsal == values["rehearsalBudgetMinutes"], (run, rehearsal)
want = run * 60 + rehearsal * 60 + int(values["startupAllowanceSeconds"]) + 60
assert spec["activeDeadlineSeconds"] == want, (spec["activeDeadlineSeconds"], want)
assert spec["activeDeadlineSeconds"] > (run + rehearsal) * 60 + 60, spec["activeDeadlineSeconds"]
PY
then
  ok "the migration Job's deadline outlasts the rehearsal budget, the run budget and the startup allowance together, so the process names the step first"
else
  report "migration deadline: the defaults render must give memex-migration-rehearsal MIGRATION_BUDGET_MINUTES = migration.rehearsalBudgetMinutes, memex-migration = migration.budgetMinutes, and activeDeadlineSeconds = both budgets + migration.startupAllowanceSeconds + 60 (MeshWeaver.Deploy#650)"
fi

# The session-affinity evidence (MeshWeaver#6825). Read by NAME: the record's typed block must reach
# the portal Ingress — `affinity: cookie` and the cookie name derived from the typed fields,
# nginxAnnotations over both, ingress.annotations over everything, the AGIC map NOT rendered — and a
# disabled block must render none of it. The AKS overlay states the same block, so its render must
# carry the affinity too. The plugin-registry identity rides the affinity fixture:
# pluginCatalog.instanceId renders PluginCatalog__InstanceId and a HomeUrl derived from the host.
affinity_annotations() {
  python3 - "$1" <<'PY'
import sys, yaml, json
for doc in yaml.safe_load_all(open(sys.argv[1])):
    if doc and doc.get("kind") == "Ingress" and doc["metadata"]["name"] == "memex-portal":
        print(json.dumps(doc["metadata"].get("annotations") or {}, sort_keys=True))
        break
else:
    print("NO-INGRESS")
PY
}
affinity_on="$(affinity_annotations "$(render_of "cookie session affinity from the record's typed block (fixture)")")"
affinity_off="$(affinity_annotations "$(render_of "cookie session affinity switched off (fixture)")")"
affinity_aks="$(affinity_annotations "$(render_of "AKS overlay (the layer every AKS install shares)")")"
affinity_render="$(render_of "cookie session affinity from the record's typed block (fixture)")"
if python3 - "$affinity_on" "$affinity_off" "$affinity_aks" <<'PY'
import sys, json
on, off, aks = (json.loads(a) for a in sys.argv[1:4])
p = "nginx.ingress.kubernetes.io/"
assert on.get(p + "affinity") == "cookie", on
assert on.get(p + "session-cookie-name") == "MEMEX_AFFINITY", on
assert on.get(p + "affinity-mode") == "persistent", on
assert on.get(p + "session-cookie-max-age") == "3600", on            # ingress.annotations wins
assert on.get("cert-manager.io/cluster-issuer") == "letsencrypt-prod", on
assert not any(k.startswith("appgw.") for k in on), on               # AGIC is not rendered
assert not any(k in off for k in (p + "affinity", p + "session-cookie-name", p + "affinity-mode")), off
assert aks.get(p + "affinity") == "cookie" and aks.get(p + "session-cookie-name") == "MEMEX_AFFINITY", aks
PY
then
  if [ -f "$affinity_render" ] \
     && grep -q '^  PluginCatalog__InstanceId: "instance-at-registry"$' "$affinity_render" \
     && grep -q '^  PluginCatalog__HomeUrl: "https://instance.example.com"$' "$affinity_render"; then
    ok "cookie session affinity reaches the portal Ingress from ingress.sessionAffinity (typed, then nginxAnnotations, then ingress.annotations; AGIC not rendered; disabled renders none), and pluginCatalog.instanceId renders PluginCatalog__InstanceId and HomeUrl"
  else
    report "pluginCatalog.instanceId: the session-affinity fixture must render PluginCatalog__InstanceId=\"instance-at-registry\" and PluginCatalog__HomeUrl=\"https://instance.example.com\" — a record-driven deploy otherwise loses the deployment-config principal"
  fi
else
  report "ingress.sessionAffinity: the portal Ingress must carry affinity=cookie and the cookie name when the block is enabled, nginxAnnotations over them, ingress.annotations over all, no AGIC annotation, and NONE of it when disabled — a record-only render otherwise drops cookie affinity (MeshWeaver#6825)"
fi

# The Key Vault TLS evidence (MeshWeaver.Deploy#130). Read by NAME: the fixture must render a
# SecretProviderClass whose kubernetes.io/tls secretObject is the Secret the Ingress names, with
# tls.key and tls.crt both from the vault certificate, and the portal pod must MOUNT that class —
# the driver creates and rotates the Secret only while a pod mounts it, so an unmounted class syncs
# nothing, silently. The AKS overlay (no tlsFromKeyVault) must render no such class.
kv_tls_render="$(render_of "a host whose TLS Secret is synced from Key Vault (fixture)")"
kv_tls_aks="$(render_of "AKS overlay (the layer every AKS install shares)")"
if [ -f "$kv_tls_render" ] && [ -f "$kv_tls_aks" ] && python3 - "$kv_tls_render" "$kv_tls_aks" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
ing = next(d for d in docs if d["kind"] == "Ingress" and d["metadata"]["name"] == "memex-portal")
secret = ing["spec"]["tls"][0]["secretName"]
assert secret == "portal-tls", secret
ann = ing["metadata"].get("annotations") or {}
assert ann.get("meshweaver.io/tls-secret") == "key-vault", ann
assert "cert-manager.io/cluster-issuer" not in ann, ann
def tls_objects(d):
    return [o for o in d["spec"].get("secretObjects") or [] if o.get("type") == "kubernetes.io/tls"]
spcs = [d for d in docs if d["kind"] == "SecretProviderClass" and tls_objects(d)]
assert len(spcs) == 1, [d["metadata"]["name"] for d in spcs]
spc = spcs[0]
tls = tls_objects(spc)[0]
assert tls["secretName"] == secret, tls
assert sorted(x["key"] for x in tls["data"]) == ["tls.crt", "tls.key"], tls
assert {x["objectName"] for x in tls["data"]} == {"portal-example-com"}, tls
objs = yaml.safe_load(spc["spec"]["parameters"]["objects"])["array"]
assert [yaml.safe_load(o) for o in objs] == [{"objectName": "portal-example-com", "objectType": "secret"}], objs
dep = next(d for d in docs if d["kind"] == "Deployment" and any(c["name"] == "memex-portal" for c in d["spec"]["template"]["spec"]["containers"]))
pod = dep["spec"]["template"]["spec"]
vol = [v for v in pod.get("volumes") or [] if ((v.get("csi") or {}).get("volumeAttributes") or {}).get("secretProviderClass") == spc["metadata"]["name"]]
assert len(vol) == 1, pod.get("volumes")
portal = next(c for c in pod["containers"] if c["name"] == "memex-portal")
assert sum(1 for m in portal.get("volumeMounts") or [] if m["name"] == vol[0]["name"]) == 1, "the ingress TLS class is not mounted by the portal container"
aks = [d for d in yaml.safe_load_all(open(sys.argv[2])) if d]
assert not any(d["kind"] == "SecretProviderClass" and tls_objects(d) for d in aks), "the AKS overlay rendered a TLS class it never asked for"
PY
then
  ok "ingress.tlsFromKeyVault renders a kubernetes.io/tls SecretProviderClass syncing the Ingress's own Secret (tls.key + tls.crt from the vault certificate), mounted by the portal container; the AKS overlay renders none"
else
  report "ingress.tlsFromKeyVault: the fixture must render a SecretProviderClass with a kubernetes.io/tls secretObject named after ingress.tlsSecret (tls.key and tls.crt from the vault certificate), a CSI volume for it MOUNTED by the portal container, the meshweaver.io/tls-secret=key-vault marker and no cert-manager issuer, and the AKS overlay must render no such class (MeshWeaver.Deploy#130)"
fi

# A vault certificate name that reads as a YAML number ("2026") must render as the STRING in every
# objectName — the provider's objects array and both tls secretObject keys. Unquoted, the API server
# rejects the SecretProviderClass and TLS provisioning never starts (MeshWeaver.Deploy#130).
kv_tls_numeric="$(render_of "a host whose TLS Secret is synced from a numeric-named Key Vault certificate (fixture)")"
if [ -f "$kv_tls_numeric" ] && python3 - "$kv_tls_numeric" <<'PY'
import sys, yaml
docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d]
spcs = [d for d in docs if d["kind"] == "SecretProviderClass" and any(o.get("type") == "kubernetes.io/tls" for o in d["spec"].get("secretObjects") or [])]
assert len(spcs) == 1, len(spcs)
spc = spcs[0]
names = [x["objectName"] for o in spc["spec"]["secretObjects"] if o.get("type") == "kubernetes.io/tls" for x in o["data"]]
objs = [yaml.safe_load(o) for o in yaml.safe_load(spc["spec"]["parameters"]["objects"])["array"]]
names += [o["objectName"] for o in objs]
assert len(names) == 3 and all(n == "2026" and isinstance(n, str) for n in names), [(n, type(n).__name__) for n in names]
PY
then
  ok "ingress.tlsFromKeyVault: a numeric-looking vault certificate name renders as the string \"2026\" in all three objectNames"
else
  report "ingress.tlsFromKeyVault: a vault certificate named \"2026\" must render as a STRING objectName in the objects array and in both tls secretObject keys — an unquoted scalar becomes an integer the API server rejects (MeshWeaver.Deploy#130)"
fi

# The bake-gate evidence (MeshWeaver#4588, #5544). Invariant 10b — an armed PreWarm__GateReadiness
# is read by the readinessProbe on /ready, and the rollout deadline covers a cold bake — is
# CONDITIONAL, so it is satisfied just as well by a set of renders where nothing ever arms the gate.
# Read the fixture by NAME and assert it actually armed it, that the readiness probe it rendered is
# the one that reads the gate, and that the deadline carries the bake term (the chart's default
# startup budget 300 s + probes.rollGate.bakeSeconds 1800 s + 600 s headroom) — which it does in
# every render, because arming can come from a source the render cannot see.
gate_render="$(render_of "the NodeType bake gate armed (fixture)")"
if [ -f "$gate_render" ] \
   && grep -q '^  PreWarm__GateReadiness: "true"$' "$gate_render" \
   && grep -q 'httpGet: { path: /ready, port: 8080 }' "$gate_render" \
   && grep -q '^  progressDeadlineSeconds: 2700$' "$gate_render"; then
  ok "the bake-gate fixture arms PreWarm__GateReadiness, renders the readinessProbe that reads it, and a deadline covering the bake"
else
  report "the bake-gate fixture did not render PreWarm__GateReadiness=\"true\" with a /ready readinessProbe and progressDeadlineSeconds 2700 — invariant 10b then had no subject, and 'no contradictions' would mean 'nothing was armed'"
fi

# ---------------------------------------------------------------------------
# REFUSALS — shapes the chart must NOT render, and must name why.
#
# 🚨 The opposite assertion from the loop above, and the one #3780 needed. A values combination
# can be internally consistent and still describe a deployment that dies at boot, because a
# template `default` manufactured a plausible value for an input nobody supplied: two replicas on
# an external database with NO connection string in values rendered `ConnectionStrings__orleans`
# pointing at the chart's in-cluster Service, which that release does not render — and every new
# pod on the control instance failed at silo start, twice (revisions 44 and 55), with `helm
# template` perfectly happy both times. The invariant checker cannot see it: the rendered Secret
# carries a key (invariant 4 is satisfied) naming a host (invariant 16 is satisfied) that simply
# does not exist. So the chart now REFUSES that render, and this is the control that proves the
# refusal is still there: each entry must FAIL `helm template` AND mention the phrase. A render
# that succeeds here is the regression.
#
# name|values files (colon-separated)|phrase the refusal must carry
# ---------------------------------------------------------------------------
REFUSALS=(
  "AdoNet on an external database with no connection string in values (the #3780 render)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.adonet-external-db-no-connection-string.yaml|MeshWeaver#3780"
  "an external database with neither a values connection string nor a MEMEX_HOST (the fabrikam refusal)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.external-db-no-host.yaml|names no external database host"
  "an external database whose values string names the in-cluster Service (the explicit-placeholder refusal)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.external-db-explicit-in-cluster-host.yaml|names the in-cluster Service memex-postgres-service"
  "a TLS secret with no issuer reaching the ingress (the fabrikam certificate refusal)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-no-issuer.yaml|NO issuer reaches the ingress"
  "a Key Vault TLS Secret AND a cert-manager issuer for it (two writers, MeshWeaver.Deploy#130)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-tls-keyvault-and-issuer.yaml|Pick ONE writer"
  "a Key Vault TLS Secret AND a hand-written namespaced cert-manager.io/issuer annotation (two writers, MeshWeaver.Deploy#130)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.ingress-tls-keyvault-and-namespaced-issuer.yaml|Pick ONE writer"
  "a database release AND the bundled Postgres (two answers to which database)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.db-release-with-bundled-postgres.yaml|exclusive with postgres.enabled"
  # Plugins#1738: an executor the portal would silently read as Job must fail the render.
  "a misspelled operator executor|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.operator-executor-misspelled.yaml|must be Job or Actions"
  "a config.memex_portal entry switching maintainerSignsAlone on behind a false flag|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.operator-signs-alone-shadowed.yaml|is set while hostingOperator.maintainerSignsAlone is not true"
  "a quoted maintainerSignsAlone (a string is truthy, so \"false\" would read as true)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.operator-signs-alone-quoted.yaml|must be a boolean"
  # MeshWeaver#6052: two replicas on per-pod emptyDir /data — each pod's assembly cache is its own,
  # and the shared NodeType records name bytes only the compiling pod holds.
  "two replicas with a pod-local /data (the #6052 estate)|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.two-replicas-pod-local-data.yaml|needs a SHARED /data"
  # Crash-dump roots that would leave the persistent volume or widen what retention deletes.
  "a crash-dump root that resolves outside /data|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.crash-dumps-root-escapes-data.yaml|must be a normalised directory strictly below /data"
  "a crash-dump root that normalises to /data itself|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.crash-dumps-root-is-data.yaml|must be a normalised directory strictly below /data"
  "a crash-dump root with an empty segment|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.crash-dumps-root-double-slash.yaml|must be a normalised directory strictly below /data"
  # A registry with no validator: docker_auth sends every login's instance key to that URL, so a
  # default naming one installation routed other installations' keys there.
  "a registry with no validationUrl (instance keys routed to another installation)|deploy/helm/values.yaml:deploy/aks/values.aks.yaml:deploy/helm/values.registry.example.yaml:deploy/aks/scripts/testdata/values.registry-no-validation-url.yaml|registry.validationUrl is required"
  # bundles.root alone: the fetch fills a directory the pre-warm does not read.
  # bundles.packageHost over plain http: the instance key would travel in clear.
  "a package host over plain http|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.mirror-consumer.yaml:deploy/aks/scripts/testdata/values.bundle-fetch.yaml:deploy/aks/scripts/testdata/values.bundle-fetch-http-plain.yaml|bundles.packageHost must be the package host's https base URL"
  "a bundle root the portal does not read|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.mirror-consumer.yaml:deploy/aks/scripts/testdata/values.bundle-fetch.yaml:deploy/aks/scripts/testdata/values.bundle-root-mismatch.yaml|the init container would fill one directory while the pre-warm reads the other"
  # Two pass-through keys that differ only by case: .NET folds them into one value.
  "two pass-through keys differing only by case|deploy/helm/values.yaml:deploy/aks/scripts/testdata/values.passthrough-case-collision.yaml|differs only by case from the key"
)
refused=0
for entry in "${REFUSALS[@]}"; do
  name="${entry%%|*}"
  rest="${entry#*|}"
  files="${rest%%|*}"
  phrase="${rest#*|}"
  args=( template release "$CHART" --namespace check )
  bad_input=0
  IFS=':' read -r -a paths <<< "$files"
  for p in "${paths[@]}"; do
    if [ ! -f "$REPO/$p" ]; then
      report "refusal '$name' names a values file that does not exist: $p"
      bad_input=1
    fi
    args+=( -f "$REPO/$p" )
  done
  [ "$bad_input" -eq 1 ] && continue

  out="$WORK/refusal-$(echo "$name" | tr -c 'a-zA-Z0-9' '-').yaml"
  if helm "${args[@]}" > "$out" 2> "$out.err"; then
    report "refusal '$name' RENDERED — the chart manufactured a value for an input nobody supplied instead of refusing (the #3780 shape is back)"
    continue
  fi
  if ! grep -q -- "$phrase" "$out.err"; then
    report "refusal '$name' failed to render, but not for the stated reason — '$phrase' is not in helm's error:"
    sed 's/^/    /' "$out.err"
    continue
  fi
  refused=$((refused + 1))
  ok "$name — refused to render, naming the missing input"
done
if [ "$refused" -lt "${#REFUSALS[@]}" ]; then
  report "only $refused of ${#REFUSALS[@]} refusal controls held — treating as FAILURE"
fi

# ---------------------------------------------------------------------------
# THE DATABASE RELEASE CHART (deploy/helm-db, Doc/Architecture/InClusterDatabases) — a second chart,
# installed per instance beside the portal release. It must render its CloudNativePG Cluster where
# the platform layer puts it (the `db` pool, one instance per zone), and refuse a release with no
# database name rather than bootstrap one called ''.
# ---------------------------------------------------------------------------
DB_CHART="$REPO/deploy/helm-db"
if [ -d "$DB_CHART" ]; then
  db_out="$WORK/db-release.yaml"
  if helm template fabrikam-db "$DB_CHART" --namespace fabrikam --set database=fabrikam > "$db_out" 2> "$db_out.err"; then
    db_ok=1
    for want in 'kind: Cluster' 'instances: 2' 'podAntiAffinityType: "required"' 'topologyKey: topology.kubernetes.io/zone' \
                'workload: db' 'effect: NoSchedule' 'CREATE EXTENSION IF NOT EXISTS vector' 'storageClass: "memex-db-premiumv2"'; do
      if ! grep -qF -- "$want" "$db_out"; then
        report "the database release chart does not render '$want' — the Cluster would not land one instance per zone on the db pool"
        db_ok=0
      fi
    done
    [ "$db_ok" -eq 1 ] && ok "the database release chart — a two-zone Cluster on the db pool with the vector extension"
  else
    report "the database release chart does not render at all:"
    sed 's/^/    /' "$db_out.err"
  fi
  if helm template fabrikam-db "$DB_CHART" --namespace fabrikam > "$db_out" 2> "$db_out.err"; then
    report "the database release chart RENDERED with no database name — it must refuse instead"
  elif grep -q "must be a plain lower-case PostgreSQL identifier" "$db_out.err"; then
    ok "the database release chart — refuses a release with no database name"
  else
    report "the database release chart refused, but not for the stated reason:"
    sed 's/^/    /' "$db_out.err"
  fi
fi

# ---------------------------------------------------------------------------
# The shared AKS overlay names no model and no tier (MeshWeaver.Deploy#689). Its DeepSeek samples on a
# CHANGE_ME endpoint reached an instance whose record declared one model and no tiers: four sample
# AI__Tiers__* values (utility → HTTP 404 DeploymentNotFound), three undeclared catalogue models, and a
# Roll refused by its drop guard. Models and tiers are an installation's DECLARED values, never a
# default; a key that seeds either, under config.*, is refused here.
# ---------------------------------------------------------------------------
seeded="$(python3 - "$REPO/deploy/aks/values.aks.yaml" 2>&1 <<'PY'
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
seed = re.compile(r"^(AI__Tiers__.+|[A-Za-z]+__Models__\d+|ModelTier__.+)$", re.IGNORECASE)
hits = [f"config.{comp}.{k}" for comp, keys in (doc.get("config") or {}).items() if isinstance(keys, dict)
        for k in keys if seed.match(str(k))]
print("\n".join(hits))
sys.exit(3 if hits else 0)  # 3, not 1: an uncaught Python error exits 1
PY
)"; seed_rc=$?
case "$seed_rc" in
  0) ok "values.aks.yaml seeds no model and no tier — an instance's models are its own declared values" ;;
  3) report "values.aks.yaml seeds models or tiers (a sample becomes an instance's value — #689):"; sed 's/^/    /' <<< "$seeded" ;;
  # any other exit is the check itself failing (unreadable file, YAML that does not parse): said as such, never as a finding
  *) report "the model/tier seed check could not read values.aks.yaml (python exit $seed_rc):"; sed 's/^/    /' <<< "$seeded" ;;
esac

# ---------------------------------------------------------------------------
# The boot page (templates/memex-portal/boot-page.yaml): what a browser sees while the portal has no
# ready endpoint. Three renders over the memex-local layers, the shape that enables it: enabled
# (objects + the Ingress default backend + the 503 contract in the nginx config), disabled (nothing
# renders, no Ingress names it) and a hand-written default-backend (it wins). The response contract
# itself is exercised against the configured image by check-boot-page-serves.sh.
# ---------------------------------------------------------------------------
BOOT_LAYERS=( -f "$REPO/deploy/helm/values.yaml" -f "$REPO/deploy/homebrew/share/values.local.defaults.yaml" --set ingress.enabled=true )
for bcase in enabled disabled override; do
  bargs=( template release "$CHART" --namespace check "${BOOT_LAYERS[@]}" )
  case "$bcase" in
    disabled) bargs+=( --set ingress.bootPage.enabled=false ) ;;
    override) bargs+=( --set-string 'ingress.annotations.nginx\.ingress\.kubernetes\.io/default-backend=custom-backend' ) ;;
  esac
  bout="$WORK/boot-$bcase.yaml"
  if ! helm "${bargs[@]}" > "$bout" 2> "$bout.err"; then
    report "boot page ($bcase) does not render — helm template FAILED:"; sed 's/^/    /' "$bout.err"
  elif python3 "$SELF_DIR/check-boot-page.py" "$bcase" "$bout"; then
    ok "boot page ($bcase) — renders the wiring it promises"
  else
    fail=1
  fi
done

if [ "$fail" -eq 0 ]; then
  echo
  echo "All $rendered values combinations render a self-consistent deployment, and all $refused refusal controls hold."
fi
exit "$fail"
