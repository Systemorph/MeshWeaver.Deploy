#!/usr/bin/env bash
# Tests for the hosting operator scripts.
#
# 🚨 WHAT CAN AND CANNOT BE TESTED HERE, stated plainly so nobody reads a green run as more than it
# is. These scripts drive az, kubectl, helm and psql against a live Azure estate; a test run has
# none of those, and mocking them would assert that the mocks agree with themselves. So this suite
# covers the layer that is genuinely testable AND is where the dangerous bugs live:
#
#   • argument handling — a flag silently dropped is a command run against the wrong target
#   • the REFUSALS — every guard that stands between a plan and a destructive act
#   • the ::hosting:: contract — the lines the mesh's OperatorOutput parser reads
#   • run.sh's sequencing — order, first-failure stop, and never treating an empty plan as a no-op
#
# What it does NOT cover: whether `az network dns record-set a add-record` does what we think. That
# is proven by the first real provision, and it is why the rollout is staged.

set -uo pipefail

# grep_in <text> <grep args…> — grep over a VALUE, with no pipe. NEVER `printf … | grep -q`: under
# pipefail a grep -q that matches exits while the writer may still be writing, the writer dies of
# SIGPIPE (141) and the pipeline reads FALSE — a FAIL for a line that is there, or a PASS for a
# negated check that should have failed. Intermittent on a loaded runner (MeshWeaver.Plugins
# hosting-operator lane, run 42454937015, where hosting::kv_exists did it in the script under test).
# The "no grep -q behind a pipe" guard at the end of this suite holds bin/, the stubs and this file to it.
grep_in() { local text="$1"; shift; grep "$@" <<< "$text"; }
# SHA-256 hex of stdin, wherever the suite runs (sha256sum in the image, shasum on a bare macOS).
hosting_sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -c1-64; else shasum -a 256 | cut -c1-64; fi; }
BIN="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../bin" && pwd)"
export PATH="$BIN:$PATH"

pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "${2:-}"; fail=$((fail+1)); }

# Assert a command exits non-zero AND its stderr mentions a phrase — a refusal must SAY why.
refuses() {
  local what="$1" phrase="$2"; shift 2
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then bad "$what" "exited 0 — it should have refused"; return; fi
  case "$out" in *"$phrase"*) ok "$what" ;; *) bad "$what" "refused, but never said '${phrase}'. Said: ${out}" ;; esac
}

# Assert a command REFUSED AND STOPPED — non-zero, saying why, having reported nothing.
#
# 🚨 Why the "reported nothing" half matters. `hosting::die` writes to stderr and exits; when the
# guard calling it was (as it once was) inside a command substitution, the MESSAGE still printed
# while the script carried on. A test that only looked for the message passed against a guard that
# did not guard. The absence of any ::hosting:: line is what proves the script stopped before it
# did anything the mesh would record.
refuses_hard() {
  local what="$1" phrase="$2"; shift 2
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then bad "$what" "exited 0 — it should have refused"; return; fi
  case "$out" in *"$phrase"*) ;; *) bad "$what" "refused, but never said '${phrase}'. Said: ${out}"; return ;; esac
  case "$out" in
    *"::hosting::"*) bad "$what" "refused but had already REPORTED something — it did not stop at the guard: ${out}" ;;
    *"+ az"*|*"+ kubectl"*|*"+ helm"*) bad "$what" "refused but had already run a command: ${out}" ;;
    *) ok "$what" ;;
  esac
}

# Assert a command succeeds and emits a given ::hosting:: line.
emits() {
  local what="$1" line="$2"; shift 2
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then bad "$what" "exited ${rc}: ${out}"; return; fi
  case "$out" in *"$line"*) ok "$what" ;; *) bad "$what" "no '${line}' in: ${out}" ;; esac
}

# ── hosting::do keeps the DATA channel clean ────────────────────────────────────────────────────
# A wrapped mutation can feed a pipe (hosting-deploy: `hosting::do kubectl create namespace …
# -o yaml | kubectl apply -f -`). Its narration must therefore never share stdout with the
# command's output. Measured 2026-09-08 on memex: the narration became line 1 of the manifest and
# kubectl refused it ("yaml: line 2: mapping values are not allowed in this context"), stopping the
# Reconcile at step 1/3 — and a Provision at the same line. Asserted BYTE-FOR-BYTE, not "contains":
# a leading narration line would still contain the manifest.
_manifest=$'apiVersion: v1\nkind: Namespace'
_piped="$(bash -c 'source "$1"; hosting::do printf "%s\n" "$2"' _ "$BIN/_common.sh" "$_manifest" 2>/dev/null)"
if [ "$_piped" = "$_manifest" ]; then ok "hosting::do narrates on stderr — a piped consumer gets only the command's stdout"
else bad "hosting::do narrates on stderr — a piped consumer gets only the command's stdout" "stdout carried: ${_piped}"; fi
_dry="$(HOSTING_DRY_RUN=true bash -c 'source "$1"; hosting::do printf "%s\n" "$2"' _ "$BIN/_common.sh" "$_manifest" 2>/dev/null)"
if [ -z "$_dry" ]; then ok "hosting::do under DRY-RUN writes nothing to stdout either"
else bad "hosting::do under DRY-RUN writes nothing to stdout either" "stdout carried: ${_dry}"; fi
_narrated="$(bash -c 'source "$1"; hosting::do true' _ "$BIN/_common.sh" 2>&1 >/dev/null)"
case "$_narrated" in *"+ true"*) ok "hosting::do still narrates the command (on stderr)" ;;
  *) bad "hosting::do still narrates the command (on stderr)" "stderr was: ${_narrated}" ;; esac

# Assert a command did NOT stop at a specific guard. It may still fail for want of az/kubectl —
# what matters is that the named refusal is not the reason, i.e. execution got past that guard.
not_refused_by_guard() {
  local what="$1" phrase="$2"; shift 2
  local out
  out="$("$@" 2>&1)"
  case "$out" in
    *"$phrase"*) bad "$what" "stopped at the guard it should have passed: ${out}" ;;
    *) ok "$what" ;;
  esac
}

echo "── argument handling ─────────────────────────────────────────────"
refuses "kv-ensure needs --vault"          "missing required flag --vault"      hosting-kv-ensure --namespace n
refuses "kv-purge needs --vault"           "missing required flag --vault"      hosting-kv-purge --namespace n
refuses "kv-rotate needs --vault"          "missing required flag --vault"      hosting-kv-rotate --namespace n
refuses "kv-rotate needs --namespace"      "missing required flag --namespace"  hosting-kv-rotate --vault V
# MeshWeaver#2802 — a rotation that does not know WHICH registry holds the instance is the defect;
# an older plan that does not pass it stops here, before anything is read, minted or stored.
refuses_hard "kv-rotate needs --registry-url" "missing required flag --registry-url" \
  hosting-kv-rotate --vault V --namespace n --synced-secret s
refuses_hard "kv-rotate needs --instance-id"  "missing required flag --instance-id" \
  hosting-kv-rotate --vault V --namespace n --synced-secret s --registry-url https://registry.test
refuses_hard "kv-rotate refuses a registry URL that is not https" "is not an https base URL" \
  hosting-kv-rotate --vault V --namespace n --synced-secret s --registry-url http://registry.test --instance-id memex
refuses_hard "kv-rotate refuses a registry URL carrying a path"   "is not an https base URL" \
  hosting-kv-rotate --vault V --namespace n --synced-secret s --registry-url 'https://registry.test/$(id)' --instance-id memex
refuses_hard "kv-rotate object with a metacharacter"               "is not a plain name" \
  hosting-kv-rotate --vault V --namespace n --synced-secret s --object 'o;id' --registry-url https://registry.test --instance-id memex
refuses "registry-key needs a verb"               "first argument must be 'commit' or 'revoke'" hosting-registry-key
refuses "registry-key commit needs --instance-id" "missing required flag --instance-id" \
  hosting-registry-key commit --registry-url https://registry.test --namespace n --synced-secret s
refuses "registry-key revoke needs --live-secret" "missing required flag --live-secret" \
  hosting-registry-key revoke --registry-url https://registry.test --namespace n --secret s --key k
refuses_hard "registry-key refuses a registry URL that is not https" "is not an https base URL" \
  hosting-registry-key commit --registry-url http://registry.test --namespace n --synced-secret s --instance-id memex
refuses "pv-purge needs --namespace"       "missing required flag --namespace"  hosting-pv-purge
refuses "pv-purge rejects unknown flags"   "unknown argument"                   hosting-pv-purge --namespace n --nope 1
refuses "pv-resize needs --namespace"      "missing required flag --namespace"  hosting-pv-resize --claim c --size 1Gi
refuses "pv-resize needs --claim"          "missing required flag --claim"      hosting-pv-resize --namespace n --size 1Gi
refuses "pv-resize needs --size"           "missing required flag --size"       hosting-pv-resize --namespace n --claim c
refuses "pv-resize rejects unknown flags"  "unknown argument"                   hosting-pv-resize --namespace n --claim c --size 1Gi --nope 1
refuses "pv-resize rejects a non-quantity" "is not a whole binary quantity"     hosting-pv-resize --namespace n --claim c --size 128
refuses "pv-resize rejects a decimal unit" "is not a whole binary quantity"     hosting-pv-resize --namespace n --claim c --size 128G
refuses "dns needs a mode"                 "must be 'upsert' or 'delete'"       hosting-dns --zone z --host h
refuses "redirect needs a mode"            "must be 'suspend' or 'restore'"     hosting-redirect --namespace n
refuses "deploy needs --release"           "missing required flag --release"    hosting-deploy --namespace n --database d
refuses "verify needs --host"              "missing required flag --host"       hosting-verify
refuses "unknown flags are not ignored"    "unknown argument"                   hosting-verify --host h --nope 1
# ---------------------------------------------------------------------------
# THE CERTIFICATE, end to end. A new instance is not provisioned until its own host answers over
# its OWN certificate: an ingress without one is served the controller's fallback — another
# instance's certificate — and fabrikam.example.com spent nine hours in exactly that state on
# 2026-09-15 while its portal was healthy. These assert the two halves that were missing: the TLS
# step refuses a record that asks cert-manager for nothing, and the verify step tells a wrong
# certificate apart from a dead application instead of blaming the pods for both.
# ---------------------------------------------------------------------------
refuses "tls refuses an issuer of 'none'" "asks cert-manager for nothing" \
  hosting-tls --namespace n --host h.example.com --issuer none
refuses "tls needs --namespace"            "missing required flag --namespace" hosting-tls --host h.example.com
refuses "tls rejects unknown flags"        "unknown argument"                  hosting-tls --namespace n --host h.example.com --nope 1

VERIFY_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/verify" && pwd)"
_verify() { env PATH="$VERIFY_STUBS:$PATH" HOSTING_VERIFY_ATTEMPTS=1 "$@" hosting-verify --host instance.example.com; }

# The fallback-certificate shape: the host answers nothing over TLS and serves a certificate for
# ANOTHER host. The refusal must name the certificate and send the reader to the certificate.
refuses "verify names a WRONG certificate rather than blaming the pods" "served the WRONG certificate" \
  _verify HOSTING_VERIFY_STUB_CN=memex.meshweaver.cloud HOSTING_VERIFY_STUB_SANS=memex.meshweaver.cloud
# No certificate at all — DNS or the TLS step, not the application.
refuses "verify says when NO certificate is served" "served NO certificate at all" \
  _verify HOSTING_VERIFY_STUB_NOCERT=1
# TLS is correct and the app is not: the one case where the pods ARE the answer.
refuses "verify blames the application only when TLS is correct" "the APPLICATION did not answer" \
  _verify HOSTING_VERIFY_STUB_CN=instance.example.com HOSTING_VERIFY_STUB_SANS=instance.example.com
# A wildcard covers one label: *.example.com is this host's certificate, not a wrong one.
refuses "verify accepts a wildcard certificate as this host's" "the APPLICATION did not answer" \
  _verify HOSTING_VERIFY_STUB_CN='*.example.com' HOSTING_VERIFY_STUB_SANS='*.example.com'

refuses "pull-secret needs --namespace"    "missing required flag --namespace"  hosting-pull-secret --registry r.example.test --vault V --secret S
refuses "pull-secret needs --registry"     "missing required flag --registry"   hosting-pull-secret --namespace n --vault V --secret S
refuses "pull-secret needs --vault"        "missing required flag --vault"      hosting-pull-secret --namespace n --registry r.example.test --secret S
refuses "pull-secret needs --secret"       "missing required flag --secret"     hosting-pull-secret --namespace n --registry r.example.test --vault V
refuses "pull-secret rejects unknown flags" "unknown argument"                  hosting-pull-secret --namespace n --registry r.example.test --vault V --secret S --nope 1

echo
echo "── the refusals that stand in front of something destructive ─────"
refuses "kv-purge refuses an EMPTY prefix" "refusing to purge with an EMPTY --prefix" \
  hosting-kv-purge --vault V --prefix "" --namespace n
# The ambiguity guard: one instance's prefix living UNDER another's means a teardown of the outer
# one enumerates and deletes the inner one's secrets. Runs before any az call, so it is testable here.
refuses "kv-purge refuses a sibling prefix under its own" "is a prefix of sibling instance prefix" \
  hosting-kv-purge --vault V --prefix memex- --namespace n --sibling-prefix memex-dev-
# A sibling that merely SHARES leading characters is not ambiguous and must NOT refuse — this is
# today's real fleet (memex- vs memexcloud-), and a guard that refused it would block every
# memex teardown. Reaches az, which is absent here, so assert only that it got PAST the guard.
not_refused_by_guard "kv-purge allows memex- beside memexcloud-" "is a prefix of sibling" \
  hosting-kv-purge --vault V --prefix memex- --namespace n --sibling-prefix memexcloud-
refuses "dns refuses a host outside its zone" "is not inside zone" \
  env AZ_DNS_RESOURCE_GROUP=rg hosting-dns upsert --zone example.com --host evil.other.com --target 1.2.3.4
refuses "dns refuses a non-IPv4 target"    "is not an IPv4 address" \
  env AZ_DNS_RESOURCE_GROUP=rg hosting-dns upsert --zone example.com --host a.example.com --target not-an-ip
# A repoint adds the new address BEFORE it removes the old one, so the name never has none; a re-run finishes a half-done one.
_dns=$(mktemp -d); cat > "$_dns/az" <<'AZ'
#!/usr/bin/env bash
case "$*" in
  *"${FAKE_FAILS:-never}"*) exit 1 ;;
  *" delete "*) echo delete >> "$FAKE_LOG.ops" ;;
  *" list "*)  # as az prints it: every record set of the zone, the field spelled as the CLI's version does
    jq -n --arg key "${FAKE_KEY:-ARecords}" --arg a "$FAKE_A" '
      def set($n; $v): {name: $n, ($key): [$v[] | {ipv4Address: .}]};
      [set("other"; ["198.51.100.9"])] + (if $a == "" then [] elif $a == "empty" then [set("a"; [])] else [set("a"; $a / " ")] end)' ;;
  *) printf '%s ' "$@" | grep -oE '(add|remove)-record|--ipv4-address [0-9.]+' | paste -sd' ' - >> "$FAKE_LOG.ops" ;;
esac
AZ
chmod +x "$_dns/az"
DNS_UPSERT="upsert --target 203.0.113.2"
dns_ops() { : > "$_dns/log.ops"; FAKE_A="$1" FAKE_LOG="$_dns/log" PATH="$_dns:$PATH" AZ_DNS_RESOURCE_GROUP=rg \
  hosting-dns ${DNS_MODE:-$DNS_UPSERT} --zone example.com --host a.example.com >/dev/null 2>&1; local rc=$?
  { sed 's/--ipv4-address //g' "$_dns/log.ops"; echo "exit $rc"; } | paste -sd'|' -; }
dns_case() { local got; got=$(dns_ops "$2"); if [ "$got" = "$3" ]; then ok "$1"; else bad "$1" "got '$got', expected '$3'"; fi; }
dns_case "dns creates a missing record"            ""                        "add-record 203.0.113.2|exit 0"
dns_case "dns adds the new address first"          "203.0.113.1"             "add-record 203.0.113.2|remove-record 203.0.113.1|exit 0"
dns_case "dns finishes a half-done repoint"        "203.0.113.1 203.0.113.2" "remove-record 203.0.113.1|exit 0"
dns_case "dns keeps a record that is right"        "203.0.113.2"             "exit 0"
FAKE_KEY=aRecords dns_case "dns reads the older CLI's spelling too" "203.0.113.1" "add-record 203.0.113.2|remove-record 203.0.113.1|exit 0"
FAKE_KEY=renamed dns_case "dns changes nothing when it cannot find the addresses" "203.0.113.1" "exit 1"
FAKE_FAILS=" list " dns_case "dns changes nothing when the zone cannot be read" "203.0.113.1" "exit 1"
DNS_MODE=delete dns_case "dns deletes an existing record"           "203.0.113.1" "delete|exit 0"
DNS_MODE=delete dns_case "dns deletes a record without an address"  "empty"       "delete|exit 0"
DNS_MODE=delete dns_case "dns has nothing to delete"                ""            "exit 0"
dns_case "dns fills a record without an address"   "empty"                   "add-record 203.0.113.2|exit 0"
FAKE_FAILS=remove-record dns_case "dns fails when the old address stays" "203.0.113.1" "add-record 203.0.113.2|exit 1"
FAKE_FAILS=add-record dns_case "dns removes nothing when the new one is refused" "203.0.113.1" "exit 1"
# A rehearsal changes nothing, and where it could not read the zone it says what its plan therefore leaves out.
dns_dry() { # dns_dry <what> <current> <phrase the output must carry> [phrase it must not carry]
  local out ops; : > "$_dns/log.ops"
  out=$(HOSTING_DRY_RUN=true FAKE_A="$2" FAKE_LOG="$_dns/log" PATH="$_dns:$PATH" AZ_DNS_RESOURCE_GROUP=rg \
    hosting-dns ${DNS_MODE:-$DNS_UPSERT} --zone example.com --host a.example.com 2>&1) || out="exit $? $out"
  ops=$(cat "$_dns/log.ops")
  if [ -n "$ops" ] || [[ "$out" == "exit "* ]] || ! grep_in "$out" -qF -- "$3" || { [ -n "${4:-}" ] && grep_in "$out" -qF -- "$4"; }; then
    bad "$1" "ran '$ops', printed: $out"; else ok "$1"; fi; }
_unread="a real run removes every other address the name has"
FAKE_FAILS=" list " dns_dry "dns dry run says an unread zone may mean a removal" "203.0.113.1" "$_unread" "create A record"
FAKE_FAILS=" list " dns_dry "dns dry run still shows the add when the zone is unread" "203.0.113.1" "DRY-RUN would run: az network dns record-set a add-record"
dns_dry "dns dry run shows the removal when the zone is read" "203.0.113.1" "remove-record -g rg -z example.com -n a --ipv4-address 203.0.113.1" "$_unread"
dns_dry "dns dry run plans a create for a missing record" "" "create A record a.example.com" "$_unread"
FAKE_FAILS=" list " DNS_MODE=delete dns_dry "dns dry run of a delete says the address is unknown" "203.0.113.1" "(currently unknown)" "$_unread"
refuses "redirect refuses a relative target" "is not an absolute URL" \
  env HOSTING_DRY_RUN=true hosting-redirect suspend --namespace n --host h.example.com --target /paywall
refuses "deploy refuses a missing values file" "does not exist" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace n --release r --database d --values /nope/values.yaml
# The values file must be the RECORD-rendered one: an empty file and a hand-written file are both
# refused, because either would fall through to chart defaults (ghcr :latest) and report success.
_empty=$(mktemp); : > "$_empty"
refuses "deploy refuses an EMPTY values file" "is EMPTY" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace n --release r --database d --values "$_empty"
_hand=$(mktemp); printf 'replicas:\n  portal: 1\n' > "$_hand"
refuses "deploy refuses a hand-written values file" "does not carry the HelmValues header" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace n --release r --database d --values "$_hand"
_gen=$(mktemp); printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_gen"
refuses "deploy refuses an unsafe --image" "is not a plain image reference" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace n --release r --database d --values "$_gen" --image 'x;rm -rf /'
refuses "deploy no longer takes --config-file (the catalog rides in the values)" "unknown argument" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace n --release r --database d --values "$_gen" --config-file /tmp/x
rm -f "$_empty" "$_hand" "$_gen"
refuses "federate refuses without a resource group" "AZ_RESOURCE_GROUP" \
  env -u AZ_RESOURCE_GROUP hosting-federate --identity i --namespace n

echo
echo "── the rotated key never leaves the process ──────────────────────"
# 🚨 THE property of hosting-kv-rotate, and the only one whose failure is unrecoverable: a key that
# reaches a job log has been disclosed to everyone who can read Actions, and rotating again does not
# un-disclose it. The script's banner promises it "NEVER PRINTS THE KEY. Not on success, not on
# failure." Promises in comments are what this repo keeps discovering were never true, so assert it.
#
# A dry run reaches the point where a real run would hold the minted key and reports what it WOULD
# do — exactly the window in which a careless `echo` or a `set -x` would leak it. `mwi_` is the
# scheme prefix (InstanceKeys.Generate), so its presence anywhere in the output is the leak.
_rot_out="$(env HOSTING_DRY_RUN=true hosting-kv-rotate --vault V --namespace n --prefix memex- --synced-secret s \
  --registry-url https://registry.test --instance-id memex 2>&1 || true)"
case "$_rot_out" in
  *mwi_*) bad "kv-rotate never prints the minted key" "a 'mwi_' token appeared in its output: ${_rot_out}" ;;
  *)      ok  "kv-rotate never prints the minted key" ;;
esac
# And it must still report the HASH — the one thing that legitimately crosses back to the mesh. A
# script that leaked nothing BECAUSE IT DID NOTHING would sail through the check above, so this arm
# is what makes that one mean something.
#
# 🚨 Deliberately ONLY `::hosting:: key_hash=`. An earlier version also accepted the word "would",
# which a dry run prints unconditionally from its very first step — so that arm could never fail,
# and a regression that stopped emitting the hash entirely (the control plane then never adopts it,
# and the pods restart onto a key the registry does not expect) would have passed. `hosting::say
# key_hash` is outside the `hosting::dry` branch precisely so a rehearsal still reports it; assert
# exactly that.
case "$_rot_out" in
  *"::hosting:: key_hash="*) ok "kv-rotate reports the key hash, even in a dry run" ;;
  *) bad "kv-rotate reports the key hash, even in a dry run" "no '::hosting:: key_hash=' in: ${_rot_out}" ;;
esac
unset _rot_out

echo
echo "── command injection cannot ride in on a name ────────────────────"
refuses_hard "namespace with a shell metacharacter" "is not a plain name" \
  hosting-kv-ensure --vault V --namespace 'n; rm -rf /'
refuses_hard "pv-purge namespace with a metacharacter" "is not a plain name" \
  hosting-pv-purge --namespace 'n; kubectl delete pv --all'
refuses_hard "pv-resize claim with a metacharacter"    "is not a plain name" \
  hosting-pv-resize --namespace n --claim 'c; kubectl delete pvc --all' --size 1Gi
refuses_hard "pv-resize size with a metacharacter"     "is not a whole binary quantity" \
  hosting-pv-resize --namespace n --claim c --size '1Gi"}}}; rm -rf /'
refuses_hard "kv-rotate namespace with a metacharacter" "is not a plain name" \
  hosting-kv-rotate --vault V --namespace 'n; rm -rf /' --synced-secret s
refuses_hard "kv-rotate prefix with a metacharacter"    "is not a plain name" \
  hosting-kv-rotate --vault V --namespace n --prefix 'p`whoami`' --synced-secret s
refuses_hard "database with a backtick"             "is not a plain name" \
  env HOSTING_DRY_RUN=true hosting-verify-restore --database 'd`whoami`' --server s
refuses_hard "host with a space"                    "is not a hostname" \
  hosting-verify --host 'a.example.com b'
refuses_hard "store-uri host with a semicolon"      "is not a plain name" \
  env HOSTING_DRY_RUN=true hosting-backup --database 'd;id' --server s --store-uri https://x/y/z --object o
refuses_hard "pull-secret namespace with a metacharacter" "is not a plain name" \
  hosting-pull-secret --namespace 'n; rm -rf /' --registry cr.meshweaver.cloud --vault V --secret S
refuses_hard "pull-secret registry with a space"     "is not a hostname" \
  hosting-pull-secret --namespace n --registry 'cr.meshweaver.cloud x' --vault V --secret S
refuses_hard "pull-secret name with a backtick"      "is not a plain name" \
  hosting-pull-secret --namespace n --registry cr.meshweaver.cloud --vault V --secret S --name 'p`whoami`'

echo
echo "── hosting-pull-secret: the namespace first, the key never ──────"
# The plan runs this BEFORE hosting-deploy (Provision) and as the FIRST step of Roll / Reconcile
# (MeshWeaver.Plugins#1514), so the namespace may not exist yet and the command must ensure it —
# idempotently — before it applies anything into it. The stubs record every invocation in order
# and keep the applied manifest, so the read-backs the script verifies with come from what it
# actually applied: a script that applied nothing cannot pass its own verification.
PS_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/pull-secret" && pwd)"
_ps_dir="$(mktemp -d)"; _ps_log="$_ps_dir/calls.log"; : > "$_ps_log"
_ps_out="$(env PATH="$PS_STUBS:$PATH" HOSTING_PULL_SECRET_STUB_LOG="$_ps_log" HOSTING_PULL_SECRET_STUB_DIR="$_ps_dir" \
  hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret acme-PluginCatalog-RegistryToken --name registry-pull 2>&1)"; _ps_rc=$?
[ "$_ps_rc" -eq 0 ] && ok "pull-secret succeeds against the stubbed estate" || bad "pull-secret succeeds against the stubbed estate" "exited ${_ps_rc}: ${_ps_out}"
# 🚨 THE property: the key never leaves the process. The stub answers a sentinel `mwi_` key; its
# presence anywhere in the output — a `+ command` echo, a fact, an error — is the leak.
case "$_ps_out" in
  *mwi_*) bad "pull-secret never prints the key" "a 'mwi_' token appeared in its output: ${_ps_out}" ;;
  *)      ok  "pull-secret never prints the key" ;;
esac
# …and the key never travels on a kubectl COMMAND LINE either (argv is readable by every process
# in the pod). The stub logs every invocation verbatim; only an apply's STDIN may carry it.
if grep_in "$(grep -v '^  <stdin>' "$_ps_log")" -q 'mwi_'; then
  bad "pull-secret never puts the key on a command line" "$(grep -v '^  <stdin>' "$_ps_log" | grep mwi_)"
else
  ok "pull-secret never puts the key on a command line"
fi
# Ordering: the namespace is ensured (read, then created — the stub answers NotFound) BEFORE the
# Secret is applied.
_ns_line="$(grep -n '^kubectl create namespace acme$' "$_ps_log" | head -1 | cut -d: -f1)"
_sec_line="$(grep -n 'kubectl -n acme create secret generic registry-pull' "$_ps_log" | head -1 | cut -d: -f1)"
if [ -n "$_ns_line" ] && [ -n "$_sec_line" ] && [ "$_ns_line" -lt "$_sec_line" ]; then
  ok "pull-secret creates an absent namespace before it applies the Secret"
else
  bad "pull-secret creates an absent namespace before it applies the Secret" "create at line '${_ns_line}', secret at '${_sec_line}' in: $(cat "$_ps_log")"
fi
# 🚨 ENSURE IS NEVER `create --dry-run=client -o yaml | kubectl apply -f -`. apply PATCHES an
# existing namespace and the ClusterRole grants namespaces no patch — measured 2026-09-09 on memex,
# Deployments/memex-reconcile-20260909-pv-capacity, the first run to reach the line after #3757:
# `namespaces "memex" is forbidden: … cannot patch resource "namespaces"`. The only apply in the
# log is the Secret's.
if grep_in "$(grep '^  <stdin>' "$_ps_log")" -q 'kind: Namespace'; then
  bad "pull-secret never APPLIES a namespace manifest" "$(grep '^  <stdin>' "$_ps_log" | grep 'kind: Namespace')"
else
  ok "pull-secret never APPLIES a namespace manifest (apply = patch, which the role does not grant)"
fi
# Content: the applied Secret is a dockerconfigjson for the registry, with the default username.
if [ -f "$_ps_dir/applied-secret.yaml" ] \
   && grep -q '^type: kubernetes.io/dockerconfigjson' "$_ps_dir/applied-secret.yaml" \
   && grep_in "$(sed -n 's/^  .dockerconfigjson: //p' "$_ps_dir/applied-secret.yaml" | base64 -d)" -q '"cr.meshweaver.cloud":{"username":"instance"'; then
  ok "the applied Secret is a dockerconfigjson for the registry, user 'instance'"
else
  bad "the applied Secret is a dockerconfigjson for the registry" "applied: $(cat "$_ps_dir/applied-secret.yaml" 2>/dev/null)"
fi
case "$_ps_out" in *"::hosting:: pull_secret=registry-pull"*) ok "pull-secret reports the Secret NAME the record must carry" ;;
  *) bad "pull-secret reports the Secret name" "said: ${_ps_out}" ;; esac
case "$_ps_out" in *"::hosting:: pull_secret_verify=true"*) ok "pull-secret reports verified=true only after reading the Secret back" ;;
  *) bad "pull-secret reports verified=true" "said: ${_ps_out}" ;; esac
rm -rf "$_ps_dir"

# An EXISTING namespace (the Reconcile / Roll case — every instance after its first Provision):
# read, left alone, and the Secret still applied into it.
_ps_dir="$(mktemp -d)"; _ps_log="$_ps_dir/calls.log"; : > "$_ps_log"
_ps_out="$(env PATH="$PS_STUBS:$PATH" HOSTING_PULL_SECRET_STUB_LOG="$_ps_log" HOSTING_PULL_SECRET_STUB_DIR="$_ps_dir" HOSTING_PULL_SECRET_STUB_NS_EXISTS=1 \
  hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret acme-PluginCatalog-RegistryToken --name registry-pull 2>&1)"; _ps_rc=$?
[ "$_ps_rc" -eq 0 ] && ok "pull-secret succeeds when the namespace already exists" || bad "pull-secret succeeds when the namespace already exists" "exited ${_ps_rc}: ${_ps_out}"
if grep -q '^kubectl get namespace acme' "$_ps_log" && ! grep -q '^kubectl create namespace' "$_ps_log" && ! { grep_in "$(grep '^  <stdin>' "$_ps_log")" -q 'kind: Namespace'; }; then
  ok "an existing namespace is read and left alone — no create, no apply"
else
  bad "an existing namespace is read and left alone" "$(cat "$_ps_log")"
fi
grep -q 'kubectl -n acme create secret generic registry-pull' "$_ps_log" && ok "…and the Secret is still applied into it" \
  || bad "the Secret is still applied into an existing namespace" "$(cat "$_ps_log")"
rm -rf "$_ps_dir"

# The refusals a stubbed estate can reach: an absent vault object, and a pre-existing Secret of
# another type (which the kubelet would silently not use).
_ps_dir="$(mktemp -d)"; _ps_log="$_ps_dir/calls.log"; : > "$_ps_log"
refuses "pull-secret refuses when the vault object is absent" "could not read" \
  env PATH="$PS_STUBS:$PATH" HOSTING_PULL_SECRET_STUB_LOG="$_ps_log" HOSTING_PULL_SECRET_STUB_DIR="$_ps_dir" HOSTING_PULL_SECRET_STUB_AZ_FAIL=1 \
  hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret acme-PluginCatalog-RegistryToken
refuses "pull-secret refuses a Secret of another type" "not kubernetes.io/dockerconfigjson" \
  env PATH="$PS_STUBS:$PATH" HOSTING_PULL_SECRET_STUB_LOG="$_ps_log" HOSTING_PULL_SECRET_STUB_DIR="$_ps_dir" HOSTING_PULL_SECRET_STUB_WRONG_TYPE=1 \
  hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret acme-PluginCatalog-RegistryToken
refuses "pull-secret refuses a key that is not a plain token" "is not a plain token" \
  env PATH="$PS_STUBS:$PATH" HOSTING_PULL_SECRET_STUB_LOG="$_ps_log" HOSTING_PULL_SECRET_STUB_DIR="$_ps_dir" HOSTING_PULL_SECRET_STUB_KEY='mwi_has a space' \
  hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret acme-PluginCatalog-RegistryToken
rm -rf "$_ps_dir"
# A dry run reads nothing, applies nothing, and still reports the name — never verified=true.
_ps_out="$(env HOSTING_DRY_RUN=true hosting-pull-secret --namespace acme --registry cr.meshweaver.cloud --vault kv-example --secret S 2>&1)"; _ps_rc=$?
[ "$_ps_rc" -eq 0 ] && ok "a dry-run pull-secret needs no az and no cluster" || bad "a dry-run pull-secret needs no az and no cluster" "exited ${_ps_rc}: ${_ps_out}"
case "$_ps_out" in *"pull_secret_verify=true"*) bad "a dry-run pull-secret never claims verified" "it did: ${_ps_out}" ;;
  *"::hosting:: pull_secret_verify=dry-run"*) ok "a dry-run pull-secret never claims verified" ;;
  *) bad "a dry-run pull-secret reports its verify state" "said: ${_ps_out}" ;; esac
unset _ps_out _ps_rc _ps_dir _ps_log _ns_line _sec_line

echo
echo "── hosting-kv-ensure: the connection string is composed, kept, never shown ──"
# MeshWeaver.Plugins#1721 — the Provision creates the database but the string the portal reads
# (<prefix>db-connection, mapped as ConnectionStrings__memex) was written by hand, and a declared
# vault object the vault does not hold fails the whole CSI mount (Memex#202). The stub answers the
# vault from a state directory and records every argv, so the decisions — compose only when
# ABSENT, keep when present, read the password by name and never print it — are asserted here.
KVE_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-ensure" && pwd)"
kve() {  # kve [env…] -- <args…> — runs against a fresh state dir; sets $_kve_out $_kve_rc $_kve_log $_kve_state
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _kve_state="$(mktemp -d)"
  _kve_out="$(env "${envs[@]}" PATH="$KVE_STUBS:$PATH" HOSTING_KVE_STATE="$_kve_state" hosting-kv-ensure "$@" 2>&1)"; _kve_rc=$?
  _kve_log="$(cat "$_kve_state/az.log" 2>/dev/null || true)"
}
KVE_DB=(--db-connection acme-db-connection --db-host pg.postgres.database.azure.com --db-port 5432 --db-user memexadmin --db-name acmedb --db-password-secret memex-postgres-password)

# The caller's plan decides whether this instance actually consumes the issued registry key. The
# legacy direct invocation remains strict; a plan can skip the key only for a record that neither
# maps the token, registers at a consumer registry, nor creates a pull Secret from it.
kve HOSTING_DRY_RUN=true HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey" \
  -- --vault kv-example --prefix acme- --namespace acme --skip-registry-key
[ "$_kve_rc" -eq 0 ] && ok "kv-ensure skips the unused registry key when the plan explicitly says so" || bad "unused registry key is skippable" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_out" in *"PluginCatalog-RegistryToken"*) bad "skip does not inspect or report the unused registry key" "said: ${_kve_out}" ;; *) ok "skip does not inspect or report the unused registry key" ;; esac
rm -rf "$_kve_state"

kve HOSTING_DRY_RUN=true HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey" \
  -- --vault kv-example --prefix acme- --namespace acme
[ "$_kve_rc" -ne 0 ] && ok "kv-ensure remains strict unless the plan explicitly skips the registry key" || bad "legacy invocation still requires registry key" "exited 0: ${_kve_out}"
case "$_kve_out" in *"missing: acme-PluginCatalog-RegistryToken"*) ok "the refusal names the missing registry object" ;; *) bad "missing registry object is named" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

kve HOSTING_DRY_RUN=true HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey custom-registry-token" \
  -- --vault kv-example --prefix acme- --namespace acme --registry-key-vault RegistryVault --registry-key-object custom-registry-token
[ "$_kve_rc" -eq 0 ] && ok "kv-ensure checks the registry object's declared vault and name" || bad "declared registry object is accepted" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"secret list --vault-name RegistryVault"*|*"secret show --vault-name RegistryVault --name custom-registry-token"*) ok "the declared registry vault and object reach the existence check" ;; *) bad "declared registry target is used" "az saw: ${_kve_log}" ;; esac
rm -rf "$_kve_state"
refuses_hard "kv-ensure requires both registry target fields" "must be supplied together" \
  hosting-kv-ensure --vault V --namespace n --registry-key-object custom
refuses_hard "kv-ensure refuses contradictory registry requirements" "cannot be combined" \
  hosting-kv-ensure --vault V --namespace n --skip-registry-key --registry-key-vault V --registry-key-object custom
unset _kve_out _kve_rc _kve_log _kve_state

# Absent: composed from the flags and the password read from the vault, written through --file.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -eq 0 ] && ok "kv-ensure composes an ABSENT db-connection object" || bad "kv-ensure composes an absent db-connection" "exited ${_kve_rc}: ${_kve_out}"
_kve_written="$(cat "$_kve_state/set.acme-db-connection" 2>/dev/null || true)"
if [ "$_kve_written" = "Host=pg.postgres.database.azure.com;Port=5432;Username=memexadmin;Password=fake-server-password-NEVER-PRINTED;Database=acmedb;SslMode=Require;Trust Server Certificate=true" ]; then
  ok "…in exactly the shape the portal parses (Host;Port;Username;Password;Database;SslMode;Trust Server Certificate)"
else
  bad "the composed string has the portal's shape" "wrote: ${_kve_written}"
fi
case "$_kve_out" in *NEVER-PRINTED*) bad "kv-ensure never prints the server password" "it did: ${_kve_out}" ;; *) ok "kv-ensure never prints the server password" ;; esac
case "$_kve_log" in *NEVER-PRINTED*) bad "…and never puts it on an az command line (argv)" "az saw: ${_kve_log}" ;; *) ok "…and never puts it on an az command line (argv)" ;; esac
case "$_kve_log" in *"secret set --vault-name kv-example --name acme-db-connection --file "*) ok "the string reaches az through --file" ;; *) bad "the string reaches az through --file" "az saw: ${_kve_log}" ;; esac
case "$_kve_out" in *"::hosting:: kv_db_connection=created"*) ok "the run reports kv_db_connection=created" ;; *) bad "the run reports created" "said: ${_kve_out}" ;; esac
case "$_kve_out" in *"::hosting:: kv_created=1"*) ok "…and counts it among the created objects" ;; *) bad "created count" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

# Existence is decided from `secret list` (metadata), never `secret show` (a value read the writer
# identity cannot make), and a REFUSED listing is a refusal, never "absent" (policy
# secrets-write-only-entry).
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection" -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
case "$_kve_log" in *"secret show"*"--query id"*) bad "existence is never checked with a value read" "az saw: ${_kve_log}" ;; *"secret list"*) ok "existence is checked with \`secret list\`, never \`secret show\`" ;; *) bad "existence check" "az saw: ${_kve_log}" ;; esac
rm -rf "$_kve_state"
kve HOSTING_KVE_LIST_FAIL=1 HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection" -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -ne 0 ] && ok "a vault that refuses the LISTING is a refusal, never 'absent'" || bad "list refused" "exited 0: ${_kve_out}"
case "$_kve_log" in *"secret set"*) bad "…and nothing is (over)written" "az saw: ${_kve_log}" ;; *) ok "…and nothing is (over)written" ;; esac
rm -rf "$_kve_state"

# Present: KEPT — no read of the password, no write — the master-key rule, one object over.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -eq 0 ] && ok "an EXISTING db-connection object is kept (a re-provision is idempotent)" || bad "existing db-connection is kept" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"secret set"*"acme-db-connection"*) bad "a kept object is never rewritten" "az saw: ${_kve_log}" ;; *) ok "a kept object is never rewritten" ;; esac
case "$_kve_log" in *"memex-postgres-password"*) bad "…and the password is not even read" "az saw: ${_kve_log}" ;; *) ok "…and the password is not even read" ;; esac
case "$_kve_out" in *"::hosting:: kv_db_connection=kept"*) ok "the run reports kv_db_connection=kept" ;; *) bad "reports kept" "said: ${_kve_out}" ;; esac
case "$_kve_out" in *"::hosting:: kv_kept=3"*) ok "…and the three present objects are counted" ;; *) bad "kept count" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

# A record that names no db-connection plans none: today's command line, unchanged.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" -- --vault kv-example --prefix acme- --namespace acme
[ "$_kve_rc" -eq 0 ] && ok "without --db-connection nothing about the database is touched" || bad "without --db-connection" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_out" in *kv_db_connection*) bad "…and no kv_db_connection fact is reported" "said: ${_kve_out}" ;; *) ok "…and no kv_db_connection fact is reported" ;; esac
rm -rf "$_kve_state"

# 🚨 An object the vault LISTS is present — however long the listing. hosting::kv_exists used to
# answer with `printf "$names" | grep -qx NAME` under pipefail: grep exits on its match, the writer
# dies of SIGPIPE, and the pipeline reads "absent" (MeshWeaver.Plugins hosting-operator lane, run
# 42454937015: "required Key Vault object(s) are missing: acme-PluginCatalog-RegistryToken" with the
# object in the listing). Intermittent with a short listing on a loaded runner — CERTAIN with one
# past the pipe buffer, which is what this case builds (~170 KiB after the two real names), so it
# fails on every run of the old form. And for the master key "absent" means "mint a new one".
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_LIST_PAD=4000 \
  -- --vault kv-example --prefix acme- --namespace acme
[ "$_kve_rc" -eq 0 ] && ok "a vault listing past the pipe buffer still finds the objects it lists" \
  || bad "a long listing still finds the objects it lists" "exited ${_kve_rc}: $(printf '%.600s' "$_kve_out")"
case "$_kve_log" in *"secret set"*) bad "…and the master key it lists is NEVER re-minted" "az saw a write: $(grep_in "$_kve_log" 'secret set')" ;;
  *) ok "…and the master key it lists is NEVER re-minted" ;; esac
case "$_kve_out" in *"found   acme-PluginCatalog-RegistryToken"*) ok "…and the issued registry key it lists is found" ;; *) bad "the listed registry key is found" "said: $(printf '%.600s' "$_kve_out")" ;; esac
rm -rf "$_kve_state"

# The refusals, each naming the hand command that still works.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=other \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -ne 0 ] && ok "an unreadable password object refuses" || bad "unreadable password refuses" "exited 0: ${_kve_out}"
case "$_kve_out" in *"could not read memex-postgres-password"*"Set Key Vault secrets…) as acme-db-connection"*) ok "…naming the object and the write-only GUI path" ;; *) bad "names the hand command" "said: ${_kve_out}" ;; esac
case "$_kve_log" in *"secret set"*"acme-db-connection"*) bad "…and writes nothing" "az saw: ${_kve_log}" ;; *) ok "…and writes nothing" ;; esac
rm -rf "$_kve_state"
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme --db-connection acme-db-connection --db-host pg.postgres.database.azure.com --db-port 5432 --db-user memexadmin --db-name acmedb --db-password-secret ""
[ "$_kve_rc" -ne 0 ] && ok "an absent object with no password secret named refuses" || bad "no password secret refuses" "exited 0: ${_kve_out}"
case "$_kve_out" in *"missing --db-password-secret"*"AZ_POSTGRES_PASSWORD_SECRET"*) ok "…naming the flag and the operator.environment key that supplies it" ;; *) bad "names AZ_POSTGRES_PASSWORD_SECRET" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password HOSTING_KVE_SET_FAIL=1 \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -ne 0 ] && ok "a vault that refuses the write fails the step" || bad "refused write fails" "exited 0: ${_kve_out}"
case "$_kve_out" in *NEVER-PRINTED*) bad "…without printing the password on the failure path" "it did: ${_kve_out}" ;; *) ok "…without printing the password on the failure path" ;; esac
rm -rf "$_kve_state"
refuses_hard "kv-ensure refuses a db-host that is not a hostname" "is not a hostname" \
  hosting-kv-ensure --vault V --namespace n --db-connection c --db-host 'pg;id' --db-port 5432 --db-user u --db-name d --db-password-secret p
refuses_hard "kv-ensure refuses a db-port that is not a number" "is not a port number" \
  hosting-kv-ensure --vault V --namespace n --db-connection c --db-host pg.test --db-port '5432;id' --db-user u --db-name d --db-password-secret p
refuses_hard "kv-ensure refuses a db-connection object with a metacharacter" "is not a plain name" \
  hosting-kv-ensure --vault V --namespace n --db-connection 'c`id`' --db-host pg.test --db-port 5432 --db-user u --db-name d --db-password-secret p

# A dry run reads no password, writes nothing, and says what it would create.
kve HOSTING_DRY_RUN=true HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}"
[ "$_kve_rc" -eq 0 ] && ok "a dry-run kv-ensure with --db-connection succeeds" || bad "dry-run kv-ensure" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"memex-postgres-password"*|*"secret set"*) bad "a dry run neither reads the password nor writes" "az saw: ${_kve_log}" ;; *) ok "a dry run neither reads the password nor writes" ;; esac
case "$_kve_out" in *"::hosting:: kv_db_connection=would-create"*) ok "…and reports would-create, never created" ;; *) bad "dry run reports would-create" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"
unset _kve_out _kve_rc _kve_log _kve_state _kve_written

echo
echo "── hosting-kv-ensure --generate: the announcement key is created once, never shown, never regenerated ──"
# Doc/Architecture/SelfUpdateAnnouncementKey — a record declaring announcementKeySecret is mounted on
# BOTH ends (the instance's Hosting__ControlInbox__Secret, the control instance's
# Hosting__PlatformWebhookSecret__<id>). A mapped-but-absent object fails the WHOLE CSI mount, so the
# Provision (and every Roll/Reconcile before it deploys such a render) creates it when absent.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey" \
  -- --vault kv-example --prefix acme- --namespace acme --skip-registry-key --generate acme-Hosting-AnnouncementKey
[ "$_kve_rc" -eq 0 ] && ok "kv-ensure --generate creates an ABSENT announcement key" || bad "kv-ensure --generate creates an absent key" "exited ${_kve_rc}: ${_kve_out}"
_kve_key="$(cat "$_kve_state/set.acme-Hosting-AnnouncementKey" 2>/dev/null || true)"
[ "$(printf '%s' "$_kve_key" | base64 -d 2>/dev/null | wc -c | tr -d ' ')" = "32" ] && ok "…256 random bits, base64 (kv-set --generate's shape)" || bad "the key is 32 random bytes, base64" "wrote ${#_kve_key} chars"
case "$_kve_log" in *"secret set --vault-name kv-example --name acme-Hosting-AnnouncementKey --file "*"mw-source=generate"*) ok "…reaches az through --file, tagged mw-source=generate" ;; *) bad "the key reaches az through --file, tagged" "az saw: ${_kve_log}" ;; esac
case "$_kve_log" in *"mw-fp=sha256:"*) ok "…with its fingerprint tag, so both ends compare from metadata" ;; *) bad "the key carries an mw-fp tag" "az saw: ${_kve_log}" ;; esac
if [ -n "$_kve_key" ]; then
  case "$_kve_out$_kve_log" in *"$_kve_key"*) bad "the generated key is never printed or put on an argv" "it was" ;; *) ok "the generated key is never printed or put on an argv" ;; esac
fi
case "$_kve_out" in *"::hosting:: kv_generated=acme-Hosting-AnnouncementKey:created"*) ok "…and the run reports kv_generated=<object>:created" ;; *) bad "reports kv_generated created" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-Hosting-AnnouncementKey" \
  -- --vault kv-example --prefix acme- --namespace acme --skip-registry-key --generate acme-Hosting-AnnouncementKey
[ "$_kve_rc" -eq 0 ] && ok "an EXISTING announcement key is accepted" || bad "existing key is accepted" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"secret set"*) bad "…and NEVER regenerated (both ends read it)" "az saw: ${_kve_log}" ;; *) ok "…and NEVER regenerated (both ends read it)" ;; esac
case "$_kve_out" in *"::hosting:: kv_generated=acme-Hosting-AnnouncementKey:kept"*) ok "…reported as kept" ;; *) bad "reported kept" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

kve HOSTING_KVE_LIST_FAIL=1 \
  -- --vault kv-example --namespace acme --generate-only --generate acme-Hosting-AnnouncementKey
[ "$_kve_rc" -ne 0 ] && ok "a REFUSED listing is a refusal, never 'absent' (no overwrite on a blind read)" || bad "refused listing refuses" "exited 0: ${_kve_out}"
case "$_kve_log" in *"secret set"*) bad "…and nothing is written" "az saw: ${_kve_log}" ;; *) ok "…and nothing is written" ;; esac
rm -rf "$_kve_state"

kve HOSTING_DRY_RUN=true \
  -- --vault kv-example --namespace acme --generate-only --generate acme-Hosting-AnnouncementKey
[ "$_kve_rc" -eq 0 ] && ok "a dry-run --generate-only succeeds" || bad "dry-run generate-only" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"secret set"*) bad "…and writes nothing" "az saw: ${_kve_log}" ;; *) ok "…and writes nothing" ;; esac
case "$_kve_out" in *"kv_generated=acme-Hosting-AnnouncementKey:would-create"*) ok "…reporting would-create" ;; *) bad "dry run reports would-create" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

# --generate-only: what a Roll/Reconcile runs before deploying a render that mounts such a key —
# the key and NOTHING else (no master key minted, no registry key required, no database touched).
kve -- --vault kv-example --namespace control --generate-only --generate acme-Hosting-AnnouncementKey --generate fabrikam-Hosting-AnnouncementKey
[ "$_kve_rc" -eq 0 ] && ok "--generate-only creates every named key" || bad "generate-only creates the keys" "exited ${_kve_rc}: ${_kve_out}"
[ -f "$_kve_state/set.acme-Hosting-AnnouncementKey" ] && [ -f "$_kve_state/set.fabrikam-Hosting-AnnouncementKey" ] && ok "…both objects written" || bad "both keys written" "state: $(ls "$_kve_state")"
case "$_kve_log" in *"MasterKey"*|*"RegistryToken"*) bad "…and touches nothing else (no master key, no registry key)" "az saw: ${_kve_log}" ;; *) ok "…and touches nothing else (no master key, no registry key)" ;; esac
rm -rf "$_kve_state"
refuses_hard "--generate-only refuses to run with nothing to generate" "names nothing to generate" \
  hosting-kv-ensure --vault V --namespace n --generate-only
refuses_hard "--generate-only refuses the provisioning flags" "cannot be combined" \
  hosting-kv-ensure --vault V --namespace n --generate-only --prefix acme- --generate k
refuses_hard "--generate refuses an object name with a metacharacter" "is not a plain name" \
  hosting-kv-ensure --vault V --namespace n --generate-only --generate 'k;id'
kve HOSTING_KVE_VERSIONS=2 -- --vault kv-example --namespace acme --generate-only --generate acme-Hosting-AnnouncementKey
[ "$_kve_rc" -eq 0 ] && case "$_kve_out" in *"kv_generated_raced=acme-Hosting-AnnouncementKey"*) true ;; *) false ;; esac \
  && ok "a concurrent create (two versions right after the write) is SAID, never hidden" || bad "a raced create is reported" "rc=${_kve_rc}: ${_kve_out}"
rm -rf "$_kve_state"
kve -- --vault kv-example --namespace acme --generate-only --generate acme-Hosting-AnnouncementKey
case "$_kve_out" in *"raced"*) bad "a lone create reports no race" "said: ${_kve_out}" ;; *) ok "a lone create reports no race" ;; esac
rm -rf "$_kve_state"
refuses_hard "--generate-only refuses the database flags too" "cannot be combined" \
  hosting-kv-ensure --vault V --namespace n --generate-only --generate k --db-host pg.test
refuses_hard "a trailing --generate with no object refuses (never a parser hang)" "needs an object name" \
  hosting-kv-ensure --vault V --namespace n --generate-only --generate
unset _kve_out _kve_rc _kve_log _kve_state _kve_key

# 🚨 Memex#648 — the helm VALUES HALF. A record declaring vaultValuesKeys deploys only with
# helm-values-<release> in the vault, and on an external database with AdoNet clustering the chart
# refuses to render without it; nothing composed it, so the control instance's was built by hand.
KVE_HALF=(--values-half acme)
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}"
[ "$_kve_rc" -eq 0 ] && ok "kv-ensure composes an ABSENT values half (Memex#648)" || bad "kv-ensure composes an absent values half" "exited ${_kve_rc}: ${_kve_out}"
_kve_half="$(cat "$_kve_state/set.helm-values-acme" 2>/dev/null || true)"
_kve_cs="Host=pg.postgres.database.azure.com;Port=5432;Username=memexadmin;Password=fake-server-password-NEVER-PRINTED;Database=acmedb;SslMode=Require;Trust Server Certificate=true"
if [ "$(printf '%s' "$_kve_half" | jq -r '.secrets.memex_portal.ConnectionStrings__memex')" = "$_kve_cs" ] \
   && [ "$(printf '%s' "$_kve_half" | jq -r '.secrets.memex_migration.ConnectionStrings__memex')" = "$_kve_cs" ] \
   && [ "$(printf '%s' "$_kve_half" | jq -r '.secrets.memex_portal.memex_postgres_password')" = "fake-server-password-NEVER-PRINTED" ] \
   && [ "$(printf '%s' "$_kve_half" | jq -r '.secrets.memex_migration.memex_postgres_password')" = "fake-server-password-NEVER-PRINTED" ]; then
  ok "…carrying the mesh string and the server password for BOTH halves the chart reads"
else
  bad "the values half carries the chart's keys" "wrote: ${_kve_half}"
fi
[ "$(printf '%s' "$_kve_half" | jq -r 'keys | join(",")')" = "secrets" ] && ok "…families only — nothing hosting-deploy would refuse as structure (Memex#295)" \
  || bad "the values half is families only" "top-level: $(printf '%s' "$_kve_half" | jq -r 'keys | join(",")')"
[ "$(printf '%s' "$_kve_half" | jq -r '.secrets.memex_portal | has("ConnectionStrings__orleans")')" = "false" ] && ok "…and no orleans string: the chart derives it by its one rule" \
  || bad "the half leaves orleans to the chart" "wrote: ${_kve_half}"
case "$_kve_out$_kve_log" in *NEVER-PRINTED*) bad "…and no value is printed or put on an argv" "out: ${_kve_out} az: ${_kve_log}" ;; *) ok "…and no value is printed or put on an argv" ;; esac
case "$_kve_log" in *"secret set --vault-name kv-example --name helm-values-acme --file "*) ok "…the half reaches az through --file" ;; *) bad "the half reaches az through --file" "az saw: ${_kve_log}" ;; esac
case "$_kve_out" in *"::hosting:: kv_values_half=created"*) ok "…and the run reports kv_values_half=created" ;; *) bad "reports kv_values_half=created" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

# An EXISTING db-connection is the source: a hand-written string stays authoritative.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  HOSTING_KVE_DBCONN_OBJECT=acme-db-connection -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}"
[ "$(jq -r '.secrets.memex_portal.ConnectionStrings__memex' "$_kve_state/set.helm-values-acme" 2>/dev/null)" = "Host=hand.example.invalid;Password=fake-hand-written-NEVER-PRINTED" ] \
  && ok "the half is composed from the EXISTING db-connection object, not a re-composed string" \
  || bad "the half reads the existing db-connection" "exited ${_kve_rc}: ${_kve_out}"
rm -rf "$_kve_state"

# Present: KEPT — no value read, no write. (Negative control for the compose arm above.)
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection helm-values-acme" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}"
[ "$_kve_rc" -eq 0 ] && ok "an EXISTING values half is kept" || bad "existing values half kept" "exited ${_kve_rc}: ${_kve_out}"
case "$_kve_log" in *"secret set"*|*"--query value"*) bad "…never rewritten, and no value is read" "az saw: ${_kve_log}" ;; *) ok "…never rewritten, and no value is read" ;; esac
case "$_kve_out" in *"::hosting:: kv_values_half=kept"*) ok "…and reports kv_values_half=kept" ;; *) bad "reports kept" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"

# 🚨 policy one-values-half-per-release (MeshWeaver#4685): with the record's vaultValuesKeys an
# EXISTING half is held to EXACTLY those keys — kept when exact, re-stored FILTERED when it
# over-supplies (values of kept keys unchanged), refused when a declared key is missing. Names only.
_kvh_fix="$(mktemp)"
printf 'pgbackrest:\n  azure:\n    accountKey: PGB-NEVER-PRINTED\nsecrets:\n  memex_portal:\n    ConnectionStrings__memex: CS-NEVER-PRINTED\n    Authentication__Google__ClientId: CID-NEVER-PRINTED\n    Apple__PrivateKey: |\n      -----BEGIN-----\n      PEM-NEVER-PRINTED\n      -----END-----\n    memex_postgres_password: PW-NEVER-PRINTED\n' > "$_kvh_fix"
KVE_KEYS=(--vault-keys ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD,Apple__PrivateKey)
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection helm-values-acme" HOSTING_KVE_HALF_FIXTURE="$_kvh_fix" \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_HALF[@]}" "${KVE_KEYS[@]}"
_kvh_new="$_kve_state/set.helm-values-acme"
if [ "$_kve_rc" -eq 0 ] && [ -f "$_kvh_new" ] \
   && [ "$(jq -r '.secrets.memex_portal | keys | sort | join(",")' "$_kvh_new")" = "Apple__PrivateKey,ConnectionStrings__memex,memex_postgres_password" ] \
   && [ "$(jq -r 'keys | join(",")' "$_kvh_new")" = "secrets" ] \
   && [ "$(jq -r '.secrets.memex_portal.Apple__PrivateKey' "$_kvh_new")" = "$(printf -- '-----BEGIN-----\nPEM-NEVER-PRINTED\n-----END-----')" ]; then
  ok "an over-supplying half is re-stored FILTERED to the declared keys, kept values byte-identical"
else
  bad "an over-supplying half is filtered" "rc=${_kve_rc} out: ${_kve_out} wrote: $(cat "$_kvh_new" 2>/dev/null)"
fi
case "$_kve_out" in *"::hosting:: kv_values_half=filtered"*) ok "…and reports kv_values_half=filtered" ;; *) bad "reports filtered" "said: ${_kve_out}" ;; esac
case "$_kve_out" in *"Authentication__Google__ClientId"*"pgbackrest"*) ok "…naming the dropped keys" ;; *) bad "names the dropped keys" "said: ${_kve_out}" ;; esac
case "$_kve_out$_kve_log" in *NEVER-PRINTED*) bad "…and no value is printed or put on an argv" "out: ${_kve_out} az: ${_kve_log}" ;; *) ok "…and no value is printed or put on an argv" ;; esac
rm -rf "$_kve_state"
# Exact: kept, nothing written. (Negative control for the filter arm.)
printf '{"secrets":{"memex_portal":{"ConnectionStrings__memex":"x","memex_postgres_password":"y","Apple__PrivateKey":"z"}}}\n' > "$_kvh_fix"
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection helm-values-acme" HOSTING_KVE_HALF_FIXTURE="$_kvh_fix" \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_HALF[@]}" "${KVE_KEYS[@]}"
if [ "$_kve_rc" -eq 0 ] && [ ! -f "$_kve_state/set.helm-values-acme" ] && grep_in "$_kve_out" -q '::hosting:: kv_values_half=kept'; then
  ok "a half holding exactly the declared keys is kept and nothing is written"
else
  bad "an exact half is kept" "rc=${_kve_rc} out: ${_kve_out}"
fi
rm -rf "$_kve_state"
# Missing a declared key: refused, nothing written — a value cannot be invented.
printf '{"secrets":{"memex_portal":{"ConnectionStrings__memex":"x","memex_postgres_password":"y"}}}\n' > "$_kvh_fix"
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection helm-values-acme" HOSTING_KVE_HALF_FIXTURE="$_kvh_fix" \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_HALF[@]}" "${KVE_KEYS[@]}"
if [ "$_kve_rc" -ne 0 ] && [ ! -f "$_kve_state/set.helm-values-acme" ] && grep_in "$_kve_out" -q 'missing: Apple__PrivateKey'; then
  ok "a half lacking a declared key is refused, naming it, and nothing is written"
else
  bad "a half lacking a declared key is refused" "rc=${_kve_rc} out: ${_kve_out}"
fi
rm -rf "$_kve_state"
# Composing: a record declaring keys this step cannot compose is refused BEFORE anything is written.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}" "${KVE_KEYS[@]}"
if [ "$_kve_rc" -ne 0 ] && [ ! -f "$_kve_state/set.helm-values-acme" ] && grep_in "$_kve_out" -q 'Apple__PrivateKey'; then
  ok "composing for a record that declares an un-composable key refuses before writing, naming it"
else
  bad "un-composable declared key refuses" "rc=${_kve_rc} out: ${_kve_out}"
fi
rm -rf "$_kve_state"
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}" --vault-keys ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD
[ "$_kve_rc" -eq 0 ] && [ -f "$_kve_state/set.helm-values-acme" ] \
  && ok "composing for the provisioned shape (CS memex, CS orleans, MEMEX_PASSWORD) writes the half" \
  || bad "the provisioned shape composes" "rc=${_kve_rc} out: ${_kve_out}"
rm -rf "$_kve_state" "$_kvh_fix"
refuses_hard "kv-ensure refuses --vault-keys without --values-half" "no --values-half" \
  hosting-kv-ensure --vault V --namespace n --vault-keys A

# Without its inputs it refuses; a dry run writes nothing and reads no value.
kve HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken" -- --vault kv-example --prefix acme- --namespace acme "${KVE_HALF[@]}"
[ "$_kve_rc" -ne 0 ] && ok "an absent half with no --db-connection refuses" || bad "half without inputs refuses" "exited 0: ${_kve_out}"
case "$_kve_out" in *"needs --db-connection and --db-password-secret"*) ok "…naming what it needs" ;; *) bad "names the inputs" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"
kve HOSTING_DRY_RUN=true HOSTING_KVE_EXISTING="acme-Ai-KeyProtection-MasterKey acme-PluginCatalog-RegistryToken acme-db-connection" HOSTING_KVE_PASSWORD_OBJECT=memex-postgres-password \
  -- --vault kv-example --prefix acme- --namespace acme "${KVE_DB[@]}" "${KVE_HALF[@]}"
case "$_kve_log" in *"secret set"*|*"--query value"*) bad "a dry run reads no value and writes no half" "az saw: ${_kve_log}" ;; *) ok "a dry run reads no value and writes no half" ;; esac
case "$_kve_out" in *"::hosting:: kv_values_half=would-create"*) ok "…and reports would-create" ;; *) bad "dry run would-create" "said: ${_kve_out}" ;; esac
rm -rf "$_kve_state"
refuses_hard "kv-ensure refuses a values-half release with a metacharacter" "is not a plain name" \
  hosting-kv-ensure --vault V --namespace n --values-half 'acme;id'
unset _kve_half _kve_cs
echo "── hosting-kv-values-set: change named keys in the values half, keep the rest, never show a value ──"
# The governed key-level writer of helm-values-<release> (Memex#647 follow-up). Before it, nothing
# could change the value of a key already in the half, so a rotated connection string kept its stale
# copy there. Asserted: only the named, DECLARED keys change; every other leaf, half and family —
# a multi-line PEM included — is byte-identical; values travel in HOSTING_SECRETS and reach az through
# --file; no value is printed or put on an argv; and each refusal writes nothing. Every positive case
# has a negative control beside it.
KVV_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-values-set" && pwd)"
kvv_fixture() { # <state dir> — the captured-half shape: a family, both halves, a PEM block scalar
  printf 'pgbackrest:\n  azure:\n    accountKey: PGB-NEVER-PRINTED\n  retention: 7\nsecrets:\n  memex_portal:\n    ConnectionStrings__memex: OLD-CS-NEVER-PRINTED\n    Apple__PrivateKey: |\n      -----BEGIN-----\n      PEM-NEVER-PRINTED\n      -----END-----\n    memex_postgres_password: OLD-PW-NEVER-PRINTED\n  memex_migration:\n    ConnectionStrings__memex: OLD-CS-NEVER-PRINTED\n    memex_postgres_password: OLD-PW-NEVER-PRINTED\n' > "$1/half"
  echo 1 > "$1/version"
}
kvv() { # <env…> -- <args…>
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  _kvv_state="$(mktemp -d)"; kvv_fixture "$_kvv_state"
  _kvv_out="$(env "${envs[@]}" PATH="$KVV_STUBS:$PATH" HOSTING_KVV_STATE="$_kvv_state" hosting-kv-values-set "$@" 2>&1)"; _kvv_rc=$?
  _kvv_log="$(cat "$_kvv_state/az.log" 2>/dev/null || true)"
}
kvv_secrets() { printf '%s' "$1" | base64 | tr -d '\n'; }
KVV_DECL=(--vault kv-example --release acme --declared ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD,Apple__PrivateKey)
KVV_NEW_CS="Host=new.example.invalid;Password=NEW-CS-NEVER-PRINTED"

kvv HOSTING_SECRETS="$(kvv_secrets "{\"values-half:ConnectionStrings__memex\":\"${KVV_NEW_CS}\",\"acme-db-connection\":\"OTHER-STEP-NEVER-PRINTED\"}")" \
  -- "${KVV_DECL[@]}" --key ConnectionStrings__memex --set-by admin@example.com
_kvv_half="$_kvv_state/half"
if [ "$_kvv_rc" -eq 0 ] \
   && [ "$(jq -r '.secrets.memex_portal.ConnectionStrings__memex' "$_kvv_half")" = "$KVV_NEW_CS" ] \
   && [ "$(jq -r '.secrets.memex_migration.ConnectionStrings__memex' "$_kvv_half")" = "$KVV_NEW_CS" ]; then
  ok "kv-values-set changes a declared key in EVERY half that carries it"
else
  bad "kv-values-set changes the key in both halves" "rc=${_kvv_rc} out: ${_kvv_out} half: $(cat "$_kvv_half")"
fi
if [ "$(jq -r '.secrets.memex_portal.Apple__PrivateKey' "$_kvv_half" 2>/dev/null)" = "$(printf -- '-----BEGIN-----\nPEM-NEVER-PRINTED\n-----END-----\n')" ] \
   && [ "$(jq -r '.secrets.memex_portal.memex_postgres_password' "$_kvv_half" 2>/dev/null)" = "OLD-PW-NEVER-PRINTED" ] \
   && [ "$(jq -r '.pgbackrest.azure.accountKey' "$_kvv_half" 2>/dev/null)" = "PGB-NEVER-PRINTED" ] \
   && [ "$(jq -r '.pgbackrest.retention | type' "$_kvv_half" 2>/dev/null)" = "number" ]; then
  ok "…every other leaf, family and the multi-line PEM are byte-identical (types kept)"
else
  bad "the rest of the half is kept" "half: $(cat "$_kvv_half")"
fi
case "$_kvv_out$_kvv_log" in *NEVER-PRINTED*) bad "…and no value is printed or put on an argv" "out: ${_kvv_out} az: ${_kvv_log}" ;; *) ok "…and no value is printed or put on an argv" ;; esac
case "$_kvv_log" in *"secret set --vault-name kv-example --name helm-values-acme --file "*) ok "…the half reaches az through --file" ;; *) bad "the half reaches az through --file" "az saw: ${_kvv_log}" ;; esac
case "$(cat "$_kvv_state/tags.2" 2>/dev/null)" in *"mw-set-by=admin@example.com"*"mw-source=values-set"*) ok "…tagged with who asked and the values-set source" ;; *) bad "tags" "set: $(cat "$_kvv_state/tags.2" 2>/dev/null)" ;; esac
case "$_kvv_out" in *"::hosting:: kv_values_set=ConnectionStrings__memex:"*"::hosting:: kv_values_half=updated"*"::hosting:: kv_values_set_count=1"*) ok "…reported by NAME with a fingerprint, the verdict and the count" ;; *) bad "facts" "said: ${_kvv_out}" ;; esac
case "$_kvv_out" in *"next Reconcile or Roll"*) ok "…and says the pods read it only at the next Reconcile or Roll" ;; *) bad "names when the pods read it" "said: ${_kvv_out}" ;; esac
case "$_kvv_out" in *"still-undeclared: pgbackrest"*) ok "…naming (not fixing) drift it did not cause" ;; *) bad "names pre-existing drift" "said: ${_kvv_out}" ;; esac
rm -rf "$_kvv_state"

# A multi-line VALUE is stored intact, and a declared key no half carries yet lands in memex_portal only
# (the migration reads only the mesh string and the password).
kvv HOSTING_SECRETS="$(kvv_secrets '{"values-half:Apple__PrivateKey":"-----BEGIN-----\nNEW-PEM-NEVER-PRINTED\n-----END-----\n"}')" \
  -- "${KVV_DECL[@]}" --key Apple__PrivateKey
[ "$_kvv_rc" -eq 0 ] && [ "$(jq -r '.secrets.memex_portal.Apple__PrivateKey' "$_kvv_state/half")" = "$(printf -- '-----BEGIN-----\nNEW-PEM-NEVER-PRINTED\n-----END-----\n')" ] \
  && ok "a multi-line value is stored intact" || bad "a multi-line value is stored intact" "rc=${_kvv_rc} out: ${_kvv_out}"
[ "$(jq -r '.secrets.memex_migration | has("Apple__PrivateKey")' "$_kvv_state/half")" = "false" ] \
  && ok "…and only where the half carries the leaf (the migration's half is untouched)" || bad "the migration half is untouched" "half: $(cat "$_kvv_state/half")"
rm -rf "$_kvv_state"

# 🚨 NEGATIVE CONTROL: an UNDECLARED key is refused and nothing is read or written.
kvv HOSTING_SECRETS="$(kvv_secrets '{"values-half:Stripe__ApiKey":"S-NEVER-PRINTED"}')" -- "${KVV_DECL[@]}" --key Stripe__ApiKey
if [ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] && grep_in "$_kvv_out" -q 'not declared in the record'; then
  ok "an undeclared key is refused, naming it, and nothing is written"
else
  bad "an undeclared key is refused" "rc=${_kvv_rc} out: ${_kvv_out}"
fi
case "$_kvv_log" in *download*|*"secret set"*) bad "…before anything is read" "az saw: ${_kvv_log}" ;; *) ok "…before anything is read" ;; esac
rm -rf "$_kvv_state"

# A key with no value handed over: refused, nothing written (the other-key value does not count).
kvv HOSTING_SECRETS="$(kvv_secrets '{"values-half:MEMEX_PASSWORD":"P-NEVER-PRINTED"}')" -- "${KVV_DECL[@]}" --key ConnectionStrings__memex --key MEMEX_PASSWORD
[ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] && grep_in "$_kvv_out" -q 'no value was handed over for ConnectionStrings__memex' \
  && ok "a named key with no handed-over value refuses the whole write" || bad "missing value refuses" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"
# The vault-object entry of the same name is NOT a values-half value (prefix keeps them apart).
kvv HOSTING_SECRETS="$(kvv_secrets '{"ConnectionStrings__memex":"X-NEVER-PRINTED"}')" -- "${KVV_DECL[@]}" --key ConnectionStrings__memex
[ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] \
  && ok "…and an unprefixed entry is never read as a values-half value" || bad "unprefixed entry ignored" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"

# The derived orleans string is refused while no half carries it — writing a first copy would freeze
# the chart's derivation from ConnectionStrings__memex.
kvv HOSTING_SECRETS="$(kvv_secrets '{"values-half:ConnectionStrings__orleans":"O-NEVER-PRINTED"}')" -- "${KVV_DECL[@]}" --key ConnectionStrings__orleans
[ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] && grep_in "$_kvv_out" -q 'derived by the chart from ConnectionStrings__memex' \
  && ok "a derived key no half carries is refused, naming its source" || bad "derived key refused" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"

# An ABSENT half is refused — composing one is the Provision's job. (Control: the present case above.)
kvv HOSTING_KVV_ABSENT=1 HOSTING_SECRETS="$(kvv_secrets "{\"values-half:ConnectionStrings__memex\":\"${KVV_NEW_CS}\"}")" -- "${KVV_DECL[@]}" --key ConnectionStrings__memex
[ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] && grep_in "$_kvv_out" -q 'hosting-kv-ensure --values-half' \
  && ok "an absent half is refused, naming the step that composes one" || bad "absent half refused" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"

# LOST UPDATE: another writer stores a version between the read and the write → refused, nothing written.
kvv HOSTING_KVV_RACE=2 HOSTING_SECRETS="$(kvv_secrets "{\"values-half:ConnectionStrings__memex\":\"${KVV_NEW_CS}\"}")" -- "${KVV_DECL[@]}" --key ConnectionStrings__memex
[ "$_kvv_rc" -ne 0 ] && [ ! -f "$_kvv_state/sets" ] && grep_in "$_kvv_out" -q 'another writer stored a version' \
  && ok "a version stored by another writer mid-run refuses the write" || bad "lost-update guard" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"

# READ-BACK: a write the vault acknowledges but does not keep is a failure, not a success.
kvv HOSTING_KVV_LOSE=1 HOSTING_SECRETS="$(kvv_secrets "{\"values-half:ConnectionStrings__memex\":\"${KVV_NEW_CS}\"}")" -- "${KVV_DECL[@]}" --key ConnectionStrings__memex
[ "$_kvv_rc" -ne 0 ] && grep_in "$_kvv_out" -q 'read-back does not carry the handed-over value for: ConnectionStrings__memex' \
  && ! grep_in "$_kvv_out" -q 'kv_values_half=updated' \
  && ok "a write the read-back does not show is a named failure, never reported updated" || bad "read-back failure" "rc=${_kvv_rc} out: ${_kvv_out}"
rm -rf "$_kvv_state"

# A dry run reads no value and writes nothing.
kvv HOSTING_DRY_RUN=true -- "${KVV_DECL[@]}" --key ConnectionStrings__memex
[ "$_kvv_rc" -eq 0 ] && [ -z "$_kvv_log" ] && grep_in "$_kvv_out" -q 'would change ConnectionStrings__memex in helm-values-acme' \
  && ok "a dry run narrates the change and calls nothing" || bad "dry run" "rc=${_kvv_rc} out: ${_kvv_out} az: ${_kvv_log}"
rm -rf "$_kvv_state"

refuses_hard "kv-values-set needs --vault"     "missing required flag --vault"    hosting-kv-values-set --release acme --declared A --key A
refuses_hard "kv-values-set needs --release"   "missing required flag --release"  hosting-kv-values-set --vault V --declared A --key A
refuses_hard "kv-values-set needs --declared"  "missing required flag --declared" hosting-kv-values-set --vault V --release acme --key A
refuses_hard "kv-values-set needs --key"       "missing required flag --key"      hosting-kv-values-set --vault V --release acme --declared A
refuses_hard "kv-values-set refuses a release with a metacharacter" "is not a plain name" hosting-kv-values-set --vault V --release 'acme;id' --declared A --key A
refuses_hard "kv-values-set refuses a key that is not an env-key name" "is not an env-key name" hosting-kv-values-set --vault V --release acme --declared A --key 'A;id'
refuses_hard "kv-values-set refuses a --set-by that is not a principal" "is not a principal name" hosting-kv-values-set --vault V --release acme --declared A --key A --set-by 'a b'
refuses_hard "kv-values-set needs HOSTING_SECRETS" "HOSTING_SECRETS is empty" env -u HOSTING_SECRETS hosting-kv-values-set --vault V --release acme --declared A --key A
refuses_hard "kv-values-set rejects unknown flags" "unknown argument" hosting-kv-values-set --vault V --release acme --declared A --key A --nope 1
unset _kvv_out _kvv_rc _kvv_log _kvv_state _kvv_half
echo "── hosting-registry-register: issue the instance key once, prove it, never show it ──"
# MeshWeaver.Plugins#1720 — hosting-kv-ensure REQUIRES <prefix>PluginCatalog-RegistryToken and
# nothing issued it: runbook step 2 was a hand curl + az. The registry stub answers
# /api/instances/register and /api/instances/self; a recorded-argv az stub answers the vault. The
# decisions asserted: present-and-accepted → nothing issued; absent → registered, stored through
# --file, proven; every refusal before a second registration; no key in any output or argv.
RR_CURL="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/registry" && pwd)"
RR_AZ="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/registry-register" && pwd)"
rr() {  # rr <mode> <vault values> [env…] -- <args…>
  local mode="$1" values="$2"; shift 2
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _rr_reg="$(mktemp -d)"; _rr_kv="$(mktemp -d)"
  printf '%s' "$mode" > "$_rr_reg/mode"; : > "$_rr_reg/keys"; : > "$_rr_reg/log"
  _rr_out="$(env "${envs[@]}" PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_rr_reg" HOSTING_RRAZ_STATE="$_rr_kv" HOSTING_RRAZ_VALUES="$values" \
    hosting-registry-register "$@" 2>&1)"; _rr_rc=$?
  _rr_reglog="$(cat "$_rr_reg/log" 2>/dev/null || true)"; _rr_azlog="$(cat "$_rr_kv/az.log" 2>/dev/null || true)"
}
rr_done() { rm -rf "$_rr_reg" "$_rr_kv"; }
RR_ARGS=(--registry-url https://registry.test --instance-id acme --home-url https://acme.meshweaver.cloud --vault kv-example --object acme-PluginCatalog-RegistryToken)

# A REFUSED listing is a refusal, never "absent": nothing is registered, nothing is written.
rr normal "" HOSTING_RRAZ_LIST_FAIL=1 -- "${RR_ARGS[@]}"
[ "$_rr_rc" -ne 0 ] && ok "registry-register: a vault that refuses the LISTING is a refusal, never 'absent'" || bad "registry-register list refused" "exited 0: ${_rr_out}"
case "$_rr_out" in *"could not LIST vault kv-example"*) ok "…naming the refused listing" ;; *) bad "registry-register list message" "said: ${_rr_out}" ;; esac
case "$_rr_reglog" in *REGISTER*) bad "…and registers nothing" "registry saw: ${_rr_reglog}" ;; *) ok "…and registers nothing" ;; esac
case "$_rr_azlog" in *"secret set"*) bad "…and writes nothing" "az saw: ${_rr_azlog}" ;; *) ok "…and writes nothing" ;; esac
rr_done

# Absent → registered on the free plan, stored, proven.
rr normal "" -- "${RR_ARGS[@]}"
[ "$_rr_rc" -eq 0 ] && ok "registry-register issues a key for an instance whose vault object is ABSENT" || bad "registry-register issues a key" "exited ${_rr_rc}: ${_rr_out}"
case "$_rr_reglog" in *"REGISTER acme boot=empty"*) ok "…by open registration (empty bootstrap key)" ;; *) bad "open registration" "registry saw: ${_rr_reglog}" ;; esac
[ "$(cat "$_rr_kv/set.acme-PluginCatalog-RegistryToken" 2>/dev/null)" = "mwi_fake-registered-key-NEVER-PRINTED-acme" ] && ok "…the returned mwi_ key is stored under the object, byte-for-byte" || bad "key stored" "vault got: $(cat "$_rr_kv/set.acme-PluginCatalog-RegistryToken" 2>/dev/null)"
case "$_rr_out" in *NEVER-PRINTED*|*mwi_*) bad "registry-register never prints the key" "it did: ${_rr_out}" ;; *) ok "registry-register never prints the key" ;; esac
case "$_rr_azlog" in *NEVER-PRINTED*|*mwi_*) bad "…and never puts it on an az command line" "az saw: ${_rr_azlog}" ;; *) ok "…and never puts it on an az command line" ;; esac
case "$_rr_reglog" in *"GET /api/instances/self current"*) ok "…and PROVES the stored key authenticates before it reports" ;; *) bad "proof" "registry saw: ${_rr_reglog}" ;; esac
case "$_rr_out" in *"::hosting:: registry_registration=registered"*"::hosting:: registry_instance=acme"*"::hosting:: registry_plan=free"*"::hosting:: registry_key_hash="*) ok "the run reports registered / instance / plan / key hash" ;; *) bad "registration facts" "said: ${_rr_out}" ;; esac
case "$_rr_out" in *"::hosting:: key_hash="*) bad "…and never the rotation's key_hash fact (the control plane would adopt it as a rotation)" "said: ${_rr_out}" ;; *) ok "…and never the rotation's key_hash fact" ;; esac
rr_done

# Present and accepted → nothing issued, nothing written.
_rr_pre="$(mktemp -d)"
rr normal "acme-PluginCatalog-RegistryToken=mwi_fake-registered-key-NEVER-PRINTED-acme" -- "${RR_ARGS[@]}"
rr_done
rr_present() {  # a registry that already knows the vault's key as acme's current key
  _rr_reg="$(mktemp -d)"; _rr_kv="$(mktemp -d)"; printf normal > "$_rr_reg/mode"; : > "$_rr_reg/log"
  printf '%s acme current\n' "$(printf '%s' "mwi_fake-registered-key-NEVER-PRINTED-acme" | sha256sum | cut -c1-64)" > "$_rr_reg/keys"
  _rr_out="$(env "$@" PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_rr_reg" HOSTING_RRAZ_STATE="$_rr_kv" HOSTING_RRAZ_VALUES="acme-PluginCatalog-RegistryToken=mwi_fake-registered-key-NEVER-PRINTED-acme" \
    hosting-registry-register "${RR_ARGS[@]}" 2>&1)"; _rr_rc=$?
  _rr_reglog="$(cat "$_rr_reg/log")"; _rr_azlog="$(cat "$_rr_kv/az.log" 2>/dev/null || true)"
}
rr_present
[ "$_rr_rc" -eq 0 ] && ok "a PRESENT, accepted key is left alone (a re-provision is idempotent)" || bad "present key kept" "exited ${_rr_rc}: ${_rr_out}"
case "$_rr_reglog" in *REGISTER*) bad "…nothing is registered again" "registry saw: ${_rr_reglog}" ;; *) ok "…nothing is registered again" ;; esac
case "$_rr_azlog" in *"secret set"*) bad "…and nothing is written" "az saw: ${_rr_azlog}" ;; *) ok "…and nothing is written" ;; esac
case "$_rr_out" in *"::hosting:: registry_registration=present"*"registry_instance=acme"*) ok "…reported as present" ;; *) bad "present fact" "said: ${_rr_out}" ;; esac
case "$_rr_out" in *NEVER-PRINTED*|*mwi_*) bad "…without printing the held key" "it did: ${_rr_out}" ;; *) ok "…without printing the held key" ;; esac
rr_done

# Present but the registry rejects it → refused, object KEPT, hand fix named.
rr absent "acme-PluginCatalog-RegistryToken=mwi_stale-NEVER-PRINTED" -- "${RR_ARGS[@]}"
[ "$_rr_rc" -ne 0 ] && ok "a present key the registry rejects is a REFUSAL, never a re-registration" || bad "rejected present key refuses" "exited 0: ${_rr_out}"
case "$_rr_out" in *"does not accept"*"re-issue"*"Set Key Vault secrets…) as acme-PluginCatalog-RegistryToken"*) ok "…naming the re-issue path and the write-only GUI" ;; *) bad "names the fix" "said: ${_rr_out}" ;; esac
case "$_rr_reglog" in *REGISTER*) bad "…and registers nothing" "registry saw: ${_rr_reglog}" ;; *) ok "…and registers nothing" ;; esac
case "$_rr_azlog" in *"secret set"*) bad "…and keeps the object" "az saw: ${_rr_azlog}" ;; *) ok "…and keeps the object" ;; esac
rr_done

# Present but belongs to ANOTHER instance → refused.
_rr_reg="$(mktemp -d)"; _rr_kv="$(mktemp -d)"; printf normal > "$_rr_reg/mode"; : > "$_rr_reg/log"
printf '%s other current\n' "$(printf '%s' "mwi_other-NEVER-PRINTED" | sha256sum | cut -c1-64)" > "$_rr_reg/keys"
_rr_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_rr_reg" HOSTING_RRAZ_STATE="$_rr_kv" HOSTING_RRAZ_VALUES="acme-PluginCatalog-RegistryToken=mwi_other-NEVER-PRINTED" hosting-registry-register "${RR_ARGS[@]}" 2>&1)"; _rr_rc=$?
[ "$_rr_rc" -ne 0 ] && ok "a present key of ANOTHER instance refuses" || bad "other instance's key refuses" "exited 0: ${_rr_out}"
case "$_rr_out" in *"holds the key of instance 'other'"*) ok "…naming whose it is" ;; *) bad "names the owner" "said: ${_rr_out}" ;; esac
rr_done

# Absent, but the id is taken → 409 → refused with the re-issue path; nothing written.
_rr_reg="$(mktemp -d)"; _rr_kv="$(mktemp -d)"; printf normal > "$_rr_reg/mode"; : > "$_rr_reg/log"
printf '%s acme current\n' "$(printf '%s' "mwi_lost-NEVER-PRINTED" | sha256sum | cut -c1-64)" > "$_rr_reg/keys"
_rr_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_rr_reg" HOSTING_RRAZ_STATE="$_rr_kv" HOSTING_RRAZ_VALUES="" hosting-registry-register "${RR_ARGS[@]}" 2>&1)"; _rr_rc=$?
[ "$_rr_rc" -ne 0 ] && ok "an absent object for an id the registry already holds refuses (409)" || bad "409 refuses" "exited 0: ${_rr_out}"
case "$_rr_out" in *"already registered"*"re-issue"*) ok "…naming the re-issue path — a lost key is re-issued, never a second registration" ;; *) bad "409 message" "said: ${_rr_out}" ;; esac
[ ! -f "$_rr_kv/set.acme-PluginCatalog-RegistryToken" ] && ok "…and nothing is written" || bad "409 writes nothing" "it wrote"
rr_done

# Closed registration without a bootstrap key → refused naming --bootstrap-secret.
rr closed "" -- "${RR_ARGS[@]}"
[ "$_rr_rc" -ne 0 ] && ok "closed open-registration refuses" || bad "closed refuses" "exited 0: ${_rr_out}"
case "$_rr_out" in *"--bootstrap-secret"*) ok "…naming --bootstrap-secret as the way in" ;; *) bad "names bootstrap" "said: ${_rr_out}" ;; esac
rr_done
# …and with a bootstrap key read from the vault: accepted, never printed, never in argv.
_rr_reg="$(mktemp -d)"; _rr_kv="$(mktemp -d)"; printf closed > "$_rr_reg/mode"; : > "$_rr_reg/keys"; : > "$_rr_reg/log"; printf 'mwr_admin-boot-NEVER-PRINTED' > "$_rr_reg/bootstrap"
_rr_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_rr_reg" HOSTING_RRAZ_STATE="$_rr_kv" HOSTING_RRAZ_VALUES="fleet-Registry-BootstrapKey=mwr_admin-boot-NEVER-PRINTED" hosting-registry-register "${RR_ARGS[@]}" --bootstrap-secret fleet-Registry-BootstrapKey 2>&1)"; _rr_rc=$?
_rr_reglog="$(cat "$_rr_reg/log")"; _rr_azlog="$(cat "$_rr_kv/az.log")"
[ "$_rr_rc" -eq 0 ] && ok "a bootstrap key from the vault registers on a closed registry" || bad "bootstrap registers" "exited ${_rr_rc}: ${_rr_out}"
case "$_rr_reglog" in *"REGISTER acme boot=present"*) ok "…presented in the body" ;; *) bad "bootstrap presented" "registry saw: ${_rr_reglog}" ;; esac
case "${_rr_out}${_rr_azlog}" in *mwr_*) bad "the bootstrap key never appears in output or argv" "seen: ${_rr_out} ${_rr_azlog}" ;; *) ok "the bootstrap key never appears in output or argv" ;; esac
rr_done

# A registry that predates the surface, and one that does not answer.
rr old "" -- "${RR_ARGS[@]}"
[ "$_rr_rc" -ne 0 ] && ok "a registry without the registration surface refuses (404)" || bad "404 refuses" "exited 0"
rr_done

refuses_hard "registry-register needs --registry-url" "missing required flag --registry-url" hosting-registry-register --instance-id a --home-url https://a.test --vault V --object o
refuses_hard "registry-register needs --object"       "missing required flag --object"       hosting-registry-register --registry-url https://r.test --instance-id acme --home-url https://a.test --vault V
refuses_hard "registry-register refuses a non-https registry" "is not an https base URL"    hosting-registry-register --registry-url http://r.test --instance-id acme --home-url https://a.test --vault V --object o
refuses_hard "registry-register refuses a home URL with a path" "is not an https base URL"  hosting-registry-register --registry-url https://r.test --instance-id acme --home-url 'https://a.test/$(id)' --vault V --object o
refuses_hard "registry-register refuses an id the registry would 400" "is not a registry instance id" hosting-registry-register --registry-url https://r.test --instance-id 'Acme' --home-url https://a.test --vault V --object o
refuses_hard "registry-register refuses a double hyphen"  "is not a registry instance id"   hosting-registry-register --registry-url https://r.test --instance-id 'ac--me' --home-url https://a.test --vault V --object o
refuses_hard "registry-register refuses an object with a metacharacter" "is not a plain name" hosting-registry-register --registry-url https://r.test --instance-id acme --home-url https://a.test --vault V --object 'o;id'

# Dry run: reads and registers nothing, reports dry-run.
rr normal "" HOSTING_DRY_RUN=true -- "${RR_ARGS[@]}"
[ "$_rr_rc" -eq 0 ] && ok "a dry-run registry-register succeeds" || bad "dry run" "exited ${_rr_rc}: ${_rr_out}"
case "$_rr_reglog" in *REGISTER*) bad "a dry run registers nothing" "registry saw: ${_rr_reglog}" ;; *) ok "a dry run registers nothing" ;; esac
case "$_rr_out" in *"::hosting:: registry_registration=dry-run"*) ok "…and reports dry-run, never registered" ;; *) bad "dry-run fact" "said: ${_rr_out}" ;; esac
rr_done
rm -rf "$_rr_pre"
unset _rr_out _rr_rc _rr_reglog _rr_azlog _rr_reg _rr_kv _rr_pre

echo "── coupons: the register step registers on the coupon's plan, and says so before it runs ──"
# Doc/Architecture/PluginRegistry → "Coupons". A coupon is a plan-bearing, expiring, usage-limited
# registration key minted for ONE deployment into a vault object (hosting-registry-coupon); the record
# names it (operator.environment.REGISTRY_BOOTSTRAP_SECRET) and the Provision presents it. The plan is
# the coupon's `mw-plan` TAG — read as metadata, never the value.
_cp_reg="$(mktemp -d)"; _cp_kv="$(mktemp -d)"; printf normal > "$_cp_reg/mode"; : > "$_cp_reg/keys"; : > "$_cp_reg/log"
_cp_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_DRY_RUN=true HOSTING_REG_STATE="$_cp_reg" HOSTING_RRAZ_STATE="$_cp_kv" \
  HOSTING_RRAZ_VALUES="fabrikam-PluginCatalog-Coupon=mwr_coupon-NEVER-PRINTED" HOSTING_RRAZ_TAGS="fabrikam-PluginCatalog-Coupon=dedicated" \
  hosting-registry-register "${RR_ARGS[@]}" --bootstrap-secret fabrikam-PluginCatalog-Coupon 2>&1)"; _cp_rc=$?
[ "$_cp_rc" -eq 0 ] && ok "a dry-run registration with a coupon succeeds" || bad "coupon dry run" "exited ${_cp_rc}: ${_cp_out}"
case "$_cp_out" in *"presenting the coupon in fabrikam-PluginCatalog-Coupon: the instance registers on plan dedicated"*) ok "…and STATES the plan the coupon carries before anything runs" ;; *) bad "dry run states the coupon's plan" "said: ${_cp_out}" ;; esac
case "$_cp_out" in *"::hosting:: registry_plan=dedicated"*) ok "…as the fact registry_plan=dedicated" ;; *) bad "registry_plan fact" "said: ${_cp_out}" ;; esac
case "$_cp_out" in *NEVER-PRINTED*|*mwr_*) bad "…without reading or printing the coupon" "said: ${_cp_out}" ;; *) ok "…without reading or printing the coupon" ;; esac
case "$(cat "$_cp_kv/az.log")" in *"--query value"*) bad "…the dry run reads no secret value" "az saw: $(cat "$_cp_kv/az.log")" ;; *) ok "…the dry run reads no secret value (the plan is a tag)" ;; esac
rm -rf "$_cp_reg" "$_cp_kv"

rr normal "" HOSTING_DRY_RUN=true -- "${RR_ARGS[@]}"
case "$_rr_out" in *"names no coupon"*"::hosting:: registry_plan=free"*) ok "a dry run WITHOUT a coupon says it registers on free, and why" ;; *) bad "no-coupon dry run says free" "said: ${_rr_out}" ;; esac
rr_done

_cp_reg="$(mktemp -d)"; _cp_kv="$(mktemp -d)"; printf closed > "$_cp_reg/mode"; : > "$_cp_reg/keys"; : > "$_cp_reg/log"
printf 'mwr_coupon-NEVER-PRINTED' > "$_cp_reg/bootstrap"; printf dedicated > "$_cp_reg/bootstrap_plan"
_cp_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_cp_reg" HOSTING_RRAZ_STATE="$_cp_kv" \
  HOSTING_RRAZ_VALUES="fabrikam-PluginCatalog-Coupon=mwr_coupon-NEVER-PRINTED" HOSTING_RRAZ_TAGS="fabrikam-PluginCatalog-Coupon=dedicated" \
  hosting-registry-register "${RR_ARGS[@]}" --bootstrap-secret fabrikam-PluginCatalog-Coupon 2>&1)"; _cp_rc=$?
[ "$_cp_rc" -eq 0 ] && ok "a coupon registers the instance" || bad "coupon registers" "exited ${_cp_rc}: ${_cp_out}"
case "$_cp_out" in *"::hosting:: registry_plan=dedicated"*) ok "…on the coupon's plan from the beginning (registry_plan=dedicated)" ;; *) bad "registered on the coupon's plan" "said: ${_cp_out}" ;; esac
case "$_cp_out" in *registry_plan_mismatch*) bad "…with no plan mismatch" "said: ${_cp_out}" ;; *) ok "…with no plan mismatch" ;; esac
rm -rf "$_cp_reg" "$_cp_kv"

# The registry's answer is what licenses: a coupon tagged one plan that registers on another is SAID.
_cp_reg="$(mktemp -d)"; _cp_kv="$(mktemp -d)"; printf closed > "$_cp_reg/mode"; : > "$_cp_reg/keys"; : > "$_cp_reg/log"
printf 'mwr_coupon-NEVER-PRINTED' > "$_cp_reg/bootstrap"; printf pro > "$_cp_reg/bootstrap_plan"
_cp_out="$(env PATH="$RR_CURL:$RR_AZ:$PATH" HOSTING_REG_STATE="$_cp_reg" HOSTING_RRAZ_STATE="$_cp_kv" \
  HOSTING_RRAZ_VALUES="fabrikam-PluginCatalog-Coupon=mwr_coupon-NEVER-PRINTED" HOSTING_RRAZ_TAGS="fabrikam-PluginCatalog-Coupon=dedicated" \
  hosting-registry-register "${RR_ARGS[@]}" --bootstrap-secret fabrikam-PluginCatalog-Coupon 2>&1)"; _cp_rc=$?
[ "$_cp_rc" -eq 0 ] && ok "a plan mismatch after registration does not strand the issued key" || bad "mismatch keeps the key" "exited ${_cp_rc}: ${_cp_out}"
case "$_cp_out" in *"::hosting:: registry_plan_mismatch=dedicated->pro"*) ok "…and is reported as registry_plan_mismatch" ;; *) bad "mismatch fact" "said: ${_cp_out}" ;; esac
rm -rf "$_cp_reg" "$_cp_kv"
unset _cp_out _cp_rc _cp_reg _cp_kv

echo "── hosting-registry-coupon: a coupon minted into the vault, never shown, refused for an unknown plan ──"
RC_CURL="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/registry-coupon" && pwd)"
rc() {  # rc <mode> <vault values> [env…] -- <args…>
  local mode="$1" values="$2"; shift 2
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _rc_reg="$(mktemp -d)"; _rc_kv="$(mktemp -d)"
  printf '%s' "$mode" > "$_rc_reg/mode"; printf 'mint-credential-NEVER-PRINTED' > "$_rc_reg/secret"; printf 'free pro dedicated' > "$_rc_reg/ladder"; : > "$_rc_reg/log"
  _rc_out="$(env "${envs[@]}" PATH="$RC_CURL:$RR_AZ:$PATH" HOSTING_COUPON_STATE="$_rc_reg" HOSTING_RRAZ_STATE="$_rc_kv" HOSTING_RRAZ_VALUES="$values" \
    hosting-registry-coupon "$@" 2>&1)"; _rc_rc=$?
  _rc_reglog="$(cat "$_rc_reg/log" 2>/dev/null || true)"; _rc_azlog="$(cat "$_rc_kv/az.log" 2>/dev/null || true)"
}
rc_done() { rm -rf "$_rc_reg" "$_rc_kv"; }
RC_CRED="registry-Coupon-MintSecret=mint-credential-NEVER-PRINTED"
RC_ARGS=(--registry-url https://registry.test --vault kv-example --object fabrikam-PluginCatalog-Coupon --tier dedicated --description "fabrikam ramp-up" --mint-secret registry-Coupon-MintSecret)

rc normal "$RC_CRED" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -eq 0 ] && ok "coupon: an ABSENT object is minted at the registry" || bad "coupon minted" "exited ${_rc_rc}: ${_rc_out}"
case "$_rc_reglog" in *"MINT tier=dedicated uses=1 days=30 cred=ok url=https://registry.test/api/instances/coupons"*) ok "…single-use and expiring by default (1 use, 30 days), with the mint credential" ;; *) bad "mint request" "registry saw: ${_rc_reglog}" ;; esac
[ "$(cat "$_rc_kv/set.fabrikam-PluginCatalog-Coupon" 2>/dev/null)" = "mwr_fake-coupon-NEVER-PRINTED-dedicated" ] && ok "…the coupon is stored under the object, byte-for-byte" || bad "coupon stored" "vault got: $(cat "$_rc_kv/set.fabrikam-PluginCatalog-Coupon" 2>/dev/null)"
[ "$(cat "$_rc_kv/tag.fabrikam-PluginCatalog-Coupon" 2>/dev/null)" = "dedicated" ] && ok "…tagged mw-plan=dedicated (what the register step's dry run reads)" || bad "plan tag" "az saw: ${_rc_azlog}"
case "$_rc_azlog" in *"--file "*"mw-source=coupon"*) ok "…through --file, tagged mw-source=coupon" ;; *) bad "stored through --file" "az saw: ${_rc_azlog}" ;; esac
case "${_rc_out}${_rc_azlog}" in *NEVER-PRINTED*|*mwr_*) bad "coupon: neither the coupon nor the mint credential is printed or put on an argv" "seen: ${_rc_out} ${_rc_azlog}" ;; *) ok "coupon: neither the coupon nor the mint credential is printed or put on an argv" ;; esac
case "$_rc_out" in *"::hosting:: registry_coupon=minted"*"::hosting:: registry_coupon_plan=dedicated"*) ok "…reported as minted, with its plan" ;; *) bad "minted facts" "said: ${_rc_out}" ;; esac
rc_done

rc normal "$RC_CRED fabrikam-PluginCatalog-Coupon=mwr_held-NEVER-PRINTED" HOSTING_RRAZ_TAGS="fabrikam-PluginCatalog-Coupon=dedicated" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -eq 0 ] && ok "coupon: a PRESENT object is kept" || bad "present coupon kept" "exited ${_rc_rc}: ${_rc_out}"
case "$_rc_reglog" in *MINT*) bad "…and NEVER re-minted (a second live coupon nobody holds)" "registry saw: ${_rc_reglog}" ;; *) ok "…and NEVER re-minted (a second live coupon nobody holds)" ;; esac
case "$_rc_out" in *"::hosting:: registry_coupon=kept"*"registry_coupon_plan=dedicated"*) ok "…reported as kept, with the plan it carries" ;; *) bad "kept facts" "said: ${_rc_out}" ;; esac
rc_done

# A present object tagged for ANOTHER plan is refused, never kept: it would register the instance on
# that plan while the approval named this one.
rc normal "$RC_CRED fabrikam-PluginCatalog-Coupon=mwr_held-NEVER-PRINTED" HOSTING_RRAZ_TAGS="fabrikam-PluginCatalog-Coupon=pro" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -ne 0 ] && ok "coupon: a PRESENT object for another plan is REFUSED" || bad "other-plan coupon refused" "exited 0: ${_rc_out}"
case "$_rc_out" in *"plan 'pro', not the approved 'dedicated'"*"Revoke"*) ok "…naming both plans and the revoke-and-replace path" ;; *) bad "other-plan message" "said: ${_rc_out}" ;; esac
case "$_rc_reglog" in *MINT*) bad "…and nothing is minted" "registry saw: ${_rc_reglog}" ;; *) ok "…and nothing is minted" ;; esac
case "$_rc_out" in *"registry_coupon=kept"*) bad "…and it is never reported as kept" "said: ${_rc_out}" ;; *) ok "…and it is never reported as kept" ;; esac
rc_done

rc normal "$RC_CRED fabrikam-PluginCatalog-Coupon=mwr_held-NEVER-PRINTED" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -eq 0 ] && ok "coupon: a PRESENT untagged object (a coupon pasted by hand) is kept" || bad "untagged coupon kept" "exited ${_rc_rc}: ${_rc_out}"
rc_done

rc normal "$RC_CRED" -- "${RC_ARGS[@]/dedicated/platinum}"
[ "$_rc_rc" -ne 0 ] && ok "coupon: a plan the registry's ladder does not know is REFUSED" || bad "unknown plan refused" "exited 0: ${_rc_out}"
case "$_rc_out" in *"not on this registry's tier ladder"*"Nothing was minted"*) ok "…naming the ladder" ;; *) bad "unknown plan message" "said: ${_rc_out}" ;; esac
[ ! -f "$_rc_kv/set.fabrikam-PluginCatalog-Coupon" ] && ok "…and nothing is written" || bad "unknown plan writes nothing" "it wrote"
rc_done

rc normal "registry-Coupon-MintSecret=wrong-credential" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -ne 0 ] && ok "coupon: a mint credential the registry rejects is a refusal" || bad "wrong credential refused" "exited 0"
case "$_rc_out" in *"is not the registry's PluginCatalog:Coupons:MintSecret"*) ok "…naming the registry's key" ;; *) bad "wrong credential message" "said: ${_rc_out}" ;; esac
rc_done

rc absent "$RC_CRED" -- "${RC_ARGS[@]}"
[ "$_rc_rc" -ne 0 ] && ok "coupon: a registry without a mint (404) refuses" || bad "404 refused" "exited 0"
case "$_rc_out" in *"configures no PluginCatalog:Coupons:MintSecret"*"Registration keys"*) ok "…naming the config key and the hand path" ;; *) bad "404 message" "said: ${_rc_out}" ;; esac
rc_done

rc normal "$RC_CRED" HOSTING_RRAZ_LIST_FAIL=1 -- "${RC_ARGS[@]}"
[ "$_rc_rc" -ne 0 ] && ok "coupon: a REFUSED vault listing is a refusal, never 'absent'" || bad "list refused" "exited 0"
case "$_rc_reglog" in *MINT*) bad "…and nothing is minted" "registry saw: ${_rc_reglog}" ;; *) ok "…and nothing is minted" ;; esac
rc_done

rc normal "$RC_CRED" HOSTING_DRY_RUN=true -- "${RC_ARGS[@]}" --max-usages 2 --expires-days 14
[ "$_rc_rc" -eq 0 ] && ok "a dry-run coupon succeeds" || bad "coupon dry run" "exited ${_rc_rc}: ${_rc_out}"
case "$_rc_reglog$_rc_azlog" in *MINT*|*"--query value"*|*"secret set"*) bad "…reads no credential, mints nothing, writes nothing" "saw: ${_rc_reglog} ${_rc_azlog}" ;; *) ok "…reads no credential, mints nothing, writes nothing" ;; esac
case "$_rc_out" in *"plan 'dedicated' (2 use(s), expires in 14 day(s))"*"::hosting:: registry_coupon=dry-run"*) ok "…and states what it would mint" ;; *) bad "coupon dry-run text" "said: ${_rc_out}" ;; esac
rc_done

refuses_hard "coupon refuses a tier that is not a plan id" "is not a plan id" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier 'Pro;id' --description d --mint-secret m
refuses_hard "coupon refuses an expiry beyond 90 days" "must be 1–90" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier pro --description d --mint-secret m --expires-days 365
refuses_hard "coupon refuses more than 10 uses" "must be 1–10" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier pro --description d --mint-secret m --max-usages 11
refuses_hard "coupon refuses a description with a metacharacter" "must be plain words" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier pro --description 'x$(id)' --mint-secret m
refuses_hard "coupon needs --mint-secret" "missing required flag --mint-secret" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier pro --description d
refuses_hard "coupon: a flag given LAST with no value refuses, never spins" "missing required flag --mint-secret" hosting-registry-coupon --registry-url https://r.test --vault V --object o --tier pro --description d --mint-secret
unset _rc_out _rc_rc _rc_reglog _rc_azlog _rc_reg _rc_kv

echo "── hosting-kv-copy: a fleet-shared object materialised under the prefix, never shown ──"
# MeshWeaver.Plugins#1723 — a credential several instances hold (the fleet GitHub App's PEM) has to
# exist under EACH holder's prefix, because hosting-kv-purge deletes by prefix on teardown and a
# cross-prefix mapping would let the first teardown take the shared object with it. The copy was a
# hand step; now the record states `copyFrom` and the Provision runs this. The stub records every
# argv and answers the vault from a state, so the decisions — copy only when ABSENT, keep when
# present (drift reported, never rewritten), never print — are asserted here.
KVC_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-copy" && pwd)"
kvc() {  # kvc [env…] -- <args…>
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _kvc_state="$(mktemp -d)"
  _kvc_out="$(env "${envs[@]}" PATH="$KVC_STUBS:$PATH" HOSTING_KVC_STATE="$_kvc_state" hosting-kv-copy "$@" 2>&1)"; _kvc_rc=$?
  _kvc_log="$(cat "$_kvc_state/az.log" 2>/dev/null || true)"
}
KVC_PEM="-----BEGIN-FAKE-PEM-NEVER-PRINTED-----"

# A REFUSED listing is a refusal, never "absent": nothing is copied over a target that may exist.
kvc HOSTING_KVC_LIST_FAIL=1 HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM}" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -ne 0 ] && ok "kv-copy: a vault that refuses the LISTING is a refusal, never 'absent'" || bad "kv-copy list refused" "exited 0: ${_kvc_out}"
case "$_kvc_out" in *"could not LIST vault kv-example"*) ok "…naming the refused listing" ;; *) bad "kv-copy list message" "said: ${_kvc_out}" ;; esac
case "$_kvc_log" in *"secret set"*) bad "…and copies nothing" "az saw: ${_kvc_log}" ;; *) ok "…and copies nothing" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM}" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -eq 0 ] && ok "kv-copy materialises an ABSENT target from its source" || bad "kv-copy copies an absent target" "exited ${_kvc_rc}: ${_kvc_out}"
[ "$(cat "$_kvc_state/set.build-GitHub-App-PrivateKey" 2>/dev/null)" = "$KVC_PEM" ] && ok "…byte-for-byte" || bad "the copy is byte-identical" "wrote: $(cat "$_kvc_state/set.build-GitHub-App-PrivateKey" 2>/dev/null)"
case "$_kvc_out" in *NEVER-PRINTED*) bad "kv-copy never prints the value" "it did: ${_kvc_out}" ;; *) ok "kv-copy never prints the value" ;; esac
case "$_kvc_log" in *NEVER-PRINTED*) bad "…and never puts it on an az command line" "az saw: ${_kvc_log}" ;; *) ok "…and never puts it on an az command line" ;; esac
case "$_kvc_out" in *"::hosting:: kv_copy_created=1"*"::hosting:: kv_copy_kept=0"*"::hosting:: kv_copy_drift=0"*) ok "the run reports created=1 kept=0 drift=0" ;; *) bad "kv-copy facts" "said: ${_kvc_out}" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM} build-GitHub-App-PrivateKey=${KVC_PEM}" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -eq 0 ] && ok "an EXISTING, matching target is kept (a re-provision is idempotent)" || bad "existing target kept" "exited ${_kvc_rc}: ${_kvc_out}"
case "$_kvc_log" in *"secret set"*) bad "a kept target is never rewritten" "az saw: ${_kvc_log}" ;; *) ok "a kept target is never rewritten" ;; esac
case "$_kvc_out" in *"kv_copy_created=0"*"kv_copy_kept=1"*"kv_copy_drift=0"*) ok "…reported as kept, no drift" ;; *) bad "kept facts" "said: ${_kvc_out}" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM} build-GitHub-App-PrivateKey=rotated-elsewhere-NEVER-PRINTED" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -eq 0 ] && ok "a target that DIFFERS from its source is still kept — drift is a fact, not a failure" || bad "differing target kept" "exited ${_kvc_rc}: ${_kvc_out}"
case "$_kvc_log" in *"secret set"*) bad "…and is not rewritten" "az saw: ${_kvc_log}" ;; *) ok "…and is not rewritten" ;; esac
case "$_kvc_out" in *"kv_copy_drift=1"*) ok "…and the drift is reported (kv_copy_drift=1)" ;; *) bad "drift reported" "said: ${_kvc_out}" ;; esac
case "$_kvc_out" in *NEVER-PRINTED*) bad "…without printing either value" "it did: ${_kvc_out}" ;; *) ok "…without printing either value" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="a=1 b=2" -- --vault kv-example --copy x=a --copy y=b
[ "$_kvc_rc" -eq 0 ] && ok "several --copy pairs run in one step" || bad "several pairs" "exited ${_kvc_rc}: ${_kvc_out}"
case "$_kvc_out" in *"kv_copy_created=2"*) ok "…each counted" ;; *) bad "count of two" "said: ${_kvc_out}" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -ne 0 ] && ok "an unreadable source refuses" || bad "unreadable source refuses" "exited 0: ${_kvc_out}"
case "$_kvc_out" in *"could not read memexsystemorph-GitHub-App-PrivateKey"*"re-issue the credential at its source"*"as build-GitHub-App-PrivateKey"*) ok "…naming the source and the write-only GUI path" ;; *) bad "names the hand command" "said: ${_kvc_out}" ;; esac
rm -rf "$_kvc_state"

kvc HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM}" HOSTING_KVC_SET_FAIL=1 -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -ne 0 ] && ok "a vault that refuses the write fails the step" || bad "refused write fails" "exited 0: ${_kvc_out}"
case "$_kvc_out" in *NEVER-PRINTED*) bad "…without printing the value on the failure path" "it did: ${_kvc_out}" ;; *) ok "…without printing the value on the failure path" ;; esac
rm -rf "$_kvc_state"

refuses_hard "kv-copy needs --vault"                    "missing required flag --vault" hosting-kv-copy --copy a=b
refuses_hard "kv-copy needs at least one --copy"        "missing required flag --copy"  hosting-kv-copy --vault V
refuses_hard "kv-copy refuses a pair without '='"       "is not <target>=<source>"      hosting-kv-copy --vault V --copy ab
refuses_hard "kv-copy refuses copying an object onto itself" "onto itself"              hosting-kv-copy --vault V --copy a=a
refuses_hard "kv-copy refuses a target with a metacharacter" "is not a plain name"      hosting-kv-copy --vault V --copy 'a;id=b'
refuses_hard "kv-copy refuses a source with a backtick"      "is not a plain name"      hosting-kv-copy --vault V --copy 'a=b`id`'
refuses_hard "kv-copy rejects unknown flags"            "unknown argument"              hosting-kv-copy --vault V --copy a=b --nope 1

kvc HOSTING_DRY_RUN=true HOSTING_KVC_VALUES="memexsystemorph-GitHub-App-PrivateKey=${KVC_PEM}" -- --vault kv-example --copy build-GitHub-App-PrivateKey=memexsystemorph-GitHub-App-PrivateKey
[ "$_kvc_rc" -eq 0 ] && ok "a dry-run kv-copy succeeds" || bad "dry-run kv-copy" "exited ${_kvc_rc}: ${_kvc_out}"
case "$_kvc_log" in *"--query value"*|*"secret set"*) bad "a dry run reads no value and writes nothing" "az saw: ${_kvc_log}" ;; *) ok "a dry run reads no value and writes nothing" ;; esac
case "$_kvc_out" in *"kv_copy_created=1"*) ok "…and says what it would copy" ;; *) bad "dry run would-copy" "said: ${_kvc_out}" ;; esac
rm -rf "$_kvc_state"
unset _kvc_out _kvc_rc _kvc_log _kvc_state

echo "── hosting-signin-app: the client secret is kept, added never rotated, never shown ──"
# MeshWeaver.Plugins#1719 — runbook step 1 registered the Entra app and minted its secret by hand.
# The stub answers Graph and the vault from a state and — like the real az — prints a minted
# secret on STDERR too, so the no-leak arm proves the script discards it. 🚨 The stub is FIRST on
# PATH for every case: a laptop with a real, logged-in az would otherwise read a real vault.
SA_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/signin-app" && pwd)"
sa() {  # sa [env…] -- <args…>
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _sa_state="$(mktemp -d)"
  _sa_out="$(env "${envs[@]}" PATH="$SA_STUBS:$PATH" HOSTING_SA_STATE="$_sa_state" hosting-signin-app "$@" 2>&1)"; _sa_rc=$?
  _sa_log="$(cat "$_sa_state/az.log" 2>/dev/null || true)"
}
SA_ARGS=(--name acme --host acme.meshweaver.cloud --vault kv-example --object acme-Authentication-Microsoft-ClientSecret)
SA_ID=0e5a1d2c-0000-4000-8000-00000000a0a1

# A REFUSED listing is a refusal, never "absent": no credential is minted, nothing is written.
sa HOSTING_SA_LIST_FAIL=1 -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -ne 0 ] && ok "signin-app: a vault that refuses the LISTING is a refusal, never 'absent'" || bad "signin-app list refused" "exited 0: ${_sa_out}"
case "$_sa_out" in *"could not LIST vault kv-example"*) ok "…naming the refused listing" ;; *) bad "signin-app list message" "said: ${_sa_out}" ;; esac
case "$_sa_log" in *"credential reset"*|*"secret set"*) bad "…and mints and writes nothing" "az saw: ${_sa_log}" ;; *) ok "…and mints and writes nothing" ;; esac
rm -rf "$_sa_state"

# Present + app readable + redirect on it → kept, verified.
sa HOSTING_SA_EXISTING=acme-Authentication-Microsoft-ClientSecret -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -eq 0 ] && ok "a PRESENT client secret is kept and the app verified" || bad "present + verified" "exited ${_sa_rc}: ${_sa_out}"
case "$_sa_log" in *"credential reset"*|*"secret set"*) bad "…nothing minted, nothing written" "az saw: ${_sa_log}" ;; *) ok "…nothing minted, nothing written" ;; esac
case "$_sa_out" in *"::hosting:: signin_secret=kept"*"::hosting:: signin_app_verify=true"*) ok "…reported kept + verify=true" ;; *) bad "kept facts" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"

# Present, app unreadable (no Graph right) → kept, verify UNKNOWN, not red, hand command named.
sa HOSTING_SA_EXISTING=acme-Authentication-Microsoft-ClientSecret HOSTING_SA_GRAPH_DENIED=1 -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -eq 0 ] && ok "an identity without Graph read keeps the secret and does NOT fail the provision" || bad "no Graph read is not red" "exited ${_sa_rc}: ${_sa_out}"
case "$_sa_out" in *"::hosting:: signin_app_verify=unknown"*"az ad app show --id ${SA_ID} --query web.redirectUris"*|*"az ad app show --id ${SA_ID} --query web.redirectUris"*"::hosting:: signin_app_verify=unknown"*) ok "…reports verify=unknown and the hand command" ;; *) bad "unknown verify" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"

# Present, app readable, redirect MISSING → RED naming az ad app update.
sa HOSTING_SA_EXISTING=acme-Authentication-Microsoft-ClientSecret HOSTING_SA_REDIRECTS="https://other.example.test/signin-microsoft" -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -ne 0 ] && ok "a readable app WITHOUT the redirect URI is a failed step (AADSTS50011 otherwise)" || bad "missing redirect fails" "exited 0: ${_sa_out}"
case "$_sa_out" in *"az ad app update --id ${SA_ID} --web-redirect-uris https://acme.meshweaver.cloud/signin-microsoft"*) ok "…naming the exact hand command" ;; *) bad "names az ad app update" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"

# Present, no client id on the record → kept, verify skipped.
sa HOSTING_SA_EXISTING=acme-Authentication-Microsoft-ClientSecret -- "${SA_ARGS[@]}"
[ "$_sa_rc" -eq 0 ] && ok "present with no client id on the record is kept (verify skipped)" || bad "present no id" "exited ${_sa_rc}: ${_sa_out}"
case "$_sa_out" in *"signin_app_verify=skipped"*) ok "…and says so" ;; *) bad "skipped fact" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"

# Absent + client id → a credential is ADDED (--append), stored through --file, never printed.
sa -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -eq 0 ] && ok "an ABSENT secret with a named app gets a credential added" || bad "absent + id mints" "exited ${_sa_rc}: ${_sa_out}"
case "$_sa_log" in *"ad app credential reset --id ${SA_ID} --append --display-name acme --years 1"*) ok "…with --append: nothing existing is rotated" ;; *) bad "append" "az saw: ${_sa_log}" ;; esac
[ "$(cat "$_sa_state/set.acme-Authentication-Microsoft-ClientSecret" 2>/dev/null)" = "fake-client-secret-NEVER-PRINTED" ] && ok "…the secret is stored under the object, byte-for-byte, no trailing newline" || bad "secret stored" "vault got: '$(cat "$_sa_state/set.acme-Authentication-Microsoft-ClientSecret" 2>/dev/null)'"
case "$_sa_out" in *NEVER-PRINTED*) bad "signin-app never prints the secret (az's stderr echo is discarded)" "it did: ${_sa_out}" ;; *) ok "signin-app never prints the secret (az's stderr echo is discarded)" ;; esac
case "$_sa_log" in *NEVER-PRINTED*) bad "…and never puts it on an az command line" "az saw: ${_sa_log}" ;; *) ok "…and never puts it on an az command line" ;; esac
case "$_sa_out" in *"::hosting:: signin_secret=created"*"::hosting:: signin_secret_expires=2027-09-12T00:00:00Z"*"::hosting:: signin_app_verify=true"*) ok "…reported created + expiry + verified" ;; *) bad "created facts" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"

# Absent + client id, Graph denied → RED with the exact hand commands; nothing written.
sa HOSTING_SA_GRAPH_DENIED=1 -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -ne 0 ] && ok "without Application.ReadWrite.OwnedBy the mint is a RED step" || bad "denied mint is red" "exited 0: ${_sa_out}"
case "$_sa_out" in *"Application.ReadWrite.OwnedBy"*"az ad app credential reset --id ${SA_ID} --append --display-name acme --years 1 --query password -o tsv > <file> 2>/dev/null; then paste it"*"as acme-Authentication-Microsoft-ClientSecret"*) ok "…naming the right, the Entra command and the write-only GUI path" ;; *) bad "denied message" "said: ${_sa_out}" ;; esac
[ ! -f "$_sa_state/set.acme-Authentication-Microsoft-ClientSecret" ] && ok "…and writes nothing" || bad "denied writes nothing" "it wrote"
rm -rf "$_sa_state"

# Absent + NO client id → RED: registering the app is the hand step, with the runbook's commands.
sa -- "${SA_ARGS[@]}"
[ "$_sa_rc" -ne 0 ] && ok "absent secret and no app on the record is a RED step — registering the app is not automated" || bad "no app is red" "exited 0: ${_sa_out}"
case "$_sa_out" in *"az ad app create --display-name \"acme Portal (acme.meshweaver.cloud)\" --sign-in-audience AzureADMultipleOrgs --web-redirect-uris \"https://acme.meshweaver.cloud/signin-microsoft\""*"set signIn.microsoftClientId"*) ok "…naming the runbook's exact commands and the record field to set" ;; *) bad "register-by-hand message" "said: ${_sa_out}" ;; esac
case "$_sa_log" in *"ad app"*) bad "…without calling Graph" "az saw: ${_sa_log}" ;; *) ok "…without calling Graph" ;; esac
rm -rf "$_sa_state"

# Vault refuses the write after the mint → RED, names the credential to remove, no secret printed.
sa HOSTING_SA_SET_FAIL=1 -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -ne 0 ] && ok "a vault that refuses the write fails the step" || bad "set fail" "exited 0"
case "$_sa_out" in *NEVER-PRINTED*) bad "…without printing the secret on the failure path" "it did: ${_sa_out}" ;; *) ok "…without printing the secret on the failure path" ;; esac
rm -rf "$_sa_state"

refuses_hard "signin-app needs --host"                 "missing required flag --host"   hosting-signin-app --name a --vault V --object o
refuses_hard "signin-app needs --object"               "missing required flag --object" hosting-signin-app --name a --host a.test --vault V
refuses_hard "signin-app refuses a host with a space"  "is not a hostname"              hosting-signin-app --name a --host 'a.test x' --vault V --object o
refuses_hard "signin-app refuses a client id that is not a GUID" "is not an Entra application"  hosting-signin-app --name a --host a.test --vault V --object o --client-id 'x;id'
refuses_hard "signin-app refuses a name with a metacharacter" "is not a plain name"     hosting-signin-app --name 'a`id`' --host a.test --vault V --object o
refuses_hard "signin-app rejects unknown flags"        "unknown argument"               hosting-signin-app --name a --host a.test --vault V --object o --nope 1

# Dry runs: present → kept + verify dry-run; absent + id → would-create; neither Graph nor vault written.
sa HOSTING_DRY_RUN=true HOSTING_SA_EXISTING=acme-Authentication-Microsoft-ClientSecret -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -eq 0 ] && ok "a dry run over a present secret succeeds" || bad "dry present" "exited ${_sa_rc}"
case "$_sa_out" in *"signin_secret=kept"*"signin_app_verify=dry-run"*) ok "…reports kept + verify=dry-run" ;; *) bad "dry present facts" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"
sa HOSTING_DRY_RUN=true -- "${SA_ARGS[@]}" --client-id $SA_ID
[ "$_sa_rc" -eq 0 ] && ok "a dry run over an absent secret succeeds" || bad "dry absent" "exited ${_sa_rc}: ${_sa_out}"
case "$_sa_log" in *"ad app"*|*"secret set"*) bad "…and touches neither Graph nor the vault" "az saw: ${_sa_log}" ;; *) ok "…and touches neither Graph nor the vault" ;; esac
case "$_sa_out" in *"signin_secret=would-create"*) ok "…reporting would-create" ;; *) bad "would-create" "said: ${_sa_out}" ;; esac
rm -rf "$_sa_state"
unset _sa_out _sa_rc _sa_log _sa_state
echo "── hosting-signin-redirect: the shared throwaway sign-in app gains and loses one host's URI ──"
# MeshWeaver.Plugins#4336 — a throwaway instance signs in through the fleet's ONE shared app; Entra
# has no wildcard redirect URI, so Provision adds https://<host>/signin-microsoft and Teardown
# removes it (and the credential Provision added under the deployment id). The stub keeps the app's
# URIs in a mutable state, so every read-back reads what the PATCH wrote. 🚨 Stub FIRST on PATH.
SR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/signin-redirect" && pwd)"
sr() {  # sr [env…] -- <args…>
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _sr_state="$(mktemp -d)"
  _sr_out="$(env "${envs[@]}" PATH="$SR_STUBS:$PATH" HOSTING_SR_STATE="$_sr_state" hosting-signin-redirect "$@" 2>&1)"; _sr_rc=$?
  _sr_log="$(cat "$_sr_state/az.log" 2>/dev/null || true)"
  _sr_uris="$(cat "$_sr_state/uris.json" 2>/dev/null || true)"
}
SR_ID=0e5a1d2c-0000-4000-8000-00000000a0a2
SR_OTHER="https://other.example.test/signin-microsoft"
SR_MINE="https://acme.meshweaver.cloud/signin-microsoft"

# add, absent → PATCHed with BOTH URIs, read back, reported added.
sr -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && ok "signin-redirect add: an absent URI is added" || bad "add absent" "exited ${_sr_rc}: ${_sr_out}"
[ "$_sr_uris" = "[\"${SR_OTHER}\",\"${SR_MINE}\"]" ] && ok "…appended, every other instance's URI kept" || bad "add keeps others" "app now lists: ${_sr_uris}"
case "$_sr_out" in *"::hosting:: signin_redirect=added"*) ok "…reported added" ;; *) bad "added fact" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# add, present → kept, no PATCH.
sr HOSTING_SR_URIS="[\"${SR_MINE}\"]" -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && ok "add over a present URI succeeds (idempotent)" || bad "add present" "exited ${_sr_rc}: ${_sr_out}"
case "$_sr_log" in *"rest --method PATCH"*) bad "…without writing" "az saw: ${_sr_log}" ;; *) ok "…without writing" ;; esac
case "$_sr_out" in *"::hosting:: signin_redirect=kept"*) ok "…reported kept" ;; *) bad "kept fact" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# 🚨 an UNTAGGED app is not the shared app → refused before any write.
sr HOSTING_SR_TAGS='[]' -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -ne 0 ] && ok "an app WITHOUT the shared-app tag is refused" || bad "untagged refused" "exited 0: ${_sr_out}"
case "$_sr_out" in *"does not carry the tag 'meshweaver-shared-throwaway-signin'"*) ok "…naming the tag" ;; *) bad "untagged message" "said: ${_sr_out}" ;; esac
case "$_sr_log" in *"rest --method PATCH"*) bad "…and writes nothing" "az saw: ${_sr_log}" ;; *) ok "…and writes nothing" ;; esac
rm -rf "$_sr_state"
# negative control for the tag check: the tag among others passes.
sr HOSTING_SR_TAGS='["x","meshweaver-shared-throwaway-signin"]' -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && ok "…while the tag among other tags is accepted (negative control)" || bad "tag among others" "exited ${_sr_rc}: ${_sr_out}"
rm -rf "$_sr_state"

# 🚨 the redirect-URI limit: 256 for a work-or-school app → refused, nothing dropped.
sr HOSTING_SR_URIS="$(jq -cn '[range(256) | "https://t\(.).example.test/signin-microsoft"]')" -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -ne 0 ] && ok "an app at 256 redirect URIs refuses the 257th" || bad "limit refused" "exited 0: ${_sr_out}"
case "$_sr_out" in *"already carries 256 redirect URIs"*"limit for its audience (AzureADMyOrg) is 256"*) ok "…naming the count and the limit" ;; *) bad "limit message" "said: ${_sr_out}" ;; esac
case "$_sr_log" in *"rest --method PATCH"*) bad "…and drops nobody's URI to make room" "az saw: ${_sr_log}" ;; *) ok "…and drops nobody's URI to make room" ;; esac
rm -rf "$_sr_state"
# negative control: 255 leaves room for one more.
sr HOSTING_SR_URIS="$(jq -cn '[range(255) | "https://t\(.).example.test/signin-microsoft"]')" -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && ok "…while 255 leaves room for the 256th (negative control)" || bad "255 has room" "exited ${_sr_rc}: ${_sr_out}"
[ "$(jq 'length' <<<"$_sr_uris")" = "256" ] && ok "…and the app then lists 256" || bad "256 after add" "app lists $(jq 'length' <<<"$_sr_uris")"
rm -rf "$_sr_state"
# an app that also takes personal accounts is held to 100.
sr HOSTING_SR_AUDIENCE=AzureADandPersonalMicrosoftAccount HOSTING_SR_URIS="$(jq -cn '[range(100) | "https://t\(.).example.test/signin-microsoft"]')" -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -ne 0 ] && ok "an app that also takes personal accounts is held to 100" || bad "personal limit" "exited 0: ${_sr_out}"
case "$_sr_out" in *"is 100"*) ok "…naming 100" ;; *) bad "personal limit message" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# a PATCH that changed nothing is caught by the read-back → RED.
sr HOSTING_SR_PATCH_IGNORED=1 -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -ne 0 ] && ok "a write the read-back does not show is a failed step" || bad "read-back catches" "exited 0: ${_sr_out}"
case "$_sr_out" in *"not among its redirect URIs on read-back"*) ok "…naming the read-back" ;; *) bad "read-back message" "said: ${_sr_out}" ;; esac
case "$_sr_out" in *"signin_redirect=added"*) bad "…and never reports added" "said: ${_sr_out}" ;; *) ok "…and never reports added" ;; esac
rm -rf "$_sr_state"

# Graph denied → RED naming the right, nothing written.
sr HOSTING_SR_GRAPH_DENIED=1 -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -ne 0 ] && ok "an identity without the Graph right is a RED step" || bad "denied red" "exited 0"
case "$_sr_out" in *"Application.ReadWrite.OwnedBy"*"ownership"*) ok "…naming the right and the ownership" ;; *) bad "denied message" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# remove → the URI goes, others stay, read back; the deployment's credential goes, others stay.
sr HOSTING_SR_URIS="[\"${SR_OTHER}\",\"${SR_MINE}\"]" HOSTING_SR_CREDS=$'11111111-1111-1111-1111-111111111111 acme\n22222222-2222-2222-2222-222222222222 other' -- remove --client-id $SR_ID --host acme.meshweaver.cloud --credential acme
[ "$_sr_rc" -eq 0 ] && ok "signin-redirect remove: the URI and the instance's credential are removed" || bad "remove" "exited ${_sr_rc}: ${_sr_out}"
[ "$_sr_uris" = "[\"${SR_OTHER}\"]" ] && ok "…only this host's URI left the app" || bad "remove keeps others" "app now lists: ${_sr_uris}"
[ "$(cat "$_sr_state/creds")" = "22222222-2222-2222-2222-222222222222 other" ] && ok "…only the credential named for this deployment was deleted" || bad "credential scope" "creds now: $(cat "$_sr_state/creds")"
case "$_sr_out" in *"signin_redirect=removed"*"signin_credential=removed-1"*) ok "…reported removed + removed-1" ;; *) bad "remove facts" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# remove the LAST URI → the app is left with an empty list, not an error.
sr HOSTING_SR_URIS="[\"${SR_MINE}\"]" -- remove --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && [ "$_sr_uris" = "[]" ] && ok "removing the last URI leaves an empty list" || bad "remove last" "rc=${_sr_rc} uris=${_sr_uris}: ${_sr_out}"
rm -rf "$_sr_state"

# remove when already gone → nothing written, said so (a re-requested Teardown).
sr -- remove --client-id $SR_ID --host acme.meshweaver.cloud --credential acme
[ "$_sr_rc" -eq 0 ] && ok "remove over an absent URI and credential succeeds (re-requested Teardown)" || bad "remove absent" "exited ${_sr_rc}: ${_sr_out}"
case "$_sr_log" in *"rest --method PATCH"*|*"credential delete"*) bad "…and writes nothing" "az saw: ${_sr_log}" ;; *) ok "…and writes nothing" ;; esac
case "$_sr_out" in *"signin_redirect=absent"*"signin_credential=absent"*) ok "…reported absent + absent" ;; *) bad "absent facts" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

# dry runs read but never write.
sr HOSTING_DRY_RUN=true -- add --client-id $SR_ID --host acme.meshweaver.cloud
[ "$_sr_rc" -eq 0 ] && ok "a dry-run add succeeds" || bad "dry add" "exited ${_sr_rc}: ${_sr_out}"
case "$_sr_log" in *"rest --method PATCH"*) bad "…and writes nothing" "az saw: ${_sr_log}" ;; *) ok "…and writes nothing" ;; esac
case "$_sr_out" in *"signin_redirect=would-add"*) ok "…reporting would-add" ;; *) bad "would-add" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"
sr HOSTING_DRY_RUN=true HOSTING_SR_URIS="[\"${SR_MINE}\"]" HOSTING_SR_CREDS='11111111-1111-1111-1111-111111111111 acme' -- remove --client-id $SR_ID --host acme.meshweaver.cloud --credential acme
[ "$_sr_rc" -eq 0 ] && ok "a dry-run remove succeeds" || bad "dry remove" "exited ${_sr_rc}: ${_sr_out}"
case "$_sr_log" in *"rest --method PATCH"*|*"credential delete"*) bad "…and writes nothing" "az saw: ${_sr_log}" ;; *) ok "…and writes nothing" ;; esac
case "$_sr_out" in *"signin_redirect=would-remove"*"signin_credential=would-remove-1"*) ok "…reporting would-remove" ;; *) bad "would-remove" "said: ${_sr_out}" ;; esac
rm -rf "$_sr_state"

refuses_hard "signin-redirect needs a verb"                   "must be 'add' or 'remove'"      hosting-signin-redirect --client-id $SR_ID --host a.test
refuses_hard "signin-redirect needs --host"                   "missing required flag --host"   hosting-signin-redirect add --client-id $SR_ID
refuses_hard "signin-redirect needs --client-id"              "missing required flag --client-id" hosting-signin-redirect add --host a.test
refuses_hard "signin-redirect refuses a client id that is not a GUID" "is not an Entra application" hosting-signin-redirect add --client-id 'x;id' --host a.test
refuses_hard "signin-redirect refuses a host with a space"    "is not a hostname"              hosting-signin-redirect add --client-id $SR_ID --host 'a.test x'
refuses_hard "signin-redirect refuses --credential on add"    "applies to 'remove' only"       hosting-signin-redirect add --client-id $SR_ID --host a.test --credential acme
refuses_hard "signin-redirect refuses a credential with a metacharacter" "is not a plain name" hosting-signin-redirect remove --client-id $SR_ID --host a.test --credential "a'b"
refuses_hard "signin-redirect rejects unknown flags"          "unknown argument"               hosting-signin-redirect add --client-id $SR_ID --host a.test --nope 1
unset _sr_out _sr_rc _sr_log _sr_state _sr_uris
echo "── hosting-image-mirror: the pinned images reach the fleet registry, once, verified ──"
# MeshWeaver.Plugins#1722 — cr.meshweaver.cloud serves only what was pushed to it; a record pinning
# a tag it lacks sent a human to `crane copy` (runbook step 4). The crane stub keeps a two-registry
# world (ref → digest) and records logins BY HOST AND USER only; the az stub answers the publisher
# password and the ACR token with sentinels. Asserted: present → kept (never re-pushed); absent →
# copied and both digests compared; absent upstream → refused naming the fix; no credential in any
# output or argv; a dry run touches nothing.
IM_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/image-mirror" && pwd)"
im() {  # im "<images lines>" [env…] -- <args…>
  local images="$1"; shift
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _im_state="$(mktemp -d)"; printf '%b' "$images" > "$_im_state/images"
  _im_out="$(env "${envs[@]}" PATH="$IM_STUBS:$PATH" HOSTING_IM_STATE="$_im_state" hosting-image-mirror "$@" 2>&1)"; _im_rc=$?
  _im_log="$(cat "$_im_state/log" 2>/dev/null || true)"; _im_az="$(cat "$_im_state/az.log" 2>/dev/null || true)"
  _im_images="$(cat "$_im_state/images" 2>/dev/null || true)"
}
IM_ARGS=(--registry cr.meshweaver.cloud --repository memex-portal-ai --tag 3.0.0-ci.8411 --also memex-migration --source meshweaver.azurecr.io --vault kv-example --publisher-secret memexcloud-Registry-PublisherPassword --publisher publisher)
IM_SRC='meshweaver.azurecr.io/memex-portal-ai:3.0.0-ci.8411 sha256:f7e11bb9aaaa\nmeshweaver.azurecr.io/memex-migration:3.0.0-ci.8411 sha256:52ecc7cbbbbb\n'

# Both absent → both copied from ACR, digests equal, as the publisher.
im "$IM_SRC" -- "${IM_ARGS[@]}"
[ "$_im_rc" -eq 0 ] && ok "image-mirror copies BOTH images the fleet registry lacks" || bad "image-mirror copies both" "exited ${_im_rc}: ${_im_out}"
case "$_im_images" in *"cr.meshweaver.cloud/memex-portal-ai:3.0.0-ci.8411 sha256:f7e11bb9aaaa"*"cr.meshweaver.cloud/memex-migration:3.0.0-ci.8411 sha256:52ecc7cbbbbb"*) ok "…portal AND migration land at the source's digests (Memex#141: same tag)" ;; *) bad "both landed" "registry holds: ${_im_images}" ;; esac
case "$_im_log" in *"auth login cr.meshweaver.cloud -u publisher --password-stdin"*"auth login meshweaver.azurecr.io -u 00000000-0000-0000-0000-000000000000 --password-stdin"*) ok "…signed in to the fleet registry as the publisher and to ACR with the token, both on stdin" ;; *) bad "logins" "crane saw: ${_im_log}" ;; esac
case "${_im_out}${_im_log}${_im_az}" in *NEVER-PRINTED*) bad "image-mirror never prints the publisher password or the ACR token, nor puts either on argv" "seen in: ${_im_out} ${_im_log} ${_im_az}" ;; *) ok "image-mirror never prints the publisher password or the ACR token, nor puts either on argv" ;; esac
case "$_im_az" in *"acr login --name meshweaver --expose-token"*) ok "the ACR short name is derived from the source host" ;; *) bad "acr name" "az saw: ${_im_az}" ;; esac
case "$_im_out" in *"::hosting:: image_mirrored=2"*"::hosting:: image_present=0"*"::hosting:: image_drift=0"*"::hosting:: image_tag=3.0.0-ci.8411"*) ok "the run reports mirrored=2 present=0 drift=0 and the tag" ;; *) bad "mirror facts" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"

# Both present → kept, ACR never asked, nothing copied.
im "${IM_SRC}cr.meshweaver.cloud/memex-portal-ai:3.0.0-ci.8411 sha256:f7e11bb9aaaa\ncr.meshweaver.cloud/memex-migration:3.0.0-ci.8411 sha256:52ecc7cbbbbb\n" -- "${IM_ARGS[@]}"
[ "$_im_rc" -eq 0 ] && ok "images already in the fleet registry are kept (a re-provision copies nothing)" || bad "present kept" "exited ${_im_rc}: ${_im_out}"
case "$_im_log" in *" copy "*) bad "…nothing is re-pushed" "crane saw: ${_im_log}" ;; *) ok "…nothing is re-pushed" ;; esac
case "$_im_az" in *"acr login"*) bad "…and ACR is not even asked" "az saw: ${_im_az}" ;; *) ok "…and ACR is not even asked" ;; esac
case "$_im_out" in *"image_mirrored=0"*"image_present=2"*) ok "…reported as present=2" ;; *) bad "present facts" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"

# Portal present, migration absent → only the migration is copied; the present portal is compared
# with ACR and a differing digest is reported as drift, never re-pushed.
im "${IM_SRC}cr.meshweaver.cloud/memex-portal-ai:3.0.0-ci.8411 sha256:OLDOLDOLD\n" -- "${IM_ARGS[@]}"
[ "$_im_rc" -eq 0 ] && ok "a partial set copies only what is missing" || bad "partial" "exited ${_im_rc}: ${_im_out}"
case "$_im_log" in *"copy meshweaver.azurecr.io/memex-migration:3.0.0-ci.8411 cr.meshweaver.cloud/memex-migration:3.0.0-ci.8411"*) ok "…the migration is copied" ;; *) bad "migration copied" "crane saw: ${_im_log}" ;; esac
case "$_im_log" in *"copy meshweaver.azurecr.io/memex-portal-ai"*) bad "…the present portal is NOT re-pushed even though it differs" "crane saw: ${_im_log}" ;; *) ok "…the present portal is NOT re-pushed even though it differs" ;; esac
case "$_im_out" in *"image_mirrored=1"*"image_present=1"*"image_drift=1"*) ok "…and the difference is reported as drift=1" ;; *) bad "drift fact" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"

# Absent upstream too → refused naming the sealed-set fix; nothing copied.
im "" -- "${IM_ARGS[@]}"
[ "$_im_rc" -ne 0 ] && ok "a tag absent from ACR as well is a REFUSAL — no copy can put it anywhere" || bad "absent upstream refuses" "exited 0: ${_im_out}"
case "$_im_out" in *"does not exist"*"SEALED set"*) ok "…naming the fix: pin a sealed set's tag" ;; *) bad "names the fix" "said: ${_im_out}" ;; esac
case "$_im_log" in *" copy "*) bad "…and copies nothing" "crane saw: ${_im_log}" ;; *) ok "…and copies nothing" ;; esac
rm -rf "$_im_state"

# The identity cannot log in to ACR → refused naming AcrPull and the hand commands.
im "$IM_SRC" HOSTING_IM_ACR_DENIED=1 -- "${IM_ARGS[@]}"
[ "$_im_rc" -ne 0 ] && ok "no AcrPull on the source is a RED step" || bad "acr denied" "exited 0: ${_im_out}"
case "$_im_out" in *"AcrPull"*"crane copy meshweaver.azurecr.io/memex-portal-ai:3.0.0-ci.8411 cr.meshweaver.cloud/memex-portal-ai:3.0.0-ci.8411"*) ok "…naming the grant and the exact crane copy commands" ;; *) bad "acr message" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"

# The publisher password cannot be read → refused before anything.
im "$IM_SRC" HOSTING_IM_PUBLISHER_ABSENT=1 -- "${IM_ARGS[@]}"
[ "$_im_rc" -ne 0 ] && ok "an unreadable publisher password refuses" || bad "publisher absent" "exited 0"
case "$_im_log" in *"auth login"*) bad "…before any login" "crane saw: ${_im_log}" ;; *) ok "…before any login" ;; esac
rm -rf "$_im_state"

# The fleet registry rejects the publisher password → refused naming the bcrypt hash on the record.
im "$IM_SRC" HOSTING_IM_LOGIN_FAIL=cr.meshweaver.cloud -- "${IM_ARGS[@]}"
[ "$_im_rc" -ne 0 ] && ok "a publisher password the registry rejects refuses" || bad "login fail" "exited 0"
case "$_im_out" in *"publisherPasswordBcrypt"*) ok "…naming the record field it must match" ;; *) bad "bcrypt hint" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"

# A copy that does not land as the same digest is a failure, not a pass.
im "$IM_SRC" HOSTING_IM_COPY_FAIL=1 -- "${IM_ARGS[@]}"
[ "$_im_rc" -ne 0 ] && ok "a failed copy fails the step" || bad "copy fail" "exited 0"
rm -rf "$_im_state"

refuses_hard "image-mirror needs --registry"   "missing required flag --registry"   hosting-image-mirror --repository r --tag t --vault V --publisher-secret p
refuses_hard "image-mirror needs --tag"        "missing required flag --tag"        hosting-image-mirror --registry cr.test --repository r --vault V --publisher-secret p
refuses_hard "image-mirror needs --publisher-secret" "missing required flag --publisher-secret" hosting-image-mirror --registry cr.test --repository r --tag t --vault V
refuses_hard "image-mirror refuses a non-ACR source" "is not an Azure Container Registry host" hosting-image-mirror --registry cr.test --repository r --tag t --vault V --publisher-secret p --source ghcr.io
refuses_hard "image-mirror refuses a repository with a metacharacter" "is not a repository path" hosting-image-mirror --registry cr.test --repository 'r;id' --tag t --vault V --publisher-secret p
refuses_hard "image-mirror refuses a tag with a metacharacter" "is not a plain name" hosting-image-mirror --registry cr.test --repository r --tag 't`id`' --vault V --publisher-secret p
refuses_hard "image-mirror refuses registry == source" "nothing to mirror" hosting-image-mirror --registry meshweaver.azurecr.io --repository r --tag t --vault V --publisher-secret p
refuses_hard "image-mirror rejects unknown flags" "unknown argument" hosting-image-mirror --registry cr.test --repository r --tag t --vault V --publisher-secret p --nope 1

# Dry run: no vault, no login, no copy; says what it would do.
im "$IM_SRC" HOSTING_DRY_RUN=true -- "${IM_ARGS[@]}"
[ "$_im_rc" -eq 0 ] && ok "a dry-run image-mirror succeeds" || bad "dry run" "exited ${_im_rc}: ${_im_out}"
[ -z "$_im_log" ] && [ -z "$_im_az" ] && ok "…touching neither registry nor vault" || bad "dry run touches nothing" "crane: ${_im_log} az: ${_im_az}"
case "$_im_out" in *"::hosting:: image_mirror=dry-run"*) ok "…and reports dry-run" ;; *) bad "dry-run fact" "said: ${_im_out}" ;; esac
rm -rf "$_im_state"
unset _im_out _im_rc _im_log _im_az _im_images _im_state

echo
echo "── hosting-backup / restore / verify-restore: the admin password is read BY NAME (Memex#132) ──"
# The only environment a plan step has is a ConfigMap (the Job) or a workflow_dispatch input (the
# aks-ops lane) — plaintext by construction — so every database action failed at step 1 with
# "PGPASSWORD is empty or unset … supplied by Hosting:Operator:Environment", naming a channel that
# cannot carry a secret. The plan now passes the record's keyVault and the vault object's NAME, and
# hosting::pg_password reads the value as the identity the step already runs as — the read
# hosting-kv-ensure already makes. Asserted: the order (vault before pg_dump), that the value
# reaches pg_dump/psql/pg_restore through the environment and NEVER an argv or the output, and
# the three refusals — absent, REFUSED-not-absent, and no channel at all.
PG_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/pg" && pwd)"
pg() {  # pg [env…] -- <command and args…>; sets $_pg_out $_pg_rc $_pg_az $_pg_log $_pg_state
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _pg_state="$(mktemp -d)"
  _pg_out="$(env -u PGPASSWORD "${envs[@]}" PATH="$PG_STUBS:$PATH" HOSTING_PG_STATE="$_pg_state" "$@" 2>&1)"; _pg_rc=$?
  _pg_az="$(cat "$_pg_state/az.log" 2>/dev/null || true)"
  _pg_log="$(cat "$_pg_state/pg.log" 2>/dev/null || true)"
}
PG_BACKUP=(hosting-backup --database acmedb --server pg.postgres.database.azure.com --user acmeowner --store-uri https://store.test/backups/acme-1 --object acme-1)
PG_BY_NAME=(--vault kv-example --password-secret memex-postgres-password)

# The happy path: read by name, then dump with the value in the environment, never in an argv.
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
[ "$_pg_rc" -eq 0 ] && ok "backup with --vault/--password-secret runs to the upload" || bad "backup by name" "exited ${_pg_rc}: ${_pg_out}"
case "$_pg_az" in *"keyvault secret show --vault-name kv-example --name memex-postgres-password --query value"*) ok "…reading the object by NAME from the named vault" ;; *) bad "reads the object by name" "az saw: ${_pg_az}" ;; esac
case "$_pg_log" in *"pg_dump PGPASSWORD=set"*) ok "…and pg_dump ran with PGPASSWORD set from it" ;; *) bad "pg_dump got the password" "pg saw: ${_pg_log}" ;; esac
case "$_pg_out" in *NEVER-PRINTED*) bad "the password is never printed" "it was: ${_pg_out}" ;; *) ok "the password is never printed" ;; esac
case "$_pg_az$_pg_log" in *NEVER-PRINTED*) bad "…and never on an az or pg command line" "argv: ${_pg_az} ${_pg_log}" ;; *) ok "…and never on an az or pg command line" ;; esac
_pg_first="$(printf '%s\n%s' "$_pg_az" "$_pg_log" | grep -n "keyvault secret show\|pg_dump " | head -1)"
case "$_pg_first" in *"keyvault secret show"*) ok "the vault is read BEFORE pg_dump runs" ;; *) bad "vault read precedes pg_dump" "first: ${_pg_first}" ;; esac
case "$_pg_out" in *"::hosting:: size="*"::hosting:: sha256="*) ok "…and the run still reports size and sha256" ;; *) bad "reports size and sha256" "said: ${_pg_out}" ;; esac
rm -rf "$_pg_state"

# The LOGIN is the record's declared user, handed over as --user — never a built-in default. A
# hard-coded `memexadmin` once logged every step in as a user the record never declared (the
# memex-cloud record said `postgres`), so: the declared login reaches every client, a missing one
# refuses BEFORE the vault is read, and `memexadmin` appears nowhere it was not passed.
case "$_pg_log" in *"pg_dump PGPASSWORD=set argv=-h pg.postgres.database.azure.com -U acmeowner "*) ok "pg_dump logs in as the --user the plan passed" ;; *) bad "pg_dump -U is the declared user" "pg saw: ${_pg_log}" ;; esac
rm -rf "$_pg_state"
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-backup --database acmedb --server pg.postgres.database.azure.com --store-uri https://store.test/backups/acme-1 --object acme-1 "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && ok "no --user and no PGUSER refuses (there is no default login)" || bad "no login refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"no database login"*"--user"*) ok "…naming --user" ;; *) bad "names --user" "said: ${_pg_out}" ;; esac
[ -z "$_pg_az" ] && [ -z "$_pg_log" ] && ok "…before the vault is read or anything is dumped" || bad "refuses before reading" "az: ${_pg_az} pg: ${_pg_log}"
case "$_pg_out$_pg_log" in *memexadmin*) bad "…and never falls back to memexadmin" "seen: ${_pg_out} ${_pg_log}" ;; *) ok "…and never falls back to memexadmin" ;; esac
rm -rf "$_pg_state"
pg PGUSER=handuser HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-backup --database acmedb --server pg.test --store-uri https://store.test/backups/acme-1 --object acme-1 "${PG_BY_NAME[@]}"
case "$_pg_log" in *"-U handuser "*) ok "the control: a PGUSER exported by hand is honoured when no --user is given" ;; *) bad "by-hand PGUSER honoured" "rc ${_pg_rc}; pg saw: ${_pg_log}; said: ${_pg_out}" ;; esac
rm -rf "$_pg_state"
pg PGUSER=handuser HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
case "$_pg_log" in *"-U acmeowner "*) ok "…and --user wins over a stray PGUSER" ;; *) bad "--user wins" "pg saw: ${_pg_log}" ;; esac
rm -rf "$_pg_state"
pg PGUSER=handuser HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-backup --database acmedb --server pg.test --user '' --store-uri https://store.test/backups/acme-1 --object acme-1 "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && ok "an EMPTY --user refuses even with PGUSER set (a plan that rendered no login is not a cue to fall back)" || bad "empty --user refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"given EMPTY"*) ok "…saying the flag was given empty" ;; *) bad "says given empty" "said: ${_pg_out}" ;; esac
[ -z "$_pg_az" ] && [ -z "$_pg_log" ] && ok "…before the vault is read or anything runs" || bad "empty --user refuses before reading" "az: ${_pg_az} pg: ${_pg_log}"
rm -rf "$_pg_state"
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-backup --database acmedb --server pg.test --user 'u;id' --store-uri https://store.test/backups/acme-1 --object acme-1 "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && [ -z "$_pg_log" ] && ok "a --user that is not a plain name refuses before anything runs" || bad "unsafe --user refuses" "rc ${_pg_rc}; pg saw: ${_pg_log}"
rm -rf "$_pg_state"

# Restore and verify-restore take the same two flags and make the same read.
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-restore --database acmedb --server pg.test --user acmeowner --store-uri https://store.test/backups/acme-1 "${PG_BY_NAME[@]}"
[ "$_pg_rc" -eq 0 ] && ok "restore with --vault/--password-secret runs pg_restore" || bad "restore by name" "exited ${_pg_rc}: ${_pg_out}"
case "$_pg_log" in *"pg_restore PGPASSWORD=set"*) ok "…with PGPASSWORD set for pg_restore" ;; *) bad "pg_restore got the password" "pg saw: ${_pg_log}" ;; esac
case "$_pg_log" in *"pg_restore PGPASSWORD=set argv=-h pg.test -U acmeowner "*) ok "…logging in as the --user the plan passed" ;; *) bad "pg_restore -U is the declared user" "pg saw: ${_pg_log}" ;; esac
rm -rf "$_pg_state"
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- hosting-verify-restore --database acmedb --server pg.test --user acmeowner "${PG_BY_NAME[@]}"
[ "$_pg_rc" -eq 0 ] && ok "verify-restore with --vault/--password-secret queries the database" || bad "verify-restore by name" "exited ${_pg_rc}: ${_pg_out}"
case "$_pg_log" in *"psql PGPASSWORD=set"*) ok "…with PGPASSWORD set for psql" ;; *) bad "psql got the password" "pg saw: ${_pg_log}" ;; esac
case "$_pg_log" in *"-U acmeowner"*) ok "…logging in as the --user the plan passed" ;; *) bad "psql -U is the declared user" "pg saw: ${_pg_log}" ;; esac
rm -rf "$_pg_state"

# The three refusals — each BEFORE anything is dumped, each saying which it is.
pg HOSTING_PG_PASSWORD_OBJECT=other -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && ok "an ABSENT password object refuses" || bad "absent object refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"could not read Key Vault object memex-postgres-password from vault kv-example"*) ok "…naming the object and the vault" ;; *) bad "names object and vault" "said: ${_pg_out}" ;; esac
[ -z "$_pg_log" ] && ok "…before pg_dump ran" || bad "nothing dumped on refusal" "pg saw: ${_pg_log}"
rm -rf "$_pg_state"
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password HOSTING_PG_PASSWORD= -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && ok "an EMPTY password object refuses (psql with an empty PGPASSWORD prompts and hangs)" || bad "empty object refuses" "exited 0: ${_pg_out}"
[ -z "$_pg_log" ] && ok "…before pg_dump ran" || bad "nothing dumped on empty" "pg saw: ${_pg_log}"
rm -rf "$_pg_state"
pg HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password HOSTING_PG_REFUSE=1 -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
[ "$_pg_rc" -ne 0 ] && ok "a vault that REFUSES this identity refuses the step" || bad "refused read refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"REFUSED, not absent"*"UNKNOWN"*) ok "…saying REFUSED, not absent — the object was not ruled out (MeshWeaver#4722)" ;; *) bad "refused is not absent" "said: ${_pg_out}" ;; esac
rm -rf "$_pg_state"
pg -- "${PG_BACKUP[@]}"
[ "$_pg_rc" -ne 0 ] && ok "no flags and no PGPASSWORD refuses" || bad "no channel refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"--vault"*"--password-secret"*"AZ_POSTGRES_PASSWORD_SECRET"*) ok "…naming the two flags and the record key that supplies the object name" ;; *) bad "names the flags" "said: ${_pg_out}" ;; esac
case "$_pg_out" in *"Hosting:Operator:Environment"*) bad "…and no longer sends the reader to the ConfigMap for a secret" "said: ${_pg_out}" ;; *) ok "…and no longer sends the reader to the ConfigMap for a secret" ;; esac
[ -z "$_pg_az" ] && ok "…having read nothing from the vault" || bad "no vault read without flags" "az saw: ${_pg_az}"
rm -rf "$_pg_state"
pg -- "${PG_BACKUP[@]}" --vault kv-example
[ "$_pg_rc" -ne 0 ] && ok "--vault without --password-secret refuses" || bad "one flag refuses" "exited 0: ${_pg_out}"
case "$_pg_out" in *"go together"*) ok "…saying the two go together" ;; *) bad "says go together" "said: ${_pg_out}" ;; esac
rm -rf "$_pg_state"

# The by-hand shape: PGPASSWORD exported at a shell, no flags — honoured, and the vault not read.
pg PGPASSWORD=hand-typed-NEVER-PRINTED -- "${PG_BACKUP[@]}"
[ "$_pg_rc" -eq 0 ] && ok "PGPASSWORD set by hand with no flags is honoured" || bad "by-hand PGPASSWORD" "exited ${_pg_rc}: ${_pg_out}"
[ -z "$_pg_az" ] || case "$_pg_az" in *keyvault*) bad "…without reading the vault" "az saw: ${_pg_az}" ;; esac
case "$_pg_az" in *keyvault*) ;; *) ok "…without reading the vault" ;; esac
case "$_pg_out$_pg_az$_pg_log" in *NEVER-PRINTED*) bad "…and still never printed or on an argv" "seen: ${_pg_out}" ;; *) ok "…and still never printed or on an argv" ;; esac
rm -rf "$_pg_state"

# A dry run reads no secret — the rehearsal rule hosting-kv-ensure already keeps.
pg HOSTING_DRY_RUN=true HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password -- "${PG_BACKUP[@]}" "${PG_BY_NAME[@]}"
[ "$_pg_rc" -eq 0 ] && ok "a dry-run backup with the flags succeeds" || bad "dry-run backup" "exited ${_pg_rc}: ${_pg_out}"
[ -z "$_pg_az" ] && [ -z "$_pg_log" ] && ok "…reading no secret and dumping nothing" || bad "dry run reads nothing" "az: ${_pg_az} pg: ${_pg_log}"
rm -rf "$_pg_state"

# The two names are interpolated into an az command line: validated like every other name.
refuses_hard "backup refuses a --password-secret with a metacharacter" "is not a plain name" \
  "${PG_BACKUP[@]}" --vault kv-example --password-secret 'p;id'
refuses_hard "backup refuses a --vault with a metacharacter" "is not a plain name" \
  "${PG_BACKUP[@]}" --vault 'V`id`' --password-secret p
unset _pg_out _pg_rc _pg_az _pg_log _pg_state _pg_first

echo
echo "── the ::hosting:: contract the mesh parses ──────────────────────"
emits "dry-run backup announces the object" "::hosting:: object=arch-1" \
  env HOSTING_DRY_RUN=true hosting-backup --database d --server s --user u --store-uri https://x/y/z --object arch-1
emits "dry-run verify-backup does NOT claim verified" "::hosting:: verify=dry-run" \
  env HOSTING_DRY_RUN=true hosting-verify-backup --store-uri https://x/y/z

# 🚨 The single most important assertion in this file: a run that did not read an archive back must
# never emit verified=true. Everything destructive in the plan waits on that line.
out="$(env HOSTING_DRY_RUN=true hosting-verify-backup --store-uri https://x/y/z 2>&1)"
case "$out" in
  *"verified=true"*) bad "a dry run must NEVER claim verified=true" "it did: ${out}" ;;
  *)                 ok  "a dry run never claims verified=true" ;;
esac

echo
echo "── run.sh sequencing ─────────────────────────────────────────────"
plan() { printf '%s' "$1" | base64 | tr -d '\n'; }

refuses "an EMPTY plan is a bug, not a no-op" "HOSTING_PLAN is empty" \
  env HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN= "$BIN/run.sh"
refuses "a plan that is not base64 fails loudly" "not valid base64" \
  env HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN='!!!!' "$BIN/run.sh"
refuses "a step with no command is never skipped" "has no command" \
  env HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'Lonely step')" "$BIN/run.sh"

# Steps run IN ORDER, and a failure stops the run — the later step must not have run.
marker="$(mktemp)"
out="$(env HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d \
  HOSTING_PLAN="$(plan "First	echo one
Second	false
Third	echo three >> ${marker}")" "$BIN/run.sh" 2>&1)"
rc=$?
[ "$rc" -ne 0 ] && ok "a failing step fails the run" || bad "a failing step fails the run" "exited 0"
case "$out" in *"step 2/3 'Second' failed"*) ok "the failure names the step and its position" ;;
  *) bad "the failure names the step" "said: ${out}" ;; esac
[ ! -s "$marker" ] && ok "the step after a failure never runs" || bad "the step after a failure never runs" "'Third' ran anyway"
rm -f "$marker"

emits "the step marker is emitted per step" "::hosting:: step=First" \
  env HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'First	echo one')" "$BIN/run.sh"

# A dry run narrates and mutates nothing.
guard="$(mktemp)"; rm -f "$guard"
out="$(env HOSTING_DRY_RUN=true HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d \
  HOSTING_PLAN="$(plan "Touch	touch ${guard}")" "$BIN/run.sh" 2>&1)"
[ ! -e "$guard" ] && ok "a dry run runs no step" || bad "a dry run runs no step" "the step executed"
case "$out" in *"DRY-RUN would run"*) ok "a dry run narrates what it would do" ;;
  *) bad "a dry run narrates" "said: ${out}" ;; esac

# ── run.sh signs in to Azure through Workload Identity, once, before the first step ─────────────
# Measured 2026-09-09 01:33Z: the first Provision through the lane died at step 1/14 with az's own
# "Please run 'az login'" — the webhook projects a token and sets the AZURE_* variables, but the CLI
# never reads them by itself. The stub records argv, which is how the test proves the token is
# handed to az as an argument and appears nowhere in run.sh's OUTPUT (a `+ az login …` narration
# would print it — az is deliberately not wrapped in hosting::do).
RUN_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/run" && pwd)"
_rl_dir="$(mktemp -d)"; _rl_log="$_rl_dir/calls.log"; : > "$_rl_log"
printf 'eyJ0b2tlbi1zZW50aW5lbC1ORVZFUi1QUklOVEVEIjp0cnVlfQ' > "$_rl_dir/token"
_rl_out="$(env PATH="$RUN_STUBS:$PATH" HOSTING_RUN_STUB_LOG="$_rl_log" \
  AZURE_FEDERATED_TOKEN_FILE="$_rl_dir/token" AZURE_CLIENT_ID=11111111-2222-3333-4444-555555555555 AZURE_TENANT_ID=tenant-t \
  HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan "First	echo one >> ${_rl_dir}/steps")" "$BIN/run.sh" 2>&1)"; _rl_rc=$?
[ "$_rl_rc" -eq 0 ] && ok "run.sh succeeds with a workload-identity token" || bad "run.sh succeeds with a workload-identity token" "exited ${_rl_rc}: ${_rl_out}"
if grep -q '^az login --service-principal --username 11111111-2222-3333-4444-555555555555 --tenant tenant-t --federated-token eyJ0b2tlbi1zZW50aW5lbC1ORVZFUi1QUklOVEVEIjp0cnVlfQ --allow-no-subscriptions' "$_rl_log"; then
  ok "run.sh signs in as the identity with the projected token"
else
  bad "run.sh signs in as the identity with the projected token" "$(cat "$_rl_log")"
fi
case "$_rl_out" in *eyJ0b2tlbi1zZW50aW5lbC1ORVZFUi1QUklOVEVEIjp0cnVlfQ*) bad "the federated token never appears in the run's output" "it did: ${_rl_out}" ;;
  *) ok "the federated token never appears in the run's output" ;; esac
case "$_rl_out" in *"::hosting:: az_login=true"*) ok "the sign-in is reported to the mesh (az_login=true)" ;;
  *) bad "the sign-in is reported (az_login=true)" "said: ${_rl_out}" ;; esac
# Order: the sign-in precedes the first step's marker in the output.
_rl_login_pos="$(grep_in "$_rl_out" -n 'azure     signed in' | head -1 | cut -d: -f1)"
_rl_step_pos="$(grep_in "$_rl_out" -n '::hosting:: step=First' | head -1 | cut -d: -f1)"
if [ -n "$_rl_login_pos" ] && [ -n "$_rl_step_pos" ] && [ "$_rl_login_pos" -lt "$_rl_step_pos" ]; then
  ok "the sign-in happens before the first step"
else
  bad "the sign-in happens before the first step" "login at '${_rl_login_pos}', step at '${_rl_step_pos}'"
fi
# A federation mismatch is a refusal that names the subject/issuer to check, before any step runs.
: > "$_rl_log"; rm -f "$_rl_dir/steps"
refuses_hard "a failed sign-in stops the run before any step" "federated credential on the operator identity" \
  env PATH="$RUN_STUBS:$PATH" HOSTING_RUN_STUB_LOG="$_rl_log" HOSTING_RUN_STUB_LOGIN_FAIL=1 \
  AZURE_FEDERATED_TOKEN_FILE="$_rl_dir/token" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t \
  HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan "First	echo one >> ${_rl_dir}/steps")" "$BIN/run.sh"
[ ! -e "$_rl_dir/steps" ] && ok "…and the first step never ran" || bad "the first step never ran after a failed sign-in" "it did"
# A token file that is set but unreadable, and a missing tenant, are named.
refuses "a token variable without the file is named" "is not readable" \
  env PATH="$RUN_STUBS:$PATH" HOSTING_RUN_STUB_LOG="$_rl_log" AZURE_FEDERATED_TOKEN_FILE="$_rl_dir/nope" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t \
  HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'First	echo one')" "$BIN/run.sh"
refuses "a missing tenant id is named" "AZURE_TENANT_ID" \
  env -u AZURE_TENANT_ID PATH="$RUN_STUBS:$PATH" HOSTING_RUN_STUB_LOG="$_rl_log" AZURE_FEDERATED_TOKEN_FILE="$_rl_dir/token" AZURE_CLIENT_ID=c \
  HOSTING_ACTION=provision HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'First	echo one')" "$BIN/run.sh"
# No token at all (a kubectl+helm-only run): not a refusal, but said, and reported as az_login=false.
emits "without a token the run says so and reports az_login=false" "::hosting:: az_login=false" \
  env -u AZURE_FEDERATED_TOKEN_FILE HOSTING_ACTION=reconcile HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'First	echo one')" "$BIN/run.sh"
rm -rf "$_rl_dir"

echo
echo "── a FRESH Azure sign-in before any az call that follows long work (Memex#132 -i) ──"
# Measured on Ops/Actions/backup-memex-cloud-memex132-i (Memex run 38025769128): pg_dump ran 16.6
# minutes and the upload after it died with "AADSTS700024: Client assertion is not within its valid
# time range" — run.sh had signed in ONCE from a 5-minute GitHub OIDC token, and az re-presents that
# same assertion for every later token. The az-session stub models exactly that: a session holds the
# assertion it signed in with, every call on an expired one fails AADSTS700024, and a new sign-in from
# a fresh assertion works. Its pg_dump is the long work: it expires the session's assertion (and, on
# the Job route, rotates the projected token file as the kubelet would).
AZS_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/az-session" && pwd)"
azs_backup_step() { printf 'Back up database\thosting-backup --database acmedb --server pg.test --user acmeowner --vault kv-example --password-secret memex-postgres-password --store-uri https://store.test/b/acme-%s --object acme-%s' "$1" "$1"; }
azs_run() {  # azs_run <case> [env…] — run.sh with one backup step; sets $_azs_out $_azs_rc $_azs_log $_azs_state
  local case_id="$1"; shift
  _azs_state="$(mktemp -d)"; : > "$_azs_state/expired"
  _azs_out="$(env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN "$@" \
    PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" HOSTING_PG_STATE="$_azs_state" \
    AZURE_CLIENT_ID=11111111-2222-3333-4444-555555555555 AZURE_TENANT_ID=tenant-t \
    HOSTING_ACTION=backup HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan "$(azs_backup_step "$case_id")")" "$BIN/run.sh" 2>&1)"; _azs_rc=$?
  _azs_log="$(cat "$_azs_state/log" 2>/dev/null || true)"
}

# The Job route: the projected token file, re-read — the kubelet keeps it fresh.
_azs_tok="$(mktemp)"; printf 'job-token-1' > "$_azs_tok"
azs_run job AZURE_FEDERATED_TOKEN_FILE="$_azs_tok"
[ "$_azs_rc" -eq 0 ] && ok "Job route: a backup whose dump outlives the assertion still uploads" || bad "Job route backup uploads" "exited ${_azs_rc}: ${_azs_out} | ${_azs_log}"
[ -s "$_azs_state/uploads" ] && ok "…the upload ran" || bad "the upload ran" "log: ${_azs_log}"
_azs_after_dump="$(printf '%s\n' "$_azs_log" | sed -n '/^pg_dump ran$/,$p')"
case "$_azs_after_dump" in *"az login assertion=job-token-rotated"*"storage blob upload"*"(session=job-token-rotated)"*) ok "…on a session signed in AFTER the dump from the re-read token file" ;;
  *) bad "re-signs in after the dump from the re-read token file" "after the dump: ${_azs_after_dump}" ;; esac
case "$_azs_out" in *"session refreshed from a fresh federated token (between the dump and the upload)"*) ok "…and the run says it refreshed, and where" ;;
  *) bad "the refresh is narrated" "said: ${_azs_out}" ;; esac
case "$_azs_out" in *job-token-*) bad "no assertion ever appears in the output" "it did: ${_azs_out}" ;; *) ok "no assertion ever appears in the output" ;; esac
[ "$(grep_in "$_azs_log" -c '^az login ')" -ge 3 ] && ok "run.sh signs in at the start AND again before the step (3+ sign-ins in all)" \
  || bad "a sign-in at the start and before the step" "log: ${_azs_log}"
rm -rf "$_azs_state" "$_azs_tok"

# The Actions route: a NEW GitHub OIDC token for every sign-in, and the token file kept current.
_azs_tok="$(mktemp)"; printf 'gh-token-stale' > "$_azs_tok"
azs_run gh AZURE_FEDERATED_TOKEN_FILE="$_azs_tok" \
  ACTIONS_ID_TOKEN_REQUEST_URL='https://oidc.test/token?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token-NEVER-PRINTED
[ "$_azs_rc" -eq 0 ] && ok "Actions route: a backup whose dump outlives the assertion still uploads" || bad "Actions route backup uploads" "exited ${_azs_rc}: ${_azs_out} | ${_azs_log}"
_azs_after_dump="$(printf '%s\n' "$_azs_log" | sed -n '/^pg_dump ran$/,$p')"
case "$_azs_after_dump" in *"curl url=https://oidc.test/token?api-version=2.0&audience=api://AzureADTokenExchange bearer=yes"*"az login assertion=gh-token-"*"storage blob upload"*) ok "…from a NEW OIDC token requested after the dump, audience api://AzureADTokenExchange, with the request token" ;;
  *) bad "requests a new OIDC token after the dump" "after the dump: ${_azs_after_dump}" ;; esac
case "$(cat "$_azs_tok")" in gh-token-stale) bad "the token file is rewritten with the fresh token" "still stale" ;; gh-token-*) ok "…and the token file is rewritten with the fresh token" ;; *) bad "token file content" "$(cat "$_azs_tok")" ;; esac
case "$_azs_out" in *gh-token-*|*request-token-NEVER-PRINTED*) bad "neither token nor request token appears in the output" "it did: ${_azs_out}" ;; *) ok "neither token nor request token appears in the output" ;; esac
rm -rf "$_azs_state" "$_azs_tok"

# hosting-restore refreshes before its download (it may have waited on the vault and the quiesce).
_azs_tok="$(mktemp)"; printf 'job-token-1' > "$_azs_tok"
_azs_state="$(mktemp -d)"; : > "$_azs_state/expired"
_azs_out="$(env -u ACTIONS_ID_TOKEN_REQUEST_URL PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" HOSTING_PG_STATE="$_azs_state" \
  AZURE_FEDERATED_TOKEN_FILE="$_azs_tok" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t HOSTING_ACTION=restore HOSTING_DEPLOYMENT=d \
  HOSTING_PLAN="$(plan 'Restore archive	hosting-restore --database acmedb --server pg.test --user acmeowner --vault kv-example --password-secret memex-postgres-password --store-uri https://store.test/b/acme-1')" \
  "$BIN/run.sh" 2>&1)"; _azs_rc=$?
[ "$_azs_rc" -eq 0 ] && ok "a restore runs on a refreshed session" || bad "restore on a refreshed session" "exited ${_azs_rc}: ${_azs_out} | $(cat "$_azs_state/log")"
case "$_azs_out" in *"session refreshed from a fresh federated token (before the download)"*"downloading https://store.test/b/acme-1"*) ok "…refreshing it immediately before the download" ;;
  *) bad "restore refreshes before the download" "said: ${_azs_out}" ;; esac
rm -rf "$_azs_state" "$_azs_tok"

# Negative control 1 — the stub really rejects an expired assertion: with no fresh assertion to be had
# (the token file is not rotated), the refresh between dump and upload REFUSES, naming why, and the
# upload is never attempted on the dead session.
_azs_tok="$(mktemp)"; printf 'job-token-1' > "$_azs_tok"
azs_run norotate AZURE_FEDERATED_TOKEN_FILE="$_azs_tok" HOSTING_AZS_NO_ROTATE=1
[ "$_azs_rc" -ne 0 ] && ok "negative control: no fresh assertion → the step fails" || bad "no fresh assertion fails" "exited 0: ${_azs_out}"
case "$_azs_out" in *"could not be refreshed between the dump and the upload"*"AADSTS700024"*) ok "…naming the refresh, where, and Entra's AADSTS700024" ;;
  *) bad "names the failed refresh" "said: ${_azs_out}" ;; esac
[ ! -s "$_azs_state/uploads" ] && ok "…and no upload was attempted on the dead session" || bad "no upload on a dead session" "log: ${_azs_log}"
rm -rf "$_azs_state" "$_azs_tok"

# Negative control 2 — the defect itself: signed in ONCE, no refresh (no run.sh session to refresh),
# the dump outlives the assertion and the upload fails exactly as on the -i run.
_azs_state="$(mktemp -d)"; : > "$_azs_state/expired"
env PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" az login --service-principal --federated-token job-token-1 >/dev/null 2>&1
_azs_out="$(env -u HOSTING_AZ_SESSION -u ACTIONS_ID_TOKEN_REQUEST_URL PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" HOSTING_PG_STATE="$_azs_state" \
  hosting-backup --database acmedb --server pg.test --user acmeowner --vault kv-example --password-secret memex-postgres-password --store-uri https://store.test/b/acme-once --object acme-once 2>&1)"; _azs_rc=$?
[ "$_azs_rc" -ne 0 ] && ok "negative control: one sign-in for the whole run → the upload after a long dump fails (the -i defect)" || bad "one sign-in fails after a long dump" "exited 0: ${_azs_out}"
case "$_azs_out" in *"AADSTS700024"*"upload to https://store.test/b/acme-once failed"*) ok "…with AADSTS700024 at the upload, as measured" ;;
  *) bad "fails with AADSTS700024 at the upload" "said: ${_azs_out}" ;; esac
rm -rf "$_azs_state"
# ── the refresh's REFUSAL names its cause — on the paths where no assertion can be had ──────────
# Memex run 38038325130 (a Roll of memex-cloud, 2026-10-10): the chart was applied, and the refresh
# before step 3/3 died on `_common.sh: line 269: HOSTING_AZ_ERR: unbound variable`. The assertion
# was fetched inside `$(…)`, a subshell, so the cause it recorded never reached the shell that
# quoted it — and under `set -u` an unset cause is not an empty sentence, it is a dead script with
# no sentence at all. Negative control 1 above never met it: there the assertion IS had and `az
# login` fails, which sets the cause in the caller's own shell. These two fail the FETCH instead —
# one per source — and are the cases that die on `unbound variable` without the fix.
#
# Job route: the projected token is there for the opening sign-in and gone before step 2.
_azs_tok="$(mktemp)"; printf 'job-token-1' > "$_azs_tok"
_azs_state="$(mktemp -d)"; : > "$_azs_state/expired"
_azs_out="$(env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u HOSTING_AZ_ERR \
  PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" HOSTING_PG_STATE="$_azs_state" \
  AZURE_FEDERATED_TOKEN_FILE="$_azs_tok" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t HOSTING_ACTION=roll HOSTING_DEPLOYMENT=d \
  HOSTING_PLAN="$(plan "$(printf 'Lose the token\trm -f %s\nSecond\techo step-two-ran' "$_azs_tok")")" "$BIN/run.sh" 2>&1)"; _azs_rc=$?
[ "$_azs_rc" -ne 0 ] && ok "Job route: a token that is gone at the refresh fails the run" || bad "a vanished token fails the run" "exited 0: ${_azs_out}"
case "$_azs_out" in *"unbound variable"*) bad "the refusal is a sentence, never bash's 'unbound variable' (Memex run 38038325130)" "said: ${_azs_out}" ;;
  *) ok "the refusal is a sentence, never bash's 'unbound variable' (Memex run 38038325130)" ;; esac
case "$_azs_out" in *"run.sh: ERROR: the Azure session could not be refreshed before step 2/2 'Second': AZURE_FEDERATED_TOKEN_FILE=${_azs_tok} is not readable"*) ok "…naming the step it stood before AND why no assertion could be had" ;;
  *) bad "names the step and the cause" "said: ${_azs_out}" ;; esac
case "$_azs_out" in *step-two-ran*) bad "…and the step behind the failed refresh never runs" "it ran: ${_azs_out}" ;; *) ok "…and the step behind the failed refresh never runs" ;; esac
rm -rf "$_azs_state" "$_azs_tok"

# Actions route: the OIDC endpoint answers the opening sign-in and refuses the next request.
_azs_tok="$(mktemp)"; printf 'gh-token-stale' > "$_azs_tok"
_azs_state="$(mktemp -d)"; : > "$_azs_state/expired"
_azs_out="$(env -u HOSTING_AZ_ERR PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_azs_state" HOSTING_PG_STATE="$_azs_state" \
  HOSTING_AZS_OIDC_FAIL_FROM=2 AZURE_FEDERATED_TOKEN_FILE="$_azs_tok" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t \
  ACTIONS_ID_TOKEN_REQUEST_URL='https://oidc.test/token?api-version=2.0' ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-token-NEVER-PRINTED \
  HOSTING_ACTION=roll HOSTING_DEPLOYMENT=d HOSTING_PLAN="$(plan 'First	echo step-one-ran')" "$BIN/run.sh" 2>&1)"; _azs_rc=$?
[ "$_azs_rc" -ne 0 ] && ok "Actions route: an OIDC endpoint that refuses the refresh fails the run" || bad "a refused OIDC request fails the run" "exited 0: ${_azs_out}"
case "$_azs_out" in *"unbound variable"*) bad "…as a sentence, never 'unbound variable'" "said: ${_azs_out}" ;; *) ok "…as a sentence, never 'unbound variable'" ;; esac
case "$_azs_out" in *"run.sh: ERROR: the Azure session could not be refreshed before step 1/1 'First': the GitHub OIDC token endpoint did not answer: "*"503"*) ok "…naming the step, the endpoint and what it answered" ;;
  *) bad "names the endpoint's answer" "said: ${_azs_out}" ;; esac
case "$_azs_out" in *"::hosting:: az_login=true"*) ok "…after the opening sign-in had succeeded (the failure is the REFRESH)" ;; *) bad "the opening sign-in succeeded" "said: ${_azs_out}" ;; esac
case "$_azs_out" in *gh-token-*|*request-token-NEVER-PRINTED*) bad "…and neither token nor request token is in the refusal" "it was: ${_azs_out}" ;; *) ok "…and neither token nor request token is in the refusal" ;; esac
case "$_azs_out" in *step-one-ran*) bad "…and the step never runs" "it ran: ${_azs_out}" ;; *) ok "…and the step never runs" ;; esac
rm -rf "$_azs_state" "$_azs_tok"

echo
echo "── a script that BASH stops still reports a step and a cause ──"
# The other half of the same run: its log tail carried bash's own line and the runner's exit code,
# neither of which is a `<command>: ERROR:` line — so the control plane had a verdict and no cause.
# hosting::on_exit (_common.sh) says, in the refusal's shape, where the script stopped and on what.
#
# run.sh itself: BASH_ENV is read by run.sh's own shell before its first line, so a function there
# stands in for `az` and makes the SECOND sign-in (the refresh before step 1) expand an unset
# variable inside run.sh's shell — a shell error of the operator's own, mid-step, as measured.
_cr_dir="$(mktemp -d)"; _cr_tok="$_cr_dir/token"; printf 'job-token-1' > "$_cr_tok"; : > "$_cr_dir/expired"
cat > "$_cr_dir/crash.env" <<'CRASH'
az() {
  if [ "${1:-}" = login ] && [ -e "${HOSTING_AZS_STATE}/signed-in-once" ]; then
    printf '%s\n' "${W15A_NEVER_SET}"
  fi
  [ "${1:-}" != login ] || : > "${HOSTING_AZS_STATE}/signed-in-once"
  command az "$@"
}
CRASH
_cr_out="$(env -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN -u W15A_NEVER_SET BASH_ENV="$_cr_dir/crash.env" \
  PATH="$AZS_STUBS:$PG_STUBS:$PATH" HOSTING_AZS_STATE="$_cr_dir" HOSTING_PG_STATE="$_cr_dir" \
  AZURE_FEDERATED_TOKEN_FILE="$_cr_tok" AZURE_CLIENT_ID=c AZURE_TENANT_ID=t HOSTING_ACTION=roll HOSTING_DEPLOYMENT=d \
  HOSTING_PLAN="$(plan 'First	echo step-one-ran')" "$BIN/run.sh" 2>&1)"; _cr_rc=$?
[ "$_cr_rc" -ne 0 ] && ok "run.sh stopped by a shell error of its own exits non-zero" || bad "a shell error exits non-zero" "exited 0: ${_cr_out}"
# 🚨 bash's OWN line is not in this output, and that is the case worth having: az_signin runs az with
# stderr redirected to a file, bash wrote `W15A_NEVER_SET: unbound variable` THERE, and the shell
# ended. The line hosting::on_exit prints is then the only trace of the cause anywhere in the log.
case "$_cr_out" in *"unbound variable"*) bad "the stand-in dies where bash's own message is swallowed by a redirect" "bash's line reached the log, so this no longer proves the report stands alone: ${_cr_out}" ;;
  *) ok "bash's own message was swallowed by the redirect it died under — the report has to stand alone" ;; esac
case "$_cr_out" in *"run.sh: ERROR: stopped with exit "*" at crash.env:3 without stating a cause, while running: printf "*'${W15A_NEVER_SET}'*) ok "…and run.sh reports it as a cause: the file and line, and the command as source text" ;;
  *) bad "reports file:line and the command" "said: ${_cr_out}" ;; esac
case "$_cr_out" in *"run.sh: ERROR: step 1/1 'First' failed"*) ok "…and names the step it was in, in the step-failure line's shape" ;; *) bad "names the step" "said: ${_cr_out}" ;; esac
[ "$(grep_in "$_cr_out" -c ': ERROR: ')" -eq 2 ] && ok "…exactly once each" || bad "one cause line and one step line" "said: ${_cr_out}"
case "$_cr_out" in *step-one-ran*) bad "…and the step never runs" "it ran: ${_cr_out}" ;; *) ok "…and the step never runs" ;; esac

# A step script, with an EXIT trap of its own (most have one, for a temp file): the report and the
# cleanup both happen. Then the three exits that must stay SILENT — a refusal has already spoken, a
# deliberate `exit N` said what it had to, and success has nothing to report.
cat > "$_cr_dir/hosting-selftest" <<'STEP'
#!/usr/bin/env bash
set -uo pipefail
source "$1/_common.sh"
# shellcheck disable=SC2034
HOSTING_CMD="hosting-selftest"
marker="$2"
trap 'hosting::on_exit; echo cleaned > "$marker"' EXIT
inner() { printf '%s\n' "${W15A_NEVER_SET}"; }
case "$3" in
  shell-error) inner ;;
  refusal)     hosting::die "a refusal that says why" ;;
  own-exit)    echo "hosting-selftest: said its own piece" >&2; exit 3 ;;
  success)     echo fine ;;
esac
STEP
chmod +x "$_cr_dir/hosting-selftest"
cr_step() { rm -f "$_cr_dir/marker"; _cr_out="$(env -u W15A_NEVER_SET "$_cr_dir/hosting-selftest" "$BIN" "$_cr_dir/marker" "$1" 2>&1)"; _cr_rc=$?; }
cr_step shell-error
case "$_cr_out" in *"hosting-selftest: ERROR: stopped with exit "*" at hosting-selftest:8 without stating a cause, while running: printf "*) ok "a step script stopped by bash reports it under its own name, with the line inside the function" ;;
  *) bad "a step script reports its shell error" "said: ${_cr_out}" ;; esac
[ "$_cr_rc" -ne 0 ] && [ -e "$_cr_dir/marker" ] && ok "…still exits non-zero, and its own cleanup still runs" || bad "exit status and cleanup survive" "rc=${_cr_rc}: ${_cr_out}"
case "$_cr_out" in *"run.sh: ERROR: step"*) bad "…and claims no run.sh step (it is not run.sh)" "said: ${_cr_out}" ;; *) ok "…and claims no run.sh step (it is not run.sh)" ;; esac
cr_step refusal
[ "$_cr_rc" -eq 1 ] && [ "$(grep_in "$_cr_out" -c ': ERROR: ')" -eq 1 ] && ok "a refusal (hosting::die) is reported once — nothing is added to it" || bad "a refusal is not doubled" "rc=${_cr_rc}: ${_cr_out}"
cr_step own-exit
[ "$_cr_rc" -eq 3 ] && [ "$(grep_in "$_cr_out" -c ': ERROR: ')" -eq 0 ] && ok "a deliberate \`exit 3\` keeps its status and gains no line" || bad "a deliberate exit is left alone" "rc=${_cr_rc}: ${_cr_out}"
cr_step success
[ "$_cr_rc" -eq 0 ] && [ "$_cr_out" = fine ] && ok "success prints nothing extra" || bad "success is silent" "rc=${_cr_rc}: ${_cr_out}"
rm -rf "$_cr_dir"

# The guard for the rule that makes the above true of every command: an EXIT trap of a script's own
# REPLACES the one _common.sh installs, so it must call hosting::on_exit first.
_cr_traps="$(grep -nE "^[[:space:]]*trap .* EXIT[[:space:]]*$" "$BIN"/hosting-* "$BIN"/run.sh || true)"
_cr_bare="$(grep_in "$_cr_traps" -vE "trap ['\"]hosting::on_exit; " || true)"
[ -n "$_cr_traps" ] && ok "the EXIT-trap guard has traps to read ($(grep_in "$_cr_traps" -c .) under bin/)" || bad "the EXIT-trap guard found no traps" "its pattern no longer matches bin/ — it would pass having checked nothing"
[ -z "$_cr_bare" ] && ok "every EXIT trap under bin/ calls hosting::on_exit first" || bad "an EXIT trap replaces hosting::on_exit without calling it" "${_cr_bare}"
unset _cr_dir _cr_tok _cr_out _cr_rc _cr_traps _cr_bare
unset _azs_out _azs_rc _azs_log _azs_state _azs_tok _azs_after_dump

echo
echo "── hosting-pv-resize: capacity is a record property ──────────────"
# The stub answers the command's reads from a per-scenario fixture and RECORDS the writes, so
# the decisions — never shrink, never patch a class that cannot expand, patch once, read the
# capacity back — are asserted without a cluster. Whether Azure Files actually grows is proven
# by the first real run; that it grows ONLINE is the reason the fleet's class is azurefile.
PV_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/pv-resize" && pwd)"
PV_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/pv-resize" && pwd)"
pv_resize() {  # pv_resize <scenario> <size> [env…] — runs against a fresh state dir; sets $_pv_out $_pv_rc $_pv_log
  local scenario="$1" size="$2"; shift 2
  _pv_state="$(mktemp -d)"
  _pv_out="$(env "$@" PATH="$PV_STUBS:$PATH" HOSTING_PV_FIXTURE="$PV_FIXTURES/$scenario" HOSTING_PV_STATE="$_pv_state" \
    HOSTING_RESIZE_ATTEMPTS=2 HOSTING_RESIZE_INTERVAL=0 \
    hosting-pv-resize --namespace memex --claim memex-data --size "$size" 2>&1)"; _pv_rc=$?
  _pv_log="$(cat "$_pv_state/log" 2>/dev/null || true)"
  rm -rf "$_pv_state"
}

pv_resize grows 128Gi
[ "$_pv_rc" -eq 0 ] && ok "a smaller claim is grown to the record's size" \
  || bad "a smaller claim is grown" "exited ${_pv_rc}: ${_pv_out}"
case "$_pv_log" in *'patch pvc memex-data --type merge -p {"spec":{"resources":{"requests":{"storage":"128Gi"}}}}'*) ok "the patch carries exactly the requested storage" ;;
  *) bad "the patch carries the requested storage" "kubectl saw: ${_pv_log}" ;; esac
[ "$(grep_in "$_pv_log" -c 'patch pvc')" = "1" ] && ok "…and is written ONCE" \
  || bad "the patch is written once" "kubectl saw: ${_pv_log}"
case "$_pv_out" in *"::hosting:: pv_capacity=128Gi"*) ok "the capacity reported is the one READ BACK from status, not the request" ;;
  *) bad "the capacity is read back" "said: ${_pv_out}" ;; esac
case "$_pv_out" in *"::hosting:: pv_resized=1"*) ok "…and the run says it resized" ;;
  *) bad "the run says it resized" "said: ${_pv_out}" ;; esac

pv_resize already 128Gi
[ "$_pv_rc" -eq 0 ] && ok "a claim already at the record's size is a successful no-op (idempotent plan step)" \
  || bad "already-at-size is a no-op" "exited ${_pv_rc}: ${_pv_out}"
case "$_pv_log" in *"patch pvc"*) bad "a no-op writes nothing" "kubectl saw: ${_pv_log}" ;; *) ok "a no-op writes nothing" ;; esac
case "$_pv_out" in *"::hosting:: pv_resized=0"*) ok "…and says so" ;; *) bad "the no-op says so" "said: ${_pv_out}" ;; esac

# 🚨 The refusals, each BEFORE any write.
pv_resize already 64Gi
[ "$_pv_rc" -ne 0 ] && ok "a record SMALLER than the claim is refused — a volume cannot shrink" \
  || bad "shrink is refused" "exited 0: ${_pv_out}"
case "$_pv_out" in *"cannot shrink"*"Correct the record"*) ok "…naming the record as the thing to fix" ;;
  *) bad "the shrink refusal names the fix" "said: ${_pv_out}" ;; esac
case "$_pv_log" in *"patch pvc"*) bad "a refused shrink writes nothing" "kubectl saw: ${_pv_log}" ;; *) ok "a refused shrink writes nothing" ;; esac

pv_resize no-expansion 128Gi
[ "$_pv_rc" -ne 0 ] && ok "a class without allowVolumeExpansion is refused" \
  || bad "non-expandable class is refused" "exited 0: ${_pv_out}"
case "$_pv_out" in *"does not allow volume expansion"*) ok "…saying which class and why" ;;
  *) bad "the class refusal says why" "said: ${_pv_out}" ;; esac
case "$_pv_log" in *"patch pvc"*) bad "a refused class writes nothing" "kubectl saw: ${_pv_log}" ;; *) ok "a refused class writes nothing" ;; esac

pv_resize absent 128Gi
[ "$_pv_rc" -ne 0 ] && ok "an absent claim is refused — this command never creates one" \
  || bad "absent claim is refused" "exited 0: ${_pv_out}"
case "$_pv_out" in *"never creates one"*) ok "…and says creation is the chart's job" ;;
  *) bad "the absent refusal points at the chart" "said: ${_pv_out}" ;; esac

pv_resize pending 128Gi
[ "$_pv_rc" -ne 0 ] && ok "an unbound claim is refused — nothing behind it to grow" \
  || bad "unbound claim is refused" "exited 0: ${_pv_out}"

# The two outcomes of waiting that are not "grown": a filesystem resize the next pod completes
# (reported, exit 0), and a provisioner that never acted (stuck, exit non-zero — never a pass).
pv_resize filesystem-pending 128Gi
[ "$_pv_rc" -eq 0 ] && ok "a FileSystemResizePending claim is reported as pending, not as failed" \
  || bad "filesystem-pending is reported" "exited ${_pv_rc}: ${_pv_out}"
case "$_pv_out" in *"::hosting:: pv_resize=filesystem-pending"*) ok "…on its own ::hosting:: line" ;;
  *) bad "filesystem-pending has a machine line" "said: ${_pv_out}" ;; esac

pv_resize stuck 128Gi
[ "$_pv_rc" -ne 0 ] && ok "a claim that never grows is a FAILED step, not a timed-out pass" \
  || bad "a stuck resize fails" "exited 0: ${_pv_out}"
case "$_pv_out" in *"still reports 16Gi after 2 attempt"*) ok "…naming what it last read and how long it waited" ;;
  *) bad "the stuck failure names its reading" "said: ${_pv_out}" ;; esac

# A dry run reads for real, narrates the patch and writes nothing.
pv_resize grows 128Gi HOSTING_DRY_RUN=true
[ "$_pv_rc" -eq 0 ] && ok "a dry run succeeds" || bad "a dry run succeeds" "exited ${_pv_rc}: ${_pv_out}"
case "$_pv_log" in *"patch pvc"*) bad "a dry run writes nothing" "kubectl saw: ${_pv_log}" ;; *) ok "a dry run writes nothing" ;; esac
case "$_pv_out" in *"DRY-RUN would run"*"patch pvc"*) ok "…and narrates the patch it would write" ;;
  *) bad "a dry run narrates the patch" "said: ${_pv_out}" ;; esac

echo
echo "── hosting-inline-env-retire: a retired shadow leaves, onto the same value only ──"
# The stub answers the Deployment, Secret and ConfigMap reads from a per-scenario fixture (falling
# back to fixtures/inline-env/base) and RECORDS the patch, so the decisions — refuse mid-rollout,
# refuse a sole source, refuse a shadow the pod would not read, refuse DIFFER, remove from EVERY
# container in one guarded patch, read it back — are asserted without a cluster. Every fixture value
# is an obviously fake placeholder, and the no-leak arms prove none of them is ever printed, patched
# or passed in an argv. What is NOT proven here: that the API server honours a JSON-patch `test` op
# on resourceVersion — that is Kubernetes' contract, and the first real run is what shows it.
#
# 🚨 EVERY invocation below — the argument refusals included — runs with the stub FIRST on PATH. A
# laptop running this suite may carry a real kubectl with a live context, and a guard that failed to
# stop would otherwise read (or patch) whatever cluster that context names.
IE_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/inline-env" && pwd)"
IE_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/inline-env" && pwd)"
IE_TOKEN="PluginCatalog__RegistryToken=memex-portal-keyvault"
_ie_args_state="$(mktemp -d)"
IE_ENV=(env "PATH=$IE_STUBS:$PATH" "HOSTING_IE_FIXTURE=$IE_FIXTURES/base" "HOSTING_IE_BASE=$IE_FIXTURES/base" "HOSTING_IE_STATE=$_ie_args_state")
ie() {  # ie <scenario> "<KEY=source> [KEY=source…]" [env…] — sets $_ie_out $_ie_rc $_ie_log $_ie_patch
  local scenario="$1" pairs="$2" pair
  shift 2
  local retire=()
  for pair in $pairs; do retire+=(--retire "$pair"); done
  _ie_state="$(mktemp -d)"
  _ie_out="$(env "$@" PATH="$IE_STUBS:$PATH" HOSTING_IE_FIXTURE="$IE_FIXTURES/$scenario" HOSTING_IE_BASE="$IE_FIXTURES/base" \
    HOSTING_IE_STATE="$_ie_state" hosting-inline-env-retire --namespace memex "${retire[@]}" ${IE_FLAGS:-} 2>&1)"; _ie_rc=$?
  _ie_log="$(cat "$_ie_state/log" 2>/dev/null || true)"
  _ie_patch="$(cat "$_ie_state/patch" 2>/dev/null || true)"
  rm -rf "$_ie_state"
}
ie_no_patch() {  # the run wrote nothing to the Deployment
  case "$_ie_log" in *" patch deployment "*) bad "$1" "kubectl saw a patch: ${_ie_log}" ;; *) ok "$1" ;; esac
}
ie_no_value() {  # no fixture value in the output, the patch or any argv kubectl saw
  case "${_ie_out}${_ie_patch}${_ie_log}" in
    *fake-inline-registry-token*|*fake-chart-secret-token*|*fake-rotated-registry-token*|*registry.example.invalid*)
      bad "$1" "a value appeared — out: ${_ie_out} patch: ${_ie_patch}" ;;
    *) ok "$1" ;;
  esac
}

refuses "inline-env-retire needs --namespace"     "missing required flag --namespace" \
  "${IE_ENV[@]}" hosting-inline-env-retire --retire "$IE_TOKEN"
refuses "inline-env-retire needs a --retire"      "missing required flag --retire" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex
refuses "inline-env-retire rejects unknown flags" "unknown argument" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire "$IE_TOKEN" --nope 1
refuses "inline-env-retire needs KEY=<source>"    "is not KEY=<shadowed source>" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire PluginCatalog__RegistryToken
refuses "inline-env-retire refuses a blank shadow — that entry is the sole source" "SOLE source" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire PluginCatalog__RegistryToken=
refuses "inline-env-retire refuses a key named twice" "named twice" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire "$IE_TOKEN" --retire "$IE_TOKEN"
refuses_hard "inline-env-retire key with a metacharacter"    "is not a plain environment-variable name" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire 'K;kubectl delete deploy --all=s'
refuses_hard "inline-env-retire shadow with a metacharacter" "is not a plain name" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire 'PluginCatalog__RegistryToken=s;rm -rf /'
refuses_hard "inline-env-retire namespace with a metacharacter" "is not a plain name" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace 'memex; kubectl delete ns memex' --retire "$IE_TOKEN"
case "$(cat "$_ie_args_state/log" 2>/dev/null)" in
  "") ok "…and no argument refusal ever reached kubectl" ;;
  *)  bad "no argument refusal reaches kubectl" "kubectl saw: $(cat "$_ie_args_state/log")" ;;
esac
rm -rf "$_ie_args_state"

ie base "$IE_TOKEN"
[ "$_ie_rc" -eq 0 ] && ok "a retired credential EQUAL to the source it shadows is removed" \
  || bad "a retired credential EQUAL to the source it shadows is removed" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"PluginCatalog__RegistryToken  EQUAL (len 31)"*"falls through to secret/memex-portal-keyvault"*)
    ok "…reporting the verdict and a LENGTH, and naming the source it falls through to" ;;
  *) bad "the EQUAL verdict is reported with its length" "said: ${_ie_out}" ;; esac
ie_no_value "…and no value is printed, patched or passed in an argv"
_ie_all=1
for _p in 0/env/1 1/env/1 2/env/2; do
  case "$_ie_patch" in *"{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/${_p}\"}"*) ;; *) _ie_all=0 ;; esac
done
[ "$_ie_all" = 1 ] && ok "…from EVERY container that carries it — the portal and both gate sidecars" \
  || bad "the key is removed from every container that carries it" "patch: ${_ie_patch}"
[ "$(grep_in "$_ie_log" -c ' patch deployment ')" = "1" ] && ok "…in ONE patch (one new ReplicaSet, one rollout)" \
  || bad "the removal is one patch" "kubectl saw: ${_ie_log}"
case "$_ie_patch" in '[{"op":"test","path":"/metadata/resourceVersion","value":"918273"}'*)
    ok "…guarded FIRST on the resourceVersion that was measured" ;;
  *) bad "the patch is guarded on the measured resourceVersion" "patch: ${_ie_patch}" ;; esac
case "$_ie_patch" in *'{"op":"test","path":"/spec/template/spec/containers/0/env/1/name","value":"PluginCatalog__RegistryToken"},{"op":"remove","path":"/spec/template/spec/containers/0/env/1"}'*)
    ok "…and each removal on the entry's NAME, immediately before it" ;;
  *) bad "each removal is guarded on the entry's name" "patch: ${_ie_patch}" ;; esac
case "$_ie_patch" in *RegistryUrl*|*ClaudeCode*|*DOTNET_*|*MESH_*) bad "only the retired key is touched" "patch: ${_ie_patch}" ;;
  *) ok "…and nothing but the retired key is touched" ;; esac
case "$_ie_out" in *"::hosting:: inline_env_retired=1"*) ok "…and the count it reports comes after the read-back" ;;
  *) bad "the retired count is reported" "said: ${_ie_out}" ;; esac

# 🚨 The refusals — every one BEFORE any write.
ie differ "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "a shadow that DIFFERS is refused — removing the entry would change the value the portal reads" \
  || bad "a DIFFER is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"DIFFER (inline 31 bytes, secret/memex-portal-keyvault 39 bytes)"*) ok "…reporting both lengths and the verdict, never a value" ;;
  *) bad "the DIFFER refusal reports lengths" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"
ie_no_value "…and prints no value either"

ie base "PluginCatalog__RegistryToken=memex-portal-secrets"
[ "$_ie_rc" -ne 0 ] && ok "a record naming a shadow the pod would NOT fall through to is refused" \
  || bad "a wrong recorded shadow is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"would fall through to secret/memex-portal-keyvault"*) ok "…naming the source that actually wins (the LAST envFrom that carries the key)" ;;
  *) bad "the wrong-shadow refusal names the winner" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ie base "Features__Ai__Clis__ClaudeCode=memex-portal-config"
[ "$_ie_rc" -ne 0 ] && ok "a SOLE-source entry is refused — removing it would blank the key" \
  || bad "a sole source is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"SOLE source"*) ok "…saying so" ;; *) bad "the sole-source refusal says so" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ie base "PluginCatalog__RegistryUrl=memex-portal-config"
[ "$_ie_rc" -ne 0 ] && ok "a key the ConfigMap renders EMPTY is refused as DIFFER, not blanked (#3201's RegistryUrl)" \
  || bad "an empty-rendered key is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"DIFFER (inline 32 bytes, configmap/memex-portal-config 0 bytes)"*) ok "…naming both lengths" ;;
  *) bad "the empty-rendered refusal names both lengths" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ie base "$IE_TOKEN Features__Ai__Clis__ClaudeCode=memex-portal-config"
[ "$_ie_rc" -ne 0 ] && ok "one refused key refuses the whole run" || bad "one refused key refuses the run" "exited 0: ${_ie_out}"
ie_no_patch "…so nothing is retired halfway — not even the key that measured EQUAL"

ie rolling "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "a Deployment mid-rollout is refused — the patch would supersede the rollout in flight" \
  || bad "a mid-rollout Deployment is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"a rollout is in progress"*"1 updated"*) ok "…naming what is not settled" ;;
  *) bad "the rollout refusal names what is unsettled" "said: ${_ie_out}" ;; esac
case "$_ie_log" in *"get secret"*) bad "…before any Secret is read" "kubectl saw: ${_ie_log}" ;; *) ok "…before any Secret is read" ;; esac
ie_no_patch "…and writes nothing"

# 🚨 MeshWeaver.Plugins#2776 — a Reconcile that HANDS its re-apply's rollout to the control plane
# meets that rollout at the very next step, so the refusal above failed every such Reconcile that
# carried a retired entry. The plan says the rollout is its own with --fold-into-rollout; the
# removal then rides the rollout in flight. Same fixture as the refusal above: the negative control
# for this arm IS that refusal.
IE_FLAGS=--fold-into-rollout ie rolling "$IE_TOKEN"
[ "$_ie_rc" -eq 0 ] && ok "--fold-into-rollout: the plan's OWN handed-off rollout is folded into, not refused (Plugins#2776)" \
  || bad "--fold-into-rollout folds into the plan's own rollout" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"FOLDED into it"*"::hosting:: inline_env_folded_generation=43"*) ok "…saying so, and naming the generation it folded into" ;;
  *) bad "the fold is reported with its generation" "said: ${_ie_out}" ;; esac
case "$_ie_out" in *"PluginCatalog__RegistryToken  EQUAL (len 31)"*) ok "…after the SAME equality measurement as a settled run" ;;
  *) bad "a folded run still measures the equality" "said: ${_ie_out}" ;; esac
[ "$(grep_in "$_ie_log" -c ' patch deployment ')" = "1" ] && ok "…in one guarded patch" \
  || bad "a folded run patches once" "kubectl saw: ${_ie_log}"
ie_no_value "…and no value is printed, patched or passed in an argv"

IE_FLAGS=--fold-into-rollout ie paused "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "--fold-into-rollout still refuses a PAUSED Deployment — a pause is a deliberate hold" \
  || bad "a paused Deployment is refused even when folding" "exited 0: ${_ie_out}"
case "$_ie_out" in *"is PAUSED"*) ok "…saying so" ;; *) bad "the paused refusal says so" "said: ${_ie_out}" ;; esac
case "$_ie_log" in *"get secret"*) bad "…before any Secret is read" "kubectl saw: ${_ie_log}" ;; *) ok "…before any Secret is read" ;; esac
ie_no_patch "…and writes nothing"

IE_FLAGS=--fold-into-rollout ie differ "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "--fold-into-rollout relaxes ONLY the rollout check — a DIFFER is still refused" \
  || bad "folding does not bypass the equality" "exited 0: ${_ie_out}"
ie_no_patch "…and writes nothing"

ie valuefrom "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "a valueFrom reference is refused — it names its own source and is not a shadow" \
  || bad "a valueFrom entry is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"valueFrom"*) ok "…saying so" ;; *) bad "the valueFrom refusal says so" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ie stuck "$IE_TOKEN"
[ "$_ie_rc" -ne 0 ] && ok "a patch the API accepted but that did not take is a FAILED step, not a pass" \
  || bad "an ineffective patch fails" "exited 0: ${_ie_out}"
case "$_ie_out" in *"still carries"*) ok "…naming what is still there (read back)" ;;
  *) bad "the read-back failure names what is left" "said: ${_ie_out}" ;; esac

ie absent "$IE_TOKEN"
[ "$_ie_rc" -eq 0 ] && ok "a key no container carries any more is a successful no-op (idempotent plan step)" \
  || bad "an already-retired key is a no-op" "exited ${_ie_rc}: ${_ie_out}"
ie_no_patch "…that writes nothing, so it rolls nothing"
case "$_ie_out" in *"::hosting:: inline_env_retired=0"*"::hosting:: inline_env_absent=1"*) ok "…and says so" ;;
  *) bad "the no-op says so" "said: ${_ie_out}" ;; esac

# A dry run measures for real, narrates the patch and writes nothing.
ie base "$IE_TOKEN" HOSTING_DRY_RUN=true
[ "$_ie_rc" -eq 0 ] && ok "a dry run succeeds" || bad "a dry run succeeds" "exited ${_ie_rc}: ${_ie_out}"
ie_no_patch "a dry run writes nothing"
case "$_ie_out" in *"DRY-RUN would run"*"patch deployment"*) ok "…narrates the patch it would write" ;;
  *) bad "a dry run narrates the patch" "said: ${_ie_out}" ;; esac
case "$_ie_out" in *"::hosting:: inline_env_retire=dry-run"*) ok "…and never claims a retirement" ;;
  *) bad "a dry run never claims a retirement" "said: ${_ie_out}" ;; esac
ie_no_value "…still printing no value"

echo
echo "── hosting-inline-env-retire --remove-despite-difference: a DECLARED removal onto the ConfigMap value ──"
# The record may declare that one retired entry goes although its ConfigMap twin differs
# (inlineEnv[].removeDespiteDifference + shadowedValue). The plan passes both values; the command
# must find exactly those in the cluster, must fall through to a ConfigMap, and then removes the entry
# in the same guarded patch. `--verify-reads` is the read-back after the rollout. Fixture values are
# placeholders under git.example.invalid; the legacy one is what the pod carries inline.
IE_RD_KEY="PluginCatalog__Sources__1__RepoPath"
IE_RD_LEGACY="https://git.example.invalid/acme/legacy"
IE_RD_CANON="https://git.example.invalid/acme/canonical"
ierd() {  # ierd <scenario> <args…> — runs the command with explicit args; sets $_ie_out $_ie_rc $_ie_log $_ie_patch
  local scenario="$1"
  shift
  _ie_state="$(mktemp -d)"
  _ie_out="$(env ${IE_ENVX:-} PATH="$IE_STUBS:$PATH" HOSTING_IE_FIXTURE="$IE_FIXTURES/$scenario" HOSTING_IE_BASE="$IE_FIXTURES/base" \
    HOSTING_IE_STATE="$_ie_state" hosting-inline-env-retire --namespace memex "$@" 2>&1)"; _ie_rc=$?
  _ie_log="$(cat "$_ie_state/log" 2>/dev/null || true)"
  _ie_patch="$(cat "$_ie_state/patch" 2>/dev/null || true)"
  rm -rf "$_ie_state"
}
IE_RD=(--remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-inline "$IE_RD_LEGACY" --expect-shadow "$IE_RD_CANON")
IE_VR=(--verify-reads "$IE_RD_KEY=memex-portal-config" --expect-shadow "$IE_RD_CANON")

# The argument refusals — none reaches kubectl.
_ie_args_state="$(mktemp -d)"
IE_ENV=(env "PATH=$IE_STUBS:$PATH" "HOSTING_IE_FIXTURE=$IE_FIXTURES/despite" "HOSTING_IE_BASE=$IE_FIXTURES/base" "HOSTING_IE_STATE=$_ie_args_state")
refuses "despite: needs --expect-inline" "needs --expect-inline" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-shadow "$IE_RD_CANON"
refuses "despite: needs --expect-shadow" "needs --expect-shadow" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-inline "$IE_RD_LEGACY"
refuses "despite: never mixed with --retire" "never combined with --retire" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex "${IE_RD[@]}" --retire "$IE_TOKEN"
refuses "despite: one key per run" "exactly one key" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex "${IE_RD[@]}" --remove-despite-difference "Other__Key=memex-portal-config"
refuses "despite and the read-back are separate steps" "separate steps" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex "${IE_RD[@]}" --verify-reads "$IE_RD_KEY=memex-portal-config"
refuses_hard "despite: a value that is not a plain token" "is not a plain token" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-inline 'x;rm -rf /' --expect-shadow "$IE_RD_CANON"
refuses "the expect flags never reach a plain --retire" "belong to --remove-despite-difference" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex --retire "$IE_TOKEN" --expect-shadow "$IE_RD_CANON"
refuses "despite: --rollout-handed-off is refused on a removal (it belongs to the read-back)" "belongs to --verify-reads" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex "${IE_RD[@]}" --rollout-handed-off
refuses "the read-back takes no --expect-inline" "takes no --expect-inline" \
  "${IE_ENV[@]}" hosting-inline-env-retire --namespace memex "${IE_VR[@]}" --expect-inline "$IE_RD_LEGACY"
case "$(cat "$_ie_args_state/log" 2>/dev/null)" in
  "") ok "…and no argument refusal ever reached kubectl" ;;
  *)  bad "no argument refusal reaches kubectl" "kubectl saw: $(cat "$_ie_args_state/log")" ;;
esac
rm -rf "$_ie_args_state"

# NEGATIVE CONTROL: the same fixture through the ordinary --retire is refused as DIFFER — the
# declaration is what makes the difference acceptable, nothing else.
ie despite "$IE_RD_KEY=memex-portal-config"
[ "$_ie_rc" -ne 0 ] && ok "control: without the declaration the same entry is refused as DIFFER" \
  || bad "control: a plain --retire refuses the differing entry" "exited 0: ${_ie_out}"
ie_no_patch "…and writes nothing"

ierd despite "${IE_RD[@]}"
[ "$_ie_rc" -eq 0 ] && ok "despite: a DECLARED differing entry is removed when both values match the plan" \
  || bad "despite: the declared removal succeeds" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"DIFFER as DECLARED"*"configmap/memex-portal-config"*) ok "…saying the difference was declared, naming the ConfigMap" ;;
  *) bad "despite: the verdict names the declaration" "said: ${_ie_out}" ;; esac
case "$_ie_patch" in *"{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/env/1\"}"*) ok "…removing that one entry in a guarded patch" ;;
  *) bad "despite: the entry is removed" "patch: ${_ie_patch}" ;; esac
case "$_ie_patch" in '[{"op":"test","path":"/metadata/resourceVersion","value":"5150"}'*) ok "…guarded on the measured resourceVersion" ;;
  *) bad "despite: the patch is guarded" "patch: ${_ie_patch}" ;; esac
case "$_ie_out" in *"::hosting:: inline_env_retired=1"*"::hosting:: inline_env_removed_despite_difference=1"*) ok "…and reports it, after the read-back" ;;
  *) bad "despite: the counts are reported" "said: ${_ie_out}" ;; esac
case "$_ie_out" in *"$IE_RD_LEGACY"*|*"$IE_RD_CANON"*) bad "despite: no value is printed" "said: ${_ie_out}" ;;
  *) ok "…printing lengths, never a value" ;; esac

ierd despite --remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-inline "https://git.example.invalid/acme/elsewhere" --expect-shadow "$IE_RD_CANON"
[ "$_ie_rc" -ne 0 ] && ok "despite: a live inline value other than the plan's is refused" \
  || bad "despite: an inline mismatch is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"not the one the plan removes"*) ok "…saying so" ;; *) bad "despite: the inline mismatch says so" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ierd despite --remove-despite-difference "$IE_RD_KEY=memex-portal-config" --expect-inline "$IE_RD_LEGACY" --expect-shadow "https://git.example.invalid/acme/elsewhere"
[ "$_ie_rc" -ne 0 ] && ok "despite: a ConfigMap value other than the plan's is refused" \
  || bad "despite: a ConfigMap mismatch is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"not the value the plan says then applies"*) ok "…saying so" ;; *) bad "despite: the ConfigMap mismatch says so" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ierd despite-no-twin "${IE_RD[@]}"
[ "$_ie_rc" -ne 0 ] && ok "despite: an entry whose ConfigMap twin is ABSENT is refused — removing it would drop the value" \
  || bad "despite: a missing twin is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"SOLE source"*) ok "…as the sole source of its key" ;; *) bad "despite: the missing twin is named" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ierd base --remove-despite-difference "$IE_TOKEN" --expect-inline "fake-inline-registry-token-0001" --expect-shadow "fake-rotated-registry-token-0001"
[ "$_ie_rc" -ne 0 ] && ok "despite: an entry that falls through to a SECRET is refused — only a ConfigMap twin qualifies" \
  || bad "despite: a Secret twin is refused" "exited 0: ${_ie_out}"
case "$_ie_out" in *"not a ConfigMap"*) ok "…saying so" ;; *) bad "despite: the Secret refusal says so" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ierd rolling --remove-despite-difference "$IE_TOKEN" --expect-inline "x" --expect-shadow "y"
[ "$_ie_rc" -ne 0 ] && ok "despite: still refused mid-rollout (no --fold-into-rollout)" \
  || bad "despite: a mid-rollout Deployment is refused" "exited 0: ${_ie_out}"
ie_no_patch "…and writes nothing"

IE_ENVX=HOSTING_DRY_RUN=true ierd despite "${IE_RD[@]}"
[ "$_ie_rc" -eq 0 ] && ok "despite: a dry run measures and succeeds" || bad "despite: a dry run succeeds" "exited ${_ie_rc}: ${_ie_out}"
ie_no_patch "…writing nothing"
case "$_ie_out" in *"::hosting:: inline_env_removed_despite_difference=0"*"::hosting:: inline_env_retire=dry-run"*) ok "…and claims no removal" ;;
  *) bad "despite: a dry run claims no removal" "said: ${_ie_out}" ;; esac

# The read-back.
ierd despite-after "${IE_VR[@]}"
[ "$_ie_rc" -eq 0 ] && ok "read-back: a settled Deployment whose pods all started without the entry reads the ConfigMap" \
  || bad "read-back: the settled clean case passes" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"::hosting:: inline_env_reads_configmap=2"*"::hosting:: inline_env_pods_pending=0"*"::hosting:: inline_env_pods_terminating=1"*) ok "…counting the two live pods, and the terminating one apart, never hidden" ;;
  *) bad "read-back: the counts are reported" "said: ${_ie_out}" ;; esac
ie_no_patch "…and writes nothing"

ierd despite-stale-pod "${IE_VR[@]}"
[ "$_ie_rc" -ne 0 ] && ok "read-back: a live pod that still carries the entry fails the read-back" \
  || bad "read-back: a stale pod fails" "exited 0: ${_ie_out}"
case "$_ie_out" in *"memex-portal-old"*) ok "…naming the pod" ;; *) bad "read-back: the stale pod is named" "said: ${_ie_out}" ;; esac

ierd despite-template-kept "${IE_VR[@]}"
[ "$_ie_rc" -ne 0 ] && ok "read-back: a template that still carries the entry fails" \
  || bad "read-back: a kept template entry fails" "exited 0: ${_ie_out}"

ierd despite-cm-moved "${IE_VR[@]}"
[ "$_ie_rc" -ne 0 ] && ok "read-back: a ConfigMap that no longer carries the declared value fails" \
  || bad "read-back: a moved ConfigMap fails" "exited 0: ${_ie_out}"

ierd despite-rolling "${IE_VR[@]}"
[ "$_ie_rc" -ne 0 ] && ok "read-back: an unsettled Deployment fails when the plan waited for the rollout" \
  || bad "read-back: an unsettled Deployment fails without the hand-off" "exited 0: ${_ie_out}"

ierd despite-rolling "${IE_VR[@]}" --rollout-handed-off
[ "$_ie_rc" -eq 0 ] && ok "read-back: under a hand-off the template and ConfigMap are proved, the rest counted" \
  || bad "read-back: a handed-off rollout is accepted" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"::hosting:: inline_env_reads_configmap=1"*"::hosting:: inline_env_pods_pending=1"*) ok "…counting the pod still to be replaced, never claiming it" ;;
  *) bad "read-back: the pending pod is counted" "said: ${_ie_out}" ;; esac

IE_ENVX=HOSTING_DRY_RUN=true ierd despite "${IE_VR[@]}"
[ "$_ie_rc" -eq 0 ] && ok "read-back: in a dry run there is nothing to read back" || bad "read-back: a dry run passes" "exited ${_ie_rc}: ${_ie_out}"
case "$_ie_out" in *"::hosting:: inline_env_verify=dry-run"*) ok "…and it says so" ;;
  *) bad "read-back: the dry run says so" "said: ${_ie_out}" ;; esac
unset IE_ENVX

echo
echo "── hosting-volume-retire: a retired LIVE-ONLY volume leaves, once nothing renders it or reads its path ──"
# The volume twin of hosting-inline-env-retire (memex stuck rolls, 2026-11-10: a live-only Secret volume
# `hosting-jobrunner-token` that every roll copied forward after its Secret was deleted). The stub answers the
# Deployment, the release manifest and the configuration sources from a per-scenario fixture (falling back to
# fixtures/volume-retire/base) and RECORDS the patch, so the decisions — refuse a volume the chart renders,
# refuse a path a container still reads (its own spec, or a ConfigMap/Secret it reads), refuse a mount the
# record does not describe, refuse mid-rollout unless folded, remove the volume and EVERY mount in one guarded
# patch, read it back — are asserted without a cluster. Every invocation runs with the stubs FIRST on PATH.
VR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/volume-retire" && pwd)"
VR_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/volume-retire" && pwd)"
VR_TOKEN="hosting-jobrunner-token=/var/run/secrets/hosting-operator"
_vr_args_state="$(mktemp -d)"
VR_ENV=(env "PATH=$VR_STUBS:$PATH" "HOSTING_VR_FIXTURE=$VR_FIXTURES/base" "HOSTING_VR_BASE=$VR_FIXTURES/base" "HOSTING_VR_STATE=$_vr_args_state")
vr() {  # vr <scenario> "<volume=path> […]" [env…] — sets $_vr_out $_vr_rc $_vr_log $_vr_patch
  local scenario="$1" pairs="$2" pair
  shift 2
  local retire=()
  for pair in $pairs; do retire+=(--retire "$pair"); done
  _vr_state="$(mktemp -d)"
  _vr_out="$(env "$@" PATH="$VR_STUBS:$PATH" HOSTING_VR_FIXTURE="$VR_FIXTURES/$scenario" HOSTING_VR_BASE="$VR_FIXTURES/base" \
    HOSTING_VR_STATE="$_vr_state" hosting-volume-retire --namespace memex --release memex "${retire[@]}" ${VR_FLAGS:-} 2>&1)"; _vr_rc=$?
  _vr_log="$(cat "$_vr_state/log" 2>/dev/null || true)"
  _vr_patch="$(cat "$_vr_state/patch" 2>/dev/null || true)"
  rm -rf "$_vr_state"
}
vr_no_patch() {  # the run wrote nothing to the Deployment
  case "$_vr_log" in *" patch deployment "*) bad "$1" "kubectl saw a patch: ${_vr_log}" ;; *) ok "$1" ;; esac
}

refuses "volume-retire needs --namespace" "missing required flag --namespace" \
  "${VR_ENV[@]}" hosting-volume-retire --release memex --retire "$VR_TOKEN"
refuses "volume-retire needs --release (the chart's truth it measures against)" "missing required flag --release" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --retire "$VR_TOKEN"
refuses "volume-retire needs a --retire" "missing required flag --retire" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex
refuses "volume-retire needs <volume>=<mount path>" "is not <volume>=<mount path>" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire hosting-jobrunner-token
refuses "volume-retire refuses a volume named twice" "named twice" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire "$VR_TOKEN" --retire "$VR_TOKEN"
refuses "volume-retire refuses the root as a mount path" "is '/'" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire hosting-jobrunner-token=/
refuses_hard "volume-retire volume with a metacharacter" "is not a DNS label" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire 'v;kubectl delete deploy --all=/x'
refuses_hard "volume-retire path with a metacharacter or '..'" "is not a plain absolute path" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire 'hosting-jobrunner-token=/var/../etc'
refuses_hard "volume-retire relative path" "is not a plain absolute path" \
  "${VR_ENV[@]}" hosting-volume-retire --namespace memex --release memex --retire 'hosting-jobrunner-token=var/run'
case "$(cat "$_vr_args_state/log" 2>/dev/null)" in
  "") ok "…and no argument refusal ever reached kubectl or helm" ;;
  *) bad "argument refusals reach no cluster" "saw: $(cat "$_vr_args_state/log")" ;;
esac
rm -rf "$_vr_args_state"

# The exact incident shape: the live-only Secret volume, mounted by the portal AND an init container.
vr base "$VR_TOKEN"
[ "$_vr_rc" -eq 0 ] && case "$_vr_out" in *"::hosting:: volume_retired=1"*"::hosting:: volume_absent=0"*) true ;; *) false ;; esac \
  && ok "a live-only volume the record retires, read by nothing, is removed and READ BACK (volume_retired=1)" \
  || bad "live-only volume retired" "rc ${_vr_rc}: ${_vr_out}"
case "$_vr_out" in *"hosting-jobrunner-token  live-only (release memex does not render it), mounted at /var/run/secrets/hosting-operator on: memex-portal, wait-for-db; no container reads"*) ok "…naming what it measured: live-only, where, by whom, read by nothing" ;;
  *) bad "the measurement is narrated" "said: ${_vr_out}" ;; esac
_vr_ops="$(printf '%s' "$_vr_patch" | jq -r '.[] | "\(.op) \(.path)"' 2>/dev/null | tr '\n' ';')"
case "$_vr_ops" in "test /metadata/resourceVersion;test /spec/template/spec/containers/0/volumeMounts/1/name;remove /spec/template/spec/containers/0/volumeMounts/1;test /spec/template/spec/initContainers/0/volumeMounts/0/name;remove /spec/template/spec/initContainers/0/volumeMounts/0;test /spec/template/spec/volumes/1/name;remove /spec/template/spec/volumes/1;")
  ok "…in ONE patch guarded on resourceVersion and every entry's name: both mounts, then the volume" ;;
  *) bad "the patch removes every mount and the volume, guarded" "ops: ${_vr_ops} patch: ${_vr_patch}" ;; esac
case "$_vr_patch" in *"/data"*|*"memex-kv-secrets"*) bad "only the retired volume is touched" "patch: ${_vr_patch}" ;;
  *) ok "…and touches nothing else (the data claim and the CSI volume stay)" ;; esac

# Negative control: each refusal below is the SAME run with one fact changed — and each writes nothing.
vr rendered "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"is RENDERED by release memex"*) true ;; *) false ;; esac \
  && ok "a volume the release's manifest renders is the chart's, not live-only — refused" || bad "a rendered volume is refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"
vr readenv "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"READS     /var/run/secrets/hosting-operator: container memex-portal env.0.value"*"still reads /var/run/secrets/hosting-operator"*) true ;; *) false ;; esac \
  && ok "a container whose own env still names the path refuses, naming the container and where" || bad "a path read by env is refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"
vr readsecret "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"READS     /var/run/secrets/hosting-operator: container memex-portal through secret/memex-portal-keyvault key Hosting__JobRunner__TokenFile"*) true ;; *) false ;; esac \
  && ok "a path read through a Secret the container reads (envFrom) refuses, naming the Secret and the KEY" || bad "a path read via a Secret is refused" "rc ${_vr_rc}: ${_vr_out}"
case "${_vr_out}${_vr_log}" in *NEVER-PRINTED*) bad "a Secret's value is never printed" "out: ${_vr_out}" ;; *) ok "…never its value" ;; esac
vr_no_patch "…and writes nothing"
vr sibling "$VR_TOKEN"
[ "$_vr_rc" -eq 0 ] && case "$_vr_out" in *"READS"*) false ;; *"::hosting:: volume_retired=1"*) true ;; *) false ;; esac \
  && ok "negative control: a SIBLING path (…/hosting-operator-2, /mnt/…/hosting-operator) is not a read of the path — only the path itself or a file under it is" \
  || bad "sibling paths are not reads" "rc ${_vr_rc}: ${_vr_out}"
vr base "hosting-jobrunner-token=/var/run/secrets/elsewhere"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"container memex-portal mounts it at /var/run/secrets/hosting-operator"*) true ;; *) false ;; esac \
  && ok "a record whose mount path is not where the pod mounts it describes a different volume — refused" || bad "a mismatched path is refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"
vr base "$VR_TOKEN" MW_VR_HELM_FAIL=1
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"could not read the manifest of release 'memex'"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "no release manifest means 'live-only' is UNKNOWN — refused, never assumed" || bad "no manifest refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"
vr rolling "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"a rollout is in progress"*) true ;; *) false ;; esac \
  && ok "a rollout in flight is refused — a removal would supersede it" || bad "mid-rollout refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"
VR_FLAGS="--fold-into-rollout" vr rolling "$VR_TOKEN"
[ "$_vr_rc" -eq 0 ] && case "$_vr_out" in *"::hosting:: volume_folded_generation=13"*"::hosting:: volume_retired=1"*) true ;; *) false ;; esac \
  && ok "…unless the plan folds it into its OWN handed-off rollout (--fold-into-rollout)" || bad "fold into own rollout" "rc ${_vr_rc}: ${_vr_out}"
VR_FLAGS="--fold-into-rollout" vr paused "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"is PAUSED"*) true ;; *) false ;; esac \
  && ok "a PAUSED Deployment is refused, even folded" || bad "paused refused" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"

vr stuck "$VR_TOKEN"
[ "$_vr_rc" -ne 0 ] && case "$_vr_out" in *"still carries volume hosting-jobrunner-token"*) true ;; *) false ;; esac \
  && ok "a patch the API accepted but that did not take is a FAILED step, naming what is left" || bad "an ineffective patch fails" "rc ${_vr_rc}: ${_vr_out}"
vr absent "$VR_TOKEN"
[ "$_vr_rc" -eq 0 ] && case "$_vr_out" in *"::hosting:: volume_retired=0"*"::hosting:: volume_absent=1"*) true ;; *) false ;; esac \
  && ok "a volume the template no longer carries is a successful no-op (idempotent plan step)" || bad "already retired is a no-op" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…that writes nothing, so it rolls nothing"
vr base "$VR_TOKEN" HOSTING_DRY_RUN=true
[ "$_vr_rc" -eq 0 ] && case "$_vr_out" in *"DRY-RUN would run"*"patch deployment"*"::hosting:: volume_retire=dry-run"*) true ;; *) false ;; esac \
  && ok "a dry run measures for real, narrates the patch and never claims a retirement" || bad "dry run" "rc ${_vr_rc}: ${_vr_out}"
vr_no_patch "…and writes nothing"

echo
echo "── hosting-kv-synced: a newly mapped vault key reaches the PROCESS, not only the Secret ──"
# MeshWeaver.Plugins#2778 — the CSI driver adds a key to an EXISTING synced Secret only on a rotation
# pass, after the re-apply's pods resolved envFrom: a Reconcile reported Healthy while the key it was
# run for was absent from every process (build, 2026-09-26). The stub answers the Secret (keys and
# its last data write), the Deployment's selector and its pods' start times; every fixture value is
# a fake, and no arm may print one.
KS_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-synced" && pwd)"
ks() {  # ks [env…] -- <args…> — sets $_ks_out $_ks_rc $_ks_log $_ks_restarted
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _ks_state="$(mktemp -d)"
  _ks_out="$(env "${envs[@]}" PATH="$KS_STUBS:$PATH" HOSTING_KS_STATE="$_ks_state" HOSTING_KV_SYNC_INTERVAL=1 \
    hosting-kv-synced --namespace build "$@" 2>&1)"; _ks_rc=$?
  _ks_log="$(cat "$_ks_state/log" 2>/dev/null || true)"
  _ks_restarted=no; [ -f "$_ks_state/restarted" ] && _ks_restarted=yes
  rm -rf "$_ks_state"
}
KS_ARGS=(--secret build-portal-keyvault --key Hosting__PlatformWebhookSecret --key Hosting__ControlInbox__Secret)

# THE build case: the key is in the Secret NOW, but the rotation wrote it (19:33) after the pods the
# waited re-apply started (19:31) — "present now" proves nothing about them.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret Hosting__ControlInbox__Secret" HOSTING_KS_WRITTEN=2026-09-26T19:33:10Z \
   HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z 2026-09-26T19:34:02Z" -- "${KS_ARGS[@]}"
[ "$_ks_rc" -eq 0 ] && [ "$_ks_restarted" = yes ] && ok "a pod that started BEFORE the Secret's last write is restarted, though the key is there now (Plugins#2778)" \
  || bad "a pod predating the key's sync is restarted" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"
case "$_ks_out" in *"memex-portal-deployment-abc-1 started before"*"::hosting:: kv_synced_restart=true"*) ok "…naming the stale pod and reporting the restart" ;;
  *) bad "the stale pod is named" "said: ${_ks_out}" ;; esac
case "$_ks_out" in *abc-2*started\ before*) bad "…and not the pod that started after the write" "said: ${_ks_out}" ;; *) ok "…and not the pod that started after the write" ;; esac

# Negative control: the same keys, written long before every pod started — nothing to do.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret Hosting__ControlInbox__Secret" HOSTING_KS_WRITTEN=2026-09-20T08:00:00Z \
   HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z 2026-09-26T19:34:02Z" -- "${KS_ARGS[@]}"
[ "$_ks_rc" -eq 0 ] && [ "$_ks_restarted" = no ] && ok "every pod started after the Secret's last write → no restart (the common case is a no-op)" \
  || bad "an unchanged key set rolls nothing" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"
case "$_ks_out" in *"::hosting:: kv_synced_restart=false"*) ok "…and says so" ;; *) bad "no-restart is reported" "said: ${_ks_out}" ;; esac

# Under a HAND-OFF the step runs before the rotation pass: it waits for the key, then restarts.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret" HOSTING_KS_LATE_KEYS="Hosting__ControlInbox__Secret" HOSTING_KS_LATE_AFTER=3 \
   HOSTING_KS_WRITTEN=2026-09-26T19:33:10Z HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z" -- "${KS_ARGS[@]}"
[ "$_ks_rc" -eq 0 ] && [ "$_ks_restarted" = yes ] && ok "a key not yet synced is WAITED for, then the pods that predate it are restarted" \
  || bad "a late key is waited for" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"
case "$_ks_out" in *"waiting   1 declared key(s)"*"build-portal-keyvault:Hosting__ControlInbox__Secret"*"::hosting:: kv_synced_waited=1"*) ok "…naming the key it waited for" ;;
  *) bad "the waited key is named" "said: ${_ks_out}" ;; esac

# 2026-10-17 (pg3, control): the rotation added the key but managedFields still named the Secret's FIRST
# write, older than every pod — the step waited, saw the key, called every pod current and restarted
# nothing. A waited key is dated by when the step SAW it, so the pods that predate that restart.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret" HOSTING_KS_LATE_KEYS="Hosting__ControlInbox__Secret" HOSTING_KS_LATE_AFTER=3 \
   HOSTING_KS_WRITTEN=2026-09-20T08:00:00Z HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z" -- "${KS_ARGS[@]}"
[ "$_ks_rc" -eq 0 ] && [ "$_ks_restarted" = yes ] && ok "a waited key restarts the pods that predate it, though managedFields still name an older write" \
  || bad "a waited key restarts despite a stale managedFields time" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"

# A key that never arrives is a FAILED step — and the pods are NOT restarted onto the same gap.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret" HOSTING_KS_WRITTEN=2026-09-26T19:33:10Z HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z" \
   HOSTING_KV_SYNC_SECONDS=2 -- "${KS_ARGS[@]}"
[ "$_ks_rc" -ne 0 ] && [ "$_ks_restarted" = no ] && ok "a key the driver never syncs fails the step, and nothing is restarted onto the gap" \
  || bad "a never-synced key fails" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"
case "$_ks_out" in *"still lack: build-portal-keyvault:Hosting__ControlInbox__Secret"*) ok "…naming the missing key" ;; *) bad "the missing key is named" "said: ${_ks_out}" ;; esac

# A refused read is REFUSED, never "absent" (#4722) — and never a wait.
ks HOSTING_KS_SECRET_FORBIDDEN=1 -- "${KS_ARGS[@]}"
[ "$_ks_rc" -ne 0 ] && ok "a Forbidden secret read is a refusal" || bad "Forbidden refuses" "exited 0: ${_ks_out}"
case "$_ks_out" in *"REFUSED, not absent"*) ok "…saying REFUSED, not absent" ;; *) bad "the refusal is not read as absent" "said: ${_ks_out}" ;; esac

# Names only: no fake value ever reaches the output or an argv.
ks HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret Hosting__ControlInbox__Secret" HOSTING_KS_WRITTEN=2026-09-26T19:33:10Z \
   HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z" -- "${KS_ARGS[@]}"
case "$_ks_out$_ks_log" in *ZmFrZS1ub3QtYS12YWx1ZQ*|*fake-not-a-value*) bad "no value is printed or passed" "out: ${_ks_out}" ;; *) ok "no value is printed or passed in an argv" ;; esac

# A dry run decides, narrates the restart, and changes nothing.
ks HOSTING_DRY_RUN=true HOSTING_KS_KEYS="Hosting__PlatformWebhookSecret Hosting__ControlInbox__Secret" HOSTING_KS_WRITTEN=2026-09-26T19:33:10Z \
   HOSTING_KS_POD_STARTS="2026-09-26T19:31:36Z" -- "${KS_ARGS[@]}"
[ "$_ks_rc" -eq 0 ] && [ "$_ks_restarted" = no ] && ok "a dry run restarts nothing" || bad "dry run is inert" "rc=${_ks_rc} restarted=${_ks_restarted}: ${_ks_out}"
case "$_ks_out" in *"DRY-RUN would run: kubectl -n build rollout restart"*"kv_synced_restart=dry-run"*) ok "…and narrates the restart it would make" ;;
  *) bad "dry run narrates" "said: ${_ks_out}" ;; esac

refuses_hard "kv-synced needs a --secret before a --key" "comes before any --secret" \
  env PATH="$KS_STUBS:$PATH" HOSTING_KS_STATE=/nonexistent hosting-kv-synced --namespace build --key K
refuses_hard "kv-synced refuses a key with a metacharacter" "is not a plain environment-variable name" \
  env PATH="$KS_STUBS:$PATH" HOSTING_KS_STATE=/nonexistent hosting-kv-synced --namespace build --secret s --key 'K;id'
unset _ks_out _ks_rc _ks_log _ks_restarted _ks_state

echo "── hosting-kv-rotate refuses under an inline shadow ──────────────"
# MeshWeaver#3201 / Plugins#1593: an inline `env:` entry outranks every envFrom, so a rotation that
# lands the new key in the vault and the synced Secret leaves the pods presenting the OLD one — and
# the registry deletes the old key's index entry the moment it adopts the new hash
# (MeshWeaverInstanceService.AdoptKeyHash → DeleteIndex). A 401 storm behind a green rotation. The
# rotation therefore measures the Deployment first, and refuses BEFORE anything is minted. Both a
# kubectl and an az stub lead PATH: the control case really does reach the vault write, and the az
# stub refuses it without recording the argv that carries the minted key.
KVR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-rotate" && pwd)"
# The stand-in REGISTRY (stubs/registry/curl): the real two-slot rules — current + staged — over a
# state file of key HASHES. The fixture keys are fake placeholders; the stub never logs one.
REG_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/registry" && pwd)"
_sha() { printf '%s' "$1" | sha256sum | cut -c1-64; }
LIVE_KEY_HASH="$(_sha fake-inline-registry-token-0001)"      # memex-portal-keyvault — what the pods present
OUTRANKED_HASH="$(_sha fake-chart-secret-token-OUTRANKED)"   # memex-portal-secrets — the third key
VAULT_KEY_HASH="$(_sha fake-vault-staged-token-0002)"        # a key an earlier rotation put in the vault
reg_state() {  # reg_state <normal|absent|old> [extra "<hash> <instance> <slot>" lines…] — sets $_reg
  _reg="$(mktemp -d)"
  printf '%s\n' "$1" > "$_reg/mode"; shift
  { printf '%s memex current\n%s crm-old current\n' "$LIVE_KEY_HASH" "$OUTRANKED_HASH"
    for line in "$@"; do printf '%s\n' "$line"; done; } > "$_reg/keys"
  : > "$_reg/log"
}
kvr() {  # kvr <inline-env scenario> — sets $_kvr_out $_kvr_rc $_kvr_az $_kvr_reg
  _kvr_state="$(mktemp -d)"
  reg_state normal
  _kvr_out="$(env PATH="$REG_STUBS:$KVR_STUBS:$IE_STUBS:$PATH" HOSTING_IE_FIXTURE="$IE_FIXTURES/$1" HOSTING_IE_BASE="$IE_FIXTURES/base" \
    HOSTING_IE_STATE="$_kvr_state" HOSTING_REG_STATE="$_reg" HOSTING_KV_SYNC_ATTEMPTS=1 HOSTING_KV_SYNC_INTERVAL=0 \
    hosting-kv-rotate --vault V --prefix memex- --namespace memex --synced-secret memex-portal-keyvault \
      --registry-url https://registry.test --instance-id memex 2>&1)"; _kvr_rc=$?
  _kvr_az="$(cat "$_kvr_state/az.log" 2>/dev/null || true)"
  _kvr_reg="$(cat "$_reg/log" 2>/dev/null || true)"
  rm -rf "$_kvr_state" "$_reg"
}
kvr base
[ "$_kvr_rc" -ne 0 ] && ok "a rotation with the key set INLINE on the Deployment is refused" \
  || bad "an inline shadow refuses the rotation" "exited 0: ${_kvr_out}"
case "$_kvr_out" in *"PluginCatalog__RegistryToken is set INLINE on memex-portal, python-gate, node-gate"*"RetireInlineEnv"*)
    ok "…naming every container that carries it and the prior step (RetireInlineEnv)" ;;
  *) bad "the shadow refusal names the containers and the prior step" "said: ${_kvr_out}" ;; esac
case "$_kvr_out" in *"::hosting::"*) bad "…before anything is reported" "said: ${_kvr_out}" ;;
  *) ok "…before anything is reported — no key_hash line" ;; esac
[ -z "$_kvr_reg" ] && ok "…and before the registry is even asked" \
  || bad "an inline shadow refuses before the registry is asked" "registry saw: ${_kvr_reg}"
[ -z "$_kvr_az" ] && ok "…and before anything is minted or stored (no az call at all)" \
  || bad "nothing is stored under a refusal" "az saw: ${_kvr_az}"
kvr absent
case "$_kvr_out" in *"set INLINE"*) bad "CONTROL: the same Deployment WITHOUT the inline entry passes the shadow check" "said: ${_kvr_out}" ;;
  *) ok "CONTROL: the same Deployment WITHOUT the inline entry passes the shadow check" ;; esac
case "$_kvr_az" in "az keyvault secret"*) ok "…and reaches the vault write (the az stub refuses it, so nothing is stored)" ;;
  *) bad "the control reaches the vault write" "az saw: '${_kvr_az}', said: ${_kvr_out}" ;; esac
case "$_kvr_out" in *mwi_*) bad "…without ever printing the minted key" "said: ${_kvr_out}" ;;
  *) ok "…without ever printing the minted key" ;; esac

echo
echo "── the rotation asks the REGISTRY before it mints (MeshWeaver#2802) ──"
# The defect this section pins. The rotation used to mint and STORE the key first and let the control
# plane adopt its hash afterwards — through whatever IInstanceKeyRegistry the control instance's hub
# resolved, which is not the registry (the instances live only in memex.meshweaver.cloud's store). The
# adoption failed AFTER Key Vault held a key nothing accepted, and the Job restarted the pods anyway:
# the next restart presented a key the registry never adopted. Now the registry is asked first, the
# vault is written last, and every failure in between leaves the key the pods present authenticating.
rot() {  # rot <inline-env fixture> [VAR=value …] — a real (non-dry) rotation against the stubs
  local fixture="$1"; shift
  _rot_state="$(mktemp -d)"
  _rot_out="$(env PATH="$REG_STUBS:$KVR_STUBS:$IE_STUBS:$PATH" HOSTING_IE_FIXTURE="$IE_FIXTURES/$fixture" \
    HOSTING_IE_BASE="$IE_FIXTURES/base" HOSTING_IE_STATE="$_rot_state" HOSTING_REG_STATE="$_reg" \
    HOSTING_KV_SYNC_ATTEMPTS=1 HOSTING_KV_SYNC_INTERVAL=0 "$@" \
    hosting-kv-rotate --vault V --object PluginCatalog-RegistryToken --namespace memex \
      --synced-secret memex-portal-keyvault --registry-url https://registry.test --instance-id memex 2>&1)"; _rot_rc=$?
  _rot_az="$(cat "$_rot_state/az.log" 2>/dev/null || true)"
  _rot_reg="$(cat "$_reg/log" 2>/dev/null || true)"
  rm -rf "$_rot_state"
}
never_minted() {  # never_minted <what> — no hash reported, no vault write, nothing staged
  case "$_rot_out" in *"::hosting:: key_hash="*) bad "$1: no key hash is reported" "said: ${_rot_out}" ;;
    *) ok "$1: no key hash is reported" ;; esac
  case "$_rot_az" in *"secret set"*) bad "$1: Key Vault is never written" "az saw: ${_rot_az}" ;;
    *) ok "$1: Key Vault is never written" ;; esac
  case "$_rot_reg" in *"/key/stage"*) bad "$1: nothing is staged" "registry saw: ${_rot_reg}" ;;
    *) ok "$1: nothing is staged" ;; esac
}
no_value_printed() {  # no_value_printed <output> <what>
  case "$1" in *mwi_*|*fake-inline-registry*|*fake-vault-staged*|*fake-chart-secret*|*nobody-holds*)
      bad "$2" "a key value appeared: $1" ;;
    *) ok "$2" ;; esac
}
holds() {  # holds <what> <line> — the registry's key file carries that exact line
  if grep -qx "$2" "$_reg/keys"; then ok "$1"; else bad "$1" "keys: $(tr '\n' ';' < "$_reg/keys")"; fi
}
lacks() {  # lacks <what> <pattern>
  if grep -q "$2" "$_reg/keys"; then bad "$1" "keys: $(tr '\n' ';' < "$_reg/keys")"; else ok "$1"; fi
}

# 🚨 THE CONTROL-INSTANCE CASE: a portal that does not hold the instance answers 401 to its key.
reg_state absent
rot absent
[ "$_rot_rc" -ne 0 ] && ok "a registry that does not hold the instance refuses the rotation" \
  || bad "a registry that does not hold the instance refuses the rotation" "exited 0: ${_rot_out}"
case "$_rot_out" in *"does not accept the key"*"Nothing was minted"*) ok "…saying so, and that nothing was minted" ;;
  *) bad "the no-instance refusal says so" "said: ${_rot_out}" ;; esac
never_minted "no instance at the registry"
rm -rf "$_reg"

reg_state old
rot absent
case "$_rot_out" in *"older than MeshWeaver#2802"*) ok "a registry without the key surface refuses, naming the roll it needs" ;;
  *) bad "a registry without the key surface refuses" "said: ${_rot_out}" ;; esac
never_minted "no key surface"
rm -rf "$_reg"

reg_state normal
printf '%s someone-else current\n' "$LIVE_KEY_HASH" > "$_reg/keys"
rot absent
case "$_rot_out" in *"belongs to instance 'someone-else'"*) ok "a key of ANOTHER instance refuses, naming it" ;;
  *) bad "a key of another instance refuses" "said: ${_rot_out}" ;; esac
never_minted "the wrong instance"
rm -rf "$_reg"

# CONTROL: a registry that holds the instance — the rotation reaches the vault, in the right order.
reg_state normal
rot absent
case "$_rot_reg" in *"GET /api/instances/self current"*"POST /api/instances/self/key/stage current"*"GET /api/instances/self staged"*)
    ok "CONTROL: asks the registry, stages the hash with the current key, proves the new key — in that order" ;;
  *) bad "the registry is asked, then staged, then the new key proven" "registry saw: ${_rot_reg}" ;; esac
case "$_rot_out" in *"::hosting:: key_hash="*"::hosting:: key_staged=1"*) ok "…reports the hash and that it is staged" ;;
  *) bad "the staged hash is reported" "said: ${_rot_out}" ;; esac
case "$_rot_az" in *"az keyvault secret set"*) ok "…and only then reaches the vault write (refused by the stub)" ;;
  *) bad "the vault write comes after the proof" "az saw: ${_rot_az}" ;; esac
case "$_rot_out" in *"Key Vault is unchanged"*) ok "…whose failure says Key Vault is unchanged" ;;
  *) bad "a failed vault write states the vault's state" "said: ${_rot_out}" ;; esac
holds "…while the key the pods present still authenticates" "${LIVE_KEY_HASH} memex current"
if grep -q ' memex staged$' "$_reg/keys"; then ok "…beside the staged one"; else bad "the new key is staged" "keys: $(cat "$_reg/keys")"; fi
no_value_printed "$_rot_out" "…and no key value is ever printed"
rm -rf "$_reg"

# The vault IS written but the Secret never catches up: nothing is retired, and it says so.
reg_state normal
rot absent HOSTING_AZ_ACCEPT_SET=1
case "$_rot_out" in *"Key Vault now holds the NEW key"*"has NOT been retired"*"pods were NOT restarted"*)
    ok "a sync that never arrives fails naming the vault, the registry and the pods' state" ;;
  *) bad "a failed sync states what it left behind" "said: ${_rot_out}" ;; esac
case "$_rot_out" in *"kv_rotated=1"*) bad "…and never claims the rotation" "said: ${_rot_out}" ;;
  *) ok "…and never claims the rotation" ;; esac
holds "…with the previous key still authenticating" "${LIVE_KEY_HASH} memex current"
rm -rf "$_reg"

# A rotation already in flight whose key is IN THE VAULT is RESUMED — never replaced.
reg_state normal "${VAULT_KEY_HASH} memex staged"
rot absent HOSTING_KV_VAULT_VALUE=fake-vault-staged-token-0002
case "$_rot_out" in *"::hosting:: key_resumed=1"*) ok "a key an earlier rotation left in the vault is RESUMED" ;;
  *) bad "an in-flight rotation is resumed" "said: ${_rot_out}" ;; esac
case "$_rot_out" in *"step=Mint a new instance key"*) bad "…without minting another" "said: ${_rot_out}" ;;
  *) ok "…without minting another" ;; esac
case "$_rot_az" in *"secret set"*) bad "…or writing the vault" "az saw: ${_rot_az}" ;; *) ok "…or writing the vault" ;; esac
holds "…leaving the staged key the vault holds staged" "${VAULT_KEY_HASH} memex staged"
rm -rf "$_reg"
reg_state normal "${VAULT_KEY_HASH} memex staged"
rot rotated HOSTING_KV_VAULT_VALUE=fake-vault-staged-token-0002
[ "$_rot_rc" -eq 0 ] && ok "…and once the Secret carries it, the resume completes for the restart and commit to finish" \
  || bad "a resumed rotation whose Secret caught up completes" "exited ${_rot_rc}: ${_rot_out}"
rm -rf "$_reg"

reg_state normal "$(_sha nobody-holds-this) memex staged"
rot absent HOSTING_KV_VAULT_VALUE=fake-vault-staged-token-0002
case "$_rot_out" in *"nobody holds it"*) ok "a staged key in neither the vault nor the Secret is replaced by a new stage" ;;
  *) bad "an orphaned staged key is replaced" "said: ${_rot_out}" ;; esac
lacks "…and stops authenticating" "^$(_sha nobody-holds-this) "
rm -rf "$_reg"

reg_state normal "${VAULT_KEY_HASH} memex staged"
rot absent
case "$_rot_out" in *"could not be read"*) ok "a staged key with an unreadable vault refuses rather than guessing" ;;
  *) bad "an unreadable vault refuses" "said: ${_rot_out}" ;; esac
never_minted "an unreadable vault"
rm -rf "$_reg"

echo
echo "── hosting-registry-key commit: retire the old key only when the new one is proven ──"
regkey() {  # regkey <inline-env fixture> <args…> — sets $_rk_out $_rk_rc $_rk_reg
  local fixture="$1" rk_state; shift
  rk_state="$(mktemp -d)"
  _rk_out="$(env PATH="$REG_STUBS:$IE_STUBS:$PATH" HOSTING_IE_FIXTURE="$IE_FIXTURES/$fixture" HOSTING_IE_BASE="$IE_FIXTURES/base" \
    HOSTING_IE_STATE="$rk_state" HOSTING_REG_STATE="$_reg" hosting-registry-key "$@" 2>&1)"; _rk_rc=$?
  _rk_reg="$(cat "$_reg/log" 2>/dev/null || true)"
  rm -rf "$rk_state"
}
COMMIT=(commit --registry-url https://registry.test --instance-id memex --namespace memex --synced-secret memex-portal-keyvault)

reg_state normal "${VAULT_KEY_HASH} memex staged"
regkey rotated "${COMMIT[@]}"
[ "$_rk_rc" -eq 0 ] && ok "a Secret carrying the staged key commits it" || bad "the staged key commits" "exited ${_rk_rc}: ${_rk_out}"
case "$_rk_out" in *"::hosting:: key_committed=1"*) ok "…and says so" ;; *) bad "a commit is reported" "said: ${_rk_out}" ;; esac
holds "…the new key is now current" "${VAULT_KEY_HASH} memex current"
lacks "…and the previous key no longer authenticates" "^${LIVE_KEY_HASH} "
no_value_printed "$_rk_out" "…printing no key"
rm -rf "$_reg"

reg_state normal "${VAULT_KEY_HASH} memex staged"
regkey absent "${COMMIT[@]}"
case "$_rk_out" in *"still carries the PREVIOUS key"*"Nothing was retired"*) ok "a Secret still carrying the previous key refuses the commit" ;;
  *) bad "a commit refuses when the new key never reached the Secret" "said: ${_rk_out}" ;; esac
case "$_rk_reg" in *"/key/commit"*) bad "…without asking the registry to commit" "registry saw: ${_rk_reg}" ;;
  *) ok "…without asking the registry to commit" ;; esac
holds "…so the key the pods present still authenticates" "${LIVE_KEY_HASH} memex current"
holds "…and the staged one too" "${VAULT_KEY_HASH} memex staged"
rm -rf "$_reg"

reg_state normal
regkey absent "${COMMIT[@]}"
case "$_rk_out" in *"::hosting:: key_committed=already"*) ok "a commit with nothing staged is an idempotent repeat" ;;
  *) bad "a repeated commit is idempotent" "said: ${_rk_out}" ;; esac
rm -rf "$_reg"

reg_state absent
regkey absent "${COMMIT[@]}"
[ "$_rk_rc" -ne 0 ] && ok "a registry that rejects the pods' key fails the commit" || bad "a rejected key fails the commit" "exited 0: ${_rk_out}"
rm -rf "$_reg"

echo
echo "── hosting-registry-key revoke: a key stops authenticating, nobody reads its value ──"
REVOKE=(revoke --registry-url https://registry.test --namespace memex --secret memex-portal-secrets
  --key PluginCatalog__RegistryToken --live-secret memex-portal-keyvault)

reg_state normal
regkey absent "${REVOKE[@]}"
[ "$_rk_rc" -eq 0 ] && ok "the outranked key in the chart Secret is revoked" || bad "the outranked key is revoked" "exited ${_rk_rc}: ${_rk_out}"
case "$_rk_out" in *"::hosting:: revoked_instance=crm-old"*"::hosting:: key_revoked=1"*) ok "…naming the instance it belonged to" ;;
  *) bad "a revocation names the instance" "said: ${_rk_out}" ;; esac
lacks "…and the registry no longer accepts it" "^${OUTRANKED_HASH} "
holds "…while the key the pods present still authenticates" "${LIVE_KEY_HASH} memex current"
case "$_rk_reg" in *"POST /api/instances/self/key/revoke current"*"GET /api/instances/self none"*) ok "…proven by reading it back as refused" ;;
  *) bad "a revocation is read back" "registry saw: ${_rk_reg}" ;; esac
no_value_printed "$_rk_out" "…printing no key"
rm -rf "$_reg"

reg_state normal
regkey absent revoke --registry-url https://registry.test --namespace memex --secret memex-portal-keyvault \
  --key PluginCatalog__RegistryToken --live-secret memex-portal-keyvault
case "$_rk_out" in *"SAME key"*"ROTATED"*) ok "revoking the key the pods present is refused — it is rotated, never revoked" ;;
  *) bad "the live key is never revoked" "said: ${_rk_out}" ;; esac
[ -z "$_rk_reg" ] && ok "…before the registry is asked" || bad "the live-key refusal asks nothing" "registry saw: ${_rk_reg}"
holds "…so it still authenticates" "${LIVE_KEY_HASH} memex current"
rm -rf "$_reg"

# 🚨 An inline env: entry for the key means the pods present a value no Secret here describes:
# both verbs refuse before the registry is asked (Copilot review on Plugins#1683).
reg_state normal
regkey base "${REVOKE[@]}"
case "$_rk_out" in *"set INLINE on memex-portal, python-gate, node-gate"*"Nothing was changed"*)
    ok "a revocation under an inline shadow of the live key is refused, naming every container" ;;
  *) bad "a revocation under an inline shadow is refused" "said: ${_rk_out}" ;; esac
[ -z "$_rk_reg" ] && ok "…before the registry is asked" || bad "the inline refusal asks nothing" "registry saw: ${_rk_reg}"
holds "…so the outranked key still authenticates" "${OUTRANKED_HASH} crm-old current"
rm -rf "$_reg"
reg_state normal "${VAULT_KEY_HASH} memex staged"
regkey base "${COMMIT[@]}"
case "$_rk_out" in *"set INLINE"*"would retire the key the pods actually present"*)
    ok "a commit under an inline shadow is refused" ;;
  *) bad "a commit under an inline shadow is refused" "said: ${_rk_out}" ;; esac
holds "…retiring nothing" "${LIVE_KEY_HASH} memex current"
rm -rf "$_reg"

reg_state normal
grep -v ' crm-old ' "$_reg/keys" > "$_reg/keys.new"; mv "$_reg/keys.new" "$_reg/keys"
regkey absent "${REVOKE[@]}"
case "$_rk_out" in *"::hosting:: key_revoked=already"*) ok "a key the registry already refuses is reported revoked, idempotently" ;;
  *) bad "revoking a dead key is idempotent" "said: ${_rk_out}" ;; esac
rm -rf "$_reg"

echo
echo "── hosting-audit: what lives only on the cluster ─────────────────"
# The stubs are NOT mocks of helm/kubectl — they answer the audit's read-only calls from fixture
# files so the DETECTION can be asserted without a cluster. What a fixture cannot prove (that a
# real `helm get manifest | kubectl apply --dry-run=client` round-trips YAML) is proven by the
# first real audit, same as every other command here.
STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs" && pwd)"
FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/audit" && pwd)"

refuses "audit needs --namespace"           "missing required flag --namespace" hosting-audit --release r
refuses "audit needs --release"             "missing required flag --release"   hosting-audit --namespace n
refuses "audit rejects unknown flags"       "unknown argument"                  hosting-audit --namespace n --release r --nope 1
refuses_hard "audit namespace with a metacharacter" "is not a plain name" \
  hosting-audit --namespace 'n; kubectl delete ns --all' --release r
refuses "audit refuses when the release does not exist" "no helm release" \
  env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/missing" hosting-audit --namespace memex --release memex
# 🚨 A kind the audit may not LIST is a kind it must not report as clean — Forbidden is fatal and
# names the ClusterRole to widen, it never degrades to "nothing of that kind".
refuses "audit refuses a kind it may not read" "ClusterRole" \
  env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/forbidden" hosting-audit --namespace memex --release memex

# The drifting namespace: every category detected, by NAME, and no VALUE ever printed.
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/drift" \
  hosting-audit --namespace memex --release memex 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "a drifting audit still exits 0 (drift is a finding, not a failed run)" \
  || bad "a drifting audit exits 0" "exited ${rc}: ${out}"
case "$out" in *"::hosting:: audit_verdict=drift"*) ok "drift is the verdict" ;;
  *) bad "drift is the verdict" "said: ${out}" ;; esac
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if [ -z "$report" ]; then
  bad "the report rides an ::hosting:: audit= line" "no decodable audit= line in: ${out}"
else
  ok "the report rides an ::hosting:: audit= line"
  check_report() {  # check_report <what> <jq predicate over the report>
    if printf '%s' "$report" | jq -e "$2" >/dev/null 2>&1; then ok "$1"; else
      bad "$1" "predicate '$2' false for: $(printf '%s' "$report" | jq -c . 2>/dev/null)"; fi
  }
  check_report "env patches are found by name"       '.envLiveOnly | index("PluginCatalog__RegistryToken") and index("EMAIL__CLIENTSECRET")'
  check_report "a manifest-only env is the same edit" '.envManifestOnly == ["RENDERED_ONLY"]'
  check_report "envFrom / volumes / mounts patches"   '(.envFromLiveOnly == ["memex-extra-secret"]) and (.volumesLiveOnly == ["memex-content"]) and (.mountsLiveOnly == ["/mnt/content"])'
  check_report "sidecar containers are found"         '.containersLiveOnly == ["node-gate","python-gate"]'
  check_report "pod-spec patches are found"           '[.podSpecDiffs[].field] | index(".spec.replicas") and index(".spec.template.spec.nodeSelector")'
  check_report "a lifecycle patch is reported with its strings REDACTED" '(.podSpecDiffs | map(select(.field | endswith(".lifecycle")))) as $l | ($l | length) == 1 and ($l[0].live | contains("…")) and (($l[0].live | contains("lifecycle-cmd")) | not)'
  check_report "live-edited ConfigMap keys are found" '.configMaps[0] | (.liveOnlyKeys | index("Portal__ReactAppUrl")) and (.differingKeys == ["Email__Enabled"])'
  check_report "unmanaged objects group by kind"      '.unmanagedObjects | map(select(.kind == "CronJob")) | .[0].names == ["assembly-cache-prune"]'
  check_report "owned/helm/SA-token/CSI objects are excluded" '[.unmanagedObjects[].names[]] | (index("assembly-cache-prune-29123456") or index("sh.helm.release.v1.memex.v42") or index("memex-kv-secrets") or index("memex-portal-sa-token") or index("default")) | not'
  check_report "the hook Job is chart-managed"        '[.unmanagedObjects[].names[]] | index("memex-migration") | not'
  check_report "unmanaged secrets the pod reads"      '.unmanagedSecrets == ["memex-email-secret","memex-extra-secret"]'
  check_report "plain secret-shaped entries, all containers" '.plainSecretEntries | index("env:memex-portal:PluginCatalog__RegistryToken") and index("env:node-gate:GATE_API_KEY") and index("configmap:memex-portal-config/Hosting__ModuleReportSecret")'
  check_report "the audited revision is recorded"     '.helmRevision == 42 and .managedObjectCount == 6'
  # The record's volumes reach helm as the release's persistence values; a claim below its declared
  # size is a finding of its own. content matches (64Gi = 64Gi) and postgres names no claim, so
  # exactly ONE entry — and it carries the two sizes, never a value of anything.
  check_report "a claim below the record's size is a finding" \
    '.volumeCapacityBelowRecord == [{"volume":"data","claimName":"memex-data","declared":"128Gi","live":"16Gi"}]'
  check_report "…counted in the total"                 '.findingCount == (.envLiveOnly|length) + (.envManifestOnly|length) + (.envFromLiveOnly|length) + (.volumesLiveOnly|length) + (.mountsLiveOnly|length) + (.containersLiveOnly|length) + (.podAnnotationsLiveOnly|length) + (.podSpecDiffs|length) + ([.configMaps[] | (.liveOnlyKeys|length) + (.manifestOnlyKeys|length) + (.differingKeys|length) + (if .missingLive then 1 else 0 end)] | add) + ([.unmanagedObjects[].names | length] | add) + (.unmanagedSecrets|length) + (.plainSecretEntries|length) + (.volumeCapacityBelowRecord|length)'
fi
case "$out" in *"volume below record     data (memex-data): live=16Gi record=128Gi"*) ok "the human summary names the claim and both sizes" ;;
  *) bad "the human summary names the claim" "said: ${out}" ;; esac
# 🚨 The most important assertion of the section: names only. The fixture's secret VALUES must
# never appear anywhere in the output — the report lands on a node a page renders.
case "$out" in
  *"must-never-print"*) bad "the audit never prints a value" "a fixture secret VALUE leaked: ${out}" ;;
  *) ok "the audit never prints a value" ;;
esac

# The clean namespace: verdict clean, zero findings, and a kind the cluster does not serve is
# recorded as skipped — never silently absent, never a finding.
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/clean" \
  hosting-audit --namespace memex --release memex 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "a clean audit exits 0" || bad "a clean audit exits 0" "exited ${rc}: ${out}"
case "$out" in *"::hosting:: audit_verdict=clean"*) ok "clean is the verdict when live matches the manifest" ;;
  *) bad "clean is the verdict" "said: ${out}" ;; esac
case "$out" in *"::hosting:: audit_findings=0"*) ok "…with zero findings" ;;
  *) bad "…with zero findings" "said: ${out}" ;; esac
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if printf '%s' "$report" | jq -e '.skippedKinds == ["scaledobject"]' >/dev/null 2>&1; then
  ok "an unserved kind is recorded as skipped, not silently absent"
else
  bad "an unserved kind is recorded as skipped" "report: $(printf '%s' "$report" | jq -c .skippedKinds 2>/dev/null)"
fi
# The clean fixture declares data at 16Gi and its chart-rendered claim holds 16Gi: at-size is not
# a finding, and the category is PRESENT and empty — a reader must never mistake "absent" for "0".
if printf '%s' "$report" | jq -e '.volumeCapacityBelowRecord == []' >/dev/null 2>&1; then
  ok "a claim at its declared size is not a finding"
else
  bad "a claim at its declared size is not a finding" "report: $(printf '%s' "$report" | jq -c .volumeCapacityBelowRecord 2>/dev/null)"
fi

# The NOISE namespace (Systemorph/Memex#148): what is generated, what another release or a committed
# manifest owns, and which config-key NAMES are credentials. Every rule is held from BOTH sides — the
# noise is gone, and its look-alike that is a real finding is still there.
NOISE="$FIXTURES/noise"
OWNED="$NOISE/committed/assembly-cache-prune.json $NOISE/committed/portal-pvcs.json"
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$NOISE" HOSTING_AUDIT_OWNED_MANIFESTS="$OWNED" \
  hosting-audit --namespace memex --release memex 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "the noise audit exits 0" || bad "the noise audit exits 0" "exited ${rc}: ${out}"
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if [ -z "$report" ]; then
  bad "the noise report rides an ::hosting:: audit= line" "no decodable audit= line in: ${out}"
else
  noise_report() {  # noise_report <what> <jq predicate over the report>
    if printf '%s' "$report" | jq -e "$2" >/dev/null 2>&1; then ok "$1"; else
      bad "$1" "predicate '$2' false for: $(printf '%s' "$report" | jq -c . 2>/dev/null)"; fi
  }
  noise_names='[.unmanagedObjects[].names[]]'
  noise_report "a kubectl restartedAt annotation is no finding" '.podAnnotationsLiveOnly == []'
  noise_report "a COMPLETED memex-migration-roll Job is generated, not a finding" "$noise_names | index(\"memex-migration-roll-3-1-100\") | not"
  noise_report "…a FAILED or RUNNING one still is" "$noise_names | index(\"memex-migration-roll-3-1-101\") and index(\"memex-migration-roll-3-1-102\")"
  noise_report "a cert-manager TLS Secret a live Ingress names is generated" "$noise_names | index(\"memex-tls\") | not"
  noise_report "…an ORPHANED cert-manager Secret and a hand-made TLS Secret still are" "$noise_names | index(\"orphan-tls\") and index(\"hand-tls\")"
  noise_report "the azurefile CSI storage-account Secret is generated" "$noise_names | index(\"azure-storage-account-f45d8e671caa74b96a6c37f-secret\") | not"
  noise_report "…an opaque Secret nobody declares still is" "$noise_names | index(\"hosting-jobrunner-token\")"
  noise_report "…and so is a Secret that only BORROWS the storage-account name (no driver keys)" "$noise_names | index(\"azure-storage-account-lookalike-secret\")"
  noise_report "a sibling helm release's object is owned elsewhere, by name" '.ownedElsewhere | index({"kind":"Deployment","name":"whisper","owner":"helm release memex-whisper"})'
  noise_report "…an object annotated with THIS release the chart no longer renders is still a finding" "$noise_names | index(\"stale-own\")"
  noise_report "a declared committed manifest's objects are owned elsewhere, with the file" '(.ownedElsewhere | index({"kind":"CronJob","name":"assembly-cache-prune","owner":"committed manifest assembly-cache-prune.json"})) and (.ownedElsewhere | index({"kind":"PersistentVolumeClaim","name":"memex-users","owner":"committed manifest portal-pvcs.json"}))'
  noise_report "…an object a declared file names in ANOTHER namespace owns nothing here" "$noise_names | index(\"memex-undeclared\")"
  noise_report "owned-elsewhere objects are not counted as findings" '.findingCount == ([.unmanagedObjects[].names | length] | add) + (.plainSecretEntries | length)'
  noise_report "config keys that only LOOK secret are not flagged (counts, ids, references, flags, operator plumbing, an empty value)" \
    '[.plainSecretEntries[] | select(test("ContextWindowTokens|MaxOutputTokens|Apple__KeyId|RequireInstanceKey|SecretConfigKey|Hosting__Operator__Secret|Hosting__Operator__TokenFile|AZ_POSTGRES_PASSWORD_SECRET|KeyClasses|Bootstrap__Secret"))] == []'
  noise_report "a JDBC connection string with no user, query or properties carries no credential and is not flagged (Systemorph/Memex#1319)" \
    '(.plainSecretEntries | index("configmap:memex-portal-config/MEMEX_JDBCCONNECTIONSTRING") | not) and ([.plainSecretEntries[] | select(startswith("env:") and endswith(":MIGRATION_JDBCCONNECTIONSTRING"))] == [])'
  # 🚨 THE NEGATIVE CONTROL: tightening the name check must not let a real credential through.
  noise_report "…while every REAL credential name still is (api key, client secret, connection string, a JDBC string carrying a password, token, a password under Hosting__Operator__, a bare Secret, a verb-led credential like UseApiKey)" \
    '.plainSecretEntries == ["configmap:memex-portal-config/Authentication__Microsoft__ClientSecret","configmap:memex-portal-config/ConnectionStrings__memex","configmap:memex-portal-config/Hosting__Operator__DatabasePassword","configmap:memex-portal-config/ORLEANS_JDBCCONNECTIONSTRING","configmap:memex-portal-config/OpenAICompatible__ApiKey","configmap:memex-portal-config/PluginCatalog__RegistryToken","configmap:memex-portal-config/Provider__UseApiKey","configmap:memex-portal-config/Webhook__RequiredSecret","configmap:memex-portal-config/Webhook__Secret","env:memex-portal:ORLEANS_JDBCCONNECTIONSTRING"]'
fi
case "$out" in *"owned elsewhere         CronJob/assembly-cache-prune — committed manifest assembly-cache-prune.json"*) ok "the human summary names what is owned elsewhere and by whom" ;;
  *) bad "the human summary names what is owned elsewhere" "said: ${out}" ;; esac
case "$out" in *"must-never-print"*) bad "the noise audit never prints a value" "a fixture VALUE leaked: ${out}" ;;
  *) ok "the noise audit never prints a value" ;; esac
# Without the declaration the same objects are findings again: ownership is DECLARED, never inferred.
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$NOISE" hosting-audit --namespace memex --release memex 2>&1)"
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if printf '%s' "$report" | jq -e '([.unmanagedObjects[].names[]] | index("assembly-cache-prune") and index("memex-users")) and (.ownedElsewhere | map(.owner | startswith("committed")) | any | not)' >/dev/null 2>&1; then
  ok "with no declared manifest, the committed CronJob and PVC are findings (nothing is guessed)"
else
  bad "with no declared manifest, the committed objects are findings" "report: $(printf '%s' "$report" | jq -c '{unmanagedObjects,ownedElsewhere}' 2>/dev/null)"
fi
refuses "a declared manifest that is not a file fails the audit (never silently a finding, never clean)" "not a file" \
  env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$NOISE" HOSTING_AUDIT_OWNED_MANIFESTS="$NOISE/committed/absent.json" \
  hosting-audit --namespace memex --release memex

# -- a Secret a DECLARED committed manifest names is owned elsewhere, also when the pod reads it ------
# Systemorph/Memex#1319: the control instance's Secret hosting-jobrunner-token is declared in a committed
# manifest and mounted by the portal, yet it stayed a finding at every Reconcile: `unmanagedSecrets` never
# consulted the declaration that `unmanagedObjects` honours, so declaring the manifest could not clear it.
# The fixture is that shape. The pod reads the declared token Secret AND one nobody declares; only the
# declared one may leave the findings, and it must stay visible under ownedElsewhere.
OSEC="$FIXTURES/owned-secret"
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$OSEC" HOSTING_AUDIT_OWNED_MANIFESTS="$OSEC/committed/secret-writer.json" \
  hosting-audit --namespace control --release control 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "the owned-secret audit exits 0" || bad "the owned-secret audit exits 0" "exited ${rc}: ${out}"
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if [ -z "$report" ]; then
  bad "the owned-secret report rides an ::hosting:: audit= line" "no decodable audit= line in: ${out}"
else
  osec_report() {  # osec_report <what> <jq predicate over the report>
    if printf '%s' "$report" | jq -e "$2" >/dev/null 2>&1; then ok "$1"; else
      bad "$1" "predicate '$2' false for: $(printf '%s' "$report" | jq -c . 2>/dev/null)"; fi
  }
  osec_report "a Secret the pod reads and a declared committed manifest names is not an unmanaged secret" \
    '(.unmanagedSecrets | index("hosting-jobrunner-token")) == null'
  osec_report "...it is reported as owned elsewhere, by name, with the declaring file" \
    '.ownedElsewhere | index({"kind":"Secret","name":"hosting-jobrunner-token","owner":"committed manifest secret-writer.json"})'
  osec_report "...and so is the ServiceAccount the token belongs to" \
    '.ownedElsewhere | index({"kind":"ServiceAccount","name":"hosting-secret-jobrunner","owner":"committed manifest secret-writer.json"})'
  osec_report "...while a Secret the pod reads that NO declared file names is still an unmanaged secret" \
    '.unmanagedSecrets == ["memex-undeclared-secret"]'
  osec_report "...and that one is the only finding left (owned elsewhere is never counted)" \
    '.findingCount == 1 and .verdict == "drift"'
fi
case "$out" in *"Secret/hosting-jobrunner-token"*"committed manifest secret-writer.json"*) ok "the human summary names the owned Secret and who answers for it" ;;
  *) bad "the human summary names the owned Secret and who answers for it" "said: ${out}" ;; esac
# Without the declaration the same objects are findings again: ownership is DECLARED, never inferred.
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$OSEC" hosting-audit --namespace control --release control 2>&1)"
report="$(printf '%s\n' "$out" | sed -n 's/^::hosting:: audit=//p' | tail -1 | base64 -d 2>/dev/null)"
if printf '%s' "$report" | jq -e '(.unmanagedSecrets == ["hosting-jobrunner-token","memex-undeclared-secret"]) and ([.unmanagedObjects[].names[]] | index("hosting-secret-jobrunner") != null) and (.ownedElsewhere == [])' >/dev/null 2>&1; then
  ok "with no declared manifest, the token Secret and its ServiceAccount are findings (nothing is guessed)"
else
  bad "with no declared manifest, the token Secret and its ServiceAccount are findings" "report: $(printf '%s' "$report" | jq -c '{unmanagedSecrets,unmanagedObjects,ownedElsewhere}' 2>/dev/null)"
fi
# The verdict line names no issue. Systemorph/Memex#148 was closed on 2026-11-25 and the line kept sending
# every reader to it: a tracker that closes must not leave the message pointing at it (Systemorph/Memex#1319).
out="$(env PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/drift" hosting-audit --namespace memex --release memex 2>&1)"
vline="$(grep_in "$out" -m1 'VERDICT: drift')"
if [ -n "$vline" ] && ! grep_in "$vline" -Eq '#[0-9]+'; then
  ok "the drift verdict line carries no issue reference"
else
  bad "the drift verdict line carries no issue reference" "line: ${vline}"
fi
case "$vline" in *"HOSTING_AUDIT_OWNED_MANIFESTS"*) ok "...and names the declaration the audit honours for an object committed elsewhere" ;;
  *) bad "the drift verdict line names the declaration the audit honours" "line: ${vline}" ;; esac

# Read-only: a dry run audits for real — same report, same verdict.
emits "a dry run still audits (read-only)" "::hosting:: audit_verdict=clean" \
  env HOSTING_DRY_RUN=true PATH="$STUBS:$PATH" HOSTING_AUDIT_FIXTURE="$FIXTURES/clean" \
  hosting-audit --namespace memex --release memex

# ── hosting-deploy adopts what the RECORD renders and the cluster already holds ─────────────────
# Measured 2026-09-09 01:20Z on memex: the first Reconcile to reach helm failed with
#   UPGRADE FAILED: … SecretProviderClass "memex-kv" … exists and cannot be imported into the
#   current release: invalid ownership metadata
# because that object was hand-applied before any release and only the record renders it. The
# stubs play a three-resource estate — one absent, one owned, one live without ownership — and
# record every call in order, so the assertions are about WHAT was stamped and WHEN.
echo
echo "── hosting-deploy: adoption before helm ─────────────────────────"
DP_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/deploy" && pwd)"
DP_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/deploy" && pwd)"
_dp_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_dp_dir/"; _dp_log="$_dp_dir/calls.log"; : > "$_dp_log"
_dp_vals="$_dp_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_dp_vals"
_dp_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_dp_dir" HOSTING_DEPLOY_STUB_LOG="$_dp_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_dp_vals" --image cr.example.test/memex-portal-ai:1 2>&1; }
_dp_out="$(_dp_run)"; _dp_rc=$?
[ "$_dp_rc" -eq 0 ] && ok "deploy succeeds against the stubbed estate" || bad "deploy succeeds against the stubbed estate" "exited ${_dp_rc}: ${_dp_out}"
case "$_dp_out" in *"::hosting:: adopted=1"*) ok "exactly the unowned live resource is adopted (adopted=1)" ;;
  *) bad "exactly the unowned live resource is adopted" "said: ${_dp_out}" ;; esac
case "$_dp_out" in *"adoption  1 adopted, 1 already owned, 1 to be created"*) ok "the three outcomes are counted and logged" ;;
  *) bad "the three outcomes are counted and logged" "said: ${_dp_out}" ;; esac
_spc='secretproviderclass.secrets-store.csi.x-k8s.io/memex-kv'
if grep -q "^kubectl -n memex annotate --overwrite ${_spc} meta.helm.sh/release-name=memex meta.helm.sh/release-namespace=memex" "$_dp_log" \
   && grep -q "^kubectl -n memex label --overwrite ${_spc} app.kubernetes.io/managed-by=Helm" "$_dp_log"; then
  ok "the unowned SecretProviderClass gets this release's ownership annotations and label"
else
  bad "the unowned SecretProviderClass gets ownership" "$(cat "$_dp_log")"
fi
grep -q 'annotate --overwrite configmap/\|annotate --overwrite deployment.apps/' "$_dp_log" \
  && bad "an owned or absent resource is never touched" "$(grep 'annotate' "$_dp_log")" \
  || ok "an owned or absent resource is never touched"
_adopt_line="$(grep -n "annotate --overwrite ${_spc}" "$_dp_log" | head -1 | cut -d: -f1)"
_helm_line="$(grep -n '^helm upgrade memex' "$_dp_log" | head -1 | cut -d: -f1)"
if [ -n "$_adopt_line" ] && [ -n "$_helm_line" ] && [ "$_adopt_line" -lt "$_helm_line" ]; then
  ok "adoption happens BEFORE helm upgrade"
else
  bad "adoption happens BEFORE helm upgrade" "adopt at '${_adopt_line}', helm at '${_helm_line}' in: $(cat "$_dp_log")"
fi
# Idempotent: the stub rewrote the live object with its ownership; a second run adopts nothing.
: > "$_dp_log"; _dp_out="$(_dp_run)"
case "$_dp_out" in *"::hosting:: adopted=0"*) ok "a second run adopts nothing (the estate is now owned)" ;;
  *) bad "a second run adopts nothing" "said: ${_dp_out}" ;; esac
# 🚨 Never a takeover: an object owned by ANOTHER release is a refusal, and helm is never reached.
jq '.metadata.labels["app.kubernetes.io/managed-by"]="Helm" | .metadata.annotations["meta.helm.sh/release-name"]="other" | .metadata.annotations["meta.helm.sh/release-namespace"]="memex"' \
  "$DP_FIXTURES/live/secretproviderclass.secrets-store.csi.x-k8s.io_memex-kv.json" > "$_dp_dir/live/secretproviderclass.secrets-store.csi.x-k8s.io_memex-kv.json"
: > "$_dp_log"; _dp_out="$(_dp_run)"; _dp_rc=$?
if [ "$_dp_rc" -ne 0 ] && grep_in "$_dp_out" -q "owned by release 'other'" && ! grep -q '^helm upgrade' "$_dp_log"; then
  ok "an object owned by another release is refused, and helm never runs"
else
  bad "an object owned by another release is refused" "rc=${_dp_rc} out: ${_dp_out} log: $(cat "$_dp_log")"
fi
rm -rf "$_dp_dir"

# ── the rendered manifest never reaches the log (Memex#626) ────────────────────────────────────
# The render carries every value the record and the Key Vault half produce, and this script's output
# IS the job log the mesh copies onto the action node. The render and parse captures used to be `2>&1`,
# so a failure folded whatever the tool had already written to stdout into the die line. The rendered
# manifest here carries a FAKE SAS (made up for this test, never issued); a failing render and a failing
# parse must each name the tool's stderr line, in a real run and in a rehearsal, and never the SAS.
echo
echo "── hosting-deploy: the rendered manifest never reaches the log ──"
_lk_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_lk_dir/"; _lk_log="$_lk_dir/calls.log"; : > "$_lk_log"
_lk_vals="$_lk_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_lk_vals"
_lk_sig='FAKEsig0123456789FAKEsig%2Bxyz%3D'
printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata: { name: memex-portal-deployment }\nspec:\n  template:\n    spec:\n      initContainers:\n        - name: fetch\n          env:\n            - name: MODEL_URL\n              value: "https://acct.blob.core.windows.net/m/m.bin?sv=2026-04-06&sp=r&sig=%s"\n' \
  "$_lk_sig" > "$_lk_dir/rendered.yaml"
_lk_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_lk_dir" HOSTING_DEPLOY_STUB_LOG="$_lk_log" "$@" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_lk_vals" --image cr.example.test/memex-portal-ai:1 2>&1; }
# NEGATIVE CONTROL: the stubbed render really does put the fake SAS on stdout, and a successful run
# still reads it (adoption lists the three fixture resources) — so its absence below is the fix's doing.
_lk_raw="$(env HOSTING_DEPLOY_FIXTURE="$_lk_dir" HOSTING_DEPLOY_STUB_LOG="$_lk_log" HOSTING_DEPLOY_STUB_TEMPLATE_FAILS=true "$DP_STUBS/helm" template x 2>/dev/null)"
case "$_lk_raw" in *"$_lk_sig"*) ok "control: the failing render writes the fake SAS to stdout before it fails" ;;
  *) bad "control: the failing render writes the fake SAS to stdout" "stdout: ${_lk_raw}" ;; esac
for _lk_case in "real:HOSTING_DEPLOY_STUB_TEMPLATE_FAILS=true:stubbed render failure:could not render the chart" \
                "rehearsal:HOSTING_DEPLOY_STUB_TEMPLATE_FAILS=true HOSTING_DRY_RUN=true:stubbed render failure:could not template the chart here" \
                "parse:HOSTING_DEPLOY_STUB_PARSE_FAILS=true:stubbed parse failure:could not list the rendered resources"; do
  IFS=: read -r _lk_name _lk_env _lk_err _lk_said <<<"$_lk_case"
  : > "$_lk_log"
  # shellcheck disable=SC2086  # _lk_env is a list of NAME=value words for env
  _lk_out="$(_lk_run env $_lk_env)"
  if grep_in "$_lk_out" -q "$_lk_said" && grep_in "$_lk_out" -q "$_lk_err" \
     && ! grep_in "$_lk_out" -qF "$_lk_sig" && ! grep_in "$_lk_out" -q 'MODEL_URL'; then
    ok "${_lk_name}: a failure names the tool's stderr line, never the manifest it printed"
  else
    bad "${_lk_name}: a failure names stderr, never the manifest" "out: ${_lk_out}"
  fi
done
rm -rf "$_lk_dir"

# ── hosting-deploy APPLIES; it never waits, and never rolls back a good upgrade ─────────────────
# 🚨 Measured 2026-09-09 02:35-02:51Z on memex (#3782). `--atomic --wait --timeout 15m` DESTROYED a
# correct upgrade: revision 44 had landed with the record's full render and was inside its own
# startup gate (the record budgets 10800s for it) when helm's fixed fifteen minutes expired, and
# --atomic reverted it to revision 43. Slow and broken are indistinguishable to a timer; only
# something watching the rollout can tell them apart. helm now applies and the CALLER observes,
# which is why the applied revision has to come back out.
#
# These cases are that decision, pinned. The first is written against the ARGUMENT LIST rather than
# an outcome on purpose: `--atomic` reappearing is a silent regression that no stubbed run can
# fail on, because a stub always "succeeds" — the flag itself is the defect.
echo
echo "── hosting-deploy: applies without waiting, reports the revision ─"
_ap_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_ap_dir/"; _ap_log="$_ap_dir/calls.log"; : > "$_ap_log"
_ap_vals="$_ap_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_ap_vals"
_ap_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_ap_dir" HOSTING_DEPLOY_STUB_LOG="$_ap_log" "$@" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_ap_vals" --image cr.example.test/memex-portal-ai:1 2>&1; }
_ap_out="$(_ap_run env)"; _ap_rc=$?
_ap_upgrade="$(grep '^helm upgrade' "$_ap_log" | head -1)"
if [ "$_ap_rc" -eq 0 ] && [ -n "$_ap_upgrade" ] \
   && ! grep_in "$_ap_upgrade" -q -- '--atomic' \
   && ! grep_in "$_ap_upgrade" -q -- '--wait' \
   && ! grep_in "$_ap_upgrade" -q -- '--timeout'; then
  ok "helm upgrade carries no --atomic, no --wait and no --timeout"
else
  bad "helm upgrade carries no --atomic/--wait/--timeout" "rc=${_ap_rc} upgrade line: '${_ap_upgrade}' out: ${_ap_out}"
fi
case "$_ap_out" in *"::hosting:: helm_revision=42"*) ok "the applied revision is reported for the caller to observe" ;;
  *) bad "the applied revision is reported" "said: ${_ap_out}" ;; esac
# The revision is READ BACK from helm, not guessed — and read AFTER the apply, or it names the
# revision the upgrade replaced.
_ap_up_line="$(grep -n '^helm upgrade' "$_ap_log" | head -1 | cut -d: -f1)"
_ap_st_line="$(grep -n '^helm status' "$_ap_log" | tail -1 | cut -d: -f1)"
if [ -n "$_ap_up_line" ] && [ -n "$_ap_st_line" ] && [ "$_ap_st_line" -gt "$_ap_up_line" ]; then
  ok "the revision is read back AFTER the apply, never guessed"
else
  bad "the revision is read back after the apply" "upgrade at '${_ap_up_line}', status at '${_ap_st_line}' in: $(cat "$_ap_log")"
fi
# Success here means APPLIED, not rolled out — and it must say so, or a caller reads a tick as a
# finished rollout, which is precisely what #3782 asks never to report.
case "$_ap_out" in *"NOT yet rolled out"*) ok "the log states the rollout has NOT happened yet" ;;
  *) bad "the log states the rollout has not happened yet" "said: ${_ap_out}" ;; esac

# A FAILED upgrade must not claim a rollback that no longer happens, and must name the way forward.
: > "$_ap_log"
_ap_out="$(_ap_run env HOSTING_DEPLOY_STUB_UPGRADE_FAILS=true)"; _ap_rc=$?
if [ "$_ap_rc" -ne 0 ] && grep_in "$_ap_out" -q 'was NOT rolled back' \
   && grep_in "$_ap_out" -q 'helm history' \
   && ! grep_in "$_ap_out" -q 'rolled back by --atomic'; then
  ok "a failed upgrade says it was NOT rolled back and names helm history"
else
  bad "a failed upgrade reports honestly" "rc=${_ap_rc} out: ${_ap_out}"
fi

# 🚨 An apply whose revision cannot be read is a REFUSAL, not a quiet success. Without this the
# script would report a release the caller has no handle on, and "observed" would degrade back to
# "assumed" — the exact regression this change exists to prevent.
printf '{"name":"memex","info":{"status":"deployed"}}\n' > "$_ap_dir/status.json"; : > "$_ap_log"
_ap_out="$(_ap_run env)"; _ap_rc=$?
if [ "$_ap_rc" -ne 0 ] && grep_in "$_ap_out" -q 'returned no revision'; then
  ok "an apply with no readable revision is refused, not reported as done"
else
  bad "an apply with no readable revision is refused" "rc=${_ap_rc} out: ${_ap_out}"
fi
rm -rf "$_ap_dir"

# ── hosting-deploy keeps the RECORD's ingress.tlsSecret ─────────────────────────────────────────
# 🚨 Measured on an enterprise estate's instance, 2026-11-11 from 09:02Z: the record names `keyvault-memex-portal`
# (the Key Vault CSI Secret), the deploy's `--set ingress.tlsSecret=<namespace>-tls` overrode it with
# `memex-tls`, a Secret that did not exist, and nginx served its fake certificate on every ingress.
# `--set` beats `-f`, so the flag itself is the defect — pinned on the argument list.
echo
echo "── hosting-deploy: the record's ingress.tlsSecret survives the flags ─"
_tl_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_tl_dir/"; _tl_log="$_tl_dir/calls.log"
_tl_vals="$_tl_dir/values.yaml"
_tl_run() { : > "$_tl_log"; env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_tl_dir" HOSTING_DEPLOY_STUB_LOG="$_tl_log" "$@" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_tl_vals" --image cr.example.test/memex-portal-ai:1 >/dev/null 2>&1
  grep '^helm upgrade' "$_tl_log" | head -1; }
printf '# GENERATED from the Hosting/Deployment record by HelmValues\ningress:\n  className: "nginx"\n  tlsSecret: "keyvault-memex-portal"\nreplicas:\n  portal: 1\n' > "$_tl_vals"
_tl_up="$(_tl_run env)"
if grep_in "$_tl_up" -q -- 'ingress.tlsSecret=keyvault-memex-portal' && ! grep_in "$_tl_up" -q -- 'ingress.tlsSecret=memex-tls'; then
  ok "a record that names its TLS Secret keeps it (no <namespace>-tls over it)"
else
  bad "the record's ingress.tlsSecret is kept" "upgrade line: '${_tl_up}'"
fi
_tl_up="$(_tl_run env HOSTING_TLS_SECRET=operator-override)"
if grep_in "$_tl_up" -q -- 'ingress.tlsSecret=operator-override'; then
  ok "an explicit HOSTING_TLS_SECRET still wins over the record"
else
  bad "HOSTING_TLS_SECRET wins" "upgrade line: '${_tl_up}'"
fi
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_tl_vals"
_tl_up="$(_tl_run env)"
if grep_in "$_tl_up" -q -- 'ingress.tlsSecret=memex-tls'; then
  ok "values with no ingress block fall back to <namespace>-tls"
else
  bad "the <namespace>-tls fallback" "upgrade line: '${_tl_up}'"
fi
rm -rf "$_tl_dir"

# ── hosting-deploy layers the Key Vault VALUES HALF first, when the record declares one ─────────
# 🚨 MeshWeaver#3780, measured twice on the control instance (helm revisions 44 and 55). The chart's
# own Secrets render from `secrets.<half>.*`, which on an external database live ONLY in the vault
# half `helm-values-<release>` — and this script fed helm the record's secret-free render alone.
# helm replaces a Secret wholesale, so `ConnectionStrings__orleans` became the chart's in-cluster
# default and every new pod died at silo start. The config repo's lane had layered
# `-f vault-values.yaml -f <overlay>` all along. These cases pin the shape that agrees with it:
# the half is read from the vault the record names, layered FIRST so the render wins, never
# echoed, REQUIRED where asked for (an absent half is a refusal before helm, naming capture), and
# absent altogether when the record declares none (a provisioned instance's shape).
echo
echo "── hosting-deploy: the Key Vault values half (#3780) ────────────"
_vh_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_vh_dir/"; _vh_log="$_vh_dir/calls.log"; : > "$_vh_log"
mkdir -p "$_vh_dir/vault"
printf 'secrets:\n  memex_portal:\n    ConnectionStrings__orleans: "Host=pg.example.test;Password=SENTINEL-NEVER-PRINTED"\n' > "$_vh_dir/vault/helm-values-memex"
_vh_vals="$_vh_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 2\n' > "$_vh_vals"
_vh_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_vh_dir" HOSTING_DEPLOY_STUB_LOG="$_vh_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_vh_vals" --image cr.example.test/memex-portal-ai:1 "$@" 2>&1; }
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -eq 0 ] && ok "deploy succeeds when the vault holds the values half" || bad "deploy succeeds when the vault holds the values half" "exited ${_vh_rc}: ${_vh_out}"
grep -q '^az keyvault secret download --vault-name kv-test --name helm-values-memex --file ' "$_vh_log" \
  && ok "the half is read from the vault the record names, under helm-values-<release>" \
  || bad "the half is read from the vault the record names" "$(cat "$_vh_log")"
# ORDER IS THE CONTRACT: vault half first, the record's render LAST — on the upgrade AND on the
# adoption render, or the two would disagree about what the release is.
_vh_layers() { sed -n 's/.* -f \([^ ]*\) -f \([^ ]*\).*/\1 \2/p' <<< "$1"; }
_vh_up="$(_vh_layers "$(grep '^helm upgrade' "$_vh_log" | head -1)")"
_vh_tp="$(_vh_layers "$(grep '^helm template' "$_vh_log" | head -1)")"
_vh_first="${_vh_up%% *}"; _vh_second="${_vh_up##* }"
if [ -n "$_vh_up" ] && [ "$_vh_first" != "$_vh_vals" ] && [ "$_vh_second" = "$_vh_vals" ]; then
  ok "helm upgrade layers the vault half FIRST and the record's render LAST"
else
  bad "helm upgrade layers the vault half first and the record last" "layers: '${_vh_up}' in: $(cat "$_vh_log")"
fi
[ -n "$_vh_tp" ] && [ "$_vh_tp" = "$_vh_up" ] \
  && ok "the adoption render sees the same two layers in the same order" \
  || bad "the adoption render sees the same two layers" "template: '${_vh_tp}' upgrade: '${_vh_up}'"
case "$_vh_out" in *SENTINEL-NEVER-PRINTED*) bad "the values half is never echoed" "the secret value reached the log: ${_vh_out}" ;;
  *) ok "the values half is never echoed" ;; esac
case "$_vh_out" in *"::hosting:: vault_values_bytes="*) ok "only the half's SIZE is reported (::hosting:: vault_values_bytes=)" ;;
  *) bad "only the half's size is reported" "said: ${_vh_out}" ;; esac
[ -n "$_vh_first" ] && [ ! -e "$_vh_first" ] \
  && ok "the half's temp file is removed when the script exits" \
  || bad "the half's temp file is removed on exit" "'${_vh_first}' still exists"
# 🚨 Declared but absent is a REFUSAL, before helm, naming the way forward — never a deploy that
# quietly falls through to the chart's defaults, which is the #3780 boot failure itself.
rm -f "$_vh_dir/vault/helm-values-memex"; : > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
if [ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'helm-values-memex' \
   && grep_in "$_vh_out" -q 'hosting-kv-ensure --values-half' && grep_in "$_vh_out" -q '3780' \
   && ! grep -q '^helm ' "$_vh_log"; then
  ok "a declared half the vault does not hold is refused before helm, naming the governed remedy and #3780"
else
  bad "a declared half the vault does not hold is refused before helm" "rc=${_vh_rc} out: ${_vh_out} log: $(cat "$_vh_log")"
fi
: > "$_vh_dir/vault/helm-values-memex"; : > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
if [ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'EMPTY' && ! grep -q '^helm ' "$_vh_log"; then
  ok "an EMPTY half is refused too — a capture that wrote nothing is not 'no secrets'"
else
  bad "an empty half is refused" "rc=${_vh_rc} out: ${_vh_out}"
fi
# A record that declares NO vault half (vaultValuesKeys empty — every provisioned instance) reads
# nothing from any vault, and the record is the only layer.
: > "$_vh_log"
_vh_out="$(_vh_run)"; _vh_rc=$?
_vh_fs="$(grep '^helm upgrade' "$_vh_log" | head -1 | grep -o ' -f ' | wc -l | tr -d ' ')"
if [ "$_vh_rc" -eq 0 ] && ! grep -q '^az ' "$_vh_log" && [ "$_vh_fs" = "1" ]; then
  ok "without --vault nothing is read from any vault and the record is the only layer"
else
  bad "without --vault the record is the only layer" "rc=${_vh_rc} -f count=${_vh_fs} log: $(cat "$_vh_log")"
fi
# 🚨 Memex#295: the half carries secret FAMILIES only. A structural key in it is refused BEFORE helm
# and named — never layered, because a list the render omits deploys beside the record's own wiring
# (memex 2026-09-25, Job memex-migration-62: duplicate volume "kv-secrets"). Names only, never values.
printf 'extraVolumes:\n- name: kv-secrets\n  csi:\n    driver: secrets-store.csi.k8s.io\npgbackrest:\n  enabled: false\nsecrets:\n  memex_portal:\n    ConnectionStrings__orleans: "SENTINEL-NEVER-PRINTED"\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
if [ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'STRUCTURE' && grep_in "$_vh_out" -q ' extraVolumes' \
   && grep_in "$_vh_out" -q 'hosting-kv-ensure --values-half' && ! grep -q '^helm ' "$_vh_log"; then
  ok "a half carrying a structural key is refused before helm, naming the key and the governed remedy (Memex#295)"
else
  bad "a structural half is refused before helm" "rc=${_vh_rc} out: ${_vh_out} log: $(cat "$_vh_log")"
fi
case "$_vh_out" in *SENTINEL-NEVER-PRINTED*|*secrets-store.csi*) bad "the structural refusal names keys, never values" "a value reached the log: ${_vh_out}" ;;
  *) ok "the structural refusal names keys, never values" ;; esac
printf 'config:\n  memex_portal:\n    Foo: "bar"\nsecrets:\n  memex_portal: {}\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q ' config' && ! grep -q '^helm ' "$_vh_log" \
  && ok "a structural MAP is refused too — it would silently supply every leaf the render omits" \
  || bad "a structural map is refused" "rc=${_vh_rc} out: ${_vh_out}"
# All three families, quoted keys and comments: accepted and layered.
printf '# captured\n"parameters": {}\npgbackrest:\n  enabled: false\nsecrets:\n  memex_portal:\n    X: "y"\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -eq 0 ] && grep -q '^helm upgrade' "$_vh_log" \
  && ok "a half holding only secrets/parameters/pgbackrest is layered" \
  || bad "a families-only half is layered" "rc=${_vh_rc} out: ${_vh_out}"
# A JSON object is read by its keys (jq): families pass, structure is refused.
printf '{"secrets":{"memex_portal":{"X":"y"}}}\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -eq 0 ] && ok "a JSON half holding only a family is layered" || bad "a JSON families-only half is layered" "rc=${_vh_rc} out: ${_vh_out}"
printf '{"secrets":{},"ingress":{"host":"h"}}\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q ' ingress' && ! grep -q '^helm ' "$_vh_log" \
  && ok "a JSON half carrying structure is refused" || bad "a JSON structural half is refused" "rc=${_vh_rc} out: ${_vh_out}"
# 🚨 policy one-values-half-per-release (MeshWeaver#4685): with --vault-keys the half must feed
# EXACTLY the record's declared keys — an undeclared key (a config leaf in a secret family,
# Systemorph/Memex#295) or a missing declared one is refused before helm, by NAME.
printf 'secrets:\n  memex_portal:\n    ConnectionStrings__memex: "CS-SENTINEL-NEVER-PRINTED"\n    memex_postgres_password: "PW-SENTINEL-NEVER-PRINTED"\n  memex_migration:\n    ConnectionStrings__memex: "CS-SENTINEL-NEVER-PRINTED"\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test --vault-keys ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD)"; _vh_rc=$?
[ "$_vh_rc" -eq 0 ] && grep -q '^helm upgrade' "$_vh_log" && grep_in "$_vh_out" -q '::hosting:: vault_values_keys=exact' \
  && ok "a half feeding exactly the declared keys is layered (orleans derived by the chart, the password alias read as MEMEX_PASSWORD)" \
  || bad "an exact half is layered" "rc=${_vh_rc} out: ${_vh_out}"
printf 'secrets:\n  memex_portal:\n    ConnectionStrings__memex: "CS-SENTINEL-NEVER-PRINTED"\n    memex_postgres_password: "PW-SENTINEL-NEVER-PRINTED"\n    Authentication__Google__ClientId: "CID-SENTINEL-NEVER-PRINTED"\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test --vault-keys ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD)"; _vh_rc=$?
if [ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'undeclared: Authentication__Google__ClientId' \
   && grep_in "$_vh_out" -q 'one-values-half-per-release' && ! grep -q '^helm ' "$_vh_log"; then
  ok "a half feeding an UNDECLARED key is refused before helm, naming the key and the policy"
else
  bad "an over-supplying half is refused" "rc=${_vh_rc} out: ${_vh_out}"
fi
case "$_vh_out" in *SENTINEL-NEVER-PRINTED*) bad "the key-set refusal names keys, never values" "a value reached the log: ${_vh_out}" ;;
  *) ok "the key-set refusal names keys, never values" ;; esac
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test --vault-keys ConnectionStrings__memex,ConnectionStrings__orleans,MEMEX_PASSWORD,Authentication__Google__ClientId,Anthropic__ApiKey)"; _vh_rc=$?
[ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'missing: Anthropic__ApiKey' && ! grep -q '^helm ' "$_vh_log" \
  && ok "a half lacking a DECLARED key is refused before helm, naming it" \
  || bad "a half lacking a declared key is refused" "rc=${_vh_rc} out: ${_vh_out}"
# Without --vault-keys the same over-supplying half is layered as before (the plan opts in).
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -eq 0 ] && grep -q '^helm upgrade' "$_vh_log" \
  && ok "without --vault-keys the key set is not judged (the plan passes the record's keys)" \
  || bad "without --vault-keys the half is layered" "rc=${_vh_rc} out: ${_vh_out}"
refuses_hard "--vault-keys without --vault is refused" "no --vault" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace memex --release memex --database memex --values "$_vh_vals" --vault-keys A
refuses_hard "--vault-keys that is not a list of names is refused" "not a comma-separated list" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace memex --release memex --database memex --values "$_vh_vals" --vault kv --vault-keys 'A;id'
# What cannot be read is refused, never assumed clean; a half with no family at all is refused.
printf -- '- secrets\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'cannot be read' && ! grep -q '^helm ' "$_vh_log" \
  && ok "a half whose top level is not a mapping is refused as unreadable" || bad "an unreadable half is refused" "rc=${_vh_rc} out: ${_vh_out}"
printf '# nothing but a comment\n' > "$_vh_dir/vault/helm-values-memex"
: > "$_vh_log"
_vh_out="$(_vh_run --vault kv-test)"; _vh_rc=$?
[ "$_vh_rc" -ne 0 ] && grep_in "$_vh_out" -q 'none of the families' && ! grep -q '^helm ' "$_vh_log" \
  && ok "a half holding none of the families is refused" || bad "a family-less half is refused" "rc=${_vh_rc} out: ${_vh_out}"
refuses_hard "a vault name that is not a plain name is refused before anything runs" "not a plain name" \
  env HOSTING_DRY_RUN=true HOSTING_CHART=/tmp hosting-deploy --namespace memex --release memex --database memex --values "$_vh_vals" --vault 'kv;rm -rf /'
rm -rf "$_vh_dir"

# ── hosting-deploy keeps the RUNNING image when the values carry no portal.image KEY ────────────
# 🚨 Systemorph/Memex#458, measured on fabrikam 2026-09-21 11:25Z. The record names an imagePullSecret
# and pins no tag, so HelmValues rendered `portal:` + `  imagePullSecret:` and NO image. The old
# test (`grep -q '^portal:'`) took that block as "the values carry an image", skipped the keep-running
# read, and helm fell through to the chart default ghcr :latest (3.0.0-rc13, 2026-08-31) — a
# Reconcile, documented never to move the image, rolled the instance back three weeks. These cases
# pin the KEY as the question: a pull-Secret-only block keeps the running image; a real portal.image
# is left to the values; `image:` under ANOTHER block does not count; and with nothing running and
# no image anywhere, the first-install refusal still stands before helm.
echo
echo "── hosting-deploy: keeps the running image unless portal.image is set (Memex#458) ──"
_ki_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_ki_dir/"; _ki_log="$_ki_dir/calls.log"; : > "$_ki_log"
_ki_vals="$_ki_dir/values.yaml"
_ki_running="cr.example.test/memex-portal-ai:3.0.0-ci.9101"
printf '%s' "$_ki_running" > "$_ki_dir/running-image"
_ki_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_ki_dir" HOSTING_DEPLOY_STUB_LOG="$_ki_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_ki_vals" 2>&1; }
# fabrikam's shape: the pull Secret alone under portal:
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  imagePullSecret: "registry-pull"\nselfUpdate:\n  registry: "cr.example.test"\n' > "$_ki_vals"
_ki_out="$(_ki_run)"; _ki_rc=$?
_ki_up="$(grep '^helm upgrade' "$_ki_log" | head -1)"
if [ "$_ki_rc" -eq 0 ] && grep_in "$_ki_up" -q -- "--set portal.image=${_ki_running}" \
   && grep_in "$_ki_up" -q -- "--set migration.image=cr.example.test/memex-migration:3.0.0-ci.9101" \
   && grep_in "$_ki_out" -q "keeping the running ${_ki_running}"; then
  ok "a portal: block carrying only imagePullSecret keeps the RUNNING image (portal + migration)"
else
  bad "a pull-Secret-only portal: block keeps the running image" "rc=${_ki_rc} upgrade: '${_ki_up}' out: ${_ki_out}"
fi
# `image:` under a DIFFERENT top-level block (migration:) is not portal.image.
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  imagePullSecret: "registry-pull"\nmigration:\n  image: "cr.example.test/memex-migration:1"\n' > "$_ki_vals"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
_ki_up="$(grep '^helm upgrade' "$_ki_log" | head -1)"
[ "$_ki_rc" -eq 0 ] && grep_in "$_ki_up" -q -- "--set portal.image=${_ki_running}" \
  && ok "an image: under another block (migration:) does not count as portal.image" \
  || bad "an image: under another block does not count as portal.image" "rc=${_ki_rc} upgrade: '${_ki_up}'"
# An EMPTY portal.image is no image either.
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  image: ""\n  imagePullSecret: "registry-pull"\n' > "$_ki_vals"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
_ki_up="$(grep '^helm upgrade' "$_ki_log" | head -1)"
[ "$_ki_rc" -eq 0 ] && grep_in "$_ki_up" -q -- "--set portal.image=${_ki_running}" \
  && ok "an empty portal.image (\"\") keeps the running image" \
  || bad "an empty portal.image keeps the running image" "rc=${_ki_rc} upgrade: '${_ki_up}'"
# A record that DOES render portal.image (a pinned tag) is left to the values: no override, no read.
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  image: "cr.example.test/memex-portal-ai:7"\n  imagePullSecret: "registry-pull"\nmigration:\n  image: "cr.example.test/memex-migration:7"\n' > "$_ki_vals"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
_ki_up="$(grep '^helm upgrade' "$_ki_log" | head -1)"
# 🚨 It MOVES the image (running 9101 → 7), so the running image IS read now — by the migrate-first
# step (policy roll-migrates-first), which runs the values' own migration image before helm.
_ki_mig="$(grep -n '^hosting-migrate' "$_ki_log" | head -1 | cut -d: -f1)"
_ki_upl="$(grep -n '^helm upgrade' "$_ki_log" | head -1 | cut -d: -f1)"
if [ "$_ki_rc" -eq 0 ] && [ -n "$_ki_up" ] && ! grep_in "$_ki_up" -q -- '--set portal.image=' \
   && grep -q '^hosting-migrate --namespace memex --release memex --image cr.example.test/memex-migration:7$' "$_ki_log" \
   && [ -n "$_ki_mig" ] && [ -n "$_ki_upl" ] && [ "$_ki_mig" -lt "$_ki_upl" ]; then
  ok "a rendered portal.image is left to the values (no --set override), and its migration runs BEFORE helm"
else
  bad "a rendered portal.image is left to the values and migrates first" "rc=${_ki_rc} upgrade: '${_ki_up}' log: $(cat "$_ki_log")"
fi
# Nothing running and no image anywhere: still the first-install refusal, before helm.
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  imagePullSecret: "registry-pull"\n' > "$_ki_vals"; rm -f "$_ki_dir/running-image"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
if [ "$_ki_rc" -ne 0 ] && grep_in "$_ki_out" -q 'no image to deploy' && ! grep -q '^helm upgrade' "$_ki_log"; then
  ok "nothing running and no portal.image is refused before helm — never the chart default"
else
  bad "nothing running and no portal.image is refused before helm" "rc=${_ki_rc} out: ${_ki_out} log: $(cat "$_ki_log")"
fi
# 🚨 The migration image is paired by REGISTRY PATH, never by substituting `memex-portal-ai`. Measured
# on control 2026-10-06 06:05Z: running `…/memex-control:3.0.0-ci.10043`, the substitution was a no-op,
# helm revision 4 rendered the migration Job to run the PORTAL (Job memex-migration-4 Failed), and
# every later Roll refused in hosting-migrate. A repository other than memex-portal-ai keeps the
# running image and pairs `memex-migration` beside it — never the portal image as the migration.
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  imagePullSecret: "registry-pull"\n' > "$_ki_vals"
printf '%s' "cr.example.test/memex-control:3.0.0-ci.10043" > "$_ki_dir/running-image"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
_ki_up="$(grep '^helm upgrade' "$_ki_log" | head -1)"
if [ "$_ki_rc" -eq 0 ] && grep_in "$_ki_up" -q -- "--set portal.image=cr.example.test/memex-control:3.0.0-ci.10043" \
   && grep_in "$_ki_up" -q -- "--set migration.image=cr.example.test/memex-migration:3.0.0-ci.10043" \
   && ! grep_in "$_ki_up" -q -- "--set migration.image=cr.example.test/memex-control"; then
  ok "a non-memex-portal-ai portal (memex-control) pairs memex-migration at its tag — never the portal image as the migration"
else
  bad "memex-control pairs memex-migration, not itself" "rc=${_ki_rc} upgrade: '${_ki_up}' out: ${_ki_out}"
fi
# A digest-pinned running image has no tag to pair: refused before helm, never a guessed migration.
printf '%s' "cr.example.test/memex-control@sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" > "$_ki_dir/running-image"; : > "$_ki_log"
_ki_out="$(_ki_run)"; _ki_rc=$?
if [ "$_ki_rc" -ne 0 ] && grep_in "$_ki_out" -q 'cannot pair a memex-migration image' && ! grep -q '^helm upgrade' "$_ki_log"; then
  ok "a running image with no tag to pair is refused before helm"
else
  bad "a digest-pinned running image is refused before helm" "rc=${_ki_rc} out: ${_ki_out} log: $(cat "$_ki_log")"
fi
rm -rf "$_ki_dir"

# ── hosting-deploy wires the portal's workload identity from the identity it federates to ───────
# 🚨 Systemorph/MeshWeaver.Plugins#2994, measured on the control instance 2026-10-06/07: every
# self-update check failed `CredentialUnavailableException … WorkloadIdentityCredential
# authentication unavailable`. hosting-federate had bound the namespace's ServiceAccount to
# $AZ_PORTAL_IDENTITY, but nothing set selfUpdate.azureClientId — the ONE value the chart turns into
# the SA annotation, the pod label and AZURE_CLIENT_ID — because the record carries the identity's
# name, never its client id. These cases pin: the id is READ from that identity and --set on BOTH the
# adoption render and the upgrade; no identity named → none set, said by name; an unreadable
# identity (absent OR refused) is a refusal before helm, never a release without the credential.
echo
echo "── hosting-deploy: wires the portal's workload identity (Plugins#2994) ──"
_wi_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_wi_dir/"; _wi_log="$_wi_dir/calls.log"; : > "$_wi_log"
mkdir -p "$_wi_dir/identity"; printf '11111111-2222-3333-4444-555555555555\n' > "$_wi_dir/identity/example-portal-mi"
_wi_vals="$_wi_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 2\n' > "$_wi_vals"
_wi_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_wi_dir" HOSTING_DEPLOY_STUB_LOG="$_wi_log" "$@" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_wi_vals" --image cr.example.test/memex-control:1 2>&1; }
_wi_out="$(_wi_run AZ_PORTAL_IDENTITY=example-portal-mi AZ_RESOURCE_GROUP=memex-aks-rg)"; _wi_rc=$?
_wi_up="$(grep '^helm upgrade' "$_wi_log" | head -1)"; _wi_tp="$(grep '^helm template' "$_wi_log" | head -1)"
if [ "$_wi_rc" -eq 0 ] && grep -q '^az identity show -g memex-aks-rg -n example-portal-mi --query clientId -o tsv$' "$_wi_log" \
   && grep_in "$_wi_up" -q -- '--set selfUpdate.azureClientId=11111111-2222-3333-4444-555555555555' \
   && grep_in "$_wi_tp" -q -- '--set selfUpdate.azureClientId=11111111-2222-3333-4444-555555555555' \
   && grep_in "$_wi_out" -q '::hosting:: portal_identity=11111111-2222-3333-4444-555555555555'; then
  ok "the client id is read from \$AZ_PORTAL_IDENTITY and --set as selfUpdate.azureClientId on the render AND the upgrade"
else
  bad "the portal identity's client id reaches selfUpdate.azureClientId" "rc=${_wi_rc} upgrade: '${_wi_up}' log: $(cat "$_wi_log") out: ${_wi_out}"
fi
# NEGATIVE CONTROL: no identity named → nothing set, nothing read, and the absence is SAID.
: > "$_wi_log"
_wi_out="$(_wi_run AZ_PORTAL_IDENTITY= )"; _wi_rc=$?
_wi_up="$(grep '^helm upgrade' "$_wi_log" | head -1)"
if [ "$_wi_rc" -eq 0 ] && [ -n "$_wi_up" ] && ! grep_in "$_wi_up" -q -- 'selfUpdate.azureClientId' \
   && ! grep -q '^az identity' "$_wi_log" && grep_in "$_wi_out" -q '::hosting:: portal_identity=none'; then
  ok "no AZ_PORTAL_IDENTITY → no azureClientId set, no identity read, and portal_identity=none is said"
else
  bad "no identity named sets nothing and says so" "rc=${_wi_rc} upgrade: '${_wi_up}' out: ${_wi_out}"
fi
# An identity that does not exist is a refusal BEFORE helm — never a release with no credential.
: > "$_wi_log"
_wi_out="$(_wi_run AZ_PORTAL_IDENTITY=no-such-mi AZ_RESOURCE_GROUP=memex-aks-rg)"; _wi_rc=$?
if [ "$_wi_rc" -ne 0 ] && grep_in "$_wi_out" -q 'could not read the client id of the portal identity no-such-mi' \
   && ! grep -q '^helm ' "$_wi_log"; then
  ok "an unreadable portal identity is refused before helm, naming it"
else
  bad "an unreadable portal identity is refused before helm" "rc=${_wi_rc} out: ${_wi_out} log: $(cat "$_wi_log")"
fi
# A REFUSED read says refused — it ruled nothing out.
: > "$_wi_log"; : > "$_wi_dir/identity/example-portal-mi.forbidden"
_wi_out="$(_wi_run AZ_PORTAL_IDENTITY=example-portal-mi AZ_RESOURCE_GROUP=memex-aks-rg)"; _wi_rc=$?
if [ "$_wi_rc" -ne 0 ] && grep_in "$_wi_out" -q 'REFUSED, not absent' && ! grep -q '^helm ' "$_wi_log"; then
  ok "a refused identity read is reported as REFUSED, not absent, before helm"
else
  bad "a refused identity read is reported as refused" "rc=${_wi_rc} out: ${_wi_out}"
fi
rm -rf "$_wi_dir"

# ── hosting-deploy refuses BEFORE helm when the identity cannot write a rendered kind ───────────
# Measured 2026-09-09 01:59Z on memex: helm died on `poddisruptionbudgets.policy is forbidden`
# and its --atomic rollback erred too. The preflight asks `kubectl auth can-i` per rendered kind
# and names every denial in ONE refusal, with helm never reached.
echo
echo "── hosting-deploy: writable-kinds preflight and release state ───"
_pf_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_pf_dir/"; _pf_log="$_pf_dir/calls.log"; : > "$_pf_log"
_pf_vals="$_pf_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_pf_vals"
printf 'create secretproviderclass.secrets-store.csi.x-k8s.io\npatch deployment.apps\n' > "$_pf_dir/denied.txt"
_pf_out="$(env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_pf_dir" HOSTING_DEPLOY_STUB_LOG="$_pf_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_pf_vals" --image cr.example.test/memex-portal-ai:1 2>&1)"; _pf_rc=$?
if [ "$_pf_rc" -ne 0 ] && grep_in "$_pf_out" -q 'denied:.*create:secretproviderclass.secrets-store.csi.x-k8s.io' \
   && grep_in "$_pf_out" -q 'denied:.*patch:deployment.apps' && ! grep -q '^helm upgrade' "$_pf_log"; then
  ok "every denied verb:kind is named in ONE refusal, and helm never runs"
else
  bad "denied kinds are named before helm" "rc=${_pf_rc} out: ${_pf_out} log: $(cat "$_pf_log")"
fi
# A release helm cannot upgrade (pending-*) is refused by name before helm.
rm -f "$_pf_dir/denied.txt"; printf '{"name":"memex","info":{"status":"pending-upgrade"},"version":41}\n' > "$_pf_dir/status.json"; : > "$_pf_log"
_pf_out="$(env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_pf_dir" HOSTING_DEPLOY_STUB_LOG="$_pf_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_pf_vals" --image cr.example.test/memex-portal-ai:1 2>&1)"; _pf_rc=$?
if [ "$_pf_rc" -ne 0 ] && grep_in "$_pf_out" -q "is 'pending-upgrade'" && ! grep -q '^helm upgrade' "$_pf_log"; then
  ok "a pending-* release is refused by name, and helm never runs"
else
  bad "a pending-* release is refused by name" "rc=${_pf_rc} out: ${_pf_out}"
fi
rm -rf "$_pf_dir"

# ── hosting-deploy refuses BEFORE helm when a referenced PriorityClass is not in the cluster ──────
# The class is INFRA-DECLARED (Memex deployments/aks/cluster-bootstrap/, the governed InfraDeploy);
# the chart only references it and this identity may only READ it. Absent → refused naming the class
# and InfraDeploy; refused read → REFUSED, not absent; present → helm runs; no reference → no read.
echo
echo "── hosting-deploy: referenced PriorityClass preflight (infra-declared) ──"
_pc_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_pc_dir/"; _pc_log="$_pc_dir/calls.log"; : > "$_pc_log"
_pc_vals="$_pc_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_pc_vals"
_pc_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_pc_dir" HOSTING_DEPLOY_STUB_LOG="$_pc_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_pc_vals" --image cr.example.test/memex-portal-ai:1 2>&1; }
# Negative control: the base fixture references no class → no priorityclass read, helm reached.
_pc_out="$(_pc_run)"; _pc_rc=$?
if [ "$_pc_rc" -eq 0 ] && ! grep -q 'get priorityclass' "$_pc_log" && grep -q '^helm upgrade' "$_pc_log"; then
  ok "a record that references no PriorityClass reads none, and helm runs (negative control)"
else
  bad "no reference, no read" "rc=${_pc_rc} out: ${_pc_out} log: $(cat "$_pc_log")"
fi
printf -- '---\napiVersion: apps/v1\nkind: Deployment\nmetadata: { name: node-headroom-silos }\nspec:\n  template:\n    spec:\n      priorityClassName: "node-headroom"\n' >> "$_pc_dir/rendered.yaml"
# Absent → refused, naming the class and InfraDeploy, helm never reached.
: > "$_pc_log"; _pc_out="$(_pc_run)"; _pc_rc=$?
if [ "$_pc_rc" -ne 0 ] && grep_in "$_pc_out" -q 'PriorityClass(es) the cluster does not have: node-headroom' \
   && grep_in "$_pc_out" -q 'apply InfraDeploy first' && ! grep -q '^helm upgrade' "$_pc_log"; then
  ok "an absent referenced PriorityClass is refused by name (apply InfraDeploy first), and helm never runs"
else
  bad "an absent PriorityClass is refused before helm" "rc=${_pc_rc} out: ${_pc_out} log: $(cat "$_pc_log")"
fi
# Refused read → REFUSED, not absent.
mkdir -p "$_pc_dir/priorityclasses"; : > "$_pc_dir/priorityclasses/node-headroom.forbidden"
: > "$_pc_log"; _pc_out="$(_pc_run)"; _pc_rc=$?
if [ "$_pc_rc" -ne 0 ] && grep_in "$_pc_out" -q 'REFUSED, not absent' && ! grep_in "$_pc_out" -q 'does not have' \
   && ! grep -q '^helm upgrade' "$_pc_log"; then
  ok "a refused PriorityClass read is reported as REFUSED, not absent, before helm"
else
  bad "a refused PriorityClass read is reported as refused" "rc=${_pc_rc} out: ${_pc_out}"
fi
# Present → passes the preflight, helm runs.
rm -f "$_pc_dir/priorityclasses/node-headroom.forbidden"; : > "$_pc_dir/priorityclasses/node-headroom"
: > "$_pc_log"; _pc_out="$(_pc_run)"; _pc_rc=$?
if [ "$_pc_rc" -eq 0 ] && grep_in "$_pc_out" -q 'PriorityClass node-headroom is present' && grep -q '^helm upgrade' "$_pc_log"; then
  ok "a present referenced PriorityClass passes the preflight, and helm runs"
else
  bad "a present PriorityClass passes" "rc=${_pc_rc} out: ${_pc_out} log: $(cat "$_pc_log")"
fi
rm -rf "$_pc_dir"

echo
echo "── hosting-kv-set: pasted values reach the vault through --file, never argv, never a log ──"
# The onboarding secret step (MeshWeaver.Plugins): a person pastes a value on the control instance,
# the mesh hands it to the Job as HOSTING_SECRETS (base64 JSON), and this step writes it. The stubs
# record every argv (az) and answer a synced Secret (kubectl), so the decisions — write through
# --file, every named object or nothing, never print, wait by hash — are asserted here.
KVS_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-set" && pwd)"
kvs() {  # kvs [env…] -- <args…> — runs against a fresh state dir; sets $_kvs_out $_kvs_rc $_kvs_log $_kvs_state
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _kvs_state="$(mktemp -d)"
  _kvs_out="$(env "${envs[@]}" PATH="$KVS_STUBS:$PATH" HOSTING_KVS_STATE="$_kvs_state" HOSTING_KV_SYNC_ATTEMPTS=2 HOSTING_KV_SYNC_INTERVAL=0 hosting-kv-set "$@" 2>&1)"; _kvs_rc=$?
  _kvs_log="$(cat "$_kvs_state/az.log" 2>/dev/null || true)"
}
KVS_SECRET="pasted-client-secret-NEVER-PRINTED"
KVS_JSON="$(printf '{"acme-Authentication-Microsoft-ClientSecret":"%s","acme-Email-ClientSecret":"second-value-NEVER-PRINTED"}' "$KVS_SECRET" | base64 | tr -d '\n')"

# Two objects, both values present → both written through --file, read back, reported by name.
kvs HOSTING_SECRETS="$KVS_JSON" -- --vault kv-example --object acme-Authentication-Microsoft-ClientSecret --object acme-Email-ClientSecret
[ "$_kvs_rc" -eq 0 ] && ok "kv-set writes every named object" || bad "kv-set writes" "exited ${_kvs_rc}: ${_kvs_out}"
[ "$(cat "$_kvs_state/set.acme-Authentication-Microsoft-ClientSecret" 2>/dev/null)" = "$KVS_SECRET" ] && ok "…byte-for-byte, no trailing newline" || bad "value stored" "vault got: '$(cat "$_kvs_state/set.acme-Authentication-Microsoft-ClientSecret" 2>/dev/null)'"
[ "$(cat "$_kvs_state/set.acme-Email-ClientSecret" 2>/dev/null)" = "second-value-NEVER-PRINTED" ] && ok "…the second object too" || bad "second value" "vault got: '$(cat "$_kvs_state/set.acme-Email-ClientSecret" 2>/dev/null)'"
case "$_kvs_out" in *NEVER-PRINTED*) bad "kv-set never prints a value" "it did: ${_kvs_out}" ;; *) ok "kv-set never prints a value" ;; esac
case "$_kvs_log" in *NEVER-PRINTED*) bad "…and never puts one on an az command line" "az saw: ${_kvs_log}" ;; *) ok "…and never puts one on an az command line" ;; esac
case "$_kvs_log" in *"--file"*) ok "…the write goes through --file" ;; *) bad "through --file" "az saw: ${_kvs_log}" ;; esac
case "$_kvs_out" in *"::hosting:: kv_set=acme-Authentication-Microsoft-ClientSecret:"*"::hosting:: kv_set=acme-Email-ClientSecret:"*"::hosting:: kv_set_count=2"*) ok "…reported by NAME with a fingerprint, and the count" ;; *) bad "kv_set facts" "said: ${_kvs_out}" ;; esac
# Write-only: the writer never reads a value back (the stub FORBIDS `show`); it confirms by version.
case "$_kvs_log" in *"keyvault secret show"*) bad "kv-set never reads a value back" "az saw: ${_kvs_log}" ;; *) ok "kv-set never reads a value back (no \`secret show\`)" ;; esac
case "$_kvs_log" in *"keyvault secret list-versions"*) ok "…it confirms the write by version, through a metadata read" ;; *) bad "list-versions confirm" "az saw: ${_kvs_log}" ;; esac
# The status travels as TAGS written in the same call.
_kvs_expected_fp="sha256:$(printf '%s' "$KVS_SECRET" | sha256sum | cut -c1-12)"
_kvs_tags="$(cat "$_kvs_state/tags.acme-Authentication-Microsoft-ClientSecret" 2>/dev/null)"
case "$_kvs_tags" in *"mw-fp=${_kvs_expected_fp}"*) ok "…tagged mw-fp with the SHA-256 fingerprint of a high-entropy value" ;; *) bad "mw-fp tag" "tags: ${_kvs_tags}" ;; esac
case "$_kvs_tags" in *"mw-set-by=hosting-operator"*"mw-set-at="*"mw-source=paste"*) ok "…and mw-set-by / mw-set-at / mw-source=paste" ;; *) bad "status tags" "tags: ${_kvs_tags}" ;; esac
rm -rf "$_kvs_state"

# A LOW-entropy value (a short password) is written, but its fingerprint is WITHHELD — a published
# SHA-256 prefix of it would be an offline guessing oracle.
kvs HOSTING_SECRETS="$(printf '{"acme-Pw":"hunter22"}' | base64 | tr -d '\n')" -- --vault kv-example --object acme-Pw --set-by alice@example.com
[ "$_kvs_rc" -eq 0 ] && ok "a low-entropy value is still written" || bad "low entropy write" "exited ${_kvs_rc}: ${_kvs_out}"
case "$(cat "$_kvs_state/tags.acme-Pw" 2>/dev/null)" in *"mw-fp=withheld:low-entropy"*"mw-set-by=alice@example.com"*) ok "…with its fingerprint WITHHELD, and the named requester recorded" ;; *) bad "withheld fp" "tags: $(cat "$_kvs_state/tags.acme-Pw" 2>/dev/null)" ;; esac
case "$_kvs_out" in *"$(printf '%s' hunter22 | sha256sum | cut -c1-12)"*) bad "…and its hash appears nowhere in the output" "said: ${_kvs_out}" ;; *) ok "…and its hash appears nowhere in the output" ;; esac
rm -rf "$_kvs_state"

# --generate: minted in the Job, never shown, needs no HOSTING_SECRETS, tagged mw-source=generate.
kvs -- --vault kv-example --generate acme-Bootstrap-Secret
[ "$_kvs_rc" -eq 0 ] && ok "--generate writes without any pasted value" || bad "generate" "exited ${_kvs_rc}: ${_kvs_out}"
_kvs_gen="$(cat "$_kvs_state/set.acme-Bootstrap-Secret" 2>/dev/null)"
[ "${#_kvs_gen}" -ge 43 ] && ok "…a 256-bit value (base64 of 32 bytes)" || bad "generated length" "length ${#_kvs_gen}"
case "$_kvs_out$_kvs_log" in *"$_kvs_gen"*) bad "…never printed and never on a command line" "it leaked" ;; *) ok "…never printed and never on a command line" ;; esac
case "$(cat "$_kvs_state/tags.acme-Bootstrap-Secret" 2>/dev/null)" in *"mw-fp=sha256:"*"mw-source=generate"*) ok "…tagged mw-source=generate with a fingerprint" ;; *) bad "generate tags" "tags: $(cat "$_kvs_state/tags.acme-Bootstrap-Secret" 2>/dev/null)" ;; esac
rm -rf "$_kvs_state"
refuses_hard "kv-set refuses a --set-by that is not a principal" "is not a principal name" hosting-kv-set --vault V --object o --set-by 'a b;id'

# A named object with NO value → nothing written at all, the missing one named.
kvs HOSTING_SECRETS="$KVS_JSON" -- --vault kv-example --object acme-Authentication-Microsoft-ClientSecret --object acme-Missing
[ "$_kvs_rc" -ne 0 ] && ok "an object the request carries no value for refuses" || bad "missing value refuses" "exited 0: ${_kvs_out}"
case "$_kvs_out" in *"acme-Missing"*"Nothing was written"*) ok "…naming it, and stating nothing was written" ;; *) bad "missing message" "said: ${_kvs_out}" ;; esac
[ ! -f "$_kvs_state/set.acme-Authentication-Microsoft-ClientSecret" ] && ok "…and the present one was NOT written either (all or nothing)" || bad "all or nothing" "it wrote the present one"
rm -rf "$_kvs_state"

# An empty value is a missing value.
kvs HOSTING_SECRETS="$(printf '{"acme-X":""}' | base64 | tr -d '\n')" -- --vault kv-example --object acme-X
[ "$_kvs_rc" -ne 0 ] && ok "an EMPTY value refuses like a missing one" || bad "empty refuses" "exited 0"
rm -rf "$_kvs_state"

# No HOSTING_SECRETS at all → refuse, naming the contract.
kvs -- --vault kv-example --object acme-X
[ "$_kvs_rc" -ne 0 ] && ok "no HOSTING_SECRETS is a refusal, not a no-op" || bad "no env refuses" "exited 0"
case "$_kvs_out" in *"HOSTING_SECRETS is empty"*) ok "…naming the variable" ;; *) bad "env message" "said: ${_kvs_out}" ;; esac
rm -rf "$_kvs_state"

# Not base64 / not an object → refuse.
kvs HOSTING_SECRETS='not base64!' -- --vault kv-example --object acme-X
[ "$_kvs_rc" -ne 0 ] && ok "garbage HOSTING_SECRETS refuses" || bad "garbage refuses" "exited 0"
rm -rf "$_kvs_state"
kvs HOSTING_SECRETS="$(printf '["a"]' | base64 | tr -d '\n')" -- --vault kv-example --object acme-X
[ "$_kvs_rc" -ne 0 ] && ok "a JSON array (not an object) refuses" || bad "array refuses" "exited 0"
rm -rf "$_kvs_state"

# The vault refuses the write → RED, names the object and the role, prints nothing.
kvs HOSTING_SECRETS="$KVS_JSON" HOSTING_KVS_SET_FAIL=acme-Authentication-Microsoft-ClientSecret -- --vault kv-example --object acme-Authentication-Microsoft-ClientSecret
[ "$_kvs_rc" -ne 0 ] && ok "a vault that refuses the write fails the step" || bad "set fail" "exited 0"
case "$_kvs_out" in *"secret-writer grant"*) ok "…naming the grant the writer identity needs" ;; *) bad "grant named" "said: ${_kvs_out}" ;; esac
case "$_kvs_out" in *NEVER-PRINTED*) bad "…without printing the value on the failure path" "it did: ${_kvs_out}" ;; *) ok "…without printing the value on the failure path" ;; esac
rm -rf "$_kvs_state"

# --wait: every pod mount reports the new VERSION → done; an old one → RED after the attempts; no
# pod mounts it → RED naming the class. It reads no Secret (the kubectl stub refuses `get secret`).
KVS_WAIT=(--vault kv-example --object acme-Authentication-Microsoft-ClientSecret --namespace acme --wait acme-Authentication-Microsoft-ClientSecret=acme-portal-keyvault/Authentication__Microsoft__ClientSecret)
kvs HOSTING_SECRETS="$KVS_JSON" HOSTING_KVS_SPC_OBJECT=acme-Authentication-Microsoft-ClientSecret HOSTING_KVS_SPC_VERSION=7f3a -- "${KVS_WAIT[@]}"
[ "$_kvs_rc" -eq 0 ] && ok "kv-set waits until every pod mount reports the new version" || bad "wait ok" "exited ${_kvs_rc}: ${_kvs_out}"
case "$_kvs_out" in *"::hosting:: kv_synced=acme-Authentication-Microsoft-ClientSecret"*) ok "…reporting the sync" ;; *) bad "kv_synced fact" "said: ${_kvs_out}" ;; esac
case "$(cat "$_kvs_state/kubectl.log")" in *"-n acme get secretproviderclasspodstatuses"*) ok "…by reading the CSI pod statuses (metadata) in the namespace" ;; *) bad "kubectl read" "kubectl saw: $(cat "$_kvs_state/kubectl.log")" ;; esac
case "$(cat "$_kvs_state/kubectl.log")" in *"get secret "*) bad "…and never a Secret" "kubectl saw: $(cat "$_kvs_state/kubectl.log")" ;; *) ok "…and never a Secret" ;; esac
rm -rf "$_kvs_state"
kvs HOSTING_SECRETS="$KVS_JSON" HOSTING_KVS_SPC_OBJECT=acme-Authentication-Microsoft-ClientSecret HOSTING_KVS_SPC_VERSION=old -- "${KVS_WAIT[@]}"
[ "$_kvs_rc" -ne 0 ] && ok "pods that never pick the new version up are a RED step (the vault holds it, the pods do not)" || bad "wait stale" "exited 0"
case "$_kvs_out" in *"stale 2/2"*"The vault HOLDS the new value"*) ok "…saying exactly what state that leaves, with the stale count" ;; *) bad "stale message" "said: ${_kvs_out}" ;; esac
[ -f "$_kvs_state/set.acme-Authentication-Microsoft-ClientSecret" ] && ok "…and the value WAS written before the wait" || bad "written before wait" "it was not"
rm -rf "$_kvs_state"
kvs HOSTING_SECRETS="$KVS_JSON" HOSTING_KVS_SPC_OBJECT= -- "${KVS_WAIT[@]}"
[ "$_kvs_rc" -ne 0 ] && ok "an object no pod mounts is a RED wait" || bad "wait unmounted" "exited 0"
case "$_kvs_out" in *"no pod in acme mounts"*"must list"*) ok "…naming the SecretProviderClass as what is missing" ;; *) bad "unmounted message" "said: ${_kvs_out}" ;; esac
rm -rf "$_kvs_state"
unset KVS_WAIT

# Dry run: narrates, writes nothing, needs no HOSTING_SECRETS.
kvs HOSTING_DRY_RUN=true -- --vault kv-example --object acme-X --namespace acme --wait acme-X=s/k
[ "$_kvs_rc" -eq 0 ] && ok "a dry run needs no values and succeeds" || bad "dry run" "exited ${_kvs_rc}: ${_kvs_out}"
case "$_kvs_out" in *"would set acme-X"*"::hosting:: kv_set_count=1"*) ok "…narrating the object and the count" ;; *) bad "dry facts" "said: ${_kvs_out}" ;; esac
[ -z "$_kvs_log" ] && ok "…and az saw nothing" || bad "dry az" "az saw: ${_kvs_log}"
rm -rf "$_kvs_state"

refuses_hard "kv-set needs --vault"                       "missing required flag --vault"  hosting-kv-set --object o
refuses_hard "kv-set needs --object"                      "missing required flag --object" hosting-kv-set --vault V
refuses_hard "kv-set refuses an object with a metacharacter" "is not a plain name"        hosting-kv-set --vault V --object 'o;id'
refuses_hard "kv-set refuses a vault with a metacharacter"   "is not a plain name"        hosting-kv-set --vault 'V`id`' --object o
refuses_hard "kv-set refuses a malformed --wait"          "is not <object>=<syncedSecret>/<configKey>" hosting-kv-set --vault V --object o --namespace n --wait 'o=broken'
refuses_hard "kv-set refuses --wait without --namespace"  "--wait needs --namespace"       hosting-kv-set --vault V --object o --wait o=s/k
refuses_hard "kv-set refuses a --wait for an object it does not set" "which no --object writes" hosting-kv-set --vault V --object o --namespace n --wait other=s/k
refuses_hard "kv-set rejects unknown flags"               "unknown argument"               hosting-kv-set --vault V --object o --nope 1
unset _kvs_out _kvs_rc _kvs_log _kvs_state KVS_JSON KVS_SECRET

echo
echo "── hosting-manifest-apply: a committed cluster manifest, verbatim, bound to its digest ──"
# The ApplyClusterManifest action's one command (the config repo's aks-ops lane runs it). What is
# tested: the path and digest refusals, the validation that refuses a widening the approval might
# miss, and that `check` never sends a real apply. Parsing is kubectl's — the stub answers a fixture.
MA_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/manifest-apply" && pwd)"
_ma_root="$(mktemp -d)"; mkdir -p "$_ma_root/demo"
ma_fixture() {  # ma_fixture <name> <yaml text> <parsed json>
  printf '%s\n' "$2" > "$_ma_root/demo/$1.yaml"; printf '%s\n' "$3" > "$_ma_root/demo/$1.yaml.json"
}
ma_sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$_ma_root/demo/$1.yaml" | cut -d' ' -f1; else shasum -a 256 "$_ma_root/demo/$1.yaml" | cut -d' ' -f1; fi; }
ma() {  # ma <args…>; sets $_ma_out $_ma_rc $_ma_log
  _ma_state="$(mktemp -d)"
  _ma_out="$(PATH="$MA_STUBS:$PATH" HOSTING_MA_STATE="$_ma_state" HOSTING_MANIFESTS_ROOT="$_ma_root" hosting-manifest-apply "$@" 2>&1)"; _ma_rc=$?
  _ma_log="$(cat "$_ma_state/kubectl.log" 2>/dev/null || true)"; rm -rf "$_ma_state"
}
ma_fixture good 'kind: ServiceAccount # fixture' \
  '{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"example","namespace":"memex-secrets"}}
{"apiVersion":"v1","kind":"Secret","type":"kubernetes.io/service-account-token","metadata":{"name":"t","namespace":"control","annotations":{"kubernetes.io/service-account.name":"example"}}}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"Role","metadata":{"name":"r","namespace":"memex-secrets"},"rules":[{"apiGroups":["batch"],"resources":["jobs"],"verbs":["get","create"]}]}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"RoleBinding","metadata":{"name":"r","namespace":"memex-secrets"},"roleRef":{"kind":"Role","name":"r"},"subjects":[{"kind":"ServiceAccount","name":"example","namespace":"control"}]}'
_ma_good="$(ma_sha good)"
ma check --manifest demo/good.yaml
[ "$_ma_rc" -eq 0 ] && case "$_ma_out" in *"::hosting:: manifest_digest=sha256:${_ma_good}"*"::hosting:: manifest_objects=4"*"::hosting:: manifest_check=sha256:${_ma_good}"*) true ;; *) false ;; esac \
  && ok "check prints the digest, the objects and the server's dry-run answer" || bad "check" "rc ${_ma_rc}: ${_ma_out}"
case "$_ma_log" in *"apply --dry-run=server"*) ;; *) bad "check asks the server for a DRY RUN" "kubectl saw: ${_ma_log}" ;; esac
if grep_in "$_ma_log" -q '^kubectl apply -f'; then bad "check never sends a real apply" "kubectl saw: ${_ma_log}"; else ok "check never sends a real apply"; fi
ma apply --manifest demo/good.yaml --sha256 "sha256:${_ma_good}"
[ "$_ma_rc" -eq 0 ] && case "$_ma_out" in *"::hosting:: manifest_applied=demo/good.yaml@sha256:${_ma_good}"*) true ;; *) false ;; esac \
  && ok "apply with the approved digest applies and reports what it applied" || bad "apply" "rc ${_ma_rc}: ${_ma_out}"
ma apply --manifest demo/good.yaml
[ "$_ma_rc" -ne 0 ] && [ -z "$_ma_log" ] && case "$_ma_out" in *"apply needs --sha256"*) true ;; *) false ;; esac \
  && ok "apply without a digest is refused before kubectl is asked anything" || bad "apply without digest" "rc ${_ma_rc}; kubectl: ${_ma_log}; ${_ma_out}"
ma apply --manifest demo/good.yaml --sha256 "$(printf '0%.0s' $(seq 1 64))"
[ "$_ma_rc" -ne 0 ] && [ -z "$_ma_log" ] && case "$_ma_out" in *"not the bytes that were approved"*) true ;; *) false ;; esac \
  && ok "apply with another digest is refused, nothing sent" || bad "digest mismatch" "rc ${_ma_rc}; kubectl: ${_ma_log}; ${_ma_out}"
refuses_hard "a path out of deploy/aks/manifests is refused" "is not a path under deploy/aks/manifests" hosting-manifest-apply check --manifest ../etc/x.yaml
refuses_hard "the mode is check or apply" "check or apply" hosting-manifest-apply delete --manifest demo/good.yaml
ln -s "$_ma_root/demo/good.yaml" "$_ma_root/demo/link.yaml"
ma check --manifest demo/link.yaml
[ "$_ma_rc" -ne 0 ] && case "$_ma_out" in *"is a symlink"*) true ;; *) false ;; esac && ok "a symlinked manifest is refused" || bad "symlink" "${_ma_out}"
ma_fixture placeholder 'metadata: {annotations: {azure.workload.identity/client-id: "<clientId>"}}' '{"kind":"ServiceAccount","metadata":{"name":"x"}}'
ma check --manifest demo/placeholder.yaml
[ "$_ma_rc" -ne 0 ] && [ -z "$_ma_log" ] && case "$_ma_out" in *"still carries a placeholder"*) true ;; *) false ;; esac \
  && ok "a placeholder left in the file is refused before kubectl" || bad "placeholder" "${_ma_out}"
ma_tok() {  # ma_tok <env…>: check demo/good.yaml (its token Secret binds ServiceAccount "example") with a live Secret
  _ma_state="$(mktemp -d)"
  _ma_out="$(env "$@" PATH="$MA_STUBS:$PATH" HOSTING_MA_STATE="$_ma_state" HOSTING_MANIFESTS_ROOT="$_ma_root" hosting-manifest-apply check --manifest demo/good.yaml 2>&1)"; _ma_rc=$?
  _ma_log="$(cat "$_ma_state/kubectl.log" 2>/dev/null || true)"; rm -rf "$_ma_state"
}
ma_tok MW_LIVE_TOKEN_SA=hosting-jobrunner
[ "$_ma_rc" -ne 0 ] && case "$_ma_out" in *"already holds a token for ServiceAccount 'hosting-jobrunner'"*) true ;; *) false ;; esac \
  && ! grep_in "$_ma_log" -q 'apply' \
  && ok "a token Secret already filled for ANOTHER account is refused — an apply would keep the old token" || bad "foreign token" "rc ${_ma_rc}; kubectl: ${_ma_log}; ${_ma_out}"
ma_tok MW_LIVE_TOKEN_SA=example
[ "$_ma_rc" -eq 0 ] && case "$_ma_out" in *"exists, bound to example"*) true ;; *) false ;; esac \
  && ok "…one already bound to the same account is fine" || bad "same token" "rc ${_ma_rc}; ${_ma_out}"
ma_tok MW_LIVE_TOKEN_FORBIDDEN=1
[ "$_ma_rc" -ne 0 ] && case "$_ma_out" in *"is UNKNOWN"*) true ;; *) false ;; esac \
  && ok "…and a refused read is UNKNOWN, never 'absent'" || bad "token read refused" "rc ${_ma_rc}; ${_ma_out}"
ma_nsfile() {  # ma_nsfile <env…>: check demo/newns.yaml, whose Namespace "fresh" the file itself creates
  _ma_state="$(mktemp -d)"
  _ma_out="$(env "$@" PATH="$MA_STUBS:$PATH" HOSTING_MA_STATE="$_ma_state" HOSTING_MANIFESTS_ROOT="$_ma_root" hosting-manifest-apply check --manifest demo/newns.yaml 2>&1)"; _ma_rc=$?
  _ma_log="$(cat "$_ma_state/kubectl.log" 2>/dev/null || true)"; _ma_sent="$(cat "$_ma_state/dryrun.last" 2>/dev/null || true)"; rm -rf "$_ma_state"
}
ma_fixture newns 'kind: Namespace # fixture' \
  '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"fresh"}}
{"apiVersion":"v1","kind":"ServiceAccount","metadata":{"name":"w","namespace":"fresh"}}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"Role","metadata":{"name":"r","namespace":"fresh"},"rules":[{"apiGroups":["batch"],"resources":["jobs"],"verbs":["get"]}]}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"c"},"rules":[{"apiGroups":[""],"resources":["pods"],"verbs":["get"]}]}
{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"RoleBinding","metadata":{"name":"b","namespace":"control"},"roleRef":{"kind":"Role","name":"r"},"subjects":[{"kind":"ServiceAccount","name":"w","namespace":"fresh"}]}'
# A namespace the file creates and the cluster lacks: the server cannot dry-run INTO it (it persists nothing),
# so the objects inside are deferred BY NAME and the rest still go to the server.
ma_nsfile MW_LIVE_NS=
if [ "$_ma_rc" -eq 0 ] \
   && case "$_ma_out" in *"deferred  serviceaccount/w in namespace fresh"*"deferred  role/r in namespace fresh"*"::hosting:: manifest_check=sha256:"*) true ;; *) false ;; esac \
   && printf '%s' "$_ma_sent" | jq -e '[.items[] | .kind] | sort == ["ClusterRole","Namespace","RoleBinding"]' >/dev/null 2>&1; then
  ok "a namespace the file creates is new: its objects are deferred by name, everything else is dry-run by the server"
else bad "new namespace deferral" "rc ${_ma_rc}; sent: ${_ma_sent}; ${_ma_out}"; fi
if grep_in "$_ma_log" -q '^kubectl apply -f'; then bad "…and the check still sends no real apply" "kubectl saw: ${_ma_log}"; else ok "…and the check still sends no real apply"; fi
# The same file once the namespace exists: nothing is deferred and the FILE itself goes to the server.
ma_nsfile MW_LIVE_NS=fresh
if [ "$_ma_rc" -eq 0 ] && case "$_ma_out" in *"deferred"*) false ;; *) true ;; esac && grep_in "$_ma_sent" -q '^kind: Namespace # fixture'; then
  ok "an existing namespace defers nothing — the file is dry-run whole"
else bad "existing namespace" "rc ${_ma_rc}; sent: ${_ma_sent}; ${_ma_out}"; fi
ma_refuses() {  # ma_refuses <what> <phrase> <parsed json>
  ma_fixture bad "kind: x" "$3"
  ma check --manifest demo/bad.yaml
  if [ "$_ma_rc" -ne 0 ] && case "$_ma_out" in *"$2"*) true ;; *) false ;; esac \
     && ! grep_in "$_ma_log" -q '^kubectl apply'; then ok "$1"; else bad "$1" "rc ${_ma_rc}; kubectl: ${_ma_log}; ${_ma_out}"; fi
}
ma_refuses "a kind outside the lane's set is refused (a Deployment)" "kind Deployment is not one this lane applies" '{"kind":"Deployment","metadata":{"name":"d","namespace":"n"}}'
ma_refuses "a Secret carrying data is refused" "carries data" '{"kind":"Secret","type":"kubernetes.io/service-account-token","metadata":{"name":"s"},"data":{"k":"dg=="}}'
ma_refuses "an Opaque Secret is refused" "may only be an empty kubernetes.io/service-account-token" '{"kind":"Secret","type":"Opaque","metadata":{"name":"s"}}'
# The one Opaque Secret admitted: an EMPTY placeholder, labelled as one, naming no service account — it lets a
# pod that still names a retired Secret as a volume mount it, and carries nothing.
ma_refuses "an Opaque placeholder carrying data is refused" "carries data" '{"kind":"Secret","type":"Opaque","metadata":{"name":"s","labels":{"hosting.meshweaver.io/placeholder":"true"}},"stringData":{"token":"x"}}'
ma_refuses "an Opaque placeholder naming a service account is refused" "must authenticate as nobody" '{"kind":"Secret","type":"Opaque","metadata":{"name":"s","labels":{"hosting.meshweaver.io/placeholder":"true"},"annotations":{"kubernetes.io/service-account.name":"x"}}}'
ma_refuses "an Opaque Secret labelled anything but placeholder=true is refused" "may only be an empty kubernetes.io/service-account-token" '{"kind":"Secret","type":"Opaque","metadata":{"name":"s","labels":{"hosting.meshweaver.io/placeholder":"yes"}}}'
ma_fixture placeholder-ok 'kind: Secret # fixture' '{"apiVersion":"v1","kind":"Secret","type":"Opaque","metadata":{"name":"s","namespace":"acme","labels":{"hosting.meshweaver.io/placeholder":"true"}}}'
ma check --manifest demo/placeholder-ok.yaml
if [ "$_ma_rc" -eq 0 ] && case "$_ma_out" in *"object    Secret acme/s"*"::hosting:: manifest_check=sha256:"*) true ;; *) false ;; esac \
   && ! grep_in "$_ma_log" -q '^kubectl apply -f'; then ok "an EMPTY labelled Opaque placeholder is admitted (negative control for the three refusals above)"
else bad "empty Opaque placeholder" "rc ${_ma_rc}; kubectl: ${_ma_log}; ${_ma_out}"; fi
ma_refuses "a wildcard rule is refused" "with * in its verbs" '{"kind":"ClusterRole","metadata":{"name":"c"},"rules":[{"apiGroups":[""],"resources":["*"],"verbs":["get"]}]}'
ma_refuses "the escalate verb is refused" "verb escalate is refused" '{"kind":"Role","metadata":{"name":"c","namespace":"n"},"rules":[{"apiGroups":["rbac.authorization.k8s.io"],"resources":["roles"],"verbs":["escalate"]}]}'
ma_refuses "an aggregated ClusterRole is refused" "aggregated ClusterRole" '{"kind":"ClusterRole","metadata":{"name":"c"},"aggregationRule":{"clusterRoleSelectors":[]}}'
ma_refuses "a binding to cluster-admin is refused" "binds cluster-admin" '{"kind":"ClusterRoleBinding","metadata":{"name":"b"},"roleRef":{"kind":"ClusterRole","name":"cluster-admin"},"subjects":[{"kind":"ServiceAccount","name":"x","namespace":"y"}]}'
ma_refuses "a binding to a system: role is refused" "binds system:" '{"kind":"RoleBinding","metadata":{"name":"b","namespace":"n"},"roleRef":{"kind":"ClusterRole","name":"system:auth-delegator"},"subjects":[{"kind":"ServiceAccount","name":"x","namespace":"y"}]}'
ma_refuses "a binding to a person or group is refused" "subject Group devs is not a ServiceAccount" '{"kind":"RoleBinding","metadata":{"name":"b","namespace":"n"},"roleRef":{"kind":"Role","name":"r"},"subjects":[{"kind":"Group","name":"devs"}]}'
rm -rf "$_ma_root"
unset _ma_out _ma_rc _ma_log _ma_sent _ma_root _ma_good

echo
echo "── hosting-manifest-delete: the inverse of the apply — a plan of named objects, bound to its digest ──"
# The DeleteClusterManifest action's one command (Systemorph/Memex#314). What is tested: the plan (a
# manifest's objects ∪ an explicit list) and its digest, the HARD DENY LIST of the kept secret-writer path,
# the refusals, that `check` never deletes, the delete order, and that the delete READS EVERY OBJECT BACK
# and fails on one that stayed. The cluster is the stub's state file: a delete removes the line.
MD_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/manifest-delete" && pwd)"
_md_root="$(mktemp -d)"; mkdir -p "$_md_root/demo"
md_fixture() {  # md_fixture <name> <parsed json>
  printf 'kind: List # fixture\n' > "$_md_root/demo/$1.yaml"; printf '%s\n' "$2" > "$_md_root/demo/$1.yaml.json"
}
md() {  # md <live objects ("<res> <ns|-> <name>" lines)> [env…] -- <args…>; sets $_md_out $_md_rc $_md_log $_md_live
  local live="$1" envs=(); shift
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _md_state="$(mktemp -d)"; printf '%s' "$live" > "$_md_state/live"
  _md_out="$(env "${envs[@]+"${envs[@]}"}" PATH="$MD_STUBS:$PATH" HOSTING_MD_STATE="$_md_state" HOSTING_MANIFESTS_ROOT="$_md_root" hosting-manifest-delete "$@" 2>&1)"; _md_rc=$?
  _md_log="$(cat "$_md_state/kubectl.log" 2>/dev/null || true)"; _md_live="$(cat "$_md_state/live")"; rm -rf "$_md_state"
}
md_sha_of() { if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum | cut -d' ' -f1; else printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; fi; }
# Shaped like the retired job-runner path: a token and its account in a portal namespace, the RBAC in an
# ops namespace, an admission policy, and the ops namespace itself. Plus an explicit SA in that portal.
md_fixture jobpath \
  '{"kind":"ServiceAccount","metadata":{"name":"runner","namespace":"portal"}}
{"kind":"Secret","type":"kubernetes.io/service-account-token","metadata":{"name":"runner-token","namespace":"portal"}}
{"kind":"Role","metadata":{"name":"runner","namespace":"ops"}}
{"kind":"RoleBinding","metadata":{"name":"runner","namespace":"ops"}}
{"kind":"ValidatingAdmissionPolicy","metadata":{"name":"runner-fence"}}
{"kind":"ValidatingAdmissionPolicyBinding","metadata":{"name":"runner-fence"}}
{"kind":"Namespace","metadata":{"name":"ops"}}'
_md_live_all='serviceaccounts portal runner
secrets portal runner-token
roles.rbac.authorization.k8s.io ops runner
rolebindings.rbac.authorization.k8s.io ops runner
validatingadmissionpolicies.admissionregistration.k8s.io - runner-fence
namespaces - ops
serviceaccounts ops runner
serviceaccounts portal stray
serviceaccounts portal keep-me'
# The digest is the sha256 of the canonical plan, computed HERE independently of the script.
_md_canon="$(printf '%s\n' \
  'Namespace||ops' 'Role|ops|runner' 'RoleBinding|ops|runner' 'Secret|portal|runner-token' \
  'ServiceAccount|portal|runner' 'ServiceAccount|portal|stray' \
  'ValidatingAdmissionPolicy||runner-fence' 'ValidatingAdmissionPolicyBinding||runner-fence' | LC_ALL=C sort -u)"$'\n'
_md_digest="$(md_sha_of "$_md_canon")"

md "$_md_live_all" -- check --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"::hosting:: deletion_objects=8"*"::hosting:: deletion_digest=sha256:${_md_digest}"*"::hosting:: deletion_present=7"*"::hosting:: deletion_check=sha256:${_md_digest}"*) true ;; *) false ;; esac \
  && ok "check: the plan is the manifest's objects plus the explicit one, and its digest is the canonical plan's" || bad "delete check" "rc ${_md_rc}: ${_md_out}"
case "$_md_out" in *"absent    ValidatingAdmissionPolicyBinding runner-fence"*"present   Namespace ops"*) ok "…naming each object present or absent" ;; *) bad "present/absent lines" "${_md_out}" ;; esac
case "$_md_out" in *"contains  ops: serviceaccounts/runner — deleted with the namespace"*) ok "…and what a namespace delete takes with it" ;; *) bad "namespace contents" "${_md_out}" ;; esac
if grep_in "$(grep_in "$_md_log" -v -- '--dry-run')" -q ' delete '; then bad "check never deletes" "kubectl saw: ${_md_log}"
elif [ "$_md_live" != "$_md_live_all" ]; then bad "check never deletes" "the cluster changed: ${_md_live}"
else ok "check never deletes — the only deletes it sends are server dry runs"; fi
md "$_md_live_all" -- check --object ServiceAccount/portal/stray --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray
case "$_md_out" in *"deletion_digest=sha256:${_md_digest}"*) ok "the digest does not depend on argument order or a repeated object" ;; *) bad "digest order" "${_md_out}" ;; esac

md "$_md_live_all" -- delete --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray --sha256 "sha256:${_md_digest}"
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"::hosting:: deletion_absent=8"*"::hosting:: manifest_deleted=sha256:${_md_digest}"*) true ;; *) false ;; esac \
  && ok "delete with the approved digest deletes and reads every object back absent" || bad "delete" "rc ${_md_rc}: ${_md_out}"
if [ "$_md_live" = 'serviceaccounts portal keep-me' ]; then ok "…leaving exactly what the plan does not name"
else bad "what the delete left" "live: ${_md_live}"; fi
_md_order="$(grep_in "$_md_log" -- '--wait=true' | sed 's/^kubectl //; s/^-n [^ ]* //' | cut -d' ' -f2 | tr '\n' ' ')"
case "$_md_order" in "rolebindings.rbac.authorization.k8s.io roles.rbac.authorization.k8s.io secrets serviceaccounts serviceaccounts validatingadmissionpolicies.admissionregistration.k8s.io namespaces ")
  ok "…in dependency order: bindings, roles, tokens, accounts, policies, the namespace LAST — and nothing absent is deleted" ;;
  *) bad "delete order" "deleted: ${_md_order}" ;; esac

md "$_md_live_all" -- delete --manifest demo/jobpath.yaml
[ "$_md_rc" -ne 0 ] && [ -z "$_md_log" ] && case "$_md_out" in *"delete needs --sha256"*) true ;; *) false ;; esac \
  && ok "delete without a digest is refused before kubectl is asked anything" || bad "delete without digest" "rc ${_md_rc}; kubectl: ${_md_log}; ${_md_out}"
md "$_md_live_all" -- delete --manifest demo/jobpath.yaml --sha256 "sha256:${_md_digest}"
if [ "$_md_rc" -ne 0 ] && case "$_md_out" in *"not the objects that were approved"*) true ;; *) false ;; esac \
   && ! grep_in "$_md_log" -q ' delete ' && [ "$_md_live" = "$_md_live_all" ]; then
  ok "a plan that is not the approved one (an object fewer) is refused, nothing deleted"
else bad "digest mismatch" "rc ${_md_rc}; kubectl: ${_md_log}; ${_md_out}"; fi

md "$_md_live_all" MW_MD_STUCK=runner-token -- delete --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray --sha256 "$_md_digest"
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"deletion_absent"*) false ;; *"REMAINS   Secret portal/runner-token"*"still on the cluster after the delete"*) true ;; *) false ;; esac \
  && ok "an object still there after its delete is RED, named, and no absence is reported" || bad "stuck object" "rc ${_md_rc}: ${_md_out}"
md "$_md_live_all" MW_MD_REFUSE_READ=secrets -- delete --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray --sha256 "$_md_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_live_all" ] && case "$_md_out" in *"REFUSED, not absent"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "a refused read is UNKNOWN, never 'absent' — and nothing is deleted" || bad "refused read" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "$_md_live_all" MW_MD_DENY_DELETE=ops -- delete --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray --sha256 "$_md_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_live_all" ] && case "$_md_out" in *"would not admit deleting Namespace ops"*) true ;; *) false ;; esac \
  && ok "a delete the server would not admit stops the run before anything is deleted" || bad "server refusal" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "" -- delete --manifest demo/jobpath.yaml --object ServiceAccount/portal/stray --sha256 "$_md_digest"
[ "$_md_rc" -eq 0 ] && ! grep_in "$_md_log" -q -- '--wait=true' && case "$_md_out" in *"deletion_present=0"*"deletion_absent=8"*) true ;; *) false ;; esac \
  && ok "a plan already gone deletes nothing and still verifies every object absent (a re-run is safe)" || bad "already gone" "rc ${_md_rc}; ${_md_out}"

# 🚨 THE KEPT WRITER PATH (Memex#314): every object of secret-writer.yaml is refused, whatever names it,
# before kubectl is asked anything.
for _md_kept in Namespace/memex-secrets ServiceAccount/memex-secrets/hosting-secret-writer Role/memex-secrets/hosting-secret-jobrunner \
    RoleBinding/memex-secrets/hosting-secret-jobrunner ClusterRole/hosting-secret-writer ClusterRoleBinding/hosting-secret-writer \
    ValidatingAdmissionPolicy/hosting-secret-writer-restart-only ValidatingAdmissionPolicyBinding/hosting-secret-writer-restart-only \
    ServiceAccount/control/hosting-secret-jobrunner Secret/control/hosting-jobrunner-token Secret/memex-secrets/anything; do
  md "" -- check --object "$_md_kept"
  if [ "$_md_rc" -ne 0 ] && [ -z "$_md_log" ] && case "$_md_out" in *"::hosting::"*) false ;; *"KEPT"*|*"a Namespace is deleted only when a committed manifest names it"*) true ;; *) false ;; esac; then
    ok "the kept writer path is refused: ${_md_kept}"
  else bad "kept object ${_md_kept}" "rc ${_md_rc}; kubectl: ${_md_log}; ${_md_out}"; fi
done
md_fixture writer \
  '{"kind":"Namespace","metadata":{"name":"memex-secrets"}}
{"kind":"ServiceAccount","metadata":{"name":"hosting-secret-jobrunner","namespace":"control"}}'
md "" -- check --manifest demo/writer.yaml
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"refused   Namespace memex-secrets: KEPT"*"refused   ServiceAccount control/hosting-secret-jobrunner: KEPT"*) true ;; *) false ;; esac \
  && ! grep_in "$_md_log" -q ' get ' \
  && ok "…and so is a manifest naming them (the namespace included), before the cluster is read" || bad "kept via manifest" "rc ${_md_rc}; ${_md_out}"
# Negative control: the deny list is exact — the retired job-runner in the old portal namespace, and a
# differently named token in control's namespace, are deletable.
md $'serviceaccounts memex hosting-jobrunner\nsecrets control hosting-jobrunner-token-old' -- check --object ServiceAccount/memex/hosting-jobrunner --object Secret/control/hosting-jobrunner-token-old
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"deletion_present=2"*) true ;; *) false ;; esac \
  && ok "negative control: objects outside the kept set (memex/hosting-jobrunner, a differently named control token) are admitted" || bad "deny list too wide" "rc ${_md_rc}; ${_md_out}"

# 🚨 IN USE: nothing a live workload still needs is deleted. The EXACT incident: deletemanifest-jobrunner-20261110
# deleted Secret memex/hosting-jobrunner-token while every memex portal pod mounted it as a live-only volume, and
# every roll since stuck in FailedMount. The workloads fixture is that state as measured (the Deployment template,
# three serving pods' ReplicaSet, the Pending new pod, a zero-replica ReplicaSet and a finished Job beside them).
MD_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/manifest-delete" && pwd)"
md_fixture jobrunner \
  '{"kind":"ServiceAccount","metadata":{"name":"hosting-jobrunner","namespace":"memex"}}
{"kind":"Secret","type":"kubernetes.io/service-account-token","metadata":{"name":"hosting-jobrunner-token","namespace":"memex"}}
{"kind":"Role","metadata":{"name":"hosting-jobrunner","namespace":"memex-ops"}}
{"kind":"RoleBinding","metadata":{"name":"hosting-jobrunner","namespace":"memex-ops"}}
{"kind":"ValidatingAdmissionPolicy","metadata":{"name":"hosting-jobrunner-no-privileged-identity"}}
{"kind":"ValidatingAdmissionPolicyBinding","metadata":{"name":"hosting-jobrunner-no-privileged-identity"}}'
_md_jr_live='serviceaccounts memex hosting-jobrunner
secrets memex hosting-jobrunner-token
roles.rbac.authorization.k8s.io memex-ops hosting-jobrunner
rolebindings.rbac.authorization.k8s.io memex-ops hosting-jobrunner'
md "$_md_jr_live" MW_MD_WORKLOADS="$MD_FIX/workloads-mounted.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- check --manifest demo/jobrunner.yaml
if [ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_jr_live" ] && case "$_md_out" in
     *"IN USE    Secret memex/hosting-jobrunner-token — Deployment memex/memex-portal-deployment mounts it as volume hosting-jobrunner-token"*"::hosting:: deletion_in_use=1"*"still used by a live workload"*) true ;; *) false ;; esac; then
  ok "the jobrunner-token case: a dry run refuses the Secret the portal Deployment still mounts, naming the Deployment and the volume"
else bad "jobrunner-token in use (check)" "rc ${_md_rc}; ${_md_out}"; fi
case "$_md_out" in *"IN USE    Secret memex/hosting-jobrunner-token — Pod memex/memex-portal-deployment-5d79dc75b6-fwtkc mounts it"*"IN USE    Secret memex/hosting-jobrunner-token — Pod memex/memex-portal-deployment-cf468fdd4-r289s mounts it"*) ok "…and every live pod that mounts it, the Pending one included" ;;
  *) bad "jobrunner-token pods named" "${_md_out}" ;; esac
case "$_md_out" in *"0ld0000000"*|*"hosting-op-old"*) bad "history is not a use" "a zero-replica ReplicaSet or a finished Job was named: ${_md_out}" ;;
  *) ok "…but not a zero-replica ReplicaSet or a finished Job: history is not a use" ;; esac
_md_jr_digest="$(md_sha_of "$(printf '%s\n' 'Role|memex-ops|hosting-jobrunner' 'RoleBinding|memex-ops|hosting-jobrunner' 'Secret|memex|hosting-jobrunner-token' \
  'ServiceAccount|memex|hosting-jobrunner' 'ValidatingAdmissionPolicy||hosting-jobrunner-no-privileged-identity' \
  'ValidatingAdmissionPolicyBinding||hosting-jobrunner-no-privileged-identity' | LC_ALL=C sort -u)"$'\n')"
md "$_md_jr_live" MW_MD_WORKLOADS="$MD_FIX/workloads-mounted.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- delete --manifest demo/jobrunner.yaml --sha256 "$_md_jr_digest"
if [ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_jr_live" ] && ! grep_in "$_md_log" -q -- '--wait=true' \
   && case "$_md_out" in *"IN USE    Secret memex/hosting-jobrunner-token"*"Nothing was deleted"*) true ;; *) false ;; esac; then
  ok "…and the APPROVED delete refuses too, before deleting anything — an approval cannot release an object in use"
else bad "jobrunner-token in use (delete)" "rc ${_md_rc}; kubectl: ${_md_log}; ${_md_out}"; fi
# Negative control: the same plan once the volume is retired — nothing live references the token (a Failed pod of
# the old ReplicaSet still names it, and is not live), so the check passes and the delete deletes.
md "$_md_jr_live" MW_MD_WORKLOADS="$MD_FIX/workloads-fixed.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- check --manifest demo/jobrunner.yaml
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"IN USE"*) false ;; *"::hosting:: deletion_in_use=0"*"::hosting:: deletion_check="*) true ;; *) false ;; esac \
  && ok "negative control: with the volume retired the same plan is not in use (deletion_in_use=0) and the check passes" || bad "jobrunner-token not in use" "rc ${_md_rc}; ${_md_out}"
md "$_md_jr_live" MW_MD_WORKLOADS="$MD_FIX/workloads-fixed.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- delete --manifest demo/jobrunner.yaml --sha256 "$_md_jr_digest"
[ "$_md_rc" -eq 0 ] && [ -z "$_md_live" ] && case "$_md_out" in *"deletion_absent=6"*) true ;; *) false ;; esac \
  && ok "…and its delete runs and reads every object back absent" || bad "jobrunner delete after retirement" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
# An ABSENT object something still mounts is NAMED (that state is what wedges a roll), but deletes nothing, so it
# does not refuse — the re-run of an already-executed plan is how the stuck state is diagnosed.
md 'serviceaccounts memex hosting-jobrunner' MW_MD_WORKLOADS="$MD_FIX/workloads-mounted.json" -- check --object Secret/memex/hosting-jobrunner-token
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"dangling  Secret memex/hosting-jobrunner-token is ABSENT, yet Deployment memex/memex-portal-deployment mounts it as volume hosting-jobrunner-token"*"deletion_in_use=0"*) true ;; *) false ;; esac \
  && ok "an absent object a live workload still mounts is named as DANGLING (the stuck-roll state), without refusing a no-op" || bad "dangling reference" "rc ${_md_rc}; ${_md_out}"
# The identity edges: the ServiceAccount a live pod runs as, the RoleBinding whose subject it is, the Role that
# binding grants — and, cluster-wide, a ClusterRoleBinding/ClusterRole reached the same way; a Namespace a live pod runs in.
md "$_md_jr_live" MW_MD_WORKLOADS="$MD_FIX/workloads-runner.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- check --manifest demo/jobrunner.yaml
if [ "$_md_rc" -ne 0 ] && case "$_md_out" in
     *"IN USE    RoleBinding memex-ops/hosting-jobrunner — Pod memex/hosting-jobrunner-live binds ServiceAccount memex/hosting-jobrunner, which it runs as"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"IN USE    Role memex-ops/hosting-jobrunner — Pod memex/hosting-jobrunner-live is granted it through RoleBinding memex-ops/hosting-jobrunner"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"IN USE    ServiceAccount memex/hosting-jobrunner — Pod memex/hosting-jobrunner-live runs as it"*"deletion_in_use=3"*) true ;; *) false ;; esac; then
  ok "a ServiceAccount a live pod runs as is in use — and so are the RoleBinding naming it as subject and the Role it grants"
else bad "identity in use" "rc ${_md_rc}; ${_md_out}"; fi
md $'clusterroles.rbac.authorization.k8s.io - hosting-operator\nclusterrolebindings.rbac.authorization.k8s.io - hosting-operator' \
  MW_MD_WORKLOADS="$MD_FIX/workloads-runner.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- check --object ClusterRole/hosting-operator --object ClusterRoleBinding/hosting-operator
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"IN USE    ClusterRoleBinding hosting-operator — Pod memex-ops/hosting-op-live binds ServiceAccount memex-ops/hosting-operator"*"deletion_in_use=2"*) true ;; *) false ;; esac \
  && ok "…cluster-wide too: a ClusterRoleBinding (and its ClusterRole) whose subject a live pod runs as" || bad "cluster identity in use" "rc ${_md_rc}; ${_md_out}"
md $'clusterroles.rbac.authorization.k8s.io - hosting-operator\nclusterrolebindings.rbac.authorization.k8s.io - hosting-operator' \
  MW_MD_WORKLOADS="$MD_FIX/workloads-fixed.json" MW_MD_BINDINGS="$MD_FIX/bindings.json" -- check --object ClusterRole/hosting-operator --object ClusterRoleBinding/hosting-operator
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"deletion_in_use=0"*) true ;; *) false ;; esac \
  && ok "negative control: the same binding is NOT in use when no live pod runs as its subject" || bad "cluster identity not in use" "rc ${_md_rc}; ${_md_out}"
md_fixture opsns '{"kind":"Namespace","metadata":{"name":"memex-ops"}}'
md 'namespaces - memex-ops' MW_MD_WORKLOADS="$MD_FIX/workloads-runner.json" -- check --manifest demo/opsns.yaml
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"IN USE    Namespace memex-ops — Pod memex-ops/hosting-op-live runs in it"*) true ;; *) false ;; esac \
  && ok "a Namespace a live pod still runs in is in use" || bad "namespace in use" "rc ${_md_rc}; ${_md_out}"
# A volume's own CREDENTIAL is a use too: the kubelet needs it to mount (CSI nodePublishSecretRef, azureFile
# secretName) — deleting it wedges new pods in ContainerCreating exactly as the incident did. So is a Secret the
# ServiceAccount a pod runs as carries as imagePullSecrets: admission copies it into every NEW pod.
md $'secrets memex kv-creds\nsecrets memex files-creds\nsecrets memex registry-pull' \
  MW_MD_WORKLOADS="$MD_FIX/workloads-csi.json" MW_MD_SERVICEACCOUNTS="$MD_FIX/serviceaccounts.json" \
  -- check --object Secret/memex/kv-creds --object Secret/memex/files-creds --object Secret/memex/registry-pull
if [ "$_md_rc" -ne 0 ] && case "$_md_out" in *"deletion_in_use=3"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"IN USE    Secret memex/kv-creds — Deployment memex/memex-portal-deployment mounts volume memex-kv-secrets with it (CSI nodePublishSecretRef)"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"IN USE    Secret memex/files-creds — Deployment memex/memex-portal-deployment mounts volume files with it (azureFile secretName)"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"IN USE    Secret memex/registry-pull — Deployment memex/memex-portal-deployment pulls its image with it through ServiceAccount memex/memex-portal, which it runs as"*) true ;; *) false ;; esac; then
  ok "a volume's mount credential (CSI, azureFile) and the pull secret of the ServiceAccount a pod runs as are in use"
else bad "volume credential / ServiceAccount pull secret in use" "rc ${_md_rc}; ${_md_out}"; fi
md 'secrets memex idle-pull' MW_MD_WORKLOADS="$MD_FIX/workloads-csi.json" MW_MD_SERVICEACCOUNTS="$MD_FIX/serviceaccounts.json" -- check --object Secret/memex/idle-pull
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"deletion_in_use=0"*) true ;; *) false ;; esac \
  && ok "negative control: the pull secret of a ServiceAccount NO live pod runs as is not in use" || bad "idle SA pull secret" "rc ${_md_rc}; ${_md_out}"
md "$_md_jr_live" MW_MD_REFUSE_READ=serviceaccounts -- check --object Secret/memex/hosting-jobrunner-token
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"could not list the cluster's ServiceAccounts"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "a refused ServiceAccount read is UNKNOWN too" || bad "refused SA read" "rc ${_md_rc}; ${_md_out}"
md "$_md_jr_live" MW_MD_REFUSE_READ=pods -- delete --manifest demo/jobrunner.yaml --sha256 "$_md_jr_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_jr_live" ] && case "$_md_out" in *"could not list the cluster's pods and workloads"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "a refused workload read is UNKNOWN, never 'nobody uses it' — and nothing is deleted" || bad "refused workload read" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"

refuses_hard "a typed Namespace is refused (only a committed manifest may name one)" "a Namespace is deleted only when a committed manifest names it" hosting-manifest-delete check --object Namespace/memex
refuses_hard "a cluster-scoped kind with a namespace is refused" "is cluster-scoped" hosting-manifest-delete check --object ClusterRole/ns/x
refuses_hard "a namespaced kind without one is refused" "is namespaced" hosting-manifest-delete check --object ServiceAccount/x
refuses_hard "a kind outside the lane's set is refused (a Deployment)" "kind Deployment is not one this lane deletes" hosting-manifest-delete check --object Deployment/memex/memex-portal-deployment
refuses_hard "an object name that is not a DNS name is refused" "is not a DNS name" hosting-manifest-delete check --object 'ServiceAccount/memex/x;id'
refuses_hard "a system: object is refused" "is not a DNS name" hosting-manifest-delete check --object ClusterRoleBinding/system:node
refuses_hard "a path out of deploy/aks/manifests is refused" "is not a path under deploy/aks/manifests" hosting-manifest-delete check --manifest ../etc/x.yaml
refuses_hard "the mode is check or delete" "check or delete" hosting-manifest-delete apply --manifest demo/jobpath.yaml
refuses_hard "a plan names something" "name what to delete" hosting-manifest-delete check
md_fixture unscoped '{"kind":"Role","metadata":{"name":"r"}}'
md "" -- check --manifest demo/unscoped.yaml
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"a namespaced kind with no namespace"*) true ;; *) false ;; esac \
  && ok "a manifest object of a namespaced kind with no namespace is refused, never resolved against a default" || bad "unscoped" "${_md_out}"

# ── a PersistentVolumeClaim takes its storage with it: the Retain volume and the Azure Files share (Memex#1319) ──
MD_PVC="$MD_FIX/pvc"
_md_pvc_live=$'persistentvolumeclaims control build-cache\npersistentvolumes - pvc-1111\nazurefileshares MC_rg_cluster/acct0123456789 pvc-1111\nsecrets control keep-me'
_md_pvc_digest="$(md_sha_of "$(printf '%s\n' 'AzureFileShare|MC_rg_cluster/acct0123456789|pvc-1111' 'PersistentVolumeClaim|control|build-cache' 'PersistentVolume||pvc-1111')"$'\n')"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/build-cache
if [ "$_md_rc" -eq 0 ] && [ "$_md_live" = "$_md_pvc_live" ] && case "$_md_out" in
     *"derived   PersistentVolume pvc-1111 — the storage of claim control/build-cache, reclaimPolicy Retain"*"derived   AzureFileShare MC_rg_cluster/acct0123456789/pvc-1111"*"deletion_objects=3"*"deletion_digest=sha256:${_md_pvc_digest}"*) true ;; *) false ;; esac \
   && case "$_md_out" in *"present   AzureFileShare MC_rg_cluster/acct0123456789/pvc-1111 — holds 0 byte(s) (quota 100 GiB"*"deletion_present=3"*"deletion_share_bytes=0"*"deletion_in_use=0"*"deletion_check=sha256:${_md_pvc_digest}"*) true ;; *) false ;; esac \
   && ! grep_in "$(grep_in "$_md_log" -v -- '--dry-run')" -q ' delete '; then
  ok "a claim's check derives its Retain volume and its Azure Files share into the digest-bound plan, reports the share's size, deletes nothing"
else bad "claim check" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"; fi
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
# (sed, never awk: the operator image has no awk.)
_md_order="$(grep_in "$_md_log" -E -- '--wait=true|share-rm delete' | sed -E 's/^az .*/share/; s/^kubectl (-n [^ ]* )?delete ([^ ]*) .*/\2/' | tr '\n' ' ')"
if [ "$_md_rc" -eq 0 ] && [ "$_md_live" = 'secrets control keep-me' ] && [ "$_md_order" = "persistentvolumeclaims persistentvolumes share " ] \
   && case "$_md_out" in *"gone      PersistentVolumeClaim control/build-cache"*"gone      PersistentVolume pvc-1111"*"gone      AzureFileShare MC_rg_cluster/acct0123456789/pvc-1111"*"deletion_absent=3"*) true ;; *) false ;; esac; then
  ok "…and the delete removes the claim, then the volume, then the share, and reads all three back gone"
else bad "claim delete" "rc ${_md_rc}; order: ${_md_order}; live: ${_md_live}; ${_md_out}"; fi
# A re-run after the claim went (a partial delete) finds the volume by its claimRef and composes the SAME plan.
md $'persistentvolumes - pvc-1111\nazurefileshares MC_rg_cluster/acct0123456789 pvc-1111' MW_MD_OBJECTS="$MD_PVC" -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -eq 0 ] && [ -z "$_md_live" ] && case "$_md_out" in *"is absent; PersistentVolume pvc-1111 still names it"*"deletion_absent=3"*) true ;; *) false ;; esac \
  && ok "…a re-run after the claim is gone derives the same volume and share from the volume's claimRef and finishes them" || bad "claim re-run" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md $'persistentvolumes - pvc-1111\nazurefileshares MC_rg_cluster/acct0123456789 pvc-1111' MW_MD_OBJECTS="$MD_PVC" MW_MD_STUCK_SHARE=pvc-1111 -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"deletion_absent"*) false ;; *"REMAINS   AzureFileShare MC_rg_cluster/acct0123456789/pvc-1111"*) true ;; *) false ;; esac \
  && ok "…a share still there after its delete is RED and named" || bad "stuck share" "rc ${_md_rc}; ${_md_out}"
# 🚨 IN USE: a live workload that mounts the claim — or reads the share INLINE from any namespace — refuses the plan.
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_WORKLOADS="$MD_FIX/workloads-pvc.json" -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_pvc_live" ] && ! grep_in "$_md_log" -q -- '--wait=true' \
  && case "$_md_out" in *"IN USE    PersistentVolumeClaim control/build-cache — Deployment control/build-host mounts it as volume cache"*"Nothing was deleted"*) true ;; *) false ;; esac \
  && ok "a claim a live workload template mounts is IN USE: refused, nothing deleted" || bad "claim in use" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_WORKLOADS="$MD_FIX/workloads-share-inline.json" -- check --object PersistentVolumeClaim/control/build-cache
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"IN USE    AzureFileShare MC_rg_cluster/acct0123456789/pvc-1111 — Pod memex/reader-0 mounts the share inline as volume files (azureFile)"*) true ;; *) false ;; esac \
  && ok "…and so is a share a pod in ANOTHER namespace mounts inline, with no claim at all" || bad "share in use inline" "rc ${_md_rc}; ${_md_out}"
# The share's size: empty needs nothing; data needs its exact size named; a size that changed is refused.
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_SHARE_BYTES=4096 -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_pvc_live" ] \
  && case "$_md_out" in *"holds 4096 byte(s)"*"deletion_share_bytes=4096"*"HOLDS 4096 byte(s)"*"--share-bytes control/build-cache=4096"*"Nothing was deleted"*) true ;; *) false ;; esac \
  && ok "a share that holds data is refused unless the request names its size — the dry run says the size and the flag" || bad "share holds data" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_SHARE_BYTES=4096 -- delete --object PersistentVolumeClaim/control/build-cache --share-bytes control/build-cache=4096 --sha256 "$_md_pvc_digest"
[ "$_md_rc" -eq 0 ] && [ "$_md_live" = 'secrets control keep-me' ] && case "$_md_out" in *"deletion_absent=3"*) true ;; *) false ;; esac \
  && ok "…and deleted when the request names exactly that size" || bad "share size named" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_SHARE_BYTES=8192 -- delete --object PersistentVolumeClaim/control/build-cache --share-bytes control/build-cache=4096 --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_pvc_live" ] && case "$_md_out" in *"names 4096 byte(s)"*"holds 8192 now"*) true ;; *) false ;; esac \
  && ok "…and refused when the share grew since the size was named" || bad "share grew" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_REFUSE_AZ=1 -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_pvc_live" ] && case "$_md_out" in *"REFUSED, not absent"*"share"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "a refused share read is UNKNOWN, never 'absent' — nothing deleted" || bad "share read refused" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
# The volume refusals — each before the digest, so nothing is ever deleted.
md $'persistentvolumeclaims control shared-a\npersistentvolumes - pvc-2222\npersistentvolumes - pvc-2223' MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/shared-a
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"deletion_digest"*) false ;; *"is ALSO the storage of pvc-2223 (claim memex/shared-b)"*) true ;; *) false ;; esac \
  && ok "a share another volume (another namespace's claim) is backed by is refused" || bad "shared share" "rc ${_md_rc}; ${_md_out}"
md $'persistentvolumeclaims control deleting\npersistentvolumes - pvc-3333' MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/deleting
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"reclaimPolicy Delete, not Retain"*) true ;; *) false ;; esac \
  && ok "a volume that is not Retain is refused (its provisioner owns its storage)" || bad "not retain" "rc ${_md_rc}; ${_md_out}"
md $'persistentvolumeclaims control disk\npersistentvolumes - pvc-4444' MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/disk
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"disk.csi.azure.com, not Azure Files"*) true ;; *) false ;; esac \
  && ok "a volume that is not Azure Files is refused (its storage cannot be verified)" || bad "not azure files" "rc ${_md_rc}; ${_md_out}"
md $'persistentvolumeclaims control artifacts\npersistentvolumes - pvc-5555' MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/artifacts
[ "$_md_rc" -ne 0 ] && case "$_md_out" in *"SHARED artifact store"*) true ;; *) false ;; esac \
  && ok "the shared artifact store's binding is refused" || bad "artifact store" "rc ${_md_rc}; ${_md_out}"
md 'persistentvolumeclaims control pending' MW_MD_OBJECTS="$MD_PVC" -- check --object PersistentVolumeClaim/control/pending
[ "$_md_rc" -eq 0 ] && case "$_md_out" in *"is Pending and bound to no volume"*"deletion_objects=1"*) true ;; *) false ;; esac \
  && ok "negative control: a Pending claim bound to nothing is the claim alone" || bad "pending claim" "rc ${_md_rc}; ${_md_out}"
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" MW_MD_NO_ACCOUNT=1 -- delete --object PersistentVolumeClaim/control/build-cache --sha256 "$_md_pvc_digest"
[ "$_md_rc" -ne 0 ] && [ "$_md_live" = "$_md_pvc_live" ] && case "$_md_out" in *"absent    AzureFileShare"*) false ;; *"could not read Azure Files share"*"ResourceNotFound"*"UNKNOWN"*) true ;; *) false ;; esac \
  && ok "a storage account that is not found (a wrongly resolved share) is UNKNOWN, never an absent share — nothing deleted" || bad "account not found" "rc ${_md_rc}; live: ${_md_live}; ${_md_out}"
md_fixture claimfile '{"kind":"PersistentVolumeClaim","metadata":{"namespace":"control","name":"build-cache"}}'
md "$_md_pvc_live" MW_MD_OBJECTS="$MD_PVC" -- check --manifest demo/claimfile.yaml
[ "$_md_rc" -ne 0 ] && ! grep_in "$_md_log" -q ' get ' && case "$_md_out" in *"named by --object only, never by a manifest"*) true ;; *) false ;; esac \
  && ok "a claim is named by --object only (its share-size acknowledgement must be able to name it), never by a manifest" || bad "manifest claim" "rc ${_md_rc}; ${_md_out}"
refuses_hard "a PersistentVolume is never named — only derived from its claim" "is never named" hosting-manifest-delete check --object PersistentVolume/pvc-1111
refuses_hard "--share-bytes must name a claim the plan deletes" "which no --object PersistentVolumeClaim/control/other of this plan deletes" hosting-manifest-delete check --object PersistentVolumeClaim/control/build-cache --share-bytes control/other=0
refuses_hard "--share-bytes names each claim once" "more than once" hosting-manifest-delete check --object PersistentVolumeClaim/control/build-cache --share-bytes control/build-cache=1 --share-bytes control/build-cache=2
refuses_hard "--share-bytes is <namespace>/<claim>=<bytes>" "is not <namespace>/<claim>=<bytes>" hosting-manifest-delete check --object PersistentVolumeClaim/control/build-cache --share-bytes 'control/build-cache=1;id'
rm -rf "$_md_root"
unset _md_pvc_live _md_pvc_digest MD_PVC _md_out _md_rc _md_log _md_live _md_root _md_digest _md_canon _md_live_all _md_order _md_kept _md_state

echo "── hosting-kv-status / hosting-kv-state: status and lifecycle from METADATA, never a value ──"
# The write-only secret GUI's read side (policy secrets-write-only-entry): existence, enabled,
# dates, soft-delete and the write-time tags — from `list` alone. The stub is the WRITER identity:
# it refuses `show`/`download`, so a verb that reads a value is red here.
KVST_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-status" && pwd)"
kvst() {  # kvst <verb> [env…] -- <args…>; sets $_kvst_out $_kvst_rc $_kvst_log
  local verb="$1" envs=(); shift
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _kvst_state="$(mktemp -d)"
  _kvst_out="$(env "${envs[@]}" PATH="$KVST_STUBS:$PATH" HOSTING_KVST_STATE="$_kvst_state" "$verb" "$@" 2>&1)"; _kvst_rc=$?
  _kvst_log="$(cat "$_kvst_state/az.log" 2>/dev/null || true)"
  rm -rf "$_kvst_state"
}
kvst_fact() {  # the decoded kv_status fact for <name>
  printf '%s\n' "$_kvst_out" | sed -n 's/^::hosting:: kv_status=//p' | while IFS= read -r b; do printf '%s' "$b" | base64 -d; echo; done | jq -c --arg n "$1" 'select(.name == $n)'
}
kvst hosting-kv-status -- --vault kv-example --prefix acme- --object acme-Never
[ "$_kvst_rc" -eq 0 ] && ok "kv-status answers for a prefix and a named object" || bad "kv-status" "exited ${_kvst_rc}: ${_kvst_out}"
case "$(kvst_fact acme-Stripe-SecretKey)" in *'"present":true'*'"enabled":true'*'"fingerprint":"sha256:0123456789ab"'*'"setBy":"alice@example.com"'*'"source":"paste"'*) ok "…a set object: present, enabled, fingerprint, set-by, source" ;; *) bad "set object status" "got: $(kvst_fact acme-Stripe-SecretKey)" ;; esac
case "$(kvst_fact acme-Old)" in *'"present":true'*'"enabled":false'*'"fingerprint":null'*) ok "…a disabled object written before the tags existed: enabled=false, no fingerprint" ;; *) bad "old object status" "got: $(kvst_fact acme-Old)" ;; esac
case "$(kvst_fact acme-Gone)" in *'"present":false'*'"deleted":true'*'"recoverableUntil":"2026-12-01'*) ok "…a soft-deleted object: recoverable, with its purge date" ;; *) bad "deleted status" "got: $(kvst_fact acme-Gone)" ;; esac
case "$(kvst_fact acme-Never)" in *'"present":false'*'"deleted":false'*) ok "…an object the vault never held: not set (an answer, not a failure)" ;; *) bad "absent status" "got: $(kvst_fact acme-Never)" ;; esac
[ -z "$(kvst_fact other-Thing)" ] && ok "…and nothing outside the prefix" || bad "prefix scope" "reported other-Thing"
case "$_kvst_out" in *"::hosting:: kv_status_count=4"*) ok "…counting what it reported" ;; *) bad "count" "said: ${_kvst_out}" ;; esac
case "$_kvst_log" in *"secret show"*|*"secret download"*) bad "kv-status never reads a value" "az saw: ${_kvst_log}" ;; *) ok "kv-status never reads a value" ;; esac
kvst hosting-kv-status HOSTING_KVST_LIST_FAIL=1 -- --vault kv-example --object acme-X
[ "$_kvst_rc" -ne 0 ] && ok "a vault the writer cannot LIST is RED — never 'nothing is there'" || bad "list refused" "exited 0: ${_kvst_out}"
refuses_hard "kv-status needs objects or a prefix" "name the objects" hosting-kv-status --vault V

kvst hosting-kv-state -- --vault kv-example --object acme-Old --op disable --set-by alice@example.com
[ "$_kvst_rc" -eq 0 ] && ok "kv-state disables an object" || bad "disable" "exited ${_kvst_rc}: ${_kvst_out}"
case "$_kvst_log" in *"set-attributes"*"--enabled false"*) ok "…through set-attributes --enabled false" ;; *) bad "disable argv" "az saw: ${_kvst_log}" ;; esac
case "$_kvst_log" in *"--tags"*) bad "…without --tags (which would wipe the write-time fingerprint)" "az saw: ${_kvst_log}" ;; *) ok "…without --tags (which would wipe the write-time fingerprint)" ;; esac
kvst hosting-kv-state -- --vault kv-example --object acme-Gone --op purge
[ "$_kvst_rc" -eq 0 ] && ok "kv-state purges an object that is ALREADY soft-deleted" || bad "purge deleted" "exited ${_kvst_rc}: ${_kvst_out}"
kvst hosting-kv-state -- --vault kv-example --object acme-Stripe-SecretKey --op purge
[ "$_kvst_rc" -ne 0 ] && ok "…and refuses to purge a LIVE object (delete first, then purge)" || bad "purge live refused" "exited 0"
case "$_kvst_log" in *"secret purge"*) bad "…without calling purge at all" "az saw: ${_kvst_log}" ;; *) ok "…without calling purge at all" ;; esac
refuses_hard "kv-state refuses an unknown op" "is not one of" hosting-kv-state --vault V --object o --op read
refuses_hard "kv-state needs --object" "missing required flag --object" hosting-kv-state --vault V --op delete
unset _kvst_out _kvst_rc _kvst_log _kvst_state

# ── every kind the CHART renders is writable by the operator's ClusterRole ─────────────────────
# core #3774 rendered a PodDisruptionBudget; the role could only read them; the next Reconcile of
# memex failed inside helm. A chart change that renders a new kind lands with its grant, or this
# case is red naming the kind and the rule.
ck_out="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/check-chart-kinds-granted.sh" 2>&1)"; ck_rc=$?
if [ "$ck_rc" -eq 0 ]; then
  ok "every kind the chart renders is writable by operator-rbac.yaml ($(printf '%s' "$ck_out" | tail -1 | sed 's/^check-chart-kinds-granted: //'))"
else
  bad "every kind the chart renders is writable by operator-rbac.yaml" "$ck_out"
fi

# ── hosting-db-release: DENIED and ABSENT are different answers (MeshWeaver#4722) ────────────────
#
# 🚨 The defect these pin. The platform-layer preflight reads two CLUSTER-SCOPED things — the CNPG
# CRD and whether a `workload=db` node pool exists. The probes were written `2>/dev/null`, which
# discards the reason, so a Forbidden (the operator's ClusterRole lacking the grant) came out as
# "a node pool labelled workload=db" being MISSING: the operator announcing a platform layer is
# ABSENT when it was merely NOT PERMITTED TO LOOK, sending the reader off to provision a pool that
# already exists. Same shape as the `Not found` that closed #1391 and was re-filed as #3883.
#
# The grant exists now, so these do not guard today's cluster — they guard the FUTURE one. An RBAC
# change that takes the permission away must make the script say "refused", never "absent".
DBR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/db-release" && pwd)"
DBR_CHART="$(mktemp -d)"

# <forbid> <absent> — run the command with the stub in front of PATH, in a subshell so the exported
# knobs cannot leak into any later test.
dbr() {
  ( export PATH="$DBR_STUBS:$PATH" HOSTING_DB_CHART="$DBR_CHART" \
           HOSTING_DB_STUB_FORBID="$1" HOSTING_DB_STUB_ABSENT="$2"
    hosting-db-release --namespace fabrikam --release fabrikam-db --database fabrikam )
}

refuses_hard "a Forbidden on nodes is REFUSED, not an absent node pool" \
  "REFUSED, not absent" dbr "nodes" ""
refuses_hard "a Forbidden on the CNPG CRD is REFUSED, not an absent operator" \
  "REFUSED, not absent" dbr "crd" ""
refuses_hard "an EMPTY node list is still ABSENT — the discrimination cuts both ways" \
  "lacks the database platform layer" dbr "" "nodes"
refuses_hard "an absent CRD is still ABSENT" \
  "lacks the database platform layer" dbr "" "crd"

# 🚨 THE CONTROL THAT MATTERS, and the one the phrase checks above cannot make: a refusal must not
# ALSO claim the layer is absent. Reporting both would restore the very confusion — the reader still
# goes and provisions a node pool — while every "does it say REFUSED" assertion stayed green.
_dbr_out="$(dbr "nodes" "" 2>&1)"
case "$_dbr_out" in
  *"lacks the database platform layer"*)
    bad "a Forbidden never also claims the platform layer is absent" "it said BOTH: ${_dbr_out}" ;;
  *"REFUSED, not absent"*)
    ok  "a Forbidden never also claims the platform layer is absent" ;;
  *)
    bad "a Forbidden never also claims the platform layer is absent" "said neither: ${_dbr_out}" ;;
esac

# And the happy path reaches PAST the preflight — otherwise every assertion above would pass on a
# command that refuses unconditionally, which is the "guard that checked nothing" shape.
_dbr_ok="$(dbr "" "" 2>&1)"
case "$_dbr_ok" in
  *"REFUSED, not absent"*|*"lacks the database platform layer"*)
    bad "a healthy platform layer passes the preflight" "it refused: ${_dbr_ok}" ;;
  *) ok "a healthy platform layer passes the preflight" ;;
esac

# ── the SAME defect forty lines below the fix: the credentials Secret (MeshWeaver#4722) ─────────
#
# 🚨 WHY THESE EXIST. #4436 fixed the three platform-layer probes above and left this read alone:
#   pw_len="$(kubectl … get secret "${release}-app" -o jsonpath='{.data.password}' 2>/dev/null | wc -c …)"
# — the same `2>/dev/null`, in the same file, inside a PIPE where no `||` could have caught it.
# Measured on main before this change, ALL THREE of Forbidden, absent-Secret and
# present-but-no-password-key produced ONE sentence, byte for byte:
#   "its credentials Secret fabrikam-db-app carries no password … Read the operator's log in
#    cnpg-system."
# So a missing ClusterRole grant sent the reader to CloudNativePG's log, and the operator stated
# the CONTENTS of a Secret it had never read. Three states, three sentences, or this is red.
_dbs_out() { ( export PATH="$DBR_STUBS:$PATH" HOSTING_DB_CHART="$DBR_CHART" \
                      HOSTING_DB_STUB_FORBID="$1" HOSTING_DB_STUB_ABSENT="$2"
               hosting-db-release --namespace fabrikam --release fabrikam-db --database fabrikam ) 2>&1; }

_dbs="$(_dbs_out "secret" "")"
case "$_dbs" in
  *"carries no password"*|*"carries NO password key"*)
    bad "a Forbidden on the credentials Secret is REFUSED, not an empty password" "it stated the Secret's contents: ${_dbs}" ;;
  *"REFUSED, not absent"*) ok "a Forbidden on the credentials Secret is REFUSED, not an empty password" ;;
  *) bad "a Forbidden on the credentials Secret is REFUSED, not an empty password" "said neither: ${_dbs}" ;;
esac

_dbs="$(_dbs_out "" "secret")"
case "$_dbs" in
  *"REFUSED"*) bad "an ABSENT credentials Secret is ABSENT, not refused" "the discrimination points the wrong way: ${_dbs}" ;;
  *"is ABSENT in fabrikam"*) ok "an ABSENT credentials Secret is ABSENT, not refused" ;;
  *) bad "an ABSENT credentials Secret is ABSENT, not refused" "said neither: ${_dbs}" ;;
esac

# 🚨 THE CONTROL ON THE OTHER SIDE — the state the old sentence was actually ABOUT must keep its
# own answer. A discrimination that renamed every case would pass both assertions above while
# losing the one reading that was correct all along.
_dbs="$(_dbs_out "" "password")"
case "$_dbs" in
  *"carries NO password key"*) ok "a Secret that EXISTS with no password key still says so — the reading that was right all along" ;;
  *) bad "a Secret that EXISTS with no password key still says so" "said: ${_dbs}" ;;
esac

# …and the whole command still SUCCEEDS when everything is there, reporting the two facts the mesh
# reads. Without this every assertion above would pass on a command that refuses unconditionally.
_dbs="$(_dbs_out "" "")"; _dbs_rc=$?
case "$_dbs" in
  *"::hosting:: db_release=fabrikam-db"*)
    [ "$_dbs_rc" -eq 0 ] && ok "a healthy database release reports db_release and exits 0" \
      || bad "a healthy database release reports db_release and exits 0" "rc=${_dbs_rc}: ${_dbs}" ;;
  *) bad "a healthy database release reports db_release and exits 0" "never reported it: ${_dbs}" ;;
esac

# ── hosting::probe itself: the primitive every one of those sites now depends on ─────────────────
# It moved out of hosting-db-release into _common.sh because a discrimination only one script can
# reach is one the next script will not make — which is exactly how the five sites above survived
# the fix that named them. Three answers, pinned directly.
_probe_case() {  # <expected rc> <what> <cmd…>
  local want="$1" what="$2"; shift 2
  ( set +u; . "$(dirname -- "${BASH_SOURCE[0]}")/../bin/_common.sh" 2>/dev/null
    hosting::probe "$@" ); local rc=$?
  [ "$rc" = "$want" ] && ok "hosting::probe: $what" || bad "hosting::probe: $what" "returned ${rc}, expected ${want}"
}
_probe_case 0 "a read that answers is PRESENT"                  any    printf 'x'
_probe_case 2 "a Forbidden on stderr is REFUSED (2)"            any    bash -c 'echo "Error from server (Forbidden): nodes is forbidden" >&2; exit 1'
_probe_case 1 "any other failure is ABSENT (1)"                 any    bash -c 'echo "Error from server (NotFound): x not found" >&2; exit 1'
_probe_case 1 "exit 0 with no output is ABSENT under 'output'"  output true
_probe_case 0 "exit 0 with no output is PRESENT under 'any'"    any    true

# ── every kubectl READ in bin/ that discards stderr is DECLARED, with its reason ─────────────────
# The static half of the same defect. #4436 fixed three probes by hand and nothing compared the fix
# against its subject, so two more reads in that file and three in other commands kept collapsing
# REFUSED into ABSENT. Undeclared is red; a declaration whose call is gone is stale and red.
sd_out="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/check-stderr-discarded.sh" 2>&1)"; sd_rc=$?
if [ "$sd_rc" -eq 0 ]; then
  ok "every kubectl read in bin/ that discards stderr is declared ($(printf '%s' "$sd_out" | tail -1 | sed 's/^check-stderr-discarded: //'))"
else
  bad "every kubectl read in bin/ that discards stderr is declared" "$sd_out"
fi

# ── hosting-migrate: the Roll's migration runs as its OWN Job, and nothing moves until it succeeds ──
# 🚨 Systemorph/Memex#458/#460. A Roll was `kubectl set image` alone; across a db_version bump the new
# pod died on DbVersionGate behind old pods answering 200 (memex-cloud 2026-09-19, 8411 → 8955). The
# step runs the release's OWN migration Job (read from `helm get manifest`) with only the migration
# image moved, and its exit code is the gate the Roll's set-image sits behind. These cases pin: the
# Job is the release's (pull Secret, budget, envFrom, wait-for-postgres kept), BOTH the rehearsal and
# the migration container move to the target, succeeded is the only success, a failure / a vanished
# Job / a Job past its budget is a non-zero exit naming it, a Forbidden is REFUSED not absent, a
# release with no migration Job refuses, and a re-run per tag is idempotent.
echo
echo "── hosting-migrate: the migration runs as its own Job before the image moves ──"
MG_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/migrate" && pwd)"
MG_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/migrate" && pwd)"
_mg_img="cr.example.test/memex-migration:3.0.0-ci.9101"
_mg_job="memex-migration-roll-3-0-0-ci-9101"
_mg_new() { _mg_dir="$(mktemp -d)"; cp -R "$MG_FIXTURES/." "$_mg_dir/"; _mg_log="$_mg_dir/calls.log"; : > "$_mg_log"; }
_mg_run() { env PATH="$MG_STUBS:$PATH" HOSTING_MIGRATE_FIXTURE="$_mg_dir" HOSTING_MIGRATE_STUB_LOG="$_mg_log" \
  HOSTING_MIGRATE_INTERVAL=0 HOSTING_MIGRATE_GRACE=0 "$@" \
  hosting-migrate --namespace fabrikam --release fabrikam --image "$_mg_img" 2>&1; }

# absent → created from the release's Job, retargeted, waited on, completed
_mg_new; echo 2 > "$_mg_dir/polls"; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q "::hosting:: migration_job=${_mg_job}" \
   && grep_in "$_mg_out" -q '::hosting:: migration=completed' \
   && grep_in "$_mg_out" -q 'Database migration completed. Version: 57'; then
  ok "an absent Job is created, waited on, and only then reported completed"
else
  bad "an absent Job is created, waited on and reported completed" "rc=${_mg_rc} out: ${_mg_out}"
fi
_mg_c="$_mg_dir/created.json"
if [ -f "$_mg_c" ] \
   && [ "$(jq -r '.metadata.name' "$_mg_c")" = "$_mg_job" ] \
   && [ "$(jq -r '.spec.template.spec.containers[0].image' "$_mg_c")" = "$_mg_img" ] \
   && [ "$(jq -r '.spec.template.spec.initContainers[] | select(.name=="memex-migration-rehearsal") | .image' "$_mg_c")" = "$_mg_img" ] \
   && [ "$(jq -r '.spec.template.spec.initContainers[] | select(.name=="wait-for-postgres") | .image' "$_mg_c")" = "busybox:1.36" ]; then
  ok "BOTH migration containers (rehearsal + run) move to the target; wait-for-postgres keeps its image"
else
  bad "the migration containers move to the target and nothing else does" "$(cat "$_mg_c" 2>/dev/null)"
fi
if [ "$(jq -r '.spec.template.spec.imagePullSecrets[0].name' "$_mg_c")" = "registry-pull" ] \
   && [ "$(jq -r '.spec.activeDeadlineSeconds' "$_mg_c")" = "660" ] \
   && [ "$(jq -r '.spec.template.spec.containers[0].envFrom[1].secretRef.name' "$_mg_c")" = "memex-migration-secrets" ] \
   && [ "$(jq -r '.metadata.labels["app.kubernetes.io/component"]' "$_mg_c")" = "memex-migration" ]; then
  ok "the Job is the release's own: pull Secret, budget, envFrom and labels carried over"
else
  bad "the Job is the release's own" "$(cat "$_mg_c")"
fi
_mg_get="$(grep -n '^kubectl -n fabrikam get job' "$_mg_log" | tail -1 | cut -d: -f1)"
_mg_create="$(grep -n '^kubectl -n fabrikam create -f -' "$_mg_log" | head -1 | cut -d: -f1)"
[ -n "$_mg_create" ] && [ -n "$_mg_get" ] && [ "$_mg_get" -gt "$_mg_create" ] \
  && ok "the Job's status is read AFTER it was created (the wait is real)" \
  || bad "the Job's status is read after it was created" "$(cat "$_mg_log")"
rm -rf "$_mg_dir"

# 🚨 Systemorph/Memex#1414: a release applied BEFORE the chart gave its migration Job the portal's placement
# carries a Job with none, and the roll that would apply the newer chart sits behind this step. The Job then
# takes the SAME release's portal Deployment's nodeSelector / affinity / tolerations — and only when it
# declares none of the three itself.
_mg_portal='{"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"memex-portal-deployment","labels":{"app.kubernetes.io/component":"memex-portal"}},"spec":{"template":{"spec":{"nodeSelector":{"workload":"silos"},"tolerations":[{"key":"workload","operator":"Equal","value":"silos","effect":"NoSchedule"}],"containers":[{"name":"memex-portal","image":"cr.example.test/memex-portal-ai:1"}]}}}}'
_mg_new; echo succeeded > "$_mg_dir/outcome"
jq --argjson p "$_mg_portal" '.items += [$p]' "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_c="$_mg_dir/created.json"
if [ "$_mg_rc" -eq 0 ] && [ "$(jq -c '.spec.template.spec.nodeSelector' "$_mg_c")" = '{"workload":"silos"}' ] \
   && [ "$(jq -r '.spec.template.spec.tolerations[0].value' "$_mg_c")" = "silos" ] \
   && [ "$(jq -r '.spec.template.spec.affinity' "$_mg_c")" = "null" ] \
   && [ "$(jq -r '.spec.template.spec.containers[0].image' "$_mg_c")" = "$_mg_img" ] \
   && grep_in "$_mg_out" -q "placement the release's Job declares none"; then
  ok "a release Job with NO placement runs on the release's portal Deployment's nodeSelector and tolerations, and says so"
else
  bad "a placement-less release Job inherits the portal's placement" "rc=${_mg_rc} out: ${_mg_out} job: $(cat "$_mg_c" 2>/dev/null)"
fi
rm -rf "$_mg_dir"
# negative control: a Job that declares its own placement keeps it — the portal's is never merged over it
_mg_new; echo succeeded > "$_mg_dir/outcome"
jq --argjson p "$_mg_portal" '.items += [$p] | (.items[] | select(.kind=="Job") | .spec.template.spec.nodeSelector) = {"workload":"db"}' \
  "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_c="$_mg_dir/created.json"
if [ "$_mg_rc" -eq 0 ] && [ "$(jq -c '.spec.template.spec.nodeSelector' "$_mg_c")" = '{"workload":"db"}' ] \
   && [ "$(jq -r '.spec.template.spec.tolerations' "$_mg_c")" = "null" ] && ! grep_in "$_mg_out" -q "placement the release's Job"; then
  ok "a release Job that declares its own placement keeps it — nothing of the portal's is merged over it"
else
  bad "a Job's own placement wins" "rc=${_mg_rc} out: ${_mg_out} job: $(cat "$_mg_c" 2>/dev/null)"
fi
rm -rf "$_mg_dir"
# an explicit EMPTY affinity counts as none, the same as an empty nodeSelector or tolerations list
_mg_new; echo succeeded > "$_mg_dir/outcome"
jq --argjson p "$_mg_portal" '.items += [$p] | (.items[] | select(.kind=="Job") | .spec.template.spec.affinity) = {}' \
  "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_c="$_mg_dir/created.json"
if [ "$_mg_rc" -eq 0 ] && [ "$(jq -c '.spec.template.spec.nodeSelector' "$_mg_c")" = '{"workload":"silos"}' ] \
   && grep_in "$_mg_out" -q "placement the release's Job declares none"; then
  ok "an explicit empty affinity counts as no placement — the Job still inherits the portal's"
else
  bad "an empty affinity is no placement" "rc=${_mg_rc} out: ${_mg_out} job: $(cat "$_mg_c" 2>/dev/null)"
fi
rm -rf "$_mg_dir"
# and with no portal Deployment in the release, the Job is created exactly as before (no placement keys)
_mg_new; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_c="$_mg_dir/created.json"
if [ "$_mg_rc" -eq 0 ] && [ "$(jq -c '.spec.template.spec | [.nodeSelector, .affinity, .tolerations]' "$_mg_c")" = '[null,null,null]' ]; then
  ok "a release with no portal Deployment adds no placement to the Job"
else
  bad "no portal Deployment, no placement" "rc=${_mg_rc} job: $(cat "$_mg_c" 2>/dev/null)"
fi
rm -rf "$_mg_dir"

# already succeeded for this tag → reported, never re-run
_mg_new; echo succeeded > "$_mg_dir/job-state"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q '::hosting:: migration=completed' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "a Job that already SUCCEEDED for this tag is reported, not run again"
else
  bad "an already-succeeded Job is not run again" "rc=${_mg_rc} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"

# failed before → deleted and run again
_mg_new; echo failed > "$_mg_dir/job-state"; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_del="$(grep -n "delete job ${_mg_job}" "$_mg_log" | head -1 | cut -d: -f1)"
_mg_create="$(grep -n ' create -f -' "$_mg_log" | head -1 | cut -d: -f1)"
if [ "$_mg_rc" -eq 0 ] && [ -n "$_mg_del" ] && [ -n "$_mg_create" ] && [ "$_mg_del" -lt "$_mg_create" ]; then
  ok "a Job that FAILED before is deleted and run again — the last failure is not this run's verdict"
else
  bad "a previously failed Job is deleted and re-run" "rc=${_mg_rc} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"

# the Job fails → non-zero, names the Job, says the image must not move, never "completed"
_mg_new; echo 1 > "$_mg_dir/polls"; echo failed > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q "${_mg_job} FAILED" \
   && grep_in "$_mg_out" -q 'must not either' && ! grep_in "$_mg_out" -q 'migration=completed'; then
  ok "a FAILED migration exits non-zero, names the Job, and never reports completed"
else
  bad "a failed migration is a failed step" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# never finishes → stops at the Job's own budget, non-zero
_mg_new; echo hang > "$_mg_dir/outcome"
jq '(.items[] | select(.kind=="Job") | .spec.activeDeadlineSeconds) = 3' "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'has not completed after' && ! grep_in "$_mg_out" -q 'migration=completed'; then
  ok "a migration still running past its own budget is a failed step, not a pass"
else
  bad "a migration past its budget fails" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# REFUSED is not ABSENT: a Forbidden on the Job read stops before anything is created
_mg_new; echo forbidden > "$_mg_dir/job-state"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'REFUSED, not absent' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "a Forbidden on the Job read is REFUSED (not absent) and nothing is created"
else
  bad "a Forbidden job read is refused" "rc=${_mg_rc} out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"

# a release that renders no migration Job → refusal, nothing created
_mg_new; jq '.items |= map(select(.kind != "Job"))' "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'renders no migration Job' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "a release with no migration Job is a refusal — the image must not move without one"
else
  bad "a release with no migration Job refuses" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# 🚨 a release whose migration.image was written as the PORTAL image (control, helm revision 4,
# 2026-10-06): the chart's NAMED migration containers move to the target, wait-for-postgres does not,
# and the Roll migrates instead of refusing "nothing to retarget" forever.
_mg_new; jq '(.items[] | select(.kind=="Job") | .spec.template.spec | .containers[0].image, .initContainers[1].image) = "cr.example.test/memex-control:3.0.0-ci.10043"' \
  "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mg_c="$_mg_dir/created.json"
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q '::hosting:: migration=completed' && [ -f "$_mg_c" ] \
   && [ "$(jq -r '.spec.template.spec.containers[0].image' "$_mg_c")" = "$_mg_img" ] \
   && [ "$(jq -r '.spec.template.spec.initContainers[] | select(.name=="memex-migration-rehearsal") | .image' "$_mg_c")" = "$_mg_img" ] \
   && [ "$(jq -r '.spec.template.spec.initContainers[] | select(.name=="wait-for-postgres") | .image' "$_mg_c")" = "busybox:1.36" ]; then
  ok "a release whose migration Job runs the PORTAL image is healed: the named migration containers move to the target"
else
  bad "a portal-image migration Job is retargeted by container name" "rc=${_mg_rc} out: ${_mg_out} created: $(cat "$_mg_c" 2>/dev/null)"
fi
rm -rf "$_mg_dir"
# …but a Job with neither a memex-migration image NOR the chart's migration container names still refuses.
_mg_new; jq '(.items[] | select(.kind=="Job") | .spec.template.spec) |= (.containers[0].name = "something-else" | .containers[0].image = "cr.example.test/memex-control:1" | .initContainers |= map(select(.name != "memex-migration-rehearsal")))' \
  "$MG_FIXTURES/rendered.json" > "$_mg_dir/rendered.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'nothing to retarget' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "a Job with no migration container (by image or by name) still refuses — nothing else runs as the migration"
else
  bad "a Job with no migration container refuses" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# no release at all → refusal naming helm's answer
_mg_new; rm -f "$_mg_dir/manifest.yaml"
_mg_out="$(_mg_run env)"; _mg_rc=$?
[ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'has no readable manifest' \
  && ok "a release helm cannot find is a refusal naming helm's answer" \
  || bad "a missing release refuses" "rc=${_mg_rc} out: ${_mg_out}"
rm -rf "$_mg_dir"

# dry run: reads, narrates the create, creates nothing, waits for nothing
_mg_new
_mg_out="$(_mg_run env HOSTING_DRY_RUN=true)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q 'DRY-RUN would run: kubectl -n fabrikam create -f -' \
   && [ ! -f "$_mg_dir/created.json" ] && ! grep_in "$_mg_out" -q 'migration=completed'; then
  ok "a dry run narrates the Job, creates nothing and claims no migration"
else
  bad "a dry run creates nothing" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

refuses_hard "hosting-migrate refuses a PORTAL image — only memex-migration runs as the migration" "not a plain memex-migration image reference" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --release fabrikam --image cr.example.test/memex-portal-ai:3.0.0-ci.9101
refuses_hard "hosting-migrate refuses an image reference with a metacharacter" "not a plain memex-migration image reference" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --release fabrikam --image 'cr.example.test/memex-migration:1;rm -rf /'
refuses_hard "hosting-migrate needs --release" "missing required flag --release" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --image "$_mg_img"
refuses_hard "hosting-migrate refuses --image AND --tag together" "both set" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --release fabrikam --image "$_mg_img" --tag 3.0.0-ci.9101
refuses_hard "hosting-migrate refuses a --tag with a metacharacter" "not a plain image tag" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --tag '1;rm -rf /'
refuses_hard "hosting-migrate needs --image or --tag" "missing required flag --image (or --tag)" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --release fabrikam

# ── hosting-migrate --tag: the interlock's form — release and migration repository are the RELEASE'S ──
# run.sh's interlock knows only the namespace and the tag the plan's `set image` moves to. The
# release is read off the portal Deployment's helm annotation (three answers: a Forbidden is not
# "no release"), and the image is the release's own migration repository at the new tag.
_mg_tag_run() { env PATH="$MG_STUBS:$PATH" HOSTING_MIGRATE_FIXTURE="$_mg_dir" HOSTING_MIGRATE_STUB_LOG="$_mg_log" \
  HOSTING_MIGRATE_INTERVAL=0 HOSTING_MIGRATE_GRACE=0 "$@" \
  hosting-migrate --namespace fabrikam --tag 3.0.0-ci.9101 2>&1; }
_mg_new; echo fabrikam > "$_mg_dir/release-name"; echo 1 > "$_mg_dir/polls"; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_tag_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q '::hosting:: migration=completed' \
   && grep -q '^helm get manifest fabrikam --namespace fabrikam' "$_mg_log" \
   && [ "$(jq -r '.spec.template.spec.containers[0].image' "$_mg_dir/created.json")" = "$_mg_img" ] \
   && [ "$(jq -r '.metadata.name' "$_mg_dir/created.json")" = "$_mg_job" ]; then
  ok "--tag reads the release off the Deployment and moves the release's OWN migration repository to the tag"
else
  bad "--tag derives the release and the migration image" "rc=${_mg_rc} out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"
_mg_new; echo forbidden > "$_mg_dir/release-name"
_mg_out="$(_mg_tag_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'REFUSED, not absent' && ! grep -q '^helm ' "$_mg_log"; then
  ok "--tag: a Forbidden on the release read is REFUSED (not 'no release'), and nothing else runs"
else
  bad "--tag: a Forbidden release read is refused" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
_mg_new
_mg_out="$(_mg_tag_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'cannot establish the helm release' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "--tag: a Deployment with no helm release is a refusal — the image must not move"
else
  bad "--tag: no release is a refusal" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# ── hosting-migrate --current --fresh: the database RESET's form (MeshWeaver.Plugins#2781) ──────────
# After a reset the instance's database is EMPTY while this tag's Job already SUCCEEDED against the
# one the reset kept: the success must not be reported for the empty database. --fresh deletes it
# and runs it again; --current takes the tag the portal Deployment RUNS, never a typed one.
_mg_cur_run() { env PATH="$MG_STUBS:$PATH" HOSTING_MIGRATE_FIXTURE="$_mg_dir" HOSTING_MIGRATE_STUB_LOG="$_mg_log" \
  HOSTING_MIGRATE_INTERVAL=0 HOSTING_MIGRATE_GRACE=0 "$@" \
  hosting-migrate --namespace fabrikam --release fabrikam --current --fresh 2>&1; }
_mg_new; echo "cr.example.test/memex-portal-ai:3.0.0-ci.9101" > "$_mg_dir/portal-image"; echo succeeded > "$_mg_dir/job-state"; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_cur_run env)"; _mg_rc=$?
_mg_del="$(grep -n "delete job ${_mg_job}" "$_mg_log" | head -1 | cut -d: -f1)"
_mg_create="$(grep -n ' create -f -' "$_mg_log" | head -1 | cut -d: -f1)"
if [ "$_mg_rc" -eq 0 ] && [ -n "$_mg_del" ] && [ -n "$_mg_create" ] && [ "$_mg_del" -lt "$_mg_create" ] \
   && [ "$(jq -r '.spec.template.spec.containers[0].image' "$_mg_dir/created.json")" = "$_mg_img" ] \
   && grep_in "$_mg_out" -q '::hosting:: migration=completed'; then
  ok "--current --fresh: a Job that SUCCEEDED against the replaced database is deleted and run again at the RUNNING tag"
else
  bad "--current --fresh re-runs the succeeded Job at the running tag" "rc=${_mg_rc} out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"
# the negative control: the SAME state without --fresh is reported, never re-run (the Roll's rule)
_mg_new; echo succeeded > "$_mg_dir/job-state"
_mg_out="$(env PATH="$MG_STUBS:$PATH" HOSTING_MIGRATE_FIXTURE="$_mg_dir" HOSTING_MIGRATE_STUB_LOG="$_mg_log" \
  HOSTING_MIGRATE_INTERVAL=0 HOSTING_MIGRATE_GRACE=0 hosting-migrate --namespace fabrikam --release fabrikam --tag 3.0.0-ci.9101 2>&1)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && ! grep -q 'delete job' "$_mg_log" && ! grep -q ' create -f -' "$_mg_log"; then
  ok "…the control: without --fresh the same succeeded Job is reported, not deleted or re-run"
else
  bad "without --fresh a succeeded Job is not re-run" "rc=${_mg_rc} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"
_mg_new; echo forbidden > "$_mg_dir/portal-image"
_mg_out="$(_mg_cur_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'REFUSED, not absent' && ! grep -q '^helm ' "$_mg_log"; then
  ok "--current: a Forbidden on the portal image read is REFUSED, and nothing else runs"
else
  bad "--current: a Forbidden image read is refused" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
_mg_new; echo "cr.example.test/memex-portal-ai" > "$_mg_dir/portal-image"
_mg_out="$(_mg_cur_run env)"; _mg_rc=$?
if [ "$_mg_rc" -ne 0 ] && grep_in "$_mg_out" -q 'names no tag' && ! grep -q ' create -f -' "$_mg_log"; then
  ok "--current: a portal image with no tag is a refusal — no tag is guessed"
else
  bad "--current: an untagged image refuses" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
refuses_hard "hosting-migrate --current refuses a typed --tag beside it" "takes neither --image nor --tag" \
  env HOSTING_DRY_RUN=true hosting-migrate --namespace fabrikam --current --tag 3.0.0-ci.9101

# ── hosting-migrate: a FAILED Job says WHY, even when `kubectl logs job/<job>` gives nothing ──────
# 🚨 MeshWeaver.Deploy#315. On one estate every Roll stopped at the migration with
# "Last lines: (no log: Found 7 pods, using pod/…)" — kubectl's own pod-selection notice, quoted as
# the reason. The Job is now DESCRIBED from what the operator may read without a secret: the Job's
# Failed condition, each pod (selected by the Job's label, never by kubectl's pick) with its
# containers' reasons and exit codes, the pods' last events, and the newest failed pod's own log.
# The fixture plants an env VALUE in the pods' spec, an event on an UNRELATED pod and a current log
# that cannot be read (only --previous answers), and answers pods only on the LEGACY label.
MGF_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/migrate-failed" && pwd)"
_mgf_new() { _mg_new; cp -R "$MGF_FIXTURES/." "$_mg_dir/"; echo 1 > "$_mg_dir/polls"; echo failed > "$_mg_dir/outcome"; }
_mgf_new; echo unreadable > "$_mg_dir/job-log"; echo job-name > "$_mg_dir/pods-label"
_mg_out="$(_mg_run env)"; _mg_rc=$?
_mgf_err="$(grep -m1 '^hosting-migrate: ERROR:' <<< "$_mg_out")"
if [ "$_mg_rc" -ne 0 ] \
   && grep_in "$_mgf_err" -q 'Cause: Job Failed: BackoffLimitExceeded — Job has reached the specified backoff limit' \
   && grep_in "$_mgf_err" -q "pod ${_mg_job}-m4ph4: container memex-migration terminated Error (exit 1): Npgsql.PostgresException: 42501: permission denied"; then
  ok "a failed Job's ERROR line names its Failed condition and the newest failed pod's reason and exit code"
else
  bad "a failed Job's ERROR line carries the cause" "rc=${_mg_rc} error line: ${_mgf_err} out: ${_mg_out}"
fi
if grep_in "$_mg_out" -Fq "  pod ${_mg_job}-zzzz9: phase Pending" \
   && grep_in "$_mg_out" -Fq '    PodScheduled: Unschedulable — 0/3 nodes are available: 3 Insufficient memory.' \
   && grep_in "$_mg_out" -Fq "  pod ${_mg_job}-aaaa1: phase Failed" \
   && grep_in "$_mg_out" -Fq '    init container wait-for-postgres: terminated Completed (exit 0)' \
   && grep_in "$_mg_out" -Fq '  job condition Failed: BackoffLimitExceeded — Job has reached the specified backoff limit' \
   && grep_in "$_mg_out" -Fq "pod/${_mg_job}-m4ph4 Warning BackOff: Back-off restarting failed container memex-migration (×3)" \
   && grep_in "$_mg_out" -Fq "job/${_mg_job} Warning BackoffLimitExceeded" \
   && grep_in "$_mg_out" -Fq "  last lines of pod/${_mg_job}-m4ph4:" \
   && grep_in "$_mg_out" -Fq 'Unhandled exception: permission denied for schema public'; then
  ok "…and describes every pod, the pods' events and the newest failed pod's own (previous) log"
else
  bad "a failed Job is described: pods, events, the newest failed pod's log" "out: ${_mg_out}"
fi
if ! grep_in "$_mg_out" -q 'PLANTED-ENV-VALUE' && ! grep_in "$_mg_out" -q 'UnrelatedEvent' \
   && ! grep_in "$_mg_out" -q 'Found 7 pods' \
   && grep -q "get pods -l job-name=${_mg_job} -o json" "$_mg_log" \
   && grep -q "logs ${_mg_job}-m4ph4 --all-containers --previous --tail=20" "$_mg_log"; then
  ok "…from status alone: no env value, no other pod's event, no kubectl pod-pick notice; pods by the Job's label"
else
  bad "the description reads status only, by the Job's label" "out: ${_mg_out} log: $(cat "$_mg_log")"
fi
# the CONTROL: the verdict is the same as before — non-zero, FAILED, never completed — and no
# description read decides it: with every diagnostic read REFUSED the step fails exactly the same way.
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -q "${_mg_job} FAILED" && grep_in "$_mg_out" -q 'must not either' \
   && ! grep_in "$_mg_out" -q 'migration=completed'; then
  ok "…the control: the described failure is still exit 1, FAILED, never completed"
else
  bad "the description does not change the verdict" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
_mgf_new; echo unreadable > "$_mg_dir/job-log"; echo forbidden > "$_mg_dir/pods.json"; echo forbidden > "$_mg_dir/events.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -q "${_mg_job} FAILED" && ! grep_in "$_mg_out" -q 'migration=completed' \
   && grep_in "$_mg_out" -q '  pods: not readable by this operator' && grep_in "$_mg_out" -q '  events: not readable by this operator' \
   && [ "$(grep -c '^hosting-migrate: ERROR:' <<< "$_mg_out")" = "1" ]; then
  ok "…the control: every description read REFUSED — still exit 1, one ERROR line, the refusals named"
else
  bad "refused description reads leave the verdict alone" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
# …and a Job that SUCCEEDS is not touched by any of it: no pod or event read, still completed.
_mgf_new; echo succeeded > "$_mg_dir/outcome"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 0 ] && grep_in "$_mg_out" -q '::hosting:: migration=completed' \
   && ! grep -q ' get pods ' "$_mg_log" && ! grep -q ' get events ' "$_mg_log"; then
  ok "…the control: a succeeded Job reads no pod and no event and is still completed"
else
  bad "a succeeded Job is untouched by the failure description" "rc=${_mg_rc} out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"
# BOUNDED: a Job that retried 30 times still yields at most 8 pods and 8 events.
_mgf_new; echo unreadable > "$_mg_dir/job-log"
jq --arg job "$_mg_job" '.items = [range(0; 30) as $i | .items[1]
    | .metadata.name = "\($job)-p\($i)" | .metadata.creationTimestamp = "2026-11-15T10:\(10 + $i):00Z"]' \
  "$MGF_FIXTURES/pods.json" > "$_mg_dir/pods.json"
jq --arg job "$_mg_job" '.items = [range(0; 30) as $i | .items[0]
    | .involvedObject.name = "\($job)-p\($i)" | .lastTimestamp = "2026-11-15T10:\(10 + $i):30Z"]' \
  "$MGF_FIXTURES/events.json" > "$_mg_dir/events.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -Fq '  (30 pods; the newest 8 shown)' \
   && [ "$(grep -c '^  pod ' <<< "$_mg_out")" = "8" ] && [ "$(grep -c '^  event ' <<< "$_mg_out")" = "8" ] \
   && grep_in "$_mg_out" -Fq "  pod ${_mg_job}-p29: phase Failed" && ! grep_in "$_mg_out" -Fq "  pod ${_mg_job}-p21:"; then
  ok "…bounded: 30 retried pods print the newest 8 pods and the last 8 events"
else
  bad "the description is bounded" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"

# …and an answer kubectl gives that is not the JSON expected — a proxy's HTML page, or nothing at all —
# is a NAMED note, never jq's own error text and never a blank line where a reason belongs (review on #316).
_mgf_new; echo unreadable > "$_mg_dir/job-log"
printf '<html><body>502 Bad Gateway</body></html>\n' > "$_mg_dir/pods.json"
printf '<html><body>502 Bad Gateway</body></html>\n' > "$_mg_dir/events.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -Fq '  pods: kubectl answered something other than the JSON this description reads' \
   && grep_in "$_mg_out" -Fq '  events: kubectl answered something other than the JSON this description reads' \
   && ! grep_in "$_mg_out" -q 'jq: error' && grep_in "$_mg_out" -q "${_mg_job} FAILED"; then
  ok "…a non-JSON pods/events answer is a named note, never jq's error text"
else
  bad "a non-JSON answer is a named note" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
_mgf_new; echo unreadable > "$_mg_dir/job-log"; : > "$_mg_dir/pods.json"
_mg_out="$(_mg_run env)"; _mg_rc=$?
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -Fq '  pods: kubectl answered nothing' \
   && ! grep_in "$_mg_out" -q 'jq: error'; then
  ok "…an EMPTY pods answer is named, not a blank line"
else
  bad "an empty pods answer is named" "rc=${_mg_rc} out: ${_mg_out}"
fi
rm -rf "$_mg_dir"
# …and the log's BYTES are bounded too: --tail caps lines, so one 5000-character line is clipped.
_mgf_new; echo unreadable > "$_mg_dir/job-log"
{ echo 'before the dump'; printf 'x%.0s' $(seq 1 5000); echo; } > "$_mg_dir/pod-log-previous"
_mg_out="$(_mg_run env)"; _mg_rc=$?
# Compared as strings, never as `x{300}`: BSD grep refuses a repetition count above 255.
_mgf_x300="$(printf 'x%.0s' $(seq 1 300))"
_mgf_xline="$(grep -m1 '^xxxx' <<< "$_mg_out")"
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -Fq 'before the dump' \
   && [ "$_mgf_xline" = "${_mgf_x300}…" ] && [ "$(grep -c '^xxxx' <<< "$_mg_out")" = "1" ]; then
  ok "…bounded in bytes: a 5000-character log line is clipped to 300 characters"
else
  bad "a long log line is clipped" "rc=${_mg_rc} out: ${_mg_out:0:2000}"
fi
rm -rf "$_mg_dir"

# ── hosting-migrate: a Job killed at its DEADLINE is still described — from the last sight of its pods ──
# 🚨 control, 2026-12-19 (MeshWeaver#9697/#9699): four Rolls stopped at "Job Failed: DeadlineExceeded"
# with "pods: none carry the label … (reaped, or never created)" and "(no log: timed out waiting for the
# condition)" — activeDeadlineSeconds deletes the pods before the failure is read. The fixture plays
# exactly that: the pods answer while the Job is active and are GONE once it failed; their events
# survive, named only by the Job's own "Created pod:" event.
MGD_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/migrate-deadline" && pwd)"
_mgd_new() { _mg_new; cp -R "$MGD_FIXTURES/." "$_mg_dir/"; echo 3 > "$_mg_dir/polls"; echo failed > "$_mg_dir/outcome"; echo unreadable > "$_mg_dir/job-log"; }
_mgd_new
_mg_out="$(_mg_run env HOSTING_MIGRATE_SNAPSHOT_AFTER=0 HOSTING_MIGRATE_SNAPSHOT_EVERY=1)"; _mg_rc=$?
_mgd_err="$(grep -m1 '^hosting-migrate: ERROR:' <<< "$_mg_out")"
if [ "$_mg_rc" -eq 1 ] \
   && grep_in "$_mgd_err" -q 'Cause: Job Failed: DeadlineExceeded — Job was active longer than specified deadline' \
   && grep_in "$_mgd_err" -Fq "pod ${_mg_job}-dl001 (phase Pending, node aks-system-1234-vmss000000) stuck in init container wait-for-postgres: running (as last seen "; then
  ok "a Job past its deadline names WHERE its reaped pod was stuck — container AND node — from the last snapshot"
else
  bad "a deadline-killed Job's ERROR line names where the pod was stuck" "rc=${_mg_rc} error line: ${_mgd_err} out: ${_mg_out}"
fi
if grep_in "$_mg_out" -q 'reaped, or never created) — as last seen while waiting' \
   && grep_in "$_mg_out" -Fq "  pod ${_mg_job}-dl001: phase Pending on node aks-system-1234-vmss000000" \
   && grep_in "$_mg_out" -Fq '    init container wait-for-postgres: running' \
   && grep_in "$_mg_out" -Fq "pod/${_mg_job}-dl001 Normal Pulled" \
   && grep_in "$_mg_out" -Fq "  last lines of pod/${_mg_job}-dl001, read " \
   && grep_in "$_mg_out" -Fq 'waiting for db.example.test:5432' \
   && ! grep_in "$_mg_out" -q 'PLANTED-ENV-VALUE' && ! grep_in "$_mg_out" -q 'UnrelatedEvent' \
   && grep -q "logs ${_mg_job}-dl001 --all-containers --tail=20" "$_mg_log"; then
  ok "…the snapshot's pods, the reaped pod's surviving events and its log tail read while it lived"
else
  bad "a deadline-killed Job is described from the snapshot" "out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"
# the NEGATIVE CONTROL: no snapshot taken (the Job never outlived snapshot_after) — the pods are reported
# reaped, nothing is invented, and the verdict is the same exit 1; the reaped pod's events are still named.
_mgd_new
_mg_out="$(_mg_run env HOSTING_MIGRATE_SNAPSHOT_AFTER=100000)"; _mg_rc=$?
if [ "$_mg_rc" -eq 1 ] && grep_in "$_mg_out" -q "${_mg_job} FAILED" \
   && grep_in "$_mg_out" -Fq "  pods: none carry the label job-name=${_mg_job} (reaped, or never created)" \
   && ! grep_in "$_mg_out" -q 'as last seen' && ! grep_in "$_mg_out" -q 'stuck in' \
   && grep_in "$_mg_out" -Fq "pod/${_mg_job}-dl001 Normal Pulled" \
   && ! grep -q "logs ${_mg_job}-dl001" "$_mg_log"; then
  ok "…the control: without a snapshot the pods read reaped, nothing invented, still exit 1"
else
  bad "no snapshot, no invented state" "rc=${_mg_rc} out: ${_mg_out} log: $(cat "$_mg_log")"
fi
rm -rf "$_mg_dir"

# ── run.sh's migrate-first interlock (policy roll-migrates-first) ────────────────────────────────
# 🚨 memex, 2026-09-24/25: the control instance's Hosting generation predated the migrate-first
# Roll plan (Plugins #2219, held behind a seal), so it planned 2-step `set image` + hand-off rolls
# of ITSELF past DbVersion 58, and the new pod crash-looped 91 times on DbVersionGate. The operator
# image floats on main; these cases pin that it never lets a portal image move without the target
# tag's migration first — whatever generation composed the plan.
echo
echo "── run.sh: the migrate-first interlock ──────────────────────────"
IL_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/interlock" && pwd)"
_il_set="kubectl -n memex set image deployment/memex-portal-deployment memex-portal=cr.example.test/memex-portal-ai:3.0.0-ci.9332"
_il_run() { env PATH="$IL_STUBS:$PATH" HOSTING_INTERLOCK_LOG="$_il_log" HOSTING_ACTION=roll HOSTING_DEPLOYMENT=memex "$@" "$BIN/run.sh" 2>&1; }
# 1. the stale 2-step plan: the interlock migrates first, then the image moves
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_PLAN="$(plan "Set the portal image	${_il_set}
Hand rollout to control plane	echo handed")")"; _il_rc=$?
_il_m="$(grep -n '^hosting-migrate --namespace memex --tag 3.0.0-ci.9332$' "$_il_log" | head -1 | cut -d: -f1)"
_il_s="$(grep -n 'set image' "$_il_log" | head -1 | cut -d: -f1)"
if [ "$_il_rc" -eq 0 ] && [ -n "$_il_m" ] && [ -n "$_il_s" ] && [ "$_il_m" -lt "$_il_s" ] \
   && grep_in "$_il_out" -q '3 step(s)' \
   && grep_in "$_il_out" -q '::hosting:: migrate_interlock=1:memex:3.0.0-ci.9332'; then
  ok "an image-only plan gets the target tag's migration BEFORE the image moves, and says so"
else
  bad "the interlock migrates before an image-only set image" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 2. a plan that already migrates the SAME tag first is left alone — one migration, not two
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_PLAN="$(plan "Run the database migration	hosting-migrate --namespace memex --release memex --image cr.example.test/memex-migration:3.0.0-ci.9332
Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && [ "$(grep -c '^hosting-migrate' "$_il_log")" = "1" ] && ! grep_in "$_il_out" -q 'migrate_interlock'; then
  ok "a plan that already migrates the same tag first is untouched (exactly one migration)"
else
  bad "a migrate-first plan is untouched" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 3. a migration for a DIFFERENT tag (or namespace) does not cover the move
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_PLAN="$(plan "Run the database migration	hosting-migrate --namespace memex --release memex --image cr.example.test/memex-migration:3.0.0-ci.9218
Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && grep -q '^hosting-migrate --namespace memex --tag 3.0.0-ci.9332$' "$_il_log"; then
  ok "a migration for another tag does not cover the move — the interlock runs the target's"
else
  bad "a migration for another tag does not cover the move" "rc=${_il_rc} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 4. the interlock's migration FAILS → the image never moves, and the refusal names the policy
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_INTERLOCK_MIGRATE_FAILS=true HOSTING_PLAN="$(plan "Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -ne 0 ] && ! grep -q 'set image' "$_il_log" && grep_in "$_il_out" -q 'roll-migrates-first'; then
  ok "a failed interlock migration stops the run BEFORE the image moves, naming the policy"
else
  bad "a failed interlock migration stops the run" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 5. a portal image move the interlock cannot place (no namespace) is refused with nothing run
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_PLAN="$(plan "Set the portal image	kubectl set image deployment/memex-portal-deployment memex-portal=cr.example.test/memex-portal-ai:3.0.0-ci.9332")")"; _il_rc=$?
if [ "$_il_rc" -ne 0 ] && [ ! -s "$_il_log" ] && grep_in "$_il_out" -q 'cannot place it'; then
  ok "an image move whose namespace cannot be read is refused, and nothing runs"
else
  bad "an unplaceable image move is refused" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 6a. MeshWeaver#6052 ask 3: the bundle-identity init container moves WITH the portal image, in the
#     same set image — so new pods read the identity of the image they run, not the previous one
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_INTERLOCK_INIT_CONTAINERS="wait-for-postgres bundle-identity bundle-fetch" HOSTING_PLAN="$(plan "Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && [ "$(grep -c 'set image' "$_il_log")" = "1" ] \
   && grep_in "$(grep 'set image' "$_il_log")" -q 'memex-portal=cr.example.test/memex-portal-ai:3.0.0-ci.9332 bundle-identity=cr.example.test/memex-portal-ai:3.0.0-ci.9332$'; then
  ok "a portal image move carries the bundle-identity init container with it, in ONE set image (#6052)"
else
  bad "the bundle-identity init container moves with the portal image" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 6b. …and a Deployment without that container (bundles off) gets the plan's set image unchanged
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_INTERLOCK_INIT_CONTAINERS="wait-for-postgres" HOSTING_PLAN="$(plan "Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && grep_in "$(grep 'set image' "$_il_log")" -q 'memex-portal=cr.example.test/memex-portal-ai:3.0.0-ci.9332$'; then
  ok "without a bundle-identity init container the plan's set image runs unchanged"
else
  bad "no bundle-identity: set image unchanged" "rc=${_il_rc} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 6c. an unreadable Deployment is a refusal: the image does not move on a guess
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_INTERLOCK_GET_FAILS=true HOSTING_PLAN="$(plan "Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -ne 0 ] && ! grep -q 'set image' "$_il_log" && grep_in "$_il_out" -q 'MeshWeaver#6052'; then
  ok "an unreadable portal Deployment stops the run before the image moves, naming #6052"
else
  bad "an unreadable Deployment is a refusal" "rc=${_il_rc} out: ${_il_out} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"
# 6. a dry run narrates the interlock's step and runs nothing
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_DRY_RUN=true HOSTING_PLAN="$(plan "Set the portal image	${_il_set}")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && [ ! -s "$_il_log" ] && grep_in "$_il_out" -q 'DRY-RUN would run: hosting-migrate --namespace memex --tag 3.0.0-ci.9332'; then
  ok "a dry run narrates the interlock's migration and runs nothing"
else
  bad "a dry run narrates the interlock" "rc=${_il_rc} out: ${_il_out}"
fi
rm -f "$_il_log"
# 7. a plan that does not move the portal image is untouched
_il_log="$(mktemp)"
_il_out="$(_il_run HOSTING_PLAN="$(plan "Restart	kubectl -n memex rollout restart deployment/memex-portal-deployment")")"; _il_rc=$?
if [ "$_il_rc" -eq 0 ] && ! grep -q '^hosting-migrate' "$_il_log"; then
  ok "a plan that does not move the portal image runs no migration"
else
  bad "a non-image plan runs no migration" "rc=${_il_rc} log: $(cat "$_il_log")"
fi
rm -f "$_il_log"

# ── hosting-deploy migrates BEFORE helm when the upgrade moves the image (roll-migrates-first) ──
# The chart's migration Job is a plain release object, applied in the SAME helm apply as the portal
# Deployment — so an upgrade that moves the image raced its own migration. These cases pin: an
# installed release whose image moves runs the target's migration first, a failure stops before
# helm, and a keep-running upgrade / a first install runs none.
echo
echo "── hosting-deploy: migrates before helm when the image moves ────"
_md_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_md_dir/"; _md_log="$_md_dir/calls.log"; : > "$_md_log"
_md_vals="$_md_dir/values.yaml"; printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 1\n' > "$_md_vals"
printf '%s' "cr.example.test/memex-portal-ai:3.0.0-ci.9218" > "$_md_dir/running-image"
_md_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_md_dir" HOSTING_DEPLOY_STUB_LOG="$_md_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_md_vals" "$@" 2>&1; }
_md_out="$(_md_run --image cr.example.test/memex-portal-ai:3.0.0-ci.9332)"; _md_rc=$?
_md_m="$(grep -n '^hosting-migrate --namespace memex --release memex --image cr.example.test/memex-migration:3.0.0-ci.9332$' "$_md_log" | head -1 | cut -d: -f1)"
_md_h="$(grep -n '^helm upgrade' "$_md_log" | head -1 | cut -d: -f1)"
if [ "$_md_rc" -eq 0 ] && [ -n "$_md_m" ] && [ -n "$_md_h" ] && [ "$_md_m" -lt "$_md_h" ]; then
  ok "an upgrade that moves the image runs the target's migration BEFORE helm"
else
  bad "an image-moving upgrade migrates first" "rc=${_md_rc} out: ${_md_out} log: $(cat "$_md_log")"
fi
: > "$_md_log"; touch "$_md_dir/migrate-fails"
_md_out="$(_md_run --image cr.example.test/memex-portal-ai:3.0.0-ci.9332)"; _md_rc=$?
if [ "$_md_rc" -ne 0 ] && ! grep -q '^helm upgrade' "$_md_log" && grep_in "$_md_out" -q 'helm upgrade NOT run'; then
  ok "a failed migration stops the upgrade before helm — the image does not move"
else
  bad "a failed migration stops the upgrade" "rc=${_md_rc} out: ${_md_out} log: $(cat "$_md_log")"
fi
rm -f "$_md_dir/migrate-fails"; : > "$_md_log"
_md_out="$(_md_run --image cr.example.test/memex-portal-ai:3.0.0-ci.9218)"; _md_rc=$?
if [ "$_md_rc" -eq 0 ] && ! grep -q '^hosting-migrate' "$_md_log"; then
  ok "an upgrade that keeps the running image runs no extra migration"
else
  bad "a keep-image upgrade runs no extra migration" "rc=${_md_rc} log: $(cat "$_md_log")"
fi
rm -f "$_md_dir/status.json" "$_md_dir/running-image"; : > "$_md_log"
_md_out="$(_md_run --image cr.example.test/memex-portal-ai:3.0.0-ci.9332)"; _md_rc=$?
if ! grep -q '^hosting-migrate' "$_md_log"; then
  ok "a first install (no release) runs no pre-migration — nothing older is serving"
else
  bad "a first install runs no pre-migration" "rc=${_md_rc} log: $(cat "$_md_log")"
fi
rm -rf "$_md_dir"

# ── hosting-aks-upgrade: the governed cluster upgrade (MeshWeaver.Plugins Hosting/ClusterUpgrade.md) ─
# The ORDER of the upgrade is the plugin's (ClusterUpgradePlan, tested there): one approval, the
# control-plane minors chained, every pool upgraded ONCE to the final version, the pool hosting the
# portals last. What these cases pin is what only the cluster can answer and this command decides:
#   • facts is READ-ONLY and carries everything the plan reads — the template image AGAINST the
#     serving pods' image, the deprecated-API metric (an unreadable one is UNREAD, never "none"),
#     the scanned manifests' apiVersions (a templated one skipped), the runner's own pool;
#   • a STUCK ROLL refuses the pre-flight gate, naming the Deployment and both images, having issued
#     nothing — memex, 2026-09-25: template 3.0.0-ci.9260 (deadlocks at bake) over serving pods of
#     3.0.0-ci.9218, alive only because nothing evicted them;
#   • between pools the gate waits inside the job budget and PAUSES there, and it FAILS on what
#     Kubernetes has given up on (a pod not Ready past its own startup budget);
#   • every mutation is idempotent: already there → nothing issued; a hop an earlier run went PAST →
#     nothing issued (never a downgrade); a pool hosting this job's own runner is issued and NOT
#     waited on (detached, paused), and every later step of that run is skipped;
#   • verify says aks_upgrade=complete only when everything is at the version and healthy;
#   • an ARM read the identity may not make is REFUSED by name, never "nothing to upgrade".
echo
echo "── hosting-aks-upgrade: facts, the stuck-roll gate, resumable idempotent hops ──"
AU_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/aks-upgrade" && pwd)"
AU_FIXTURES="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/aks-upgrade" && pwd)"
_au_new() { _au_fix="$(mktemp -d)"; _au_state="$(mktemp -d)"; cp -R "$AU_FIXTURES/." "$_au_fix/"; mkdir -p "$_au_fix/health"; }
_au() { env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" \
  HOSTING_UPGRADE_STATE="$_au_state" HOSTING_UPGRADE_POLL_SECONDS=1 HOSTNAME=aks-silos-runner-x \
  hosting-aks-upgrade "$@" --resource-group memex-aks-rg --cluster example-aks 2>&1; }
# 🚨 Every call here that could WAIT carries a budget of seconds: the default is the job's 35 minutes,
# and a regression in a wait would otherwise spin the whole suite for that long instead of failing.
_au_issued() { grep -c "^az aks \(nodepool \)\?upgrade " "$_au_state/log" 2>/dev/null || true; }
# the memex shape of 2026-09-25: template 9260, two Ready pods serving 9218, one 9260 pod not Ready
_au_stuck() { # $1 = startTime of the 9260 pod (young = far future → age 0; old = past its 10800 s budget)
  jq '.items[0].spec.template.spec.containers[0].image = "cr.example.test/memex-portal-ai:3.0.0-ci.9260"
      | .items[0].status.updatedReplicas = 1 | .items[0].metadata.generation = 46' \
    "$AU_FIXTURES/deployments.json" > "$_au_fix/deployments.json"
  jq --arg t "$1" '.items[0].spec.containers[0].image = "cr.example.test/memex-portal-ai:3.0.0-ci.9218"
      | .items[1].spec.containers[0].image = "cr.example.test/memex-portal-ai:3.0.0-ci.9218"
      | .items += [{metadata: {name: "memex-portal-new"}, spec: {nodeName: "aks-silos-2-vmss000000",
          containers: [{name: "memex-portal", image: "cr.example.test/memex-portal-ai:3.0.0-ci.9260"}]},
          status: {startTime: $t, conditions: [{type: "Ready", status: "False"}]}}]' \
    "$AU_FIXTURES/pods-memex.json" > "$_au_fix/pods-memex.json"
}

# facts — read-only, and everything the plan reads
_au_new
_au_out="$(_au facts --scan "$_au_fix/manifests")"; _au_rc=$?
_au_facts="$(printf '%s\n' "$_au_out" | sed -n 's/.*::hosting:: aks_facts=//p' | base64 -d 2>/dev/null)"
if [ "$_au_rc" -eq 0 ] && [ "$(jq -r '.cluster.kubernetesVersion' <<<"$_au_facts")" = "1.34.7" ] \
   && [ "$(jq -r '.controlPlaneUpgrades[-1]' <<<"$_au_facts")" = "1.35.7" ] \
   && [ "$(jq -r '.controlPlaneUpgrades | index("1.36.0")' <<<"$_au_facts")" = "null" ] \
   && [ "$(jq -r '.portals[0].templateImage' <<<"$_au_facts")" = "cr.example.test/memex-portal-ai:3.0.0-ci.9270" ] \
   && [ "$(jq -r '.portals[0].pods[0].pool' <<<"$_au_facts")" = "silos" ] \
   && [ "$(jq -r '.portals | length' <<<"$_au_facts")" = "1" ] \
   && [ "$(jq -r '.runner.node' <<<"$_au_facts")" = "aks-cibuildv6-3-vmss000000" ] \
   && [ "$(jq -r '.deprecatedApis.read' <<<"$_au_facts")" = "true" ] \
   && [ "$(jq -r '.deprecatedApis.items[0].removedRelease' <<<"$_au_facts")" = "1.32" ] \
   && [ "$(jq -r '[.manifestApis[].apiVersion] | sort | join(",")' <<<"$_au_facts")" = "batch/v1,policy/v1" ] \
   && [ "$(jq -r '[.versions[] | select(.version == "1.35.7") | .supportPlans[]] | join(",")' <<<"$_au_facts")" = "KubernetesOfficial,AKSLongTermSupport" ]; then
  ok "facts carries the plan's whole input: versions (previews out), template vs serving images, deprecated APIs, manifests (templated skipped), the runner's pool"
else
  bad "facts carries the plan's whole input" "rc=${_au_rc} facts=${_au_facts} out=${_au_out}"
fi
if [ "$(_au_issued)" = "0" ]; then ok "facts issues nothing"; else bad "facts issues nothing" "$(cat "$_au_state/log")"; fi

_au_new; touch "$_au_fix/metrics-forbidden"
_au_facts="$(_au facts | sed -n 's/.*::hosting:: aks_facts=//p' | base64 -d 2>/dev/null)"
if [ "$(jq -r '.deprecatedApis.read' <<<"$_au_facts")" = "false" ] && grep_in "$(jq -r '.deprecatedApis.error' <<<"$_au_facts")" -q Forbidden; then
  ok "an unreadable deprecated-API metric is carried as UNREAD with its error — never as 'none in use'"
else
  bad "an unreadable deprecated-API metric is carried as UNREAD" "${_au_facts}"
fi

_au_new; touch "$_au_fix/versions-forbidden"
_au_facts="$(_au facts | sed -n 's/.*::hosting:: aks_facts=//p' | base64 -d 2>/dev/null)"
if [ "$(jq -r '.versionsRead' <<<"$_au_facts")" = "false" ] && grep_in "$(jq -r '.versionsError' <<<"$_au_facts")" -q AuthorizationFailed \
   && [ "$(jq -r '.versions | length' <<<"$_au_facts")" = "0" ] && [ "$(jq -r '.controlPlaneUpgrades[-1]' <<<"$_au_facts")" = "1.35.7" ]; then
  ok "an unreadable REGION version graph (a subscription-scope read) is carried as UNREAD — the cluster's own upgrades still read"
else
  bad "an unreadable region version graph is carried as UNREAD" "${_au_facts}"
fi

_au_new; touch "$_au_fix/forbidden"
refuses_hard "an ARM read the identity may not make is REFUSED by name, not 'nothing to upgrade'" "REFUSED, not absent" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade facts --resource-group memex-aks-rg --cluster example-aks

# MeshWeaver.Deploy#711: a namespace's pod list over the kernel's 128 KiB single-argument limit. Handed to
# jq through argv it was E2BIG — jq never ran, the row was empty, and facts printed an EMPTY aks_facts=
# and exited 0. 40 pods with a 4 KiB env each ≈ 200 KiB of kubectl JSON.
_au_new
jq --arg pad "$(head -c 4096 /dev/zero | tr '\0' x)" '.items[0] as $p0
  | .items = [range(0; 40) | . as $i | $p0 | .metadata.name = "memex-portal-big-\($i)"
      | .spec.containers[0].env = [{name: "PAD", value: $pad}]]' "$AU_FIXTURES/pods-memex.json" > "$_au_fix/pods-memex.json"
_au_big="$(wc -c < "$_au_fix/pods-memex.json" | tr -d ' ')"
_au_out="$(_au facts)"; _au_rc=$?
_au_facts="$(printf '%s\n' "$_au_out" | sed -n 's/.*::hosting:: aks_facts=//p' | base64 -d 2>/dev/null)"
if [ "$_au_big" -gt 131072 ] && [ "$_au_rc" -eq 0 ] && [ "$(jq -r '.portals[0].pods | length' <<<"$_au_facts" 2>/dev/null)" = "40" ] \
   && ! grep_in "$_au_out" -q "Argument list too long"; then
  ok "a pod list over 128 KiB (${_au_big} bytes) reaches the facts whole — no kubectl document goes to jq through argv (#711)"
else
  bad "a pod list over 128 KiB reaches the facts whole (#711)" "size=${_au_big} rc=${_au_rc} pods=$(jq -r '.portals[0].pods | length' <<<"$_au_facts" 2>&1) out=$(printf '%s' "$_au_out" | tail -5)"
fi
_au_out="$(_au gate --strict)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_gate=healthy" && grep_in "$_au_out" -q "healthy: 1 portal(s) converged"; then
  ok "the gate reads the same 128 KiB+ pod list — its portal counted, not dropped (#711)"
else
  bad "the gate reads the same 128 KiB+ pod list (#711)" "rc=${_au_rc} out=$(printf '%s' "$_au_out" | tail -5)"
fi

# #711, the swallowed half: a portal row that cannot be composed is FATAL — facts exits non-zero and
# reports NO aks_facts line, rather than an empty one that looks like a read.
_au_new
printf '{"items": [ not json' > "$_au_fix/pods-memex.json"
_au_out="$(_au facts)"; _au_rc=$?
if [ "$_au_rc" -ne 0 ] && ! grep_in "$_au_out" -q "aks_facts=" && grep_in "$_au_out" -q "hosting-aks-upgrade: ERROR: "; then
  ok "a portal row that cannot be composed stops facts with an ERROR and no aks_facts line (#711)"
else
  bad "a portal row that cannot be composed stops facts (#711)" "rc=${_au_rc} out=$(printf '%s' "$_au_out" | tail -5)"
fi
_au_out="$(_au gate --strict)"; _au_rc=$?
if [ "$_au_rc" -ne 0 ] && ! grep_in "$_au_out" -q "aks_gate=healthy"; then
  ok "the gate does not call a cluster healthy over a portal row it could not compose (#711)"
else
  bad "the gate does not call a cluster healthy over an uncomposed row (#711)" "rc=${_au_rc} out=$(printf '%s' "$_au_out" | tail -5)"
fi
# …and an EMPTY pod list (a read that answered nothing) is not slurped into a row of nulls.
_au_new
: > "$_au_fix/pods-memex.json"
_au_out="$(_au facts)"; _au_rc=$?
if [ "$_au_rc" -ne 0 ] && ! grep_in "$_au_out" -q "aks_facts=" && grep_in "$_au_out" -q "is empty — nothing was read into it"; then
  ok "an EMPTY pod list stops facts by name — never a portal row of nulls (#711)"
else
  bad "an EMPTY pod list stops facts by name (#711)" "rc=${_au_rc} out=$(printf '%s' "$_au_out" | tail -5)"
fi

# the pre-flight gate
_au_new
emits "gate --strict passes a converged, healthy cluster" "::hosting:: aks_gate=healthy" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks

_au_new; _au_stuck "2099-01-01T00:00:00Z"
_au_out="$(_au gate --strict --budget-seconds 5)"; _au_rc=$?
if [ "$_au_rc" -ne 0 ] && grep_in "$_au_out" -q "STUCK ROLL memex/memex-portal-deployment" \
   && grep_in "$_au_out" -q "template names cr.example.test/memex-portal-ai:3.0.0-ci.9260" \
   && grep_in "$_au_out" -q "serve cr.example.test/memex-portal-ai:3.0.0-ci.9218" \
   && grep_in "$_au_out" -q "refused before anything changed" \
   && ! grep_in "$_au_out" -q "::hosting:: aks_gate=" && [ "$(_au_issued)" = "0" ]; then
  ok "a STUCK ROLL (template 9260 over serving 9218) refuses the pre-flight, naming both images, having issued nothing"
else
  bad "a STUCK ROLL refuses the pre-flight gate" "rc=${_au_rc} out=${_au_out}"
fi

_au_new; _au_stuck "2026-01-01T00:00:00Z"
refuses "between pools, a roll whose new pod is not Ready past its OWN startup budget FAILS the gate" "past its own startup budget of 10800s" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  HOSTING_UPGRADE_POLL_SECONDS=1 hosting-aks-upgrade gate --budget-seconds 5 --resource-group memex-aks-rg --cluster example-aks

_au_new; _au_stuck "2099-01-01T00:00:00Z"
_au_out="$(_au gate --budget-seconds 0)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_upgrade=incomplete" && [ -f "$_au_state/hosting-aks-upgrade.paused" ]; then
  ok "between pools, a gate still waiting at the job budget PAUSES (aks_upgrade=incomplete) — nothing failed"
else
  bad "a gate still waiting at the job budget pauses" "rc=${_au_rc} out=${_au_out}"
fi
_au_out="$(_au verify --version 1.35.7)"
if grep_in "$_au_out" -q "::hosting:: aks_step=skipped" && ! grep_in "$_au_out" -q "aks_upgrade=complete"; then
  ok "every later step of a paused run is skipped — verify included"
else
  bad "every later step of a paused run is skipped" "${_au_out}"
fi

_au_new; echo 503 > "$_au_fix/health/memex.example.test"
refuses "gate --strict refuses a portal whose /health does not answer 200" "health answers 503" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks

# 🚨 A private-class Ingress's DNS answer is a tailnet address no pod routes (2026-12-01): the probe must
# CONNECT to the address the controller published for the Ingress, keeping the host for SNI/Host.
_au_new
jq '.items[0].status.loadBalancer.ingress = [{ip: "10.224.0.42"}]' "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
_au_out="$(_au gate --strict)"
if grep -q -- '--resolve memex.example.test:443:10.224.0.42 https://memex.example.test/health' "$_au_state/curl.log" 2>/dev/null \
   && grep_in "$_au_out" -q "::hosting:: aks_gate=healthy"; then
  ok "the /health probe connects to the Ingress's published address, not the host's DNS answer"
else
  bad "the /health probe connects to the Ingress's published address" "curl: $(cat "$_au_state/curl.log" 2>/dev/null) / ${_au_out}"
fi
# a blank ip must not shadow a published hostname
_au_new
jq '.items[0].status.loadBalancer.ingress = [{ip: "", hostname: "lb.internal.example.test"}]' "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
_au gate --strict >/dev/null
if grep -q -- '--resolve memex.example.test:443:lb.internal.example.test ' "$_au_state/curl.log" 2>/dev/null; then
  ok "a blank published ip does not shadow the published hostname"
else
  bad "a blank published ip does not shadow the published hostname" "curl: $(cat "$_au_state/curl.log" 2>/dev/null)"
fi
# negative control: an Ingress with no published address is probed by name, as before
_au_new
_au gate --strict >/dev/null
if grep -q -- 'https://memex.example.test/health' "$_au_state/curl.log" 2>/dev/null && ! grep -q -- '--resolve' "$_au_state/curl.log"; then
  ok "negative control: an Ingress with no published address is probed by its name"
else
  bad "no published address → probe by name" "curl: $(cat "$_au_state/curl.log" 2>/dev/null)"
fi
_au_new
jq '.items[0].status.loadBalancer.ingress = [{ip: "10.0.0.1;id"}]' "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
_au_out="$(_au gate --strict)"
if ! grep -q -- '--resolve' "$_au_state/curl.log" 2>/dev/null && grep_in "$_au_out" -q "which is not a hostname or IP"; then
  ok "a published address that is not a host or IP never reaches curl, and is SAID"
else
  bad "a malformed published address never reaches curl" "curl: $(cat "$_au_state/curl.log" 2>/dev/null) / ${_au_out}"
fi

# 🚨 #685: only the hosts the PORTAL serves are probed. A namespace also holds other services' Ingresses (a
# webhook intake answering 403, the tailnet coordinator, the registry) and redirect-only hosts (301); a non-200
# from one of those refused every plan for a healthy fleet.
_au_new
jq '.items += [
      {metadata: {name: "hooks"}, spec: {rules: [{host: "hooks.example.test", http: {paths: [{path: "/", backend: {service: {name: "webhook-intake"}}}]}}]}},
      {metadata: {name: "old-name", annotations: {"nginx.ingress.kubernetes.io/permanent-redirect": "https://memex.example.test"}},
       spec: {rules: [{host: "old.example.test", http: {paths: [{path: "/", backend: {service: {name: "memex-portal-service"}}}]}}]}}]' \
  "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
echo 403 > "$_au_fix/health/hooks.example.test"; echo 301 > "$_au_fix/health/old.example.test"
_au_out="$(_au gate --strict)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_gate=healthy" \
   && grep -q 'https://memex.example.test/health' "$_au_state/curl.log" 2>/dev/null \
   && ! grep -q -e 'hooks.example.test' -e 'old.example.test' "$_au_state/curl.log" \
   && grep_in "$_au_out" -q "hooks.example.test: not served by the portal" && grep_in "$_au_out" -q "old.example.test: not served by the portal"; then
  ok "only the portal's own hosts are probed: another service's Ingress and a redirect host are skipped, and SAID"
else
  bad "only the portal's own hosts are probed" "rc=${_au_rc} curl: $(cat "$_au_state/curl.log" 2>/dev/null) / ${_au_out}"
fi
# …and a namespace whose Ingresses name hosts but NONE routes to the portal (a renamed backend) is red, never
# "nothing to probe → healthy"
_au_new
jq '.items[0].spec.rules[0].http.paths[0].backend.service.name = "renamed-portal-service"' "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
refuses "a namespace with Ingress hosts but none routed to the portal is refused, not called healthy" "routes to memex-portal-service" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks
# 🚨 #733: a portal served only through a rule with NO host left hosts AND other_hosts empty (both lists drop a
# hostless rule), so the guard above never fired and the gate called an unread portal healthy
_au_new
jq '.items[0].spec.rules[0] |= del(.host)' "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
refuses "a portal served only through a hostless Ingress rule is refused, not called healthy" "through a rule with no host" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks
# …and a hostless portal rule BESIDE a probed portal host is red too: the catch-all's /health is still unread
_au_new
jq '.items += [{metadata: {name: "catch-all"}, spec: {rules: [{host: "", http: {paths: [{path: "/", backend: {service: {name: "memex-portal-service"}}}]}}]}}]' \
  "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
refuses "a hostless portal rule beside a named portal host is refused, naming the Ingress" "with no host: catch-all" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks
# negative control: a hostless rule routing to ANOTHER backend is not the portal's and does not refuse the gate
_au_new
jq '.items += [{metadata: {name: "default-backend"}, spec: {rules: [{http: {paths: [{path: "/", backend: {service: {name: "webhook-intake"}}}]}}]}}]' \
  "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
_au_out="$(_au gate --strict)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_gate=healthy"; then
  ok "negative control: a hostless rule to another backend leaves a healthy portal healthy"
else
  bad "a hostless rule to another backend leaves a healthy portal healthy" "rc=${_au_rc} ${_au_out}"
fi
# negative control: a portal-served host that is unhealthy still refuses
_au_new
jq '.items += [{metadata: {name: "memex-portal-grpc"}, spec: {rules: [{host: "grpc.example.test", http: {paths: [{path: "/", backend: {service: {name: "memex-portal-service"}}}]}}]}}]' \
  "$AU_FIXTURES/ingress-memex.json" > "$_au_fix/ingress-memex.json"
echo 503 > "$_au_fix/health/grpc.example.test"
refuses "negative control: a second PORTAL host answering 503 still refuses the gate" "health answers 503" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade gate --strict --resource-group memex-aks-rg --cluster example-aks

# the hops
_au_new
refuses_hard "control-plane refuses a --version that is not MAJOR.MINOR.PATCH" "is not a Kubernetes version" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade control-plane --version '1.35.7;id' --resource-group memex-aks-rg --cluster example-aks
refuses_hard "node-pool refuses a pool name that is not an AKS pool name" "is not an AKS node pool name" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade node-pool --pool 'silos$(id)' --version 1.35.7 --resource-group memex-aks-rg --cluster example-aks

_au_new
_au_out="$(_au control-plane --version 1.34.7 --budget-seconds 5)"
if grep_in "$_au_out" -q "::hosting:: aks_step=already" && [ "$(_au_issued)" = "0" ]; then
  ok "control-plane already at the version issues nothing"
else bad "control-plane already at the version issues nothing" "${_au_out}"; fi

_au_new
_au_out="$(_au control-plane --version 1.35.7 --budget-seconds 5)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_step=done" \
   && grep -qx "az aks upgrade -g memex-aks-rg -n example-aks --kubernetes-version 1.35.7 --control-plane-only --yes --no-wait" "$_au_state/log" \
   && [ "$(_au_issued)" = "1" ]; then
  ok "a control-plane hop issues ONE control-plane-only upgrade and waits for the version"
else
  bad "a control-plane hop issues one control-plane-only upgrade" "rc=${_au_rc} out=${_au_out} log=$(cat "$_au_state/log")"
fi

_au_new; cp "$_au_fix/show.after.json" "$_au_fix/show.json"
_au_out="$(_au control-plane --version 1.34.10 --budget-seconds 5)"
if grep_in "$_au_out" -q "already past this hop" && [ "$(_au_issued)" = "0" ]; then
  ok "a continuation meeting a hop an earlier run went PAST issues nothing — never a downgrade"
else bad "a hop already gone past issues nothing" "${_au_out}"; fi

_au_new
_au_out="$(_au node-pool --pool cibuildv6 --version 1.35.7 --budget-seconds 5)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_step=detached" \
   && grep_in "$_au_out" -q "::hosting:: aks_upgrade=incomplete" \
   && grep -q "^az aks nodepool upgrade -g memex-aks-rg --cluster-name example-aks -n cibuildv6 --kubernetes-version 1.35.7 --yes --no-wait" "$_au_state/log"; then
  ok "the pool hosting this job's own runner is issued and NOT waited on — detached, paused for a continuation"
else
  bad "the runner's own pool is issued and detached" "rc=${_au_rc} out=${_au_out}"
fi

_au_new
_au_out="$(_au node-pool --pool silos --version 1.35.7 --budget-seconds 5)"; _au_rc=$?
if [ "$_au_rc" -eq 0 ] && grep_in "$_au_out" -q "::hosting:: aks_step=done" && [ "$(_au_issued)" = "1" ]; then
  ok "a node-pool step issues ONE upgrade of that pool straight to the version and waits for it"
else bad "a node-pool step issues one upgrade and waits" "rc=${_au_rc} out=${_au_out}"; fi

# verify
_au_new; cp "$_au_fix/show.after.json" "$_au_fix/show.json"; cp "$_au_fix/pools.after.json" "$_au_fix/pools.json"
sed 's/v1\.34\.7/v1.35.7/' "$AU_FIXTURES/nodes.json" > "$_au_fix/nodes.json"
emits "verify says aks_upgrade=complete only with everything at the version and healthy" "::hosting:: aks_upgrade=complete" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade verify --version 1.35.7 --budget-seconds 5 --resource-group memex-aks-rg --cluster example-aks
_au_new; cp "$_au_fix/show.after.json" "$_au_fix/show.json"
refuses "verify refuses while a pool is still behind the version" "node pool cibuildv6 at 1.34.7" \
  env PATH="$AU_STUBS:$PATH" HOSTING_AKS_FIXTURE="$_au_fix" HOSTING_AKS_STATE="$_au_state" HOSTING_UPGRADE_STATE="$_au_state" \
  hosting-aks-upgrade verify --version 1.35.7 --budget-seconds 5 --resource-group memex-aks-rg --cluster example-aks

# ── every kubectl verb+resource in bin/ is GRANTED by the operator's ClusterRole ─────────────────
# The manifest lives three directories away from the scripts and is reviewed separately; twice a
# script reached main without its grant (storageclasses for pv-resize — failed the first Reconcile
# through the fixed operator on memex, 2026-09-09, step 1/6 Forbidden; persistentvolumes for
# pv-purge — never granted). The check names the script, the verb, the resource and the rule to
# add. Its manifest input is REQUIRED: absent (as in an image without deploy/aks/manifests) it
# exits 2 and this case is red, never skipped — mount the manifests dir and set HOSTING_RBAC_MANIFEST.
rbac_out="$(bash "$(dirname -- "${BASH_SOURCE[0]}")/check-rbac-coverage.sh" 2>&1)"; rbac_rc=$?
if [ "$rbac_rc" -eq 0 ]; then
  ok "every kubectl verb+resource in bin/ is granted by operator-rbac.yaml ($(printf '%s' "$rbac_out" | tail -1 | sed 's/^check-rbac-coverage: //'))"
else
  bad "every kubectl verb+resource in bin/ is granted by operator-rbac.yaml" "$rbac_out"
fi

# ── hosting-deploy never DROPS a value the live release carries and the record cannot express ───
# 🚨 Memex#376: memex-cloud's `features.fleetops` (enabled: false) lived only in its overlay. Once every
# Roll re-applies the record (policy record-change-applies-itself), a render without it would have
# re-enabled fleet ops with nothing in any log. The guard compares leaf paths of `helm get values`
# with what the upgrade supplies and refuses BEFORE helm, naming each path.
echo
echo "── hosting-deploy: never silently drops a live value (Memex#376) ──"
_dr_dir="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_dr_dir/"; _dr_log="$_dr_dir/calls.log"; : > "$_dr_log"
_dr_vals="$_dr_dir/values.yaml"
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nportal:\n  image: "cr.example.test/memex-portal-ai:1"\n' > "$_dr_vals"
[ -f "$_dr_dir/status.json" ] || printf '{"info":{"status":"deployed"},"version":7}' > "$_dr_dir/status.json"
printf 'cr.example.test/memex-portal-ai:1' > "$_dr_dir/running-image"
_dr_run() { env PATH="$DP_STUBS:$PATH" HOSTING_CHART=/tmp HOSTING_DEPLOY_FIXTURE="$_dr_dir" HOSTING_DEPLOY_STUB_LOG="$_dr_log" \
  hosting-deploy --namespace memex --release memex --database memex --values "$_dr_vals" "$@" 2>&1; }
printf '{"features":{"fleetops":{"enabled":false,"packages":["Plugins/Hosting"]}},"portal":{"image":"cr.example.test/memex-portal-ai:1"}}' > "$_dr_dir/live-values.json"
printf '{"portal":{"image":"cr.example.test/memex-portal-ai:1"}}' > "$_dr_dir/supplied-values.json"
_dr_out="$(_dr_run)"; _dr_rc=$?
if [ "$_dr_rc" -ne 0 ] && grep_in "$_dr_out" -q "would DROP 2 value(s)" \
   && grep_in "$_dr_out" -q "features.fleetops.enabled" && grep_in "$_dr_out" -q "features.fleetops.packages" \
   && ! grep -q '^helm upgrade' "$_dr_log"; then
  ok "a live features flag the render does not carry is REFUSED by name, before helm"
else
  bad "a live value the render would drop is refused before helm" "rc=${_dr_rc} out: ${_dr_out} calls: $(cat "$_dr_log")"
fi
# The record now carries it → kept → the upgrade runs.
printf '{"features":{"fleetops":{"enabled":false,"packages":["Plugins/Hosting"]}},"portal":{"image":"cr.example.test/memex-portal-ai:1"}}' > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
[ "$_dr_rc" -eq 0 ] && grep -q '^helm upgrade' "$_dr_log" && grep_in "$_dr_out" -q "nothing the live release carries is dropped" \
  && ok "the same flag expressed by the record passes and the upgrade runs" \
  || bad "an expressed flag passes" "rc=${_dr_rc} out: ${_dr_out}"
# A flag re-expressed in the bool shorthand (`fleetops: false`) covers the map form — no false refusal.
printf '{"features":{"fleetops":false},"portal":{"image":"cr.example.test/memex-portal-ai:1"}}' > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
[ "$_dr_rc" -eq 0 ] && grep -q '^helm upgrade' "$_dr_log" \
  && ok "a flag re-expressed as a bare bool covers its map form" \
  || bad "the bool shorthand covers the map form" "rc=${_dr_rc} out: ${_dr_out}"
# CONTROL: a first install (no release) has nothing live to drop and is not asked.
rm -f "$_dr_dir/status.json"; : > "$_dr_log"
printf '{}' > "$_dr_dir/supplied-values.json"
_dr_out="$(_dr_run)"; _dr_rc=$?
! grep -q '^helm get values' "$_dr_log" \
  && ok "a first install reads no live values" \
  || bad "a first install reads no live values" "calls: $(cat "$_dr_log")"

# ── a key the RECORD stopped rendering is a deliberate removal, not a silent drop ──────────────────
# 🚨 Removing a key from a Deployment record bricked every later deploy of that instance: build's rolls
# refused on the four keys Memex#713 removed, memex-cloud on WebhookInbox__Targets__1 — the governed
# HelmRelease removal exists for two instances only. Every deploy now writes the leaf paths the record
# renders into the release (hostingDeploy.recordOwned); a dropped path the previous deploy's record
# rendered is dropped and LOGGED, one it never rendered is still refused, and a release with no manifest
# falls back to refusing unless the record retires the path (HOSTING_RETIRE_VALUES).
echo
echo "── hosting-deploy: a key removed from the record is dropped deliberately, by the manifest ──"
printf '{"info":{"status":"deployed"},"version":7}' > "$_dr_dir/status.json"
_dr_img='"portal":{"image":"cr.example.test/memex-portal-ai:1"}'
# Every deploy WRITES the manifest: the record's leaf paths, never the manifest's own key.
printf '{%s,"extraPortalConfig":{"A":"1"}}' "$_dr_img" > "$_dr_dir/live-values.json"
printf '{%s,"extraPortalConfig":{"A":"1"}}' "$_dr_img" > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
_dr_up="$(grep '^helm upgrade' "$_dr_log" | head -1)"
case "$_dr_up" in
  *'--set-json hostingDeploy={"recordOwned":["extraPortalConfig.A","portal.image"]}'*)
    [ "$_dr_rc" -eq 0 ] && ok "every deploy writes the record-owned manifest into the release (hostingDeploy.recordOwned)" \
      || bad "the manifest deploy succeeds" "rc=${_dr_rc} out: ${_dr_out}" ;;
  *) bad "every deploy writes the record-owned manifest into the release" "upgrade: ${_dr_up} out: ${_dr_out}" ;;
esac
# The vault half is NOT record-owned: its leaves come from the record-only probe, never the full merge.
printf '{%s,"extraPortalConfig":{"A":"1"},"secrets":{"x":"y"}}' "$_dr_img" > "$_dr_dir/supplied-values.json"
printf '{%s,"extraPortalConfig":{"A":"1"}}' "$_dr_img" > "$_dr_dir/record-values.json"
mkdir -p "$_dr_dir/vault"; printf 'secrets:\n  x: "y"\n' > "$_dr_dir/vault/helm-values-memex"; : > "$_dr_log"
_dr_out="$(_dr_run --vault kv-test 2>&1)"; _dr_rc=$?
_dr_up="$(grep '^helm upgrade' "$_dr_log" | head -1)"
case "$_dr_up" in
  *'secrets.x'*) bad "the vault half's leaves are never written as record-owned" "upgrade: ${_dr_up}" ;;
  *'"recordOwned":["extraPortalConfig.A","portal.image"]'*) ok "the vault half's leaves are never written as record-owned (record-only probe)" ;;
  *) bad "the record-only probe feeds the manifest when a vault half is layered" "rc=${_dr_rc} upgrade: ${_dr_up} out: ${_dr_out}" ;;
esac
rm -rf "$_dr_dir/vault" "$_dr_dir/record-values.json"
# THE FIX: the previous deploy's record rendered B; the record no longer does → dropped, logged by name.
printf '{%s,"extraPortalConfig":{"A":"1","B":"2"},"hostingDeploy":{"recordOwned":["extraPortalConfig.A","extraPortalConfig.B","portal.image"]}}' "$_dr_img" > "$_dr_dir/live-values.json"
printf '{%s,"extraPortalConfig":{"A":"1"}}' "$_dr_img" > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
if [ "$_dr_rc" -eq 0 ] && grep -q '^helm upgrade' "$_dr_log" \
   && grep_in "$_dr_out" -q 'DROPPING extraPortalConfig.B — the record rendered it on the previous deploy' \
   && grep_in "$_dr_out" -q '::hosting:: dropped_value=owned:extraPortalConfig.B'; then
  ok "a key the record previously rendered and removed is DROPPED, with a log line naming it"
else
  bad "a record-owned key the record removed is dropped and logged" "rc=${_dr_rc} out: ${_dr_out} calls: $(cat "$_dr_log")"
fi
# NEGATIVE CONTROL: the same release, plus a hand-applied key the record NEVER rendered → still refused.
printf '{%s,"extraPortalConfig":{"A":"1","B":"2"},"features":{"fleetops":{"enabled":false}},"hostingDeploy":{"recordOwned":["extraPortalConfig.A","extraPortalConfig.B","portal.image"]}}' "$_dr_img" > "$_dr_dir/live-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
if [ "$_dr_rc" -ne 0 ] && grep_in "$_dr_out" -q 'would DROP 1 value(s)' \
   && grep_in "$_dr_out" -q 'features.fleetops.enabled' \
   && grep_in "$_dr_out" -q 'shows the record never rendered them' \
   && ! grep -q '^helm upgrade' "$_dr_log"; then
  ok "NEGATIVE CONTROL: a live-only key the record never rendered is still REFUSED before helm (Memex#376)"
else
  bad "a never-rendered live key is still refused" "rc=${_dr_rc} out: ${_dr_out} calls: $(cat "$_dr_log")"
fi
# FALLBACK: no manifest (deployed before it existed) → today's behaviour: refused, naming the remedy.
printf '{%s,"extraPortalConfig":{"A":"1","B":"2"}}' "$_dr_img" > "$_dr_dir/live-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
if [ "$_dr_rc" -ne 0 ] && grep_in "$_dr_out" -q 'extraPortalConfig.B' \
   && grep_in "$_dr_out" -q 'carries no record-owned manifest yet' \
   && grep_in "$_dr_out" -q 'HOSTING_RETIRE_VALUES' && ! grep -q '^helm upgrade' "$_dr_log"; then
  ok "a release with no manifest falls back to refusing the drop, naming HOSTING_RETIRE_VALUES"
else
  bad "a release with no manifest falls back to refusing" "rc=${_dr_rc} out: ${_dr_out} calls: $(cat "$_dr_log")"
fi
# BOOTSTRAP: the record retires the path (operator.environment) → dropped and logged; a spent entry is named.
: > "$_dr_log"
_dr_out="$(HOSTING_RETIRE_VALUES='extraPortalConfig.B, extraPortalConfig.Gone' _dr_run)"; _dr_rc=$?
if [ "$_dr_rc" -eq 0 ] && grep -q '^helm upgrade' "$_dr_log" \
   && grep_in "$_dr_out" -q 'DROPPING extraPortalConfig.B — the record retires it (HOSTING_RETIRE_VALUES)' \
   && grep_in "$_dr_out" -q 'entry extraPortalConfig.Gone matches nothing this upgrade drops' \
   && ! grep_in "$_dr_out" -q 'entry extraPortalConfig.B matches nothing'; then
  ok "a release with no manifest drops a path the record RETIRES (HOSTING_RETIRE_VALUES), and names a spent entry"
else
  bad "the record's retire declaration drops the path" "rc=${_dr_rc} out: ${_dr_out} calls: $(cat "$_dr_log")"
fi
# A retire entry that is not a values path is refused, never guessed.
: > "$_dr_log"
_dr_out="$(HOSTING_RETIRE_VALUES='extraPortalConfig.B;$(rm -rf x)' _dr_run)"; _dr_rc=$?
[ "$_dr_rc" -ne 0 ] && grep_in "$_dr_out" -q 'not a dotted values path' && ! grep -q '^helm upgrade' "$_dr_log" \
  && ok "a HOSTING_RETIRE_VALUES entry that is not a dotted path is refused" \
  || bad "a malformed retire entry is refused" "rc=${_dr_rc} out: ${_dr_out}"
# Ownership is EXACT: a manifest leaf `extraPortalConfig.X` says nothing about a hand-applied
# `extraPortalConfig.X.y` that replaced it — refused, not dropped as owned.
printf '{%s,"extraPortalConfig":{"A":"1","X":{"y":"hand"}},"hostingDeploy":{"recordOwned":["extraPortalConfig.A","extraPortalConfig.X","portal.image"]}}' "$_dr_img" > "$_dr_dir/live-values.json"
printf '{%s,"extraPortalConfig":{"A":"1"}}' "$_dr_img" > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(_dr_run)"; _dr_rc=$?
[ "$_dr_rc" -ne 0 ] && grep_in "$_dr_out" -q 'extraPortalConfig.X.y' && ! grep -q '^helm upgrade' "$_dr_log" \
  && ok "ownership is exact: a hand-applied path UNDER a record-owned leaf is still refused" \
  || bad "a path under a record-owned leaf is refused" "rc=${_dr_rc} out: ${_dr_out}"
# A retire path may carry `/` (an ingress annotation key).
printf '{%s,"ingress":{"annotations":{"cert-manager.io/cluster-issuer":"x"}}}' "$_dr_img" > "$_dr_dir/live-values.json"
printf '{%s}' "$_dr_img" > "$_dr_dir/supplied-values.json"; : > "$_dr_log"
_dr_out="$(HOSTING_RETIRE_VALUES='ingress.annotations.cert-manager.io/cluster-issuer' _dr_run)"; _dr_rc=$?
[ "$_dr_rc" -eq 0 ] && grep -q '^helm upgrade' "$_dr_log" \
  && grep_in "$_dr_out" -q 'DROPPING ingress.annotations.cert-manager.io/cluster-issuer' \
  && ok "a retire path carrying '/' (an annotation key) is accepted and dropped" \
  || bad "a retire path with '/' is accepted" "rc=${_dr_rc} out: ${_dr_out}"
rm -rf "$_dr_dir"

# ── hosting-db-reset: an EMPTY database without destroying the one the instance had ────────────────
# MeshWeaver.Plugins#2781, policy `reset-database-keeps-a-copy`. `keep` renames the live database to
# `<db>_kept_<yyyymmddhhmm>`, stamps it, and creates an empty `<db>` — it never drops; a failure
# after the rename puts the old name back. `purge` drops ONE kept copy, only one this command
# stamped, only past its retention. Pinned: the order (rename → comment → create → read back), the
# password by name and never on an argv, both refusals that protect data (live sessions, a clash),
# the rollback, and every purge refusal — plus the control that a due, stamped copy IS dropped.
echo
echo "── hosting-db-reset: rename-and-keep, never drop; purge only past the retention ──"
DBR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/db-reset" && pwd)"
DBR_ARGS=(--database acmedb --server pg.postgres.database.azure.com --user acmeowner --vault kv-example --password-secret memex-postgres-password)
_dbr_new() { _dbr_state="$(mktemp -d)"; printf 'postgres\nacmedb\n' > "$_dbr_state/dbs"; }
_dbr() { _dbr_out="$(env -u PGPASSWORD PATH="$DBR_STUBS:$PATH" HOSTING_DBR_STATE="$_dbr_state" hosting-db-reset "$@" 2>&1)"; _dbr_rc=$?
  _dbr_log="$(cat "$_dbr_state/pg.log" 2>/dev/null || true)"; _dbr_az="$(cat "$_dbr_state/az.log" 2>/dev/null || true)"; }
_dbr_line() { grep_in "$_dbr_log" -n -- "$1" | head -1 | cut -d: -f1; }

# keep, the happy path
_dbr_new; _dbr keep "${DBR_ARGS[@]}" --request Ops/Actions/reset-acme-1
if [ "$_dbr_rc" -eq 0 ] && grep -qx acmedb_kept_202610091200 "$_dbr_state/dbs" && grep -qx acmedb "$_dbr_state/dbs" \
   && grep_in "$_dbr_out" -q '::hosting:: kept_database=acmedb_kept_202610091200' \
   && grep_in "$_dbr_out" -q '::hosting:: kept_until=2026-10-23T12:00Z' \
   && grep_in "$_dbr_out" -q '::hosting:: reset=completed'; then
  ok "keep renames acmedb to acmedb_kept_<stamp>, creates an empty acmedb and reports both"
else
  bad "keep renames, creates and reports" "rc=${_dbr_rc} out: ${_dbr_out} dbs: $(cat "$_dbr_state/dbs")"
fi
_r="$(_dbr_line 'RENAME TO "acmedb_kept_202610091200"')"; _c="$(_dbr_line 'COMMENT ON DATABASE')"; _n="$(_dbr_line 'CREATE DATABASE "acmedb"')"
[ -n "$_r" ] && [ -n "$_c" ] && [ -n "$_n" ] && [ "$_r" -lt "$_c" ] && [ "$_c" -lt "$_n" ] \
  && ok "…in order: rename, stamp the kept copy, then create the empty database" \
  || bad "rename → comment → create" "log: ${_dbr_log}"
case "$(cat "$_dbr_state/comment-acmedb_kept_202610091200" 2>/dev/null)" in
  "meshweaver-kept-copy of acmedb; keptAt=2026-10-09T12:00Z; keptUntil=2026-10-23T12:00Z; request=Ops/Actions/reset-acme-1")
    ok "…the kept copy carries the marker, when it was kept, until when, and which request kept it" ;;
  *) bad "the kept copy is stamped" "comment: $(cat "$_dbr_state/comment-acmedb_kept_202610091200" 2>/dev/null)" ;;
esac
case "$_dbr_log" in *"WITH OWNER \"acmeowner\" TEMPLATE template0 ENCODING 'UTF8' LC_COLLATE 'en_US.utf8' LC_CTYPE 'en_US.utf8'"*)
  ok "…the empty database is created with the old one's owner, encoding and collation" ;;
  *) bad "created with the old shape" "log: ${_dbr_log}" ;; esac
case "$_dbr_log" in *DROP*) bad "keep never drops anything" "log: ${_dbr_log}" ;; *) ok "keep never drops anything" ;; esac
case "$_dbr_az" in *"keyvault secret show --vault-name kv-example --name memex-postgres-password --query value"*) ok "…the password is read by NAME from the vault" ;; *) bad "password read by name" "az: ${_dbr_az}" ;; esac
case "$_dbr_out$_dbr_log" in *NEVER-PRINTED*) bad "the password is never printed nor on an argv" "seen: ${_dbr_out}" ;; *) ok "the password is never printed nor on an argv" ;; esac
case "$_dbr_log" in *"PGPASSWORD=unset"*) bad "every psql got the password through the environment" "log: ${_dbr_log}" ;; *) ok "every psql got the password through the environment" ;; esac
rm -rf "$_dbr_state"

# show: reads the newest stamped kept copy back from the server — the plan's last step
_dbr_new; _dbr keep "${DBR_ARGS[@]}" --request Ops/Actions/reset-acme-1
echo acmedb_kept_202609011200 >> "$_dbr_state/dbs"
_dbr show "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -eq 0 ] && grep_in "$_dbr_out" -q '::hosting:: kept_database=acmedb_kept_202610091200' \
   && grep_in "$_dbr_out" -q '::hosting:: kept_until=2026-10-23T12:00Z' \
   && grep_in "$_dbr_out" -q '::hosting:: kept_verified=true'; then
  ok "show reads the NEWEST stamped kept copy and its retention back from the server"
else
  bad "show reports the newest kept copy" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"
_dbr_new; _dbr show "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q 'did NOT keep the previous database' && ! grep_in "$_dbr_out" -q 'kept_verified'; then
  ok "show with no kept copy is a failed step naming that nothing was kept"
else
  bad "show refuses when no copy exists" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"
_dbr_new; echo acmedb_kept_202609011200 >> "$_dbr_state/dbs"; _dbr show "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q "carries no 'meshweaver-kept-copy' comment"; then
  ok "show refuses a copy-shaped database without the kept-copy stamp"
else
  bad "show refuses an unstamped copy" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# live sessions → refused, nothing changed
_dbr_new; echo 2 > "$_dbr_state/sessions"; _dbr keep "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q '2 session(s) are still connected' \
   && ! grep_in "$_dbr_log" -q 'RENAME\|CREATE DATABASE'; then
  ok "keep refuses while sessions are connected, before any rename"
else
  bad "keep refuses on live sessions" "rc=${_dbr_rc} out: ${_dbr_out} log: ${_dbr_log}"
fi
rm -rf "$_dbr_state"

# no such database → refused (a reset never creates a database it did not first keep)
_dbr_new; printf 'postgres\n' > "$_dbr_state/dbs"; _dbr keep "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q 'does not exist' && ! grep_in "$_dbr_log" -q 'CREATE DATABASE'; then
  ok "keep refuses when the database does not exist — it never creates one it did not keep a copy of"
else
  bad "keep refuses an absent database" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# a kept name that already exists (same minute) → refused, nothing changed
_dbr_new; echo acmedb_kept_202610091200 >> "$_dbr_state/dbs"; _dbr keep "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q 'already exists' && ! grep_in "$_dbr_log" -q 'RENAME'; then
  ok "keep refuses when the kept name already exists, before any rename"
else
  bad "keep refuses a clash" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# CREATE fails after the rename → the old name is put back, and the step fails
_dbr_new; echo 'CREATE DATABASE' > "$_dbr_state/fail-on"; _dbr keep "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep -qx acmedb "$_dbr_state/dbs" && ! grep -qx acmedb_kept_202610091200 "$_dbr_state/dbs" \
   && grep_in "$_dbr_out" -q 'renamed back to acmedb' && ! grep_in "$_dbr_out" -q 'reset=completed'; then
  ok "a failed CREATE after the rename puts the old name back and fails the step — the instance keeps its database"
else
  bad "a failed create rolls the rename back" "rc=${_dbr_rc} out: ${_dbr_out} dbs: $(cat "$_dbr_state/dbs")"
fi
rm -rf "$_dbr_state"

# a new database that is not empty → refused (never report an empty database that is not)
_dbr_new; echo 3 > "$_dbr_state/tables"; _dbr keep "${DBR_ARGS[@]}"
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q 'holds 3 table(s)' && ! grep_in "$_dbr_out" -q 'reset=completed'; then
  ok "a re-created database that is not empty is a failed step, never reset=completed"
else
  bad "a non-empty new database fails" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# purge: the control — a stamped copy past its retention IS dropped
_dbr_new; echo acmedb_kept_202609011200 >> "$_dbr_state/dbs"
echo "meshweaver-kept-copy of acmedb; keptAt=2026-09-01T12:00Z; keptUntil=2026-09-15T12:00Z; request=x" > "$_dbr_state/comment-acmedb_kept_202609011200"
_dbr purge "${DBR_ARGS[@]}" --kept acmedb_kept_202609011200
if [ "$_dbr_rc" -eq 0 ] && ! grep -qx acmedb_kept_202609011200 "$_dbr_state/dbs" && grep -qx acmedb "$_dbr_state/dbs" \
   && grep_in "$_dbr_out" -q '::hosting:: purged=acmedb_kept_202609011200'; then
  ok "purge drops a stamped kept copy past its retention — and nothing else"
else
  bad "purge drops a due kept copy" "rc=${_dbr_rc} out: ${_dbr_out} dbs: $(cat "$_dbr_state/dbs")"
fi
rm -rf "$_dbr_state"

# purge: inside the retention → refused, naming when
_dbr_new; echo acmedb_kept_202610091200 >> "$_dbr_state/dbs"; echo "2026-10-23T12:00Z" > "$_dbr_state/due"
echo "meshweaver-kept-copy of acmedb; keptAt=2026-10-09T12:00Z" > "$_dbr_state/comment-acmedb_kept_202610091200"
_dbr purge "${DBR_ARGS[@]}" --kept acmedb_kept_202610091200
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q 'may be purged from 2026-10-23T12:00Z' && grep -qx acmedb_kept_202610091200 "$_dbr_state/dbs"; then
  ok "purge refuses a kept copy inside its retention, naming when it may go"
else
  bad "purge refuses inside the retention" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# purge: no marker → refused (never drop a database it cannot prove it kept)
_dbr_new; echo acmedb_kept_202609011200 >> "$_dbr_state/dbs"
_dbr purge "${DBR_ARGS[@]}" --kept acmedb_kept_202609011200
if [ "$_dbr_rc" -ne 0 ] && grep_in "$_dbr_out" -q "carries no 'meshweaver-kept-copy' comment" && grep -qx acmedb_kept_202609011200 "$_dbr_state/dbs"; then
  ok "purge refuses a database without the kept-copy marker"
else
  bad "purge refuses an unmarked database" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# purge: the LIVE database, or another database's copy, is refused before anything is read
refuses_hard "purge refuses the live database itself" "is not a kept copy of acmedb" \
  env HOSTING_DRY_RUN=true hosting-db-reset purge "${DBR_ARGS[@]}" --kept acmedb
refuses_hard "purge refuses another database's kept copy" "is not a kept copy of acmedb" \
  env HOSTING_DRY_RUN=true hosting-db-reset purge "${DBR_ARGS[@]}" --kept otherdb_kept_202609011200
refuses_hard "hosting-db-reset refuses a database name it would have to quote" "not a plain lower-case Postgres name" \
  env HOSTING_DRY_RUN=true hosting-db-reset keep --database 'acme";drop' --server pg.test --user u
refuses_hard "hosting-db-reset needs a verb" "missing verb" hosting-db-reset
refuses_hard "hosting-db-reset refuses an unknown verb" "unknown verb" hosting-db-reset drop --database acmedb --server pg.test --user u
refuses_hard "hosting-db-reset refuses a request path with a quote" "not a plain node path" \
  env HOSTING_DRY_RUN=true hosting-db-reset keep --database acmedb --server pg.test --user u --request "x'y"

# dry run: no vault read, no statement, says what it would do
_dbr_new; _dbr_out="$(env -u PGPASSWORD PATH="$DBR_STUBS:$PATH" HOSTING_DBR_STATE="$_dbr_state" HOSTING_DRY_RUN=true hosting-db-reset keep "${DBR_ARGS[@]}" 2>&1)"; _dbr_rc=$?
if [ "$_dbr_rc" -eq 0 ] && [ ! -s "$_dbr_state/pg.log" ] && [ ! -s "$_dbr_state/az.log" ] && grep_in "$_dbr_out" -q 'kept_database=dry-run'; then
  ok "a dry-run keep reads no secret and issues no statement"
else
  bad "a dry run touches nothing" "rc=${_dbr_rc} out: ${_dbr_out}"
fi
rm -rf "$_dbr_state"

# ── hosting-db-retire: retire a database no record claims — check, (backup, verify), drop ──────────
# Systemorph/Memex#923, MeshWeaver.Plugins kind RetireDatabase. `check` READS (in a dry run too — it is
# the what-if); `drop` drops only after the archive it names is readable and not empty, never under a
# session, never a server database, and proves absence after. Pinned: every refusal that protects
# data, the order (archive read before DROP), the password by name and never on an argv, a lying
# server, and the control that a present, idle database with a non-empty archive IS dropped.
echo
echo "── hosting-db-retire: check reads, drop only behind a readable archive, absence proved ──"
DBRT_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/db-retire" && pwd)"
DBRT_URI="https://backups.example.blob.core.windows.net/retired/oldcopy-20261101.dump"
DBRT_ARGS=(--database oldcopy --server pg.postgres.database.azure.com --user acmeowner --vault kv-example --password-secret memex-postgres-password)
_dbrt_new() { _dbrt_state="$(mktemp -d)"; printf 'postgres\nacmedb\noldcopy\n' > "$_dbrt_state/dbs"; echo 2048 > "$_dbrt_state/blob-size"; }
_dbrt() { _dbrt_out="$(env -u PGPASSWORD -u HOSTING_DRY_RUN PATH="$DBRT_STUBS:$PATH" HOSTING_DBRT_STATE="$_dbrt_state" "$@" 2>&1)"; _dbrt_rc=$?
  _dbrt_log="$(cat "$_dbrt_state/pg.log" 2>/dev/null || true)"; _dbrt_az="$(cat "$_dbrt_state/az.log" 2>/dev/null || true)"; }

# check, present and idle: reports state, size, sessions — and issues no statement that changes anything
_dbrt_new; echo 123456 > "$_dbrt_state/size"; _dbrt hosting-db-retire check "${DBRT_ARGS[@]}"
if [ "$_dbrt_rc" -eq 0 ] && grep_in "$_dbrt_out" -q '::hosting:: retire_state=present' \
   && grep_in "$_dbrt_out" -q '::hosting:: size_bytes=123456' \
   && grep_in "$_dbrt_out" -q '::hosting:: sessions=0' \
   && ! grep_in "$_dbrt_log" -q 'DROP\|ALTER\|CREATE\|COMMENT'; then
  ok "check reads a present database's size and sessions and changes nothing"
else
  bad "check reports present, size, sessions" "rc=${_dbrt_rc} out: ${_dbrt_out} log: ${_dbrt_log}"
fi
case "$_dbrt_az" in *"keyvault secret show --vault-name kv-example --name memex-postgres-password --query value"*) ok "…the password is read by NAME from the vault" ;; *) bad "password read by name" "az: ${_dbrt_az}" ;; esac
case "$_dbrt_out$_dbrt_log" in *NEVER-PRINTED*) bad "the password is never printed nor on an argv" "seen: ${_dbrt_out}" ;; *) ok "the password is never printed nor on an argv" ;; esac
rm -rf "$_dbrt_state"

# check in a DRY RUN still reads (it IS the what-if) — and says "absent" for a database already gone
_dbrt_new; printf 'postgres\nacmedb\n' > "$_dbrt_state/dbs"; _dbrt env HOSTING_DRY_RUN=true hosting-db-retire check "${DBRT_ARGS[@]}"
if [ "$_dbrt_rc" -eq 0 ] && grep_in "$_dbrt_out" -q '::hosting:: retire_state=absent' && [ -s "$_dbrt_state/pg.log" ]; then
  ok "a dry-run check reads the server and reports an already-absent database as absent (the what-if)"
else
  bad "dry-run check reports absent" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"
_dbrt_new; printf 'postgres\nacmedb\n' > "$_dbrt_state/dbs"; _dbrt hosting-db-retire check "${DBRT_ARGS[@]}"
if [ "$_dbrt_rc" -ne 0 ] && grep_in "$_dbrt_out" -q 'already absent'; then
  ok "a real check of an absent database fails the plan before any backup — nothing to back up or drop"
else
  bad "real check refuses an absent database" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# check with a session connected: a real run refuses, a dry run says it would
_dbrt_new; echo 1 > "$_dbrt_state/sessions"; _dbrt hosting-db-retire check "${DBRT_ARGS[@]}"
if [ "$_dbrt_rc" -ne 0 ] && grep_in "$_dbrt_out" -q '1 session(s) are connected to oldcopy'; then
  ok "a real check refuses a database something is still connected to"
else
  bad "real check refuses on a session" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"
_dbrt_new; echo 1 > "$_dbrt_state/sessions"; _dbrt env HOSTING_DRY_RUN=true hosting-db-retire check "${DBRT_ARGS[@]}"
if [ "$_dbrt_rc" -eq 0 ] && grep_in "$_dbrt_out" -q '::hosting:: sessions=1' && grep_in "$_dbrt_out" -q 'a real run would REFUSE'; then
  ok "a dry-run check names the session a real run would refuse on"
else
  bad "dry-run check names the session" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# drop: the control — an idle database behind a readable, non-empty archive IS dropped and proved gone
_dbrt_new; _dbrt hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -eq 0 ] && ! grep -qx oldcopy "$_dbrt_state/dbs" && grep -qx acmedb "$_dbrt_state/dbs" \
   && grep_in "$_dbrt_out" -q '::hosting:: retired=oldcopy'; then
  ok "drop drops an idle database behind a readable archive — and nothing else — and reports retired=<db>"
else
  bad "drop drops and reports" "rc=${_dbrt_rc} out: ${_dbrt_out} dbs: $(cat "$_dbrt_state/dbs")"
fi
case "$_dbrt_az" in *"storage blob show --blob-url ${DBRT_URI} --auth-mode login"*) ok "…the archive is read by its URL before the drop" ;; *) bad "archive read before the drop" "az: ${_dbrt_az}" ;; esac
_drop_line="$(grep_in "$_dbrt_log" -n 'DROP DATABASE "oldcopy"' | head -1 | cut -d: -f1)"
_last_exists="$(grep_in "$_dbrt_log" -n "datname = 'oldcopy'" | tail -1 | cut -d: -f1)"
[ -n "$_drop_line" ] && [ -n "$_last_exists" ] && [ "$_drop_line" -lt "$_last_exists" ] \
  && ok "…and the server is asked AGAIN after the drop — absence is read back, not assumed" \
  || bad "absence is read back after the drop" "log: ${_dbrt_log}"
case "$_dbrt_log" in *"PGPASSWORD=unset"*) bad "every psql got the password through the environment" "log: ${_dbrt_log}" ;; *) ok "every psql got the password through the environment" ;; esac
rm -rf "$_dbrt_state"

# drop: no archive, or an empty one → refused, nothing dropped
_dbrt_new; rm -f "$_dbrt_state/blob-size"; _dbrt hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -ne 0 ] && grep -qx oldcopy "$_dbrt_state/dbs" && ! grep_in "$_dbrt_log" -q 'DROP' \
   && grep_in "$_dbrt_out" -q 'is NOT dropped'; then
  ok "drop refuses when the archive it is bound to cannot be read — nothing is dropped"
else
  bad "drop refuses a missing archive" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"
_dbrt_new; echo 0 > "$_dbrt_state/blob-size"; _dbrt hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -ne 0 ] && grep -qx oldcopy "$_dbrt_state/dbs" && ! grep_in "$_dbrt_log" -q 'DROP'; then
  ok "drop refuses a ZERO-byte archive — an empty archive is no backup"
else
  bad "drop refuses an empty archive" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# drop: a session connected → refused, nothing dropped
_dbrt_new; echo 2 > "$_dbrt_state/sessions"; _dbrt hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -ne 0 ] && grep -qx oldcopy "$_dbrt_state/dbs" && ! grep_in "$_dbrt_log" -q 'DROP'; then
  ok "drop refuses while a session is connected — nothing is dropped under it"
else
  bad "drop refuses on a session" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# drop: a server that answers DROP but keeps the database → a failed step, never retired=
_dbrt_new; touch "$_dbrt_state/sticky-drop"; _dbrt hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -ne 0 ] && grep_in "$_dbrt_out" -q 'still listed' && ! grep_in "$_dbrt_out" -q 'retired=oldcopy'; then
  ok "a DROP the server reports but does not perform is a failed step, never retired=<db>"
else
  bad "a lying drop fails" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# drop dry run: narrates, reads no secret, issues no statement
_dbrt_new; _dbrt env HOSTING_DRY_RUN=true hosting-db-retire drop "${DBRT_ARGS[@]}" --store-uri "$DBRT_URI"
if [ "$_dbrt_rc" -eq 0 ] && [ ! -s "$_dbrt_state/pg.log" ] && [ ! -s "$_dbrt_state/az.log" ] && grep_in "$_dbrt_out" -q 'retired=dry-run' \
   && grep -qx oldcopy "$_dbrt_state/dbs"; then
  ok "a dry-run drop reads no secret, issues no statement and drops nothing"
else
  bad "a dry-run drop touches nothing" "rc=${_dbrt_rc} out: ${_dbrt_out}"
fi
rm -rf "$_dbrt_state"

# refusals before anything is read or reported
for _sysdb in postgres template0 template1 azure_maintenance azure_sys; do
  refuses_hard "hosting-db-retire refuses the server's own database ${_sysdb}" "one of the server's own databases" \
    env HOSTING_DRY_RUN=true hosting-db-retire drop --database "$_sysdb" --server pg.test --user u --store-uri "$DBRT_URI"
done
refuses_hard "hosting-db-retire refuses a database name it would have to quote" "not a plain lower-case Postgres name" \
  env HOSTING_DRY_RUN=true hosting-db-retire check --database 'old";drop' --server pg.test --user u
refuses_hard "hosting-db-retire refuses an upper-case name" "not a plain lower-case Postgres name" \
  env HOSTING_DRY_RUN=true hosting-db-retire check --database 'OldCopy' --server pg.test --user u
refuses_hard "hosting-db-retire needs a verb" "missing verb" hosting-db-retire
refuses_hard "hosting-db-retire refuses an unknown verb" "unknown verb" hosting-db-retire purge --database oldcopy --server pg.test --user u
refuses_hard "drop names the archive it is bound to" "missing required flag --store-uri" \
  env HOSTING_DRY_RUN=true hosting-db-retire drop --database oldcopy --server pg.test --user u
refuses_hard "drop refuses an archive that is not an https blob URL" "is not an https blob URL" \
  env HOSTING_DRY_RUN=true hosting-db-retire drop --database oldcopy --server pg.test --user u --store-uri 'file:///etc/passwd'
refuses_hard "check takes no archive" "rides drop only" \
  env HOSTING_DRY_RUN=true hosting-db-retire check --database oldcopy --server pg.test --user u --store-uri "$DBRT_URI"
refuses_hard "hosting-db-retire refuses a login given empty" "was given EMPTY" \
  env HOSTING_DRY_RUN=true hosting-db-retire check --database oldcopy --server pg.test --user ''
unset _dbrt_out _dbrt_rc _dbrt_log _dbrt_az _dbrt_state _drop_line _last_exists _sysdb

# ── hosting-db-reclaim: give the disk back after a retention drain — measure, then reclaim ──────
# MeshWeaver.Plugins kind ReclaimDatabaseSpace. `measure` READS (in a dry run too — it is the what-if) in
# a read-only session; `reclaim` rewrites each history table, largest first, only with room for a copy
# of its live data, only inside its time budget, and reads every size back. Pinned: the read-only
# session, the estimate and its method, the free-storage reading in all three answers, every refusal
# that protects the server, pg_repack only when extension AND client agree, VACUUM FULL under
# lock_timeout + statement_timeout, and the control that a table with room IS rewritten and reported.
echo
echo "── hosting-db-reclaim: measure reads read-only, reclaim rewrites only with room and inside its budget ──"
DBRC_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/db-reclaim" && pwd)"
DBRC_REPACK="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/db-reclaim-repack" && pwd)"
DBRC_ARGS=(--database acmedb --server pg-example.postgres.database.azure.com --user acmeowner --vault kv-example --password-secret memex-postgres-password)
_dbrc_new() {
  _dbrc_state="$(mktemp -d)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    hosting 445000000000 5000000000 437200000000 2800000000 1000000 90000000 pg_stat 10000000000 500 \
    admin_versions 10000000000 400000000 9400000000 200000000 50000 60000 pg_stat 9500000000 80 > "$_dbrc_state/tables"
  printf '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-example/providers/Microsoft.DBforPostgreSQL/flexibleServers/pg-example\t512\n' > "$_dbrc_state/server"
  echo 480000000000.0 > "$_dbrc_state/used"
}
_dbrc() { _dbrc_out="$(env -u PGPASSWORD -u HOSTING_DRY_RUN -u PGOPTIONS PATH="$DBRC_STUBS:$PATH" HOSTING_DBRC_STATE="$_dbrc_state" "$@" 2>&1)"; _dbrc_rc=$?
  _dbrc_log="$(cat "$_dbrc_state/pg.log" 2>/dev/null || true)"; _dbrc_az="$(cat "$_dbrc_state/az.log" 2>/dev/null || true)"; }
_dbrc_repack() { _dbrc_out="$(env -u PGPASSWORD -u HOSTING_DRY_RUN -u PGOPTIONS PATH="$DBRC_REPACK:$DBRC_STUBS:$PATH" HOSTING_DBRC_STATE="$_dbrc_state" "$@" 2>&1)"; _dbrc_rc=$?
  _dbrc_log="$(cat "$_dbrc_state/pg.log" 2>/dev/null || true)"; }

# measure: per-table sizes, tuples, the estimate and its method, pg_repack's verdict, free storage — read-only
_dbrc_new; _dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] \
   && grep_in "$_dbrc_out" -q '::hosting:: candidate_table=hosting.mesh_node_history' \
   && grep_in "$_dbrc_out" -q '::hosting:: total_bytes=445000000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: toast_bytes=437200000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: dead_tuples=90000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: reclaimable_bytes=435000000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: estimate_method=row_sample' \
   && grep_in "$_dbrc_out" -q '::hosting:: live_tuples_source=pg_stat' \
   && grep_in "$_dbrc_out" -q '::hosting:: candidate_tables=2' \
   && grep_in "$_dbrc_out" -q '::hosting:: reclaimable_total=435500000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: free_bytes=69755813888' \
   && grep_in "$_dbrc_out" -q '::hosting:: free_storage_verify=true'; then
  ok "measure reports each history table's sizes, tuples, estimate (and its method), the total and the free storage"
else
  bad "measure reports the per-table reading" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
_c1="$(grep_in "$_dbrc_out" -n 'candidate_table=hosting\.' | head -1 | cut -d: -f1)"; _c2="$(grep_in "$_dbrc_out" -n 'candidate_table=admin_versions\.' | head -1 | cut -d: -f1)"
[ -n "$_c1" ] && [ -n "$_c2" ] && [ "$_c1" -lt "$_c2" ] && ok "…largest table first" || bad "largest table first" "out: ${_dbrc_out}"
if grep_in "$_dbrc_log" -q 'PGOPTIONS=-c default_transaction_read_only=on db=acmedb sql=measure' && ! grep_in "$_dbrc_log" -q 'VACUUM'; then
  ok "…in a read-only session on the instance's database, and nothing is rewritten"
else
  bad "measure is read-only and rewrites nothing" "log: ${_dbrc_log}"
fi
grep_in "$_dbrc_out" -q '::hosting:: repack_usable=false' && grep_in "$_dbrc_out" -q 'not available on the server' \
  && grep_in "$_dbrc_out" -q '::hosting:: reclaim_method=vacuum_full' \
  && ok "…with no pg_repack extension it says so and names VACUUM FULL as the method" \
  || bad "pg_repack verdict without the extension" "out: ${_dbrc_out}"
case "$_dbrc_az" in *"monitor metrics list --resource /subscriptions/"*"--metric storage_used"*) ok "…free storage is the provisioned size minus the storage_used metric" ;; *) bad "free storage read from Azure" "az: ${_dbrc_az}" ;; esac
case "$_dbrc_out$_dbrc_log" in *NEVER-PRINTED*) bad "the password is never printed nor on an argv" "seen: ${_dbrc_out}" ;; *) ok "the password is never printed nor on an argv" ;; esac
rm -rf "$_dbrc_state"

# measure in a DRY RUN still reads (it IS the what-if)
_dbrc_new; _dbrc env HOSTING_DRY_RUN=true hosting-db-reclaim measure "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] && grep_in "$_dbrc_log" -q 'sql=measure' && grep_in "$_dbrc_out" -q '::hosting:: reclaimable_bytes=435000000000'; then
  ok "a dry-run measure reads the server for real — the approver reads the per-table estimate"
else
  bad "dry-run measure reads" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
rm -rf "$_dbrc_state"

# measure: free storage unreadable / refused — said, never guessed, and the read still succeeds
_dbrc_new; rm -f "$_dbrc_state/server"; _dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] && grep_in "$_dbrc_out" -q '::hosting:: free_bytes=unknown' && grep_in "$_dbrc_out" -q '::hosting:: free_storage_verify=unknown' \
   && grep_in "$_dbrc_out" -q 'a real reclaim REFUSES without it'; then
  ok "an unreadable free storage is reported unknown (free_storage_verify=unknown), never a number"
else
  bad "unknown free storage" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
rm -rf "$_dbrc_state"
_dbrc_new; touch "$_dbrc_state/server-refused"; _dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
grep_in "$_dbrc_out" -q 'REFUSED, not absent' && grep_in "$_dbrc_out" -q 'free_bytes=unknown' \
  && ok "…and a REFUSED listing says REFUSED, not absent" || bad "refused free storage" "out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# measure: a truncated answer is a failure, never a smaller database
_dbrc_new; touch "$_dbrc_state/no-end"; _dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'did not reach its end marker' \
  && ok "a measurement without its end marker fails — a partial reading is never reported as a whole one" \
  || bad "a truncated measurement fails" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# measure: an unknown live size, and a schema name it would have to escape
_dbrc_new; printf 'hosting\t100\t60\t20\t20\t5\t9\tpg_stat\t-1\t0\nwe"ird\t50\t30\t10\t10\t1\t1\tpg_stat\t10\t1\n' > "$_dbrc_state/tables"
_dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] && grep_in "$_dbrc_out" -q '::hosting:: reclaimable_bytes=unknown' && grep_in "$_dbrc_out" -q '::hosting:: estimate_method=none' \
   && ! grep_in "$_dbrc_out" -q 'candidate_table=we' && grep_in "$_dbrc_out" -q 'is not interpolated into SQL'; then
  ok "a table with no live sample is 'unknown', never 0; a schema name outside the plain set is named and left alone"
else
  bad "unknown estimate and odd schema" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
rm -rf "$_dbrc_state"

# reclaim dry run: narrates, reads no secret, issues no statement
_dbrc_new; _dbrc env HOSTING_DRY_RUN=true hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] && [ ! -s "$_dbrc_state/pg.log" ] && [ ! -s "$_dbrc_state/az.log" ] && grep_in "$_dbrc_out" -q '::hosting:: reclaimed_total=dry-run'; then
  ok "a dry-run reclaim reads no secret, issues no statement and rewrites nothing"
else
  bad "a dry-run reclaim touches nothing" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
rm -rf "$_dbrc_state"

# reclaim: the control — the big table is rewritten (VACUUM FULL, bounded), the small one skipped, sizes read back
_dbrc_new; _dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] \
   && grep_in "$_dbrc_out" -q '::hosting:: reclaim_table=hosting.mesh_node_history' \
   && grep_in "$_dbrc_out" -q '::hosting:: method=vacuum_full' \
   && grep_in "$_dbrc_out" -q '::hosting:: before_bytes=445000000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: after_bytes=10000000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: freed_bytes=435000000000' \
   && grep_in "$_dbrc_out" -q '::hosting:: reclaim_skipped=admin_versions.mesh_node_history' \
   && grep_in "$_dbrc_out" -q '::hosting:: reclaimed_total=435000000000'; then
  ok "reclaim rewrites the table worth it, skips the one below the threshold, and reports before/after/freed and the total"
else
  bad "reclaim rewrites and reports" "rc=${_dbrc_rc} out: ${_dbrc_out}"
fi
grep_in "$_dbrc_log" -q 'PGOPTIONS=-c lock_timeout=10000 -c statement_timeout=[0-9]*000 db=acmedb sql=VACUUM (FULL, ANALYZE) "hosting".mesh_node_history' \
  && ok "…VACUUM FULL runs under lock_timeout and a statement_timeout of the remaining budget" \
  || bad "VACUUM FULL is bounded" "log: ${_dbrc_log}"
! grep_in "$_dbrc_log" -q 'VACUUM (FULL, ANALYZE) "admin_versions"' && ok "…and the skipped table is never locked" || bad "skipped table untouched" "log: ${_dbrc_log}"
_vac="$(grep_in "$_dbrc_log" -n 'VACUUM' | head -1 | cut -d: -f1)"; _sizes="$(grep_in "$_dbrc_log" -n 'pg_total_relation_size' | cut -d: -f1 | tr '\n' ' ')"
read -r _s1 _s2 _ <<< "$_sizes"
[ -n "$_vac" ] && [ -n "${_s2:-}" ] && [ "$_s1" -lt "$_vac" ] && [ "$_s2" -gt "$_vac" ] \
  && ok "…the size is read before the rewrite and AGAIN after it — freed is a reading, not an assumption" \
  || bad "size read before and after" "log: ${_dbrc_log}"
case "$_dbrc_log" in *"PGPASSWORD=unset"*) bad "every psql got the password through the environment" "log: ${_dbrc_log}" ;; *) ok "every psql got the password through the environment" ;; esac
rm -rf "$_dbrc_state"

# reclaim: unknown free storage → refused, nothing rewritten
_dbrc_new; rm -f "$_dbrc_state/used"; _dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'free storage is UNKNOWN' && ! grep_in "$_dbrc_log" -q 'VACUUM' \
  && ok "reclaim refuses when the free storage cannot be read — room nobody read is no room" \
  || bad "reclaim refuses unknown free storage" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# reclaim: no room for a copy of the live data (+ headroom) → refused before the table, nothing rewritten
_dbrc_new; echo 540000000000 > "$_dbrc_state/used"; _dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'REFUSED before hosting.mesh_node_history: it needs 15000000000 bytes free' && ! grep_in "$_dbrc_log" -q 'VACUUM' \
  && ok "reclaim refuses a table the free storage cannot hold a copy of (live data + headroom)" \
  || bad "reclaim refuses without room" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"
# …and an UNKNOWN live size is sized as the whole table
_dbrc_new; printf 'hosting\t445000000000\t5000000000\t437200000000\t2800000000\t1000000\t90000000\tpg_stat\t-1\t0\n' > "$_dbrc_state/tables"
_dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'needs 667500000000 bytes free' && ! grep_in "$_dbrc_log" -q 'VACUUM' \
  && ok "…and a table whose live size is unknown is sized as the WHOLE table, never as small" \
  || bad "unknown live size sized as whole table" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# …and a table whose WHOLE size is below the threshold is skipped even with an unknown estimate
_dbrc_new; printf 'hosting\t5000000\t3000000\t1000000\t1000000\t10\t20\tpg_stat\t-1\t0\n' > "$_dbrc_state/tables"
_dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -eq 0 ] && grep_in "$_dbrc_out" -q '::hosting:: reclaim_skipped=hosting.mesh_node_history' \
  && grep_in "$_dbrc_out" -q 'the whole table is 5000000 bytes' && ! grep_in "$_dbrc_log" -q 'VACUUM' \
  && grep_in "$_dbrc_out" -q '::hosting:: reclaimed_total=0' \
  && ok "…and a table smaller than the threshold is never locked, whatever its estimate" \
  || bad "small table skipped" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# reclaim: a table that no longer fits the budget is not started
_dbrc_new; _dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}" --budget-seconds 60
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'STOPPED before hosting.mesh_node_history' && ! grep_in "$_dbrc_log" -q 'VACUUM' \
  && ok "reclaim does not start a rewrite estimated past its remaining budget, and says how to continue" \
  || bad "reclaim respects its budget" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# reclaim: VACUUM FULL fails (lock not taken, or cancelled) → a failed step naming what Postgres kept
_dbrc_new; echo 'VACUUM' > "$_dbrc_state/fail-on"; _dbrc hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
[ "$_dbrc_rc" -ne 0 ] && grep_in "$_dbrc_out" -q 'rolled the rewrite back' && ! grep_in "$_dbrc_out" -q 'reclaimed_total=' \
  && ok "a VACUUM FULL that fails is a failed step, never reclaimed_total=" \
  || bad "a failed VACUUM fails" "rc=${_dbrc_rc} out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# pg_repack: used only when the extension is installed AND the client matches it
_dbrc_new; printf '1.5.0\t1.5.0\n' > "$_dbrc_state/repack"; _dbrc_repack hosting-db-reclaim reclaim "${DBRC_ARGS[@]}"
if [ "$_dbrc_rc" -eq 0 ] && grep_in "$_dbrc_out" -q '::hosting:: repack_usable=true' && grep_in "$_dbrc_out" -q '::hosting:: method=pg_repack' \
   && grep_in "$_dbrc_log" -q 'pg_repack PGPASSWORD=set -h pg-example.postgres.database.azure.com -U acmeowner -d acmedb --table "hosting".mesh_node_history --no-superuser-check --no-kill-backend --wait-timeout 10' \
   && ! grep_in "$_dbrc_log" -q 'VACUUM' && grep_in "$_dbrc_out" -q '::hosting:: freed_bytes=435000000000'; then
  ok "with the extension installed and a matching client, reclaim uses pg_repack (never killing a backend) and no VACUUM FULL"
else
  bad "pg_repack when usable" "rc=${_dbrc_rc} out: ${_dbrc_out} log: ${_dbrc_log}"
fi
rm -rf "$_dbrc_state"
_dbrc_new; printf '1.4.8\t1.4.8\n' > "$_dbrc_state/repack"; _dbrc_repack hosting-db-reclaim measure "${DBRC_ARGS[@]}"
grep_in "$_dbrc_out" -q '::hosting:: repack_usable=false' && grep_in "$_dbrc_out" -q 'refuses a version mismatch' && grep_in "$_dbrc_out" -q 'reclaim_method=vacuum_full' \
  && ok "…a client/extension version mismatch is not usable, and the method falls back to VACUUM FULL" \
  || bad "pg_repack version mismatch" "out: ${_dbrc_out}"
rm -rf "$_dbrc_state"
_dbrc_new; printf '1.5.0\t1.5.0\n' > "$_dbrc_state/repack"; _dbrc hosting-db-reclaim measure "${DBRC_ARGS[@]}"
if command -v pg_repack >/dev/null 2>&1; then
  ok "…(an image without the client: skipped — this host carries a real pg_repack)"
else
  grep_in "$_dbrc_out" -q 'carries no pg_repack client' && grep_in "$_dbrc_out" -q 'repack_usable=false' \
    && ok "…an installed extension with no client on the image is not usable" || bad "pg_repack without a client" "out: ${_dbrc_out}"
fi
rm -rf "$_dbrc_state"
_dbrc_new; printf '\t1.5.0\n' > "$_dbrc_state/repack"; _dbrc_repack hosting-db-reclaim measure "${DBRC_ARGS[@]}"
grep_in "$_dbrc_out" -q 'available on the server (1.5.0) but not installed in acmedb' && grep_in "$_dbrc_out" -q 'repack_usable=false' \
  && ok "…an extension that is only AVAILABLE is not installed by this verb" || bad "pg_repack available only" "out: ${_dbrc_out}"
rm -rf "$_dbrc_state"

# refusals before anything is read or reported
for _sysdb in postgres template0 template1 azure_maintenance azure_sys; do
  refuses_hard "hosting-db-reclaim refuses the server's own database ${_sysdb}" "one of the server's own databases" \
    env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database "$_sysdb" --server pg.test --user u
done
refuses_hard "hosting-db-reclaim refuses a database name it would have to quote" "not a plain lower-case Postgres name" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database 'acme";drop' --server pg.test --user u
refuses_hard "hosting-db-reclaim needs a verb" "missing verb" hosting-db-reclaim
refuses_hard "hosting-db-reclaim refuses an unknown verb" "unknown verb" hosting-db-reclaim shrink --database acmedb --server pg.test --user u
refuses_hard "hosting-db-reclaim refuses a login given empty" "was given EMPTY" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database acmedb --server pg.test --user ''
refuses_hard "hosting-db-reclaim refuses a non-numeric --top" "is not a whole number" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database acmedb --server pg.test --user u --top 'x;y'
refuses_hard "a rewrite rate that would wrap the arithmetic is refused" "is outside 1..100000" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database acmedb --server pg.test --user u --rate-mib-per-second 999999999999999
refuses_hard "a budget beyond a day is refused" "is outside 0..86400" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim reclaim --database acmedb --server pg.test --user u --budget-seconds 999999999999999
refuses_hard "a headroom beyond 1000% is refused" "is outside 0..1000" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim reclaim --database acmedb --server pg.test --user u --headroom-percent 999999999999999
refuses_hard "a lock wait beyond an hour is refused" "is outside 1..3600" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim reclaim --database acmedb --server pg.test --user u --lock-timeout-seconds 7200
refuses_hard "measure takes no reclaim-only flag" "ride reclaim only" \
  env HOSTING_DRY_RUN=true hosting-db-reclaim measure --database acmedb --server pg.test --user u --budget-seconds 60
unset _dbrc_out _dbrc_rc _dbrc_log _dbrc_az _dbrc_state _c1 _c2 _vac _sizes _s1 _s2 _sysdb

echo
echo "── hosting-inventory: node counts per partition schema, READ-ONLY by the server's own rule ──"
# The Inventory action's one step (MeshWeaver.Plugins Hosting/InstanceAction, kind Inventory). It may run
# unattended on the read lane only because it cannot write: asserted here that the session is opened
# read-only (PGOPTIONS default_transaction_read_only=on) AND the statement runs in BEGIN TRANSACTION READ
# ONLY, that the SQL carries no DDL/DML verb at all, that the password is read by NAME and never printed,
# and that a failed or SILENT query refuses rather than reporting an empty database.
INV_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/inventory" && pwd)"
inv() {  # inv [env…] -- <args…>; sets $_inv_out $_inv_rc $_inv_az $_inv_log $_inv_sql
  local envs=() st
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  st="$(mktemp -d)"
  _inv_out="$(env -u PGPASSWORD "${envs[@]}" PATH="$INV_STUBS:$PG_STUBS:$PATH" HOSTING_PG_STATE="$st" \
    HOSTING_PG_PASSWORD_OBJECT=memex-postgres-password hosting-inventory "$@" 2>&1)"; _inv_rc=$?
  _inv_az="$(cat "$st/az.log" 2>/dev/null || true)"
  _inv_log="$(cat "$st/pg.log" 2>/dev/null || true)"
  _inv_sql="$(cat "$st/inventory.sql" 2>/dev/null || true)"
  rm -rf "$st"
}
INV=(--database acmedb --server pg.test --user acmeowner --vault kv-example --password-secret memex-postgres-password)

inv -- "${INV[@]}"
[ "$_inv_rc" -eq 0 ] && ok "inventory counts the database" || bad "inventory happy path" "exited ${_inv_rc}: ${_inv_out}"
case "$_inv_out" in *"::hosting:: inventory=eyJ"*) ok "…reporting ONE base64 JSON inventory fact" ;; *) bad "reports the inventory fact" "said: ${_inv_out}" ;; esac
_inv_fact="$(printf '%s\n' "$_inv_out" | sed -n 's/^::hosting:: inventory=//p' | head -1 | base64 -d 2>/dev/null)"
case "$_inv_fact" in *'"schemaCount" : 2'*'"schema" : "acme"'*'"schema" : "public"'*) ok "…whose JSON names every schema read (the denominator)" ;; *) bad "fact carries the schemas" "decoded: ${_inv_fact}" ;; esac
case "$_inv_out" in *"::hosting:: inventory_schemas=2"*"::hosting:: inventory_nodes=6"*) ok "…plus the schema count and the TOTAL node count (not one schema's)" ;; *) bad "reports schema and node totals" "said: ${_inv_out}" ;; esac
case "$_inv_log" in *"PGOPTIONS=-c default_transaction_read_only=on"*) ok "the session is opened READ-ONLY (default_transaction_read_only=on)" ;; *) bad "session is read-only" "psql saw: ${_inv_log}" ;; esac
case "$_inv_sql" in *"BEGIN TRANSACTION READ ONLY;"*) ok "…and the statement runs inside BEGIN TRANSACTION READ ONLY" ;; *) bad "read-only transaction" "sql: ${_inv_sql}" ;; esac
if grep_in "$_inv_sql" -Eiq '\b(insert|update|delete|drop|create|alter|truncate|grant|revoke|vacuum|reindex|cluster|copy)\b'; then
  bad "the SQL carries no write verb" "found one in: $(grep_in "$_inv_sql" -Ei '\b(insert|update|delete|drop|create|alter|truncate|grant|revoke|vacuum|reindex|cluster|copy)\b')"
else ok "the SQL carries no DDL or DML verb at all"; fi
case "$_inv_sql" in *"relname IN"*) bad "every table of a partition schema is counted, not a list of satellite names" "sql: ${_inv_sql}" ;;
  *"NOT c.relispartition"*) ok "every table of a partition schema is counted (no name list), a partitioned table once at its parent" ;;
  *) bad "partitions are skipped so a partitioned table counts once" "sql: ${_inv_sql}" ;; esac
case "$_inv_log" in *"psql PGPASSWORD=set"*"-U acmeowner"*"-d acmedb"*) ok "psql logs in as the --user the plan passed, with the password from the vault" ;; *) bad "psql login" "psql saw: ${_inv_log}" ;; esac
case "$_inv_az" in *"keyvault secret show --vault-name kv-example --name memex-postgres-password --query value"*) ok "…read by NAME from the named vault" ;; *) bad "vault read by name" "az saw: ${_inv_az}" ;; esac
case "$_inv_out$_inv_log$_inv_az" in *NEVER-PRINTED*) bad "the password is never printed or on an argv" "seen: ${_inv_out}" ;; *) ok "the password is never printed or on an argv" ;; esac

inv HOSTING_DRY_RUN=true -- "${INV[@]}"
[ "$_inv_rc" -eq 0 ] && [ -z "$_inv_log" ] && [ -z "$_inv_az" ] && ok "a dry run narrates and reads neither the vault nor the database" \
  || bad "dry run reads nothing" "rc ${_inv_rc}; az: ${_inv_az}; psql: ${_inv_log}"
case "$_inv_out" in *"::hosting:: inventory=dry-run"*) ok "…saying it was a dry run" ;; *) bad "dry run says so" "said: ${_inv_out}" ;; esac

inv HOSTING_INV_FAIL=1 -- "${INV[@]}"
[ "$_inv_rc" -ne 0 ] && ok "a refused query FAILS the inventory (a partial census is never reported as whole)" || bad "refused query fails" "exited 0: ${_inv_out}"
case "$_inv_out" in *"permission denied for table mesh_nodes"*) ok "…carrying Postgres's own message" ;; *) bad "names the refusal" "said: ${_inv_out}" ;; esac
case "$_inv_out" in *"::hosting:: inventory="*) bad "…and reports no inventory" "said: ${_inv_out}" ;; *) ok "…and reports no inventory" ;; esac

inv HOSTING_INV_EMPTY=1 -- "${INV[@]}"
[ "$_inv_rc" -ne 0 ] && ok "a SILENT query refuses — silence is never an empty database" || bad "silent query refuses" "exited 0: ${_inv_out}"
case "$_inv_out" in *"no inventory object"*) ok "…saying so" ;; *) bad "silent query says why" "said: ${_inv_out}" ;; esac

refuses_hard "inventory refuses a database that is not a plain name" "not a plain name" hosting-inventory --database 'd;id' --server pg.test --user u
refuses_hard "inventory refuses a server that is not a hostname" "not a hostname" hosting-inventory --database d --server 'pg.test;id' --user u
refuses_hard "inventory refuses an EMPTY --user" "given EMPTY" hosting-inventory --database d --server pg.test --user ''
refuses_hard "inventory refuses an unknown argument" "unknown argument" hosting-inventory --database d --server pg.test --user u --write yes
unset _inv_out _inv_rc _inv_az _inv_log _inv_sql _inv_fact

echo
echo "── hosting-dump-analyze: a dump on the instance's dump volume, read IN the cluster, text only ──"
# The AnalyzeDump action's one step (MeshWeaver.Plugins Hosting/InstanceAction, kind AnalyzeDump;
# MeshWeaver#6432). Asserted here: where the dumps live is read off the portal Deployment (dedicated
# claim or /data sub-path), the analysis Job mounts that claim READ-ONLY and carries no secret and no
# token, the Job's log is condensed into ONE gzip+base64 fact that fits the lane's log tail (stacks
# grouped, caps STATED), secrets are redacted, the Job is deleted, a selector naming a path outside
# the dump volume is refused before anything reaches the cluster, and a refusal, a failed Job or a
# partial log never reports an analysis.
DA_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/dump-analyze" && pwd)"
DA_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/dump-analyze" && pwd)"
da() {  # da [env…] -- <args…>; sets $_da_out $_da_rc $_da_calls $_da_manifest $_da_json
  local envs=() st
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  st="$(mktemp -d)"
  _da_out="$(env HOSTING_DA_DEPLOYMENTS="$DA_FIX/deployments-data.json" HOSTING_DA_LOG="$DA_FIX/pod.txt" \
    HOSTING_DUMP_INTERVAL=0 "${envs[@]}" PATH="$DA_STUBS:$PATH" HOSTING_DA_STATE="$st" hosting-dump-analyze "$@" 2>&1)"; _da_rc=$?
  _da_calls="$(cat "$st/kubectl.log" 2>/dev/null || true)"
  _da_manifest="$(cat "$st/manifest.json" 2>/dev/null || true)"
  _da_json="$(printf '%s\n' "$_da_out" | sed -n 's/^::hosting:: dump_analysis=//p' | tail -1 | base64 -d 2>/dev/null | gzip -dc 2>/dev/null || true)"
  rm -rf "$st"
}
_da_pod=memex-portal-deployment-85587f8869-5j9gx

da -- --namespace memex-cloud --pod "$_da_pod"
[ "$_da_rc" -eq 0 ] && ok "dump analysis reads the volume and reports" || bad "dump analysis happy path" "exited ${_da_rc}: ${_da_out}"
case "$_da_out" in *"::hosting:: dump_listing=2"*"::hosting:: dump_file=${_da_pod}.1791621060/coredump.1.1791621003"*"::hosting:: dump_threads=3"*) ok "…the listing (the denominator), the file read and its thread count" ;; *) bad "summary facts" "said: ${_da_out}" ;; esac
[ "$(printf '%s\n' "$_da_out" | tail -1 | cut -c1-28)" = "::hosting:: dump_analysis=H4" ] && ok "…and the gzip+base64 analysis is the LAST line, inside the lane's log tail" || bad "analysis is the last line" "last: $(printf '%s\n' "$_da_out" | tail -1 | cut -c1-80)"
[ "$(printf '%s' "$_da_json" | jq -r '.stacks.threadCount, .stacks.groupCount, .stacks.lockOwners, .stacks.groups[0].threads, .stacks.groups[0].threadIds[0], .stacks.groups[0].frames[0], .stacks.groups[0].frames[2]' | tr '\n' '|')" = "3|3|1|1|0x2c|HOLDS MONITOR #7 (1 thread(s) waiting) — thread 0x2c, see syncblk|Orleans.Runtime.Catalog.GetOrCreateActivation(Orleans.Runtime.GrainId)|" ] \
  && ok "the thread syncblk names as a monitor's owner is its OWN group, FIRST, labelled with the monitor and its waiters, frames without SP/IP" || bad "lock owner first" "json: ${_da_json}"
[ "$(printf '%s' "$_da_json" | jq -r '[.sections[].name] | join(",")')" = "eeversion,threadpool,gcheapstat,dumpheap,syncblk,clrthreads,dumpasync" ] \
  && ok "…with the fixed text sections beside it, the heap's generation sizes and type statistics included" || bad "sections" "json: ${_da_json}"
# 🚨 What HOLDS the heap (MeshWeaver#7082: an out-of-memory dump the read could not explain, because it
# carried no heap statistics). `dumpheap -stat` lists types SMALLEST first; the read reports them
# LARGEST first, with the heap's total and each type's share of it — the Free row included, since
# free space is fragmentation, not retention.
[ "$(printf '%s' "$_da_json" | jq -r '.heap | .totalObjects, .totalBytes, .typeCount, .typesShown, .types[0].type, .types[0].bytes, .types[0].objects, .types[0].share, (.types | map(.type) | index("Free")), ([.types[].bytes] | . == (sort | reverse))' | tr '\n' '|')" = "49060311|5336264024|6|6|System.String|3200000000|40000000|59.9|2|true|" ] \
  && ok "the heap: total objects and bytes, every type counted, the LARGEST first with its share — thousands separators read, the Free row kept" || bad "heap statistics" "heap: $(printf '%s' "$_da_json" | jq -c '.heap')"
_da_heap_text="$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "dumpheap") | .text')"
case "$_da_heap_text" in "Total 49,060,311 objects, 5,336,264,024 bytes on the managed heap."*"3,200,000,000   59.9%      40,000,000  System.String"*"<0.1%"*) ok "…and the dumpheap section the page renders is that table, total first, largest type first" ;; *) bad "heap section text" "text: ${_da_heap_text}" ;; esac
case "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "gcheapstat") | .text')" in *"Gen2"*"6,912,345,678"*) ok "…beside the generation sizes (gcheapstat), kept as printed" ;; *) bad "gcheapstat text" "json: ${_da_json}" ;; esac
unset _da_heap_text
case "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "syncblk") | .text')" in *"2c  12"*"System.Object"*) ok "…the lock owner (syncblk) survives intact" ;; *) bad "syncblk text" "json: ${_da_json}" ;; esac
[ "$(printf '%s' "$_da_json" | jq -r '[.sections[].truncated] | any')" = false ] \
  && ok "…and a section that fits is never marked cut (only the pod's byte cap or the text cap cuts)" || bad "no false truncation" "json: ${_da_json}"
case "$_da_json" in *hunter2*) bad "a key=value secret in the text is redacted" "json: ${_da_json}" ;; *"Password=<redacted>"*) ok "a key=value secret in the text is redacted" ;; *) bad "redaction marker" "json: ${_da_json}" ;; esac
[ "$(printf '%s' "$_da_json" | jq -r '.listingCount, .dump.bytes, .dump.modifiedAt, .claim' | tr '\n' '|')" = "2|17179869184|2026-10-10T08:30:03Z|memex-data|" ] \
  && ok "…naming the dump's size, write instant and the claim it was read from" || bad "dump provenance" "json: ${_da_json}"
[ "$(printf '%s' "$_da_manifest" | jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim | "\(.claimName) \(.readOnly)"')" = "memex-data true" ] \
  && ok "the Job mounts the claim the portal writes dumps to, READ-ONLY" || bad "read-only claim" "manifest: ${_da_manifest}"
[ "$(printf '%s' "$_da_manifest" | jq -r '.spec.template.spec.containers[0].volumeMounts[0] | "\(.mountPath) \(.readOnly) \(.subPath)"')" = "/dumps true dumps" ] \
  && ok "…at the dump root's sub-path inside /data (crashDumps.root /data/dumps)" || bad "sub-path" "manifest: ${_da_manifest}"
[ "$(printf '%s' "$_da_manifest" | jq -r '.spec.template.spec.automountServiceAccountToken, .spec.template.spec.securityContext.runAsNonRoot, .spec.backoffLimit, ([.spec.template.spec.containers[0].env[] | select(.valueFrom != null)] | length), ([.spec.template.spec.containers[0].envFrom // [] | length] | add)' | tr '\n' ' ')" = "false true 0 0 0 " ] \
  && ok "…with no ServiceAccount token, non-root, one attempt, and no secret in its environment" || bad "job hygiene" "manifest: ${_da_manifest}"
[ "$(printf '%s' "$_da_manifest" | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "MW_POD") | .value')" = "$_da_pod" ] \
  && ok "…selecting the pod's newest dump in the pod" || bad "selector reaches the pod" "manifest: ${_da_manifest}"
case "$_da_calls" in *"delete job mw-dump-analyze-"*) ok "the analysis Job is deleted once its log is read" ;; *) bad "job deleted" "calls: ${_da_calls}" ;; esac

da HOSTING_DA_DEPLOYMENTS="$DA_FIX/deployments-claim.json" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_manifest" | jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName, (.spec.template.spec.containers[0].volumeMounts[0].subPath // "none")' | tr '\n' ' ')" = "memex-dumps none " ] \
  && ok "a dedicated dump claim (persistence.dumps) is mounted whole, at the root" || bad "dedicated claim" "rc ${_da_rc}; manifest: ${_da_manifest}; out: ${_da_out}"

# Path traversal: refused BEFORE anything reaches the cluster.
for _da_bad in '../etc/passwd' '/data/dumps/p/coredump.1.2' 'p/../../coredump.1.2' '../p/coredump.1.2' 'p/sub/coredump.1.2' 'p/notadump' '.p/coredump.1.2'; do
  refuses_hard "dump analysis refuses --dump '${_da_bad}' (outside the dump volume)" "outside the dump volume" \
    env PATH="$DA_STUBS:$PATH" HOSTING_DA_STATE=/nonexistent hosting-dump-analyze --namespace memex-cloud --dump "$_da_bad"
done
da -- --namespace memex-cloud --dump ../etc/passwd
[ -z "$_da_calls" ] && ok "…and a refused selector never called kubectl at all" || bad "no cluster call on a refused selector" "calls: ${_da_calls}"
refuses_hard "dump analysis refuses two selectors" "name the dump ONCE" hosting-dump-analyze --namespace n --pod p --around 2026-10-10T08:30Z
refuses_hard "dump analysis refuses an --around that is not a UTC instant" "not a UTC instant" hosting-dump-analyze --namespace n --around '08:30'
refuses_hard "dump analysis refuses a pod that is not a plain name" "not a plain name" hosting-dump-analyze --namespace n --pod 'p;id'
refuses_hard "dump analysis refuses an unknown argument" "unknown argument" hosting-dump-analyze --namespace n --command dumpheap

da HOSTING_DRY_RUN=true -- --namespace memex-cloud --pod "$_da_pod"
[ "$_da_rc" -eq 0 ] && [ -z "$_da_calls" ] && case "$_da_out" in *"::hosting:: dump_analysis=dry-run"*) true ;; *) false ;; esac \
  && ok "a dry run narrates and touches nothing" || bad "dry run" "rc ${_da_rc}; calls: ${_da_calls}; out: ${_da_out}"

da HOSTING_DA_DEPLOYMENTS="$DA_FIX/deployments-emptydir.json" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && [ -z "$_da_manifest" ] && case "$_da_out" in *"emptyDir dies with the pod"*) true ;; *) false ;; esac \
  && ok "dumps on an emptyDir are refused by name — nothing outlived the crash" || bad "emptyDir refused" "rc ${_da_rc}; out: ${_da_out}"
da HOSTING_DA_DEPLOYMENTS="$DA_FIX/deployments-noroot.json" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && [ -z "$_da_manifest" ] && case "$_da_out" in *"MEMEX_CRASHDUMP_ROOT"*Reconcile*) true ;; *) false ;; esac \
  && ok "a chart from before dumps outlived the pod is refused, naming the Reconcile" || bad "no dump root refused" "rc ${_da_rc}; out: ${_da_out}"
da HOSTING_DA_FORBID=1 -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"REFUSED, not absent"*) true ;; *) false ;; esac \
  && ok "a Forbidden Deployments read is REFUSED, never 'no portal'" || bad "forbidden read" "rc ${_da_rc}; out: ${_da_out}"

da HOSTING_DA_LOG="$DA_FIX/pod-refused.txt" -- --namespace memex-cloud --pod memex-portal-deployment-x
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"left no dump on the volume"*) true ;; *) false ;; esac && case "$_da_out" in *"dump_analysis="*) false ;; *) true ;; esac \
  && ok "the pod's own refusal is the verdict, and no analysis is reported" || bad "pod refusal" "rc ${_da_rc}; out: ${_da_out}"
case "$_da_calls" in *"delete job"*) ok "…and the Job is still deleted" ;; *) bad "job deleted on refusal" "calls: ${_da_calls}" ;; esac
da HOSTING_DA_JOB=failed -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"FAILED"*) true ;; *) false ;; esac && case "$_da_out" in *"dump_analysis="*) false ;; *) true ;; esac \
  && ok "a failed Job reports no analysis" || bad "failed job" "rc ${_da_rc}; out: ${_da_out}"
# A Job past its deadline has its pod DELETED, and the log with it: what the pod was doing is kept while it
# runs, and the failure names it (MeshWeaver.Plugins#6908 — 'Last lines:' followed by nothing).
da HOSTING_DA_JOB=deadline HOSTING_DA_PODS="$DA_FIX/pods-running.json" HOSTING_DA_LOG="$DA_FIX/pod-at-deadline.txt" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"DeadlineExceeded: Job was active longer than specified deadline"*"Running, read after"*"finished: eeversion, threadpool; still running: dumpheap -stat"*"Last lines: "*"@@MW-DUMP section"*) true ;; *) false ;; esac \
  && ok "a Job that ran past its deadline names the reason, the finished commands and the one still running" || bad "deadline named" "rc ${_da_rc}; out: ${_da_out}"
case "$_da_out" in *"CPU utilization"*) bad "deadline prints markers only" "out: ${_da_out}" ;; *) ok "…and prints no unredacted debugger text" ;; esac
case "$_da_out" in *"dump_analysis="*) bad "deadline reports no analysis" "out: ${_da_out}" ;; *) ok "…and still reports no analysis" ;; esac
da HOSTING_DA_JOB=deadline HOSTING_DA_PODS="$DA_FIX/pods-unschedulable.json" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"Pending (Unschedulable: 0/3 nodes are available"*"Analysis: not started"*"never read"*) true ;; *) false ;; esac \
  && ok "a pod that never started is named with the scheduler's reason, not as an analysis that failed" || bad "unschedulable named" "rc ${_da_rc}; out: ${_da_out}"
# The script's own wait can end before the Job does: that failure names the same progress.
da HOSTING_DA_JOB=active HOSTING_DUMP_DEADLINE=1 HOSTING_DUMP_GRACE=0 HOSTING_DA_PODS="$DA_FIX/pods-running.json" HOSTING_DA_LOG="$DA_FIX/pod-at-deadline.txt" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"has not finished after"*"Running, read after"*"still running: dumpheap -stat"*) true ;; *) false ;; esac \
  && ok "a Job still active past the wait names what it was doing" || bad "wait ended named" "rc ${_da_rc}; out: ${_da_out}"
da HOSTING_DA_LOG="$DA_FIX/pod-partial.txt" -- --namespace memex-cloud
[ "$_da_rc" -ne 0 ] && case "$_da_out" in *"never reached the end"*) true ;; *) false ;; esac && case "$_da_out" in *"dump_analysis="*) false ;; *) true ;; esac \
  && ok "a log that never reached the end reports no partial analysis" || bad "partial log" "rc ${_da_rc}; out: ${_da_out}"

# A dump far too big for the lane's tail: the caps shrink until the fact fits, and SAY what was cut.
_da_large="$(mktemp)"
{
  printf '@@MW-DUMP listing\n17179869184\t1791622450\tp/coredump.1.1791622450\n'
  printf '@@MW-DUMP selected\tp/coredump.1.1791622450\t17179869184\t1791622450\n'
  printf '@@MW-DUMP section\tclrstack\tclrstack -all\n'
  # A deterministic LCG names every frame, so the text does not compress away and the caps MUST shrink.
  _t=1 _x=12345
  while [ "$_t" -le 400 ]; do
    printf 'OS Thread Id: 0x%x (%d)\n        Child SP               IP Call Site\n' "$_t" "$_t"
    _f=1
    while [ "$_f" -le 40 ]; do
      _x=$(( (_x * 1103515245 + 12345) % 2147483648 )); _y=$(( (_x * 1103515245 + 12345) % 2147483648 )); _x=$_y
      printf '00007F12C%07x 00007F12D%07x Generated.N%08x.T%08x.M%08x(System.Object)\n' "$_f" "$_f" "$_x" "$((_x ^ 2863311530))" "$((_x * 7 % 2147483648))"
      _f=$((_f+1))
    done
    _t=$((_t+1))
  done
  printf '@@MW-DUMP end\tclrstack\t0\t9999999\n@@MW-DUMP done\n'
} > "$_da_large"
da HOSTING_DA_LOG="$_da_large" -- --namespace memex-cloud
_da_fact="$(printf '%s\n' "$_da_out" | sed -n 's/^::hosting:: dump_analysis=//p' | tail -1)"
[ "$_da_rc" -eq 0 ] && [ "${#_da_fact}" -le 14000 ] && [ "${#_da_fact}" -gt 0 ] \
  && ok "a 400-thread dump is condensed into a fact within the lane's budget (${#_da_fact} bytes)" || bad "budget" "rc ${_da_rc}; ${#_da_fact} bytes; out: $(printf '%s' "$_da_out" | head -5)"
[ "$(printf '%s' "$_da_json" | jq -r '.stacks.threadCount, .stacks.groupCount, (.stacks.groupsShown < .stacks.groupCount), ((.stacks.groups | length) == .stacks.groupsShown), (.stacks.framesCap < 40)' | tr '\n' ' ')" = "400 400 true true true " ] \
  && ok "…stating what it kept: every thread counted, groups shown < groups found, the frame cap shrunk to fit" || bad "caps stated" "json: $(printf '%s' "$_da_json" | jq -c '.stacks | del(.groups)')"
rm -f "$_da_large"

# A heap with tens of thousands of types (a real portal's `dumpheap -stat` runs to ~20,000 rows): the
# table is cut to the LARGEST types, never the first ones printed, and the cut is stated. The log is
# what the pod sends when its section cap cut the table: the tail, so the table's header is gone.
_da_heap="$(mktemp)" _da_rows="$(mktemp)"
# Pure bash: the operator image (Azure Linux 3), where CI runs this suite, ships no awk.
_i=1
while [ "$_i" -le 20000 ]; do
  printf '7f12a%07x %9d %13d Generated.N%06d.Holder`1[[Generated.N%06d.Payload, Generated]]\n' "$_i" "$_i" "$((_i * 1000))" "$_i" "$_i"
  _i=$((_i + 1))
done > "$_da_rows"
unset _i
# The fixture is checked first: a generator that failed (an awk, in an image with none) would
# otherwise surface as a heap of zero types.
[ "$(grep -c ' Generated\.N[0-9]*\.Holder' "$_da_rows")" = 20000 ] && ok "the 20,000-type heap fixture holds 20,000 type rows" || bad "heap fixture" "rows: $(grep -c ' Generated\.N[0-9]*\.Holder' "$_da_rows")"
da_heap_log() {  # da_heap_log <with header: yes|no>
  printf '@@MW-DUMP listing\n17179869184\t1791622450\tp/coredump.1.1791622450\n'
  printf '@@MW-DUMP selected\tp/coredump.1.1791622450\t17179869184\t1791622450\n'
  printf '@@MW-DUMP section\tdumpheap\tdumpheap -stat\n'
  [ "$1" = no ] || printf 'Statistics:\n          MT     Count     TotalSize Class Name\n'
  cat "$_da_rows"
  printf 'Total 200010000 objects, 200010000000 bytes\n'
  # What SOS may print AFTER the Total line is not the table: fragmentation rows (address, size,
  # next object, its type), here with an all-digit address and a plain size, so they match a type row.
  printf 'Fragmented blocks larger than 0.5 MB:\n'
  printf '    Addr     Size      Followed By\n'
  printf '700000000000   99999999999999 700000000100 System.Byte[]\n'
  printf '@@MW-DUMP end\tdumpheap\t0\t2400000\n@@MW-DUMP done\n'
}
da_heap_log no > "$_da_heap"
da HOSTING_DA_LOG="$_da_heap" -- --namespace memex-cloud
_da_fact="$(printf '%s\n' "$_da_out" | sed -n 's/^::hosting:: dump_analysis=//p' | tail -1)"
[ "$_da_rc" -eq 0 ] && [ "${#_da_fact}" -le 14000 ] && [ "$(printf '%s' "$_da_json" | jq -r '.heap | .typeCount, (.typesShown < .typeCount), (.typesShown == (.types | length)), .types[0].type, .types[-1].bytes > 19000000, .rowsCut' | tr '\n' '|')" = "20000|true|true|Generated.N020000.Holder\`1[[Generated.N020000.Payload, Generated]]|true|true|" ] \
  && ok "a 20,000-type heap keeps the LARGEST types within the lane's budget (${#_da_fact} bytes), stating shown < found and that the pod cut rows" || bad "heap cap" "rc ${_da_rc}; ${#_da_fact} bytes; heap: $(printf '%s' "$_da_json" | jq -c '.heap | del(.types)'); first: $(printf '%s' "$_da_json" | jq -c '.heap.types[0]')"
case "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "dumpheap") | .text')" in *"largest of at least 20000 type(s) by total size; the rest are cut."*) ok "…and says so in the section the page renders" ;; *) bad "heap cut stated" "json: $(printf '%s' "$_da_json" | jq -c '.sections')" ;; esac
[ "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "dumpheap") | .truncated')" = true ] \
  && ok "…and marks that section cut" || bad "heap section truncated" "json: $(printf '%s' "$_da_json" | jq -c '.sections')"
# The same table with its header — nothing cut in the pod, although the section printed more bytes than
# the cap (the fragmentation rows count too): the type count is exact, never "at least".
da_heap_log yes > "$_da_heap"
da HOSTING_DA_LOG="$_da_heap" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_json" | jq -r '.heap | .typeCount, .rowsCut, .types[0].type' | tr '\n' '|')" = "20000|false|Generated.N020000.Holder\`1[[Generated.N020000.Payload, Generated]]|" ] \
  && case "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "dumpheap") | .text')" in *"largest of 20000 type(s)"*) true ;; *) false ;; esac \
  && ok "a whole table is reported as whole (exact type count), and rows AFTER the Total line are never read as types" || bad "whole heap table" "rc ${_da_rc}; heap: $(printf '%s' "$_da_json" | jq -c '.heap | del(.types)'); first: $(printf '%s' "$_da_json" | jq -c '.heap.types[0]')"
rm -f "$_da_rows"
unset -f da_heap_log
# A heap walk that did not finish (the per-command bound): no Total line — said, never read as an empty heap.
{
  printf '@@MW-DUMP listing\n17179869184\t1791622450\tp/coredump.1.1791622450\n'
  printf '@@MW-DUMP selected\tp/coredump.1.1791622450\t17179869184\t1791622450\n'
  printf '@@MW-DUMP section\tdumpheap\tdumpheap -stat\n'
  printf '@@MW-DUMP end\tdumpheap\t124\t0\n@@MW-DUMP done\n'
} > "$_da_heap"
da HOSTING_DA_LOG="$_da_heap" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_json" | jq -r '.heap | .exit, .totalBytes, .typeCount' | tr '\n' '|')" = "124|null|0|" ] \
  && case "$(printf '%s' "$_da_json" | jq -r '.sections[] | select(.name == "dumpheap") | .text')" in *"the heap walk did not finish (exit 124)"*) true ;; *) false ;; esac \
  && ok "a heap walk cut by its bound says it did not finish (exit 124) — no total, never a zero-byte heap" || bad "unfinished heap walk" "rc ${_da_rc}; json: ${_da_json}"
rm -f "$_da_heap"

# 🚨 The read that MATTERS on a wedged process: who holds the monitor everyone waits on, and what is
# that thread doing. Shaped on the first real read (memex-cloud, the 2026-10-10 18:16Z dump,
# MeshWeaver#6432): syncblk named thread 0x1e as the owner of a monitor with 21 waiters, and its stack
# was among the groups "cut to fit" — the OLDEST thread, whose deciding frame is the CALLER at the
# bottom of a deep stack. Here: one old owner thread with a 150-frame stack, 30 waiters that differ
# only in a per-thread frame address and a source path, and 300 unrelated threads to force the cut.
_da_owner="$(mktemp)"
da_owner_log() {  # da_owner_log <syncblk owner line, or empty>
  printf '@@MW-DUMP listing\n17179869184\t1791656179\tp/coredump.1.1791656179\n'
  printf '@@MW-DUMP selected\tp/coredump.1.1791656179\t17179869184\t1791656179\n'
  printf '@@MW-DUMP section\tsyncblk\tsyncblk\n'
  printf 'Index         SyncBlock MonitorHeld Recursion Owning Thread Info          SyncBlock Owner\n'
  [ -z "$1" ] || printf '%s\n' "$1"
  printf '@@MW-DUMP end\tsyncblk\t0\t200\n'
  printf '@@MW-DUMP section\tclrstack\tclrstack -all\n'
  # 300 unrelated threads FIRST in the address order the old condensation kept (low stack addresses).
  local t=1 x=12345 y f
  while [ "$t" -le 300 ]; do
    printf 'OS Thread Id: 0x%x (%d)\n        Child SP               IP Call Site\n' "$((t + 4096))" "$t"
    f=1
    while [ "$f" -le 40 ]; do
      x=$(( (x * 1103515245 + 12345) % 2147483648 )); y=$(( (x * 1103515245 + 12345) % 2147483648 )); x=$y
      printf '00007F12C%07x 00007F12D%07x Generated.N%08x.T%08x.M%08x(System.Object)\n' "$f" "$f" "$x" "$((x ^ 2863311530))" "$((x * 7 % 2147483648))"
      f=$((f+1))
    done
    t=$((t+1))
  done
  # 30 waiters: the same stack but for the frame's own address and nothing else.
  t=1
  while [ "$t" -le 30 ]; do
    printf 'OS Thread Id: 0x%x (%d)\n        Child SP               IP Call Site\n' "$((t + 512))" "$((t + 400))"
    printf '00007F3E%08x 00007F4F00000000 [InlinedCallFrame: 00007f3e%08x] System.Threading.Monitor.Enter_Slowpath(System.Runtime.CompilerServices.ObjectHandleOnStack)\n' "$((t * 4096))" "$((t * 4096))"
    printf '00007F3E%08x 00007F4F00000001 System.Threading.Monitor.Enter_Slowpath(System.Object) [/_/src/runtime/src/coreclr/System.Private.CoreLib/src/System/Threading/Monitor.CoreCLR.cs @ 26]\n' "$((t * 4096 + 16))"
    printf '00007F3E%08x 00007F4F00000002 MeshWeaver.ServiceProvider.MeshServiceProvider.Shared(System.Guid, System.Func`1<System.Object>)\n' "$((t * 4096 + 32))"
    t=$((t+1))
  done
  # The owner: the process's oldest pool thread (highest stack address), 150 frames, the caller LAST.
  printf 'OS Thread Id: 0x1e (13)\n        Child SP               IP Call Site\n'
  printf '00007F4F2E3C0000 00007F4F00000000 [HelperMethodFrame_1OBJ: 00007f4f2e3c0000] System.Threading.Monitor.ObjWait(Int32, System.Object)\n'
  f=1
  while [ "$f" -le 148 ]; do
    printf '00007F4F2E3C%04x 00007F4F0000%04x MeshWeaver.ServiceProvider.Pipeline.Layer%d.Execute(MeshWeaver.ServiceProvider.ResolveContext)\n' "$f" "$f" "$f"
    f=$((f+1))
  done
  printf '00007F4F2E3CFFF0 00007F4F0000FFF0 MeshWeaver.Test.TheCallThatHoldsTheLock.Run()\n'
  printf '@@MW-DUMP end\tclrstack\t0\t9999999\n@@MW-DUMP done\n'
}
da_owner_log '    2 000055F4045B5FD0           61         1 000055F404593ED0 1e  13   00007f3fa8d4e5b0 System.Object' > "$_da_owner"
da HOSTING_DA_LOG="$_da_owner" -- --namespace memex-cloud
_da_fact="$(printf '%s\n' "$_da_out" | sed -n 's/^::hosting:: dump_analysis=//p' | tail -1)"
[ "$_da_rc" -eq 0 ] && [ "${#_da_fact}" -le 14000 ] && [ "$(printf '%s' "$_da_json" | jq -r '(.stacks.groupsShown < .stacks.groupCount), .stacks.lockOwners, .stacks.groups[0].threadIds[0], .stacks.groups[0].frames[0]' | tr '\n' '|')" = "true|1|0x1e|HOLDS MONITOR #2 (30 thread(s) waiting) — thread 0x1e, see syncblk|" ] \
  && ok "a dump whose groups ARE cut still shows the monitor's owner FIRST, naming the monitor and its 30 waiters (${#_da_fact} bytes)" || bad "owner survives the cut" "rc ${_da_rc}; ${#_da_fact} bytes; stacks: $(printf '%s' "$_da_json" | jq -c '.stacks | del(.groups)')"
[ "$(printf '%s' "$_da_json" | jq -r '.stacks.groups[0].frames | (.[1]), (.[-1]), (map(select(startswith("…"))) | length)' | tr '\n' '|')" = "[HelperMethodFrame_1OBJ] System.Threading.Monitor.ObjWait(Int32, System.Object)|MeshWeaver.Test.TheCallThatHoldsTheLock.Run()|0|" ] \
  && ok "…with its WHOLE stack: what it waits in at the top, and the CALLER that took the lock at the bottom" || bad "owner stack whole" "frames: $(printf '%s' "$_da_json" | jq -c '.stacks.groups[0].frames | [.[0:3], .[-3:]]')"
[ "$(printf '%s' "$_da_json" | jq -r '[.stacks.groups[] | select(.threads == 30)] | length, (.[0].frames | join("|"))')" = "1
[InlinedCallFrame] System.Threading.Monitor.Enter_Slowpath(System.Runtime.CompilerServices.ObjectHandleOnStack)|System.Threading.Monitor.Enter_Slowpath(System.Object)|MeshWeaver.ServiceProvider.MeshServiceProvider.Shared(System.Guid, System.Func\`1<System.Object>)" ] \
  && ok "…and its 30 waiters are ONE group: a frame's own stack address and source path no longer make every thread a stack of its own" || bad "waiters group" "groups of 30: $(printf '%s' "$_da_json" | jq -c '[.stacks.groups[] | select(.threads >= 2)]')"
# Negative control: the SAME dump with no owner named in syncblk — the old thread is cut with the rest,
# which is what the first real read did. It is the syncblk line, and nothing else, that keeps it.
da_owner_log '' > "$_da_owner"
da HOSTING_DA_LOG="$_da_owner" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_json" | jq -r '.stacks.lockOwners, ([.stacks.groups[] | select(.threadIds | index("0x1e"))] | length)' | tr '\n' '|')" = "0|0|" ] \
  && ok "negative control: with no owner in syncblk the same thread is among the groups cut to fit" || bad "negative control (owner unnamed)" "stacks: $(printf '%s' "$_da_json" | jq -c '.stacks | del(.groups)')"
# A capped stack keeps its head AND its tail, and says how many frames it dropped between them.
[ "$(printf '%s' "$_da_json" | jq -r '.stacks.framesCap as $c | [.stacks.groups[] | select(.frames | length == $c)][0].frames | (map(select(test("^… [0-9]+ frame\\(s\\) cut …$"))) | length), (.[-1] | startswith("Generated."))' | tr '\n' '|')" = "1|true|" ] \
  && ok "a capped stack keeps its top frames AND its bottom (caller) frames, with the cut counted between them" || bad "head and tail" "group: $(printf '%s' "$_da_json" | jq -c '.stacks.groups[1]')"
rm -f "$_da_owner"
unset -f da_owner_log

# 🚨 A STACK OVERFLOW, shaped on the first one read (memex-cloud, the 2026-10-23 22:40Z dump,
# MeshWeaver#5388): one thread ~7,140 frames deep whose top is `[FaultingExceptionFrame]` over an
# 18-frame cycle, the pod's `@@MW-CUT` in the middle, and the frames that ENTERED the recursion at its
# bottom; clrthreads names the exception in flight on it; 300 unrelated threads force the cut. The
# read must name the cycle ONCE, its turns, and the entry — never the thousands of identical turns.
_da_so="$(mktemp)"
da_so_log() {  # da_so_log <tail: entry|cycle|noise>
  local t x y f
  printf '@@MW-DUMP listing\n10621779968\t1792795233\tp/coredump.1.1792795233\n'
  printf '@@MW-DUMP selected\tp/coredump.1.1792795233\t10621779968\t1792795233\n'
  printf '@@MW-DUMP section\tclrthreads\tclrthreads\n'
  printf ' DBG   ID     OSID ThreadOBJ           State GC Mode     GC Alloc Context                  Domain           Count Apt Exception\n'
  printf '  52   56       f5 00007F1C0C037430  1021220 Preemptive  0000000000000000:0000000000000000 0000560B1AF61D50 -00001 Ukn (Threadpool Worker) System.StackOverflowException 00007f1eb7841198\n'
  printf '@@MW-DUMP end\tclrthreads\t0\t400\n'
  printf '@@MW-DUMP section\tclrstack\tclrstack -all\n'
  t=1 x=12345
  while [ "$t" -le 300 ]; do
    printf 'OS Thread Id: 0x%x (%d)\n        Child SP               IP Call Site\n' "$((t + 4096))" "$t"
    f=1
    while [ "$f" -le 40 ]; do
      x=$(( (x * 1103515245 + 12345) % 2147483648 )); y=$(( (x * 1103515245 + 12345) % 2147483648 )); x=$y
      printf '00007F12C%07x 00007F12D%07x Generated.N%08x.T%08x.M%08x(System.Object)\n' "$f" "$f" "$x" "$((x ^ 2863311530))" "$((x * 7 % 2147483648))"
      f=$((f+1))
    done
    t=$((t+1))
  done
  printf 'OS Thread Id: 0xf5 (58)\n        Child SP               IP Call Site\n'
  printf '00007F1E00000000 00007F2E00000000 [FaultingExceptionFrame: 00007f1e00000000]\n'
  f=0
  while [ "$f" -lt 199 ]; do
    if [ "$1" = noise ]; then
      x=$(( (x * 1103515245 + 12345) % 2147483648 ))
      printf '00007F1E%08x 00007F2E%08x Generated.Deep.N%08x(System.Object)\n' "$f" "$f" "$x"
    else
      printf '00007F1E%08x 00007F2E%08x Autofac.Cycle.Frame%02d(Autofac.ResolveRequest ByRef)\n' "$f" "$f" "$((f % 18))"
    fi
    f=$((f+1))
  done
  printf '@@MW-CUT 6841\n'
  # The bottom 100 the pod kept: the cycle still turning (from mid-turn), then — or not — its entry.
  f=0
  while [ "$f" -lt 100 ]; do
    if [ "$1" = noise ]; then
      x=$(( (x * 1103515245 + 12345) % 2147483648 ))
      printf '00007F1F%08x 00007F2F%08x Generated.Deep.N%08x(System.Object)\n' "$f" "$f" "$x"
    elif [ "$1" = cycle ] || [ "$f" -lt 70 ]; then
      printf '00007F1F%08x 00007F2F%08x Autofac.Cycle.Frame%02d(Autofac.ResolveRequest ByRef)\n' "$f" "$f" "$(((f + 5) % 18))"
    elif [ "$f" -lt 99 ]; then
      printf '00007F1F%08x 00007F2F%08x MeshWeaver.Test.Entry.E%02d()\n' "$f" "$f" "$((f - 70))"
    else
      printf '00007F1F%08x 00007F2F%08x System.Threading.Thread.StartCallback()\n' "$f" "$f"
    fi
    f=$((f+1))
  done
  printf '@@MW-DUMP end\tclrstack\t0\t14692132\n@@MW-DUMP done\n'
}
da_so_log entry > "$_da_so"
da HOSTING_DA_LOG="$_da_so" -- --namespace memex-cloud
_da_fact="$(printf '%s\n' "$_da_out" | sed -n 's/^::hosting:: dump_analysis=//p' | tail -1)"
[ "$_da_rc" -eq 0 ] && [ "${#_da_fact}" -le 14000 ] \
  && [ "$(printf '%s' "$_da_json" | jq -r '.stacks | (.groupsShown < .groupCount), .podCutThreads, .exceptionThreads[0], (.recursions[0] | .id, .total, .period, .from, .turns, .entryFound)' | tr '\n' '|')" = "true|1|0xf5|0xf5|7141|18|1|395|true|" ] \
  && ok "a stack overflow is named: thread 0xf5, 7141 frames, an 18-frame cycle from frame 1, ~395 turns, entry found (${#_da_fact} bytes)" \
  || bad "recursion named" "rc ${_da_rc}; ${#_da_fact} bytes; stacks: $(printf '%s' "$_da_json" | jq -c '.stacks | del(.groups)')"
_da_g0="$(printf '%s' "$_da_json" | jq -c '.stacks.groups[0]')"
[ "$(printf '%s' "$_da_g0" | jq -r '.threadIds[0], (.frames[0] | startswith("RECURSION — thread 0xf5: 7141 frame(s); a 18-frame cycle repeats ~395 time(s); the frames that ENTERED it")), .frames[1], .frames[2], .frames[3], .frames[20], .frames[21], .frames[-1], (.frames | map(select(startswith("Autofac.Cycle.Frame00"))) | length), (.frames | map(select(startswith("MeshWeaver.Test.Entry."))) | length)' | tr '\n' '|')" \
   = "0xf5|true|EXCEPTION System.StackOverflowException in flight — thread 0xf5, see clrthreads and printexception|[FaultingExceptionFrame]|Autofac.Cycle.Frame00(Autofac.ResolveRequest ByRef)|Autofac.Cycle.Frame17(Autofac.ResolveRequest ByRef)|… the 18 frame(s) above repeat ~395 time(s) …|System.Threading.Thread.StartCallback()|1|29|" ] \
  && ok "…FIRST, as its own group: the fault frame, ONE turn of the cycle, the turn count, then every frame that entered it down to the thread's start" \
  || bad "recursion group" "group: ${_da_g0}"
# Negative control 1: the bottom the pod kept is still the cycle — the entry is NOT claimed.
da_so_log cycle > "$_da_so"
da HOSTING_DA_LOG="$_da_so" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_json" | jq -r '.stacks.recursions[0] | .period, .entryFound' | tr '\n' '|')" = "18|false|" ] \
  && case "$(printf '%s' "$_da_json" | jq -r '.stacks.groups[0].frames[0]')" in *"it entered BELOW the bottom frames the pod kept"*) true ;; *) false ;; esac \
  && ok "negative control: a kept bottom that is still the cycle says the entry lies BELOW it — it never names a cycle frame as the entry" \
  || bad "negative control (entry below)" "stacks: $(printf '%s' "$_da_json" | jq -c '.stacks.recursions')"
# Negative control 2: a deep thread with NO repeating frames — no cycle is claimed; it is still kept, whole-ended.
da_so_log noise > "$_da_so"
da HOSTING_DA_LOG="$_da_so" -- --namespace memex-cloud
[ "$_da_rc" -eq 0 ] && [ "$(printf '%s' "$_da_json" | jq -r '.stacks.recursions[0].period, .stacks.groups[0].threadIds[0], (.stacks.groups[0].frames[0] | startswith("DEEP STACK — thread 0xf5: 7141 frame(s), no cycle")), (.stacks.groups[0].frames | map(select(test("^… [0-9]+ frame\\(s\\) cut \\(6841 of them in the pod\\) …$"))) | length)' | tr '\n' '|')" = "null|0xf5|true|1|" ] \
  && case "$(printf '%s' "$_da_json" | jq -r '.stacks.groups[0].frames[-1]')" in Generated.Deep.N*) true ;; *) false ;; esac \
  && ok "negative control: a deep stack with no repeating frames claims no cycle, and still states the pod's cut" \
  || bad "negative control (no cycle)" "stacks: $(printf '%s' "$_da_json" | jq -c '.stacks.recursions, .stacks.groups[0].frames[0:3]')"
rm -f "$_da_so"
unset -f da_so_log
unset _da_g0

# ── the IN-POD half, run for real against a stub dotnet-dump ────────────────────────────────────
# bin/_dump_analyze_pod.sh needs GNU find/stat/realpath/date/timeout — what the analyser image and
# every CI runner of this suite carry. On a laptop without them it is not run; in CI it always is.
if find /dev/null -maxdepth 0 -printf '' >/dev/null 2>&1 && realpath -e / >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  dap() {  # dap [env…]; runs the pod script over $_dap_root; sets $_dap_out $_dap_rc $_dap_analyzed
    local st
    st="$(mktemp -d)"
    _dap_out="$(env "$@" PATH="$DA_STUBS:$PATH" HOSTING_DA_STATE="$st" MW_ROOT="$_dap_root" MW_TOOLS="$st/tools" \
      MW_DOTNET_DUMP_VERSION=10.0.750501 MW_CMD_TIMEOUT=30 MW_SECTION_BYTES=100000 sh "$BIN/_dump_analyze_pod.sh" 2>&1)"; _dap_rc=$?
    _dap_analyzed="$(cut -f1 "$st/analyze.log" 2>/dev/null | sort -u || true)"
    rm -rf "$st"
  }
  _dap_root="$(mktemp -d)"; _dap_outside="$(mktemp -d)"
  mkdir -p "$_dap_root/podA" "$_dap_root/podB.1791600000" "$_dap_outside/stolen"
  printf 'dump A' > "$_dap_root/podA/coredump.10.1791621003"; touch -d @1791621003 "$_dap_root/podA/coredump.10.1791621003"
  printf 'dump B' > "$_dap_root/podB.1791600000/coredump.7.1791600000"; touch -d @1791600000 "$_dap_root/podB.1791600000/coredump.7.1791600000"
  printf 'secret' > "$_dap_outside/stolen/coredump.1.2"; printf 'secret' > "$_dap_outside/coredump.3.4"
  ln -s "$_dap_outside/stolen" "$_dap_root/podC"
  ln -s "$_dap_outside/coredump.3.4" "$_dap_root/podA/coredump.3.4"

  dap MW_DUMP=podA/coredump.10.1791621003
  [ "$_dap_rc" -eq 0 ] && [ "$_dap_analyzed" = "$(realpath -e "$_dap_root/podA/coredump.10.1791621003")" ] \
    && ok "in the pod: the named dump is the ONE file dotnet-dump analyses" || bad "pod positive" "rc ${_dap_rc}; analysed: ${_dap_analyzed}; out: ${_dap_out}"
  [ "$(printf '%s\n' "$_dap_out" | sed -n 's/^@@MW-DUMP section	\([^	]*\)	.*/\1/p' | tr '\n' ',')" = "eeversion,threadpool,gcheapstat,dumpheap,syncblk,clrthreads,printexception,clrstack,dumpasync," ] && case "$_dap_out" in *"@@MW-DUMP done"*) true ;; *) false ;; esac \
    && case "$_dap_out" in *"@@MW-DUMP section	printexception	printexception -nested"$'\n'*) true ;; *) false ;; esac \
    && ok "…running the nine fixed commands and reaching done — printexception on the current thread when clrthreads names no exception" || bad "pod sections" "out: ${_dap_out}"
  # 🚨 A STACK OVERFLOW (MeshWeaver#5388): one thread 5,000 frames deep, BETWEEN two ordinary threads,
  # against a 100 KB section cap its ~350 KB of frames would blow on its own. The pod bounds THAT
  # thread to its top 200 and bottom 100 frames with the cut counted, so the frame that STARTED the
  # recursion and the thread printed after it both reach the condenser.
  dap MW_DUMP=podA/coredump.10.1791621003 HOSTING_DA_OVERFLOW=5000
  _dap_cs="$(printf '%s\n' "$_dap_out" | sed -n '/^@@MW-DUMP section	clrstack	/,/^@@MW-DUMP end	clrstack	/p')"
  [ "$_dap_rc" -eq 0 ] && [ "$(grep_in "$_dap_cs" -c '^@@MW-CUT 4700$')" = 1 ] \
    && case "$_dap_cs" in *"Generated.TheCallThatStartedIt.Run()"*"OS Thread Id: 0x2d (14)"*) true ;; *) false ;; esac \
    && [ "$(grep_in "$_dap_cs" -c 'Generated\.Recursion\.Step')" = 298 ] \
    && [ "$(printf '%s\n' "$_dap_cs" | tail -1 | cut -f4)" -gt 100000 ] \
    && ok "in the pod: a 5,000-frame thread keeps its top 200 and bottom 100 frames, the cut COUNTED (@@MW-CUT 4700), the thread after it intact, the full byte count reported" \
    || bad "pod bounds a deep stack" "rc ${_dap_rc}; cut lines: $(grep_in "$_dap_cs" '^@@MW-CUT')"
  case "$_dap_out" in *"@@MW-DUMP section	printexception	printexception -nested 00007f1eb7841198"*"Exception type:   System.StackOverflowException"*) ok "in the pod: printexception reads the exception clrthreads names, by its address" ;;
    *) bad "pod printexception by address" "out: $(grep_in "$_dap_out" -A3 'section	printexception')" ;; esac
  # Negative control: the same dump with the per-thread bound lifted (head = 100,000 frames) is the
  # read before this change — the byte cap cuts INSIDE the deep thread, and its entry frame and the
  # thread printed after it are lost.
  dap MW_DUMP=podA/coredump.10.1791621003 HOSTING_DA_OVERFLOW=5000 MW_STACK_HEAD=100000
  _dap_cs="$(printf '%s\n' "$_dap_out" | sed -n '/^@@MW-DUMP section	clrstack	/,/^@@MW-DUMP end	clrstack	/p')"
  [ "$_dap_rc" -eq 0 ] && case "$_dap_cs" in *"@@MW-CUT"*|*"TheCallThatStartedIt"*|*"OS Thread Id: 0x2d"*) false ;; *) true ;; esac \
    && ok "negative control: with the bound lifted the byte cap cuts inside the deep thread — its entry and the next thread are gone" \
    || bad "negative control (bound lifted)" "rc ${_dap_rc}; tail: $(printf '%s\n' "$_dap_cs" | tail -3)"
  unset _dap_cs
  # dumpheap -stat prints ~168 KB here against a 100 KB section cap: the pod keeps the TAIL (the largest
  # types and the Total line), from a whole line, drops what SOS prints AFTER the Total line (the
  # fragmentation rows, which name object addresses), and reports the full byte count.
  _dap_heap="$(printf '%s\n' "$_dap_out" | sed -n '/^@@MW-DUMP section	dumpheap	/,/^@@MW-DUMP end	dumpheap	/p')"
  case "$_dap_heap" in *"Generated.Type003000"*"Total 4501500 objects, 4501500000 bytes"*) true ;; *) false ;; esac \
    && case "$_dap_heap" in *"Generated.Type000001"*|*"Statistics:"*|*"Fragmented"*|*"700000000000"*) false ;; *) true ;; esac \
    && [ "$(printf '%s\n' "$_dap_heap" | sed -n '2p' | grep -c '^7f12a[0-9a-f]\{7\} ')" = 1 ] \
    && [ "$(printf '%s\n' "$_dap_heap" | tail -1 | cut -f4)" -gt 100000 ] \
    && ok "in the pod: a dumpheap -stat over the section cap keeps its TAIL — largest types and Total, nothing after it — from a whole line, counting every byte" || bad "pod heap tail" "heap section: $(printf '%s\n' "$_dap_heap" | head -3) … $(printf '%s\n' "$_dap_heap" | tail -3)"
  unset _dap_heap
  [ "$(printf '%s\n' "$_dap_out" | sed -n '/^@@MW-DUMP listing/,/^@@MW-DUMP selected/p' | grep -c 'coredump')" = 3 ] \
    && ok "…listing every regular dump file (symlinks are not dumps) beside the selection" || bad "pod listing" "out: ${_dap_out}"
  dap MW_POD=podB
  case "$_dap_out" in *"@@MW-DUMP selected	podB.1791600000/coredump.7.1791600000	"*) ok "in the pod: --pod finds the pod's dump in its PARKED directory" ;; *) bad "pod by name" "out: ${_dap_out}" ;; esac
  dap MW_AROUND=2026-10-10T08:25Z
  case "$_dap_out" in *"@@MW-DUMP selected	podA/coredump.10.1791621003	"*) ok "in the pod: --around picks the dump whose epoch is nearest" ;; *) bad "pod around" "out: ${_dap_out}" ;; esac
  dap
  case "$_dap_out" in *"@@MW-DUMP selected	podA/coredump.10.1791621003	"*) ok "in the pod: no selector reads the newest dump" ;; *) bad "pod newest" "out: ${_dap_out}" ;; esac
  dap MW_DUMP=podC/coredump.1.2
  [ "$_dap_rc" -ne 0 ] && [ -z "$_dap_analyzed" ] && case "$_dap_out" in *"resolves outside the dump volume"*) true ;; *) false ;; esac \
    && ok "in the pod: a directory symlink that walks OUT of the volume is refused, nothing analysed" || bad "pod dir symlink" "rc ${_dap_rc}; analysed: ${_dap_analyzed}; out: ${_dap_out}"
  dap MW_DUMP=podA/coredump.3.4
  [ "$_dap_rc" -ne 0 ] && [ -z "$_dap_analyzed" ] && case "$_dap_out" in *"is not a dump file on the dump volume"*) true ;; *) false ;; esac \
    && ok "in the pod: a file symlink out of the volume is refused, nothing analysed" || bad "pod file symlink" "rc ${_dap_rc}; out: ${_dap_out}"
  dap MW_POD=podZ
  [ "$_dap_rc" -ne 0 ] && case "$_dap_out" in *"podZ left no dump"*) true ;; *) false ;; esac && ok "in the pod: a pod with no dump is refused by name" || bad "pod absent" "out: ${_dap_out}"
  dap MW_DUMP=podA/coredump.10.1791621003 HOSTING_DA_INSTALL_FAIL=1
  [ "$_dap_rc" -ne 0 ] && [ -z "$_dap_analyzed" ] && case "$_dap_out" in *"could not install dotnet-dump"*NU1301*) true ;; *) false ;; esac \
    && ok "in the pod: no egress to nuget.org fails by name, never an empty analysis" || bad "pod install failure" "out: ${_dap_out}"
  rm -rf "$_dap_root" "$_dap_outside"
elif [ -n "${CI:-}" ]; then
  bad "the in-pod dump analysis is tested" "this CI runner lacks GNU find -printf / realpath -e / timeout — the suite's runner must carry them"
else
  echo "  note  in-pod dump analysis not run here (needs GNU find/realpath/timeout); CI runs it"
fi
unset _da_out _da_rc _da_calls _da_manifest _da_json _da_fact _da_pod

echo
echo "── hosting-artifact-store-bind: the control-owned artifact store, bound READ-ONLY into a consumer namespace ──"
# Doc/Architecture/SharedArtifactStore. Asserted here: the share is read off the OWNER's bound PV (never
# a value from a record); the PV it creates is ReadOnlyMany, csi.readOnly, Retain, with a handle distinct
# per binding; the claim binds to exactly that PV and is read back Bound; an existing binding is
# VERIFIED and never overwritten — one pointing at another share, or writable, or bound to another claim,
# is a refusal; and an owner claim that is not Bound, or not Azure Files, binds nothing.
AB_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/artifact-store-bind" && pwd)"
AB_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/artifact-store-bind" && pwd)"
ab() {  # ab [env…] -- <args…>; sets $_ab_out $_ab_rc $_ab_calls $_ab_applied
  local envs=() st
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  st="$(mktemp -d)"
  _ab_out="$(env HOSTING_AB_SRC_PVC="$AB_FIX/owner-pvc.json" HOSTING_AB_SRC_PV="$AB_FIX/owner-pv.json" HOSTING_BIND_INTERVAL=0 \
    "${envs[@]}" PATH="$AB_STUBS:$PATH" HOSTING_AB_STATE="$st" hosting-artifact-store-bind "$@" 2>&1)"; _ab_rc=$?
  _ab_calls="$(cat "$st/kubectl.log" 2>/dev/null || true)"
  _ab_applied="$(cat "$st/applied.json" 2>/dev/null || true)"
  rm -rf "$st"
}
_ab_args=(--namespace acme --claim artifact-store --source-namespace control --source-claim control-artifacts)

ab -- "${_ab_args[@]}"
[ "$_ab_rc" -eq 0 ] && ok "binding the store into a consumer namespace succeeds" || bad "bind happy path" "exited ${_ab_rc}: ${_ab_out}"
case "$_ab_out" in *"::hosting:: artifact_store_share=acmestore01/pvc-owner"*"::hosting:: artifact_store_created=1"*"::hosting:: artifact_store_bound=acme/artifact-store"*) ok "…reporting the share it read off the owner's PV, that it created the binding, and the claim read back Bound" ;; *) bad "bind facts" "out: ${_ab_out}" ;; esac
_ab_pv="$(grep_in "$_ab_applied" '"kind":"PersistentVolume"' | head -1)"
[ "$(printf '%s' "$_ab_pv" | jq -r '.metadata.name, (.spec.accessModes | join(",")), .spec.csi.readOnly, .spec.persistentVolumeReclaimPolicy, .spec.storageClassName, .spec.capacity.storage' | tr '\n' ' ')" = "artifact-store-acme ReadOnlyMany true Retain  512Gi " ] \
  && ok "the PV is READ-ONLY (ReadOnlyMany + csi.readOnly), Retain (unbinding never deletes the share), no class, the owner's capacity" || bad "pv shape" "pv: ${_ab_pv}"
[ "$(printf '%s' "$_ab_pv" | jq -r '.spec.csi.volumeHandle, .spec.csi.volumeAttributes.storageAccount, .spec.csi.volumeAttributes.shareName, .spec.csi.nodeStageSecretRef.name, .spec.csi.nodeStageSecretRef.namespace, .spec.claimRef.namespace + "/" + .spec.claimRef.name' | tr '\n' ' ')" = "MC_example-rg_cluster_region#acmestore01#pvc-owner##artifact-store-acme#control acmestore01 pvc-owner azure-storage-account-acmestore01-secret control acme/artifact-store " ] \
  && ok "…on the owner's account and share, with a handle distinct per binding and the provisioner's key Secret in the owner's namespace" || bad "pv target" "pv: ${_ab_pv}"
[ "$(grep_in "$_ab_applied" '"kind":"PersistentVolumeClaim"' | jq -r '.metadata.namespace, .metadata.name, (.spec.accessModes | join(",")), .spec.volumeName, .spec.storageClassName' | tr '\n' ' ')" = "acme artifact-store ReadOnlyMany artifact-store-acme  " ] \
  && ok "…and the consumer's claim is ReadOnlyMany, bound by name to exactly that PV" || bad "pvc shape" "applied: ${_ab_applied}"

ab HOSTING_AB_PV="$AB_FIX/existing-pv-same.json" HOSTING_AB_PVC="$AB_FIX/existing-pvc-bound.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -eq 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"artifact_store_created=0"*) true ;; *) false ;; esac \
  && ok "an existing binding to the same share, read-only, is verified and left alone (idempotent, nothing applied)" || bad "idempotent" "rc ${_ab_rc}; applied: ${_ab_applied}; out: ${_ab_out}"
ab HOSTING_AB_PV="$AB_FIX/existing-pv-other.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"points at acmestore01/pvc-elsewhere"*"refusing to rebind"*) true ;; *) false ;; esac \
  && ok "an existing PV pointing at ANOTHER share is a refusal naming both — never rebound" || bad "other share refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_PV="$AB_FIX/existing-pv-writable.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"NOT read-only"*) true ;; *) false ;; esac \
  && ok "an existing WRITABLE binding is a refusal (a second writer)" || bad "writable refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_PVC="$AB_FIX/existing-pvc-other.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && case "$_ab_out" in *"bound to 'pvc-someone-else'"*) true ;; *) false ;; esac \
  && ok "a consumer claim of that name bound to another volume is a refusal — never replaced under a portal" || bad "other claim refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_SRC_PVC="$AB_FIX/owner-pvc-pending.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"not Bound"*) true ;; *) false ;; esac \
  && ok "an owner store that is not Bound binds nothing" || bad "pending owner" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_SRC_PVC=absent -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"created by the OWNER's record"*) true ;; *) false ;; esac \
  && ok "an owner store that does not exist binds nothing and says who creates it" || bad "absent owner" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_SRC_PV="$AB_FIX/owner-pv-disk.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"not the Azure Files CSI driver"*) true ;; *) false ;; esac \
  && ok "an owner store that is not on Azure Files binds nothing" || bad "non-azurefile owner" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_FORBID=1 -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && case "$_ab_out" in *"REFUSED, not absent"*) true ;; *) false ;; esac \
  && ok "a Forbidden read is REFUSED, never 'absent'" || bad "forbidden" "rc ${_ab_rc}; out: ${_ab_out}"
refuses_hard "bind refuses the owner's own namespace" "needs no read-only binding" hosting-artifact-store-bind --namespace control --claim c --source-namespace control --source-claim control-artifacts
refuses_hard "bind refuses a claim that is not a plain name" "not a plain name" hosting-artifact-store-bind --namespace acme --claim 'c;id' --source-namespace control --source-claim s
refuses_hard "bind refuses a missing --source-claim" "source-claim" hosting-artifact-store-bind --namespace acme --claim c --source-namespace control
refuses_hard "bind refuses an unknown argument" "unknown argument" hosting-artifact-store-bind --namespace acme --claim c --source-namespace control --source-claim s --writable
refuses_hard "bind refuses a value flag with no value (never loops)" "needs a value" hosting-artifact-store-bind --namespace acme --claim
ab HOSTING_AB_PV="$AB_FIX/existing-pv-delete.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"not Retain"*) true ;; *) false ;; esac \
  && ok "an existing binding that is not Retain is a refusal (its claim's removal could delete the store)" || bad "non-Retain binding refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_PV="$AB_FIX/existing-pv-unlabelled.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"without the label"*) true ;; *) false ;; esac \
  && ok "an existing binding without the artifact-store label is a refusal (the teardown guard could not see it)" || bad "unlabelled binding refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_PV="$AB_FIX/existing-pv-shared-handle.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"not this binding's own"*) true ;; *) false ;; esac \
  && ok "an existing binding whose volumeHandle is not its own (e.g. the owner's) is a refusal — handles must not collide" || bad "shared handle refused" "rc ${_ab_rc}; out: ${_ab_out}"
case "$(cat "$AB_STUBS/kubectl")" in *'"create -f -")'*) ok "the binding is CREATED, never applied — a PV that appears meanwhile fails the run instead of being patched" ;; *) bad "create not apply" "stub" ;; esac
ab HOSTING_AB_PV="$AB_FIX/existing-pv-stale-secret.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -ne 0 ] && [ -z "$_ab_applied" ] && case "$_ab_out" in *"stale staging credentials"*) true ;; *) false ;; esac \
  && ok "an existing binding staging with a stale Secret is a refusal" || bad "stale secret refused" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_SRC_PV="$AB_FIX/owner-pv-explicit-attrs.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -eq 0 ] && case "$_ab_out" in *"artifact_store_share=acmestore02/pvc-explicit"*) true ;; *) false ;; esac \
  && ok "the owner PV's explicit storageAccount/shareName win over its handle (never the wrong share)" || bad "explicit attrs" "rc ${_ab_rc}; out: ${_ab_out}"
ab HOSTING_AB_SRC_PV="$AB_FIX/owner-pv-custom-secret.json" -- "${_ab_args[@]}"
[ "$_ab_rc" -eq 0 ] && [ "$(grep_in "$_ab_applied" '"kind":"PersistentVolume"' | jq -r '.spec.csi.nodeStageSecretRef | "\(.name)/\(.namespace)"')" = "custom-share-key/control" ] \
  && ok "the owner PV's own nodeStageSecretRef is carried over (a share staged with a custom Secret)" || bad "custom secret" "rc ${_ab_rc}; applied: ${_ab_applied}"
unset _ab_out _ab_rc _ab_calls _ab_applied _ab_pv _ab_args

echo
echo "── hosting-pv-purge: a share another namespace still reads is NEVER deleted ──"
# Doc/Architecture/SharedArtifactStore. A consumer's teardown leaves its read-only binding of the
# control-owned artifact store Released and claimed by the consumer's namespace — exactly what
# pv-purge purges. Asserted: the instance's OWN share is deleted (share first, then the PV), the
# binding PV (label meshweaver.io/purpose=artifact-store) loses only its PV object, an unlabelled PV
# whose share another namespace's PV references keeps its share too, and the facts count both.
PP_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/pv-purge" && pwd)"
PP_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/pv-purge" && pwd)"
_pp_st="$(mktemp -d)"
_pp_out="$(env PATH="$PP_STUBS:$PATH" HOSTING_PP_STATE="$_pp_st" HOSTING_PP_PVS="$PP_FIX/pvs.json" hosting-pv-purge --namespace acme 2>&1)"; _pp_rc=$?
_pp_calls="$(cat "$_pp_st/calls" 2>/dev/null)"
[ "$_pp_rc" -eq 0 ] && ok "pv-purge of a consumer namespace runs to the end" || bad "pv-purge happy path" "rc ${_pp_rc}: ${_pp_out}"
case "$_pp_calls" in *"az storage share-rm delete --storage-account acct01 --name pvc-own-data"*) ok "…the instance's OWN share is deleted" ;; *) bad "own share deleted" "calls: ${_pp_calls}" ;; esac
case "$_pp_calls" in *"--name pvc-store"*) bad "the shared artifact store's share is NEVER deleted by a consumer's teardown" "calls: ${_pp_calls}" ;; *) ok "the shared artifact store's share is NEVER deleted by a consumer's teardown" ;; esac
case "$_pp_calls" in *"--name pvc-common"*) bad "a share another namespace's PV references is kept, label or not" "calls: ${_pp_calls}" ;; *) ok "a share another namespace's PV references is kept, label or not" ;; esac
case "$_pp_calls" in *"kubectl delete pv artifact-store-acme"*"kubectl delete pv pvc-shared-unlabelled"*) ok "…while both stale PV objects are still removed" ;; *) bad "pv objects removed" "calls: ${_pp_calls}" ;; esac
case "$_pp_out" in *"::hosting:: pv_deleted=3"*"::hosting:: shares_deleted=1"*"::hosting:: shares_kept=2"*) ok "…and the facts count deleted and kept shares" ;; *) bad "pv-purge facts" "out: ${_pp_out}" ;; esac
rm -rf "$_pp_st"
unset _pp_st _pp_out _pp_rc _pp_calls

echo
echo "── hosting-storage-prune: what fills a data volume, measured IN the cluster; garbage only, never a bundle ──"
# The StoragePrune action's one step (MeshWeaver.Plugins Hosting/InstanceAction, kind StoragePrune;
# Doc/Architecture/StoragePrune). The walker (bin/_storage_prune_pod.sh) is run here FOR REAL against a
# fixture tree, and its output is what the stub kubectl hands back — so the classification is tested
# on the walker's actual lines, not on a hand-written log that could drift from it.
#
# 🛡️ THE PROTECTION TESTS. A prune is judged by what survives it. The execute run below must delete
# EXACTLY the two files the contract lets this command delete (an old assembly-cache temp file and an
# old dump shadowed by a dump volume) and leave every other byte — every generation, current or not,
# sealed or not, young or old; every legacy identity; the release markers; the caches; a young temp
# file; a young dump; a temp file reached only through a symlink — exactly as it was.
SP_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/storage-prune" && pwd)"
SP_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/storage-prune" && pwd)"
SP_POD="$BIN/_storage_prune_pod.sh"
if stat -c %Y / >/dev/null 2>&1 && touch -d @1 "$(mktemp)" 2>/dev/null && command -v find >/dev/null && command -v cksum >/dev/null && command -v comm >/dev/null; then
  _sp_now=1792000000
  _sp_at() { touch -d "@$(( _sp_now - $2 * 86400 ))" "$1"; }   # _sp_at <path> <age in days>
  _sp_tree() {   # builds the fixture tree under $1
    local r="$1" pb="$1/prebuilt-bundles"
    mkdir -p "$r/assembly-cache/k1" "$r/nuget-cache/pkg" "$r/modules/m" "$r/dataprotection-keys" \
             "$r/dumps/podA" "$r/dumps/podB" "$pb/_releases" \
             "$pb/c003e001/plugins/gen-cur" "$pb/c003e001/plugins/gen-old-sealed" "$pb/c003e001/plugins/gen-old-unsealed" \
             "$pb/c003e001/plugins/gen-young" "$pb/c003e001/meshweaver-content" \
             "$pb/s0123abcd/plugins" "$pb/s4567ef/plugins" "$r/elsewhere"
    echo old > "$r/assembly-cache/k1/.tmp-old";    _sp_at "$r/assembly-cache/k1/.tmp-old" 3
    echo new > "$r/assembly-cache/k1/.tmp-new";    _sp_at "$r/assembly-cache/k1/.tmp-new" 0
    echo dll > "$r/assembly-cache/k1/Real.dll";    _sp_at "$r/assembly-cache/k1/Real.dll" 90
    echo tmp > "$r/elsewhere/.tmp-outside";        _sp_at "$r/elsewhere/.tmp-outside" 90
    ln -s ../elsewhere "$r/assembly-cache/link"
    echo pkg > "$r/nuget-cache/pkg/x.nupkg";       _sp_at "$r/nuget-cache/pkg/x.nupkg" 400
    echo mod > "$r/modules/m/old.dll";             _sp_at "$r/modules/m/old.dll" 400
    echo key > "$r/dataprotection-keys/key.xml";   _sp_at "$r/dataprotection-keys/key.xml" 400
    echo d1 > "$r/dumps/podA/coredump.1.2";        _sp_at "$r/dumps/podA/coredump.1.2" 20
    echo d2 > "$r/dumps/podB/coredump.3.4";        _sp_at "$r/dumps/podB/coredump.3.4" 1
    echo m > "$pb/_releases/3.0.0-ci.1";           _sp_at "$pb/_releases/3.0.0-ci.1" 100
    : > "$pb/c003e001/_publishing.plugins"
    echo gen-cur > "$pb/c003e001/plugins/_current"
    for g in gen-cur gen-old-sealed; do echo b > "$pb/c003e001/plugins/$g/bundle.zip"; : > "$pb/c003e001/plugins/$g/_complete"
      _sp_at "$pb/c003e001/plugins/$g/bundle.zip" 60; _sp_at "$pb/c003e001/plugins/$g/_complete" 60; _sp_at "$pb/c003e001/plugins/$g" 60; done
    echo b > "$pb/c003e001/plugins/gen-old-unsealed/bundle.zip"
    _sp_at "$pb/c003e001/plugins/gen-old-unsealed/bundle.zip" 45; _sp_at "$pb/c003e001/plugins/gen-old-unsealed" 45
    echo b > "$pb/c003e001/plugins/gen-young/bundle.zip"; _sp_at "$pb/c003e001/plugins/gen-young/bundle.zip" 3; _sp_at "$pb/c003e001/plugins/gen-young" 3
    : > "$pb/c003e001/meshweaver-content/_complete"; echo z > "$pb/c003e001/meshweaver-content/Doc.zip"
    _sp_at "$pb/c003e001/meshweaver-content/_complete" 50; _sp_at "$pb/c003e001/meshweaver-content/Doc.zip" 50; _sp_at "$pb/c003e001/meshweaver-content" 50
    echo b > "$pb/s0123abcd/plugins/b.zip"; : > "$pb/s0123abcd/plugins/_complete"
    _sp_at "$pb/s0123abcd/plugins/b.zip" 90; _sp_at "$pb/s0123abcd/plugins/_complete" 90; _sp_at "$pb/s0123abcd/plugins" 90; _sp_at "$pb/s0123abcd" 90
    echo b > "$pb/s4567ef/plugins/b.zip"; _sp_at "$pb/s4567ef/plugins/b.zip" 5; _sp_at "$pb/s4567ef/plugins" 5; _sp_at "$pb/s4567ef" 5
    # A legacy identity that already used the generation layout: classified ONCE, as the identity.
    mkdir -p "$pb/s89abcd/plugins/gen-a"; echo gen-a > "$pb/s89abcd/plugins/_current"; : > "$pb/s89abcd/plugins/gen-a/_complete"
    _sp_at "$pb/s89abcd/plugins/gen-a/_complete" 90; _sp_at "$pb/s89abcd/plugins/gen-a" 90; _sp_at "$pb/s89abcd/plugins/_current" 90; _sp_at "$pb/s89abcd/plugins" 90; _sp_at "$pb/s89abcd" 90
    # The shared store's per-architecture stores: <rid>/prebuilt-bundles/<identity>/<source>/… (Doc/Architecture/SharedArtifactStore).
    local mac="$r/osx-arm64/prebuilt-bundles"
    mkdir -p "$mac/c003e001/plugins/gen-mac"
    echo gen-mac > "$mac/c003e001/plugins/_current"; : > "$mac/c003e001/plugins/gen-mac/_complete"
    echo b > "$mac/c003e001/plugins/gen-mac/b.zip"
    _sp_at "$mac/c003e001/plugins/gen-mac/b.zip" 70; _sp_at "$mac/c003e001/plugins/gen-mac/_complete" 70; _sp_at "$mac/c003e001/plugins/gen-mac" 70
  }
  # Every file and link with its content digest and mtime — the "nothing else changed" witness.
  _sp_census() { (cd "$1" && find . \( -type f -o -type l \) | LC_ALL=C sort | while IFS= read -r f; do
      if [ -L "$f" ]; then printf '%s -> %s\n' "$f" "$(readlink "$f")"; else printf '%s %s %s\n' "$f" "$(stat -c %Y "$f")" "$(cksum < "$f" | cut -d' ' -f1)"; fi; done); }
  _sp_walk() {  # _sp_walk <root> [env…] → walker output on stdout
    local r="$1"; shift
    env MW_ROOT="$r" MW_NOW="$_sp_now" "$@" sh "$SP_POD"
  }
  sp() {  # sp [env…] -- <args…>; sets $_sp_out $_sp_rc $_sp_calls $_sp_manifest $_sp_json
    local envs=() st
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
    st="$(mktemp -d)"
    _sp_out="$(env HOSTING_SP_DEPLOYMENTS="$SP_FIX/deployments-shadowed.json" HOSTING_SP_LOG="$_sp_log" \
      HOSTING_STORAGE_INTERVAL=0 "${envs[@]}" PATH="$SP_STUBS:$PATH" HOSTING_SP_STATE="$st" hosting-storage-prune "$@" 2>&1)"; _sp_rc=$?
    _sp_calls="$(cat "$st/kubectl.log" 2>/dev/null || true)"
    _sp_manifest="$(cat "$st/manifest.json" 2>/dev/null || true)"
    _sp_json="$(printf '%s\n' "$_sp_out" | sed -n 's/^::hosting:: storage_report=//p' | tail -1 | base64 -d 2>/dev/null | gzip -dc 2>/dev/null || true)"
    rm -rf "$st"
  }

  # ── the walker, report mode: reads everything, writes nothing ──
  _sp_root="$(mktemp -d)"; _sp_tree "$_sp_root"
  _sp_before="$(_sp_census "$_sp_root")"
  _sp_log="$(mktemp)"; _sp_walk "$_sp_root" MW_MODE=report MW_DUMPS_SHADOWED=1 > "$_sp_log"; _sp_wrc=$?
  [ "$_sp_wrc" -eq 0 ] && grep -q '^@@MW-STORE done$' "$_sp_log" && ok "walker: a report walks the whole tree to its end" || bad "walker report" "rc ${_sp_wrc}: $(cat "$_sp_log")"
  [ "$(_sp_census "$_sp_root")" = "$_sp_before" ] && ok "walker: a REPORT changes nothing on the volume, even with candidates present" || bad "report is read-only" "census changed"
  grep -q "^@@MW-STORE generation	c003e001	plugins	gen-cur	current	" "$_sp_log" \
    && grep -q "^@@MW-STORE generation	c003e001	plugins	gen-old-sealed	sealed	" "$_sp_log" \
    && grep -q "^@@MW-STORE generation	c003e001	plugins	gen-old-unsealed	unsealed	" "$_sp_log" \
    && grep -q "^@@MW-STORE flat	c003e001	meshweaver-content	1	" "$_sp_log" \
    && grep -q "^@@MW-STORE identity	s0123abcd	legacy	" "$_sp_log" \
    && grep -q "^@@MW-STORE generation	osx-arm64/c003e001	plugins	gen-mac	current	" "$_sp_log" \
    && ! grep -q "^@@MW-STORE top	osx-arm64	" "$_sp_log" \
    && ok "walker: every generation is reported with its state (current / sealed / unsealed), flat sources, legacy identities, and each per-architecture store of the shared store (<rid>/prebuilt-bundles, not double-counted at the top)" || bad "walker states" "$(cat "$_sp_log")"

  # ── the operator: classification ──
  sp -- --namespace memex-cloud
  [ "$_sp_rc" -eq 0 ] && ok "storage prune measures the data volume and reports" || bad "storage prune happy path" "exited ${_sp_rc}: ${_sp_out}"
  [ "$(printf '%s\n' "$_sp_out" | tail -1 | cut -c1-29)" = "::hosting:: storage_report=H4" ] && ok "…and the gzip+base64 report is the LAST line, inside the lane's log tail" || bad "report last" "last: $(printf '%s\n' "$_sp_out" | tail -1 | cut -c1-80)"
  [ "$(printf '%s' "$_sp_json" | jq -r '[.bundles.classes[] | "\(.class)=\(.count)"] | sort | join(",")')" = "bundle-current=3,bundle-legacy-identity=2,bundle-superseded-generation=1,bundle-unsealed-generation=1,bundle-young=2" ] \
    && ok "…every bundle item gets exactly one class: current (even when old), young, unsealed, superseded, legacy — a legacy identity once, never again through its generations" || bad "classes" "json: ${_sp_json}"
  [ "$(printf '%s' "$_sp_json" | jq -r '.bundles.sources[0] | "\(.identity)/\(.source) current=\(.current) gens=\(.generations) unsealedOld=\(.unsealedOld) supersededOld=\(.supersededOld) young=\(.young) lease=\(.leaseFile)"')" = "c003e001/plugins current=gen-cur gens=4 unsealedOld=1 supersededOld=1 young=1 lease=true" ] \
    && ok "…per source: the generation _current names, the counts of each kind, and the lease file" || bad "per source" "json: ${_sp_json}"
  [ "$(printf '%s' "$_sp_json" | jq -r '.deletable.cacheTmp.count, .deletable.misplacedDumps.count, .deleted.count, .mode, .dumpsShadowed, .claim, .complete' | tr '\n' ' ')" = "1 1 0 report true memex-data true " ] \
    && ok "…what this command MAY delete is counted (one old temp file, one shadowed old dump) and nothing is deleted" || bad "deletable" "json: ${_sp_json}"
  [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim | "\(.claimName) \(.readOnly)"')" = "memex-data true" ] \
    && [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.containers[0].volumeMounts[0].readOnly')" = true ] \
    && ok "a report mounts the portal's /data claim READ-ONLY" || bad "read-only claim" "manifest: ${_sp_manifest}"
  [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.automountServiceAccountToken, .spec.template.spec.securityContext.runAsNonRoot, .spec.backoffLimit, ([.spec.template.spec.containers[0].env[] | select(.valueFrom != null)] | length)' | tr '\n' ' ')" = "false true 0 0 " ] \
    && ok "…with no ServiceAccount token, non-root, one attempt, and no secret in its environment" || bad "job hygiene" "manifest: ${_sp_manifest}"
  [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "MW_DUMPS_SHADOWED") | .value')" = 1 ] \
    && ok "…and a separate dump claim over /data/dumps is detected and handed to the walker" || bad "shadowed detection" "manifest: ${_sp_manifest}"
  case "$_sp_calls" in *"delete job mw-storage-prune-"*) ok "the walk Job is deleted once its log is read" ;; *) bad "job deleted" "calls: ${_sp_calls}" ;; esac
  case "$_sp_out" in *"::hosting:: storage_deleted_kib=0"*"::hosting:: storage_report="*) ok "…and a report states storage_deleted_kib=0" ;; *) bad "deleted 0" "out: ${_sp_out}" ;; esac

  sp HOSTING_SP_DEPLOYMENTS="$SP_FIX/deployments-plain.json" -- --namespace memex
  [ "$_sp_rc" -eq 0 ] && [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "MW_DUMPS_SHADOWED") | .value')" = 0 ] \
    && ok "no dump volume over /data/dumps: the data share's dumps/ is the LIVE dump root, never a candidate" || bad "not shadowed" "rc ${_sp_rc}; manifest: ${_sp_manifest}"

  sp -- --namespace memex-ops --claim artifact-store
  [ "$_sp_rc" -eq 0 ] && [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.claimName, (.spec.template.spec.containers[0].env[] | select(.name == "MW_DUMPS_SHADOWED") | .value)' | tr '\n' ' ')" = "artifact-store 0 " ] \
    && case "$_sp_calls" in *"get deployments"*) false ;; *"get pvc artifact-store"*) true ;; *) false ;; esac \
    && ok "--claim names the shared artifact store outright: no Deployment read, never a shadowed dumps/" || bad "named claim" "rc ${_sp_rc}; calls: ${_sp_calls}"
  sp HOSTING_SP_NO_PVC=1 -- --namespace memex-ops --claim artifact-store
  [ "$_sp_rc" -ne 0 ] && [ -z "$_sp_manifest" ] && case "$_sp_out" in *"it never creates one"*) true ;; *) false ;; esac \
    && ok "…a named claim that does not exist is refused, nothing created" || bad "named claim absent" "rc ${_sp_rc}; out: ${_sp_out}"

  # ── execute: the protection proof ──
  _sp_xlog="$(mktemp)"; _sp_walk "$_sp_root" MW_MODE=execute MW_DUMPS_SHADOWED=1 > "$_sp_xlog"; _sp_xrc=$?
  _sp_after="$(_sp_census "$_sp_root")"
  # comm, not diff: the operator image (Azure Linux) carries coreutils, and diffutils is not promised.
  _sp_gone="$(comm -23 <(printf '%s\n' "$_sp_before" | LC_ALL=C sort) <(printf '%s\n' "$_sp_after" | LC_ALL=C sort) | cut -d' ' -f1 | tr '\n' ' ')"
  _sp_new="$(comm -13 <(printf '%s\n' "$_sp_before" | LC_ALL=C sort) <(printf '%s\n' "$_sp_after" | LC_ALL=C sort) | grep -c . || true)"
  [ "$_sp_xrc" -eq 0 ] && [ "$_sp_gone" = "./assembly-cache/k1/.tmp-old ./dumps/podA/coredump.1.2 " ] && [ "$_sp_new" -eq 0 ] \
    && ok "walker EXECUTE deletes exactly the old temp file and the old shadowed dump — every other byte (all generations, current or not, legacy identities, release markers, caches, the young temp file, the young dump, the temp file behind a symlink) is untouched" \
    || bad "execute protects everything else" "rc ${_sp_xrc}; gone: ${_sp_gone}; changed/new lines: ${_sp_new}; log: $(cat "$_sp_xlog")"
  [ -d "$_sp_root/dumps" ] && [ ! -d "$_sp_root/dumps/podA" ] && [ -d "$_sp_root/dumps/podB" ] \
    && ok "…the dump directory it emptied goes, the dumps/ mount point itself stays" || bad "dump dirs" "$(ls -R "$_sp_root/dumps")"
  grep -q "^@@MW-STORE deleted	cache-tmp	assembly-cache/k1/.tmp-old	" "$_sp_xlog" && grep -q "^@@MW-STORE deleted	misplaced-dump	dumps/podA/coredump.1.2	" "$_sp_xlog" \
    && ok "…and every deletion is reported by class and path" || bad "deletions reported" "$(cat "$_sp_xlog")"

  # Not shadowed → the data share's dumps/ is the live root: nothing there may go, at any age.
  _sp_root2="$(mktemp -d)"; _sp_tree "$_sp_root2"
  _sp_walk "$_sp_root2" MW_MODE=execute MW_DUMPS_SHADOWED=0 > /dev/null
  [ -f "$_sp_root2/dumps/podA/coredump.1.2" ] && [ ! -e "$_sp_root2/assembly-cache/k1/.tmp-old" ] \
    && ok "walker EXECUTE without a shadowing dump volume keeps every dump (it is the live dump root)" || bad "unshadowed dumps kept" "$(ls -R "$_sp_root2/dumps")"
  _sp_empty="$(mktemp -d)"
  _sp_eout="$(_sp_walk "$_sp_empty" MW_MODE=report)"; _sp_erc=$?
  [ "$_sp_erc" -ne 0 ] && case "$_sp_eout" in *"is EMPTY"*) true ;; *) false ;; esac \
    && ok "walker: an EMPTY mount is refused (a claim that did not attach is not a clean volume)" || bad "empty mount" "rc ${_sp_erc}: ${_sp_eout}"
  _sp_zout="$(_sp_walk "$_sp_root2" MW_MODE=execute MW_TMP_AGE_DAYS=0)"; _sp_zrc=$?
  [ "$_sp_zrc" -ne 0 ] && [ -e "$_sp_root2/assembly-cache/k1/.tmp-new" ] && ok "walker: a zero-day temp window is refused (it would delete a compile in flight)" || bad "zero window" "rc ${_sp_zrc}: ${_sp_zout}"

  # A read that FAILS is never a zero: the walker reports it, the report says incomplete, and an
  # execute run deletes nothing — not even the garbage classes. `du` is made to fail for one identity.
  _sp_dustub="$(mktemp -d)"
  printf '#!/bin/sh\ncase "$*" in *s4567ef*) echo "du: cannot read directory" >&2; exit 1 ;; esac\nexec %s "$@"\n' "$(command -v du)" > "$_sp_dustub/du"; chmod +x "$_sp_dustub/du"
  _sp_root3="$(mktemp -d)"; _sp_tree "$_sp_root3"
  _sp_ilog="$(mktemp)"; env PATH="$_sp_dustub:$PATH" MW_ROOT="$_sp_root3" MW_NOW="$_sp_now" MW_MODE=execute MW_DUMPS_SHADOWED=1 sh "$SP_POD" > "$_sp_ilog"
  grep -q "^@@MW-STORE unreadable	prebuilt-bundles/s4567ef	du$" "$_sp_ilog" && ! grep -q "^@@MW-STORE deleted	" "$_sp_ilog" && [ -e "$_sp_root3/assembly-cache/k1/.tmp-old" ] \
    && grep -q "^@@MW-STORE kept	cache-tmp	assembly-cache/k1/.tmp-old	the walk was incomplete" "$_sp_ilog" \
    && ok "walker: a failed read is reported as unreadable, and an execute run then deletes NOTHING" || bad "incomplete walk" "$(cat "$_sp_ilog")"
  _sp_log="$_sp_ilog"
  sp -- --namespace memex-cloud
  [ "$_sp_rc" -eq 0 ] && [ "$(printf '%s' "$_sp_json" | jq -r '.complete, .unreadableCount, .unreadable[0].path' | tr '\n' ' ')" = "false 1 prebuilt-bundles/s4567ef " ] \
    && case "$_sp_out" in *"INCOMPLETE 1 path(s)"*"::hosting:: storage_complete=false"*) true ;; *) false ;; esac \
    && ok "…and the report says INCOMPLETE (storage_complete=false), naming the path" || bad "incomplete report" "rc ${_sp_rc}; json: ${_sp_json}; out: ${_sp_out}"
  rm -rf "$_sp_dustub" "$_sp_root3" "$_sp_ilog"

  _sp_log="$SP_FIX/pod-refused.txt"
  sp -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"is EMPTY"*) true ;; *) false ;; esac && case "$_sp_out" in *"storage_report="*) false ;; *) true ;; esac \
    && ok "the walker's own refusal is the verdict, and no report is made" || bad "pod refusal" "rc ${_sp_rc}; out: ${_sp_out}"
  case "$_sp_calls" in *"delete job"*) ok "…and the Job is still deleted" ;; *) bad "job deleted on refusal" "calls: ${_sp_calls}" ;; esac
  _sp_log="$SP_FIX/pod-partial.txt"
  sp -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"never reached the end"*) true ;; *) false ;; esac && case "$_sp_out" in *"storage_report="*) false ;; *) true ;; esac \
    && ok "a walk that never reached the end reports nothing partial" || bad "partial walk" "rc ${_sp_rc}; out: ${_sp_out}"
  _sp_log="$_sp_xlog"
  sp HOSTING_SP_JOB=failed -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"RAN OUT OF TIME"*) true ;; *) false ;; esac && case "$_sp_out" in *"storage_report="*) false ;; *) true ;; esac \
    && ok "a failed Job reports nothing" || bad "failed job" "rc ${_sp_rc}; out: ${_sp_out}"

  # ── ⏱️ the walk has a BUDGET, and a failure names ONE cause ──
  # Measured: a shared artifact store of ~189 GiB on an SMB share never finished its first `du -sk`
  # inside the 1800 s deadline on four scheduled runs in a row; the Job controller killed the pod, its
  # log went with it, and every run said "deadline, OR the pod could not start" over empty "Last lines".
  sp -- --namespace memex-cloud
  [ "$(printf '%s' "$_sp_manifest" | jq -r '[.spec.activeDeadlineSeconds, (.spec.template.spec.containers[0].env[] | select(.name == "MW_BUDGET" or .name == "MW_READ_CAP") | .value)] | map(tostring) | join(" ")')" = "1800 1680 420" ] \
    && ok "the walker gets a budget INSIDE the Job's deadline (1800 s − 120 s margin) and a per-read cap of a quarter of it" || bad "walk budget env" "manifest: ${_sp_manifest}"
  refuses_hard "storage prune refuses a deadline that leaves the walk under a minute" "under 60 s" env HOSTING_STORAGE_DEADLINE=150 hosting-storage-prune --namespace n
  if command -v timeout >/dev/null 2>&1; then
    # A du that takes 30 s on ONE tree (`slowtree`), like an SMB share of millions of small files.
    _sp_slowdu="$(mktemp -d)"
    printf '#!/bin/sh\ncase "$*" in *slowtree*) sleep 30 ;; esac\nexec %s "$@"\n' "$(command -v du)" > "$_sp_slowdu/du"; chmod +x "$_sp_slowdu/du"
    _sp_root4="$(mktemp -d)"; _sp_tree "$_sp_root4"; mkdir -p "$_sp_root4/slowtree"; echo x > "$_sp_root4/slowtree/f"
    _sp_t0="$(date +%s)"
    _sp_blog="$(mktemp)"; env PATH="$_sp_slowdu:$PATH" MW_ROOT="$_sp_root4" MW_NOW="$_sp_now" MW_MODE=execute MW_DUMPS_SHADOWED=1 MW_BUDGET=60 MW_READ_CAP=2 sh "$SP_POD" > "$_sp_blog"; _sp_brc=$?
    _sp_took=$(( $(date +%s) - _sp_t0 ))
    [ "$_sp_brc" -eq 0 ] && [ "$_sp_took" -lt 20 ] && grep -q '^@@MW-STORE done$' "$_sp_blog" \
      && grep -q "^@@MW-STORE unreadable	slowtree	budget$" "$_sp_blog" && grep -q "^@@MW-STORE reading	slowtree$" "$_sp_blog" \
      && grep -q "^@@MW-STORE top	assembly-cache	" "$_sp_blog" && grep -q "^@@MW-STORE generation	c003e001	plugins	gen-cur	current	" "$_sp_blog" \
      && ok "walker: a read longer than its cap is cut and reported 'unreadable <tree> budget' — every OTHER tree is still measured and the walk reaches done (in ${_sp_took}s, not 30)" \
      || bad "per-read cap" "rc ${_sp_brc}; took ${_sp_took}s; $(cat "$_sp_blog")"
    ! grep -q "^@@MW-STORE deleted	" "$_sp_blog" && [ -e "$_sp_root4/assembly-cache/k1/.tmp-old" ] \
      && ok "…and a walk the budget cut short is INCOMPLETE, so an execute run deletes nothing" || bad "budget-cut execute deletes" "$(cat "$_sp_blog")"
    _sp_t0="$(date +%s)"
    _sp_b2log="$(mktemp)"; env PATH="$_sp_slowdu:$PATH" MW_ROOT="$_sp_root4" MW_NOW="$_sp_now" MW_MODE=report MW_BUDGET=2 sh "$SP_POD" > "$_sp_b2log"; _sp_b2rc=$?
    _sp_took=$(( $(date +%s) - _sp_t0 ))
    [ "$_sp_b2rc" -eq 0 ] && [ "$_sp_took" -lt 20 ] && grep -q '^@@MW-STORE done$' "$_sp_b2log" \
      && [ "$(grep -c "	budget$" "$_sp_b2log")" -ge 3 ] && grep -q "^@@MW-STORE unreadable	slowtree	budget$" "$_sp_b2log" \
      && ok "walker: once the WHOLE budget is spent, every read left says 'budget' at once — the walk still ends before the deadline, with a report" \
      || bad "whole budget" "rc ${_sp_b2rc}; took ${_sp_took}s; $(cat "$_sp_b2log")"
    _sp_log="$_sp_blog"
    sp -- --namespace memex-ops --claim artifact-store
    [ "$_sp_rc" -eq 0 ] && [ "$(printf '%s' "$_sp_json" | jq -r '.complete, ([.unreadable[] | select(.read == "budget") | .path] | join(","))' | tr '\n' ' ')" = "false slowtree " ] \
      && case "$_sp_out" in *"INCOMPLETE 1 path(s) could not be read (first: slowtree)"*"::hosting:: storage_complete=false"*) true ;; *) false ;; esac \
      && ok "…and the operator REPORTS it: storage_complete=false, naming the tree the budget did not cover, instead of failing with nothing measured" \
      || bad "budget report" "rc ${_sp_rc}; json: ${_sp_json}; out: ${_sp_out}"
    # The listings are reads too: a find that hangs on the cache is cut at its cap, never by the deadline.
    printf '#!/bin/sh\ncase "$*" in *assembly-cache*) sleep 30 ;; esac\nexec %s "$@"\n' "$(command -v find)" > "$_sp_slowdu/find"; chmod +x "$_sp_slowdu/find"
    rm -f "$_sp_slowdu/du"
    _sp_t0="$(date +%s)"
    _sp_flog="$(mktemp)"; env PATH="$_sp_slowdu:$PATH" MW_ROOT="$_sp_root4" MW_NOW="$_sp_now" MW_MODE=report MW_BUDGET=60 MW_READ_CAP=2 sh "$SP_POD" > "$_sp_flog"; _sp_frc=$?
    _sp_took=$(( $(date +%s) - _sp_t0 ))
    [ "$_sp_frc" -eq 0 ] && [ "$_sp_took" -lt 20 ] && grep -q '^@@MW-STORE done$' "$_sp_flog" \
      && grep -q "^@@MW-STORE unreadable	assembly-cache	budget$" "$_sp_flog" && grep -q "^@@MW-STORE dump	dumps/podA/coredump.1.2	" "$_sp_flog" \
      && ok "walker: a LISTING longer than its cap is cut too and named 'unreadable assembly-cache budget' — the dumps listing after it still runs (in ${_sp_took}s, not 30)" \
      || bad "listing cap" "rc ${_sp_frc}; took ${_sp_took}s; $(cat "$_sp_flog")"
    rm -rf "$_sp_slowdu" "$_sp_root4" "$_sp_blog" "$_sp_b2log" "$_sp_flog"
  elif [ -n "${CI:-}" ]; then
    bad "the walk budget is tested" "this CI runner has no timeout(1) — the suite's runner must carry it (the walker image's busybox does)"
  fi

  # The deadline kills the pod and its log: what was read WHILE it ran is the evidence.
  _sp_log="$(mktemp)"; printf '@@MW-STORE begin\t1792000000\treport\n@@MW-STORE df\t536870912\t198079232\t338791680\n@@MW-STORE reading\tbuild-hosts\n' > "$_sp_log"
  sp HOSTING_SP_JOB=failed HOSTING_SP_ACTIVE_POLLS=2 HOSTING_SP_POD_GONE=1 -- --namespace memex-ops --claim artifact-store
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"RAN OUT OF TIME"*"pod walk-pod-1 ran"*"Last lines: "*"reading	build-hosts"*) true ;; *) false ;; esac \
    && case "$_sp_out" in *"or the pod could not start"*|*"storage_report="*) false ;; *) true ;; esac \
    && ok "a walk killed at the deadline is named as ONE cause — it ran out of time — with the last lines read while the pod lived (its log is gone afterwards)" \
    || bad "deadline cause" "rc ${_sp_rc}; out: ${_sp_out}"
  case "$_sp_calls" in *"logs job/mw-storage-prune-"*"--tail=5"*) ok "…the walker's tail is read on every poll while the pod runs" ;; *) bad "tail polled" "calls: ${_sp_calls}" ;; esac
  sp HOSTING_SP_JOB=failed HOSTING_SP_POD=pending -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"NEVER STARTED (DeadlineExceeded; pod walk-pod-1)"*"FailedMount: MountVolume.SetUp failed"*) true ;; *) false ;; esac \
    && case "$_sp_out" in *"RAN OUT OF TIME"*|*"storage_report="*) false ;; *) true ;; esac \
    && ok "a pod that never started is named as such, with what Kubernetes said (the pod's last Warning event)" \
    || bad "never started" "rc ${_sp_rc}; out: ${_sp_out}"
  sp HOSTING_SP_JOB=failed HOSTING_SP_POD=none -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"NEVER STARTED (DeadlineExceeded; pod was never created)"*) true ;; *) false ;; esac \
    && ok "…and a Job that never created a pod says that" || bad "no pod" "rc ${_sp_rc}; out: ${_sp_out}"
  _sp_log="$SP_FIX/pod-partial.txt"
  sp HOSTING_SP_JOB=failed-backoff -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"the walker of Job mw-storage-prune-"*"FAILED (BackoffLimitExceeded; pod walk-pod-1, exit code 3 (Error))"*) true ;; *) false ;; esac \
    && ok "a walker that exited non-zero is named with its exit code, not as a deadline" || bad "backoff" "rc ${_sp_rc}; out: ${_sp_out}"
  _sp_log="$_sp_xlog"
  sp -- --namespace memex-cloud --execute
  [ "$_sp_rc" -eq 0 ] && [ "$(printf '%s' "$_sp_manifest" | jq -r '.spec.template.spec.volumes[0].persistentVolumeClaim.readOnly, (.spec.template.spec.containers[0].env[] | select(.name == "MW_MODE") | .value)' | tr '\n' ' ')" = "false execute " ] \
    && [ "$(printf '%s' "$_sp_json" | jq -r '.deleted.count, .deleted.byClass["cache-tmp"], .deleted.byClass["misplaced-dump"]' | tr '\n' ' ')" = "2 1 1 " ] \
    && ok "--execute (only) mounts the claim writable, and the report counts what the walker deleted" || bad "execute report" "rc ${_sp_rc}; json: ${_sp_json}"
  sp HOSTING_SP_DEPLOYMENTS="$SP_FIX/deployments-emptydir.json" -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && [ -z "$_sp_manifest" ] && case "$_sp_out" in *"emptyDir dies with the pod"*) true ;; *) false ;; esac \
    && ok "a /data on an emptyDir is refused by name" || bad "emptyDir refused" "rc ${_sp_rc}; out: ${_sp_out}"
  sp HOSTING_SP_DEPLOYMENTS="$SP_FIX/deployments-subpath.json" -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && [ -z "$_sp_manifest" ] && case "$_sp_out" in *"sub-path"*) true ;; *) false ;; esac \
    && ok "a /data mounted from a sub-path of a shared claim is refused — never guess what else shares it" || bad "subpath refused" "rc ${_sp_rc}; out: ${_sp_out}"
  sp HOSTING_SP_FORBID=1 -- --namespace memex-cloud
  [ "$_sp_rc" -ne 0 ] && case "$_sp_out" in *"REFUSED, not absent"*) true ;; *) false ;; esac \
    && ok "a Forbidden Deployments read is REFUSED, never 'no portal'" || bad "forbidden read" "rc ${_sp_rc}; out: ${_sp_out}"
  sp HOSTING_DRY_RUN=true -- --namespace memex-cloud
  [ "$_sp_rc" -eq 0 ] && [ -z "$_sp_calls" ] && case "$_sp_out" in *"::hosting:: storage_report=dry-run"*) true ;; *) false ;; esac \
    && ok "a dry run narrates and touches nothing" || bad "dry run" "rc ${_sp_rc}; calls: ${_sp_calls}; out: ${_sp_out}"
  refuses_hard "storage prune refuses a minimum age below the contract's 30 days" "never lets it below 30" env HOSTING_STORAGE_MIN_AGE_DAYS=7 hosting-storage-prune --namespace n
  refuses_hard "storage prune refuses a claim that is not a plain name" "not a plain name" hosting-storage-prune --namespace n --claim 'c;id'
  refuses_hard "storage prune refuses an unknown argument" "unknown argument" hosting-storage-prune --namespace n --delete-bundles
  refuses_hard "storage prune refuses a value flag with no value (never loops)" "needs a value" hosting-storage-prune --namespace
  rm -rf "$_sp_root" "$_sp_root2" "$_sp_empty" "$_sp_xlog"
elif [ -n "${CI:-}" ]; then
  bad "the storage walker is tested" "this CI runner lacks GNU stat -c / touch -d / find / cksum / comm — the suite's runner must carry them"
else
  echo "  note  storage walker not run here (needs GNU stat/touch); CI runs it"
fi
unset _sp_out _sp_rc _sp_calls _sp_manifest _sp_json _sp_log

# ── hosting-chart-drift: the Chart Drift comparison inside the governed Audit (Memex#647) ────────
# The comparison itself (check-chart-drift.sh + chart-drift-*.py) is tested by chart-gate.yml. What is
# THIS command's own and asserted here: the inputs it resolves from the estate checkout, that it
# compares IN-CLUSTER (never the aks-invoke transport it retires), and the verdict contract — drift is
# a finding (exit 0, verdict=drift), a comparison that never happened is red with NO verdict line.
# The drift scripts are replaced by stubs through HOSTING_DRIFT_SCRIPTS, built here so nothing new
# has to be tracked executable.
echo
echo "── hosting-chart-drift: chart vs cluster, inside the Audit ──────"
_cd="$(mktemp -d)"
mkdir -p "$_cd/scripts" "$_cd/chart" "$_cd/estate/deployments/aks/memex" "$_cd/estate/mesh/Deployments"
printf 'replicas: {}\n' > "$_cd/chart/values.yaml"
printf 'config: {}\n' > "$_cd/estate/deployments/aks/memex/values.memex.public.yaml"
cat > "$_cd/scripts/chart-drift-record.py" <<'PYEOF'
import os, sys
out = sys.argv[sys.argv.index("--out") + 1]
open(os.environ["CD_STUB_RECORD_ARGS"], "w").write(" ".join(sys.argv[1:]))
if os.environ.get("CD_STUB_RECORD") == "none":
    print("::error::no Deployment record owns memex/memex")
    sys.exit(1)
open(out, "w").write("{}")
PYEOF
# The shared kind rule must be present for the directory to count as the drift scripts (the stub
# check-chart-drift.sh below never sources it; the real one does).
printf 'kind_not_served() { return 1; }\n' > "$_cd/scripts/kind-not-served.sh"
cat > "$_cd/scripts/check-chart-drift.sh" <<'SHEOF'
printf '%s\n' "$*" > "$CD_STUB_ARGS"
case "$CD_STUB_MODE" in
  clean) echo "No drift: 41 fields compared, the cluster matches the rendered chart."; exit 0 ;;
  drift) echo "::error::SHADOWS      inline env Foo__Bar"; echo; echo "3 divergence(s) across 41 compared fields: 1 SHADOWS, 2 DIFFERS"; exit 1 ;;
  unreadable) echo "::error::could not read configmap/memex-portal-config from namespace 'memex' via --via kubectl. This is a FAILURE, not an absence of drift."; exit 1 ;;
esac
SHEOF
_cd_run() { # _cd_run <mode> [extra env...] -- [extra args...]
  local mode="$1"; shift
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  _cd_out="$(cd "$_cd/estate" && env ${envs[@]+"${envs[@]}"} HOSTING_DRIFT_SCRIPTS="$_cd/scripts" HOSTING_CHART="$_cd/chart" \
    CD_STUB_MODE="$mode" CD_STUB_ARGS="$_cd/args" CD_STUB_RECORD_ARGS="$_cd/record-args" hosting-chart-drift --cluster aks-example --namespace memex --release memex "$@" 2>&1)"; _cd_rc=$?
}
: > "$_cd/args"
_cd_run clean
[ "$_cd_rc" -eq 0 ] && case "$_cd_out" in *"::hosting:: chart_drift_verdict=clean"*"::hosting:: chart_drift_divergences=0"*"::hosting:: chart_drift_compared=41"*) true ;; *) false ;; esac \
  && ok "a clean comparison reports verdict=clean with the compared count" || bad "clean comparison" "rc ${_cd_rc}; out: ${_cd_out}"
case "$(cat "$_cd/args")" in
  *"--via kubectl"*"-f $_cd/chart/values.yaml -f ./deployments/aks/memex/values.memex.public.yaml"*) ok "legacy (no --values): it compares in-cluster against the chart + the estate's committed overlay" ;;
  *) bad "it compares in-cluster against the chart + the estate's committed overlay" "args: $(cat "$_cd/args")" ;; esac
case "$(cat "$_cd/args")" in *aks-invoke*) bad "it never uses the aks-invoke transport" "args: $(cat "$_cd/args")" ;;
  *) ok "it never uses the aks-invoke transport (the cluster-admin path it retires)" ;; esac
case "$_cd_out" in *"::hosting:: chart_drift_render=overlay"*"LEGACY"*|*"LEGACY"*"::hosting:: chart_drift_render=overlay"*) ok "the legacy overlay comparison says it is the overlay, not what a deploy installs" ;;
  *) bad "the legacy overlay comparison names itself" "out: ${_cd_out}" ;; esac

# ── RECORD MODE: the desired side is what hosting-deploy installs (MeshWeaver#5844) ────────────────
# 🚨 The shape this pins, measured on four instances: the overlay comparison reported AZURE_CLIENT_ID
# (pearl, build) and PluginCatalog__InstanceId/HomeUrl (memex, memex-cloud) as PENDING DELETIONS,
# although every deploy installs them — the first through hosting-deploy's own `--set
# selfUpdate.azureClientId`, the others through the record's render, neither of which the overlay
# render saw. So: with --values/--database the drift scripts get the RECORD's render (never the
# overlay) and EXACTLY the --set flags hosting-deploy hands helm for the same inputs. The parity is
# asserted against hosting-deploy itself, run through its own stubs — not against a copied list,
# which would agree with itself and with nothing else.
_cdr_fix="$(mktemp -d)"; cp -R "$DP_FIXTURES/." "$_cdr_fix/"; _cdr_log="$_cdr_fix/calls.log"; : > "$_cdr_log"
mkdir -p "$_cdr_fix/identity"; printf '11111111-2222-3333-4444-555555555555\n' > "$_cdr_fix/identity/example-portal-mi"
printf '%s' "cr.example.test/memex-control:3.0.0-ci.10043" > "$_cdr_fix/running-image"
_cdr_vals="$_cd/estate/hosting-values.yaml"
printf '# GENERATED from the Hosting/Deployment record by HelmValues\nreplicas:\n  portal: 2\npluginCatalog:\n  instanceId: "memex"\n' > "$_cdr_vals"
_cdr_env=( PATH="$DP_STUBS:$PATH" HOSTING_DEPLOY_FIXTURE="$_cdr_fix" HOSTING_DEPLOY_STUB_LOG="$_cdr_log"
           AZ_PORTAL_IDENTITY=example-portal-mi AZ_RESOURCE_GROUP=memex-aks-rg )
_cd_run clean "${_cdr_env[@]}" -- --database memex --values "$_cdr_vals"
_cdr_args="$(cat "$_cd/args")"
if [ "$_cd_rc" -eq 0 ] && case "$_cd_out" in *"::hosting:: chart_drift_render=record"*"::hosting:: chart_drift_verdict=clean"*) true ;; *) false ;; esac; then
  ok "record mode reports chart_drift_render=record and its verdict"
else bad "record mode reports chart_drift_render=record" "rc ${_cd_rc}; out: ${_cd_out}"; fi
case "$_cdr_args" in
  *"-f $_cd/chart/values.yaml -f $_cdr_vals "*) case "$_cdr_args" in *values.memex.public.yaml*) bad "record mode never reads the overlay" "args: ${_cdr_args}" ;;
                                                   *) ok "record mode renders the chart + the RECORD's render, and never the committed overlay" ;; esac ;;
  *) bad "record mode renders the chart + the record's render" "args: ${_cdr_args}" ;; esac
case "$_cdr_args" in *"--set selfUpdate.azureClientId=11111111-2222-3333-4444-555555555555"*) ok "record mode carries the deploy's own selfUpdate.azureClientId — AZURE_CLIENT_ID is no longer a false PENDING DELETION" ;;
  *) bad "record mode carries the deploy's selfUpdate.azureClientId" "args: ${_cdr_args}" ;; esac
# The parity: hosting-deploy, same namespace/database/values, no --image (a Reconcile keeps the image).
: > "$_cdr_log"
(cd "$_cd/estate" && env "${_cdr_env[@]}" HOSTING_CHART=/tmp hosting-deploy --namespace memex --release memex --database memex --values "$_cdr_vals" >/dev/null 2>&1); _cdr_drc=$?
_cdr_up="$(grep '^helm upgrade' "$_cdr_log" | head -1)"
_cdr_sets_deploy="$(grep_in "$_cdr_up" -oE -- '--set [^ ]+' | sort)"
_cdr_sets_drift="$(grep_in "$_cdr_args" -oE -- '--set [^ ]+' | sort)"
if [ "$_cdr_drc" -eq 0 ] && [ -n "$_cdr_sets_deploy" ] && [ "$_cdr_sets_deploy" = "$_cdr_sets_drift" ]; then
  ok "the Audit's --set flags are EXACTLY hosting-deploy's for the same record ($(printf '%s\n' "$_cdr_sets_drift" | wc -l | tr -d ' ') flags, one shared composition)"
else
  bad "the Audit's --set flags equal hosting-deploy's" "deploy rc ${_cdr_drc}; deploy: ${_cdr_sets_deploy:-<none>} | drift: ${_cdr_sets_drift:-<none>}"
fi
# NEGATIVE CONTROL for the parity: a different identity changes both sides — and the drift side by name.
printf '99999999-2222-3333-4444-555555555555\n' > "$_cdr_fix/identity/example-portal-mi"
_cd_run clean "${_cdr_env[@]}" -- --database memex --values "$_cdr_vals"
case "$(cat "$_cd/args")" in *"selfUpdate.azureClientId=99999999-"*) ok "the client id the Audit renders is READ (a changed identity changes it), never a constant" ;;
  *) bad "the Audit reads the client id" "args: $(cat "$_cd/args")" ;; esac
printf 'replicas: {}\n' > "$_cd/estate/not-a-render.yaml"
_cd_run clean "${_cdr_env[@]}" -- --database memex --values "$_cd/estate/not-a-render.yaml"
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"chart_drift_verdict"*) false ;; *"HelmValues header"*) true ;; *) false ;; esac \
  && ok "a values file that is not the record's render is refused, never compared" || bad "non-render values refused" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean "${_cdr_env[@]}" -- --database memex
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"--database was given without --values"*) true ;; *) false ;; esac \
  && ok "--database without --values is refused — never a silent fall-back to the overlay" || bad "--database alone refused" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean "${_cdr_env[@]}" -- --values "$_cdr_vals"
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"missing required flag --database"*) true ;; *) false ;; esac \
  && ok "--values without --database is refused" || bad "--values alone refused" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean "${_cdr_env[@]}" -- --database memex --values "$_cdr_vals" --overlay "$_cd/estate/deployments/aks/memex/values.memex.public.yaml"
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"two different desired sides"*) true ;; *) false ;; esac \
  && ok "--values with --overlay is refused (one desired side)" || bad "--values with --overlay refused" "rc ${_cd_rc}; out: ${_cd_out}"
rm -rf "$_cdr_fix"; unset _cdr_fix _cdr_log _cdr_vals _cdr_env _cdr_args _cdr_up _cdr_drc _cdr_sets_deploy _cdr_sets_drift
_cd_run drift
[ "$_cd_rc" -eq 0 ] && case "$_cd_out" in *"::hosting:: chart_drift_verdict=drift"*"::hosting:: chart_drift_divergences=3"*"::hosting:: chart_drift_compared=41"*) true ;; *) false ;; esac \
  && ok "drift is a FINDING: exit 0, verdict=drift, divergences counted" || bad "drift is a finding" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run unreadable
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"chart_drift_verdict"*) false ;; *"produced no verdict"*) true ;; *) false ;; esac \
  && ok "an unreadable cluster is RED with no verdict line — never 'no drift'" || bad "unreadable cluster" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean CD_STUB_RECORD=none
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"chart_drift_verdict"*) false ;; *"no single Deployment record owns"*) true ;; *) false ;; esac \
  && ok "no owning record is RED, never compared" || bad "no owning record" "rc ${_cd_rc}; out: ${_cd_out}"
# MeshWeaver.Deploy#144: the record that owns the release is the one RUNNING on the audited cluster, so
# the audited cluster reaches the record script — and without it nothing is decided.
case "$(cat "$_cd/record-args" 2>/dev/null)" in *"--cluster aks-example"*"--namespace memex --release memex"*) ok "the audited cluster reaches the record script (only records running on it can own the release)" ;;
  *) bad "the audited cluster reaches the record script" "record args: $(cat "$_cd/record-args" 2>/dev/null)" ;; esac
_cd_run clean HOSTING_DRY_RUN=true
[ "$_cd_rc" -eq 0 ] && case "$_cd_out" in *"::hosting:: chart_drift_verdict=clean"*) true ;; *) false ;; esac \
  && ok "a dry run compares for real (read-only)" || bad "dry run" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean -- --overlay "$_cd/estate/nope.yaml"
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"committed overlay"*) true ;; *) false ;; esac \
  && ok "a missing overlay is refused by name (a defaults render is not a measurement)" || bad "missing overlay" "rc ${_cd_rc}; out: ${_cd_out}"
_cd_run clean -- --records "$_cd/estate/nope"
[ "$_cd_rc" -ne 0 ] && case "$_cd_out" in *"Deployment records folder"*) true ;; *) false ;; esac \
  && ok "a missing records folder is refused by name" || bad "missing records" "rc ${_cd_rc}; out: ${_cd_out}"
refuses_hard "chart drift needs --cluster (no input naming the audited cluster is RED)" "missing required flag --cluster" \
  hosting-chart-drift --namespace n --release r
refuses "chart drift needs --namespace" "missing required flag --namespace" hosting-chart-drift --cluster c --release r
refuses "chart drift needs --release"   "missing required flag --release"   hosting-chart-drift --cluster c --namespace n
refuses "chart drift rejects unknown flags" "unknown argument" hosting-chart-drift --cluster c --namespace n --release r --via aks-invoke
refuses_hard "chart drift namespace with a metacharacter" "is not a plain name" \
  hosting-chart-drift --cluster c --namespace 'n; kubectl delete ns --all' --release r
refuses_hard "chart drift cluster with a metacharacter" "is not a plain name" \
  hosting-chart-drift --cluster 'c; kubectl delete ns --all' --namespace n --release r
rm -rf "$_cd"; unset _cd _cd_out _cd_rc

echo
echo "── hosting-registry-maintenance: the blob collect inside a read-only window, read-write restored on every exit ──"
# MeshWeaver.Plugins#4370 slice 3 (the owner's decision 1A; deploy/aks/REGISTRY-MAINTENANCE.md). The stubs keep a
# two-pod registry whose side follows the last apply; what is asserted is the ORDER of the script's writes, that the
# collect starts only once every pod is read-only, and that every exit path after the first write restores read-write.
RM_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/registry-maintenance" && pwd)"
RM_CHART="$(mktemp -d)"
_rm_run() {  # _rm_run [ENV=…] -- <args…>   → _rm_out, _rm_rc, _rm_helm (non-dry-run upgrades only), _rm_kube
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  _rm_st="$(mktemp -d)"
  _rm_out="$(env PATH="$RM_STUBS:$PATH" HOSTING_RM_STATE="$_rm_st" HOSTING_CHART="$RM_CHART" \
    HOSTING_REGISTRY_SETTLE_WAIT=0 HOSTING_REGISTRY_SETTLE_INTERVAL=0 HOSTING_REGISTRY_GC_INTERVAL=0 \
    "${envs[@]}" hosting-registry-maintenance "$@" 2>&1)"; _rm_rc=$?
  _rm_helm="$(grep '^upgrade ' "$_rm_st/helm.log" 2>/dev/null | grep -v -- '--dry-run=server' | sed -E 's/.*readOnly=([a-z]+).*garbageCollect=([^ ]*).*/ro=\1 gc=\2/' | tr '\n' ';')"
  _rm_kube="$(cat "$_rm_st/kubectl.log" 2>/dev/null)"
  _rm_mode="$(cat "$_rm_st/mode" 2>/dev/null)"
  rm -rf "$_rm_st"
}
_rm_last() { printf '%s\n' "$_rm_out" | sed -n 's/^::hosting:: registry_window=//p' | tail -1; }
RM_ARGS=(--namespace memex-registry-host --release memex --run 20261110101500)
if command -v jq >/dev/null 2>&1 && python3 -c 'import yaml' >/dev/null 2>&1; then
  _rm_run -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -eq 0 ] && [ "$(_rm_last)" = closed ] \
    && ok "window: a clean run ends registry_window=closed, exit 0" || bad "window clean run" "rc ${_rm_rc}; out: ${_rm_out}"
  [ "$_rm_helm" = "ro=true gc=;ro=true gc=20261110101500;ro=false gc=;" ] \
    && ok "window: the writes are read-only, then the collect inside it, then read-write — in that order and no others" \
    || bad "window write order" "upgrades: ${_rm_helm}"
  case "$_rm_out" in *"registry_window=read-only"*"registry_gc=complete"*"registry_gc_summary=41 blobs marked, 7 blobs and 0 manifests eligible for deletion"*"registry_window=read-write"*"registry_window=closed"*) ok "window: read-only verified, collect complete with distribution's own summary, read-write verified, closed" ;;
    *) bad "window facts" "out: ${_rm_out}" ;; esac
  case "$_rm_out" in *"registry_gc_summary=blob eligible"*) bad "the summary is the closing line, never a per-blob line" "out: ${_rm_out}" ;; *) ok "the summary is the closing line, never a per-blob line" ;; esac
  [ "$_rm_mode" = read-write ] && ok "window: the registry is read-write at the end" || bad "window end state" "mode ${_rm_mode}"
  case "$_rm_kube" in *"get job memex-registry-gc-20261110101500"*"delete jobs -l app.kubernetes.io/component=memex-registry-gc,app.kubernetes.io/instance=memex --ignore-not-found --cascade=foreground --wait=true"*) ok "window: the collect Job is followed, then deleted in the foreground before read-write" ;;
    *) bad "collect followed then stopped" "kubectl: ${_rm_kube}" ;; esac
  case "$_rm_out" in *"--delete-untagged"*) bad "never --delete-untagged" "out: ${_rm_out}" ;; *) ok "never --delete-untagged" ;; esac

  # The collect waits for EVERY pod: one registry pod still on the read-write configuration stops the window before
  # the collect is rendered — and the registry is restored.
  _rm_run HOSTING_RM_LAG=1 -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ "$(_rm_last)" = restored ] \
    && ok "a pod left read-write: the window is RED and read-write is restored" || bad "lagging pod" "rc ${_rm_rc}; out: ${_rm_out}"
  case "$_rm_helm" in *"gc=2026"*) bad "a pod left read-write: the collect is never rendered" "upgrades: ${_rm_helm}" ;; *) ok "a pod left read-write: the collect is never rendered" ;; esac
  case "$_rm_kube" in *"get job "*) bad "a pod left read-write: no collect Job is followed" "kubectl: ${_rm_kube}" ;; *) ok "a pod left read-write: no collect Job is followed" ;; esac
  case "$_rm_out" in *"memex-registry-b is not read-only"*|*"memex-registry-b was started from another configuration"*) ok "…naming the pod that is not read-only" ;; *) bad "names the pod" "out: ${_rm_out}" ;; esac

  # A collect that FAILS: the window is RED, the restore stops the Job and applies read-write.
  _rm_run HOSTING_RM_GC=failed -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ "$(_rm_last)" = restored ] && [ "$_rm_mode" = read-write ] \
    && ok "a failed collect: RED, and read-write restored" || bad "failed collect" "rc ${_rm_rc}; mode ${_rm_mode}; out: ${_rm_out}"
  case "$_rm_out" in *"registry_gc=complete"*|*"registry_window=closed"*) bad "a failed collect never reads complete or closed" "out: ${_rm_out}" ;; *) ok "a failed collect never reads complete or closed" ;; esac
  case "$_rm_helm" in *"ro=false gc=;") ok "a failed collect: the LAST write is read-write" ;; *) bad "restore is the last write" "upgrades: ${_rm_helm}" ;; esac

  # A collect that completes with no summary: its outcome is not claimed from silence — RED, restored.
  _rm_run HOSTING_RM_NO_SUMMARY=1 -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ "$(_rm_last)" = restored ] \
    && case "$_rm_out" in *"printed no summary"*) true ;; *) false ;; esac \
    && ok "a collect with no summary: RED, restored, never claimed from silence" || bad "no summary" "rc ${_rm_rc}; out: ${_rm_out}"

  # The restore never applies read-write while a collect pod may still run.
  _rm_run HOSTING_RM_GC=failed HOSTING_RM_GC_STUCK=1 -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ "$(_rm_last)" = restore_failed ] && [ "$_rm_mode" = read-only ] \
    && ok "a collect pod still present: read-write is NOT applied and the window says restore_failed" \
    || bad "stuck collect pod" "rc ${_rm_rc}; mode ${_rm_mode}; out: ${_rm_out}"

  # The window is applied over the release's own values; a chart that moved since would ride along. Refused before
  # the first write — and then there is nothing to restore.
  _rm_run HOSTING_RM_DRIFT=1 -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ -z "$_rm_helm" ] && [ "$(_rm_last)" = unchanged ] \
    && case "$_rm_out" in *"Deployment//memex-portal-deployment would CHANGE"*) true ;; *) false ;; esac \
    && ok "a chart that would change the portal: refused before any write, naming it; registry_window=unchanged" \
    || bad "drift refused" "rc ${_rm_rc}; upgrades: ${_rm_helm}; out: ${_rm_out}"

  # …and the restore holds to the same guard: a drifting read-write apply after the collect leaves it read-only, RED.
  _rm_run HOSTING_RM_DRIFT_RW=1 -- window "${RM_ARGS[@]}"
  [ "$_rm_rc" -ne 0 ] && [ "$(_rm_last)" = restore_failed ] \
    && ok "a read-write apply that would change more than the window: restore_failed, never a silent portal change" \
    || bad "restore drift" "rc ${_rm_rc}; out: ${_rm_out}"

  # restore on its own: stop every collect, then read-write, verified.
  _rm_run -- restore --namespace memex-registry-host --release memex
  [ "$_rm_rc" -eq 0 ] && [ "$(_rm_last)" = restored ] && [ "$_rm_helm" = "ro=false gc=;" ] \
    && case "$_rm_kube" in "delete jobs -l app.kubernetes.io/component=memex-registry-gc"*|*$'\n'"-n memex-registry-host delete jobs -l"*|"-n memex-registry-host delete jobs -l"*) true ;; *) false ;; esac \
    && ok "restore: every collect stopped first, then ONE read-write write, verified" || bad "restore" "rc ${_rm_rc}; upgrades: ${_rm_helm}; kubectl: ${_rm_kube}; out: ${_rm_out}"
else
  bad "hosting-registry-maintenance tests need jq and python3 with PyYAML" "missing"
fi
refuses_hard "registry maintenance: window or restore" "is 'window' or 'restore'" hosting-registry-maintenance collect --namespace a --release b
refuses_hard "registry maintenance: window needs --run" "window needs --run" env HOSTING_CHART="$RM_CHART" hosting-registry-maintenance window --namespace a --release b
refuses_hard "registry maintenance: restore takes no --run" "restore takes no --run" env HOSTING_CHART="$RM_CHART" hosting-registry-maintenance restore --namespace a --release b --run x
refuses_hard "registry maintenance: a namespace with a metacharacter" "is not a Kubernetes name" hosting-registry-maintenance window --namespace 'a; kubectl delete ns --all' --release b --run x
refuses_hard "registry maintenance: a run id with a metacharacter" "is not a run id" env HOSTING_CHART="$RM_CHART" hosting-registry-maintenance window --namespace a --release b --run 'x;y'
rm -rf "$RM_CHART"
unset _rm_out _rm_rc _rm_helm _rm_kube _rm_mode _rm_st RM_CHART

echo "── hosting-runner-reap: runners ARC reports Running whose pods exited; the remedy restarts their controller ──"
# The RunnerReap action's one step (MeshWeaver.Plugins Hosting/InstanceAction, kind RunnerReap; Memex#879).
# The fixture is the 2026-10-26 shape: runner pods Completed / with an exited runner container / gone,
# their EphemeralRunners still `Running` — next to a healthy BUSY runner and a Pending one, which are the
# negative controls: neither may ever be a suspect or a target.
RR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/runner-reap" && pwd)"
RR_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/runner-reap" && pwd)"
_rr_run() {  # _rr_run [ENV=…] -- <args…>   → _rr_out, _rr_rc, _rr_calls
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  _rr_st="$(mktemp -d)"
  _rr_out="$(env PATH="$RR_STUBS:$PATH" HOSTING_RR_FIXTURE="$RR_FIX" HOSTING_RR_STATE="$_rr_st" \
    HOSTING_RUNNER_REAP_INTERVAL=0 HOSTING_RUNNER_REAP_WAIT=0 "${envs[@]}" hosting-runner-reap "$@" 2>&1)"; _rr_rc=$?
  _rr_calls="$(cat "$_rr_st/kubectl.log" 2>/dev/null)"
  rm -rf "$_rr_st"
}
_rr_census() { printf '%s\n' "$_rr_out" | sed -n 's/^::hosting:: runner_census=//p' | tail -1; }
if command -v jq >/dev/null 2>&1; then
  _rr_run -- --namespace arc-runners
  _rr_c="$(_rr_census)"
  [ "$_rr_rc" -eq 0 ] && [ -n "$_rr_c" ] && ok "the report prints one runner_census fact" || bad "report emits a census" "rc ${_rr_rc}; out: ${_rr_out}"
  [ "$(jq -r '[.suspects[].name] | join(",")' <<<"$_rr_c")" = "aks-silos-x-runner-gone,aks-silos-x-runner-stuck1,aks-silos-x-runner-stuck2" ] \
    && ok "suspects = Running runners whose pod Completed, whose runner container exited, or whose pod is gone" \
    || bad "suspects" "census: ${_rr_c}"
  case ",$(jq -r '[.suspects[].name] | join(",")' <<<"$_rr_c")," in *",aks-silos-x-runner-busy,"*|*",aks-silos-x-runner-pending,"*)
    bad "negative control: a busy runner with a running pod, and a Pending runner, are never suspects" "census: ${_rr_c}" ;;
    *) ok "negative control: a busy runner with a running pod, and a Pending runner, are never suspects" ;; esac
  [ "$(jq -r '"\(.total) \(.running) \(.busy) \(.podsRunning)"' <<<"$_rr_c")" = "5 4 2 2" ] \
    && ok "the census counts total / Running / busy (any job marker) / running pods" || bad "census counts" "census: ${_rr_c}"
  [ "$(jq -r '.suspects[] | select(.name=="aks-silos-x-runner-stuck1") | "\(.pod) \(.finishedAt) \(.busy)"' <<<"$_rr_c")" = "Succeeded 2026-10-26T21:24:16Z true" ] \
    && ok "a suspect carries its pod state, when it finished, and its job marker" || bad "suspect fields" "census: ${_rr_c}"
  [ "$(jq -r '.controller' <<<"$_rr_c")" = "arc-systems/arc-gha-rs-controller" ] \
    && ok "the controller is the ONE whose args watch this namespace" || bad "controller" "census: ${_rr_c}"
  case "$_rr_calls" in *"rollout"*) bad "a report restarts nothing" "calls: ${_rr_calls}" ;; *) ok "a report restarts nothing" ;; esac

  _rr_run -- --namespace arc-runners --execute --runner aks-silos-x-runner-stuck1 --runner aks-silos-x-runner-busy
  [ "$_rr_rc" -eq 0 ] && case "$_rr_out" in *"::hosting:: runner_reap_targets=1"*"::hosting:: runner_controller=arc-systems/arc-gha-rs-controller"*"::hosting:: runner_reaped=1"*) true ;; *) false ;; esac \
    && ok "execute: the named runner still stuck is the one target; the busy one named beside it is not; the controller is restarted and the reap read back" \
    || bad "execute reaps" "rc ${_rr_rc}; out: ${_rr_out}"
  case "$_rr_calls" in *"-n arc-systems rollout restart deployment/arc-gha-rs-controller"*) ok "…by restarting exactly that controller" ;;
    *) bad "restart target" "calls: ${_rr_calls}" ;; esac
  case "$_rr_calls" in *"delete"*) bad "execute never deletes an EphemeralRunner or a pod" "calls: ${_rr_calls}" ;; *) ok "execute never deletes an EphemeralRunner or a pod" ;; esac

  _rr_run -- --namespace arc-runners --execute --runner aks-silos-x-runner-busy
  [ "$_rr_rc" -eq 0 ] && case "$_rr_out" in *"::hosting:: runner_reap_targets=0"*"::hosting:: runner_reaped=0"*) true ;; *) false ;; esac \
    && case "$_rr_calls" in *"rollout"*) false ;; *) true ;; esac \
    && ok "negative control: execute naming only a healthy busy runner restarts NOTHING" || bad "healthy-only execute" "rc ${_rr_rc}; calls: ${_rr_calls}"

  # A reap now runs UNATTENDED when the stuck-runner detector filed it (policy runner-reap-unattended), so the re-check
  # at execute time is the one guard between a census and a restart. NEGATIVE CONTROL: the runners the census named
  # were stuck then, but the controller has caught up by the time the reap executes (the fixture's "after" listings
  # served from the start) — the reap restarts NOTHING and says so.
  _st_fix="$(mktemp -d)"; cp "$RR_FIX"/controllers.json "$_st_fix"/
  cp "$RR_FIX"/ers-after.json "$_st_fix"/ers.json; cp "$RR_FIX"/pods-after.json "$_st_fix"/pods.json
  _rr_run HOSTING_RR_FIXTURE="$_st_fix" -- --namespace arc-runners --execute --runner aks-silos-x-runner-stuck1 --runner aks-silos-x-runner-stuck2 --runner aks-silos-x-runner-gone
  [ "$_rr_rc" -eq 0 ] && case "$_rr_out" in *"::hosting:: runner_reap_targets=0"*"the controller caught up; nothing restarted"*"::hosting:: runner_reaped=0"*) true ;; *) false ;; esac \
    && case "$_rr_calls" in *"rollout"*) false ;; *) true ;; esac \
    && ok "negative control: runners stuck at the census but no longer stuck when the reap executes — NOTHING is restarted" \
    || bad "caught-up execute" "rc ${_rr_rc}; out: ${_rr_out}; calls: ${_rr_calls}"
  rm -rf "$_st_fix"

  _st_fix="$(mktemp -d)"; cp "$RR_FIX"/controllers.json "$RR_FIX"/ers.json "$RR_FIX"/pods.json "$_st_fix"/
  cp "$RR_FIX"/ers.json "$_st_fix"/ers-after.json
  _rr_run HOSTING_RR_FIXTURE="$_st_fix" -- --namespace arc-runners --execute --runner aks-silos-x-runner-stuck1
  [ "$_rr_rc" -ne 0 ] && case "$_rr_out" in *"::hosting:: runner_reaped=0"*"still read Running with an exited pod: aks-silos-x-runner-stuck1"*) true ;; *) false ;; esac \
    && ok "a restart that does not reap is RED, naming the runner still stuck" || bad "unreaped after restart" "rc ${_rr_rc}; out: ${_rr_out}"
  rm -rf "$_st_fix"

  _st_fix="$(mktemp -d)"; cp "$RR_FIX"/ers.json "$RR_FIX"/pods.json "$_st_fix"/
  jq '.items += [.items[0]]' "$RR_FIX/controllers.json" > "$_st_fix/controllers.json"
  _rr_run HOSTING_RR_FIXTURE="$_st_fix" -- --namespace arc-runners --execute --runner aks-silos-x-runner-stuck1
  [ "$_rr_rc" -ne 0 ] && case "$_rr_out" in *"refusing to restart a guess"*) true ;; *) false ;; esac \
    && case "$_rr_calls" in *"rollout"*) false ;; *) true ;; esac \
    && ok "two controllers watching the namespace: execute refuses, restarts nothing" || bad "ambiguous controller" "rc ${_rr_rc}; out: ${_rr_out}"
  rm -rf "$_st_fix"

  _rr_run HOSTING_RR_FORBID=1 -- --namespace arc-runners
  [ "$_rr_rc" -ne 0 ] && case "$_rr_out" in *"runner_census="*) false ;; *"never an idle or a healthy one"*) true ;; *) false ;; esac \
    && ok "an unreadable census is RED with no census line — never a healthy one" || bad "forbidden census" "rc ${_rr_rc}; out: ${_rr_out}"
  unset _rr_c
else
  bad "hosting-runner-reap tests need jq" "jq is not installed"
fi
refuses_hard "runner reap needs --namespace" "--namespace is required" hosting-runner-reap
refuses_hard "runner reap: --execute names its runners" "names the runners it reaps" hosting-runner-reap --namespace arc-runners --execute
refuses_hard "runner reap: --runner rides --execute only" "rides --execute only" hosting-runner-reap --namespace arc-runners --runner x
refuses_hard "runner reap: a namespace with a metacharacter" "is not a Kubernetes name" hosting-runner-reap --namespace 'arc; kubectl delete ns --all'
refuses_hard "runner reap: a runner name with a metacharacter" "is not a Kubernetes name" hosting-runner-reap --namespace arc-runners --execute --runner 'x;y'
unset _rr_out _rr_rc _rr_calls _rr_st _st_fix

echo "── hosting-failed-pods: only a Failed pod of a superseded ReplicaSet, named and unchanged, is ever removed ──"
# The RemoveFailedPods action's verb (MeshWeaver.Plugins#8800). The fixture holds two removable pods beside one pod
# for every reason to keep one: running, succeeded, current generation, a roll in progress, a Deployment whose
# controller lags, a Job's pod, a bare pod, one already being deleted.
FP_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/failed-pods" && pwd)"
FP_FIX="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/fixtures/failed-pods" && pwd)"
_fp_uid() { printf '00000000-0000-4000-8000-%012d' "$1"; }
_fp_run() {  # _fp_run [ENV=…] -- <args…>   → _fp_out, _fp_rc, _fp_calls, _fp_body
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  local st; st="$(mktemp -d)"
  _fp_out="$(env PATH="$FP_STUBS:$PATH" HOSTING_FP_FIXTURE="$FP_FIX" HOSTING_FP_STATE="$st" \
    HOSTING_FAILED_PODS_WAIT=0 HOSTING_FAILED_PODS_INTERVAL=0 ${envs[@]+"${envs[@]}"} hosting-failed-pods "$@" 2>&1)"; _fp_rc=$?
  _fp_calls="$(cat "$st/kubectl.log" 2>/dev/null)"
  _fp_body="$(cat "$st"/delete-*.json 2>/dev/null | jq -c .)"
  rm -rf "$st"
}
_fp_no_delete() { case "$_fp_calls" in *delete*) return 1 ;; *) return 0 ;; esac; }
_fp_lost="portal-old-lost/$(_fp_uid 101)" _fp_exit="portal-old-exit/$(_fp_uid 102)"

_fp_run HOSTING_DRY_RUN=true -- check --namespace acme
_fp_named="$(sed -n 's/^::hosting:: failed_pod=//p' <<<"$_fp_out" | paste -sd, -)"
[ "$_fp_rc" -eq 0 ] && [ "$_fp_named" = "$_fp_lost,$_fp_exit" ] \
  && ok "the preview names exactly the two Failed pods of the superseded generation, by name and uid" \
  || bad "failed-pods preview" "rc ${_fp_rc}; named: ${_fp_named}; out: ${_fp_out}"
case "$_fp_out" in *"failed_pods_removable=2"*) ok "…and counts them" ;; *) bad "failed-pods count" "$_fp_out" ;; esac
case "$_fp_out" in *"NodeLost"*"Error (exit 137)"*) ok "…with why each one failed" ;; *) bad "failed-pods reasons" "$_fp_out" ;; esac
_fp_no_delete && ok "a preview removes nothing" || bad "a preview removes nothing" "$_fp_calls"
for _fp_case in "portal-new-failed/$(_fp_uid 106)|CURRENT generation" "rolling-old-failed/$(_fp_uid 107)|a roll is in progress" \
    "lagging-old-failed/$(_fp_uid 108)|has not processed yet" "job-failed/$(_fp_uid 109)|belongs to no ReplicaSet" \
    "bare-failed/$(_fp_uid 110)|belongs to no ReplicaSet" "portal-old-going/$(_fp_uid 111)|already being deleted" \
    "portal-old-running/$(_fp_uid 103)|its phase is Running, not Failed" "portal-old-done/$(_fp_uid 104)|its phase is Succeeded, not Failed" \
    "portal-new-live/$(_fp_uid 105)|its phase is Running, not Failed"; do
  _fp_run -- remove --namespace acme --pod "$_fp_lost" --pod "${_fp_case%%|*}"
  [ "$_fp_rc" -ne 0 ] && _fp_no_delete && case "$_fp_out" in *"nothing was removed: ${_fp_case%%|*}: "*"${_fp_case#*|}"*) true ;; *) false ;; esac \
    && ok "remove refuses the whole run for ${_fp_case%%/*}: ${_fp_case#*|}" \
    || bad "remove refuses ${_fp_case%%/*}" "rc ${_fp_rc}; out: ${_fp_out}; calls: ${_fp_calls}"
done

_fp_run -- remove --namespace acme --pod "$_fp_lost"
[ "$_fp_rc" -eq 0 ] && case "$_fp_out" in *"failed_pod_removed=$_fp_lost"*"failed_pods_removed=1"*) true ;; *) false ;; esac \
  && ok "remove removes the named pod and reads it back as gone" || bad "failed-pods remove" "rc ${_fp_rc}; out: ${_fp_out}"
[ "$(grep -c delete <<<"$_fp_calls")" = 1 ] && grep_in "$_fp_calls" -q '^delete --raw /api/v1/namespaces/acme/pods/portal-old-lost -f ' \
  && ok "…and only that one: the second removable pod, which nobody named, stays" || bad "failed-pods delete calls" "$_fp_calls"
[ "$(jq -r '"\(.kind) \(.preconditions.uid) \(.preconditions.resourceVersion)"' <<<"$_fp_body")" = "DeleteOptions $(_fp_uid 101) 900" ] \
  && ok "…with the uid and the resourceVersion it read as preconditions, so a changed pod is refused by the server" || bad "failed-pods preconditions" "$_fp_body"
_fp_run HOSTING_FP_CONFLICT=1 -- remove --namespace acme --pod "$_fp_lost"
[ "$_fp_rc" -ne 0 ] && case "$_fp_out" in *"failed_pods_removed="*) false ;; *"was refused for $_fp_lost"*) true ;; *) false ;; esac \
  && ok "a pod that changed since it was read is RED, never reported removed" || bad "failed-pods conflict" "rc ${_fp_rc}; out: ${_fp_out}"
_fp_run HOSTING_FP_STUCK=1 -- remove --namespace acme --pod "$_fp_lost"
[ "$_fp_rc" -ne 0 ] && case "$_fp_out" in *"failed_pod_removed="*) false ;; *"is still listed"*) true ;; *) false ;; esac \
  && ok "a removal that is accepted and does not happen is RED" || bad "failed-pods stuck" "rc ${_fp_rc}; out: ${_fp_out}"
_fp_run HOSTING_DRY_RUN=true -- remove --namespace acme --pod "$_fp_lost"
[ "$_fp_rc" -eq 0 ] && _fp_no_delete && case "$_fp_out" in *"DRY-RUN would run: kubectl delete --raw"*) true ;; *) false ;; esac \
  && ok "a dry run narrates the removal and removes nothing" || bad "failed-pods dry run" "rc ${_fp_rc}; out: ${_fp_out}; calls: ${_fp_calls}"
_fp_run -- remove --namespace acme --pod "long-gone/$(_fp_uid 999)"
[ "$_fp_rc" -eq 0 ] && _fp_no_delete && case "$_fp_out" in *"gone      long-gone/"*"failed_pods_removed=0"*) true ;; *) false ;; esac \
  && ok "a named pod that is already gone is said, not an error" || bad "failed-pods already gone" "rc ${_fp_rc}; out: ${_fp_out}"
_fp_run -- remove --namespace acme --pod "portal-old-lost/$(_fp_uid 105)"
[ "$_fp_rc" -ne 0 ] && _fp_no_delete && ok "a removable pod's name with a running pod's uid removes nothing" || bad "failed-pods name/uid mismatch" "rc ${_fp_rc}; out: ${_fp_out}"
for _fp_res in pods replicasets deployments; do
  _fp_run "HOSTING_FP_FORBID=$_fp_res" -- check --namespace acme
  [ "$_fp_rc" -ne 0 ] && case "$_fp_out" in *"::hosting:: failed_pod"*) false ;; *"could not read the $_fp_res of acme"*) true ;; *) false ;; esac \
    && ok "unreadable $_fp_res are RED, never 'no failed pod'" || bad "failed-pods unreadable $_fp_res" "rc ${_fp_rc}; out: ${_fp_out}"
done
refuses_hard "failed pods: needs a mode" "check or remove" hosting-failed-pods --namespace acme
refuses_hard "failed pods: needs --namespace" "missing required flag --namespace" hosting-failed-pods check
refuses_hard "failed pods: remove names its pods" "names the pods it removes" hosting-failed-pods remove --namespace acme
refuses_hard "failed pods: a pod without its uid" "is not <name>/<uid>" hosting-failed-pods remove --namespace acme --pod portal-old-lost
refuses_hard "failed pods: a pod with a metacharacter" "is not <name>/<uid>" hosting-failed-pods remove --namespace acme --pod "x;y/$(_fp_uid 1)"
refuses_hard "failed pods: a namespace with a metacharacter" "is not a Kubernetes name" hosting-failed-pods check --namespace 'a;b'
unset _fp_out _fp_rc _fp_calls _fp_body _fp_named _fp_case _fp_res _fp_lost _fp_exit

echo "── hosting-tailnet-key: a single-use, tagged Headscale key straight into the vault, never shown ──"
# deploy/headscale/README.md → "Keys for servers". Headscale mints a key for ANY tag (measured, 0.29.7),
# so the policy check here is the only guard; the key must never be printed or put on an argv.
TK_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/tailnet-key" && pwd)"
TK_KVS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/kv-set" && pwd)"
TK_ARGS=(--namespace control --release headscale --vault kv-example --object control-Tailnet-ObservabilityAuthKey --tags tag:observability --expiration 2h)
tk() {  # tk [env…] -- <args…>
  local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  _tk_st="$(mktemp -d)"
  _tk_out="$(env "${envs[@]}" PATH="$TK_STUBS:$TK_KVS:$PATH" HOSTING_TK_STATE="$_tk_st" HOSTING_KVS_STATE="$_tk_st" \
    hosting-tailnet-key "$@" 2>&1)"; _tk_rc=$?
  _tk_kube="$(cat "$_tk_st/kubectl.log" 2>/dev/null || true)"; _tk_az="$(cat "$_tk_st/az.log" 2>/dev/null || true)"
}
tk_done() { rm -rf "$_tk_st"; }
if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  tk -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -eq 0 ] && ok "tailnet key: a declared tag is minted and stored" || bad "tailnet key minted" "exited ${_tk_rc}: ${_tk_out}"
  case "$_tk_kube" in *"exec headscale-abc -c headscale -- headscale preauthkeys create --tags tag:observability --expiration 2h -o json"*) ok "…inside the ONE headscale pod, with exactly the requested tags and expiry" ;; *) bad "mint command" "kubectl saw: ${_tk_kube}" ;; esac
  case "$_tk_kube" in *reusable*|*ephemeral*) bad "…never --reusable / --ephemeral" "kubectl saw: ${_tk_kube}" ;; *) ok "…never --reusable / --ephemeral" ;; esac
  [ "$(cat "$_tk_st/set.control-Tailnet-ObservabilityAuthKey" 2>/dev/null)" = "hskey-auth-NEVERPRINTED-0123456789abcdef0123456789abcdef" ] \
    && ok "…the key is stored byte-for-byte (no trailing newline)" || bad "stored key" "vault got: $(cat "$_tk_st/set.control-Tailnet-ObservabilityAuthKey" 2>/dev/null)"
  case "$_tk_az" in *"--file "*"mw-source=tailnet-key"*"mw-tags=tag:observability"*"mw-key-id=7"*) ok "…through --file, tagged with metadata only (source, tags, key id)" ;; *) bad "stored through --file with tags" "az saw: ${_tk_az}" ;; esac
  case "${_tk_out}${_tk_az}" in *NEVERPRINTED*|*hskey-auth-*) bad "tailnet key: the key is never printed and never on an argv" "seen: ${_tk_out} ${_tk_az}" ;; *) ok "tailnet key: the key is never printed and never on an argv" ;; esac
  case "$_tk_out" in *"::hosting:: tailnet_key=minted"*"::hosting:: tailnet_key_id=7"*"::hosting:: tailnet_key_tags=tag:observability"*) ok "…reported by id, tags and expiry" ;; *) bad "minted facts" "said: ${_tk_out}" ;; esac
  tk_done

  # 🚨 THE GUARD: a tag the running policy does not declare is refused before anything is minted.
  tk -- "${TK_ARGS[@]/tag:observability/tag:undeclared}"
  [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"is not declared in the tagOwners"*"Nothing was minted"*) true ;; *) false ;; esac \
    && ok "tailnet key: a tag absent from tagOwners is REFUSED, naming the policy" || bad "undeclared tag refused" "rc ${_tk_rc}: ${_tk_out}"
  case "$_tk_kube" in *"preauthkeys create"*) bad "…and nothing is minted" "kubectl saw: ${_tk_kube}" ;; *) ok "…and nothing is minted" ;; esac
  [ ! -f "$_tk_st/set.control-Tailnet-ObservabilityAuthKey" ] && ok "…and nothing is written" || bad "undeclared tag writes nothing" "it wrote"
  tk_done
  # Negative control on that guard: the SAME tag, once the policy declares it, is minted — so the refusal above is the policy check.
  tk HOSTING_TK_POLICY='{"tagOwners": {"tag:undeclared": ["group:admins"]}, "acls": []}' -- "${TK_ARGS[@]/tag:observability/tag:undeclared}"
  [ "$_tk_rc" -eq 0 ] && ok "tailnet key: negative control — the same tag, declared, is minted" || bad "declared tag control" "rc ${_tk_rc}: ${_tk_out}"
  tk_done
  # A tag that appears only in a COMMENT or an ACL is not declared.
  tk HOSTING_TK_POLICY='{ // "tag:undeclared": in a comment
    "tagOwners": {"tag:observability": ["group:admins"]}, "acls": [{"action": "accept", "src": ["tag:undeclared"], "dst": ["*:*"]}] }' -- "${TK_ARGS[@]/tag:observability/tag:undeclared}"
  [ "$_tk_rc" -ne 0 ] && ok "tailnet key: a tag named only in a comment or an ACL is still undeclared" || bad "comment/ACL tag" "exited 0: ${_tk_out}"
  tk_done
  tk HOSTING_TK_POLICY='' -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"could not read tagOwners"*) true ;; *) false ;; esac \
    && ok "tailnet key: an unreadable policy is a refusal, never 'no tags to check'" || bad "empty policy" "rc ${_tk_rc}: ${_tk_out}"
  tk_done

  for answer in reusable ephemeral wrongtags nokey; do
    tk HOSTING_TK_ANSWER="$answer" -- "${TK_ARGS[@]}"
    [ "$_tk_rc" -ne 0 ] && ok "tailnet key: a ${answer} answer is refused" || bad "${answer} answer refused" "exited 0: ${_tk_out}"
    [ ! -f "$_tk_st/set.control-Tailnet-ObservabilityAuthKey" ] && ok "…and nothing is stored" || bad "${answer} answer stores nothing" "it wrote"
    case "$_tk_kube" in *"preauthkeys expire --id 7"*) ok "…and the minted key is EXPIRED in headscale" ;; *) bad "${answer}: key expired" "kubectl saw: ${_tk_kube}" ;; esac
    case "$_tk_out" in *NEVERPRINTED*|*hskey-auth-*) bad "…without printing the key" "said: ${_tk_out}" ;; *) ok "…without printing the key" ;; esac
    tk_done
  done

  tk HOSTING_KVS_SET_FAIL=control-Tailnet-ObservabilityAuthKey -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"The key was expired"*) true ;; *) false ;; esac \
    && ok "tailnet key: a vault that refuses the write fails the step" || bad "vault refusal" "rc ${_tk_rc}: ${_tk_out}"
  case "$_tk_kube" in *"preauthkeys expire --id 7"*) ok "…and expires the key nobody holds" ;; *) bad "vault refusal expires key" "kubectl saw: ${_tk_kube}" ;; esac
  tk_done

  tk HOSTING_TK_PODS="headscale-abc headscale-def" -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"2 running headscale pod(s)"*) true ;; *) false ;; esac \
    && ok "tailnet key: two running pods is a refusal (which database?)" || bad "two pods" "rc ${_tk_rc}: ${_tk_out}"
  tk_done
  tk HOSTING_TK_PODS="" -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -ne 0 ] && ok "tailnet key: no running pod is a refusal" || bad "no pod" "exited 0"
  tk_done

  tk HOSTING_DRY_RUN=true -- "${TK_ARGS[@]}"
  [ "$_tk_rc" -eq 0 ] && case "$_tk_out" in *"::hosting:: tailnet_key=dry-run"*) true ;; *) false ;; esac \
    && ok "tailnet key: a dry run checks the tags and reports, minting nothing" || bad "dry run" "rc ${_tk_rc}: ${_tk_out}"
  case "$_tk_kube" in *"preauthkeys create"*) bad "…dry run mints nothing" "kubectl saw: ${_tk_kube}" ;; *) ok "…dry run mints nothing" ;; esac
  tk_done
else
  bad "hosting-tailnet-key tests need jq and python3" "missing"
fi
refuses_hard "tailnet key: --reusable is refused" "SINGLE-USE" hosting-tailnet-key "${TK_ARGS[@]}" --reusable
refuses_hard "tailnet key: --ephemeral is refused" "SINGLE-USE" hosting-tailnet-key "${TK_ARGS[@]}" --ephemeral
refuses_hard "tailnet key: an untagged key is refused" "missing required flag --tags" hosting-tailnet-key --namespace control --release headscale --vault kv-example --object o --expiration 2h
refuses_hard "tailnet key: an expiry over 24h is refused" "must be 10m–24h" hosting-tailnet-key "${TK_ARGS[@]/2h/25h}"
refuses_hard "tailnet key: an expiry of 7d is refused" "must be <minutes>m or <hours>h" hosting-tailnet-key "${TK_ARGS[@]/2h/7d}"
refuses_hard "tailnet key: an expiry under 10m is refused" "must be 10m–24h" hosting-tailnet-key "${TK_ARGS[@]/2h/5m}"
refuses_hard "tailnet key: a tag that is not tag:<label> is refused" "is not tag:" hosting-tailnet-key "${TK_ARGS[@]/tag:observability/observability}"
refuses_hard "tailnet key: a tag with a metacharacter is refused" "is not tag:" hosting-tailnet-key "${TK_ARGS[@]/tag:observability/tag:x;id}"
refuses_hard "tailnet key: five tags are refused" "1–4 tags" hosting-tailnet-key "${TK_ARGS[@]/tag:observability/tag:a,tag:b,tag:c,tag:d,tag:e}"
refuses_hard "tailnet key: a duplicate tag is refused" "named twice" hosting-tailnet-key "${TK_ARGS[@]/tag:observability/tag:a,tag:a}"
refuses_hard "tailnet key: a namespace with a metacharacter is refused" "not a plain name" hosting-tailnet-key "${TK_ARGS[@]/control/con;trol}"
unset _tk_out _tk_rc _tk_kube _tk_az _tk_st

echo "── sealing for an enrolling Mac: tailnet key, per-machine sign-in app, vault objects — ciphertext only ──"
# Hosting/MacStudioFleet §2b (enrolment v2): each value is sealed INSIDE the job to the Mac's two throw-away
# keys (RSA-OAEP-SHA256 inside AES under an ML-KEM-768 secret) and only `::hosting:: sealed_item item=<x> fp=… b64=…` leaves. These cases DECRYPT what the
# scripts emit with the private halves and compare it byte for byte — a round trip, not a shape check — and hold that
# no plaintext reaches stdout, stderr or any argv a stub recorded.
if command -v openssl >/dev/null 2>&1; then
  SEAL_DIR="$(mktemp -d)"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$SEAL_DIR/k.pem" >/dev/null 2>&1
  SEAL_RSA="$(openssl pkey -in "$SEAL_DIR/k.pem" -pubout -outform DER 2>/dev/null | base64 | tr -d '\n')"
  # The ML-KEM half, by the python the scripts themselves use (this image's openssl has no ML-KEM).
  SEAL_PY="$(. "$BIN/_common.sh" >/dev/null 2>&1; hosting::kem_python "$SEAL_DIR" >/dev/null 2>&1; printf '%s' "$HOSTING_KEM_PYTHON")"
  SEAL_KEM="$("$SEAL_PY" -I -c '
import base64, sys
from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PrivateKey
from cryptography.hazmat.primitives import serialization as s
k = MLKEM768PrivateKey.generate()
open(sys.argv[1], "wb").write(k.private_bytes_raw())
print(base64.b64encode(k.public_key().public_bytes(s.Encoding.DER, s.PublicFormat.SubjectPublicKeyInfo)).decode())' "$SEAL_DIR/kem.seed")"
  [ "${#SEAL_KEM}" = 1608 ] && ok "ML-KEM-768 is available to the sealing scripts" || bad "ML-KEM for sealing" "python '${SEAL_PY}', key of ${#SEAL_KEM} characters"
  SEAL_SPKI="${SEAL_RSA}.${SEAL_KEM}"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$SEAL_DIR/small.pem" >/dev/null 2>&1
  SEAL_SMALL="$(openssl pkey -in "$SEAL_DIR/small.pem" -pubout -outform DER 2>/dev/null | base64 | tr -d '\n').${SEAL_KEM}"
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$SEAL_DIR/ec.pem" >/dev/null 2>&1
  SEAL_EC="$(openssl pkey -in "$SEAL_DIR/ec.pem" -pubout -outform DER 2>/dev/null | base64 | tr -d '\n').${SEAL_KEM}"
  # An openssl that refuses to ENCRYPT (everything else passes through): the "minted but could not be sealed" branch.
  mkdir -p "$SEAL_DIR/broken"
  printf '#!/usr/bin/env bash\n[ "${1:-}" = pkeyutl ] && { echo "pkeyutl: refused" >&2; exit 1; }\nexec %q "$@"\n' "$(command -v openssl)" > "$SEAL_DIR/broken/openssl"
  chmod +x "$SEAL_DIR/broken/openssl"
  # seal_open <output> <item> — the plaintext of the item's sealed_item line, opened with the private key.
  seal_open() {
    local line b64
    line="$(grep -E "^::hosting:: sealed_item item=$2 " <<< "$1" | tail -n1)"
    b64="${line##* b64=}"
    [ -n "$line" ] && [ -n "$b64" ] || return 1
    printf '%s' "$b64" | base64 -d 2>/dev/null > "$SEAL_DIR/ct" || return 1
    head -c 1088 "$SEAL_DIR/ct" > "$SEAL_DIR/ct.kem"; tail -c +1089 "$SEAL_DIR/ct" > "$SEAL_DIR/ct.outer"
    "$SEAL_PY" -I -c '
import sys
from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PrivateKey
print(MLKEM768PrivateKey.from_seed_bytes(open(sys.argv[1], "rb").read()).decapsulate(open(sys.argv[2], "rb").read()).hex(), end="")' \
      "$SEAL_DIR/kem.seed" "$SEAL_DIR/ct.kem" > "$SEAL_DIR/ct.pass" || return 1
    openssl enc -d -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -pass "file:$SEAL_DIR/ct.pass" \
      -in "$SEAL_DIR/ct.outer" -out "$SEAL_DIR/ct.inner" 2>/dev/null || return 1
    openssl pkeyutl -decrypt -inkey "$SEAL_DIR/k.pem" -in "$SEAL_DIR/ct.inner" \
      -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 2>/dev/null
  }
  seal_fp() { local line; line="$(grep -E "^::hosting:: sealed_item item=$2 " <<< "$1" | tail -n1)"; line="${line#* fp=}"; printf '%s' "${line%% *}"; }

  # ── hosting-tailnet-key --seal-to ──
  TK_SEAL=(--namespace control --release headscale --tags tag:observability --expiration 2h --seal-to "$SEAL_SPKI" --item t)
  if command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    tk -- "${TK_SEAL[@]}"
    [ "$_tk_rc" -eq 0 ] && ok "sealed tailnet key: minted and sealed" || bad "sealed tailnet key" "exited ${_tk_rc}: ${_tk_out}"
    [ "$(seal_open "$_tk_out" t)" = "hskey-auth-NEVERPRINTED-0123456789abcdef0123456789abcdef" ] \
      && ok "…the sealed_item opens with the Mac's private key to exactly the minted key (OAEP-SHA256 round trip)" \
      || bad "sealed tailnet round trip" "said: ${_tk_out}"
    [ "$(seal_fp "$_tk_out" t)" = "sha256:$(printf '%s' 'hskey-auth-NEVERPRINTED-0123456789abcdef0123456789abcdef' | hosting_sha | cut -c1-12)" ] \
      && ok "…its fp is the sha256:<12 hex> of the plaintext, comparable on the Mac" || bad "sealed tailnet fp" "fp: $(seal_fp "$_tk_out" t)"
    case "${_tk_out}${_tk_kube}${_tk_az}" in *NEVERPRINTED*|*hskey-auth-*) bad "sealed tailnet key: no plaintext on stdout, stderr or any argv" "seen: ${_tk_out}" ;; *) ok "sealed tailnet key: no plaintext on stdout, stderr or any argv" ;; esac
    [ -z "$_tk_az" ] && ok "…and nothing is written to a vault" || bad "sealed key writes no vault" "az saw: ${_tk_az}"
    case "$_tk_out" in *"::hosting:: tailnet_key=sealed"*"::hosting:: tailnet_key_id=7"*"::hosting:: enrol_fact key=tailnetTags value=tag:observability"*) ok "…reported sealed, by id, with the tags as an enrolment fact" ;; *) bad "sealed facts" "said: ${_tk_out}" ;; esac
    tk_done
    tk -- "${TK_SEAL[@]/tag:observability/tag:undeclared}"
    [ "$_tk_rc" -ne 0 ] && case "$_tk_kube" in *"preauthkeys create"*) false ;; *) true ;; esac \
      && ok "sealed tailnet key: an undeclared tag is still refused before anything is minted" || bad "sealed undeclared" "rc ${_tk_rc}: ${_tk_kube}"
    tk_done
    _seal_path="$PATH"; PATH="$SEAL_DIR/broken:$PATH"; tk -- "${TK_SEAL[@]}"; PATH="$_seal_path"
    [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"could not be sealed"*"The key was expired"*) true ;; *) false ;; esac \
      && ok "sealed tailnet key: a key that could not be sealed fails the step" || bad "seal failure" "rc ${_tk_rc}: ${_tk_out}"
    case "$_tk_kube" in *"preauthkeys expire --id 7"*) ok "…and is EXPIRED in headscale — nobody holds a live key" ;; *) bad "seal failure expires" "kubectl saw: ${_tk_kube}" ;; esac
    case "$_tk_out" in *NEVERPRINTED*|*"sealed_item"*) bad "…printing neither the key nor a sealed item" "said: ${_tk_out}" ;; *) ok "…printing neither the key nor a sealed item" ;; esac
    tk_done
    tk -- "${TK_SEAL[@]/$SEAL_SPKI/$SEAL_SMALL}"
    [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"RSA-2048"*) true ;; *) false ;; esac && case "$_tk_kube" in *"preauthkeys create"*) false ;; *) true ;; esac \
      && ok "sealed tailnet key: an RSA-2048 recipient is refused before anything is minted" || bad "rsa-2048" "rc ${_tk_rc}: ${_tk_out}"
    tk_done
    tk -- "${TK_SEAL[@]/$SEAL_SPKI/$SEAL_EC}"
    [ "$_tk_rc" -ne 0 ] && case "$_tk_out" in *"hosting-tailnet-key: ERROR: seal-to"*) true ;; *) false ;; esac && case "$_tk_kube" in *"preauthkeys create"*) false ;; *) true ;; esac \
      && ok "sealed tailnet key: an EC recipient is refused before anything is minted" || bad "ec recipient" "rc ${_tk_rc}: ${_tk_out}"
    tk_done
    tk HOSTING_DRY_RUN=true -- "${TK_SEAL[@]}"
    [ "$_tk_rc" -eq 0 ] && case "$_tk_kube" in *"preauthkeys create"*) false ;; *) true ;; esac \
      && ok "sealed tailnet key: a dry run checks the key and the tags and mints nothing" || bad "sealed dry run" "rc ${_tk_rc}: ${_tk_kube}"
    tk_done
  else
    bad "sealed tailnet key tests need jq and python3" "missing"
  fi
  SEAL_BAD="not;base64.${SEAL_KEM}"
  refuses_hard "sealed tailnet key: a seal-to that is not base64 is refused" "is not the base64" \
    hosting-tailnet-key "${TK_SEAL[@]/$SEAL_SPKI/$SEAL_BAD}"
  refuses_hard "sealed tailnet key: --seal-to with --vault/--object is refused (one destination)" "two destinations" \
    hosting-tailnet-key "${TK_SEAL[@]}" --vault kv-example --object o
  refuses_hard "sealed tailnet key: --seal-to needs --item" "missing required flag --item" \
    hosting-tailnet-key --namespace control --release headscale --tags tag:observability --expiration 2h --seal-to "$SEAL_SPKI"
  refuses_hard "sealed tailnet key: an item of two letters is refused" "one lower-case letter" \
    hosting-tailnet-key "${TK_SEAL[@]/%t/tt}"
  refuses_hard "sealed tailnet key: the expiry bound still holds" "must be 10m–24h" \
    hosting-tailnet-key "${TK_SEAL[@]/2h/25h}"

  # ── hosting-signin-app --per-machine ──
  PM_ARGS=(--per-machine studio-2 --domain example.com --seal-to "$SEAL_SPKI" --item e)
  PM_URIS="https://studio-2.net.example.com/signin-microsoft https://studio-2.net.example.com/auth/callback/Microsoft https://studio-2.net.example.com/auth/ea/callback https://localhost:8443/signin-microsoft https://localhost:8443/auth/callback/Microsoft https://localhost:8443/auth/ea/callback https://memex.localhost/signin-microsoft https://memex.localhost/auth/callback/Microsoft https://memex.localhost/auth/ea/callback"
  sa -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -eq 0 ] && ok "per-machine app: created, secret sealed" || bad "per-machine create" "exited ${_sa_rc}: ${_sa_out}"
  case "$_sa_log" in *"ad app list --display-name MeshWeaver studio-2 (Mac) --query [].appId -o tsv"*"ad app create --display-name MeshWeaver studio-2 (Mac) --sign-in-audience AzureADMultipleOrgs --web-redirect-uris ${PM_URIS} --query appId -o tsv"*) ok "…looked up by display name, then created with ALL nine redirect URIs (net host, localhost:8443, memex.localhost)" ;; *) bad "per-machine create argv" "az saw: ${_sa_log}" ;; esac
  case "$_sa_log" in *"ad sp create --id 0e5a1d2c-0000-4000-8000-0000000000b1"*) ok "…its service principal is created" ;; *) bad "sp create" "az saw: ${_sa_log}" ;; esac
  case "$_sa_log" in *"ad app credential reset --id 0e5a1d2c-0000-4000-8000-0000000000b1 --append --display-name enrol-studio-2-"*) ok "…a secret is APPENDED (nothing rotated)" ;; *) bad "append" "az saw: ${_sa_log}" ;; esac
  [ "$(seal_open "$_sa_out" e)" = "fake-client-secret-NEVER-PRINTED" ] && ok "…the sealed_item opens to exactly the client secret, without its trailing newline" || bad "per-machine round trip" "said: ${_sa_out}"
  case "${_sa_out}${_sa_log}" in *NEVER-PRINTED*) bad "per-machine app: the secret never reaches stdout, stderr or an argv (az's stderr echo discarded)" "seen: ${_sa_out}" ;; *) ok "per-machine app: the secret never reaches stdout, stderr or an argv (az's stderr echo discarded)" ;; esac
  case "$_sa_log" in *"keyvault"*) bad "…and no vault is touched" "az saw: ${_sa_log}" ;; *) ok "…and no vault is touched" ;; esac
  case "$_sa_out" in *"enrol_fact key=clientId value=0e5a1d2c-0000-4000-8000-0000000000b1"*"enrol_fact key=tenant value=00000000-0000-4000-8000-0000000000aa"*"enrol_fact key=redirectUris value=https://studio-2.net.example.com/signin-microsoft,"*"https://localhost:8443/signin-microsoft"*) ok "…reported: clientId, tenant and the redirect URIs as enrolment facts" ;; *) bad "per-machine facts" "said: ${_sa_out}" ;; esac
  case "$_sa_out" in *"::hosting:: signin_app=created"*"::hosting:: signin_secret=sealed"*) ok "…and signin_app=created, signin_secret=sealed" ;; *) bad "per-machine outcome facts" "said: ${_sa_out}" ;; esac
  rm -rf "$_sa_state"

  # #668: the create of the principal lands on a replica that has not seen the new app yet — Graph answers "the
  # backing application … must in the local tenant". That is replication, never a right: waited out, then created.
  # A `sleep` stub ahead of the az stub: the script's own 10 s ticks are counted, not slept, so the reported
  # seconds are the script's real arithmetic and the suite stays fast.
  SA_SLEEP="$(mktemp -d)"; printf '#!/usr/bin/env bash\necho "sleep $*" >> "%s/slept"\n' "$SA_SLEEP" > "$SA_SLEEP/sleep"; chmod +x "$SA_SLEEP/sleep"
  SA_STUBS_SAVED="$SA_STUBS"; SA_STUBS="$SA_SLEEP:$SA_STUBS"
  sa HOSTING_SA_SP_LAG=2 -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -eq 0 ] && [ "$(grep -c 'ad sp create' "$_sa_state/az.log")" -eq 3 ] && [ "$(grep -c '^sleep 10$' "$SA_SLEEP/slept")" -eq 2 ] \
    && case "$_sa_out" in *"waited    20 s for Graph to replicate app"*"created   the service principal"*) true ;; *) false ;; esac \
    && ok "per-machine app: a principal create refused as 'backing application … local tenant' is replication — retried until it lands" \
    || bad "sp create replication retry" "exited ${_sa_rc}: ${_sa_out} az saw: $(cat "$_sa_state/az.log")"
  rm -rf "$_sa_state"
  : > "$SA_SLEEP/slept"
  sa HOSTING_SA_APPS=0e5a1d2c-0000-4000-8000-0000000000c5 HOSTING_SA_SP_LAG=99 HOSTING_GRAPH_REPLICATION_WAIT=30 -- "${PM_ARGS[@]}"
  SA_STUBS="$SA_STUBS_SAVED"
  [ "$_sa_rc" -ne 0 ] && [ "$(grep -c '^sleep 10$' "$SA_SLEEP/slept")" -eq 3 ] && case "$_sa_out" in *"Graph replication: app 0e5a1d2c-0000-4000-8000-0000000000c5"*"after 30 s"*"not a missing right"*) case "$_sa_out" in *"needs Microsoft Graph Application.ReadWrite.OwnedBy"*) false ;; *) true ;; esac ;; *) false ;; esac \
    && ok "…past the wait (a found app too: 3 × 10 s against a 30 s bound) it fails naming Graph replication and the real seconds, never the permission" \
    || bad "sp create replication message" "exited ${_sa_rc}: ${_sa_out} slept: $(cat "$SA_SLEEP/slept")"
  rm -rf "$_sa_state" "$SA_SLEEP"

  # Found (idempotent): an app of that name exists with a foreign URI; the missing ones are ADDED, the existing kept.
  sa HOSTING_SA_APPS=0e5a1d2c-0000-4000-8000-0000000000c3 HOSTING_SA_REDIRECTS="https://keep.example.test/signin-microsoft" HOSTING_SA_SP=1 -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -eq 0 ] && ok "per-machine app: an existing app of that name is reused" || bad "per-machine found" "exited ${_sa_rc}: ${_sa_out}"
  case "$_sa_log" in *"ad app create"*) bad "…never created twice" "az saw: ${_sa_log}" ;; *) ok "…never created twice" ;; esac
  case "$_sa_log" in *"ad app update --id 0e5a1d2c-0000-4000-8000-0000000000c3 --web-redirect-uris https://keep.example.test/signin-microsoft ${PM_URIS}"*) ok "…its URIs are KEPT and the missing ones added in one update" ;; *) bad "union update" "az saw: ${_sa_log}" ;; esac
  case "$_sa_log" in *"ad sp create"*) bad "…an existing service principal is not re-created" "az saw: ${_sa_log}" ;; *) ok "…an existing service principal is not re-created" ;; esac
  case "$_sa_out" in *"signin_app=found"*"enrol_fact key=clientId value=0e5a1d2c-0000-4000-8000-0000000000c3"*) ok "…and reported found, with that app's client id" ;; *) bad "found facts" "said: ${_sa_out}" ;; esac
  rm -rf "$_sa_state"

  sa HOSTING_SA_APPS=$'0e5a1d2c-0000-4000-8000-0000000000c3\n0e5a1d2c-0000-4000-8000-0000000000c4' -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -ne 0 ] && case "$_sa_out" in *"2 applications are named"*) true ;; *) false ;; esac && case "$_sa_log" in *"credential reset"*) false ;; *) true ;; esac \
    && ok "per-machine app: two apps of that name are a refusal, and no secret is minted" || bad "two apps" "rc ${_sa_rc}: ${_sa_out}"
  rm -rf "$_sa_state"
  sa HOSTING_SA_GRAPH_DENIED=1 -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -ne 0 ] && case "$_sa_out" in *"Application.ReadWrite.OwnedBy"*"Insufficient privileges"*) true ;; *) false ;; esac \
    && ok "per-machine app: an identity without Graph rights is RED, naming the right and Graph's answer" || bad "graph denied" "rc ${_sa_rc}: ${_sa_out}"
  rm -rf "$_sa_state"
  _seal_path="$PATH"; PATH="$SEAL_DIR/broken:$PATH"; sa -- "${PM_ARGS[@]}"; PATH="$_seal_path"
  [ "$_sa_rc" -ne 0 ] && [ -f "$_sa_state/credential-deleted" ] && ok "per-machine app: a secret that could not be sealed is DELETED from the app again" || bad "seal failure deletes" "rc ${_sa_rc}: ${_sa_out}"
  case "$_sa_out" in *NEVER-PRINTED*|*sealed_item*) bad "…and nothing is printed" "said: ${_sa_out}" ;; *) ok "…and nothing is printed" ;; esac
  rm -rf "$_sa_state"
  sa HOSTING_DRY_RUN=true -- "${PM_ARGS[@]}"
  [ "$_sa_rc" -eq 0 ] && case "$_sa_log" in *"ad app"*) false ;; *) true ;; esac && case "$_sa_out" in *"signin_app=dry-run"*) true ;; *) false ;; esac \
    && ok "per-machine app: a dry run calls Graph not at all" || bad "per-machine dry run" "rc ${_sa_rc}: ${_sa_log} ${_sa_out}"
  rm -rf "$_sa_state"
  refuses_hard "per-machine app: shared-app flags beside --per-machine are refused" "are refused beside it" hosting-signin-app "${PM_ARGS[@]}" --vault V
  refuses_hard "per-machine app: an id that is not a DNS label is refused" "is not a DNS label" hosting-signin-app "${PM_ARGS[@]/studio-2/Studio_2}"
  refuses_hard "per-machine app: --domain is required" "missing required flag --domain" hosting-signin-app --per-machine studio-2 --seal-to "$SEAL_SPKI" --item e
  refuses_hard "per-machine app: a domain with a metacharacter is refused" "is not a hostname" hosting-signin-app "${PM_ARGS[@]/example.com/ex;ample.com}"
  refuses_hard "per-machine app: an RSA-2048 recipient is refused" "RSA-2048" hosting-signin-app "${PM_ARGS[@]/$SEAL_SPKI/$SEAL_SMALL}"

  # ── hosting-seal-secret ──
  SS_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/seal-secret" && pwd)"
  ss() {  # ss [env…] -- <args…>
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
    _ss_st="$(mktemp -d)"
    _ss_out="$(env "${envs[@]}" PATH="$SS_STUBS:$PATH" HOSTING_SS_STATE="$_ss_st" hosting-seal-secret "$@" 2>&1)"; _ss_rc=$?
    _ss_log="$(cat "$_ss_st/az.log" 2>/dev/null || true)"; rm -rf "$_ss_st"
  }
  SS_ARGS=(--vault kv-example --object dns01-ClientSecret --seal-to "$SEAL_SPKI" --item n)
  ss -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -eq 0 ] && ok "seal-secret: an existing object is sealed" || bad "seal-secret" "exited ${_ss_rc}: ${_ss_out}"
  [ "$(seal_open "$_ss_out" n)" = "dns01-secret-NEVERPRINTED-0123456789abcdefABCDEF" ] && ok "…and opens to exactly its value (az's trailing newline stripped)" || bad "seal-secret round trip" "said: ${_ss_out}"
  case "$_ss_out" in *NEVERPRINTED*) bad "seal-secret: the value never reaches stdout or stderr" "said: ${_ss_out}" ;; *) ok "seal-secret: the value never reaches stdout or stderr" ;; esac
  case "$_ss_log" in *"secret set"*) bad "…and nothing is written" "az saw: ${_ss_log}" ;; *) ok "…and nothing is written" ;; esac
  case "$_ss_out" in *"::hosting:: sealed_secret=n:dns01-ClientSecret"*) ok "…reported by item and object name" ;; *) bad "seal-secret fact" "said: ${_ss_out}" ;; esac
  # The OAEP block limit: RSA-3072 holds 318 bytes; 319 is refused naming the size, 318 seals.
  ss HOSTING_SS_VALUE="$(printf 'A%.0s' $(seq 1 319))" -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_out" in *"is 319 bytes"*"at most 318"*) true ;; *) false ;; esac \
    && ok "seal-secret: a value over one OAEP block is refused, naming its size and the limit" || bad "oversize" "rc ${_ss_rc}: ${_ss_out}"
  ss HOSTING_SS_VALUE="$(printf 'A%.0s' $(seq 1 318))" -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -eq 0 ] && [ "$(seal_open "$_ss_out" n | wc -c | tr -d ' ')" = "318" ] && ok "…negative control: exactly 318 bytes seals and opens" || bad "318 bytes" "rc ${_ss_rc}: ${_ss_out}"
  # A PEM-shaped value keeps its own trailing newline: only the ONE newline `-o tsv` appends is cut.
  ss HOSTING_SS_VALUE=$'-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg\n-----END PRIVATE KEY-----\n' -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -eq 0 ] && [ "$(seal_open "$_ss_out" n | tail -c 6 | od -An -tx1 | tr -d ' \n')" = "2d2d2d2d2d0a" ] \
    && ok "seal-secret: a value's own trailing newline survives — exactly one byte is cut" || bad "pem newline" "rc ${_ss_rc}: $(seal_open "$_ss_out" n | od -An -c | tail -n2)"
  ss HOSTING_SS_VALUE="" -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_out" in *"is EMPTY"*) true ;; *) false ;; esac && ok "seal-secret: an empty object is refused" || bad "empty" "rc ${_ss_rc}: ${_ss_out}"
  ss HOSTING_SS_OBJECTS="other" -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_out" in *"holds no object dns01-ClientSecret"*) true ;; *) false ;; esac && case "$_ss_log" in *"--query value"*) false ;; *) true ;; esac \
    && ok "seal-secret: an absent object is refused and no value is read" || bad "absent" "rc ${_ss_rc}: ${_ss_out}"
  ss HOSTING_SS_LIST_FAIL=1 -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_out" in *"UNKNOWN"*) true ;; *) false ;; esac && ok "seal-secret: a refused listing is UNKNOWN, never absent" || bad "list refused" "rc ${_ss_rc}: ${_ss_out}"
  ss HOSTING_SS_SHOW_FAIL=1 -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_out" in *"secret GET"*) true ;; *) false ;; esac && ok "seal-secret: a refused value read names the right" || bad "show refused" "rc ${_ss_rc}: ${_ss_out}"
  ss HOSTING_DRY_RUN=true -- "${SS_ARGS[@]}"
  [ "$_ss_rc" -eq 0 ] && case "$_ss_log" in *"--query value"*) false ;; *) true ;; esac && ok "seal-secret: a dry run reads no value" || bad "dry run" "rc ${_ss_rc}: ${_ss_log}"
  ss -- "${SS_ARGS[@]/$SEAL_SPKI/$SEAL_SMALL}"
  [ "$_ss_rc" -ne 0 ] && case "$_ss_log" in *"keyvault"*) false ;; *) true ;; esac && ok "seal-secret: an RSA-2048 recipient is refused before the vault is touched" || bad "small key" "rc ${_ss_rc}: ${_ss_log}"
  refuses_hard "🚨 seal-secret refuses an RSA key alone: nothing is sealed classically" "carries no ML-KEM-768 key" \
    hosting-seal-secret --vault kv-example --object dns01-ClientSecret --seal-to "$SEAL_RSA" --item n
  refuses_hard "seal-secret refuses a second half that is not an ML-KEM-768 key" "is not an ML-KEM-768 public key" \
    hosting-seal-secret --vault kv-example --object dns01-ClientSecret --seal-to "${SEAL_RSA}.${SEAL_RSA}" --item n
  refuses_hard "seal-secret needs --seal-to"            "missing required flag --seal-to" hosting-seal-secret --vault V --object o --item n
  refuses_hard "seal-secret needs --object"             "missing required flag --object"  hosting-seal-secret --vault V --seal-to "$SEAL_SPKI" --item n
  refuses_hard "seal-secret refuses an object with a metacharacter" "is not a plain name"  hosting-seal-secret --vault V --object 'o;id' --seal-to "$SEAL_SPKI" --item n
  refuses_hard "seal-secret refuses an item that is not one letter" "one lower-case letter" hosting-seal-secret --vault V --object o --seal-to "$SEAL_SPKI" --item N
  refuses_hard "seal-secret rejects unknown flags"      "unknown argument"                hosting-seal-secret "${SS_ARGS[@]}" --nope 1

  # ── hosting-registry-coupon --seal-to (the enrolment's registry-plan coupon, item r) ──
  # Minted exactly as the vault mode mints, then SEALED to the Mac's key and stored nowhere: an enrolled Mac writes it
  # as its PluginCatalog:BootstrapKey and registers on (or redeems itself up to) the fleet's plan.
  RCS_ARGS=(--registry-url https://registry.test --vault kv-example --tier dedicated --description "fleet enrolment studio-2" \
    --expires-days 2 --max-usages 1 --mint-secret registry-Coupon-MintSecret --seal-to "$SEAL_SPKI" --item r)
  if command -v jq >/dev/null 2>&1; then
    rc normal "$RC_CRED" -- "${RCS_ARGS[@]}"
    [ "$_rc_rc" -eq 0 ] && ok "sealed coupon: minted at the registry and sealed" || bad "sealed coupon" "exited ${_rc_rc}: ${_rc_out}"
    case "$_rc_reglog" in *"MINT tier=dedicated uses=1 days=2 cred=ok"*) ok "…single-use, two days, with the mint credential" ;; *) bad "sealed coupon mint" "registry saw: ${_rc_reglog}" ;; esac
    [ "$(seal_open "$_rc_out" r)" = "mwr_fake-coupon-NEVER-PRINTED-dedicated" ] && ok "…and opens to exactly the coupon" || bad "sealed coupon round trip" "said: ${_rc_out}"
    case "$_rc_azlog" in *"secret set"*) bad "…and NOTHING is written to the vault" "az saw: ${_rc_azlog}" ;; *) ok "…and NOTHING is written to the vault" ;; esac
    case "$_rc_azlog" in *"secret list"*) bad "…nor an object looked for (it is stored nowhere)" "az saw: ${_rc_azlog}" ;; *) ok "…nor an object looked for (it is stored nowhere)" ;; esac
    case "${_rc_out}${_rc_azlog}" in *NEVER-PRINTED*|*mwr_*) bad "sealed coupon: neither the coupon nor the credential is printed" "seen: ${_rc_out} ${_rc_azlog}" ;; *) ok "sealed coupon: neither the coupon nor the credential is printed" ;; esac
    case "$_rc_out" in *"::hosting:: registry_coupon=sealed"*"registry_coupon_plan=dedicated"*"registry_coupon_id=c0ffee123456"*) ok "…reported as sealed, with its plan and id" ;; *) bad "sealed coupon facts" "said: ${_rc_out}" ;; esac
    rc_done
    rc normal "$RC_CRED" -- "${RCS_ARGS[@]/$SEAL_SPKI/$SEAL_SMALL}"
    [ "$_rc_rc" -ne 0 ] && [ -z "$_rc_reglog" ] && case "$_rc_azlog" in *keyvault*) false ;; *) true ;; esac \
      && ok "sealed coupon: an RSA-2048 recipient is refused before the credential is read or anything minted" || bad "sealed coupon small key" "rc ${_rc_rc}: ${_rc_reglog} ${_rc_azlog}"
    rc_done
    _seal_path="$PATH"; PATH="$SEAL_DIR/broken:$PATH"; rc normal "$RC_CRED" -- "${RCS_ARGS[@]}"; PATH="$_seal_path"
    [ "$_rc_rc" -ne 0 ] && case "$_rc_out" in *"could not be sealed"*"revoke it on the registry"*c0ffee123456*) true ;; *) false ;; esac \
      && ok "sealed coupon: a coupon that could not be sealed is RED, naming the coupon id to revoke" || bad "sealed coupon seal failure" "rc ${_rc_rc}: ${_rc_out}"
    case "$_rc_out" in *NEVER-PRINTED*|*sealed_item*) bad "…and nothing is printed" "said: ${_rc_out}" ;; *) ok "…and nothing is printed" ;; esac
    rc_done
    rc normal "$RC_CRED" HOSTING_DRY_RUN=true -- "${RCS_ARGS[@]}"
    [ "$_rc_rc" -eq 0 ] && [ -z "$_rc_reglog" ] && case "$_rc_azlog" in *"--query value"*) false ;; *) true ;; esac \
      && case "$_rc_out" in *"registry_coupon=dry-run"*) true ;; *) false ;; esac \
      && ok "sealed coupon: a dry run checks the key and mints nothing" || bad "sealed coupon dry run" "rc ${_rc_rc}: ${_rc_reglog} ${_rc_azlog} ${_rc_out}"
    rc_done
  else
    bad "the sealed-coupon tests need jq" "missing"
  fi
  refuses_hard "sealed coupon: --object beside --seal-to is refused" "refused beside --seal-to" hosting-registry-coupon "${RCS_ARGS[@]}" --object o
  refuses_hard "sealed coupon: --seal-to needs --item" "missing required flag --item" hosting-registry-coupon --registry-url https://r.test --vault V --tier pro --description d --mint-secret m --seal-to "$SEAL_SPKI"
  refuses_hard "sealed coupon: the item is one letter" "one lower-case letter" hosting-registry-coupon --registry-url https://r.test --vault V --tier pro --description d --mint-secret m --seal-to "$SEAL_SPKI" --item R
  rm -rf "$SEAL_DIR"
  unset SEAL_DIR SEAL_SPKI SEAL_SMALL SEAL_EC TK_SEAL PM_ARGS PM_URIS SS_ARGS _ss_out _ss_rc _ss_log
else
  bad "the sealing tests need openssl" "missing"
fi

echo
echo "── hosting-probe-run: a committed probe pod, bound to its digest, always deleted and read back ──"
# The RunProbe action's one command (MeshWeaver.Plugins#5630; the config repo's aks-ops lane runs it). What is tested:
# the path and digest refusals, the validation (one Pod/Job, no API token, no Secret, Pod Security baseline, a bound),
# that `check` creates nothing, that `run` never adopts an object it did not create, and that EVERYTHING it created is
# deleted and read back as gone on every exit path — a cleanup it cannot confirm is red.
PR_STUBS="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/stubs/probe-run" && pwd)"
_pr_root="$(mktemp -d)"; mkdir -p "$_pr_root/probes" "$_pr_root/demo"
pr_fixture() {  # pr_fixture <name> <parsed json>
  printf 'kind: Pod # fixture %s\n' "$1" > "$_pr_root/probes/$1.yaml"; printf '%s\n' "$2" > "$_pr_root/probes/$1.yaml.json"
}
pr_sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$_pr_root/probes/$1.yaml" | cut -d' ' -f1; else shasum -a 256 "$_pr_root/probes/$1.yaml" | cut -d' ' -f1; fi; }
pr() {  # pr [VAR=value…] -- <args…>; sets $_pr_out $_pr_rc $_pr_log $_pr_left
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  shift
  _pr_state="$(mktemp -d)"
  _pr_out="$(env "${envs[@]+"${envs[@]}"}" PATH="$PR_STUBS:$PATH" HOSTING_PR_STATE="$_pr_state" HOSTING_MANIFESTS_ROOT="$_pr_root" \
             HOSTING_PROBE_POLL_SECONDS=0 HOSTING_PROBE_GRACE_SECONDS=0 hosting-probe-run "$@" 2>&1)"; _pr_rc=$?
  _pr_log="$(cat "$_pr_state/kubectl.log" 2>/dev/null || true)"
  _pr_left="$(ls "$_pr_state/cluster" 2>/dev/null | tr '\n' ' ')"; rm -rf "$_pr_state"
}
PR_POD='{"apiVersion":"v1","kind":"Pod","metadata":{"name":"userns","namespace":"hosting-probes"},"spec":{"restartPolicy":"Never","activeDeadlineSeconds":1,"automountServiceAccountToken":false,"containers":[{"name":"p","image":"busybox","command":["unshare","-U","true"]}]}}'
pr_fixture good "$PR_POD"
pr_fixture ownns '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"probe-nfs"}}
{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"nfs","namespace":"probe-nfs"},"spec":{"backoffLimit":0,"template":{"spec":{"restartPolicy":"Never","activeDeadlineSeconds":1,"automountServiceAccountToken":false,"containers":[{"name":"p","image":"busybox"}]}}}}'
pr_mut() { jq -c "$1" <<< "$PR_POD"; }
_pr_good="$(pr_sha good)"; _pr_own="$(pr_sha ownns)"

pr MW_LIVE_NS=hosting-probes -- check --manifest probes/good.yaml
[ "$_pr_rc" -eq 0 ] && case "$_pr_out" in *"::hosting:: probe_digest=sha256:${_pr_good}"*"::hosting:: probe_check=sha256:${_pr_good}"*) true ;; *) false ;; esac \
  && ok "probe check prints the digest and the server's dry-run answer" || bad "probe check" "rc ${_pr_rc}: ${_pr_out}"
if grep_in "$_pr_log" -qE '^kubectl (-n [^ ]+ )?create -f'; then bad "probe check creates nothing" "kubectl saw: ${_pr_log}"; else ok "probe check creates nothing (a server dry run only)"; fi
pr -- check --manifest probes/good.yaml
[ "$_pr_rc" -ne 0 ] && case "$_pr_out" in *"namespace hosting-probes does not exist"*) true ;; *) false ;; esac \
  && ok "probe check refuses when the fixed probe namespace is not there" || bad "fixed namespace absent" "rc ${_pr_rc}: ${_pr_out}"

pr MW_LIVE_NS=hosting-probes MW_PROBE_LOG='hello token=abc123 bye' -- run --manifest probes/good.yaml --sha256 "$_pr_good"
[ "$_pr_rc" -eq 0 ] && [ -z "$_pr_left" ] \
  && case "$_pr_out" in *"probe | hello token=<redacted> bye"*"::hosting:: probe_result=succeeded"*"::hosting:: probe_cleaned=1"*) true ;; *) false ;; esac \
  && ok "probe run creates, waits, prints the masked log, deletes the pod and reads it back as gone" || bad "probe run" "rc ${_pr_rc}; left: ${_pr_left}; ${_pr_out}"
case "$_pr_out" in *abc123*) bad "the probe log is masked" "the planted value survived: ${_pr_out}" ;; *) ok "a secret-shaped value in the probe log is masked" ;; esac

pr -- run --manifest probes/ownns.yaml --sha256 "$_pr_own"
[ "$_pr_rc" -eq 0 ] && [ -z "$_pr_left" ] && case "$_pr_out" in *"probe_result=succeeded"*"probe_cleaned=2"*) true ;; *) false ;; esac \
  && ok "a probe Job in its own throwaway namespace: both deleted, both read back" || bad "own-namespace job" "rc ${_pr_rc}; left: ${_pr_left}; ${_pr_out}"

pr MW_LIVE_NS=hosting-probes MW_PROBE_PHASE=Failed -- run --manifest probes/good.yaml --sha256 "$_pr_good"
[ "$_pr_rc" -eq 0 ] && [ -z "$_pr_left" ] && case "$_pr_out" in *"probe_result=failed"*"probe_cleaned=1"*) true ;; *) false ;; esac \
  && ok "a probe that FAILS is an answer — reported, and still cleaned up" || bad "failed probe" "rc ${_pr_rc}; left: ${_pr_left}; ${_pr_out}"
pr MW_LIVE_NS=hosting-probes MW_PROBE_PHASE=Running -- run --manifest probes/good.yaml --sha256 "$_pr_good"
[ "$_pr_rc" -eq 0 ] && [ -z "$_pr_left" ] && case "$_pr_out" in *"probe_result=timeout"*"probe_cleaned=1"*) true ;; *) false ;; esac \
  && ok "a probe that outlives its bound is a timeout — an answer like a failure (exit 0), reported, and still cleaned up" || bad "timeout probe" "rc ${_pr_rc}; left: ${_pr_left}; ${_pr_out}"

pr MW_LIVE_NS=hosting-probes MW_DELETE_STUCK=1 -- run --manifest probes/good.yaml --sha256 "$_pr_good"
[ "$_pr_rc" -ne 0 ] && case "$_pr_out" in *"NOT cleaned up"*"pod/userns"*) true ;; *) false ;; esac \
  && case "$_pr_out" in *"probe_cleaned="*) false ;; *) true ;; esac \
  && ok "a delete that leaves the probe behind is RED, naming what is left — the read-back decides, not the delete's answer" || bad "stuck delete" "rc ${_pr_rc}; ${_pr_out}"

pr MW_CREATE_FAILS=1 -- run --manifest probes/ownns.yaml --sha256 "$_pr_own"
[ "$_pr_rc" -ne 0 ] && [ -z "$_pr_left" ] && case "$_pr_out" in *"creating deploy/aks/manifests/probes/ownns.yaml failed"*"probe_cleaned="*) true ;; *) false ;; esac \
  && ok "a probe create that fails half-way is red AND what it did create is deleted and read back" || bad "partial create" "rc ${_pr_rc}; left: ${_pr_left}; ${_pr_out}"

pr MW_LIVE_NS="hosting-probes probe-nfs" -- run --manifest probes/ownns.yaml --sha256 "$_pr_own"
if [ "$_pr_rc" -ne 0 ] && case "$_pr_out" in *"already exists"*"Nothing was created"*) true ;; *) false ;; esac \
   && ! grep_in "$_pr_log" -qE '(create -f|delete )'; then
  ok "an object of the probe that already exists is refused untouched — the run deletes only what it creates"
else bad "never adopt" "rc ${_pr_rc}; kubectl: ${_pr_log}; ${_pr_out}"; fi

pr MW_LIVE_NS=hosting-probes -- run --manifest probes/good.yaml
[ "$_pr_rc" -ne 0 ] && [ -z "$_pr_log" ] && case "$_pr_out" in *"run needs --sha256"*) true ;; *) false ;; esac \
  && ok "a probe run without a digest is refused before kubectl is asked anything" || bad "probe run without digest" "rc ${_pr_rc}; ${_pr_out}"
pr MW_LIVE_NS=hosting-probes -- run --manifest probes/good.yaml --sha256 "$(printf '0%.0s' $(seq 1 64))"
[ "$_pr_rc" -ne 0 ] && [ -z "$_pr_log" ] && case "$_pr_out" in *"not the bytes that were approved"*) true ;; *) false ;; esac \
  && ok "a probe run with another digest is refused, nothing sent" || bad "probe digest mismatch" "rc ${_pr_rc}; ${_pr_log}; ${_pr_out}"
refuses_hard "a probe outside deploy/aks/manifests/probes/ is refused" "is not a probe under deploy/aks/manifests/probes/" hosting-probe-run check --manifest demo/x.yaml
refuses_hard "a probe path out of the probes directory is refused" "is not a probe under" hosting-probe-run check --manifest probes/../demo/x.yaml
refuses_hard "the probe mode is check or run" "check or run" hosting-probe-run apply --manifest probes/good.yaml

# Every rule refuses BY NAME, and nothing reaches the API server.
pr_refuses() {  # pr_refuses <what> <phrase> <parsed json>
  pr_fixture bad "$3"
  pr MW_LIVE_NS=hosting-probes -- check --manifest probes/bad.yaml
  if [ "$_pr_rc" -ne 0 ] && case "$_pr_out" in *"$2"*) true ;; *) false ;; esac \
     && ! grep_in "$_pr_log" -qE 'dry-run=server|create -f|get namespace'; then ok "probe refused: $1"; else bad "probe refused: $1" "rc ${_pr_rc}; kubectl: ${_pr_log}; ${_pr_out}"; fi
}
pr_refuses "a privileged container" "is privileged — beyond Pod Security baseline" "$(pr_mut '.spec.containers[0].securityContext.privileged = true')"
pr_refuses "hostNetwork" "hostNetwork is beyond Pod Security baseline" "$(pr_mut '.spec.hostNetwork = true')"
pr_refuses "a hostPath volume" "hostPath volume h is beyond Pod Security baseline" "$(pr_mut '.spec.volumes = [{"name":"h","hostPath":{"path":"/"}}]')"
pr_refuses "a capability outside baseline (the bubblewrap case)" "adds capability SYS_ADMIN" "$(pr_mut '.spec.containers[0].securityContext.capabilities.add = ["SYS_ADMIN"]')"
pr_refuses "a hostPort" "binds hostPort 80" "$(pr_mut '.spec.containers[0].ports = [{"containerPort":80,"hostPort":80}]')"
pr_refuses "an Unconfined seccomp profile" "seccomp profile is beyond Pod Security baseline" "$(pr_mut '.spec.securityContext.seccompProfile.type = "Unconfined"')"
pr_refuses "an unsafe sysctl" "sysctl kernel.msgmax is beyond Pod Security baseline" "$(pr_mut '.spec.securityContext.sysctls = [{"name":"kernel.msgmax","value":"1"}]')"
pr_refuses "an API token (automount not false)" "automountServiceAccountToken must be false" "$(pr_mut 'del(.spec.automountServiceAccountToken)')"
pr_refuses "another service account" "serviceAccountName operator" "$(pr_mut '.spec.serviceAccountName = "operator"')"
pr_refuses "a projected token" "projects a service-account token" "$(pr_mut '.spec.volumes = [{"name":"t","projected":{"sources":[{"serviceAccountToken":{"path":"t"}}]}}]')"
pr_refuses "a Secret volume" "mounts a Secret — a probe reads no Secret" "$(pr_mut '.spec.volumes = [{"name":"s","secret":{"secretName":"x"}}]')"
pr_refuses "an inline CSI volume (the secrets-store driver)" "is an inline CSI volume (driver secrets-store.csi.k8s.io)" "$(pr_mut '.spec.volumes = [{"name":"c","csi":{"driver":"secrets-store.csi.k8s.io","readOnly":true}}]')"
pr_refuses "an envFrom Secret" "reads Secret x through envFrom" "$(pr_mut '.spec.containers[0].envFrom = [{"secretRef":{"name":"x"}}]')"
pr_refuses "a secretKeyRef" "reads Secret x through secretKeyRef" "$(pr_mut '.spec.containers[0].env = [{"name":"E","valueFrom":{"secretKeyRef":{"name":"x","key":"k"}}}]')"
pr_refuses "restartPolicy other than Never" "restartPolicy must be Never" "$(pr_mut '.spec.restartPolicy = "Always"')"
pr_refuses "no activeDeadlineSeconds" "activeDeadlineSeconds must be set" "$(pr_mut 'del(.spec.activeDeadlineSeconds)')"
pr_refuses "an activeDeadlineSeconds beyond the bound" "at most 900" "$(pr_mut '.spec.activeDeadlineSeconds = 3600')"
pr_refuses "another namespace" "runs in namespace monitoring, not hosting-probes" "$(pr_mut '.metadata.namespace = "monitoring"')"
pr_refuses "a kind a probe does not create" "kind Deployment is not one a probe creates" "$PR_POD
{\"apiVersion\":\"apps/v1\",\"kind\":\"Deployment\",\"metadata\":{\"name\":\"d\",\"namespace\":\"hosting-probes\"}}"
pr_refuses "two pods" "a probe is exactly ONE Pod or ONE Job" "$PR_POD
$(pr_mut '.metadata.name = "second"')"
pr_refuses "a throwaway namespace not named probe-…" "a throwaway namespace is named probe-<name>" '{"apiVersion":"v1","kind":"Namespace","metadata":{"name":"scratch"}}
'"$(pr_mut '.metadata.namespace = "scratch"')"
pr_refuses "a Job that retries" "carries backoffLimit 0" '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"j","namespace":"hosting-probes"},"spec":{"template":{"spec":{"restartPolicy":"Never","activeDeadlineSeconds":5,"automountServiceAccountToken":false,"containers":[{"name":"p","image":"busybox"}]}}}}'
pr_refuses "a Job-level activeDeadlineSeconds beyond the bound" "the Job's own activeDeadlineSeconds must be at most 900" '{"apiVersion":"batch/v1","kind":"Job","metadata":{"name":"j","namespace":"hosting-probes"},"spec":{"backoffLimit":0,"activeDeadlineSeconds":3600,"template":{"spec":{"restartPolicy":"Never","activeDeadlineSeconds":5,"automountServiceAccountToken":false,"containers":[{"name":"p","image":"busybox"}]}}}}'
# NEGATIVE CONTROL: what baseline allows (NET_BIND_SERVICE, a safe sysctl) passes.
pr_fixture bad "$(pr_mut '.spec.containers[0].securityContext.capabilities.add = ["NET_BIND_SERVICE"] | .spec.securityContext.sysctls = [{"name":"net.ipv4.ping_group_range","value":"0 0"}]')"
pr MW_LIVE_NS=hosting-probes -- check --manifest probes/bad.yaml
[ "$_pr_rc" -eq 0 ] && ok "…and what baseline allows (NET_BIND_SERVICE, a safe sysctl) is not refused (negative control)" || bad "probe baseline negative control" "rc ${_pr_rc}: ${_pr_out}"
rm -rf "$_pr_root"
unset _pr_root _pr_out _pr_rc _pr_log _pr_left _pr_state _pr_good _pr_own PR_POD PR_STUBS

echo
echo "── no grep -q behind a pipe (SIGPIPE under pipefail reads a match as FALSE) ──"
# Every script here runs under pipefail. `producer | grep -q` is then a race: grep exits on its
# match, a producer still writing dies of SIGPIPE (141), and the condition reads FALSE — a present
# vault object "absent" (run 42454937015), a negated assertion passing. Match a VALUE instead: a
# here-string (`grep -q PATTERN <<< "$text"`), a bash pattern, or grep_in in this file. The guard
# reads the lines that RUN (comments stripped) and fails naming each site.
_gp_hits=""
for _gp_f in "$BIN"/* "$(dirname -- "${BASH_SOURCE[0]}")"/stubs/*/* "${BASH_SOURCE[0]}"; do
  [ -f "$_gp_f" ] || continue
  _gp_hits+="$(sed -e 's/^[[:space:]]*#.*$//' "$_gp_f" | grep -nE '[|][[:space:]]*grep[[:space:]]+(-[[:alnum:]]+[[:space:]]+)*-[[:alnum:]]*q' | sed "s|^|${_gp_f}:|")"$'\n'
done
[ -z "${_gp_hits//$'\n'/}" ] && ok "no script, stub or check runs grep -q behind a pipe" || bad "grep -q behind a pipe (SIGPIPE race under pipefail)" "$_gp_hits"
# Negative control: the guard's own pattern recognises the form it refuses.
_gp_bar='|'  # spelled apart, so the guard's scan of this file does not find its own probe
_gp_probe="$(printf '%s\n' "if az x ${_gp_bar} grep -qx \"\$n\"; then" "  foo ${_gp_bar}grep -c -q bar" '  grep -q x <<< "$y"' | grep -cE '[|][[:space:]]*grep[[:space:]]+(-[[:alnum:]]+[[:space:]]+)*-[[:alnum:]]*q')"
[ "$_gp_probe" = "2" ] && ok "…and the guard sees both pipe forms and passes the here-string" || bad "the guard's pattern" "matched ${_gp_probe} of the 2 pipe forms"
unset _gp_hits _gp_f _gp_probe _gp_bar

echo
echo "─────────────────────────────────────────────────────────────────"
echo "${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ] || exit 1
