# A Mac as a fleet build host

A Mac that leases capacity back to the fleet runs the fleet's build jobs in a Colima profile of its own
(`build`: a Virtualization.framework VM, containerd, k3s, the `build-host-mac` runners under KEDA). The
portal that `memex-local` runs stays in its own profile (`default`), and Ollama runs natively on the host.

| What | Where |
|---|---|
| Size the build VM and the runners from the host | `memex-local buildhost plan \| apply [--resize] \| status` (`deploy/homebrew/bin/memex-local`) |
| First attach: AppArmor profile, Secrets, the `build-host-mac` release | `first-attach.sh` (this directory), header for the steps; `memex-local buildhost attach` runs it from the items a join kept |
| Following the sealed set from then on (no hand re-attach to move a set) | `follow-set.py` (this directory), installed by `first-attach.sh` step 6 |
| The runners' values | `build-host-mac.values.yaml` |
| Fleet jobs at the lowest priority | `deploy/homebrew/share/buildhost-priority.sh` (below) |
| Fleet traffic yields to the owner's network | `deploy/homebrew/share/vm-netshape.sh` (below) |

## Sizing: fewer runners before none, and the reserve is what the Mac SERVES (2026-11-15)

Measured on the first Mac mini (18 cores, 64 GiB, portal VM 16 GiB): `buildhost plan` refused it outright — 4 runners
by CPU, `(17 − 4) / 4` GiB each, under the 8 GiB a runner needs — and blamed the disk. The plan now:

- **fits the runner COUNT to every resource**: runners = the fewest of `VM CPU / 4`, `(VM GiB − 4) / 8` and the runs
  the build disk holds. When memory is the limit, the VM's CPU is shared out over the runners that remain (that mini:
  one runner of 16 CPU / 13 GiB). Stage slots follow the CPU but never exceed the memory limit at 2 GiB per concurrent stage (the runner refuses to start otherwise: `MW_BUILD_STAGE_SLOTS 8 in 13.0 GiB`), so that runner gets 6. The plan refuses only when not even one runner fits, and the error names
  the resource (`kind=memory|cores|disk`) with that resource's remedy — for memory, a smaller token model, an
  idle-only model, or NO to jobs; never "free disk".
- **reserves the largest model the Mac ANSWERS with**: the token models the owner offers (`backlease accept tokens
  --token-models`, idle-only ones excluded — they run only while the build VM is stopped) and its own chat model. A
  pulled model nobody serves reserves nothing; the mini's refusal came from a 23 GiB model still in `ollama list`.
- **writes the sizing before the release exists** (`~/.memex-local/buildhost-follow/<profile>/sizing.yaml`).
  `first-attach.sh` checks the fit with it and installs the release with it, as the follower already upgrades with it.
  Without it the attach checked the values file's two standing 20 GiB runners against a 17 GiB VM and stopped at 0/6.

**A join whose build step failed needs no rejoin.** The worker token, the pull password, the optional registry key and
their facts are kept in `~/.memex-local/enrol/buildhost/` (0700, files 0600) until an attach succeeds; `memex-local
buildhost attach` finishes it (build VM → release → sizing) and removes them. Before, the join removed them with its
other temp files, and the only way back was a fresh join with a second Approve on control.

## The host follows the sealed set — never re-run first-attach to move it

`first-attach.sh` step 6 loads the launchd agent `com.memex.local.buildhost-follow.<profile>` (`follow-set.py`, this
directory). Every 5 minutes it reads the COMPLETE set the followed channel runs from control
(`GET /api/builds/channels/latest/set`: the set CD sealed, armed and handed over). When the `build-host-mac` release runs
another set, it re-applies the chart first-attach copied beside it (`~/.memex-local/buildhost-follow/<profile>/helm`) with
exactly the four set values (`--reuse-values`, the profile's own kube context).

- **Draining** is the chart's own rollout. On SIGTERM a runner stops claiming and finishes the run in hand, within
  `terminationGracePeriodSeconds`, which is the run deadline.
- **It fails closed.** Nothing is applied when control is unreachable, the set is incomplete or malformed, the release
  is mid-operation, or no chart sits beside the agent. Each pass writes one line to `follow.log` beside it.
- **Why it follows `latest`:** that set is what main is built against, and it is the set a Mac must present to serve
  `latest`'s runs.
- **The hosts carry the machine's name.** When the Mac has enrolled for back-lease (`~/.memex-local/backlease.yaml`
  names its `Hosting__Deployment`) and the chart reads `buildHosts.machine`, every pass sets it, so each runner claims as
  `<machine>-<pod>` instead of `build-host-mac-<rs>-<pod>`. Two Macs serving one queue are then told apart, and the
  fleet's price list credits a run to the machine by host prefix (`hosts: ["<machine>-"]`; MeshWeaver.Plugins
  `Hosting/BuildQueue.md` §2a). A release that does not carry it yet is applied once, even on an unchanged set. A chart
  that renders `MW_BUILD_MACHINE` also makes every claim NAME the machine (`machine`), so control hands the Mac work only
  under its owner's jobs opt-in and ceilings (MeshWeaver.Plugins `Hosting/BackLease.md` §13.2); that chart reaches a Mac
  with its next re-attach.
- **Pin a host** by attaching with `--follow off`.
- **A chart change needs no re-attach either.** Each pass also reads this repository's `main`. When `deploy/helm` or
  `deploy/backlease` changed and the chart gate's required checks are green, it stages that commit's chart, values and
  follower script, and applies them in one full `helm upgrade`.

Measured motivation, why the host pulls rather than control pushing, and how to operate it: MeshWeaver.Plugins
`Hosting/MacStudioAttachRunbook.md` §8.

## `kubectl exec` does not work on a Mac's build pods

Every `kubectl exec` into the `build` container of a Mac build host fails with `unable to setup user: chown /dev/stdout:
invalid argument` (or `/dev/stdin` with `-i`). The pods run in their own user namespace (`hostUsers: false`), and the
container runtime in the Colima VM cannot set up an exec there. This is a known, accepted limitation (Deploy#674). It
does not mean the host is broken: readiness is the runner's HTTP `GET /ready`, and nothing in the chart uses an exec.

Diagnose without an exec:

- `kubectl --context colima-build -n build-mac logs <pod> -c build` for what the runner did;
- `kubectl --context colima-build -n build-mac describe pod <pod>` for its state and events;
- for a probe inside the VM, run a separate container:
  `colima ssh -p build -- sudo nerdctl -n k8s.io run …`.

Do not switch the pods to `hostUsers: true` to get exec back. That gives up the isolation of the builds.

## Fleet jobs run at the lowest priority on a leased Mac

The owner's own work, the local portal and Ollama always win when the machine is contended. The builds
still use every core that is idle. Both `memex-local buildhost apply` (so `fleet join` too) and
`first-attach.sh` load a launchd agent, `com.memex.local.buildhost-priority`, that switches the build VM's
process between two macOS task policies:

| Mode | Policy | When |
|---|---|---|
| **full** | the VM's default policy: its vCPUs take every idle core | nothing else wants the machine |
| **yield** | `PRIO_DARWIN_BG` (`taskpolicy -b -p <pid>`): CPU in the lowest band, disk IO throttled | everything except the build VM uses more than two cores (`MEMEX_BUILD_PRIO_YIELD_AT`, default 200 %), or Ollama is computing (≥ 10 %) |

The agent goes back to full after the rest has stayed under 150 % for 15 s. It samples every 2 s. It finds
the VM process as the one holding the build profile's boot disk open, never by name, because the portal's
VM runs the same executable. It follows the VM across restarts. When the agent stops, it gives the VM its
default policy back, so a removed governor never leaves the builds capped.

```
memex-local buildhost priority status    # the agent, mode, VM process, thread priorities (4 = yield, 31 = full)
memex-local buildhost priority install   # (re)load it; apply does this
memex-local buildhost priority off       # remove it; the VM runs at its default policy
```

State: `~/.memex-local/buildhost-priority.state`. Log, transitions only: `~/.memex-local/buildhost-priority.log`.
The install records its configuration (profile, `COLIMA_HOME`, any `MEMEX_BUILD_PRIO_*` override) in
`~/.memex-local/buildhost-priority.env`, kept apart from the state. Every start reloads it, and an override
set in a shell still wins at the next install. There is one governor per Mac: installing in one mode stops
the other mode's governor first.

**Headless Macs.** On a Mac without a GUI login session (the `.pkg`'s *Unattended host*, see
`deploy/macos/README.md`), no LaunchAgent can load. There the governor runs as a background process of the
service user, with its pid in `~/.memex-local/buildhost-priority.pid`. The unattended daemon
(`memex-daemon.sh`) starts it again after every boot once it has been installed. `MEMEX_HEADLESS=1` forces
this mode.

### Why a switch, and not nice or a fixed background policy

All of these were measured on an 18-core M5 Max running macOS 27.2 (2026-11-07):

| Option | Measured | Verdict |
|---|---|---|
| `nice` / `renice -n 20` | 18 busy loops at nice 20 got the same CPU as 18 at nice 0 (54.7 vs 55.2 core-seconds in 8 s). `taskpolicy -t`/`-l` (throughput and latency tiers) gave the same result | no effect: the macOS scheduler ranks by QoS, not by nice |
| QoS clamp `taskpolicy -c utility` | yields under contention (3.3 vs 117 core-seconds) and fills an idle host (16.6 of 18 cores) | the right policy, but it can only be set at spawn and only children inherit it. The VM is an XPC service that launchd starts for `limactl`, so a clamp on `colima start` reaches the hostagent (PRI 20) and not the VM (PRI 31). Nothing clamps a running process |
| `PRIO_DARWIN_BG` all the time | a 16-vCPU VM got 4.7 cores on an idle host (15.5 at its default) | yields fully, but it would cut idle build capacity by about 70 % |
| **the switch (this agent)** | 18 busy host loops vs a busy 16-vCPU VM: VM 0.22 cores and host 16.8 when yielding, against VM 7.7 and host 8.8 at the default policy. Idle: the VM keeps every core | the owner wins under contention, and the builds fill the machine otherwise |

Interactive applications already run above the VM's default band (user-interactive and user-initiated QoS
rank above PRI 31). What the VM used to compete with as an equal was other default-band work: terminal
builds, the portal's VM, and Ollama. A Homebrew `ollama serve` runs at PRI 20, *below* the VM, and
since Ollama 0.40 its inference runs in `…/lib/ollama/llama-server`. The agent counts every process
whose command line names Ollama.

Inside the build VM there is nothing more to lower. The host schedules the whole VM as one process, so
priorities inside the guest do not reach the host, and the VM runs only k3s, KEDA and the build runners.

## Fleet traffic yields to the owner's network

The lowest priority covers the network too (maintainer, 2026-11-08). A build uploads artefacts and module outputs
to control at whatever the line gives it, and a home router queues that upload in front of everyone else's
packets: the owner's TV stream or video call then waits behind it. `vm-netshape.sh` shapes each Colima VM's
traffic inside the VM with Linux `tc`, so nothing on the Mac or the router needs changing:

| What | How |
|---|---|
| Uplinks | EVERY device a default route leaves through, IPv4 and IPv6. A VM with the extra `col0` interface sends IPv6 there, and before #655 that traffic went uncapped and unmarked |
| Uploads | each uplink's egress is redirected into ONE `ifb` (`ifb-mw-up`), where an HTB token bucket with `fq_codel` under it caps internet-bound traffic. The cap is a total across uplinks, not one per device |
| Downloads | the same cap on a second `ifb` (`ifb-mw`) that every uplink's ingress is redirected to (image pulls, NuGet, git) |
| Marking | DSCP CS1 (lower effort) on every internet-bound packet, IPv4 (`iptables`) and IPv6 (`ip6tables`), for routers and Wi-Fi that honour it |
| Exempt | the uplinks' on-link subnets (the Mac itself: gateway, port forwards, kube API), plus IPv6 link-local and multicast |

`deploy/homebrew/test/netshape-netns-test.sh` runs the rendered in-VM script as root against real devices in
network namespaces, with an IPv4 uplink and a separate IPv6 uplink. The Linux job of `homebrew.yml` runs it.

The cap is `MEMEX_NET_SHARE_PCT` (default 25) percent of the link in each direction, never below
`MEMEX_NET_MIN_KBIT` (default 2000) when it is derived from a measurement. The link is measured ONCE per Mac
with macOS `networkQuality`, **per direction** (`-d` upload only, `-u` download only, up to 15 s each),
`MEMEX_NET_SAMPLES` (default 3) times, and the **median** of each direction is recorded in
`~/.memex-local/netshape-<profile>.env` together with the raw samples (a comment line, also printed); a
second profile reuses the first one's measurement. A record whose uplink is under 1/50 of its downlink is
no real line's shape (ADSL is ~1:16, DOCSIS ~1:20) and is re-measured instead of reused. Why: on the
second Mac Studio (2026-11-10) ONE combined sequential run (`networkQuality -s -M 25`) recorded
370 kbit/s up and 237972 kbit/s down on a fibre line, and the 256 kbit/s floor of the time capped the
build VM's uploads at 256 kbit/s. The cause of that one bad reading was not established (the same
command measured 306 Mbit/s up on another Mac's line); the median, the per-direction budget, the
plausibility check and the floor make the cap robust to it whatever it was. The owner declares
the caps instead with `MEMEX_NET_UP_KBIT` / `MEMEX_NET_DOWN_KBIT` (0 = no cap in that direction; the marking
stays). In the VM the shaper is `/usr/local/sbin/mw-netshape` under the systemd unit `mw-netshape.service`, so it
survives a VM restart.

`memex-local buildhost apply` and `first-attach.sh` shape the build VM; `memex-local up` shapes the portal's VM
(profile `default`). `MEMEX_NET_SHAPE=off` skips both.

```
memex-local net status  [--profile default|build]   # recorded rates, the unit, the capped classes' counters
memex-local net apply   [--profile …]               # (re)apply from the recorded rates
memex-local net measure [--profile …]               # measure the link again, then apply
memex-local net off     [--profile …]               # remove it; the VM's traffic is unshaped
memex-local buildhost net …                         # the same for the build profile
```

Measured on the first Mac (Wi-Fi, link 279 Mbit/s up, 2026-11-08), pinging 1.1.1.1 from another machine on
the same Wi-Fi while the build VM uploaded 400 MB:

| | upload | LAN ping p95 | p99 | max |
|---|---|---|---|---|
| idle | — | 6–8 ms | 7–9 ms | 8–14 ms |
| unshaped, two runs | 224–260 Mbit/s | 18–28 ms | 27–59 ms | 29–65 ms |
| capped at 70 Mbit/s | 67 Mbit/s | 8–11 ms | 10–17 ms | 11–18 ms |

HTB's default burst (one MTU) let a 70 Mbit/s cap pass only 9–43 Mbit/s in the VM. The capped class uses a
64 KiB burst, about 7 ms at that rate, and holds 67 Mbit/s.

