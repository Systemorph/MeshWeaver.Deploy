# memex-local — Homebrew installer for local memex on Colima k3s (Mac)

A `brew`-installable CLI that stands up the **prod-like memex stack on Colima k3s**,
**1:1 with [`LocalColimaMac.md`](../../src/MeshWeaver.Documentation/Data/Architecture/LocalColimaMac.md)**
— same defaults, same topology, no substitutions. It *orchestrates*
`colima` / `helm` / `kubectl` / `mkcert` / `ollama`; it does **not** reimplement
the chart. The [`deploy/helm`](../helm) chart + values stay the single source of
truth.

> Why: the manual doc has ~14 steps across colima, image build, ingress, mkcert,
> Helm, Ollama, and a launchd port-forward. This packages all of it behind
> `memex-local up` (idempotent) and `memex-local down`.

## Install

```bash
brew tap systemorph/memex          # https://github.com/Systemorph/homebrew-memex
brew trust systemorph/memex        # Homebrew refuses a third-party tap's formulae until the tap is trusted
brew install memex-local
```

The tap is **published by this repository's own CI**: `.github/workflows/homebrew.yml`
installs and tests the formula from every PR that touches `deploy/homebrew/**` or
`deploy/helm/**` (on a macOS runner, under macOS's bash 3.2), and on every merge to
`main` attaches a tarball of exactly those two directories to a release of the tap and
commits the formula with its `sha256`. The version is `0.3.<main commit count>`, so
**`brew upgrade memex-local` follows main**. The formula declares the **exact brew
toolchain `LocalColimaMac.md` §1 installs** — `colima`, `kubernetes-cli` (kubectl),
`helm`, `mkcert`, `ollama`, `socket_vmnet`. It vendors a snapshot of `deploy/helm` so the
install works standalone.

The **Azure CLI** (for the registry-mode image pull's `az acr login`) is *not* a dependency
either: Homebrew moved `azure-cli` from homebrew/core to a cask, a formula cannot depend on
a cask, and `depends_on "azure-cli"` made every install fail with *No available formula
with the name "azure-cli"*. Install it separately (`brew install --cask azure-cli`);
`memex-local` refuses at runtime, naming that command, when `az` is missing.

The **.NET SDK** (10.0) is *not* a dependency: only the local-build image path (Option B,
§3) needs it, `depends_on cask:` is rejected by current Homebrew, and the registry-mode
default pulls the CI-built image instead. Install it separately for Option B
(`brew install --cask dotnet-sdk` or the standalone installer).

**Developing memex-local itself?** Run it straight from the checkout — it resolves the
chart + share assets relative to the script — or install a local tap over the template
formula (`brew tap-new systemorph/memex-dev`, copy `Formula/memex-local.rb` in, `brew
install --HEAD systemorph/memex-dev/memex-local`). A brew install's wrapper pins
`MEMEX_CHART_DIR` to the vendored chart; run-from-checkout uses the live `deploy/helm`
(or `MEMEX_REPO`/`MEMEX_CHART_DIR`) directly.

**Not a developer?** The professional channel is the signed, notarized **macOS installer** built from
[`deploy/macos`](../macos/README.md): the same CLI under `/opt/memex`, with pinned copies of Colima, Lima,
kubectl, helm and mkcert used **only where this Mac has none that meets the floor** — an existing Homebrew
installation is respected, never overwritten, and nothing is written into Homebrew's prefix. Both channels
read ONE toolchain manifest, [`share/tools.manifest`](share/tools.manifest), through
[`share/tools.sh`](share/tools.sh); `memex-local doctor` prints, per tool, which copy is in use, from where,
at which version, and whether it met the floor.

## Two modes — where the plugins come from

| Mode | `memex-local registry status` says | Plugins | Module binaries (Radzen, Analysis, EntityViews, GoogleMaps, Speech, Mcp…) | Image |
|---|---|---|---|---|
| **Registry** (§17, recommended) | `REGISTRY MODE — consumes https://memex.meshweaver.cloud` | installed from the cloud registry, per the instance's **grant** | **land from the registry's bundles** into `/data` | CI-built multi-arch from ACR (`az login`) |
| **Self-registry** (§16) | `SELF-REGISTRY MODE` | served from a `MeshWeaver.Plugins` **checkout** beside `MEMEX_REPO` | 🚨 **never** — a checkout has source, not assemblies (MeshWeaver#2417); the five required ones are blanked | built from source (Option B) |

Registry mode is one command, and needs **no key by default** — an un-keyed registration is
an *open* one, which the default public registry enrols into its default plan, the **free tier**:

```bash
memex-local registry https://memex.meshweaver.cloud [--id my-mac]      # free tier, no key
memex-local registry https://memex.meshweaver.cloud --key mwr_…         # a plan an admin minted a key for
memex-local up        # or `update` on an existing install
```

`~/.memex-local/registry.yaml` (0600) then carries `pluginCatalog.registryUrl` /
`instanceId`, the same registry as the NAMED source `pluginCatalog.registries[{name: Plugins, url, ref}]`, and
the bootstrap key, when one was given; `helm_deploy` layers it last. 🚨 The name is what makes anything install:
every `InstallByDefault` entry is `<Source>/<Package>` (the fleet-host template's `Plugins/Hosting`, the wizard's
`Plugins/*`), and the platform matches `<Source>` against its registries' NAMES; with `registryUrl` alone the one
source is named by its URL and nothing matched (MeshWeaver.Deploy#742). A file written before that fix is rewritten
by `helm_deploy` on the next `up`/`update` with its URL, key and id kept. On
first boot the portal registers itself (presenting the key **once** if it has one), is issued
its own instance key (stored encrypted in its database, so it survives every `update`),
installs everything it is granted and lands the modules; `verify --repair` performs the one
activation restart. What it is granted is the **registry's** decision — a plan-scoped grant,
raised by a platform admin there (Instance grants ▸ Plan), never something the install can
ask for — see
[`PluginRegistry.md`](../../src/MeshWeaver.Documentation/Data/Architecture/PluginRegistry.md)
→ *Plans*. `memex-local registry off` returns to serving a checkout.

**What installs at first boot in registry mode is the first-run wizard's decision, not the
chart's.** `helm_deploy` clears the chart's `pluginCatalog.installByDefault` (`["Plugins/*"]`)
in this mode: when the registry source was still named by its URL (before #742), that pattern named a source the
install did not have (`[DefaultInstall] 1 InstallByDefault pattern(s) name a source this
installation does not have`) while overriding the packages the person ticked in the wizard.
The instance manifest the wizard writes carries the selection instead. Self-registry mode keeps
its per-source `<name>/*` entries.

**A registry-mode install updates its platform from the public GHCR, with no credential**
(MeshWeaver.Deploy#65). `helm_deploy` layers the tracked
[`share/values.local.registry-mode.yaml`](share/values.local.registry-mode.yaml) in this mode,
before the registry file and the overlay (so either can still override it):

| Chart value | Value | Why |
|---|---|---|
| `selfUpdate.registry` | `ghcr.io` | the registry the install already pulls `ghcr.io/systemorph/memex-portal-ai` from; the chart derives the repositories `systemorph/memex-portal-ai` / `systemorph/memex-migration` from the images it runs |
| `selfUpdate.registryIsPublic` | `true` | the portal lists tags through the anonymous token flow and never sends a credential to GHCR; no `portal.imagePullSecret` is needed |
| `selfUpdate.canPatch` | `true` | a standalone local cluster has no control instance to hand a release to, so the portal patches its own deployments |

Before this, the portal kept the image's default, the upstream ACR listed through a managed
identity. A Mac has none, so every check failed with `ManagedIdentityCredential authentication
failed` and the install never rolled. The `mwr_` registration key cannot replace GHCR, because the
fleet registry checks an `mwi_` instance key that is minted inside the pod. The listing needs a
platform that carries `SelfUpdate:RegistryIsPublic`. An older image ignores the key and refuses the
GHCR listing by name, sending nothing; move it once with `memex-local update`, and it updates
itself after that. What rolls is still `Admin/UpdatePolicy` (Settings → Updates). Full account:
`Doc/Architecture/LocalColimaMac` → *Registry mode updates from public GHCR*.

## Use

```bash
memex-local registry <url> [--key mwr_…]  # REGISTRY MODE: consume a remote plugin registry (§17); no key = free tier
memex-local registry status|off          # which mode this install is in / back to self-registry
memex-local up                 # full stack, idempotent (registry mode: ACR image; else local build)
memex-local up --from-acr      # pull the multi-arch image from ACR explicitly (Option A)
memex-local status             # colima / pods / ingress / port-forward / health
memex-local logs               # tail the portal logs (verbose; see "Full logging")
memex-local logs --migration   # tail the migration job
memex-local update             # roll portal+migration to a newer image, refresh forward
memex-local verify             # is the portal USABLE? serves + /login routed + view packs present
memex-local autoroll up        # AUTO-redeploy portal+migration whenever a fresh image is built
memex-local autoroll status    # show the watcher + last-rolled portal/migration digests
memex-local autoroll down      # stop auto-rolling
memex-local observability      # Grafana/Loki/Promtail/Prometheus (§11)
memex-local doctor             # preflight: tools, chart/assets, cluster
memex-local instance up        # ramp a NEW portal that self-registers + installs plugins (§16)
memex-local instance status    # what it registered / installed
memex-local instance down      # remove it and RELEASE its instance id on the registry
memex-local down               # uninstall release (KEEPS the Postgres PVC)
memex-local down --purge       # also delete namespace + PVC (data loss) + ingress-nginx
```

> 🚨 **`memex-local` uses your ambient `kubectl` context.** With a cloud context selected, `up` /
> `update` deploy *there*, and the port-forward breaks. Run `kubectl config use-context colima`
> first — see LocalColimaMac §14.

Open **https://memex.localhost:8443** once `up` finishes.

The **default image path is Option B** (build native arm64 straight into Colima's
Docker store — the *no-cloud-creds* path the doc leads with for un-pushed source),
which needs the MeshWeaver source: set `MEMEX_REPO` to your checkout, or run from
a checkout. **Option A** (`--from-acr`) pulls the now-multi-arch image from
`meshweaver.azurecr.io` (run `az acr login -n meshweaver` first).

### First run — the wizard, the token, the key

A portal with no database serves the **first-run wizard** and nothing else. `memex-local up` (and
`memex-local update` onto an instance that is not set up yet) ends by handing you straight into it:
one line saying so, then the wizard's URL **with its one-time setup token already in it**, opened
in your browser. If you ever reach the page without the token, `memex-local setup` re-prints and
re-opens that link — the page itself says the same, because the chart's tracked defaults set
`InstanceSetup__TokenCommand: "memex-local setup"`.

In the wizard the **Registration key is optional**: leave it empty and the instance registers on
the free plan; a key is a pre-minted coupon a registry administrator hands a customer for a paid
plan, and the administrator can raise the plan later without one. For the database, "PostgreSQL —
the database this deployment already runs" is offered pre-selected (the connection string is never
shown); SQLite stays one click away, and pasting a connection string is only for a server of your
own.

After the wizard the portal restarts and installs the packages you chose. While it does,
`memex-local verify` exits **2** and `up`/`update` print one calm line — *"still installing its
packages — this finishes by itself"*. That is a state, not an error; only exit 1 (a red with a
remedy) means something is broken.

### The owner — collected at onboarding, the instance's global administrator

**The general onboarding rule (maintainer, 2026-11-08): every onboarding collects the OWNER, and the owner is the
instance's global administrator.** `up`, `fleet join`, the `.pkg`'s unattended daemon and
`deploy/backlease/first-attach.sh` all collect it. It is a MeshWeaver **user id**, the id the owner signs in as
(for example `rbuergi`, not the e-mail), plus their **e-mail**. Both are written into this install's OWN overlay,
never into the image or a shared values file:

| overlay key (`config.memex_portal`) | what it does |
|---|---|
| `Auth__GlobalAdmins__0` | the portal seeds `Admin/_Access/<id>_Access`: the owner is global administrator and can install packages (such as ClaudeCode) from Admin |
| `Instance__Owner__Id`, `Instance__Owner__Email` | the owner as recorded on the instance |

Sources, first that answers: `--owner <id> --owner-email <e-mail>` on `up` / `fleet join` (or `first-attach.sh`),
`MEMEX_OWNER` / `MEMEX_OWNER_EMAIL`, the managed preferences `OwnerId` / `OwnerEmail` (an MDM profile), what the
overlay already records, and on a terminal a question that suggests your login name. **An unattended install with no
owner fails**: an instance never comes up without an administrator. An `update` of an older, ownerless install warns
loudly instead, so an auto-update never halts.

**On an Intune-managed Mac the work account is the default owner.** Before anyone is asked, the Mac's **work
identity** answers: the managed preference `UserPrincipalName` (Intune token `{{userprincipalname}}`, profile
`deploy/macos/intune/profiles/com.memex.local.mobileconfig`) or, on a Platform-SSO-registered Mac, `app-sso
platform -s`. Its prefix is the owner id and the UPN the e-mail; the overlay then also gets
`Authentication__Microsoft__LoginHint` / `__DomainHint`, so Microsoft sign-in offers that work account first and
never silently picks a personal one. Every source above it still wins. Details: `deploy/macos/intune/README.md`,
"Microsoft sign-in".

Change the owner later with `memex-local owner --id <user-id> --email <e-mail>`, then `memex-local update --skip-image`.
Never edit the YAML by hand. `memex-local owner status` shows the owner. Re-running any of these is idempotent.
The same owner answers the fleet opt-in questions (`backlease accept`).

### First-run secrets & OAuth

On first `up`, the CLI generates `~/.memex-local/values.local.yaml` from the
template in [`share/values.local.yaml`](share/values.local.yaml), substituting a
freshly generated Postgres password and AI master key. **Edit that file** to fill
in your Microsoft Entra `ClientId` / `TenantId` / `ClientSecret` (`LocalColimaMac.md`
§9), or uncomment `Authentication__EnableDevLogin` for a no-Azure login. Re-run
`memex-local up` to apply.

## Mac hosts: profiles and release channels

A Mac Studio or Mac mini that hosts an instance runs the **Mac edition**: the same `linux/arm64`
platform image in Colima's VM, sized for the host
([Release Editions](../../src/MeshWeaver.Documentation/Data/Architecture/ReleaseEditions.md)).

**Profiles** (`MEMEX_PROFILE`) set defaults only. An explicit `MEMEX_COLIMA_*` or
`MEMEX_OLLAMA_MODEL` still wins, and an unknown profile is refused.

| Profile | VM | Host-native model | Host memory |
|---|---|---|---|
| `mac-studio` | 12 CPU / 32 GiB | `qwen3.8:27b-mlx` (~18 GB) | 64 GB or more |
| `mac-mini` | 6 CPU / 12 GiB | `qwen3:8b` (~5 GB) | 24 GB or more |
| (unset) | 8 CPU / 16 GiB | `qwen3.8:27b-mlx` on Apple Silicon with ≥ 32 GB left beside the VM (a 48 GB Mac), else `qwen3:8b` | the developer-laptop defaults |

A Mac Studio's chat model is `qwen3.8:27b-mlx` itself. Any further model to offer is listed in `MEMEX_OLLAMA_EXTRA_MODELS`
(`none` pulls none). Pulling a model does not offer it. A Mac serves the fleet only when its owner opts in.

**Where the local models process prompts — the install's residency.** Every install declares ONE processing
location, and the portal stamps it on each local (Ollama) model as its data residency
(`OpenAICompatible__DataResidency` — `Eu`, `Global`, or a two-letter ISO code such as `CH`; only `Eu` counts as
EU-only). Without it a local model reads as Unknown, and the model picker shows only its maker's flag: a Swiss
Mac's `qwen` looks as if its prompts went to China, and a model whose residency is Unknown is never used for mail
triage.

- The first interactive `up` asks *"Where is this machine?"*. The macOS region (`AppleLocale`) only suggests the
  default: an EU member state suggests `Eu`, Switzerland `CH`, anywhere else its ISO code. Type `none` to declare
  nothing. Once answered, `up` does not ask again.
- A headless install passes `up --residency CH` (or `MEMEX_RESIDENCY=CH`). With neither, nothing is declared and
  the models stay Unknown. Nothing is ever guessed, and `Eu` is never applied silently.
- On an existing install: `memex-local residency CH`, then `memex-local update --skip-image`
  (`update --residency CH` does both). `memex-local residency` prints the declaration, `residency --clear` removes it,
  and `status` and `llm status` print it.
- It is kept in `~/.memex-local/residency` and written into the per-install layer `llm.auto.yaml`. An
  `OpenAICompatible__DataResidency` line in the overlay `values.local.yaml` still wins.
- `llm use --residency X` (any residency: `Eu`, `Global`, an ISO code) overrides it for the `llm` layer alone.
  Without the flag, the layer copies nothing and the declaration applies. `backlease accept tokens` and
  `fleet join` offer the declaration as the token residency when `--residency` is not given.

**The owner's opt-in** (MeshWeaver.Plugins `Hosting/BackLease` §13). An enrolled Mac takes NO fleet jobs and serves
NO token requests until its owner says yes and names the instances it takes each from. `fleet join` and
`backlease enroll` ask both questions. The defaults are offered, not applied: jobs from `control.net.meshweaver.cloud` (control's host, which a job's source is matched against),
tokens from `*.meshweaver.cloud`, and the models `qwen3.8:27b-mlx qwen3.6`. The residency defaults to the
install's declaration (`memex-local residency`, above); with none declared, type where the machine is. A headless run passes `--accept-jobs=<patterns>` / `--no-accept-jobs` and
`--accept-tokens=<patterns>` / `--no-accept-tokens` (with `--token-models`, `--residency`), and with no answer
both stay off. **Token slots.** How many requests the machine serves at once is the machine's capacity, not an owner choice.
A Mac Studio is 2. It is measured: Ollama 0.40's MLX runner decodes one request at a time, and one stream saturates
an M5 Max at about 65 tok/s. memex-local writes `Tokens__Slots` whenever tokens are on. `--token-slots <n>` is a
calibrated override (1–32), and `--token-max-concurrency <n>` is the owner's optional ceiling below it. When the
ceiling is unset the Mac serves at its full slot count. `--token-yield-at <pct>` sets the owner-CPU threshold
(percent of one core; the code's default is 200) and is written only when given. `none` clears either. The host
sampler reports `host.ownerCpuPercent`: the owner's CPU over the interval, excluding Ollama, the build VM, the
portal VM and `kernel_task` (which can take whole cores under thermal pressure). That is what the Mac yields to.
It also reports `host.cpuPercent` (the host's CPU busy across all cores, from a one-second `top` delta) and
`host.netInBytesPerSec` / `host.netOutBytesPerSec` (bytes over the physical `en*` interfaces, averaged since the previous
sample). Control records them with the rest of the readings in the fleet's 30-day metric history (MeshWeaver.Plugins
`Hosting/FleetMetricHistory`), so a home-network burst can be lined up with what the Mac was doing. A reading that cannot
be taken (first sample, a gap, a counter reset) is left out, never sent as 0.

**Upgrading a Mac enrolled before token slots existed.** `memex-local update` adds the measured `Tokens__Slots`. A
recorded `Tokens__MaxConcurrency` is kept as the owner's ceiling. That includes the `1` the first opt-in release
wrote by default, because it cannot be told apart from a chosen 1. Lift it with
`memex-local backlease accept tokens --max-concurrency none`.

Change an answer later with `memex-local backlease accept jobs|tokens [--from …] [--off] …`,
then `memex-local update`. `backlease status` prints the answers. They are written as
`Hosting__BackLease__Accept__*` into `~/.memex-local/backlease.yaml`. The heartbeat carries them to control,
which enforces them and can never switch them on.

**Channels** (`--channel <label>` on `up`/`update`, or `MEMEX_CHANNEL`) follow a declared
release-channel label instead of `main`. `main` is the promoted set before it is armed. `3-latest` is
the newest armed set, and `3-mac` takes over once its writer ships. The labels are declared in core's
`.github/release-channels.json`. A label is only a **seed**. It is resolved to the version its image
reports (`MESHWEAVER_PLATFORM_VERSION`), the version tag is checked to name the same bytes, and that
version is what gets deployed. The result is recorded in `~/.memex-local/channel.state`. `autoroll up
--acr` follows the label too: the launchd job carries `MEMEX_CHANNEL`.

```bash
MEMEX_PROFILE=mac-studio memex-local profile        # what this host would size and pull
memex-local channel 3-latest                        # the version a label names right now
MEMEX_PROFILE=mac-mini memex-local up --channel 3-latest
```

This covers gaps G1 and G4 of the Mac host gap analysis. A headless host still needs the
remaining gaps closed: a pull credential that is not a person's `az login`, Colima at boot, and a
reachable hostname.

## Join the fleet — one command (`memex-local fleet join`)

A new Mac Studio joins the fleet with ONE command and ONE browser sign-in. The control instance does
the rest (design: MeshWeaver.Plugins `Hosting/MacStudioFleet.md` §2b):

```bash
memex-local fleet join --control https://<control-instance> --id studio-2
```

1. The command runs preflight and reads the macOS account (it never assumes one).
2. It makes two throw-away keys, RSA-3072 and ML-KEM-768 (post-quantum), under `~/.memex-local/enrol/` (0600), prints
   their **fingerprint**, and opens the control instance's approval page `Hosting/Heartbeats/Enrol/<request>`.
3. A global administrator of the control instance checks that the page shows the same fingerprint and
   presses **Approve**. The page shows an **enrolment code**: the machine's heartbeat key and
   announcement key, sealed to both of this Mac's throw-away keys. The code is ciphertext,
   so it is safe to copy.
4. Paste the code into the terminal. The command opens it with Homebrew's `openssl@3` (macOS's own has no ML-KEM),
   deletes the throw-away keys and writes `~/.memex-local/fleet.yaml` (0600). It never prints a key value, only the
   `sha256:` fingerprints, which the control instance's enrolment record shows too.
5. It runs `backlease enroll`, starts Ollama under launchd (`com.memex.local.ollama`, bound to every
   interface so the VM reaches it, restarted after a reboot), and runs `update`. In registry mode,
   `update` pulls the **public GHCR** images anonymously, so no `az login` is needed (`--from-acr`
   still works).

6. It **waits for this Mac's first heartbeat** (bounded: `--heartbeat-wait <min>`, default 20; `0` skips;
   `memex-local fleet heartbeat` waits again later). The heartbeat ships in the Hosting module, which the
   default install lands *after* the update — and a landed module loads only at the next process start
   (`[DefaultInstall] … MODULE SET proposed: sequence N — the landed modules load at the next restart`). So
   when that line names Hosting, the join restarts the portal **once** itself, then ends on
   `ok heartbeat posted to https://<control>/api/hooks/Hosting/Heartbeats HTTP 200`. A registry plan
   that refuses Hosting (`Hosting needs plan tier enterprise, this instance is on free`) stops the join
   at once with that cause and its remedy (raise the instance's plan on the registry, or register with
   a key minted for that plan), never a wait that cannot end. Measured on the second Mac Studio
   (2026-11-10): before this, no heartbeat left the Mac until a person ran `kubectl rollout restart`.

`memex-local fleet status` shows the join and both fingerprints.

### Move a joined Mac to a new control URL (`memex-local fleet set-control`)

A join writes the control instance's URL once. When control moves (for example to a private-network name), a joined
Mac follows it with ONE command, with no re-join and no Approve on control:

```bash
memex-local fleet set-control https://<new control host>    # [--no-apply]
```

It rewrites EVERY stored copy of the control origin to the new one, each keeping its own path, and nothing else (both
keys and every other value stay byte for byte):

| Where | Key | Value |
|---|---|---|
| `~/.memex-local/backlease.yaml` | `Hosting__ReportTo` | `<control>` (heartbeat, module report, the idle governor's queue read) |
| `~/.memex-local/enrol/buildhost/api` | — | `<control>/api/builds` (only while a build host is not attached yet) |
| `~/Library/LaunchAgents/com.memex.local.buildhost-follow.<profile>.plist` | `--api` | `<control>/api/builds` — via `follow-set.py --set-control`, the agent reloaded; its next pass moves the build host release's `buildHosts.apiUrl` (where the runners claim) to it |
| `~/.memex-local/fleet.yaml` | `Hosting__ControlInbox__Url` | `<control>/api/hooks/Hosting/PlatformBuilds` — written LAST: it is the origin the device bootstrap compares, so a step above that failed is retried |

Then it re-applies the layers as `fleet steer` does, `update --skip-image` (chart only, the portal restarts). Until
that apply succeeded `~/.memex-local/set-control.pending` names the origin, so a failed, deferred (`--no-apply`, Colima
stopped) apply is redone by the next run even though every file already names the new origin. The URL must be https, a
lower-case host, no path, query or user. It refuses a Mac that has not joined (no `fleet.yaml`), and a second run on a
Mac that already points there changes and applies nothing and says so. On a fleet Mac nobody runs it by hand: the
device bootstrap runs it when the managed `ControlUrl` changes (`deploy/macos/intune/README.md`, 1.15.0). The
owner's opt-in patterns (`AcceptJobsFrom` / `AcceptTokensFrom`) are not touched — the new name must already be
admitted there.

**A private control name resolves inside the VM too.** The Mac resolves a private-network name through tailscaled's
MagicDNS resolver (100.100.100.100); the portal resolves through k3s CoreDNS inside the Colima VM, which knows nothing
of the tailnet — so before this, a Mac moved to control's private name logged `Name or service not known` from the
back-lease heartbeat on every beat while the Mac itself reached control. Every `up` and `update` (so also set-control's
apply) now asks MagicDNS for each host this install reports to (fleet control inbox, back-lease `ReportTo`, registry,
a pending set-control origin); each one MagicDNS answers with a 100.64.0.0/10 address gets a CoreDNS server block in
`kube-system/coredns-custom` (key `memex-tailnet.server`) that forwards exactly that name to 100.100.100.100, and
CoreDNS restarts when the block changed. A public name is never forwarded; a name that is public again has its block
removed. `MEMEX_TAILNET_DNS_ZONES` adds declared zones (space-separated; `none` turns it off). `memex-local doctor`
says, per private name, whether the forward is declared and whether the portal pod resolves it (`getent hosts`). The
forward relies on the VM's packets to 100.100.100.100 leaving through the Mac's network stack into the tailnet
interface — the same route the portal's connection to the resolved address takes; doctor's in-pod check is what
proves it on a given Mac.

**Kubelet's root lives on the VM's data disk.** A Colima VM has a ~19 GiB root disk and a large data disk
at `/var/lib/rancher`. k3s puts kubelet's root (its "nodefs", what the node — and the Hosting heartbeat's
`vm.diskFreeGi` — reports as its disk) on the root disk unless told otherwise, and control's placement
(`minDiskGi: 20`) then refuses the Mac (the second Mac Studio reported 15.7). `up` therefore starts a NEW
portal VM with `--k3s-arg=--disable=traefik --k3s-arg=--kubelet-arg=root-dir=/var/lib/rancher/kubelet`,
exactly as `buildhost apply` always started the build VM (both args, because a `--k3s-arg` replaces
colima's default list). An EXISTING VM keeps its root disk: `fleet join`, `doctor` and `verify` warn about
it, and `memex-local kubelet-root apply` repairs it — it adds the arg to `~/.colima/default/colima.yaml`
(a backup beside it), restarts the VM (the portal is down for a few minutes; the database volume lives
under `/var/lib/rancher` and is kept), and proves `/var/lib/rancher/kubelet/pods` exists afterwards.
It is idempotent; `kubelet-root status` reports.

**A fleet Mac's template carries the Hosting app.** In registry mode, a joined (`fleet join`) or
back-leased (`backlease enroll`) Mac layers `share/values.local.fleet-host.yaml`. That layer names
`Plugins/Hosting` in `PluginCatalog:InstallByDefault` and keeps the platform baseline with
`InstallPreInstalledPackages=true`. The Mac's first instance therefore installs Hosting by itself; the
heartbeat and the self-update patcher both ship in Hosting. `MEMEX_FLEET_HOST=0` opts out. Inside the
autoupdate agent, a registry-mode re-apply also pulls the public GHCR image (`MEMEX_AUTOUPDATE_IMAGE=0`
opts out). A template that needs a newer platform, such as a package's `minMeshVersion`, therefore lands
with no hand on the machine. What the registry serves the instance is still its plan's decision.

**Control's record steers a fleet Mac's update line (`memex-local fleet steer`).** The record on control
(`Deployments/<mac>`: `updatePolicy` / `updatePattern`) is the source of truth, not the Mac's own Settings → Updates.
Every autoupdate tick (before the 6-hour brew throttle) and once at the end of `fleet join`, the Mac posts its signed
`/api/fleet/self-status` and reads the answer's `desired` block. It writes the declared line to
`~/.memex-local/update-line.yaml` (managed, 0600, layered AFTER the overlay) and, when it changed, re-applies the
chart with `update --skip-image`. The restarted portal converges `Admin/UpdatePolicy` to it at start. An unchanged
line re-applies nothing. A record that stops declaring removes the file. An unreadable answer changes nothing.
`fleet doctor` shows the declared and rendered lines side by side. Full account: MeshWeaver.Plugins
`Hosting/BackLease.md` §5.1.

**Control can also run a governed Restart or Roll ON this Mac, with no SSH** (BackLease §5.2). The same pass reads the
answer's `commands`, the Restart or Roll InstanceActions control filed on this Mac's record:
- A Restart is unattended under `hosting.restart`; a Roll needs one approval under `hosting.roll`.
- The pass runs each command once: `restart` restarts the portal, `update` runs `memex-local update --tag <tag>`.
- It keeps the outcome in `~/.memex-local/host-commands/` and posts it signed with this Mac's own key to control's
  heartbeat inbox, and the action finishes on it.
- An unknown operation or a malformed tag runs nothing and is reported Failed.
- `--no-apply` runs no command.

**…and the bench work: `harness-sync` and `bench`** (BackLease §5.2a, `share/bench-host.py`). Both are fixed operations
whose every argument is validated twice, by control and again here:
- `harness-sync <commit>` asks control's `/api/fleet/harness-token` (signed with this Mac's own key; control mints a
  short-lived `contents: read` App token only for a Mac holding the command, and it is never written to disk), checks
  with GitHub that the commit is on MeshWeaver.Plugins `main`, fetches `devtools/issue-replay` file by file against
  each git blob id, checks that the scripts are there and compile, runs the harness's own tests, installs it as
  `~/bench/harness@<sha12>/`, and renames a fresh symlink over `~/bench/harness-current`. While a runner, an agent or a
  supervised job works from the CURRENT harness, the sync is reported `Deferred`, is not ledgered, and runs again at the
  next tick. `~/bench/harness` and `~/bench/harness-v6` are never touched.
- `bench start|stop|status <job>` runs a job DECLARED on control (`Hosting/BenchJob`), never a command line: a
  benchmark or gen job under a supervisor with `bench-share.sh` semantics, from the `harness-current` it resolved once
  (`~/bench/jobs/<name>.{json,pid,log,stop}`). A solution-paths job runs `solution_paths.py --root <root> --all`,
  then `--flush`. `stop` writes the stop file. `status` reports the pid and the last log line.
- Exit 75 from `bench-host.py` is `Deferred`, 0 is `Done`, anything else is `Failed`, with the last line as the detail.
 On the control instance,
`Hosting/Heartbeats/Enrolments` lists every join with the first step not yet measured done.

## Further instances on this Mac (`memex-local instances`)

A Mac's FIRST instance (release `memex`) is its local control instance; further private instances are created
from it (MeshWeaver.Plugins `Hosting/MacStudioFleet` §3). Each is its own helm release `memex-<name>` of the same
chart in its own namespace `memex-<name>`, with its own Postgres (the chart's), its own data volume (a `local-path`
claim, `persistence.data.create` — never the first instance's `/var/lib/memex-portal-data` hostPath) and its own
generated `Ai__KeyProtection__MasterKey`.

```bash
memex-local instances create proof --host proof.<machine>.net.<domain> --owner-id <id> --owner-email <e-mail> \
    [--display-name "Proof"] [--cpu 2] [--memory-gi 6] [--storage-gi 20] [--package Plugins/Notes]… \
    [--chat-model <model>] [--no-embeddings]
memex-local instances list [--json]          # the inventory (below)
memex-local instances stop proof             # portal + database scaled to 0, data kept
memex-local instances start proof            # capacity-checked, scaled back to 1
memex-local instances update proof [--cpu 3] # re-layers, migrates (waits for the release's migration Job), then restarts
memex-local instances remove proof --confirm proof   # helm uninstall + the namespace, database and data volumes
```

**The layers**, in order: the chart's defaults, the shared local defaults, the Mac's model layer (`llm.auto.yaml`,
`llm.yaml`), registry mode, the fleet-host template, then the instance's own two layers in
`~/.memex-local/instance-state/<name>/` — `values.json` (registry id `<machine>-<name>` at the SAME registry as
the first instance, OPEN registration; `PluginCatalog__InstallByDefault__N` = `Plugins/Hosting` then the spec's
packages, with `InstallPreInstalledPackages`, the installer's own log lines at Information, and one NAMED registry `pluginCatalog.registries[{name, url, ref}]` per
`<Source>` those entries use (`Plugins` first), each at the registry URL — the platform matches an entry's `<Source>`
against the registries' NAMES, so `registryUrl` alone (one source named by its URL) installed nothing; the owner as `Auth__GlobalAdmins__0` + `Instance__Owner__Id/Email`;
`Portal__InstanceName`; the resources: LIMITS = the spec, clamped to the VM's allocatable size, REQUESTS = half
the limits — the chart rolls surge-first (maxSurge 1 / maxUnavailable 0), so during a roll both pods are scheduled,
and the capacity check reserves the full spec (steady request + surge request); with requests equal to limits a
4 CPU / 7 GiB instance on a 6 CPU / 10 GiB VM rolled into a surge pod that stayed Pending; the Ingress for the host with its TLS Secret; the
first instance's Microsoft sign-in, invitation-only, development sign-in off; the model endpoints pointed at the
instance's OWN namespace) and `secret-values.json` (0600: its Postgres password, master key, the sign-in secret).
The sign-in and the inherited model keys are read from the first instance's RENDERED configuration (its
ConfigMap and Secret), so they are what it actually runs, whichever layer set them. **Excluded:** the back-lease,
fleet, build-host, publish, internal and bridge layers and the first instance's overlay — those are the first
instance's own (its heartbeat, its keys, its names).

**Migration before every restart.** The instances run the node's moving `:latest` tags, shared with the first
instance, so any fresh pod may start a newer build than the instance's database was migrated for — the portal's
`DbVersionGate` then refuses to start. So `update` and `start` re-render the release (a fresh
`memex-migration-<revision>` Job), wait for that Job to complete, and only then restart the portal; a Job that does
not complete fails the operation and nothing is restarted. `memex-local update`, after it moved the images, runs
`instances follow-images`: the same migrate-then-restart for every running instance (a stopped one migrates at its
`start`).

**The instances follow the first instance.** The first instance also moves by itself: its in-pod self-update rolls it
onto an explicit version tag, and nothing used to re-render the further instances. One of them kept running an older
build behind a `:latest` that `IfNotPresent` never re-pulls, until the package catalogue refused every package for its
platform floor. So the executor compares each running instance's portal image with the first instance's every
`MEMEX_INSTANCES_FOLLOW_S` (default 600 s; `0` turns it off) while it is idle. For an instance that differs it files an
ordinary `update` job (`local-instance-<name>-follow-<time>`, requestedBy `memex-local`), which runs the same
migrate-then-restart, and its result lands in `results/`. Nothing is filed when the first instance's image cannot be
read, for a stopped instance, or while such a job is still waiting. `memex-local instances follow-first` runs one pass
by hand.

**Refused** (nothing changed, exit 3): a name not `^[a-z][a-z0-9-]{1,22}[a-z0-9]$`, a reserved one (`memex
control build e2e www api default monitoring ingress-nginx kube-system`, `kube-*`), a package not
`<Source>/<Package>` or more than 40, a remove without `--confirm <name>`, and a create/start whose CPU or memory
exceeds what the Colima VM has left (allocatable minus the running pods' REQUESTS — the numbers are named).

**Certificate.** Through the Mac's `cert` configuration (lego, DNS-01): the host must lie inside its zone; the
certificate becomes the instance's TLS Secret and `cert issue` (the daily renewal agent) renews every instance's
too. Without a configuration the instance is still created and the result says which step is missing.

**What the owner does** (printed as `actionsForOwner`, never done here): register
`https://<host>/signin-microsoft`, `/auth/callback/Microsoft` and `/auth/ea/callback` on the sign-in app (and
remove them after a remove); declare the private-network name — MagicDNS is authoritative for the network's zone, so
a public DNS record does nothing: one Headscale `dns.extraRecords` entry per instance, `<host>` → this Mac's
network address (`deploy/headscale/README.md`). A remove does NOT release the registry claim `<machine>-<name>`
(the registry has no unregister API): re-creating the same name needs a registry administrator.

### The executor — the bridge to the first instance's GUI (schema 1)

In registry mode `up`/`update` (1) layer `~/.memex-local/instances-host.yaml` on the FIRST instance only — a
read-write hostPath mount of `~/.memex-local/instances` at `/host-instances` and `Hosting__LocalInstances__Root:
"/host-instances"`, `…__Machine` (the fleet deployment id, else the short host name), `…__NetworkName` (the Mac's
private-network name, or empty) — and (2) load the launchd agent `com.memex.local.instances`
(`memex-local instances agent run`, KeepAlive). `instances agent off` removes it and keeps it off across updates;
`agent on|status|run-once` do what they say. `MEMEX_LOCAL_INSTANCES=0` opts the Mac out of both.

| File (under `~/.memex-local/instances`) | Written by | Shape |
|---|---|---|
| `jobs/<jobId>.json` | the portal, atomically (tmp + rename) | `{schema:1, jobId, operation: create\|start\|stop\|update\|remove\|buildhost, name, requestedBy, requestedAt, confirm (remove), spec (create, update, buildhost)}`; `spec = {hostName, displayName, owner{id,email}, resources{cpu,memoryGi,storageGi}, packages[], ai{chatModel, embeddings}}`; for **buildhost** (the Mac's build-host size from the portal's Settings — MeshWeaver.Plugins Hosting/BuildHostSize §2) `name` is null and `spec = {vmCpus, maxRunners}`, each `auto` or 1–99 (`vmCpus` ≥ 4), run as `memex-local buildhost set …` + `buildhost apply --resize` (steps `Validate`, `set`, `resize`, `k3s healthy`, `runners sized`; a rolled-back resize ends `Failed`); `jobId` `^[a-z0-9-]{1,100}$` = the file name |
| `running/<jobId>.json` | the executor: the claim (a rename — a job runs once) | the job, deleted at a terminal status |
| `results/<jobId>.json` | the executor, atomically, rewritten as it progresses | `{schema, jobId, operation, name, status: Running\|Succeeded\|Failed\|Refused, message, startedAt, updatedAt, finishedAt, steps[{name, status: Done\|Running\|Failed\|Skipped\|Pending, detail}], log[≤200], url, actionsForOwner[]}` — the PORTAL deletes it after recording the terminal result |
| `inventory.json` | the executor, every 30 s and after each job | `{schema, sampledAt, machine, networkName, agentVersion, capacity{vmCpu, vmMemoryGi, requestedCpu, requestedMemoryGi}, buildHost{vm{cpu, memoryGi, diskGi}, runners{min, max, cpu}, settings{vmCpus, maxRunners: {value, source: environment\|owner\|fleet\|auto, detail, valid}}} (each part null when not measured), instances[{name, namespace, release, hostName, url, state: Running\|Stopped\|Starting\|Failed\|Removing, ready, health: Healthy\|Degraded\|Unreachable\|Unknown, healthDetail, nameResolves, certificateExpires, image, owner, resources, packages, createdAt, registeredAs}]}` — the first instance is not listed |

A job file that is not valid JSON, fails validation, or whose name is not a job id gets a `Refused` result naming
why (`invalid-<name>` for the last). A job whose id already has a terminal result is not re-run. A job left in
`running/` by an executor that died is ended `Failed` at its restart, never re-run behind the requester's back.
Health is the instance's own `/health` read THROUGH THE CLUSTER (the API server's service proxy), not the private
network; `nameResolves` asks MagicDNS (100.100.100.100); `registeredAs` is the id the instance's own database
holds a registry credential for.

🚨 **The instances' state and secrets are NOT in the mounted directory** (`~/.memex-local/instance-state/<name>/`).
Colima mounts the home directory with virtiofs, where every uid in the VM reads and writes as the Mac's user —
measured on a Mac Studio (2026-11-08): `nobody` inside the VM created a file in a `0755` directory. A `0600` file
inside the mount would therefore be readable by the first instance's pod.

## Idle-only models — CI first, a large model when the build host is idle

A Mac Studio that is a CI build host (Colima profile `build`) AND serves tokens cannot hold the build VM and a large
model at once. Measured on a 128 GB M5 Max (2026-11-12): the build VM holds about 56 GB resident even when idle, and
`gpt-oss:120b` needs about 70 GB. The owner therefore declares the models that may run ONLY while the build VM is
stopped (MeshWeaver.Plugins `Hosting/BackLease` §15.9):

```bash
memex-local backlease accept tokens --idle-only-models gpt-oss:120b   # none withdraws them
memex-local update                                                   # the portal re-renders with the key
```

That writes `Hosting__BackLease__Accept__Tokens__IdleOnlyModels__N` into `~/.memex-local/backlease.yaml` beside the
other token keys (each idle-only model is added to `…__Tokens__Models__N` too — the claim names it, and control refuses
a model the opt-in does not list), and loads the launchd agent `com.memex.local.buildhost-idle`
(`memex-local buildhost idle run` → `share/buildhost-idle.py`). It is not asked interactively, like the token slots.
`backlease status`, `buildhost idle status` and `fleet doctor` show the declaration and the current state.

**Only on a Mac that takes fleet jobs.** When the back-lease layer records NO to jobs, there is no CI to yield to and the
governor would START the build VM for CI demand (unloading the models to do it), so `accept`, `enroll` and `update`
install none and remove one that is there, with its state file — the worker then serves no idle-only model; offer the
model in `--models` to serve it outright on such a Mac. The fleet bootstrap (1.14.0) keeps a NO from the Intune profile
(`AcceptJobs<Class>` / `AcceptJobs`) on every run and removes the governor too.

**The state file** — the ONLY thing the portal's token worker reads: `~/.memex-local/backlease/buildhost.json`,
mounted read-only as `/host-readings/buildhost.json`, written atomically (a temp file in the same directory, then a
rename): `{"state":"running|draining|stopped","since":"<ISO-8601 UTC>","reason":"<short text>"}`. The worker lists an
idle-only model in a claim only while it reads `stopped`; an absent or unreadable file serves none.

**The reads, every 15 s** (only while idle-only models are declared and the Mac has the build profile):

| read | how | when it fails |
|---|---|---|
| CI demand | `GET {Hosting__ReportTo}/api/builds/queue?channel=mac`, anonymous → `demand` (claimable + running) | counts as DEMAND — CI first: nothing stops, a stopped VM drains |
| idle-only demand | `POST {control}/api/fleet-models/demand {"host","models"}`, signed with the Mac's own key exactly as the token worker signs: `X-MeshWeaver-Deployment`, `X-MeshWeaver-Timestamp` (unix s), `X-Hub-Signature-256: sha256=hex(HMAC-SHA256(key, "<dep>\n<ts>\nPOST /demand\n\n\n<body>"))` | counts as NO idle demand — CI first (a control that does not serve the route yet answers 404) |

The key is `Hosting__ModuleReportSecret` from `fleet.yaml` (else the overlay). It is never printed, logged or passed on
an argument list.

**The state machine** (it never preempts a running step, and never touches the Ollama server or another model):

| from → to | when | what it does |
|---|---|---|
| running → stopped | CI demand 0 AND an idle-only job is queued for this Mac | re-reads the CI demand, then `colima stop -p build` (kubectl context kept), then writes `stopped` |
| stopped → draining | CI demand > 0 or unread, OR no idle-only job queued or running for 10 min, OR the declaration withdrawn | writes `draining` FIRST: the worker claims no new idle-only job, the step in progress finishes |
| draining → running | every idle-only model reports `running == 0` (or the demand is unread; or 30 min passed) | unloads each idle-only model (`POST 127.0.0.1:11434/api/generate {"model":m,"keep_alive":0}`); while `GET /api/ps` still lists one, it stays `draining` and retries (bounded by the 30 min); then `colima start -p build`, writes `running` |

Every transition and every changed reading is logged to `~/.memex-local/buildhost-idle.log`. `buildhost apply` does not
start a VM the governor stopped (it says so); `fleet doctor` reads a VM stopped for an idle-only model as green. The
timings are overridable for a test: `MEMEX_IDLE_INTERVAL`, `MEMEX_IDLE_GIVEBACK`, `MEMEX_IDLE_DRAIN_MAX`.

**Not covered:** a headless host (no GUI login session) gets no agent — it says so and serves no idle-only model; the
release follower's helm calls against the stopped build VM fail and retry until it is back.

## A queue job's work directory

A queue job that writes on its machine gets one directory, `~/.memex-local/jobs/<job-id>`, and declares which files in it stay
(`outputs`) and which may go (`scratch`).
The contract is MeshWeaver.Plugins `Hosting/FleetMonitoring` §5f. `share/job-workspace.py` is the machine's half:

```bash
job-workspace.py prepare job.json            # dry run: says what it would create
job-workspace.py clean   job.json            # dry run: says what it would remove
job-workspace.py clean   job.json --apply    # removes it, and answers with the bytes freed and kept
```

- It removes only declared scratch. An output inside it stays. What is neither is left and named in `failure` (exit 1).
- Without `--apply` nothing is created or removed, and the answer carries `"dryRun": true`.
- It works only inside the job's own directory, and only when it created that directory itself. The path is derived from the job's
  id. Links are removed, never followed. Another volume mounted inside is not entered.
- It refuses (exit 2, nothing touched) a job that still runs, another attempt's directory, a path that is not the job's own, and
  an entry that leaves the directory or names everything. What it could not remove is named in `failure` (exit 1).
- The directory itself stays, with the outputs in it.

**Nothing calls it yet.** The queue's record has no `scratch` field, so today every cleanup would
remove nothing. No queue job runs on a machine today, and there is no route that reports a cleanup back.

## Auto-update of the CLI and its chart — on by default

A Homebrew install keeps **itself** current: `memex-local up` and `memex-local update` arm a
launchd agent (`com.memex.local.autoupdate`) on every Homebrew install, and every 6 hours it
runs `brew update` + `brew upgrade memex-local`. When a release changed the vendored chart or
the `share/` assets, the agent re-applies them with `memex-local update --skip-image`, which
keeps the running images and restarts the portal once. A release that changed only the script
restarts nothing. It also refreshes the auto-roll's tick copy, so that agent never keeps
running an old CLI.

```bash
memex-local autoupdate status   # RUNNING / OFF, and the last line of ~/.memex-local/autoupdate.log
memex-local autoupdate off      # stop it; remembered, so `up`/`update` do not re-arm it
memex-local autoupdate on       # resume
```

### A headless Mac: the system LaunchDaemon (`autoupdate on --system`)

A LaunchAgent lives in the `gui/<uid>` domain, and that domain exists only while the person is
logged in at the console. A fleet Mac that reboots with nobody logged in (no auto-login) therefore
has no running agent. Until 2026-11-24 `autoupdate on` then aborted inside `launchctl` (rc 134)
without printing anything. The agent's tick is also what runs the fleet steer and the host
commands that control hands a Mac on its record (`harness-sync`, `bench`, `restart`, `update`),
so a headless Mac received none of them.

`autoupdate on` now FAILS loudly when there is no console session and prints the one command
that works. `autoupdate status` prints the same command whenever the agent is stopped and no
console session exists:

```bash
sudo /opt/homebrew/bin/memex-local autoupdate on --system            # on the Mac
ssh -t <mac> sudo /opt/homebrew/bin/memex-local autoupdate on --system # over ssh; sudo asks for the password
memex-local autoupdate status                                       # RUNNING — system LaunchDaemon (…, as <user>)
sudo /opt/homebrew/bin/memex-local autoupdate off --system           # remove it (remembered, like `off`)
```

`--system` writes `/Library/LaunchDaemons/com.memex.local.autoupdate.plist` (root:wheel, 0644),
then enables it and bootstraps it into the `system` domain, so it starts at boot with nobody
logged in. It runs the same tick as the agent (`<prefix>/bin/memex-local autoupdate _tick`, every
15 minutes, `RunAtLoad`, `KeepAlive` on failure). It runs **as the invoking user**:
`UserName` = `SUDO_USER`, or `--user <name>`, never root, because Homebrew, `~/.memex-local`
and the VM all belong to that user. `HOME`, `USER` and `PATH` are those of the user. Its log is the
user's `~/.memex-local/autoupdate.log`, created by the user before launchd opens it. Only one
domain runs at a time: installing the daemon boots the gui copy out and removes it, while the
daemon exists `up`/`update` arm no agent beside it, and `autoupdate off` without root refuses
and names the sudo command. Without root, `--system` changes nothing and prints the command.
A re-run is idempotent: the old job is booted out first. sudo strips the environment, so a user whose
`~/.memex-local` is relocated passes it explicitly (`sudo MEMEX_LOCAL_HOME=<dir> … autoupdate on --system`),
and the daemon then carries it. `status` needs no sudo: launchd answers `print system/<label>` for any user. A refused `enable` or `bootstrap` is a
red line, never a green one.

What the tick reads needs no console session. The heartbeat key used for the signed
self-status and the host-command reports is a FILE (`Hosting__ModuleReportSecret` in
`~/.memex-local/fleet.yaml` or the overlay, mode 0600, read by the user). Nothing on the tick's
path reads a keychain: the harness token for `harness-sync` is fetched from control per command
and never stored. **Not covered by the daemon:** the other per-user agents (the port-forward that
also starts Colima, the back-lease sampler, the instances executor) are still LaunchAgents. On a
headless Mac a host command that needs the running stack (`restart`, `update`) therefore fails
until the stack is up. `harness-sync` and `bench` need only `python3`, the network and Ollama.

Why it is the default (2026-10-30): the portal image and the packages already update in
place, but registry mode's in-pod image self-updater is switched on by a values layer that
ships **with the CLI**. A CLI that is never upgraded therefore also leaves the image updater
in detect-only mode. A checkout (run-from-checkout) and a headless `.pkg` host are never armed.
When Homebrew refuses (an outdated Xcode, an untrusted tap), the log line carries Homebrew's
own message, and the agent retries on the next window.

## Auto-update (auto-roll) — the local equivalent of AKS self-update

On AKS the portal self-updates by polling ACR and patching its own Deployment
(`SelfUpdateHostedService`, per [`ReleaseStrategy.md`](../../src/MeshWeaver.Documentation/Data/Architecture/ReleaseStrategy.md)).
That in-pod poll **cannot work locally** — the local images are built straight into
Colima's Docker store, never pushed to a registry the pod can list (the in-pod
`AcrTagLister` would fail the Azure→ACR token exchange). So locally the same
*outcome* is driven from the **host** instead:

```bash
memex-local autoroll up        # arm it (once)
```

This installs a launchd agent (`com.memex.local.autoroll`) that, every 30s:

1. **Pins the portal Deployment to the moving tag** `…/memex-portal-ai:latest`
   (`imagePullPolicy: IfNotPresent` — k3s reuses the Docker-store image, no pull).
2. Watches the **portal** *and* **migration** `…-local:latest` image digests.
   When a build changes one, it first **retags** that fresh `…-local:latest` onto
   the chart ref the cluster actually runs (`…/memex-portal-ai:latest`,
   `…/memex-migration:latest`) — so even a bare `dotnet publish` (which only writes
   `…-local:latest`) goes live — then:
   - **migration first** — re-runs the migration as a one-shot Job against the
     main DB and **waits for it** (the portal's `DbVersionGate` blocks boot until
     the schema is current; if the migration fails it leaves everything on the
     current images and retries — it never rolls the portal onto a schema it
     can't run);
   - then **`rollout restart`** the portal so the rebuilt image goes live.

So after `autoroll up`, **any rebuild** — `memex-local update`, `memex-local up
--build`, or a bare `dotnet publish -t:PublishContainer` of the portal/migration
— auto-deploys within ~30s, with **no manual `kubectl set image`** (the retag in
step 2 is what makes the bare-`publish` case work — without it the roll would
re-run the old chart-ref image).

> **Do you need to install anything first?** No. `autoroll` uses **launchd**
> (built into macOS) plus `docker` + `kubectl`, which are already `memex-local`
> prerequisites (`LocalColimaMac.md` §1). Nothing new to install.

`autoroll status` shows whether the watcher is running and the last-rolled portal
and migration digests; `autoroll down` stops it (the portal stays on its current
image). The log is `~/.memex-local/autoroll.log`. Only the **portal** Deployment is
rolled in place; the **migration** is re-run as a Job (it has no Deployment).

## How each `LocalColimaMac.md` step maps into the CLI

| Doc section | Manual step | CLI implementation (function in `bin/memex-local`) |
|---|---|---|
| §1 Prerequisites | `brew install colima kubectl helm mkcert ollama socket_vmnet` + .NET SDK | Formula `depends_on`; `preflight()` re-checks at runtime |
| §2 Colima k3s | `colima start --kubernetes --cpu 8 --memory 16 --k3s-arg=--disable=traefik --k3s-arg=--kubelet-arg=root-dir=/var/lib/rancher/kubelet`; verify context/node; warn when an existing VM lacks root-dir | `start_colima()`, `cmd_kubelet_root()` |
| §3 Image (A) | pull multi-arch from ACR, verify `arm64` in manifest, retag | `image_pull_acr()` (`up --from-acr`) |
| §3 Image (B) | `dotnet publish -t:PublishContainer` portal+migration, `docker tag` to chart name | `image_build_local()` (default) |
| §4 Helm | `helm upgrade --install memex deploy/helm -f values.yaml -f overlay -n memex` | `helm_deploy()` + `ensure_overlay()` |
| §4 Postgres PVC | shipped by the chart (StatefulSet, 10Gi PVC, pgvector pg17) | unchanged — chart is source of truth |
| §5 ingress-nginx | `helm upgrade --install ingress-nginx … ClusterIP, no admission webhooks` | `install_ingress_nginx()` |
| §5 mkcert TLS | `mkcert -install` + mint cert + `kubectl create secret tls memex-portal-tls` | `setup_tls()` |
| §6 Hostname | `memex.localhost` (auto-resolves), port `8443` | constants `HOSTNAME_LOCAL` / `HOST_PORT` |
| §7 Durable access | `port-forward.sh` + `com.memex.local.plist`, `launchctl bootstrap` | `install_launchd()` (assets in `share/`) |
| §10 Local LLM | `brew services start ollama` (loopback 127.0.0.1:11434, `OLLAMA_FLASH_ATTENTION=1`, `OLLAMA_KV_CACHE_TYPE=q8_0`; memex-local's own agent as the fallback; the VM reaches it through its gateway); `ollama pull qwen3.8:27b-mlx`; the portal calls `http://ollama.memex.svc.cluster.local:11434/v1` — a Host Ollama admits (the short name `ollama:11434` is answered 403) | `setup_ollama()` + `ensure_chat_model()` + tracked defaults (endpoint, `ollama.external`) + `~/.memex-local/llm.auto.yaml` (model, context window, `AI__Tiers__chat`, gateway IP) + `llm_chat_smoke()` (a real completion from inside the pod; `up`/`update` fail on a 403 or any non-200). **Embeddings are local too:** `ensure_embed_model()` pulls `bge-m3` (1024-dim, multilingual), `llm.auto.yaml` sets `Embedding__Provider=Ollama`, `Embedding__Endpoint` (the same host-safe endpoint) and `Embedding__Model` for the portal AND the migration Job (which sizes the vector columns and backfills), and `embed_smoke()` proves a vector of the platform's width from inside the pod — a Mac install never embeds in the cloud. **Every other AI service too:** `llm.auto.yaml` maps the `utility`, `reasoning` and `review` tiers to the chat model and `coding` to the code model when Ollama has it (an unmapped tier falls to a cloud default), and OCR stays on the vision model `resolve_ocr_vision()` picks (`Ocr__Engine=OllamaVision`, the same endpoint); `ocr_smoke()` proves an image read from inside the pod and gates `up`/`update` |
| §11 Observability | `helm upgrade --install loki grafana/loki-stack -f share/values.observability.yaml` (sized for the VM; `fleet join` runs it) | `cmd_observability()` |
| §12 Instance identity | `Portal__InstanceName/Color` | overlay `config.memex_portal` |
| §14 Verify | assert the portal is USABLE — it serves, `/login` is routed, and the DefaultViews/GraphViews packs are present | `verify_usable()` (`up` / `update` / `verify`; behaviour-tested in `test/run-tests.sh`) |
| §14 Troubleshoot (stale forward) | restart the port-forward after a rollout | `cmd_port_forward()`; `update` auto-refreshes it |
| §16 Plugin registry | mount the plugin checkouts + configure them as sources/grants | `plugin_repo_paths()` + the `pluginCatalog.*` `--set`s in `helm_deploy()` |
| §16 New instance | mint an `mwr_` key → own DB → deploy a self-registering portal → verify | `cmd_instance()` (`inst_mint_key`, `inst_registered_id`, `inst_installed_packages`) |
| Self-update (ReleaseStrategy) | in-pod patch per `Admin/UpdatePolicy` (Continuous default) — can't see local-built images | `cmd_update()` = manual roll; `cmd_autoroll()` = host-side auto-roll on a new local build (the local stand-in for the in-pod poll; see "Auto-update" above) |

`down` reverses §7 (launchd) and §4 (Helm release) while **retaining the Postgres
PVC** so data survives — exactly the "survives reboot" property the doc emphasises.
`--purge` is the explicit data-wipe.

## Full logging (verbose) — and what is **not** touched

`LocalColimaMac.md` wants logs turned up locally. The chart's portal `ConfigMap`
passes a `config.memex_portal` key it does not name through verbatim, so the
overlay's level reaches the pod — but `memex-local` also honours `MEMEX_LOG_LEVEL`
at run time, without a re-render. So the verbose level is applied **two
complementary ways**:

1. **Declared in the overlay** (`config.memex_portal.Logging__LogLevel__Default:
   "Debug"`) — rendered into the ConfigMap by the chart's pass-through.
2. **Applied as a deployment-config override** by `apply_logging()` after every
   Helm upgrade: `kubectl set env deployment/memex-portal-deployment
   Logging__LogLevel__Default=$MEMEX_LOG_LEVEL`. A container `env` entry **wins
   over `envFrom`**, and it's idempotent (same value → no rollout).

Set `MEMEX_LOG_LEVEL=Trace` for maximum verbosity. Logs are one command away:
`memex-local logs` (portal), `--migration`, `--postgres`.

> 🚨 This installer **never edits any committed `src/**/appsettings*.json`** — per
> `AGENTS.md` those are production contract. Verbose logging is purely a runtime
> deployment-config override on your local cluster.

## Postgres (durable)

Postgres is the chart's in-cluster `StatefulSet` (`pgvector/pgvector:pg17`) on a
**10Gi PVC** via `volumeClaimTemplates` — unchanged. `down` keeps it; only
`down --purge` deletes it. The password is generated once into the overlay and
reused across the migration/portal secret groups (the chart builds the connection
strings from it).

## Files in this directory

| Path | What |
|---|---|
| `Formula/memex-local.rb` | Homebrew formula (deps + install + caveats + test) |
| `bin/memex-local` | the orchestration CLI (all subcommands) |
| `share/values.local.yaml` | local Helm overlay template (full logging + pg + ingress + ollama + instance id) |
| `share/port-forward.sh` | the §7 port-forward script (started by launchd) |
| `share/com.memex.local.plist` | the §7 launchd login-agent template |
| `share/tools.manifest` | the ONE toolchain declaration: per tool its formula, version floor, vendored pin and probe; per vendored tool the sha256-pinned release asset (read by the CLI, the `.pkg` build and its postinstall; drift against the formula's `depends_on` is a red test) |
| `share/tools.sh` | the resolver: existing installation first (floor met), the `.pkg`'s vendored copy second — `need`, `preflight`, `doctor` |
| `share/instances.py` | further instances on this Mac (`memex-local instances`) and the executor of the first instance's "new instance" GUI — see *Further instances on this Mac* |
| `share/com.memex.local.instances.plist` | the executor's launchd login-agent template |
| `share/buildhost-idle.py` | the idle-only models governor — CI first, a large model only while the build VM is stopped for it — see *Idle-only models* |
| `share/com.memex.local.buildhost-idle.plist` | its launchd login-agent template |
| `share/bench-host.py` | the Mac half of control's `harness-sync` and `bench` host commands — see *Join the fleet* (BackLease §5.2a) |
| `share/job-workspace.py` | a queue job's one work directory: creates it, and after the job removes what the job declared as scratch — see *A queue job's work directory* |

State lives in `~/.memex-local/` (overlay, mkcert cert/key, port-forward script +
log, ollama log, grafana password) — exactly the paths the doc uses.

## Environment overrides

| Var | Default | Purpose |
|---|---|---|
| `MEMEX_REPO` | auto-detected from checkout | repo root for chart + local build |
| `MEMEX_CHART_DIR` | `$MEMEX_REPO/deploy/helm` or vendored copy | explicit chart dir |
| `MEMEX_LOG_LEVEL` | `Debug` | verbose log level (`Trace` for max) |
| `MEMEX_COLIMA_CPU` / `MEMEX_COLIMA_MEM` | `8` / `16` (or the profile's) | VM sizing (§2) |
| `MEMEX_OLLAMA_MODEL` | `qwen3.8:27b-mlx` / `qwen3:8b` by host memory (or the profile's) | the default chat model `up`/`update` pull and the portal names; `none` skips it |
| `MEMEX_EMBED_MODEL` | `bge-m3` | the local embedding model (semantic search + content indexing) `up`/`update` pull and the portal and migration name; `nomic-embed-text` and `mxbai-embed-large` are the others the platform sizes; any other is refused; `none` leaves embeddings OFF (said, not silent) |
| `MEMEX_RESIDENCY` | unset (none declared) | where this install processes prompts (`Eu`, `Global`, ISO code such as `CH`); `up` persists it (above) |
| `MEMEX_LLM_SMOKE` | `1` | `0` skips the post-install chat smoke (loudly) |
| `MEMEX_OCR` | unset | `none` turns the local OCR engine off. Unset: when the chat model reports the `vision` capability, `llm.auto.yaml` declares `Ocr__Engine=OllamaVision` on the same host-safe endpoint and model, so every instance on the Mac reads and describes pictures and scanned pages (MeshWeaver.Plugins `Indexing/DocumentEnrichment`); a chat model without vision is said loudly by `up`/`update` and reported red by `status`/`doctor` |
| `MEMEX_PROFILE` | unset | Mac host profile, `mac-studio` or `mac-mini` (below) |
| `MEMEX_CHANNEL` | unset (`main`) | release-channel label `up`/`update`/`autoroll` follow (below) |
| `MEMEX_PORT` | `8443` | host port for the forward (§6/§7) |
| `MEMEX_LOCAL_HOME` | `~/.memex-local` | state directory |

## Validation & what must be verified on a real Mac

Validated here (syntax / correct-by-construction):

- `ruby -c Formula/memex-local.rb` — formula parses.
- `bash -n bin/memex-local share/port-forward.sh` — scripts parse.
- `shellcheck` clean (if installed).
- Every `LocalColimaMac.md` manual step traces to a CLI function (table above).

Cannot be run in this environment — verify on a real Apple-Silicon Mac:

- `brew install` of the formula (needs Homebrew + network).
- `colima start --kubernetes` (needs virtualization + `socket_vmnet`).
- `mkcert -install` (writes the CA to the **System keychain** — interactive auth).
- `brew services start ollama` + `ollama pull qwen3.8:27b-mlx` (downloads the model; needs the Metal GPU
  for performance).
- The local-build image path (`dotnet publish -t:PublishContainer`) and/or the
  ACR pull (`az acr login`).
- The end-to-end `curl https://memex.localhost:8443/` returning `http=200`.

## Publishing a Mac on the private network

`memex-local publish on --sign-in microsoft --tenant <directory id> --client-id <id> < secret-file`
makes the portal also answer at the Mac's **own name on the private network** — the MagicDNS name
`tailscale status --json` reports as `.Self.DNSName` (e.g. `mac-1.<tailnet suffix>`), read by the
command and never typed. A member device on the network opens `https://<that name>` and reaches the Mac
directly: nothing public is involved and no bridge is needed. This is the default; `--tailnet-only` says
it explicitly. Without tailscale, or with tailscale not connected, there is no such name and a tailnet-only
publish refuses, saying why.

It writes `~/.memex-local/publish.yaml` (0600): the name as an additional ingress host (the portal's
links keep `memex.localhost`), the Microsoft sign-in (a NAMED directory only), and invitation-only
admission — the first person to sign in becomes the administrator, everyone after needs an invitation.
The client secret is read from STDIN, never an argument, and never printed. The portal treats the tailnet
name like any non-local host, so the real provider signs people in there; the development sign-in answers
on localhost names only, and never for a request the entry point marked (Google, Apple and LinkedIn are a
follow-up: the chart carries no client secret for them yet). `publish status` reads it back;
`publish off` removes it; `memex-local update` applies either.

While the layer exists the front door (`share/port-forward.sh`) binds **loopback only, on the
unprivileged port alone** (macOS allows an unprivileged low-port bind on wildcard addresses only), so
locally the portal is `https://memex.localhost:<port>` (default 8443). The private network gets its
OWN entry point (`share/network-entry.yaml`, a small in-cluster Caddy behind its own loopback forward on
8446): `tailscale serve --tcp 443 tcp://127.0.0.1:8446` is the one way in, and the proxy has one site per
published name, each marking EVERY request `X-MeshWeaver-Provenance: tailnet` (overwriting whatever the
sender claimed) — there is no unmarked site, and a name the Mac does not publish gets no answer. The
network policy must let no member reach 8443, 8444 (the e2e portal) or 8446 (a user-space network client
delivers to loopback-bound ports too): TCP 443 is the one way in.

### What a member device needs

1. **Join the private network** (MeshWeaver.Deploy `deploy/headscale/README.md`) with MagicDNS on, so the
   Mac's name resolves.
2. **Trust the entry point's CA.** The entry point serves `tls internal`: a certificate from its own
   local CA, which no browser and no WKWebView trusts until the device does. On the published Mac, after
   `memex-local update`:

   ```bash
   memex-local publish ca > memex-entry-ca.crt
   ```

   prints the root certificate (PEM). It lives on the entry point's data volume, so a pod restart or a
   re-publish keeps the same root and a device trusts it once; `publish off` keeps it too
   (`kubectl -n memex delete pvc memex-network-entry-data` forgets it). Install it on the device:
   - **macOS**: `sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain memex-entry-ca.crt`
     (or open it in Keychain Access and set *When using this certificate: Always Trust*).
   - **iOS / iPadOS**: AirDrop or mail the file, install the profile (Settings → *Profile Downloaded*),
     then turn it on under Settings → General → About → *Certificate Trust Settings*. Safari and the apps'
     WKWebView use that trust store.
   - **Windows / Linux**: import it as a trusted root (`certutil -addstore Root`, or
     `/usr/local/share/ca-certificates/` + `update-ca-certificates`), and in Firefox under its own
     certificate settings.
3. **Register the sign-in redirect URI for the tailnet name** on the provider's app registration —
   for Microsoft `https://<tailnet name>/signin-microsoft` (`publish on` prints the exact URI for every
   name). Without it the provider refuses the sign-in with a redirect-URI mismatch. The command changes
   no app registration itself.

### Also at a public name (optional)

`memex-local publish on --host <name> --sign-in microsoft …` ADDS a public name the private network's
ingress bridge (`deploy/tailnet-bridge/`) forwards to the same port 443 with `Host` = the public name. The
tailnet name is still published beside it when tailscale reports one (without one the public name is
published alone, and the command says so); each name gets its own marked site and needs its own redirect
URI. A public name is never the default.

### A fleet Mac's public name (internal-only Macs): `internal public-host`

A fleet Mac runs **internal only** (`memex-local internal on`, installed by the fleet bootstrap from the sign-in
the join handed over): its own Ingress for its private-network name, `tailscale serve --tcp 443` straight to the
loopback front door — not the `publish` entry point above, so `publish on --host` does not apply to it. When the
estate publishes such a Mac through the ingress bridge (Systemorph/Memex `Deployments/Network` → *A Mac at a public
name*; the bridge's on/off switch on the control instance decides whether the name is reachable at all), the Mac's
side is:

```bash
memex-local internal public-host add moench.meshweaver.cloud   # remove <name> · list [--apply]
```

It records the name in the internal-only layer (`#PublicHost:`, 0600, beside `#Host:`), re-applies the internal
Ingress with one more rule for it (same backend; TLS stays the private name's — the bridge ends TLS for the public
name and skips verification inside WireGuard), and prints the redirect URIs to add to THIS Mac's own sign-in app
(`https://<name>/signin-microsoft`, `/auth/callback/Microsoft`, `/auth/ea/callback`). The sign-in and its secret are
untouched; a later `internal on` (a rotated secret, the bootstrap's hand-over) keeps the names. Nothing about the
network changes: the name answers only while the bridge forwards to this Mac.


## `fleet join`: environment switches

| Variable | Default | Effect |
|---|---|---|
| `MEMEX_BUILDHOST_REGISTRY_BUNDLES` | `0` | `1` attaches the build host with the registry bundle index (H8): the registry key and the `pluginsRegistry` URL are passed to `first-attach.sh`. It stays off by default because the registry serves the mixed AI package as an assemblies-only bundle, which module-fetch refuses, so an H8 host never claims a run (measured 2026-11-07 and 2026-11-10). |
| `MEMEX_KUBELET_ROOT_WAIT_TRIES` / `MEMEX_KUBELET_ROOT_WAIT_S` | `12` / `5` | How often and how long `kubelet-root apply` re-reads the kubelet's pods directory (as root) before it reports it missing. |
| `MEMEX_ATTACH_VENV` | `~/.mw-attach-venv` | Where `first-attach.sh` keeps its private PyYAML interpreter when `python3` has none. |
