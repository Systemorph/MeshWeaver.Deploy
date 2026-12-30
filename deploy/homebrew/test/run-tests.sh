#!/usr/bin/env bash
# Tests for memex-local — the local-stack CLI every developer's setup runs.
#
# 🚨 WHY THIS EXISTS. deploy/homebrew/bin/memex-local is ~2000 lines that stand up the whole local
# portal, and until MeshWeaver#2367 NOTHING in CI opened it: no shellcheck, no parse, no behaviour.
# The bug that issue reported was a verification that could not fail — `verify_endpoint` curl'd `/`
# and printed `ok "Portal reachable"` whenever curl exited 0, so a 503, a 404 and a portal rendering
# every control as its `ToString()` all produced the same green line. A gate that cannot fail is not
# a gate, and the only way to know a gate can fail is to make it fail.
#
# WHAT THIS CAN AND CANNOT PROVE, stated plainly so a green run is not read as more than it is.
# memex-local drives colima, docker, helm, kubectl, mkcert and curl against a live Colima VM; a CI
# runner has none of those, and mocking them would only assert that the mocks agree with themselves.
# So this covers the layer that IS testable and is where this class of bug lives:
#
#   • the usability verification — every red state it must report, and that it reports each one
#     with a REMEDY rather than a bare failure
#   • argument handling — an unknown flag must refuse, not be silently ignored
#   • that a green run is actually reachable, so the tests above are not passing vacuously
#
# What it does NOT cover: whether `kubectl exec` finds the module directory on a real pod. That is
# settled by a real `memex-local up`, which is why the probe's shape is kept identical to the
# diagnostic commands in MeshWeaver#2367's own repro.

set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CLI="$HERE/../bin/memex-local"
# The machine the suite runs on must not decide what it asserts: a token model is checked against the HOST's memory and
# the default chat model reads the host's jobs answer (an Intune profile on a developer Mac, none on a CI runner) —
# pinned off here, exercised explicitly in their own section.
export MEMEX_TOKEN_MODELS_UNCHECKED=1 MEMEX_HOST_TAKES_JOBS=0

pass=0; fail=0; RC=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; printf '        %s\n' "${2:-}"; fail=$((fail+1)); }

# ---------------------------------------------------------------------------
# A fake toolchain. Each stub answers from an env var, so one test = one state.
#   FAKE_HTTP_ROOT  / FAKE_HTTP_LOGIN — the status code curl reports per path
#   FAKE_MODULES                      — the lines the in-pod probe prints
#   FAKE_EXEC_FAILS                   — kubectl exec exits non-zero (unreadable pod)
#   FAKE_CURL_FAILS                   — curl cannot connect at all (no port-forward bound)
# ---------------------------------------------------------------------------
STUBS="$(mktemp -d)"
trap 'rm -rf "$STUBS"' EXIT

cat > "$STUBS/colima" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

# curl is called as: curl [--cacert X] -sS -o /dev/null -w '%{http_code}' --max-time 15 <url>
# 🚨 The FAKE_CURL_FAILS arm emulates the one curl behaviour that matters here and that a
# stub which only ever exits 0 can never reach: on a CONNECTION failure curl still WRITES its
# %{http_code} — the literal '000' — and THEN exits non-zero. probe_http's `|| printf '000'`
# therefore APPENDED a second '000', and the resulting '000000' matched no arm of the caller's
# case statement. That is how "nothing is listening on :8443" got reported as a serving-portal
# fault with the INGRESS as its remedy. The old stub is why this suite never saw it.
# 🚨 The stub must honour the -w FORMAT, not just the URL. awaiting_setup asks for
# %{redirect_url} as well as %{http_code}, and a stub that answered a status code to both made the
# setup branch unreachable — the suite would have gone green over a function it never ran.
cat > "$STUBS/curl" <<'EOF'
#!/usr/bin/env bash
url="${!#}"
fmt=""
prev=""
for a in "$@"; do
  [ "$prev" = "-w" ] && fmt="$a"
  prev="$a"
done
if [ -n "${FAKE_CURL_FAILS:-}" ]; then printf '000'; exit 7; fi
# The enrolment poll (fleet join, enrolment v2): the signed body is kept, and the next scripted answer
# ("<status> <json>" per line of $FAKE_POLL_DIR/answers; the last one repeats) is written with ' <status>'.
case "$url" in
  */api/enrol/poll)
    if [ -n "${FAKE_POLL_DIR:-}" ]; then
      n=$(( $(find "$FAKE_POLL_DIR" -name 'body.*' | wc -l) + 1 ))
      cat > "$FAKE_POLL_DIR/body.$n"
      line="$(sed -n "${n}p" "$FAKE_POLL_DIR/answers")"; [ -n "$line" ] || line="$(tail -1 "$FAKE_POLL_DIR/answers")"
      printf '%s %s' "${line#* }" "${line%% *}"; exit 0
    fi ;;
esac
case "$fmt" in
  *redirect_url*)
    # Only an instance awaiting setup redirects the ROOT to the wizard.
    case "$url" in
      *//*/) printf '%s' "${FAKE_REDIRECT_ROOT:-}" ;;
      *)     printf '' ;;
    esac
    ;;
  *)
    case "$url" in
      */login) printf '%s' "${FAKE_HTTP_LOGIN:-200}" ;;
      */setup) printf '%s' "${FAKE_HTTP_SETUP:-200}" ;;
      *)       printf '%s' "${FAKE_HTTP_ROOT:-200}" ;;
    esac
    ;;
esac
EOF

# kubectl exec — the in-pod module probe; kubectl logs — the portal's boot module report, which is
# what tells an ACTIVATED pack from bytes lying on disk. Everything else is a no-op success.
#
# 🚨 The report DEFAULTS to "all three packs loaded" so the existing red states keep isolating the
# one cause each of them is about. FAKE_NO_MODULE_LOAD is a separate flag rather than an empty
# FAKE_MODULE_LOAD, because an empty value and an unset one are the same thing to the stub — and
# "the report is absent" is a state a test has to be able to set on purpose.
cat > "$STUBS/kubectl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "exec" ]; then
    [ -n "${FAKE_EXEC_FAILS:-}" ] && exit 1
    if [ -n "${FAKE_PROBE_IMAGE_ROOT:-}" ]; then
      # Exercise the CLI's actual in-pod probe against a temporary image layout.
      # Only replace the container's absolute /app path with this test's root.
      previous=""; script=""
      for arg in "$@"; do
        [ "$previous" = "-c" ] && script="$arg"
        previous="$arg"
      done
      script="$(printf '%s' "$script" | sed "s@/app/modules@$FAKE_PROBE_IMAGE_ROOT/modules@g")"
      Modules__Root="$FAKE_PROBE_DATA_ROOT" sh -c "$script" sh "${!#}"
      exit $?
    fi
    # 🚨 Report ONLY the modules the probe actually asked about — the real in-pod script loops over
    # the list it is handed as its last argument, so a pack the caller does not name is a pack
    # nothing looks at. Echoing the whole fixture instead made "a missing <pack> is caught" pass for
    # a pack that was not in VIEW_PACK_MODULES at all: a control that could not fail.
    packs=" ${!#} "
    printf '%s\n' "${FAKE_MODULES:-}" | while IFS= read -r line; do
      case "$line" in
        module=*)
          name="${line#module=}"; name="${name%% *}"
          case "$packs" in *" $name "*) printf '%s\n' "$line" ;; esac ;;
        ?*) printf '%s\n' "$line" ;;
      esac
    done
    exit 0
  fi
  if [ "$a" = "logs" ]; then
    [ -n "${FAKE_NO_MODULE_LOAD:-}" ] && exit 0
    if [ -n "${FAKE_MODULE_LOAD:-}" ]; then printf '%s\n' "$FAKE_MODULE_LOAD"; exit 0; fi
    for m in MeshWeaver.Blazor.Views MeshWeaver.Blazor.Graph MeshWeaver.Blazor.EntityViews; do
      printf '[ModuleLoad] %s ← /app/modules/%s/%s.dll (source=appsettings, mvid=…, written=…)\n' "$m" "$m" "$m"
    done
    exit 0
  fi
done
exit 0
EOF

chmod +x "$STUBS"/colima "$STUBS"/curl "$STUBS"/kubectl
export PATH="$STUBS:$PATH"

# 🚨 THREE packs, not two: EntityViews joined VIEW_PACK_MODULES because a portal missing it can
# draw no input control at all, and check 3 was calling that portal usable (Plugins#1483).
PACKS_PRESENT='module=MeshWeaver.Blazor.Views present
module=MeshWeaver.Blazor.Graph present
module=MeshWeaver.Blazor.EntityViews present'

# Run `memex-local verify [$VERIFY_FLAGS]` in a given state, leaving output in OUT and status in RC.
# 🚨 Not `OUT=$(run_verify …)`: a command substitution is a SUBSHELL, so an RC assigned inside one
# never reaches the caller — the first draft of this file did exactly that and every assertion read
# a stale RC=0, i.e. the suite reported "exited 0" for runs that had exited 1. A test harness that
# cannot see the exit code it is asserting on is the same defect as the gate it is testing.
OUT=""
VERIFY_FLAGS=""
run_verify() {
  # shellcheck disable=SC2086  # VERIFY_FLAGS is a deliberate word-split of flags under test
  OUT="$(env "$@" "$CLI" verify $VERIFY_FLAGS 2>&1)"; RC=$?
}

# A red state must EXIT NON-ZERO and SAY WHAT TO DO. "It failed" without a remedy sends the
# developer to the source; that is the whole complaint in MeshWeaver#2367.
reports() {
  local what="$1" phrase="$2"; shift 2
  local out
  run_verify "$@"; out="$OUT"
  if [ "$RC" -eq 0 ]; then bad "$what" "exited 0 — it should have reported a problem. Said: $out"; return; fi
  case "$out" in
    *"$phrase"*) ;;
    *) bad "$what" "failed, but never said '${phrase}'. Said: ${out}"; return ;;
  esac
  case "$out" in
    *Remedy:*) ok "$what" ;;
    *) bad "$what" "reported the problem but named no remedy: ${out}" ;;
  esac
}

echo "── the verification can FAIL (each red state, with a remedy) ─────"

reports "a 503 portal is not 'reachable'" "HTTP 503" \
  FAKE_HTTP_ROOT=503 FAKE_HTTP_LOGIN=503 FAKE_MODULES="$PACKS_PRESENT"

reports "no answer at all is reported" "did NOT answer" \
  FAKE_HTTP_ROOT=000 FAKE_HTTP_LOGIN=000 FAKE_MODULES="$PACKS_PRESENT"

reports "a deleted login page is caught" "NOT ROUTED" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=404 FAKE_MODULES="$PACKS_PRESENT"

# 🚨 The single most common red state a developer meets, and the one §14 misnamed. `up` and
# `update` both restart the launchd port-forward and go STRAIGHT into the verification, so the
# probes routinely arrive before :8443 is bound. Real curl writes '000' and exits non-zero, the
# fallback appended a second '000', and '000000' fell through every arm of the case statement to
# the generic "that is not a serving portal" — which names the INGRESS. The developer is then sent
# to `memex-local logs` to read a healthy pod, for a socket that is missing on their own Mac.
reports "a connection failure is 'no answer', not a serving-portal fault" "did NOT answer" \
  FAKE_CURL_FAILS=1 FAKE_MODULES="$PACKS_PRESENT"

run_verify FAKE_CURL_FAILS=1 FAKE_MODULES="$PACKS_PRESENT"
case "$OUT" in
  *000000*) bad "a connection failure reports ONE status, not a doubled one" \
              "reported HTTP 000000 — probe_http concatenated curl's own '000' with its fallback: $OUT" ;;
  *) ok "a connection failure reports ONE status, not a doubled one" ;;
esac
case "$OUT" in
  *port-forward*) ok "a connection failure names the port-forward as the remedy" ;;
  *) bad "a connection failure names the port-forward as the remedy" \
       "nothing is listening on the host; sending the developer at the ingress wastes the session: $OUT" ;;
esac

# 🚨 Check 2 must not diagnose the sign-in ROUTE when nothing answered at all — it cannot know
# anything about /login through a transport that is not there, and "Remedy: memex-local logs"
# sends the developer to a healthy pod for a second time in the same output. One cause must
# produce one diagnosis; the transport is check 1's to name and check 2 defers to it.
case "$OUT" in
  *"/login answered HTTP 000"*) bad "a connection failure does not also indict /login" \
       "check 2 judged the sign-in route through a transport that never connected: $OUT" ;;
  *) ok "a connection failure does not also indict /login" ;;
esac

# ── an instance AWAITING FIRST-RUN SETUP ────────────────────────────────────────
# 🚨 It has no mesh, therefore no view packs, so every check below would condemn a portal that is
# working exactly as designed — a false RED on the first path a new user takes. verify_usable must
# recognise the state and say what to do about it.
# `reports` is for RED states — it demands a non-zero exit. Awaiting setup is a green state with
# an instruction, so it is asserted directly.
run_verify FAKE_HTTP_ROOT=302 FAKE_REDIRECT_ROOT="https://memex.localhost:8443/setup" \
  FAKE_HTTP_SETUP=200 FAKE_MODULES=""
if [ "$RC" -eq 0 ]; then ok "awaiting setup exits 0 — it is a state, not a failure"
else bad "awaiting setup exits 0 — it is a state, not a failure" "exited $RC: $OUT"; fi
case "$OUT" in
  *"AWAITING FIRST-RUN SETUP"*) ok "awaiting setup is reported, not condemned" ;;
  *) bad "awaiting setup is reported, not condemned" "said nothing about setup: $OUT" ;;
esac
case "$OUT" in
  *"memex-local setup"*) ok "awaiting setup points at the command that answers it" ;;
  *) bad "awaiting setup points at the command that answers it" "named no next step: $OUT" ;;
esac

# 🚨 THE NEGATIVE CONTROL, and it is not hypothetical: the first draft of this probe asked only
# "does /setup answer 200", and a CONFIGURED portal answers 200 there too — its Blazor SPA fallback
# serves almost any path. Every red state below then short-circuited into "awaiting setup" and the
# whole verification passed on a broken portal. The root REDIRECT is what discriminates.
run_verify FAKE_HTTP_ROOT=200 FAKE_HTTP_SETUP=200 FAKE_MODULES=""
case "$OUT" in
  *"AWAITING FIRST-RUN SETUP"*)
    bad "a configured portal is NOT mistaken for one awaiting setup" \
        "/setup answering 200 through the SPA fallback was read as setup mode: $OUT" ;;
  *) ok "a configured portal is NOT mistaken for one awaiting setup" ;;
esac
if [ "$RC" -ne 0 ]; then ok "…and its missing view packs are still caught"
else bad "…and its missing view packs are still caught" "exited 0 on a portal with no view packs: $OUT"; fi

reports "a missing view pack is caught" "MeshWeaver.Blazor.Views" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views missing
module=MeshWeaver.Blazor.Graph present'

reports "both view packs missing is caught" "ToString()" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views missing
module=MeshWeaver.Blazor.Graph missing'

# 🚨 The pack whose absence this check could not see (Plugins#1483). EntityViews is every input
# control in the product — text, number, date, choice, plus the Editor/EditForm/Property skins — so
# a portal without it can be read and not operated: no quiz can be answered, no coupon redeemed, no
# dialog field filled in. It was not in VIEW_PACK_MODULES, so this fixture's `missing` line was
# simply ignored and the run went green.
reports "a missing EntityViews is caught — a portal nobody can type into is not usable" \
  "MeshWeaver.Blazor.EntityViews" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views present
module=MeshWeaver.Blazor.Graph present
module=MeshWeaver.Blazor.EntityViews missing'

reports "landed-but-pending-restart is not green" "restart is PENDING" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES="$PACKS_PRESENT
pending-restart=yes"

# 🚨 The check that cannot read its own input must FAIL, never pass quietly. An unreadable pod
# used to be indistinguishable from a healthy one, which is the skip-trapdoor shape AGENTS.md bans.
reports "an unreadable pod fails the check, not passes it" "verified NOTHING" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 FAKE_EXEC_FAILS=1

# 🚨 THE STATE THIS CHECK USED TO CALL GREEN (Plugins#1483). The pack resolves on disk — it is in
# the image's own modules/ folder — and the running process never asked for it, so every control it
# draws still renders as its ToString(). "Resolvable" and "loaded" are different questions, and the
# probe was printing the answer to the first under the name of the second. The boot module report
# is what separates them, and it must be READ, not assumed.
reports "a pack on disk but NOT in the boot report is not green" "NOT LOADED" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 FAKE_MODULES="$PACKS_PRESENT" \
  FAKE_MODULE_LOAD='[ModuleLoad] MeshWeaver.Blazor.Views ← /app/MeshWeaver.Blazor.Views.dll (source=appsettings)
[ModuleLoad] MeshWeaver.Blazor.Graph ← /data/modules/MeshWeaver.Blazor.Graph@ab/MeshWeaver.Blazor.Graph.dll (source=store)'

# 🚨 And the same rule one level up: with NO boot report visible the check learned nothing about
# activation, and "learned nothing" is never a pass — the skip-trapdoor shape AGENTS.md bans, in the
# one place where the evidence is a log that can scroll away.
reports "no boot report means the check FAILS, never passes" "verified nothing" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 FAKE_MODULES="$PACKS_PRESENT" FAKE_NO_MODULE_LOAD=1

# 🚨 "Still installing" must read differently from "will never arrive" — and must still not be a
# success, because the portal cannot render at the moment the command returns. With a wait budget
# and no `[DefaultInstall] reconciled` line in the log, that is the state, and the message has to
# say so rather than accusing the install of having failed.
VERIFY_FLAGS="--wait 1"
reports "an install still in progress says so, and is still not green" "still installing" \
  FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views missing
module=MeshWeaver.Blazor.Graph missing'
# 🚨 …and it is a DISTINCT status from "broken" (first-run walk-through, 2026-10-27): `up` and
# `update` used to read this 1 and die with "NOT USABLE / err" on a portal that was honestly still
# installing its packages and finished minutes later by itself. 2 is what lets the two callers
# print one calm line instead, while a genuine red (1) still dies.
run_verify FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views missing
module=MeshWeaver.Blazor.Graph missing'
if [ "$RC" -eq 2 ]; then ok "'still installing' exits 2 — distinct from a broken portal's 1"
else bad "'still installing' exits 2 — distinct from a broken portal's 1" "exited $RC: $OUT"; fi
VERIFY_FLAGS=""
# The negative control for the status: a portal whose reconcile HAS reported and still lacks a pack
# is broken, not installing, and must keep exiting 1 — otherwise every red would read as "not yet".
run_verify FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES='module=MeshWeaver.Blazor.Views missing
module=MeshWeaver.Blazor.Graph missing'
if [ "$RC" -eq 1 ]; then ok "a settled missing pack still exits 1, never 2"
else bad "a settled missing pack still exits 1, never 2" "exited $RC: $OUT"; fi

echo "── …and a green run is reachable (so the above is not vacuous) ───"

run_verify FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 FAKE_MODULES="$PACKS_PRESENT"
if [ "$RC" -ne 0 ]; then
  bad "a healthy portal verifies green" "exited ${RC}: ${OUT}"
elif case "$OUT" in *"view packs loaded"*) false ;; *) true ;; esac; then
  bad "a healthy portal verifies green" "no 'view packs loaded' line in: ${OUT}"
else
  ok "a healthy portal verifies green"
fi

# MeshWeaver#6025: Modules__Root=/data does not move image DLLs out of /app/modules.
# Run the real probe body with a temporary /app substitute; the ordinary module
# fixture above would pass even if the CLI never searched the image directory.
image_root="$STUBS/image"; data_root="$STUBS/data"
mkdir -p "$data_root" "$image_root/modules"
for module in MeshWeaver.Blazor.Views MeshWeaver.Blazor.Graph MeshWeaver.Blazor.EntityViews; do
  mkdir -p "$image_root/modules/$module"
  : > "$image_root/modules/$module/$module.dll"
done
run_verify FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_PROBE_IMAGE_ROOT="$image_root" FAKE_PROBE_DATA_ROOT="$data_root"
if [ "$RC" -eq 0 ] && [[ "$OUT" == *"view packs loaded:"* ]]; then
  ok "image view packs are found when Modules__Root points to empty /data"
else
  bad "image view packs are found when Modules__Root points to empty /data" "exited $RC: $OUT"
fi

# A 302 to the sign-in page is the NORMAL anonymous response — treating it as red would make the
# gate fire on every healthy install and get it deleted within a day.
run_verify FAKE_HTTP_ROOT=302 FAKE_HTTP_LOGIN=200 FAKE_MODULES="$PACKS_PRESENT"
if [ "$RC" -eq 0 ]; then ok "a 302 to sign-in is healthy, not a failure"
else bad "a 302 to sign-in is healthy, not a failure" "exited ${RC}: ${OUT}"; fi

echo "── argument handling ─────────────────────────────────────────────"

out="$(env FAKE_MODULES="$PACKS_PRESENT" "$CLI" verify --nope 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then bad "an unknown verify flag refuses" "exited 0: $out"
else case "$out" in *"unknown flag"*) ok "an unknown verify flag refuses" ;;
     *) bad "an unknown verify flag refuses" "refused without saying why: $out" ;; esac; fi

out="$(env FAKE_MODULES="$PACKS_PRESENT" "$CLI" verify --wait forever 2>&1)"; rc=$?
if [ "$rc" -eq 0 ]; then bad "--wait must be numeric" "exited 0: $out"
else case "$out" in *"whole seconds"*) ok "--wait must be numeric" ;;
     *) bad "--wait must be numeric" "refused without saying why: $out" ;; esac; fi

echo "── the help text is TEXT, not code ───────────────────────────────"

# 🚨 `cmd_help` is `cat <<EOF` — an UNQUOTED heredoc, so a backtick in the prose is COMMAND
# SUBSTITUTION. The usage text mentioned the autoroll `main` tag, and `main` is this script's own
# entry function: `memex-local help` re-entered main → cmd_help → main → … forking on every level.
# `memex-local help` was an unbounded fork bomb on main until MeshWeaver#2367, and nothing noticed
# because nothing in CI ever ran this script.
#
# Asserted STATICALLY, not by running `help` and waiting: a regression here HANGS, and a hang is not
# a failure signal — a suite that waits for it just times out with nothing to read. (The delimiter
# cannot simply be quoted: the text interpolates ${HOSTNAME_LOCAL}, ${HOST_PORT}, ${E2E_PORT}.)
heredoc="$(awk '/^  cat <<EOF$/ { on=1; next } on && /^EOF$/ { exit } on' "$CLI")"
bare="$(printf '%s\n' "$heredoc" | grep -c '[^\\]`' || true)"
if [ "$bare" -eq 0 ]; then ok "no unescaped backtick in the help heredoc (it would re-enter main())"
else bad "no unescaped backtick in the help heredoc" \
  "${bare} line(s) run a command instead of printing it: $(printf '%s\n' "$heredoc" | grep -n '[^\\]`')"; fi

echo "── macOS bash 3.2 safety (the runner is bash 5 — assert it statically) ──"

# 🚨 This tool runs ONLY on macOS, whose /bin/bash is 3.2, where `set -u` treats "${x[@]}" on an
# EMPTY array as an unbound variable and kills the script. CI runs bash 5, which tolerates it — so a
# runner can never reach this by executing the code, and the assertion has to be static or it does
# not exist. It was not theoretical: helm_deploy expanded next_args/plugin_args unguarded, both of
# which are empty on the paths the script itself calls normal (--from-acr, no plugin checkout), so
# the deploy died on "unbound variable" for them.
# The safe form ${x[@]+"${x[@]}"} CONTAINS the unsafe spelling, so lines carrying the guard marker
# `[@]+"` are dropped along with whole-line comments, and whatever still matches is unguarded. (A
# line holding a guarded AND an unguarded expansion would slip through; grep beats a portable-regex
# argument with sed for a check that has to behave identically on BSD and GNU. "$@" is a special
# parameter, not an array, and is always safe.)
unsafe="$(grep -vE '^[[:space:]]*#' "$CLI" \
  | grep -v '\[@\]+"' \
  | grep -E '"\$\{[A-Za-z_][A-Za-z0-9_]*\[@\]\}"' || true)"
if [ -z "$unsafe" ]; then ok 'no unguarded "${array[@]}" (bash 3.2 + set -u would abort)'
else bad 'no unguarded "${array[@]}"' "use \${x[@]+\"\${x[@]}\"} on: ${unsafe}"; fi

echo "── up/update actually RUN the verification ───────────────────────"

# The whole point of MeshWeaver#2367 is that these two reported success on an unusable portal.
# Deleting the call is the easy regression, and it leaves no trace anywhere else.
for c in cmd_up cmd_update; do
  # No `{` in the pattern: it opens an interval in ERE, and awk implementations disagree about
  # whether `\{` is an error, a warning or a literal. `^cmd_up\(\)` is unambiguous everywhere.
  body="$(awk -v f="^${c}\\\\(\\\\)" '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
  case "$body" in
    *"verify_usable --wait"*) ok "${c} runs the usability verification" ;;
    *) bad "${c} runs the usability verification" "no verify_usable call in ${c}()" ;;
  esac
  # 🚨 …and reads its THREE-WAY answer. Status 2 ("still installing") must reach ONE calm line and
  # a clean exit, never the `die "… NOT USABLE …"` a genuine red gets — that die on a portal that
  # finished by itself minutes later is what the first-run walk-through (2026-10-27) met.
  case "$body" in
    *"2) still_installing_note; return 0 ;;"*) ok "${c} treats 'still installing' (2) as a calm state, not NOT USABLE" ;;
    *) bad "${c} treats 'still installing' (2) as a calm state, not NOT USABLE" "no status-2 arm in ${c}()" ;;
  esac
  case "$body" in
    *"NOT USABLE"*) ok "${c} still dies on a genuine red (1)" ;;
    *) bad "${c} still dies on a genuine red (1)" "no NOT USABLE die left in ${c}()" ;;
  esac
  # And both hand the person INTO the wizard — one shared line, then cmd_setup with the token in
  # the URL — when the portal is waiting to be set up. `update` used to end on "update complete"
  # and leave the person to find the token themselves.
  case "$body" in
    *"awaiting_setup"*"hand_into_setup"*) ok "${c} hands an instance awaiting setup into the wizard" ;;
    *) bad "${c} hands an instance awaiting setup into the wizard" "no awaiting_setup → hand_into_setup in ${c}()" ;;
  esac
done
body="$(awk -v f='^hand_into_setup\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *cmd_setup*) ok "the hand-off runs cmd_setup (URL with the token, opened)" ;;
  *) bad "the hand-off runs cmd_setup (URL with the token, opened)" "$body" ;;
esac
body="$(awk -v f='^still_installing_note\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *"finishes by itself"*"memex-local verify"*) ok "the still-installing line says it finishes by itself and how to re-check" ;;
  *) bad "the still-installing line says it finishes by itself and how to re-check" "$body" ;;
esac

echo "── first-run copy: the key is optional, the token is in the link ──"

# cmd_setup is what `up`/`update` hand into; what it prints is the ONLY guidance a person has
# before the page. The walk-through stalled twice on exactly these two words: "token" (where is
# it?) and "key" (do I need one?).
body="$(awk -v f='^cmd_setup\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *"OPTIONAL"*"free plan"*) ok "cmd_setup says the Registration key is optional and empty means the free plan" ;;
  *) bad "cmd_setup says the Registration key is optional and empty means the free plan" "not in cmd_setup()" ;;
esac
case "$body" in
  *"already in that URL"*) ok "cmd_setup says the token is already in the link it opens" ;;
  *) bad "cmd_setup says the token is already in the link it opens" "not in cmd_setup()" ;;
esac
case "$body" in
  *"already runs"*"pre-selected"*) ok "cmd_setup names the deployment's own PostgreSQL as the pre-selected database" ;;
  *) bad "cmd_setup names the deployment's own PostgreSQL as the pre-selected database" "not in cmd_setup()" ;;
esac

# The page-side half of the token hint: the portal renders "On this install, run `memex-local
# setup`" from InstanceSetup:TokenCommand, which the TRACKED defaults layer carries so every install
# gets it on `brew upgrade` (the generated overlay never reaches existing installs).
DEFAULTS="$HERE/../share/values.local.defaults.yaml"
if grep -q '^    InstanceSetup__TokenCommand: "memex-local setup"$' "$DEFAULTS"; then
  ok "values.local.defaults.yaml names 'memex-local setup' as the token command the setup page shows"
else bad "values.local.defaults.yaml names 'memex-local setup' as the token command the setup page shows" "$(grep -n TokenCommand "$DEFAULTS")"; fi
# …and says this install runs on a Mac, which the wizard's package step reads
# (InstanceSetup:HostPlatform) to pre-check the Mac-only packages (Google, iMessage, WhatsApp).
if grep -q '^    InstanceSetup__HostPlatform: "mac"$' "$DEFAULTS"; then
  ok "values.local.defaults.yaml declares InstanceSetup__HostPlatform: mac for the package step"
else bad "values.local.defaults.yaml declares InstanceSetup__HostPlatform: mac for the package step" "$(grep -n HostPlatform "$DEFAULTS")"; fi
# …and keeps each person's Claude Code login on the persisted /data hostPath: the chart default
# (empty) puts it on the container's writable layer, where a restart or an update deletes it.
if grep -q '^    ClaudeCode__ConfigDirRoot: "/data/' "$DEFAULTS"; then
  ok "values.local.defaults.yaml keeps Claude Code logins under the persisted /data"
else bad "values.local.defaults.yaml keeps Claude Code logins under the persisted /data" "$(grep -n ClaudeCode__ConfigDirRoot "$DEFAULTS")"; fi

echo "── a gate's own INPUT must be reachable (static — needs a live pod) ──"

# 🚨 §14 decides the boot reconcile has SETTLED by grepping the pod log for
# `[DefaultInstall] reconciled`. That call is LogInformation on a MeshWeaver.PluginCatalog.*
# category, and the portal image's appsettings.json caps the whole `MeshWeaver` prefix at Warning
# — so the line never reaches stdout on ANY install. The wait could therefore never settle early:
# it burned its full --wait budget (600 s on `update`) and then reported "the boot reconcile has
# not reported completion", which is a statement about the LOGGING CONFIG, not about the install.
# apply_logging set only Logging__LogLevel__Default, and a Default override does not lift a more
# specific prefix. Same defect class as the unreadable pod above: the check could not read its own
# input. Asserted statically — proving it dynamically needs a running portal.
body="$(awk -v f='^apply_logging\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *Logging__LogLevel__MeshWeaver.PluginCatalog=Information*)
    ok "apply_logging lifts the category the DefaultInstall probe greps" ;;
  *) bad "apply_logging lifts the category the DefaultInstall probe greps" \
       "appsettings caps 'MeshWeaver' at Warning, so [DefaultInstall] reconciled is suppressed and the wait can never settle: ${body}" ;;
esac

# 🚨 `launchctl bootstrap` returns when launchd has ACCEPTED the job, not when the kubectl
# port-forward inside it has bound the socket. Both cmd_up and cmd_update go straight from
# install_launchd into verify_usable, so the verification routinely probes a socket that does not
# exist yet and reports a portal that is in fact fine. Waiting on the port is waiting on the
# actual precondition — and any HTTP status at all, 503 included, proves the socket is bound and
# is check 1's business to judge, so the wait cannot mask a genuinely broken portal.
body="$(awk -v f='^install_launchd\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *wait_port_forward*) ok "install_launchd waits for the socket to actually bind" ;;
  *) bad "install_launchd waits for the socket to actually bind" \
       "it returns as soon as launchd accepts the job, and every caller verifies immediately after: ${body}" ;;
esac

echo "── registry mode is a state machine over ONE file ────────────────"

# `memex-local registry` decides where a local install gets its plugins from — its own checkout
# (which can never land a module binary, MeshWeaver#2417) or a remote registry — by writing or
# removing ~/.memex-local/registry.yaml. Driven through the whole cycle against a scratch home; a
# secret that is printed back, a wrong-shaped key that is accepted, or a file readable by everyone
# are each a defect this suite exists to catch.
RHOME="$STUBS/home"
reg() { OUT="$(env MEMEX_LOCAL_HOME="$RHOME" "$CLI" registry "$@" 2>&1)"; RC=$?; }

reg status
if [ "$RC" -eq 0 ] && case "$OUT" in *SELF-REGISTRY*) true ;; *) false ;; esac; then
  ok "a fresh install reports self-registry mode"
else bad "a fresh install reports self-registry mode" "exited ${RC}: ${OUT}"; fi

# No key is the DEFAULT: an open registration the registry enrols into its default plan (the free
# tier). The file must then carry NO secrets block at all — an empty PluginCatalog__BootstrapKey
# would still render into the chart's secret and read as "a key was given".
reg https://memex.example.test --id open-box
rfile="$RHOME/registry.yaml"
if [ "$RC" -eq 0 ] && case "$OUT" in *"OPEN registration"*) true ;; *) false ;; esac; then
  ok "a registry URL without a key is an OPEN (free-tier) registration"
else bad "a registry URL without a key is an OPEN (free-tier) registration" "exited ${RC}: ${OUT}"; fi
if [ -f "$rfile" ] && ! grep -q "PluginCatalog__BootstrapKey\|^secrets:" "$rfile"; then
  ok "an open registration writes no secrets block"
else bad "an open registration writes no secrets block" "$(cat "$rfile" 2>/dev/null)"; fi
reg status
case "$OUT" in *"OPEN"*"free tier"*) ok "status names the open registration and the free tier" ;;
  *) bad "status names the open registration and the free tier" "$OUT" ;; esac
reg off >/dev/null 2>&1 || true

reg https://memex.example.test --key mwi_this-is-an-instance-key
if [ "$RC" -ne 0 ] && case "$OUT" in *"REGISTRATION key"*) true ;; *) false ;; esac; then
  ok "an instance key (mwi_) is refused by name, not by a 401 on first boot"
else bad "an instance key (mwi_) is refused by name" "exited ${RC}: ${OUT}"; fi

reg not-a-url --key mwr_x
if [ "$RC" -ne 0 ] && case "$OUT" in *"expected a URL"*) true ;; *) false ;; esac; then
  ok "a non-URL first argument refuses"
else bad "a non-URL first argument refuses" "exited ${RC}: ${OUT}"; fi

reg https://memex.example.test --key mwr_x --id "Not Valid"
if [ "$RC" -ne 0 ] && case "$OUT" in *"--id must be"*) true ;; *) false ;; esac; then
  ok "an instance id outside the registry's alphabet refuses"
else bad "an instance id outside the registry's alphabet refuses" "exited ${RC}: ${OUT}"; fi

reg https://memex.example.test/ --key mwr_abcdefghijklmnop --id my-box
if [ "$RC" -eq 0 ] && [ -f "$rfile" ]; then ok "registry <url> --key --id writes the registry file"
else bad "registry <url> --key --id writes the registry file" "exited ${RC}: ${OUT}"; fi
if grep -q 'registryUrl: "https://memex.example.test"$' "$rfile" 2>/dev/null; then
  ok "the URL is stored without its trailing slash"
else bad "the URL is stored without its trailing slash" "$(cat "$rfile" 2>/dev/null)"; fi
if grep -q 'instanceId: "my-box"$' "$rfile" 2>/dev/null \
   && grep -q 'PluginCatalog__BootstrapKey: "mwr_abcdefghijklmnop"$' "$rfile" 2>/dev/null \
   && grep -q '^pluginCatalog:$' "$rfile" 2>/dev/null && grep -q '^secrets:$' "$rfile" 2>/dev/null; then
  ok "the file carries pluginCatalog.{registryUrl,instanceId} and the bootstrap-key secret"
else bad "the file carries pluginCatalog.{registryUrl,instanceId} and the bootstrap-key secret" "$(cat "$rfile" 2>/dev/null)"; fi
# 🚨 WITHOUT --id the file must carry NO instanceId, because the portal's first-run wizard asks for
# the name and mints the guid it registers under. An id here is deployment configuration, which
# OUTRANKS the instance manifest — so a defaulted <user>-<host> would let the wizard ask, register a
# guid, and then be silently overridden by a value the operator never chose. Ids are claimed
# globally and never re-issued, so guessing one is a permanent claim made on their behalf.
reg https://memex.example.test
if [ "$RC" -eq 0 ] && [ -f "$rfile" ]; then ok "registry <url> with no --id still writes the file"
else bad "registry <url> with no --id still writes the file" "exited ${RC}: ${OUT}"; fi
if grep -q 'instanceId:' "$rfile" 2>/dev/null; then
  bad "no --id leaves the instance id to the wizard" "the file pre-claims an id: $(cat "$rfile" 2>/dev/null)"
else ok "no --id leaves the instance id to the wizard"; fi
if grep -q 'registryUrl: "https://memex.example.test"$' "$rfile" 2>/dev/null; then
  ok "…and still records the registry the wizard should default to"
else bad "…and still records the registry the wizard should default to" "$(cat "$rfile" 2>/dev/null)"; fi

# Restore the pinned-id file for the mode/status assertions that follow.
reg https://memex.example.test/ --key mwr_abcdefghijklmnop --id my-box

case "$(ls -l "$rfile" 2>/dev/null | cut -c1-10)" in
  -rw-------) ok "the registry file is 0600 (it holds a secret)" ;;
  *) bad "the registry file is 0600 (it holds a secret)" "$(ls -l "$rfile" 2>/dev/null)" ;;
esac

reg status
if [ "$RC" -eq 0 ] && case "$OUT" in *"REGISTRY MODE"*"my-box"*) true ;; *) false ;; esac; then
  ok "status reports registry mode and the instance id"
else bad "status reports registry mode and the instance id" "exited ${RC}: ${OUT}"; fi
case "$OUT" in
  *mwr_abcdefghijklmnop*) bad "status never prints the bootstrap key" "$OUT" ;;
  *) ok "status never prints the bootstrap key" ;;
esac

# In registry mode a missing view pack must send the developer to the REGISTRY (grants, the key),
# not to a plugins checkout this install no longer mounts.
reports "in registry mode a missing pack names the registry, not a checkout" "memex.example.test" \
  MEMEX_LOCAL_HOME="$RHOME" FAKE_HTTP_ROOT=200 FAKE_HTTP_LOGIN=200 \
  FAKE_MODULES="module=MeshWeaver.Blazor.Views missing"

reg off
if [ "$RC" -eq 0 ] && [ ! -f "$rfile" ]; then ok "registry off removes the file"
else bad "registry off removes the file" "exited ${RC}: ${OUT}"; fi
reg status
case "$OUT" in *SELF-REGISTRY*) ok "after registry off the install is back in self-registry mode" ;;
  *) bad "after registry off the install is back in self-registry mode" "$OUT" ;; esac

reg --bogus
if [ "$RC" -ne 0 ]; then ok "an unknown registry argument refuses"
else bad "an unknown registry argument refuses" "exited 0: $OUT"; fi

# Static: the two halves of the mode switch. helm_deploy must layer the registry file in one mode
# and the self-registry blanking layer in the other; up/update must default to the CI-built image
# in registry mode — a source build there would run a portal the registry never baked against.
body="$(awk -v f='^helm_deploy\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
case "$body" in
  *'-f "$REGISTRY_FILE"'*"values.local.self-registry.yaml"*)
    ok "helm_deploy layers the registry file OR the self-registry defaults, by mode" ;;
  *) bad "helm_deploy layers the registry file OR the self-registry defaults, by mode" "$body" ;;
esac
# MeshWeaver.Deploy#65: registry mode also layers the tracked self-update layer (public GHCR, no
# credential, canPatch) BEFORE the per-install registry file, so that file and the overlay still win.
case "$body" in
  *"values.local.registry-mode.yaml"*'-f "$REGISTRY_FILE"'*)
    ok "helm_deploy layers the registry-mode self-update values before the registry file" ;;
  *) bad "helm_deploy layers the registry-mode self-update values before the registry file" "$body" ;;
esac
SHARE_DIR_T="$(cd "$(dirname "$CLI")/../share" && pwd)"
if grep -q '^  registry: "ghcr.io"' "$SHARE_DIR_T/values.local.registry-mode.yaml" \
   && grep -q '^  registryIsPublic: true' "$SHARE_DIR_T/values.local.registry-mode.yaml" \
   && grep -q '^  canPatch: true' "$SHARE_DIR_T/values.local.registry-mode.yaml"; then
  ok "the registry-mode layer self-updates from public ghcr.io and may patch itself"
else bad "the registry-mode layer self-updates from public ghcr.io and may patch itself" "$(cat "$SHARE_DIR_T/values.local.registry-mode.yaml")"; fi
# 🚨 In registry mode the chart's installByDefault ["Plugins/*"] must be CLEARED (2026-10-27, the
# maintainer's laptop): the registry source is named by its URL, so the chart's pattern names a
# source the install does not have — `[DefaultInstall] 1 InstallByDefault pattern(s) name a source
# this installation does not have: [Plugins/*]` — while overriding the wizard's own selection with a
# wildcard. The wizard's manifest decides; self-registry mode keeps its per-source "<name>/*" entries.
# shellcheck disable=SC2016  # the single-quoted text is the source being searched for
case "$body" in
  *'mode_args=(-f "$share_dir/values.local.registry-mode.yaml" -f "$REGISTRY_FILE" --set-json '"'"'pluginCatalog.installByDefault=[]'"'"')'*)
    ok "helm_deploy clears the chart's installByDefault in registry mode (the wizard decides)" ;;
  *) bad "helm_deploy clears the chart's installByDefault in registry mode (the wizard decides)" "no --set-json clear in the registry_mode arm: $body" ;;
esac
# shellcheck disable=SC2016  # the single-quoted text is the source being searched for
case "$body" in
  *'--set "pluginCatalog.installByDefault[$i]=$n/*"'*)
    ok "helm_deploy still assembles the per-source installByDefault entries for self-registry mode" ;;
  *) bad "helm_deploy still assembles the per-source installByDefault entries for self-registry mode" "$body" ;;
esac
# The rendered proof, when helm is on PATH (the Linux CI lane installs it; a Mac without helm says
# so rather than passing): with the clear, NO PluginCatalog__InstallByDefault__N key reaches the
# ConfigMap; without it, the chart's own entry does — so the control proves the probe can see one.
if command -v helm >/dev/null 2>&1; then
  CHART="$HERE/../../helm"; REGTEST="$STUBS/registry-mode-values.yaml"
  printf 'pluginCatalog:\n  registryUrl: "https://registry.example"\n' > "$REGTEST"
  render() { helm template memex "$CHART" -f "$CHART/values.yaml" -f "$HERE/../share/values.local.defaults.yaml" -f "$REGTEST" "$@" 2>&1; }
  with_clear="$(render --set-json 'pluginCatalog.installByDefault=[]' | grep -c 'PluginCatalog__InstallByDefault__' || true)"
  without_clear="$(render | grep -c 'PluginCatalog__InstallByDefault__' || true)"
  if [ "$without_clear" -ge 1 ] && [ "$with_clear" -eq 0 ]; then
    ok "rendered: registry mode with the clear emits no InstallByDefault key (control without it: $without_clear)"
  else
    bad "rendered: registry mode with the clear emits no InstallByDefault key" "with clear: $with_clear key(s); without: $without_clear"
  fi
  fh="$(render -f "$HERE/../share/values.local.fleet-host.yaml" --set-json 'pluginCatalog.installByDefault=[]')"
  # (here-strings, not printf | grep -q: under pipefail an early-exiting grep SIGPIPEs the printf)
  if grep -q 'PluginCatalog__InstallByDefault__0: "Plugins/Hosting"' <<<"$fh" \
     && grep -q 'PluginCatalog__InstallPreInstalledPackages: "true"' <<<"$fh"; then
    ok "rendered: the fleet-host template names Plugins/Hosting exactly and keeps the platform baseline"
  else
    bad "rendered: fleet-host template" "$(printf '%s\n' "$fh" | grep -E 'InstallByDefault|InstallPreInstalled' | head -5)"
  fi
else
  printf '  skip  rendered registry-mode InstallByDefault check — helm is not on PATH here (the static check above still ran)\n'
fi
for c in cmd_up cmd_update; do
  body="$(awk -v f="^${c}\\\\(\\\\)" '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
  case "$body" in
    *'registry_mode && image_source="ghcr"'*) ok "${c} defaults to the public GHCR image in registry mode (no Azure sign-in)" ;;
    *) bad "${c} defaults to the public GHCR image in registry mode" "no registry-mode GHCR default in ${c}()" ;;
  esac
done

echo "── Mac host profiles (Doc/Architecture/ReleaseEditions G4) ───────"

prof() { OUT="$(env "$@" MEMEX_LOCAL_HOME="$RHOME" "$CLI" profile 2>&1)"; RC=$?; }
prof MEMEX_PROFILE=mac-studio
case "$RC:$OUT" in 0:*"12 CPU / 32 GiB"*"qwen3.8:27b-mlx"*) ok "mac-studio sizes a 12/32 VM with qwen3.8:27b-mlx" ;;
  *) bad "mac-studio sizes a 12/32 VM with qwen3.8:27b-mlx" "exited $RC: $OUT" ;; esac
case "$OUT" in *"extra:     <none>"*) ok "a mac-studio pulls no extra model: its chat model is qwen3.8 itself" ;;
  *) bad "mac-studio extra model" "$OUT" ;; esac
prof MEMEX_PROFILE=mac-mini
case "$RC:$OUT" in 0:*"6 CPU / 12 GiB"*"qwen3:8b"*) ok "mac-mini sizes a 6/12 VM with qwen3:8b" ;;
  *) bad "mac-mini sizes a 6/12 VM with qwen3:8b" "exited $RC: $OUT" ;; esac
# No profile: the model follows the host's memory — qwen3.8 on Apple Silicon with >= 32 GiB beside the VM
# (a 48 GB Mac with the default 16 GiB VM), the fallback below that line and on Intel.
prof MEMEX_PROFILE= MEMEX_HOST_MEM_GIB=48 MEMEX_HOST_ARCH=arm64
case "$RC:$OUT" in 0:*"8 CPU / 16 GiB"*"qwen3.8:27b-mlx"*) ok "no profile, 48 GB Apple Silicon: 8/16 VM, default chat model qwen3.8:27b-mlx" ;;
  *) bad "no profile, 48 GB Apple Silicon: 8/16 VM, default chat model qwen3.8:27b-mlx" "exited $RC: $OUT" ;; esac
prof MEMEX_PROFILE= MEMEX_HOST_MEM_GIB=47 MEMEX_HOST_ARCH=arm64
case "$RC:$OUT" in 0:*"model:     qwen3:8b"*) ok "no profile, 47 GB: the fallback qwen3:8b (one GiB under the line)" ;;
  *) bad "no profile, 47 GB: the fallback qwen3:8b" "exited $RC: $OUT" ;; esac
prof MEMEX_PROFILE= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=x86_64
case "$RC:$OUT" in 0:*"model:     qwen3:8b"*) ok "no profile, Intel Mac: the fallback qwen3:8b (MLX needs Apple Silicon)" ;;
  *) bad "no profile, Intel Mac: the fallback qwen3:8b" "exited $RC: $OUT" ;; esac
prof MEMEX_PROFILE=mac-mini MEMEX_COLIMA_MEM=20 MEMEX_OLLAMA_MODEL=none
case "$RC:$OUT" in 0:*"6 CPU / 20 GiB"*"model:     none"*) ok "an explicit MEMEX_COLIMA_MEM / MEMEX_OLLAMA_MODEL beats the profile" ;;
  *) bad "an explicit MEMEX_COLIMA_MEM / MEMEX_OLLAMA_MODEL beats the profile" "exited $RC: $OUT" ;; esac
prof MEMEX_PROFILE=mac-studo
case "$RC:$OUT" in 0:*) bad "an unknown profile refuses (never read as the default)" "exited 0: $OUT" ;;
  *"unknown MEMEX_PROFILE"*) ok "an unknown profile refuses (never read as the default)" ;;
  *) bad "an unknown profile refuses (never read as the default)" "refused without saying why: $OUT" ;; esac

echo "── local model: the host-safe Ollama endpoint, never 403 (2026-11-08) ──"
# REGRESSION for the chat 403 on every install: the portal called http://ollama:11434/v1 and Ollama, bound
# to loopback, refused the Host header `ollama:11434`. ollama_host_admitted states Ollama's rule; the
# endpoint memex-local configures must pass it, and the old one must FAIL it (the negative control that
# proves the rule can say no). `memex-local doctor` re-measures the same pair against the live Ollama.
fn_body() { awk "/^$1\\(\\) \\{/,/^}\$/" "$CLI"; }
lm() { env HOME="$LMH/home" MEMEX_LOCAL_HOME="$LMH/home/.memex-local" MEMEX_LOCAL_LIB=1 PATH="$LMH/stubs:$STUBS:$PATH" "$@"; }
LMH="$(mktemp -d)"; mkdir -p "$LMH/stubs" "$LMH/home/.memex-local"
EP="$(lm bash -c '. "$0"; printf %s "$OLLAMA_ENDPOINT"' "$CLI")"
[ "$EP" = "http://ollama.memex.svc.cluster.local:11434/v1" ] && ok "the portal's Ollama endpoint is the Service's cluster FQDN ($EP)" || bad "endpoint" "$EP"
lm bash -c '. "$0"; ollama_host_admitted "$(url_hostport "$OLLAMA_ENDPOINT")"' "$CLI" \
  && ok "Ollama's loopback Host rule ADMITS the configured endpoint's host (ends in .local)" || bad "endpoint host refused by the rule" "$EP"
lm bash -c '. "$0"; ollama_host_admitted ollama:11434' "$CLI" \
  && bad "the rule admits 'ollama:11434' — the regression this guards would pass unseen" "" \
  || ok "negative control: the rule REFUSES 'ollama:11434' (the 403 every install got)"
for h in 192.168.5.2:11434 localhost:11434 127.0.0.1:11434 ollama.internal:11434 host.lima.internal:11434; do
  lm bash -c '. "$0"; ollama_host_admitted "$1"' "$CLI" "$h" && ok "the rule admits $h" || bad "the rule refuses $h" ""
done
for h in ollama.example.com:11434 8.8.8.8:11434 ollama.memex.svc:11434; do
  lm bash -c '. "$0"; ollama_host_admitted "$1"' "$CLI" "$h" && bad "the rule admits $h" "" || ok "the rule refuses $h"
done
DEF="$HERE/../share/values.local.defaults.yaml"
grep -qx "    OpenAICompatible__Endpoint: \"$EP\"" "$DEF" && ok "the tracked defaults layer carries the same endpoint (existing installs get it on brew upgrade)" \
  || bad "defaults endpoint differs from OLLAMA_ENDPOINT" "$(grep -n OpenAICompatible__Endpoint "$DEF")"
TPL="$HERE/../share/values.local.yaml"
grep -Eq '^ +OpenAICompatible__(Endpoint|Models__0):' "$TPL" && bad "the overlay template still SETS the endpoint/model (an overlay wins over every layer)" "$(grep -n OpenAICompatible "$TPL")" \
  || ok "the overlay template sets no Ollama endpoint or model (the layers below answer them)"
grep -v '^ *#' "$DEF" "$TPL" | grep -q 'ollama:11434' && bad "a values file still names the 403 endpoint ollama:11434" "$(grep -n 'ollama:11434' "$DEF" "$TPL")" || ok "no values file names the short Service name"

# migrate_overlay_llm: the exact stale template lines leave an EXISTING overlay; an owner's choice stays.
OVL="$LMH/home/.memex-local/values.local.yaml"
cat > "$OVL" <<'YAML'
config:
  memex_portal:
    OpenAICompatible__Endpoint: "http://ollama:11434/v1"
    OpenAICompatible__Models__0: "qwen3.6-code"
    OpenAICompatible__DiscoverModels: "false"
ingress:
  host: "memex.localhost"
ollama:
  external:
    enabled: true
    host: "192.168.5.2"
    port: 11434
YAML
OUT="$(lm bash -c 'set -euo pipefail; . "$0"; migrate_overlay_llm; echo MIG_DONE' "$CLI" 2>&1)"
case "$OUT" in *MIG_DONE*) ;; *) bad "migrate_overlay_llm aborted" "$OUT" ;; esac
if ! grep -q 'ollama:11434\|qwen3.6-code\|192.168.5.2' "$OVL" && grep -q 'memex.localhost' "$OVL" && grep -q 'DiscoverModels' "$OVL" \
   && [ -f "$OVL.bak-llm" ]; then ok "an existing overlay loses exactly the stale endpoint, model and gateway lines (copy kept), nothing else"
else bad "overlay migration" "$(cat "$OVL")"; fi
cat > "$OVL" <<'YAML'
config:
  memex_portal:
    OpenAICompatible__Endpoint: "http://10.0.0.7:11434/v1"
    OpenAICompatible__Models__0: "llama3.3:70b"
YAML
cp "$OVL" "$LMH/before"; rm -f "$OVL.bak-llm"
lm bash -c '. "$0"; migrate_overlay_llm' "$CLI" >/dev/null 2>&1
cmp -s "$OVL" "$LMH/before" && [ ! -f "$OVL.bak-llm" ] && ok "an owner's own endpoint and model are never touched (no copy written)" || bad "owner choice clobbered" "$(cat "$OVL")"

# write_llm_auto_layer: model + Ollama's window + chat tier + the VM gateway; the owner's model wins.
cat > "$LMH/stubs/curl" <<'STUB'
#!/bin/bash
case "$*" in
  *api/generate*qwen3.8*|*api/generate*qwen3.6-code*|*api/generate*llama3.3*) echo '{"done":true}' ;;
  *api/generate*)           exit 22 ;;
  # /api/ps: the context each LOADED model is served with — deliberately not the trained window
  # (qwen3.8 is trained for 262144; this fake server serves it at 65536, as a smaller Mac would).
  # The real /api/ps shape: each model's nested `details` object sits BETWEEN its name and its context.
  *api/ps*) echo '{"models":[{"name":"qwen3.8:27b-mlx","size":1,"details":{"format":"safetensors","family":""},"context_length":65536,"runner":"mlx"},{"name":"qwen3.6-code:latest","details":{"family":"qwen"},"context_length":131072},{"name":"llama3.3:70b","details":{},"context_length":32768}]}' ;;
  *api/tags*)               echo "{\"models\":[${FAKE_TAGS:-}]}" ;;
  # /api/show: the capabilities Ollama reports; FAKE_NO_VISION drops "vision" (a text-only model).
  # ollama_capability reads the body from `-o <file>` and the status from `-w '%{http_code}'`: honour both.
  *api/show*) if [ -n "${FAKE_NO_VISION:-}" ]; then show='{"capabilities":["completion","tools"]}'
              else show='{"capabilities":["completion","vision","tools","thinking"]}'; fi
              out=""; prev=""; for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
              if [ -n "$out" ]; then printf '%s' "$show" > "$out"; printf 200; else echo "$show"; fi ;;
  *) exit 0 ;;
esac
STUB
cat > "$LMH/stubs/colima" <<'STUB'
#!/bin/bash
case "$*" in *"ip route"*) echo "default via 192.168.5.9 dev eth0" ;; esac; exit 0
STUB
chmod +x "$LMH/stubs/"*
AUTO="$LMH/home/.memex-local/llm.auto.yaml"; : > "$OVL"
lm env MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3.8:27b-mlx"},{"name":"qwen3.6-code:latest"}' \
  bash -c 'set -euo pipefail; . "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
if grep -qx '    OpenAICompatible__Models__0: "qwen3.8:27b-mlx"' "$AUTO" \
   && grep -qx '    AI__Tiers__chat: "Provider/OpenAICompatible/qwen3.8:27b-mlx"' "$AUTO" \
   && grep -qx '    OpenAICompatible__ContextWindowTokens__0__Tokens: "65536"' "$AUTO" \
   && grep -qx '    OpenAICompatible__Models__1: "qwen3.6-code"' "$AUTO" \
   && grep -qx '    OpenAICompatible__ContextWindowTokens__1__Tokens: "131072"' "$AUTO" \
   && grep -qx '    host: "192.168.5.9"' "$AUTO"; then
  ok "llm.auto.yaml: qwen3.8 as Models__0 + default chat tier, the window Ollama SERVES it with (65536, not the trained 262144), the old alias kept as Models__1, the VM's own gateway"
else bad "auto layer (default)" "$(cat "$AUTO")"; fi
printf 'config:\n  memex_portal:\n    OpenAICompatible__Models__0: "llama3.3:70b"\n' > "$OVL"
lm env MEMEX_OLLAMA_MODEL= FAKE_TAGS='{"name":"llama3.3:70b"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -qx '    AI__Tiers__chat: "Provider/OpenAICompatible/llama3.3:70b"' "$AUTO" && grep -qx '    OpenAICompatible__ContextWindowTokens__0__Tokens: "32768"' "$AUTO" \
  && ok "an owner's explicit model is the one the chat tier names and the window is declared for (never clobbered by qwen3.8)" || bad "auto layer (owner model)" "$(cat "$AUTO")"
: > "$OVL"
printf 'config:\n  memex_portal:\n    OpenAICompatible__Models__0: "missing:1b"\n' > "$OVL"
lm env MEMEX_OLLAMA_MODEL= bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -q 'ContextWindowTokens' "$AUTO" && bad "a model Ollama cannot load still got a window declared (a guess)" "$(cat "$AUTO")" \
  || ok "a model Ollama cannot load gets NO window (undeclared and logged, never guessed)"
: > "$OVL"
lm env MEMEX_OLLAMA_MODEL=none MEMEX_EMBED_MODEL=none bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -q 'Models__0\|AI__Tiers' "$AUTO" && bad "MEMEX_OLLAMA_MODEL=none still names a model" "$(cat "$AUTO")" || ok "MEMEX_OLLAMA_MODEL=none names no model"
# …and writes no empty `memex_portal:` (a YAML null that helm merges by DELETING every tracked default).
if command -v helm >/dev/null 2>&1; then
  R="$(helm template memex "$HERE/../../helm" -f "$HERE/../../helm/values.yaml" -f "$DEF" -f "$AUTO" 2>&1)"
  grep -q 'InstanceSetup__TokenCommand: "memex-local setup"' <<<"$R" && grep -q 'OpenAICompatible__Endpoint: "http://ollama.memex.svc.cluster.local' <<<"$R" \
    && ok "a no-model llm.auto.yaml leaves every tracked default in the render" || bad "no-model layer erased the defaults" "$(cat "$AUTO")"
else
  grep -q 'memex_portal:' "$AUTO" && bad "a no-model layer writes memex_portal:" "$(cat "$AUTO")" || ok "a no-model llm.auto.yaml writes no memex_portal map"
fi
# RESIDENCY: the install's declared processing location lands on the local models; undeclared writes none.
RESF="$LMH/home/.memex-local/residency"; : > "$OVL"; rm -f "$RESF"
lm env MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3.8:27b-mlx"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -q 'DataResidency' "$AUTO" && bad "an undeclared install writes a residency (a guess)" "$(cat "$AUTO")" \
  || ok "an undeclared install writes NO residency line (the models read as Unknown, never a guessed Eu)"
OUT="$(lm env MEMEX_ACCEPT_NONINTERACTIVE=1 bash -c 'set -euo pipefail; . "$0"; residency_onboard ""' "$CLI" 2>&1 </dev/null)"
[ ! -f "$RESF" ] && ok "a headless up with no --residency declares nothing and records nothing (the next interactive up asks)" || bad "headless onboarding wrote a residency" "$(cat "$RESF" 2>/dev/null) $OUT"
lm bash -c 'set -euo pipefail; . "$0"; cmd_residency ch' "$CLI" >/dev/null 2>&1
[ "$(cat "$RESF" 2>/dev/null)" = "CH" ] && ok "memex-local residency ch persists the declaration as CH" || bad "residency CH not persisted" "$(cat "$RESF" 2>/dev/null)"
lm env MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3.8:27b-mlx"}' bash -c 'set -euo pipefail; . "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -qx '    OpenAICompatible__DataResidency: "CH"' "$AUTO" && ok "a declared CH lands in llm.auto.yaml as OpenAICompatible__DataResidency" || bad "declared CH missing from llm.auto.yaml" "$(cat "$AUTO")"
if command -v helm >/dev/null 2>&1; then
  printf 'config:\n  memex_portal:\n    OpenAICompatible__DataResidency: "Eu"\n' > "$OVL"
  R="$(helm template memex "$HERE/../../helm" -f "$HERE/../../helm/values.yaml" -f "$DEF" -f "$AUTO" -f "$OVL" 2>&1)"
  grep -q 'OpenAICompatible__DataResidency: "Eu"' <<<"$R" && ! grep -q 'OpenAICompatible__DataResidency: "CH"' <<<"$R" \
    && ok "the overlay's own residency still wins over the declaration in the render" || bad "overlay residency did not win" "$(grep -n DataResidency <<<"$R")"
  : > "$OVL"
fi
lm env MEMEX_RESIDENCY=eu MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3.8:27b-mlx"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -qx '    OpenAICompatible__DataResidency: "Eu"' "$AUTO" && ok "MEMEX_RESIDENCY=eu wins for the run and is spelled Eu (the one EU-only value)" || bad "MEMEX_RESIDENCY" "$(cat "$AUTO")"
for v in 'C1' 'Switzerland-x' 'Switzerland' 'C H'; do
  lm bash -c 'set -euo pipefail; . "$0"; cmd_residency "$1"' "$CLI" "$v" >/dev/null 2>&1 && bad "residency '$v' accepted" "" || ok "residency '$v' is refused"
done
[ "$(cat "$RESF")" = "CH" ] && ok "a refused value leaves the declaration as it was" || bad "refused value changed the declaration" "$(cat "$RESF")"
lm env MEMEX_ACCEPT_NONINTERACTIVE=1 bash -c 'set -euo pipefail; . "$0"; residency_onboard ""' "$CLI" >/dev/null 2>&1 </dev/null
[ "$(cat "$RESF")" = "CH" ] && ok "a later headless up keeps the declaration" || bad "headless up lost the declaration" "$(cat "$RESF")"
lm bash -c 'set -euo pipefail; . "$0"; residency_onboard none' "$CLI" >/dev/null 2>&1
[ -f "$RESF" ] && [ -z "$(tr -d '[:space:]' < "$RESF")" ] && ok "--residency none records 'asked, none declared'" || bad "residency none" "$(cat "$RESF" 2>/dev/null)"
printf 'CH\n' > "$RESF"
# The macOS region SUGGESTS (never applies): an EU member state → Eu, CH → CH, else the ISO code.
mkdir -p "$LMH/defstub"
for pair in 'de_CH:CH' 'en_CH@currency=CHF:CH' 'de_DE:Eu' 'fr_FR:Eu' 'zh_Hans_CN:CN' 'en_US_POSIX:US' 'en:'; do
  loc="${pair%%:*}"; want="${pair#*:}"
  printf '#!/bin/bash\necho "%s"\n' "$loc" > "$LMH/defstub/defaults"; chmod +x "$LMH/defstub/defaults"
  got="$(env PATH="$LMH/defstub:$PATH" MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$LMH/home/.memex-local" bash -c '. "$0"; residency_suggest' "$CLI" 2>/dev/null)"
  [ "$got" = "$want" ] && ok "region $loc suggests '${want:-<nothing>}'" || bad "region $loc suggests '$got', want '$want'" ""
done
# An interactive first up ASKS, the region's suggestion as the default; Enter takes it.
rm -f "$RESF"; printf '#!/bin/bash\necho "de_CH"\n' > "$LMH/defstub/defaults"
OUT="$(printf '\n' | env PATH="$LMH/defstub:$PATH" MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$LMH/home/.memex-local" HOME="$LMH/home" \
  bash -c '. "$0"; accept_interactive() { return 0; }; residency_onboard ""' "$CLI" 2>&1)"
grep -q 'Where is this machine? (residency, e.g. CH, Eu' <<<"$OUT" && grep -q '\[CH\]' <<<"$OUT" && [ "$(cat "$RESF" 2>/dev/null)" = "CH" ] \
  && ok "the first interactive up asks 'Where is this machine?' with the region's CH as the default" || bad "interactive onboarding" "$OUT / $(cat "$RESF" 2>/dev/null)"
rm -f "$RESF"
OUT="$(printf 'C1\nch\n' | env PATH="$LMH/defstub:$PATH" MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$LMH/home/.memex-local" HOME="$LMH/home" \
  bash -c 'set -euo pipefail; . "$0"; accept_interactive() { return 0; }; residency_onboard ""; echo ONBOARD_DONE' "$CLI" 2>&1)"
grep -q 'ONBOARD_DONE' <<<"$OUT" && grep -q "'C1' is not a residency" <<<"$OUT" && [ "$(cat "$RESF")" = "CH" ] \
  && ok "a typo at the prompt is asked again (never the end of the install); the next answer is declared" || bad "interactive typo" "$OUT / $(cat "$RESF" 2>/dev/null)"
OUT="$(printf 'Global\n' | env PATH="$LMH/defstub:$PATH" MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$LMH/home/.memex-local" HOME="$LMH/home" \
  bash -c '. "$0"; accept_interactive() { return 0; }; residency_onboard ""' "$CLI" 2>&1)"
[ "$(cat "$RESF")" = "CH" ] && ok "an install that already answered is not asked again" || bad "asked again" "$OUT"
# llm use --residency: any residency accept_check_residency accepts; an invalid one refused; default = the declaration.
mkdir -p "$LMH/llmstub"
cat > "$LMH/llmstub/curl" <<'STUB'
#!/bin/bash
case "$*" in *v1/models*) echo '{"data":[{"id":"qwen3.8:27b-mlx"}]}' ;; *) exit 0 ;; esac
STUB
chmod +x "$LMH/llmstub/curl"
lmu() { env HOME="$LMH/home" MEMEX_LOCAL_HOME="$LMH/home/.memex-local" MEMEX_LOCAL_LIB=1 MEMEX_OLLAMA_MODEL=qwen3.8:27b-mlx PATH="$LMH/llmstub:$LMH/stubs:$STUBS:$PATH" "$@"; }
LLMF="$LMH/home/.memex-local/llm.yaml"
lmu bash -c 'set -euo pipefail; . "$0"; cmd_llm use --residency CH' "$CLI" >/dev/null 2>&1 \
  && grep -qx '    OpenAICompatible__DataResidency: "CH"' "$LLMF" && ok "llm use --residency CH is accepted and written" || bad "llm use --residency CH" "$(cat "$LLMF" 2>/dev/null)"
rm -f "$LLMF"
lmu bash -c 'set -euo pipefail; . "$0"; cmd_llm use --residency C1' "$CLI" >/dev/null 2>&1 \
  && bad "llm use --residency C1 accepted" "" || { [ ! -f "$LLMF" ] && ok "llm use --residency C1 is refused and writes nothing"; } || bad "refused but wrote" ""
OUT="$(lmu bash -c 'set -euo pipefail; . "$0"; cmd_llm use' "$CLI" 2>&1)"
! grep -q '^    OpenAICompatible__DataResidency:' "$LLMF" && grep -q 'residency CH' <<<"$OUT" \
  && ok "llm use without --residency defaults to the install declaration (CH) and copies none into llm.yaml (the auto layer carries it)" || bad "llm use default" "$OUT / $(cat "$LLMF")"
# An llm layer written before the chart dropped ModelTier__* names the utility tier by the retired key: rewritten in place, same model.
printf 'config:\n  memex_portal:\n    ModelTier__Utility: "Provider/OpenAICompatible/qwen3:8b"\n' > "$LLMF"
OUT="$(lmu bash -c 'set -euo pipefail; . "$0"; llm_file_migrate' "$CLI" 2>&1)"
grep -qx '    AI__Tiers__utility: "Provider/OpenAICompatible/qwen3:8b"' "$LLMF" && ! grep -q 'ModelTier__' "$LLMF" && grep -q 'renamed it to AI__Tiers__utility' <<<"$OUT" \
  && ok "an llm layer with the retired ModelTier__Utility is migrated to AI__Tiers__utility with the same model" || bad "llm layer not migrated" "$OUT / $(cat "$LLMF")"
OUT="$(lmu bash -c 'set -euo pipefail; . "$0"; llm_file_migrate' "$CLI" 2>&1)"
[ -z "$OUT" ] && ok "migrating an already-migrated llm layer is silent" || bad "second migrate not silent" "$OUT"
# An llm layer from before this change (llm use wrote "Eu" without a flag) outranks the declaration: named.
printf 'config:\n  memex_portal:\n    OpenAICompatible__DataResidency: "Eu"\n' > "$LLMF"
OUT="$(lm env MEMEX_OLLAMA_MODEL=none bash -c '. "$0"; write_llm_auto_layer' "$CLI" 2>&1)"
grep -q "stamps residency 'Eu', which WINS over the install declaration 'CH'" <<<"$OUT" && ok "a stale llm-layer residency that disagrees with the declaration is named on every up/update" || bad "stale llm residency not named" "$OUT"
printf 'config:\n  memex_portal:\n    OpenAICompatible__DataResidency: "CH"\n' > "$LLMF"
OUT="$(lm env MEMEX_OLLAMA_MODEL=none bash -c '. "$0"; write_llm_auto_layer' "$CLI" 2>&1)"
grep -q 'WINS over' <<<"$OUT" && bad "an agreeing llm-layer residency is warned about" "$OUT" || ok "…and an agreeing one is not"
rm -f "$LLMF"
# backlease accept tokens: the residency defaults to the install declaration.
G="$(lm bash -c 'set -euo pipefail; . "$0"; accept_load; printf %s "$ACC_TOK_RES"' "$CLI" 2>/dev/null)"
[ "$G" = "CH" ] && ok "backlease accept tokens: the residency defaults to the install declaration (CH)" || bad "backlease residency default" "'$G'"
OUT="$(lm bash -c '. "$0"; cmd_residency' "$CLI" 2>&1)"
grep -q 'residency: CH' <<<"$OUT" && ok "memex-local residency prints the declaration" || bad "residency print" "$OUT"
B="$(fn_body cmd_status)"; grep -q '( cmd_residency ) || warn' <<<"$B" && ok "status prints the declared residency, and an invalid one never aborts the rest of status" || bad "status residency" ""
printf 'C1\n' > "$RESF"
OUT="$(lm bash -c '. "$0"; ( cmd_residency ) || warn "invalid"; echo STATUS_GOES_ON' "$CLI" 2>&1)"
grep -q STATUS_GOES_ON <<<"$OUT" && ok "…proven: a corrupted declaration leaves the status run going" || bad "status aborted" "$OUT"
printf 'CH\n' > "$RESF"
B="$(fn_body cmd_up)"; grep -q 'residency_onboard "$residency"' <<<"$B" && ok "up runs the residency onboarding" || bad "up onboarding" ""
B="$(fn_body cmd_update)"; grep -q 'if \[ -n "$residency" \] || \[ -n "${MEMEX_RESIDENCY:-}" \]; then residency_onboard "$residency"; fi' <<<"$B" \
  && ok "update persists an explicit --residency or MEMEX_RESIDENCY (never asks)" || bad "update residency persistence" ""
lm env MEMEX_RESIDENCY=at bash -c 'set -euo pipefail; . "$0"; residency_onboard ""' "$CLI" >/dev/null 2>&1
[ "$(cat "$RESF")" = "AT" ] && ok "MEMEX_RESIDENCY is persisted by the onboarding (AT)" || bad "env not persisted" "$(cat "$RESF")"
printf 'CH\n' > "$RESF"
# An invalid declaration FAILS the run (never a quiet un-declare through a $( ) that swallowed the die).
printf 'C1\n' > "$RESF"
OUT="$(lm env MEMEX_OLLAMA_MODEL= FAKE_TAGS='{"name":"qwen3.8:27b-mlx"}' bash -c '. "$0"; write_llm_auto_layer; echo WROTE' "$CLI" 2>&1)"
! grep -q WROTE <<<"$OUT" && grep -q "'C1' is not a residency" <<<"$OUT" && ok "a corrupted residency file fails up/update loudly instead of writing the layer as Unknown" || bad "corrupted residency swallowed" "$OUT"
OUT="$(lm env MEMEX_RESIDENCY=x9 bash -c '. "$0"; accept_load; echo LOADED' "$CLI" 2>&1)"
! grep -q LOADED <<<"$OUT" && ok "an invalid MEMEX_RESIDENCY fails the backlease answers too" || bad "invalid env swallowed by accept_load" "$OUT"
# End to end through the CLI's own dispatcher (not the sourced function).
EH="$(mktemp -d)"
OUT="$(env MEMEX_LOCAL_HOME="$EH" HOME="$EH" PATH="$STUBS:$PATH" "$CLI" residency ch 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$EH/residency" 2>/dev/null)" = "CH" ] && ok "'memex-local residency ch' through main() declares CH" || bad "CLI residency dispatch" "rc=$RC $OUT"
OUT="$(env MEMEX_LOCAL_HOME="$EH" HOME="$EH" PATH="$STUBS:$PATH" "$CLI" residency 2>&1)"
grep -q 'residency: CH' <<<"$OUT" && ok "'memex-local residency' through main() prints it" || bad "CLI residency print" "$OUT"
env MEMEX_LOCAL_HOME="$EH" HOME="$EH" PATH="$STUBS:$PATH" "$CLI" residency C1 >/dev/null 2>&1 && bad "CLI accepted residency C1" "" \
  || { [ "$(cat "$EH/residency")" = "CH" ] && ok "'memex-local residency C1' through main() is refused and changes nothing"; } || bad "CLI refusal changed the file" ""
rm -rf "$EH"
rm -f "$RESF"
# The default is not in Ollama (pull failed / Ollama too old): name a model Ollama HAS, never a 404.
lm env MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3.6-code:latest"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -qx '    OpenAICompatible__Models__0: "qwen3.6-code"' "$AUTO" && ok "a failed qwen3.8 pull keeps the model the install already ran (qwen3.6-code), never one that answers 404" || bad "auto layer names a missing model" "$(cat "$AUTO")"
lm env MEMEX_OLLAMA_MODEL= MEMEX_HOST_MEM_GIB=128 MEMEX_HOST_ARCH=arm64 FAKE_TAGS='{"name":"qwen3:8b"},{"name":"qwen3.6-code:latest"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -qx '    OpenAICompatible__Models__0: "qwen3:8b"' "$AUTO" && ok "…and prefers the fallback qwen3:8b when Ollama has it" || bad "fallback preference" "$(cat "$AUTO")"
# IPv6 literals, bracketed (what a Host header carries) and bare.
for h in '[::1]:11434' '::1'; do
  lm bash -c '. "$0"; ollama_host_admitted "$1"' "$CLI" "$h" && ok "the rule admits $h" || bad "the rule refuses $h" ""
done
# fleet join's MEMEX_SKIP_OLLAMA=1 is honoured by update (Ollama is set up once per join, not twice).
B="$(fn_body cmd_update)"
grep -q 'if \[ "${MEMEX_SKIP_OLLAMA:-}" != "1" \]; then setup_ollama; fi' <<<"$B" && grep -q 'MEMEX_SKIP_OLLAMA=1 cmd_update' "$CLI" \
  && ok "fleet join sets Ollama up once: update honours MEMEX_SKIP_OLLAMA=1" || bad "MEMEX_SKIP_OLLAMA" ""
# helm_deploy layers llm.auto.yaml right after the tracked defaults and before every other layer.
HD="$(awk '/^helm_deploy\(\) \{/,/^}$/' "$CLI")"
grep -A3 -- '-f "$share_dir/values.local.defaults.yaml"' <<<"$HD" | grep -q -- '-f "$LLM_AUTO_FILE"' \
  && grep -q '^  migrate_overlay_llm$' <<<"$HD" && grep -q '^  write_llm_auto_layer$' <<<"$HD" \
  && ok "helm_deploy migrates the overlay, writes llm.auto.yaml, and layers it right after the tracked defaults" || bad "helm_deploy layering" ""

# The chat smoke: the pod's answer decides. A 403 FAILS and names the Host-header cause; 200 passes.
cat > "$LMH/stubs/kubectl" <<'STUB'
#!/bin/bash
case "$*" in
  *"-- env") [ -n "${FAKE_EXEC_FAILS:-}" ] && exit 1
             printf 'OpenAICompatible__Endpoint=%s\nOpenAICompatible__Models__0=qwen3.8:27b-mlx\n' "${FAKE_EP-http://ollama.memex.svc.cluster.local:11434/v1}" ;;
  *"sh -c"*) printf '%s %s\n%s\n' "${FAKE_SMOKE_CODE:-200}" "${FAKE_CURL_RC:-0}" "${FAKE_SMOKE_BODY-{\"choices\":[{\"message\":{\"content\":\"OK\"}}]}}" ;;
esac
exit 0
STUB
chmod +x "$LMH/stubs/kubectl"
OUT="$(lm env FAKE_SMOKE_CODE=200 bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "HTTP 200" <<<"$OUT" && ok "chat smoke: HTTP 200 from inside the pod passes" || bad "smoke 200" "rc=$RC $OUT"
OUT="$(lm env FAKE_SMOKE_CODE=403 FAKE_EP=http://ollama:11434/v1 bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "refused the Host header 'ollama:11434'" <<<"$OUT" && grep -q "svc.cluster.local" <<<"$OUT" \
  && ok "chat smoke: a 403 FAILS and names Ollama's Host-header check and the endpoint to use" || bad "smoke 403" "rc=$RC $OUT"
for c in 404 500 000; do
  OUT="$(lm env FAKE_SMOKE_CODE=$c bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && ok "chat smoke: HTTP $c fails" || bad "smoke $c passed" "$OUT"
done
OUT="$(lm env FAKE_SMOKE_CODE=200 FAKE_CURL_RC=28 bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "incomplete" <<<"$OUT" && ok "chat smoke: a 200 whose transfer did not finish (curl exit 28) FAILS" || bad "smoke curl rc ignored" "rc=$RC $OUT"
OUT="$(lm env FAKE_SMOKE_CODE=200 FAKE_SMOKE_BODY='{"error":"x"}' bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "chat smoke: a 200 that is not a chat completion (no choices) FAILS" || bad "smoke body ignored" "rc=$RC $OUT"
OUT="$(lm env FAKE_EP= MEMEX_OLLAMA_MODEL=qwen3:8b bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "carries no OpenAICompatible__Endpoint" <<<"$OUT" && ok "chat smoke: a model configured here but invisible in the pod FAILS (never a vacuous skip)" || bad "invisible config skipped" "rc=$RC $OUT"
OUT="$(lm env FAKE_EP= MEMEX_OLLAMA_MODEL=none bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "skipped" <<<"$OUT" && ok "chat smoke: skips (loudly) only when no model was chosen" || bad "none skip" "rc=$RC $OUT"
SO="$(fn_body setup_ollama)"
grep -q '^  if ! ollama_has_model qwen-small; then' <<<"$SO" && ! grep -q '^  ollama pull' <<<"$SO" \
  && ok "setup_ollama (which update runs) never pulls unconditionally: a model already present is not fetched, a failed pull warns" || bad "unconditional pull in setup_ollama" "$(grep -n 'ollama pull' <<<"$SO")"
grep -q "grep -q 'OLLAMA_KV_CACHE_TYPE' \"\$OLLAMA_PLIST_DST\"" <<<"$SO" && ok "an older memex-local Ollama agent without the tuning is rewritten and restarted" || bad "stale agent tuning" ""
OUT="$(lm env FAKE_EXEC_FAILS=1 bash -c '. "$0"; llm_chat_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "chat smoke: a pod whose environment cannot be read FAILS (never a skipped pass)" || bad "smoke exec failure passed" "rc=$RC $OUT"
OUT="$(lm env FAKE_SMOKE_CODE=403 bash -c '. "$0"; llm_chat_smoke_or_die; echo SURVIVED' "$CLI" 2>&1)"; RC=$?
[ "$RC" != 0 ] && ! grep -q SURVIVED <<<"$OUT" && ok "the smoke GATE stops the command on a 403 (up/update/fleet join fail loudly)" || bad "gate passed a 403" "$OUT"
# Each body is captured FIRST: `awk … | grep -q` under pipefail fails when grep exits early and awk
# takes SIGPIPE on a long function (cmd_update) — green on one runner, red on the next.
for c in cmd_up cmd_update; do
  B="$(fn_body "$c")"
  grep -q '^  llm_chat_smoke_or_die$' <<<"$B" && ok "$c runs the chat smoke gate" || bad "$c has no smoke gate" ""
done
B="$(fn_body cmd_doctor)"
grep -q 'llm_host_probe' <<<"$B" && grep -q 'llm_chat_smoke' <<<"$B" \
  && ok "doctor re-measures the Host rule on the live Ollama and runs the chat smoke" || bad "doctor checks" ""
B="$(fn_body cmd_status)"; grep -q 'llm_chat_smoke' <<<"$B" && ok "status runs the chat smoke" || bad "status smoke" ""
B="$(fn_body cmd_update)"; grep -q 'setup_ollama' <<<"$B" && ok "update pulls the default chat model too (existing installs get qwen3.8)" || bad "update setup_ollama" ""
grep -q '<key>OLLAMA_FLASH_ATTENTION</key><string>1</string><key>OLLAMA_KV_CACHE_TYPE</key><string>q8_0</string>' "$CLI" \
  && ok "memex-local's own Ollama agent carries the tuning env (flash attention, q8_0 KV cache)" || bad "agent tuning env" ""
lm bash -c '. "$0"; version_ge 0.40.14 0.32.12 && ! version_ge 0.31.9 0.32.12 && version_ge 0.32.12 0.32.12' "$CLI" \
  && ok "version_ge orders Ollama releases numerically" || bad "version_ge" ""
echo "── local embeddings: bge-m3 on this Mac's Ollama, never a cloud provider (2026-11-08) ──"
# REGRESSION for "Content indexing is not active on this deployment": no install configured Embedding__*,
# so free-text search fell back to ILIKE and an agent searching by meaning searched until its round ran out.
: > "$OVL"
lm env MEMEX_OLLAMA_MODEL=qwen3:8b FAKE_TAGS='{"name":"qwen3:8b"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
EB="$(awk '/^  memex_portal:/,/^  memex_migration:/' "$AUTO")"; EM="$(awk '/^  memex_migration:/,/^ollama:/' "$AUTO")"
grep -qx '    Embedding__Provider: "Ollama"' <<<"$EB" && grep -qx "    Embedding__Endpoint: \"$EP\"" <<<"$EB" && grep -qx '    Embedding__Model: "bge-m3"' <<<"$EB" \
  && ok "llm.auto.yaml points the PORTAL's embeddings at bge-m3 on this Mac's Ollama (host-safe endpoint)" || bad "portal embedding keys" "$(cat "$AUTO")"
grep -qx '    Embedding__Provider: "Ollama"' <<<"$EM" && grep -qx "    Embedding__Endpoint: \"$EP\"" <<<"$EM" && grep -qx '    Embedding__Model: "bge-m3"' <<<"$EM" \
  && ok "…and the MIGRATION Job names the same model (it sizes the vector columns and runs the backfill)" || bad "migration embedding keys" "$(cat "$AUTO")"
lm env MEMEX_OLLAMA_MODEL=none MEMEX_EMBED_MODEL=none bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -q 'Embedding__\|memex_portal:' "$AUTO" && bad "MEMEX_EMBED_MODEL=none still configures embeddings" "$(cat "$AUTO")" || ok "MEMEX_EMBED_MODEL=none configures no embeddings (and writes no empty memex_portal map)"
lm env MEMEX_OLLAMA_MODEL=none bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
if ! grep -q 'Models__0' "$AUTO" && grep -qx '    Embedding__Model: "bge-m3"' "$AUTO"; then ok "no chat model still keeps local embeddings"; else bad "no-chat layer names a chat model or lost embeddings" "$(cat "$AUTO")"; fi
if command -v helm >/dev/null 2>&1; then
  lm env MEMEX_OLLAMA_MODEL=qwen3:8b FAKE_TAGS='{"name":"qwen3:8b"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
  R="$(helm template memex "$HERE/../../helm" -f "$HERE/../../helm/values.yaml" -f "$DEF" -f "$AUTO" 2>&1)"
  [ "$(grep -c 'Embedding__Model: "bge-m3"' <<<"$R")" -ge 2 ] && grep -q 'InstanceSetup__TokenCommand: "memex-local setup"' <<<"$R" \
    && ok "the render carries Embedding__Model=bge-m3 in BOTH the portal and migration ConfigMaps, defaults intact" || bad "render embedding" "$(grep -n Embedding__ <<<"$R")"
fi
for m in bge-m3 nomic-embed-text mxbai-embed-large; do
  d="$(lm bash -c '. "$0"; embed_model_dimensions "$1"' "$CLI" "$m")"; [ -n "$d" ] && ok "the platform sizes $m (${d}-dim)" || bad "unsized $m" ""
done
OUT="$(lm env MEMEX_EMBED_MODEL=all-minilm bash -c '. "$0"; ensure_embed_model; echo SURVIVED' "$CLI" 2>&1)"; RC=$?
[ "$RC" != 0 ] && ! grep -q SURVIVED <<<"$OUT" && grep -q "not an embedding model the platform sizes" <<<"$OUT" \
  && ok "an embedding model the platform cannot size is REFUSED (never a 1536-dim schema every insert then fails)" || bad "unsized model accepted" "$OUT"
grep -q '^  ensure_embed_model$' <<<"$(fn_body setup_ollama)" && ok "setup_ollama (up, update, fleet join) pulls the embedding model" || bad "no embed pull" ""
grep -q 'memex_migration:' <<<"$(fn_body cmd_llm)" && bad "'llm use' still writes a provider-less migration endpoint" "" || ok "'llm use' leaves embeddings to the per-install layer (no provider-less migration endpoint)"

echo "── every AI service on this Mac: all chat tiers + OCR on the local model ──"
: > "$OVL"
lm env MEMEX_OLLAMA_MODEL=qwen3:8b FAKE_TAGS='{"name":"qwen3:8b"},{"name":"qwen3.6-code:latest"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
for t in utility reasoning review; do
  grep -qx "    AI__Tiers__$t: \"Provider/OpenAICompatible/qwen3:8b\"" "$AUTO" && ok "the $t tier runs on this Mac's model" || bad "tier $t not local" "$(cat "$AUTO")"
done
grep -qx '    AI__Tiers__coding: "Provider/OpenAICompatible/qwen3.6-code"' "$AUTO" && ok "the coding tier takes the code model when Ollama has it" || bad "coding tier" "$(cat "$AUTO")"
grep -qx '    Ocr__Engine: "OllamaVision"' "$AUTO" && grep -qx "    Ocr__OllamaVision__Endpoint: \"$EP\"" "$AUTO" && grep -qx '    Ocr__OllamaVision__Model: "qwen3:8b"' "$AUTO" \
  && ok "OCR reads with the chat model on this Mac (it reports vision): OllamaVision, host-safe endpoint" || bad "OCR keys" "$(cat "$AUTO")"
lm env MEMEX_OLLAMA_MODEL=qwen3:8b FAKE_NO_VISION=1 FAKE_TAGS='{"name":"qwen3:8b"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
grep -q 'Ocr__' "$AUTO" && bad "OCR configured on a model without vision" "$(cat "$AUTO")" || ok "a chat model without vision configures no OCR engine (never a model that cannot read images)"
grep -qx '    AI__Tiers__coding: "Provider/OpenAICompatible/qwen3:8b"' "$AUTO" && ok "no code model: the coding tier stays on the chat model" || bad "coding fallback" "$(cat "$AUTO")"
if command -v helm >/dev/null 2>&1; then
  lm env MEMEX_OLLAMA_MODEL=qwen3:8b FAKE_TAGS='{"name":"qwen3:8b"}' bash -c '. "$0"; write_llm_auto_layer' "$CLI" >/dev/null 2>&1
  R="$(helm template memex "$HERE/../../helm" -f "$HERE/../../helm/values.yaml" -f "$DEF" -f "$AUTO" 2>&1)"
  grep -q 'Ocr__Engine: "OllamaVision"' <<<"$R" && grep -q 'Ocr__OllamaVision__Model: "qwen3:8b"' <<<"$R" && grep -q 'AI__Tiers__utility: "Provider/OpenAICompatible/qwen3:8b"' <<<"$R" \
    && ok "the render carries the OCR engine and the utility tier into the portal ConfigMap" || bad "render OCR/tiers" "$(grep -n 'Ocr__\|AI__Tiers' <<<"$R")"
fi
# The OCR smoke: a real image call through the engine's endpoint and model, from inside the pod.
cat > "$LMH/stubs/kubectl" <<'STUB'
#!/bin/bash
case "$*" in
  *"-- env") [ -n "${FAKE_EXEC_FAILS:-}" ] && exit 1
             [ -n "${FAKE_NO_OCR:-}" ] && exit 0
             printf 'Ocr__Engine=%s\nOcr__OllamaVision__Endpoint=http://ollama.memex.svc.cluster.local:11434/v1\nOcr__OllamaVision__Model=qwen3.8:27b-mlx\n' "${FAKE_OCR_ENGINE-OllamaVision}" ;;
  *"sh -c"*) printf '%s\n%s\n' "${FAKE_SMOKE_CODE:-200}" "${FAKE_SMOKE_BODY-{\"choices\":[{\"message\":{\"content\":\"red\"}}]}}" ;;
esac
exit 0
STUB
chmod +x "$LMH/stubs/kubectl"
OUT="$(lm bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "read an image" <<<"$OUT" && ok "OCR smoke: the local vision model reading an image from inside the pod passes" || bad "ocr smoke 200" "rc=$RC $OUT"
for c in 400 404 000; do
  OUT="$(lm env FAKE_SMOKE_CODE=$c bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && ok "OCR smoke: HTTP $c fails" || bad "ocr smoke $c passed" "$OUT"
done
OUT="$(lm env FAKE_SMOKE_BODY='{"error":"x"}' bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "OCR smoke: a 200 with no completion FAILS" || bad "ocr body ignored" "rc=$RC $OUT"
OUT="$(lm env FAKE_OCR_ENGINE=HttpService bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "OCR smoke: an engine other than this Mac's OllamaVision FAILS" || bad "foreign engine passed" "rc=$RC $OUT"
OUT="$(lm env FAKE_NO_OCR=1 bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "no engine configured" <<<"$OUT" && ok "OCR smoke: no engine is SAID (not a silent pass)" || bad "no-OCR silent" "rc=$RC $OUT"
OUT="$(lm env FAKE_EXEC_FAILS=1 bash -c '. "$0"; ocr_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "OCR smoke: a pod whose environment cannot be read FAILS" || bad "ocr exec failure passed" "rc=$RC $OUT"
grep -q 'ocr_smoke ||' <<<"$(fn_body embed_smoke_or_die)" && grep -q 'ocr_smoke' <<<"$(fn_body cmd_doctor)" && grep -q 'ocr_smoke' <<<"$(fn_body cmd_status)" \
  && ok "up/update gate on the OCR smoke; doctor and status report it" || bad "ocr gate wiring" ""

# The embedding smoke: a real vector of the platform's width, from inside the pod.
cat > "$LMH/stubs/kubectl" <<'STUB'
#!/bin/bash
case "$*" in
  *"-- env") [ -n "${FAKE_EXEC_FAILS:-}" ] && exit 1
             printf 'Embedding__Provider=%s\nEmbedding__Endpoint=%s\nEmbedding__Model=%s\n' "${FAKE_EPROV-Ollama}" "${FAKE_EP-http://ollama.memex.svc.cluster.local:11434/v1}" "${FAKE_EMODEL-bge-m3}" ;;
  *"sh -c"*) printf '%s\n%s\n' "${FAKE_SMOKE_CODE:-200}" "${FAKE_SMOKE_BODY-{\"data\":[{\"embedding\":[$(seq -s, 1 ${FAKE_DIM:-1024})]}]}}" ;;
esac
exit 0
STUB
chmod +x "$LMH/stubs/kubectl"
OUT="$(lm bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "1024-dim vector from bge-m3" <<<"$OUT" && ok "embedding smoke: a 1024-dim bge-m3 vector from inside the pod passes" || bad "embed smoke 200" "rc=$RC $OUT"
OUT="$(lm env FAKE_DIM=768 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "sizes its vector columns 1024" <<<"$OUT" && ok "embedding smoke: a vector of the WRONG width FAILS" || bad "embed width" "rc=$RC $OUT"
for c in 403 404 500 000; do
  OUT="$(lm env FAKE_SMOKE_CODE=$c bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
  [ "$RC" = 1 ] && ok "embedding smoke: HTTP $c fails" || bad "embed smoke $c passed" "$OUT"
done
OUT="$(lm env FAKE_SMOKE_BODY='{"error":"x"}' bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "embedding smoke: a 200 with no vector FAILS" || bad "embed body ignored" "rc=$RC $OUT"
OUT="$(lm env FAKE_EPROV=AzureFoundry bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "embeds on this Mac" <<<"$OUT" && ok "embedding smoke: a CLOUD embedding provider on a Mac install FAILS" || bad "cloud provider passed" "rc=$RC $OUT"
OUT="$(lm env FAKE_EPROV=OpenAICompatible FAKE_EP=https://api.openai.com/v1 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "is not on this Mac" <<<"$OUT" && ok "embedding smoke: an OpenAI-compatible provider pointed at a CLOUD host FAILS (the endpoint decides, not the name)" || bad "cloud endpoint passed" "rc=$RC $OUT"
OUT="$(lm env FAKE_EP=http://192.168.5.2:11434/v1 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "embedding smoke: the VM's gateway to the Mac is on this Mac" || bad "gateway endpoint refused" "rc=$RC $OUT"
OUT="$(lm env FAKE_EMODEL=custom-embed FAKE_DIM=1024 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "sizes its vector columns 1536" <<<"$OUT" && ok "embedding smoke: an overlay model the table does not size is held to the platform's 1536 default (never a skipped width check)" || bad "unsized overlay model passed" "rc=$RC $OUT"
OUT="$(lm env FAKE_EMODEL=custom-embed FAKE_DIM=1536 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "embedding smoke: …and passes when it returns 1536" || bad "unsized 1536 refused" "rc=$RC $OUT"
OUT="$(lm env FAKE_EP= bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q "carries no Embedding__Endpoint" <<<"$OUT" && ok "embedding smoke: configured here but invisible in the pod FAILS" || bad "invisible embed skipped" "rc=$RC $OUT"
OUT="$(lm env FAKE_EP= MEMEX_EMBED_MODEL=none bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q "OFF" <<<"$OUT" && ok "embedding smoke: skips (loudly) only on MEMEX_EMBED_MODEL=none" || bad "embed none skip" "rc=$RC $OUT"
OUT="$(lm env FAKE_EXEC_FAILS=1 bash -c '. "$0"; embed_smoke' "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "embedding smoke: a pod whose environment cannot be read FAILS" || bad "embed exec failure passed" "rc=$RC $OUT"
for c in cmd_up cmd_update; do
  grep -q '^  embed_smoke_or_die$' <<<"$(fn_body "$c")" && ok "$c runs the embedding smoke gate" || bad "$c has no embedding gate" ""
done
grep -q 'embed_smoke' <<<"$(fn_body cmd_doctor)" && grep -q 'embed_smoke' <<<"$(fn_body cmd_status)" && ok "doctor and status run the embedding smoke" || bad "doctor/status embed" ""
rm -rf "$LMH"

echo "── the OWNER: collected at onboarding, the instance's global administrator (2026-11-08) ──"
OWH="$(mktemp -d)"; mkdir -p "$OWH/home/.memex-local" "$OWH/stubs"
# `defaults` answers the managed preferences from FAKE_PREF_<Key>; nothing set = no preference.
cat > "$OWH/stubs/defaults" <<'STUB'
#!/bin/bash
k="${!#}"; v="FAKE_PREF_$k"; [ -n "${!v:-}" ] && { echo "${!v}"; exit 0; }; exit 1
STUB
chmod +x "$OWH/stubs/defaults"
# Stubbed from the FIRST owner test on: a developer's own Platform SSO registration must never become a test's owner.
# `app-sso platform -s` answers from FAKE_PSSO (a file holding its output) or fails with FAKE_PSSO_FAILS.
cat > "$OWH/stubs/app-sso" <<'STUB'
#!/bin/bash
[ -n "${FAKE_PSSO_FAILS:-}" ] && { echo "app-sso: error" >&2; exit 1; }
[ -n "${FAKE_PSSO:-}" ] && { cat "$FAKE_PSSO"; exit 0; }
printf 'Device Configuration:\n (null)\n\nLogin Configuration:\n (null)\n\nUser Configuration:\n (null)\n'
STUB
chmod +x "$OWH/stubs/app-sso"
ow() { env HOME="$OWH/home" MEMEX_LOCAL_HOME="$OWH/home/.memex-local" MEMEX_LOCAL_LIB=1 PATH="$OWH/stubs:$STUBS:$PATH" "$@"; }
OOV="$OWH/home/.memex-local/values.local.yaml"
seed_overlay() { cat > "$OOV" <<'YAML'
secrets:
  memex_portal:
    OpenAICompatible__ApiKey: "ollama"
config:
  memex_portal:
    Portal__InstanceName: "Local"
ingress:
  host: "memex.localhost"
YAML
}
seed_overlay
OUT="$(ow env MEMEX_OWNER=alice MEMEX_OWNER_EMAIL=alice@example.com bash -c 'set -euo pipefail; . "$0"; ensure_owner_admin "" "" require; echo DONE' "$CLI" 2>&1)"
if grep -q DONE <<<"$OUT" \
   && awk '/^config:/{c=1} /^ingress:/{c=0} c' "$OOV" | grep -qx '    Auth__GlobalAdmins__0: "alice"' \
   && awk '/^config:/{c=1} /^ingress:/{c=0} c' "$OOV" | grep -qx '    Instance__Owner__Id: "alice"' \
   && awk '/^config:/{c=1} /^ingress:/{c=0} c' "$OOV" | grep -qx '    Instance__Owner__Email: "alice@example.com"' \
   && ! awk '/^secrets:/{c=1} /^config:/{c=0} c' "$OOV" | grep -q 'Owner\|GlobalAdmins' \
   && grep -qx '    Portal__InstanceName: "Local"' "$OOV" && grep -qx '  host: "memex.localhost"' "$OOV"; then
  ok "the owner lands in config.memex_portal of the instance's OWN overlay (admin key + id + e-mail), secrets and the rest untouched"
else bad "owner write" "$OUT
$(cat "$OOV")"; fi
cp "$OOV" "$OWH/before"
ow env MEMEX_OWNER=alice MEMEX_OWNER_EMAIL=alice@example.com bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" >/dev/null 2>&1
cmp -s "$OOV" "$OWH/before" && ok "a re-run with the same owner changes nothing (idempotent)" || bad "owner re-run changed the overlay" "$(diff "$OWH/before" "$OOV")"
ow bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" >/dev/null 2>&1 && cmp -s "$OOV" "$OWH/before" \
  && ok "an unattended re-run with no source keeps the owner the overlay records (no prompt, no failure)" || bad "re-run without source" "$(cat "$OOV")"
OUT="$(ow bash -c '. "$0"; cmd_owner --id bob --email bob@example.com' "$CLI" 2>&1)"
[ "$(grep -c 'Auth__GlobalAdmins__0' "$OOV")" = 1 ] && grep -qx '    Auth__GlobalAdmins__0: "bob"' "$OOV" && grep -qx '    Instance__Owner__Email: "bob@example.com"' "$OOV" \
  && grep -q "was 'alice'" <<<"$OUT" && ok "'memex-local owner --id … --email …' changes the owner in place (one admin key, never a second)" || bad "owner change" "$OUT
$(cat "$OOV")"
seed_overlay
OUT="$(ow bash -c 'set -euo pipefail; . "$0"; ensure_owner_admin "" "" require; echo SURVIVED' "$CLI" 2>&1 </dev/null)"; RC=$?
[ "$RC" != 0 ] && ! grep -q SURVIVED <<<"$OUT" && grep -q "no OWNER" <<<"$OUT" && ! grep -q GlobalAdmins "$OOV" \
  && ok "an UNATTENDED install with no owner FAILS, naming how to give one (never an instance without an administrator)" || bad "ownerless install passed" "rc=$RC $OUT"
OUT="$(ow bash -c '. "$0"; ensure_owner_admin; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
grep -q SURVIVED <<<"$OUT" && grep -q "NO OWNER" <<<"$OUT" && ok "an update of an existing ownerless install warns loudly but does not halt the roll" || bad "update ownerless" "$OUT"
OUT="$(ow env FAKE_PREF_OwnerId=carol FAKE_PREF_OwnerEmail=carol@example.com bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" 2>&1 </dev/null)"
grep -qx '    Auth__GlobalAdmins__0: "carol"' "$OOV" && ok "an MDM's managed preferences OwnerId / OwnerEmail supply the owner of an unattended install" || bad "managed pref owner" "$OUT"
for bad_id in 'a b' 'x;rm' ''\''q'\'''; do
  OUT="$(ow bash -c '. "$0"; ensure_owner_admin "$1" "" require; echo SURVIVED' "$CLI" "$bad_id" 2>&1 </dev/null)"
  grep -q SURVIVED <<<"$OUT" && bad "owner id '$bad_id' accepted" "$OUT" || ok "an owner id like '$bad_id' is refused"
done
OUT="$(ow bash -c '. "$0"; ensure_owner_admin carol not-an-email require; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
grep -q SURVIVED <<<"$OUT" && bad "a malformed e-mail accepted" "$OUT" || ok "a malformed owner e-mail is refused"
grep -q 'Auth__GlobalAdmins\|Instance__Owner' "$HERE/../share/"*.yaml && bad "a SHARED values file names the owner (it belongs to each install's own overlay)" "$(grep -n 'Auth__GlobalAdmins\|Instance__Owner' "$HERE/../share/"*.yaml)" \
  || ok "no shared values file (defaults, template, mode layers) names an owner or an admin"
B="$(fn_body cmd_up)"; grep -B1 '^  ensure_overlay$' <<<"$B" | grep -q '^  OWNER_REQUIRED=require-fresh$' && ok "up REQUIRES an owner on a fresh install before anything is deployed" || bad "up owner requirement" ""
# require-fresh: an install never DEPLOYED fails on EVERY ownerless `up` (a re-run of a failed first `up` too —
# an existing overlay is not a deployed install); a deployed ownerless one — which the unattended daemon re-runs
# `up` on at every start — warns, so a running Mac is never halted by its own restart.
seed_overlay; rm -f "$OWH/home/.memex-local/deployed"; : > "$OWH/home/.memex-local/port-forward.sh"   # a standalone port-forward does not count
for attempt in first re-run; do
  OUT="$(ow bash -c '. "$0"; ensure_owner_admin "" "" require-fresh; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
  grep -q SURVIVED <<<"$OUT" && bad "an ownerless never-deployed install came up on the $attempt" "$OUT" || ok "up on a never-deployed install with no owner fails (the $attempt, overlay present)"
done
: > "$OWH/home/.memex-local/deployed"
OUT="$(ow bash -c '. "$0"; ensure_owner_admin "" "" require-fresh; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
grep -q SURVIVED <<<"$OUT" && grep -q "NO OWNER" <<<"$OUT" && ok "up on a DEPLOYED ownerless install (the daemon's restart) warns loudly and carries on" || bad "deployed ownerless up" "$OUT"
rm -f "$OWH/home/.memex-local/deployed"
# A deployed install from BEFORE the marker, on the daemon's boot-time `up` (no cluster yet): its ingress
# certificate — written only past this gate — identifies it, so its restart is not halted.
: > "$OWH/home/.memex-local/memex.localhost.pem"
OUT="$(ow env PATH="$OWH/stubs:$PATH" bash -c 'colima_running() { return 1; }; . "$0"; colima_running() { return 1; }; ensure_owner_admin "" "" require-fresh; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
grep -q SURVIVED <<<"$OUT" && ok "a pre-marker deployed install (its certificate present, no cluster yet) warns at boot and is not halted" || bad "pre-marker deployed install halted" "$OUT"
rm -f "$OWH/home/.memex-local/memex.localhost.pem"
grep -q ': > "$DEPLOYED_MARKER"' <<<"$(fn_body helm_deploy)" && ok "helm_deploy marks the install deployed" || bad "deployed marker" ""
B="$(fn_body cmd_up)"
[ "$(grep -n '^  ensure_overlay$' <<<"$B" | cut -d: -f1)" -lt "$(grep -n 'setup_tls' <<<"$B" | head -1 | cut -d: -f1)" ] \
  && ok "the certificate that marks a pre-marker install is written only AFTER the owner gate in up" || bad "cert before gate" ""
# The owner is id AND e-mail where one is required: an id without an e-mail fails the install.
seed_overlay
OUT="$(ow env MEMEX_OWNER=erin bash -c '. "$0"; ensure_owner_admin "" "" require; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
grep -q SURVIVED <<<"$OUT" && bad "an install with an owner id but no e-mail came up" "$OUT" || ok "an install whose owner has no e-mail fails (id AND e-mail are the owner)"
# A lone managed OwnerEmail (no OwnerId) was recorded for nobody: never attributed.
seed_overlay
ow env FAKE_PREF_OwnerEmail=nobody@example.com bash -c '. "$0"; cmd_owner --id frank' "$CLI" >/dev/null 2>&1 </dev/null
! grep -q 'nobody@example.com' "$OOV" && ok "a lone managed OwnerEmail without OwnerId is ignored" || bad "lone pref email used" "$(cat "$OOV")"
# A managed preference's OwnerEmail belongs to its OwnerId: a different explicit owner never inherits it.
seed_overlay
OUT="$(ow env FAKE_PREF_OwnerId=carol FAKE_PREF_OwnerEmail=carol@example.com bash -c '. "$0"; cmd_owner --id bob' "$CLI" 2>&1 </dev/null)"
grep -qx '    Auth__GlobalAdmins__0: "bob"' "$OOV" && ! grep -q 'carol@example.com' "$OOV" \
  && ok "an MDM's OwnerEmail (for carol) is never written for a different owner (bob)" || bad "pref email inherited" "$(cat "$OOV")"
echo "── the DEVICE'S WORK IDENTITY: an Intune-managed Mac's Entra account is its owner and sign-in default ──"
cat > "$OWH/psso-registered.txt" <<'TXT'
Time: 2026-11-08 10:23:19 +0000

Device Configuration:
 {
    accountDisplayName = "Example";
    loginUserName = "device-not-a-user@example.com";
}

Login Configuration:
 (null)

User Configuration:
 {
    created = "2026-11-01 08:00:00 +0000";
    loginUserName = "jane.roe@example.com";
    uniqueIdentifier = "00000000-0000-0000-0000-000000000000";
}

SSO Tokens:
 (null)
TXT
OUT="$(ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c '. "$0"; work_identity' "$CLI" 2>&1)"
[ "$OUT" = "$(printf 'jane.roe@example.com\tmanaged preference UserPrincipalName (com.memex.local)')" ] \
  && ok "work identity: the Intune managed preference UserPrincipalName is read first" || bad "work identity (pref)" "$OUT"
OUT="$(ow env FAKE_PSSO="$OWH/psso-registered.txt" bash -c '. "$0"; work_identity' "$CLI" 2>&1)"
[ "$OUT" = "$(printf 'jane.roe@example.com\tPlatform SSO (app-sso platform -s)')" ] \
  && ok "work identity: a Platform SSO registration's USER loginUserName (never the device block's)" || bad "work identity (PSSO)" "$OUT"
OUT="$(ow env FAKE_PREF_UserPrincipalName=max.muster@example.com FAKE_PSSO="$OWH/psso-registered.txt" bash -c '. "$0"; work_identity' "$CLI" 2>&1)"
[ "${OUT%%$'\t'*}" = "max.muster@example.com" ] && ok "work identity: the managed preference wins over Platform SSO" || bad "work identity order" "$OUT"
OUT="$(ow bash -c '. "$0"; work_identity; echo "[end]"' "$CLI" 2>&1)"
[ "$OUT" = "[end]" ] && ok "work identity: an unregistered Mac (no preference, PSSO all (null)) has none" || bad "work identity (absent)" "$OUT"
OUT="$(ow env FAKE_PSSO_FAILS=1 bash -c 'set -euo pipefail; . "$0"; work_identity; echo "[end]"' "$CLI" 2>&1)"
[ "$OUT" = "[end]" ] && ok "work identity: a failing app-sso is no identity, never an error" || bad "work identity (failure)" "$OUT"
OUT="$(ow env FAKE_PREF_UserPrincipalName='{{userprincipalname}}' bash -c '. "$0"; work_identity; echo "[end]"' "$CLI" 2>&1)"
[ "$OUT" = "[end]" ] && ok "work identity: an Intune token left unsubstituted is no identity" || bad "work identity (raw token)" "$OUT"
seed_overlay
OUT="$(ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c 'set -euo pipefail; . "$0"; ensure_owner_admin "" "" require; echo DONE' "$CLI" 2>&1 </dev/null)"
grep -q DONE <<<"$OUT" && grep -qx '    Auth__GlobalAdmins__0: "jane.roe"' "$OOV" && grep -qx '    Instance__Owner__Email: "jane.roe@example.com"' "$OOV" \
  && grep -qx '    Authentication__Microsoft__LoginHint: "jane.roe@example.com"' "$OOV" && grep -qx '    Authentication__Microsoft__DomainHint: "example.com"' "$OOV" \
  && ! awk '/^secrets:/{c=1} /^config:/{c=0} c' "$OOV" | grep -q 'Hint' \
  && ok "an unattended install on a managed Mac: the work identity is the owner (id = UPN prefix) and the Microsoft sign-in hint" || bad "work identity owner" "$OUT
$(cat "$OOV")"
cp "$OOV" "$OWH/before"
ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" >/dev/null 2>&1 </dev/null
cmp -s "$OOV" "$OWH/before" && ok "the work-identity owner and hint are idempotent" || bad "work identity re-run" "$(diff "$OWH/before" "$OOV")"
seed_overlay
OUT="$(ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com MEMEX_OWNER=bob MEMEX_OWNER_EMAIL=bob@example.com bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" 2>&1 </dev/null)"
grep -qx '    Auth__GlobalAdmins__0: "bob"' "$OOV" && ! grep -q 'jane.roe' "$OOV" && ! grep -q 'LoginHint' "$OOV" \
  && ok "an explicit owner wins over the work identity, and no hint names a different person" || bad "explicit owner vs work identity" "$OUT
$(cat "$OOV")"
seed_overlay
OUT="$(ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c '. "$0"; cmd_owner --id bob --email bob@example.com' "$CLI" 2>&1 </dev/null)"
! grep -q 'jane.roe' "$OOV" && ok "'owner --id bob' on a Mac managed for jane: jane's e-mail is never attributed to bob" || bad "work email inherited" "$(cat "$OOV")"
seed_overlay
OUT="$(ow bash -c '. "$0"; ensure_owner_admin "" "" require; echo SURVIVED' "$CLI" 2>&1 </dev/null)"
! grep -q SURVIVED <<<"$OUT" && ! grep -q 'Hint' "$OOV" && ok "no work identity: the owner rule is unchanged (an unattended install without one fails)" || bad "no identity changed the rule" "$OUT"
seed_overlay
ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c '. "$0"; ensure_owner_admin "" "" require' "$CLI" >/dev/null 2>&1 </dev/null
OUT="$(ow env FAKE_PREF_UserPrincipalName=jane.roe@example.com bash -c '. "$0"; cmd_owner status' "$CLI" 2>&1 </dev/null)"
grep -q "work identity: jane.roe@example.com (from managed preference UserPrincipalName" <<<"$OUT" && grep -q "sign-in hint: jane.roe@example.com" <<<"$OUT" \
  && ok "'owner status' names the work identity, its source and the sign-in hint" || bad "owner status work identity" "$OUT"
OUT="$(ow bash -c '. "$0"; cmd_owner status' "$CLI" 2>&1 </dev/null)"
grep -q "work identity: none" <<<"$OUT" && ok "'owner status' says when the Mac has no work identity" || bad "owner status none" "$OUT"
# The config section without a memex_portal map, and NOT last in the file: the map goes INSIDE config.
printf 'secrets:\n  memex_portal:\n    X: "1"\nconfig:\n  other: "y"\ningress:\n  host: "memex.localhost"\n' > "$OOV"
ow bash -c '. "$0"; overlay_set_portal_config Auth__GlobalAdmins__0 dave' "$CLI" >/dev/null 2>&1
EXP="$(printf 'secrets:\n  memex_portal:\n    X: "1"\nconfig:\n  other: "y"\n  memex_portal:\n    Auth__GlobalAdmins__0: "dave"\ningress:\n  host: "memex.localhost"')"
[ "$(cat "$OOV")" = "$EXP" ] && ok "a config section with no memex_portal map gets one INSIDE it (never appended under the last section)" || bad "map insertion" "$(cat "$OOV")"
printf 'ingress:\n  host: "memex.localhost"\n' > "$OOV"
ow bash -c '. "$0"; overlay_set_portal_config Auth__GlobalAdmins__0 dave' "$CLI" >/dev/null 2>&1
tail -3 "$OOV" | tr '\n' '|' | grep -q '^config:|  memex_portal:|    Auth__GlobalAdmins__0: "dave"|$' && ok "an overlay with no config section gets one" || bad "no config section" "$(cat "$OOV")"
# A different owner never inherits the previous owner's e-mail.
seed_overlay
ow env MEMEX_OWNER=alice MEMEX_OWNER_EMAIL=alice@example.com bash -c '. "$0"; ensure_owner_admin' "$CLI" >/dev/null 2>&1
ow bash -c '. "$0"; cmd_owner --id bob' "$CLI" >/dev/null 2>&1 </dev/null
grep -qx '    Auth__GlobalAdmins__0: "bob"' "$OOV" && ! grep -q 'alice@example.com' "$OOV" \
  && ok "changing the owner by id alone drops the previous owner's e-mail (never attributed to the new owner)" || bad "email inherited" "$(cat "$OOV")"
# The flags themselves, executed: fleet join --owner/--owner-email, and first-attach --owner/--owner-email.
FA="$HERE/../../backlease/first-attach.sh"
FAO="$(mktemp -d)"; mkdir -p "$FAO/bin"
cat > "$FAO/bin/memex-local" <<STUB
#!/bin/bash
echo "\$*" >> "$FAO/calls"
case "\$*" in "owner status") [ -f "$FAO/has" ] && echo " ok  instance OWNER (global administrator): bob <bob@example.com>" || echo "warn no OWNER"; exit 0 ;; owner\ *) touch "$FAO/has"; exit 0 ;; esac
exit 0
STUB
chmod +x "$FAO/bin/memex-local"
FA_ARGS=(--api https://ops.example.test/api/builds --registry r.example.test --vault v --worker-secret w --pull-secret p --pull-user u --version 1.2.3
  --tester "sha256:$(printf 'a%.0s' $(seq 64))" --portal "sha256:$(printf 'b%.0s' $(seq 64))" --runner "sha256:$(printf 'c%.0s' $(seq 64))")
OUT="$(PATH="$FAO/bin:$PATH" bash "$FA" "${FA_ARGS[@]}" </dev/null 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q "this Mac has no OWNER" <<<"$OUT" && ! grep -q "^owner --" "$FAO/calls" \
  && ok "first-attach (executed) refuses a Mac with no owner before any change" || bad "first-attach ownerless" "rc=$RC $OUT"
OUT="$(PATH="$FAO/bin:$PATH" MEMEX_HEADLESS=1 bash "$FA" "${FA_ARGS[@]}" --owner bob --owner-email bob@example.com </dev/null 2>&1)"
grep -qx 'owner --id bob --email bob@example.com' "$FAO/calls" && grep -q "owner: bob" <<<"$OUT" \
  && ok "first-attach --owner/--owner-email (executed) records the owner through memex-local and names who answers the opt-in" || bad "first-attach --owner" "$OUT
$(cat "$FAO/calls")"
# an owner line FOLLOWED by more output (the real CLI names the work identity next): `status | grep -q` under pipefail
# reads that as 141 (SIGPIPE) and refused an owned Mac as ownerless (eiger, 2026-11-08)
cat > "$FAO/bin/memex-local" <<STUB
#!/bin/bash
case "\$*" in "owner status") echo " ok  instance OWNER (global administrator): bob <bob@example.com>"; sleep 0.2
  for i in \$(seq 2000); do echo "    this Mac's work identity: bob@example.com (line \$i)"; done; exit 0 ;; esac
exit 0
STUB
OUT="$(PATH="$FAO/bin:$PATH" MEMEX_HEADLESS=1 bash "$FA" "${FA_ARGS[@]}" </dev/null 2>&1)"
! grep -q "has no OWNER" <<<"$OUT" && grep -q "owner: bob" <<<"$OUT" \
  && ok "first-attach reads an owner the CLI reports before further output (no SIGPIPE under pipefail)" || bad "first-attach owner SIGPIPE" "$OUT"
rm -rf "$FAO"
B="$(fn_body cmd_fleet)"; grep -A1 'OWNER_REQUIRED=require' <<<"$B" | grep -q 'ensure_overlay' \
  && [ "$(grep -n 'OWNER_REQUIRED=require' <<<"$B" | head -1 | cut -d: -f1)" -lt "$(grep -n 'cmd_backlease enroll' <<<"$B" | head -1 | cut -d: -f1)" ] \
  && ok "fleet join collects the owner FIRST — before the opt-in questions that owner answers" || bad "fleet join owner order" ""
FA="$HERE/../../backlease/first-attach.sh"
[ "$(grep -n 'owner status' "$FA" | head -1 | cut -d: -f1)" -lt "$(grep -n 'Accept fleet jobs' "$FA" | head -1 | cut -d: -f1)" ] \
  && grep -q 'this Mac has no OWNER' "$FA" && ok "first-attach refuses a Mac with no owner, before the opt-in and before any change" || bad "first-attach owner" ""
rm -rf "$OWH"

echo "── release-channel labels: a seed, resolved to a VERSION (G1) ────"

# docker / az stubs for the channel path ONLY (a separate dir, so no other test sees a docker).
#   FAKE_LABEL_ENV    — the env lines `docker image inspect` reports for the label's image
#   FAKE_LABEL_ID / FAKE_VERSION_ID — the image ids of the label and of the version tag
#   FAKE_PULL_FAILS   — a pull of a ref containing this string fails
CHSTUBS="$(mktemp -d)"
printf '#!/usr/bin/env bash\nexit 0\n' > "$CHSTUBS/az"
cat > "$CHSTUBS/docker" <<'STUB'
#!/usr/bin/env bash
ref="${!#}"
case "$1" in
  pull)
    if [ -n "${FAKE_PULL_FAILS:-}" ]; then case "$ref" in *"$FAKE_PULL_FAILS"*) exit 1 ;; esac; fi
    exit 0 ;;
  image)
    case "$*" in
      *".Config.Env"*) printf '%s\n' "${FAKE_LABEL_ENV:-}" ;;
      *"{{.Id}}"*) case "$ref" in *:3-*|*:3.*-*) printf '%s\n' "${FAKE_LABEL_ID:-sha256:aaa}" ;;
                                  *) printf '%s\n' "${FAKE_VERSION_ID:-sha256:aaa}" ;; esac ;;
    esac
    exit 0 ;;
esac
exit 0
STUB
chmod +x "$CHSTUBS/az" "$CHSTUBS/docker"
chan() { OUT="$(env PATH="$CHSTUBS:$PATH" MEMEX_LOCAL_HOME="$RHOME" "$@" 2>&1)"; RC=$?; }

chan FAKE_LABEL_ENV="PATH=/usr/bin
MESHWEAVER_PLATFORM_VERSION=3.1.10050" "$CLI" channel 3-mac
case "$RC:$OUT" in 0:3.1.10050) ok "a label resolves to the version its image reports" ;;
  *) bad "a label resolves to the version its image reports" "exited $RC: $OUT" ;; esac

chan FAKE_LABEL_ENV="PATH=/usr/bin" "$CLI" channel 3-latest
case "$RC:$OUT" in 0:*) bad "a label whose image reports NO version refuses" "exited 0: $OUT" ;;
  *"reports no MESHWEAVER_PLATFORM_VERSION"*) ok "a label whose image reports NO version refuses" ;;
  *) bad "a label whose image reports NO version refuses" "refused without saying why: $OUT" ;; esac

chan FAKE_LABEL_ENV="MESHWEAVER_PLATFORM_VERSION=3.1.10050" FAKE_LABEL_ID=sha256:aaa FAKE_VERSION_ID=sha256:bbb "$CLI" channel 3-mac
case "$RC:$OUT" in 0:*) bad "a label and a version tag naming DIFFERENT bytes refuse" "exited 0: $OUT" ;;
  *"DIFFERENT images"*) ok "a label and a version tag naming DIFFERENT bytes refuse" ;;
  *) bad "a label and a version tag naming DIFFERENT bytes refuse" "refused without saying why: $OUT" ;; esac

chan FAKE_LABEL_ENV="MESHWEAVER_PLATFORM_VERSION=3.1.10050" FAKE_PULL_FAILS=":3-enterprise" "$CLI" channel 3-enterprise
case "$RC:$OUT" in 0:*) bad "an unwritten (declared-only) label names its cause" "exited 0: $OUT" ;;
  *"declared and written"*) ok "an unwritten (declared-only) label names its cause" ;;
  *) bad "an unwritten (declared-only) label names its cause" "refused without saying why: $OUT" ;; esac

for notlabel in 3.1.10050 3.1.0-mac staging-abc1234-12 abc1234 main 3-Mac; do
  chan "$CLI" channel "$notlabel"
  case "$RC:$OUT" in 0:*) bad "'$notlabel' is refused as a channel label" "exited 0: $OUT" ;;
    *"not a channel label"*) ok "'$notlabel' is refused as a channel label" ;;
    *) bad "'$notlabel' is refused as a channel label" "refused without saying why: $OUT" ;; esac
done
for label in 3-latest 3.1-latest 3.0.0-latest 3-mac 3-enterprise 3.1-stable; do
  chan FAKE_LABEL_ENV="MESHWEAVER_PLATFORM_VERSION=3.1.10050" "$CLI" channel "$label"
  case "$RC" in 0) ok "'$label' is accepted as a channel label" ;;
    *) bad "'$label' is accepted as a channel label" "exited $RC: $OUT" ;; esac
done
rm -rf "$CHSTUBS"

# Static: up/update hand the channel to the pull, and --tag (an explicit version) clears it.
for c in cmd_up cmd_update; do
  body="$(awk -v f="^${c}\\\\(\\\\)" '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
  # shellcheck disable=SC2016  # the single-quoted text is the source being searched for
  case "$body" in
    *'--channel) shift; channel='*'--tag) shift; acr_tag='*'channel="" ;;'*'image_pull_acr "$acr_tag" "$channel"'*)
      ok "${c} accepts --channel, lets --tag override it, and resolves it in the pull" ;;
    *) bad "${c} accepts --channel, lets --tag override it, and resolves it in the pull" "not wired in ${c}()" ;;
  esac
done
# Static: the autoroll launchd job carries the channel, or the watcher would silently follow `main`.
# shellcheck disable=SC2016  # a literal '${CHANNEL}' is the text being searched for
case "$(cat "$CLI")" in
  *'<key>MEMEX_CHANNEL</key><string>${CHANNEL}</string>'*) ok "autoroll's launchd job carries MEMEX_CHANNEL" ;;
  *) bad "autoroll's launchd job carries MEMEX_CHANNEL" "the plist never sets it — the watcher would follow main" ;;
esac

# The port-forward agent gets the port the CLI chose. launchd does not inherit the invoking shell's
# environment, so MEMEX_PORT=9443 used to start the forward on 8443 while the CLI verified 9443.
# The template must carry the token, install_launchd must fill it, and a render with the same three
# substitutions must leave no token behind — so a token one side has and the other lacks is red.
PLIST_TEMPLATE="$HERE/../share/com.memex.local.plist"
case "$(cat "$PLIST_TEMPLATE")" in
  *'<key>MEMEX_PORT</key>'*'<string>__PORT__</string>'*) ok "the launchd template carries MEMEX_PORT as __PORT__" ;;
  *) bad "the launchd template carries MEMEX_PORT as __PORT__" "launchd would start the forward on the default port" ;;
esac
install_body="$(awk -v f='^install_launchd\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
# shellcheck disable=SC2016  # a literal '${HOST_PORT}' is the text being searched for
case "$install_body" in
  *'-e "s|__PORT__|${HOST_PORT}|g"'*) ok "install_launchd substitutes __PORT__ with the chosen HOST_PORT" ;;
  *) bad "install_launchd substitutes __PORT__ with the chosen HOST_PORT" "not in install_launchd(): ${install_body}" ;;
esac
# shellcheck disable=SC2016  # a literal '${share}' is the text being searched for
case "$install_body" in
  *'-e "s|__SHARE__|${share}|g"'*) ok "install_launchd substitutes __SHARE__ so the agent can run the toolchain resolver" ;;
  *) bad "install_launchd substitutes __SHARE__" "not in install_launchd()" ;;
esac
rendered="$(PF_SCRIPT=/x/pf.sh PF_LOG=/x/pf.log HOST_PORT=9443 SHARE=/x/share bash -c '
  sed -e "s|__SCRIPT__|${PF_SCRIPT}|g" -e "s|__LOG__|${PF_LOG}|g" -e "s|__PORT__|${HOST_PORT}|g" -e "s|__SHARE__|${SHARE}|g" "$1"' _ "$PLIST_TEMPLATE")"
case "$rendered" in
  *__SCRIPT__*|*__LOG__*|*__PORT__*|*__SHARE__*) bad "the rendered launchd plist has no token left" "$(grep -n -E '__(SCRIPT|LOG|PORT|SHARE)__' <<<"$rendered")" ;;
  *'<key>MEMEX_PORT</key>'*'<string>9443</string>'*) ok "MEMEX_PORT=9443 reaches the rendered launchd agent" ;;
  *) bad "MEMEX_PORT=9443 reaches the rendered launchd agent" "$rendered" ;;
esac

echo "── toolchain: ONE manifest, floors, existing-first then vendored (share/tools.sh) ──"

# The manifest the CLI, the .pkg build and the .pkg postinstall all read, pinned against the formula:
# every `direct` tool row is a depends_on, every depends_on is a tool row. Lima is `indirect` (brew's
# colima depends on it) and so is NOT expected in the formula.
MANIFEST="$HERE/../share/tools.manifest"
FORMULA="$HERE/../Formula/memex-local.rb"
formula_deps="$(grep -E '^  depends_on "' "$FORMULA" | sed 's/^  depends_on "\([^"]*\)".*/\1/' | sort)"   # the LINE form only — a depends_on quoted in a comment is not a dependency
manifest_direct="$(awk '$1 == "tool" && $5 == "direct" { print $4 }' "$MANIFEST" | sort)"
if [ "$formula_deps" = "$manifest_direct" ]; then ok "the formula's depends_on set IS the manifest's direct tool set (no drift)"
else bad "formula depends_on == manifest direct tools" "formula: $(printf '%s' "$formula_deps" | tr '\n' ' ') / manifest: $(printf '%s' "$manifest_direct" | tr '\n' ' ')"; fi
for name in $(awk '$1 == "tool" { print $2 }' "$MANIFEST"); do
  floor="$(awk -v n="$name" '$1 == "tool" && $2 == n { print $6 }' "$MANIFEST")"
  case "$floor" in -|[0-9]*.[0-9]*.[0-9]*) ok "manifest: $name has a floor ($floor)" ;; *) bad "manifest: $name has a floor" "got '$floor'" ;; esac
done
# preflight's `need` list must be manifest tools (the floors apply to every tool preflight requires).
pre_body="$(awk -v f='^preflight\\(\\)' '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
for t in colima kubectl helm mkcert ollama; do
  case "$pre_body" in *"need $t "*) ok "preflight needs $t (a manifest tool, floor-checked)" ;; *) bad "preflight needs $t" "$pre_body" ;; esac
done
case "$pre_body" in *"tools_activate"*) ok "preflight activates the vendored fallbacks the resolution chose" ;; *) bad "preflight calls tools_activate" "$pre_body" ;; esac

# The resolver, in the four states the maintainer named. Stubs print each tool's real version banner.
TT="$(mktemp -d)"
TEX="$TT/existing"; TPRE="$TT/prefix"; mkdir -p "$TEX" "$TPRE/libexec/vendor"
# 🚨 The resolver scans EVERY directory on PATH, so a PATH ending in /usr/bin would let a RUNNER's own
# kubectl/helm (an Ubuntu runner ships /usr/bin/kubectl 1.37.1) satisfy a floor the fixture meant to
# fail. The tests therefore run with the fixtures plus a directory holding ONLY the utilities the
# code needs, linked from the system — never the system directories themselves.
TSYS="$TT/sys"; mkdir -p "$TSYS"
for u in bash sh awk cut head tail grep sed tr mktemp ln rm mkdir dirname basename readlink ls wc cat date id uname stat sort env sleep kill chmod cp install touch true false printf nohup openssl curl; do
  for d in /usr/bin /bin /usr/sbin /opt/homebrew/bin /usr/local/bin; do [ -x "$d/$u" ] && { ln -sf "$d/$u" "$TSYS/$u"; break; }; done
done
tstub() { printf '#!/bin/bash\nprintf "%%s\\n" "%s"\n' "$3" > "$1/$2"; chmod +x "$1/$2"; }
tvend() { mkdir -p "$TPRE/libexec/vendor/$1/bin"; tstub "$TPRE/libexec/vendor/$1/bin" "$2" "$3"; }
tvend colima colima "colima version 0.10.3"; tvend lima limactl "limactl version 2.2.1"; tvend kubectl kubectl "Client Version: v1.37.1"
tvend helm helm "v4.3.1+gabc"; tvend mkcert mkcert "v1.4.4"
texisting_all() {
  rm -rf "$TEX"; mkdir -p "$TEX"
  tstub "$TEX" colima "colima version 0.10.3"; tstub "$TEX" limactl "limactl version 2.2.0"; tstub "$TEX" kubectl "Client Version: v1.37.0"
  tstub "$TEX" helm "v4.2.4+g"; tstub "$TEX" mkcert "v1.4.4"; tstub "$TEX" ollama "ollama version is 0.33.2"; tstub "$TEX" socket_vmnet ""
  tstub "$TEX" openssl@3 "OpenSSL 3.6.4 1 Dec 2026"
}
# resolve <tool> → the resolver's tab-separated line, with the fake PATH and prefix.
resolve() { OUT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tool_resolve "$2"' _ "$HERE/../share" "$1" 2>&1)"; RC=$?; }
texisting_all
for t in colima lima kubectl helm mkcert ollama socket_vmnet; do resolve "$t"; case "$RC:$OUT" in 0:"$t	existing	$TEX/"*"	ok	") ;; *) bad "all present and satisfying → $t resolves to the EXISTING copy" "rc=$RC: $OUT"; continue ;; esac; done
ok "all present and satisfying → every tool resolves to the existing copy (nothing vendored chosen)"
resolve kubectl; case "$OUT" in *"	1.37.0	1.31.0	ok	") ok "the existing kubectl reports 1.37.0 against the floor 1.31.0" ;; *) bad "kubectl version + floor" "$OUT" ;; esac
# tools_activate → "<selection dir> | <PATH>" ; the selection dir holds one link per resolved tool.
activate() { ACT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tools_activate; printf "%s|%s" "$MEMEX_TOOLS_SELECTED" "$PATH"' _ "$HERE/../share")"; SEL="${ACT%%|*}"; APATH="${ACT#*|}"; }
activate
[ "$APATH" = "$SEL:$TEX:$TSYS" ] && ok "tools_activate prepends ONE selection directory to PATH" || bad "tools_activate prepends the selection dir" "$APATH"
[ "$(readlink "$SEL/colima")" = "$TEX/colima" ] && [ "$(readlink "$SEL/kubectl")" = "$TEX/kubectl" ] && ok "every selection link points at the EXISTING copy when every tool is existing" || bad "selection links → existing" "$(ls -l "$SEL")"
[ "$(ls "$SEL" | wc -l | tr -d ' ')" = "8" ] && [ ! -e "$SEL/openssl" ] && ok "the selection holds exactly the 8 manifest tools, and macOS's openssl is not replaced" || bad "selection count" "$(ls "$SEL")"
rm -rf "$SEL"
rm -f "$TEX/helm"
resolve helm; case "$RC:$OUT" in 0:"helm	vendored	$TPRE/libexec/vendor/helm/bin/helm	4.3.1	3.16.0	ok	nothing existing") ok "one missing (helm) → the VENDORED copy, 'nothing existing'" ;; *) bad "one missing → vendored" "rc=$RC: $OUT" ;; esac
resolve colima; case "$OUT" in colima*existing*) ok "…and colima (present) still resolves to the existing copy" ;; *) bad "colima unaffected" "$OUT" ;; esac
activate
[ "$(readlink "$SEL/helm")" = "$TPRE/libexec/vendor/helm/bin/helm" ] && [ "$(readlink "$SEL/colima")" = "$TEX/colima" ] && ok "the selection links helm → VENDORED and colima → existing" || bad "selection mixes vendored + existing" "$(ls -l "$SEL")"
rm -rf "$SEL"
# Activating TWICE in one process (up → observability) must not turn the links into self-references.
ACT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tools_activate; tools_activate; readlink "$MEMEX_TOOLS_SELECTED/colima"; "$MEMEX_TOOLS_SELECTED/colima" version; rm -rf "$MEMEX_TOOLS_SELECTED"' _ "$HERE/../share" 2>&1)"
case "$ACT" in "$TEX/colima"*"colima version 0.10.3"*) ok "a second tools_activate keeps the links pointing at the real executables (no self-reference)" ;; *) bad "second activation self-links" "$ACT" ;; esac
# A CHILD inheriting the parent's selection on PATH gets its OWN directory and never removes the parent's.
ACT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tools_activate; parent="$MEMEX_TOOLS_SELECTED"; bash -c ". \"$1/tools.sh\"; tools_activate; echo child=\$MEMEX_TOOLS_SELECTED; readlink \"\$MEMEX_TOOLS_SELECTED/helm\"; tools_deactivate" _ "$1"; echo "parent=$parent"; [ -d "$parent" ] && echo parent-kept; rm -rf "$parent"' _ "$HERE/../share" 2>&1)"
child="$(sed -n 's/^child=//p' <<<"$ACT")"; parent="$(sed -n 's/^parent=//p' <<<"$ACT")"
if [ -n "$child" ] && [ "$child" != "$parent" ] && grep -q '/helm$' <<<"$ACT" && grep -q '^parent-kept$' <<<"$ACT"; then
  ok "a child process activating under an inherited selection owns its own dir, links to the real executable, and leaves the parent's dir alone"
else bad "child selection ownership" "$ACT"; fi
# The selection must be FIRST even when PATH already carries it later (an agent prepended Homebrew's dirs).
ACT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tools_activate; sel="$MEMEX_TOOLS_SELECTED"; export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"; tools_activate; printf "%s|%s" "$sel" "$PATH"; rm -rf "$sel"' _ "$HERE/../share")"
sel="${ACT%%|*}"; apath="${ACT#*|}"
case "$apath" in "$sel:/opt/homebrew/bin:/usr/local/bin:$TEX:$TSYS") ok "re-activation moves the selection dir back to the FRONT of PATH (once, not twice)" ;; *) bad "selection first on re-activation" "$apath" ;; esac
# A stale fallback link in <prefix>/bin AHEAD on PATH must not win: the selection dir precedes everything.
mkdir -p "$TPRE/bin"; ln -sfn "$TPRE/libexec/vendor/colima/bin/colima" "$TPRE/bin/colima"
ACT="$(env PATH="$TPRE/bin:$TEX:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tools_activate; command -v colima; rm -rf "$MEMEX_TOOLS_SELECTED"' _ "$HERE/../share")"
case "$ACT" in */memex-tools.*/colima) ok "with a stale fallback FIRST on PATH, 'colima' still resolves through the selection (→ the existing copy)" ;; *) bad "selection beats a stale fallback" "$ACT" ;; esac
rm -rf "${TPRE:?}/bin"
tstub "$TEX" kubectl "Client Version: v1.20.0"
resolve kubectl; case "$RC:$OUT" in 0:"kubectl	vendored	"*"	1.37.1	1.31.0	ok	existing $TEX/kubectl is 1.20.0, below the floor 1.31.0") ok "one below the floor (kubectl 1.20.0) → the vendored copy, and the note says why" ;; *) bad "below floor → vendored with reason" "rc=$RC: $OUT" ;; esac
activate
[ "$(readlink "$SEL/kubectl")" = "$TPRE/libexec/vendor/kubectl/bin/kubectl" ] && ok "a below-floor existing kubectl EARLIER on PATH is overridden: the selection links the vendored one" || bad "selection overrides below-floor existing" "$(ls -l "$SEL")"
rm -rf "$SEL"
tstub "$TEX" kubectl "no version here"
resolve kubectl; case "$OUT" in *"reports no version"*) ok "an existing copy that reports no version is passed over, and the note says so" ;; *) bad "no-version existing passed over" "$OUT" ;; esac
# A VENDORED copy that prints no version is damaged: never substituted by the pin, never activated.
tvend kubectl kubectl ""
resolve kubectl; case "$RC:$OUT" in 1:"kubectl	existing	$TEX/kubectl	?	1.31.0	no-version	"*"vendored $TPRE/libexec/vendor/kubectl/bin/kubectl reports no version (damaged or incompatible — not activated)") ok "a vendored copy reporting NO version is refused (not read as its pin), exit 1, the note says why" ;; *) bad "vendored no-version refused" "rc=$RC: $OUT" ;; esac
tvend kubectl kubectl "Client Version: v1.37.1"
texisting_all; rm -f "$TEX/ollama"
resolve ollama; case "$RC:$OUT" in 1:"ollama	missing	-	-	0.5.0	missing	not on PATH and not vendored — brew install ollama") ok "missing with nothing vendored → kind missing, exit 1, the brew formula named" ;; *) bad "missing, not vendored" "rc=$RC: $OUT" ;; esac
tstub "$TEX" helm "v3.2.0"; rm -rf "$TPRE/libexec/vendor/helm"
resolve helm; case "$RC:$OUT" in 1:"helm	existing	$TEX/helm	3.2.0	3.16.0	below-floor	existing $TEX/helm is 3.2.0, below the floor 3.16.0") ok "below the floor with nothing vendored → verdict below-floor, exit 1" ;; *) bad "below floor, nothing vendored" "rc=$RC: $OUT" ;; esac
tvend helm helm "v4.3.1+gabc"
# A below-floor copy FIRST on PATH must not hide a satisfying one behind it; the skipped one is named.
texisting_all; TEX2="$TT/existing2"; mkdir -p "$TEX2"; tstub "$TEX" helm "v3.2.0"; tstub "$TEX2" helm "v4.2.4+g"
OUT="$(env PATH="$TEX:$TEX2:$TSYS" MEMEX_PREFIX="$TPRE" bash -c '. "$1/tools.sh"; tool_resolve helm' _ "$HERE/../share" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:"helm	existing	$TEX2/helm	4.2.4	3.16.0	ok	skipped: existing $TEX/helm is 3.2.0, below the floor 3.16.0") ok "helm 3.2.0 first and 4.2.4 second on PATH → the satisfying second copy is chosen, the skipped one named" ;; *) bad "scan past a below-floor first copy" "rc=$RC: $OUT" ;; esac
rm -rf "$TEX2"; texisting_all
# A re-run resolves identically (pure: no state is written by resolving).
resolve helm; first="$OUT"; resolve helm; [ "$OUT" = "$first" ] && ok "resolving twice gives the same answer (the resolver writes nothing)" || bad "resolver pure" "$first vs $OUT"
# `need` through the CLI's own definition: a tool below its floor is refused BY NAME with floor + remedy.
texisting_all; tstub "$TEX" helm "v3.2.0"; rm -rf "$TPRE/libexec/vendor/helm"
OUT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" MEMEX_LOCAL_LIB=1 bash -c '. "$1"; need helm helm' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "need refuses a tool below its floor" "exited 0: $OUT" ;;
  *"required tool 'helm' is below-floor"*"floor 3.16.0"*"brew install helm"*"Memex installer, which carries 4.3.1"*) ok "need refuses helm 3.2.0 by name, with the floor, the brew remedy and the installer's pinned version" ;;
  *) bad "need's refusal names floor + remedies" "rc=$RC: $OUT" ;; esac
OUT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" MEMEX_LOCAL_LIB=1 bash -c '. "$1"; need colima colima && echo accepted' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:accepted) ok "need accepts an existing tool at/above its floor" ;; *) bad "need accepts a satisfying tool" "rc=$RC: $OUT" ;; esac
# A name no runner has (an Ubuntu runner HAS /usr/bin/docker, which made this pass vacuously once).
OUT="$(env PATH="$TEX:$TSYS" MEMEX_PREFIX="$TPRE" MEMEX_LOCAL_LIB=1 bash -c '. "$1"; need frobnicator-xyz frobnicator' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "need still refuses a non-manifest tool that is absent" "exited 0" ;; *"required tool 'frobnicator-xyz' not found"*"brew install frobnicator"*) ok "need keeps the presence-only check for a non-manifest tool" ;; *) bad "need non-manifest" "$OUT" ;; esac

# `doctor` prints the table: per tool, which copy, from where, which version, whether it met the floor.
texisting_all; rm -f "$TEX/helm"; tvend helm helm "v4.3.1+gabc"; tstub "$TEX" kubectl "Client Version: v1.20.0"
# doctor also probes the cluster: the fake colima exits 0 and kubectl answers anything, so it runs through.
OUT="$(env PATH="$TEX:$STUBS:$TSYS" MEMEX_PREFIX="$TPRE" MEMEX_LOCAL_HOME="$TT/home" "$CLI" doctor 2>&1)"; RC=$?
case "$OUT" in *"TOOL          USES      VERSION   FLOOR    VERDICT     FROM"*) ok "doctor prints the toolchain table header" ;; *) bad "doctor table header" "$OUT" ;; esac
case "$OUT" in *"colima        existing  0.10.3    0.8.0    ok          $TEX/colima"*) ok "doctor: colima — existing, 0.10.3, floor 0.8.0, ok, from the existing path" ;; *) bad "doctor colima row" "$OUT" ;; esac
case "$OUT" in *"helm          vendored  4.3.1     3.16.0   ok          $TPRE/libexec/vendor/helm/bin/helm  (nothing existing)"*) ok "doctor: helm — vendored, 4.3.1, from libexec/vendor, because nothing existing" ;; *) bad "doctor helm row" "$OUT" ;; esac
# The suite's own stub kubectl (STUBS, no version) is also on this PATH and is named after the 1.20.0 copy.
case "$OUT" in *"kubectl       vendored  1.37.1    1.31.0   ok "*"(existing $TEX/kubectl is 1.20.0, below the floor 1.31.0"*) ok "doctor: kubectl — vendored over an existing 1.20.0, the reason printed" ;; *) bad "doctor kubectl row" "$OUT" ;; esac
case "$OUT" in *"every tool resolves at or above its floor"*) ok "doctor's verdict line: every tool resolves" ;; *) bad "doctor verdict line" "$OUT" ;; esac
case "$OUT" in *"Managed preferences (com.memex.local)"*) ok "doctor reports the managed-preference domain" ;; *) bad "doctor managed prefs section" "$OUT" ;; esac
rm -rf "$TT"

echo "── managed preferences pre-fill backlease enroll (fleet rollout) ──"
# An MDM profile in the com.memex.local domain supplies ControlUrl + DeploymentId; `defaults` is stubbed,
# `launchctl` is stubbed, HOME is a scratch dir so no real LaunchAgent is touched.
MP="$(mktemp -d)"; mkdir -p "$MP/stubs" "$MP/home"
cat > "$MP/stubs/defaults" <<'STUB'
#!/bin/bash
key="${!#}"
case "$key" in ControlUrl) printf 'https://control.example.test\n' ;; DeploymentId) printf 'mac-mini-07\n' ;; *) exit 1 ;; esac
STUB
printf '#!/bin/bash\nexit 0\n' > "$MP/stubs/launchctl"
chmod +x "$MP/stubs/defaults" "$MP/stubs/launchctl"
mp_env() { env PATH="$MP/stubs:$STUBS:$PATH" HOME="$MP/home" MEMEX_LOCAL_HOME="$MP/home/.memex-local" "$@"; }
mp_env "$CLI" registry https://memex.example.test --id ci-mp >/dev/null 2>&1
OUT="$(mp_env "$CLI" backlease enroll 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"reports to https://control.example.test as 'mac-mini-07'"*) ok "backlease enroll with NO flags takes ControlUrl + DeploymentId from the managed preferences" ;;
  *) bad "enroll pre-filled from managed preferences" "rc=$RC: $OUT" ;; esac
grep -q 'Hosting__ReportTo: "https://control.example.test"' "$MP/home/.memex-local/backlease.yaml" 2>/dev/null && grep -q 'Hosting__Deployment: "mac-mini-07"' "$MP/home/.memex-local/backlease.yaml" \
  && ok "the back-lease layer carries the preference values" || bad "back-lease layer values" "$(cat "$MP/home/.memex-local/backlease.yaml" 2>/dev/null)"
OUT="$(mp_env "$CLI" backlease enroll --control https://other.example.test --deployment flag-wins 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"reports to https://other.example.test as 'flag-wins'"*) ok "an explicit flag wins over the managed preference" ;; *) bad "flag wins over preference" "rc=$RC: $OUT" ;; esac
OUT="$(env PATH="$STUBS:$PATH" HOME="$MP/home" MEMEX_LOCAL_HOME="$MP/home/.memex-local" "$CLI" backlease enroll 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "no flag and no preference → refused" "exited 0" ;; *"--control must be the control instance's https URL"*"managed preference com.memex.local ControlUrl"*) ok "no flag and no preference → refused, naming the flag AND the preference key" ;; *) bad "refusal names flag + preference" "$OUT" ;; esac

echo "── the owner's opt-in: jobs and tokens are OFF until the owner says from whom (Hosting/BackLease §13) ──"
BLF="$MP/home/.memex-local/backlease.yaml"
has() { grep -qF "$1" "$BLF" 2>/dev/null; }
# a headless enrolment with no answer: both switches declared OFF, no source written
mp_env "$CLI" backlease enroll --control https://control.example.test --deployment mac-a </dev/null >/dev/null 2>&1
has 'Hosting__BackLease__Accept__Jobs__Enabled: "false"' && has 'Hosting__BackLease__Accept__Tokens__Enabled: "false"' && ! has 'Accept__Jobs__From__0' && ! has 'Accept__Tokens__From__0' \
  && ok "headless enrolment with no answer declares both switches OFF — the offered defaults are never applied" || bad "no answer = off" "$(cat "$BLF")"
# the flags opt in, with exactly the sources named
OUT="$(mp_env "$CLI" backlease enroll --control https://control.example.test --deployment mac-a --accept-jobs=control.net.meshweaver.cloud --job-channels mac --job-repos Systemorph/MeshWeaver.Plugins \
  --accept-tokens='*.meshweaver.cloud' --token-models qwen3.8:27b-mlx --token-max-concurrency 1 --residency CH </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && has 'Hosting__BackLease__Accept__Jobs__Enabled: "true"' && has 'Hosting__BackLease__Accept__Jobs__From__0: "control.net.meshweaver.cloud"' \
  && has 'Hosting__BackLease__Accept__Jobs__Channels__0: "mac"' && has 'Hosting__BackLease__Accept__Jobs__Repos__0: "Systemorph/MeshWeaver.Plugins"' \
  && has 'Hosting__BackLease__Accept__Tokens__Enabled: "true"' && has 'Hosting__BackLease__Accept__Tokens__From__0: "*.meshweaver.cloud"' \
  && has 'Hosting__BackLease__Accept__Tokens__Models__0: "qwen3.8:27b-mlx"' && has 'Hosting__BackLease__Accept__Tokens__MaxConcurrency: "1"' && has 'Hosting__BackLease__Accept__Tokens__Residency: "CH"' \
  && ok "the opt-in flags write every Accept key, sources and models as given" || bad "opt-in flags" "rc=$RC $OUT $(cat "$BLF")"
case "$OUT" in *"accepts JOBS from: control.net.meshweaver.cloud"*"accepts TOKEN requests from: *.meshweaver.cloud"*) ok "enrolment prints what the Mac accepts and from whom" ;; *) bad "enroll prints the opt-in" "$OUT" ;; esac
# re-running without answers keeps them (idempotent: the current answers are the defaults)
mp_env "$CLI" backlease enroll --control https://control.example.test --deployment mac-a </dev/null >/dev/null 2>&1
has 'Hosting__BackLease__Accept__Tokens__From__0: "*.meshweaver.cloud"' && has 'Hosting__BackLease__Accept__Jobs__Enabled: "true"' \
  && ok "re-enrolling with no answer keeps the owner's answers" || bad "re-enroll keeps answers" "$(cat "$BLF")"
# withdrawing one class touches nothing else
mp_env "$CLI" backlease enroll --control https://control.example.test --deployment mac-a --host-load-max 85 </dev/null >/dev/null 2>&1
OUT="$(mp_env "$CLI" backlease accept tokens --off </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && has 'Hosting__BackLease__Accept__Tokens__Enabled: "false"' && has 'Hosting__BackLease__Accept__Jobs__Enabled: "true"' \
  && has 'Hosting__BackLease__HostLoadMax: "85%"' && has 'Hosting__ReportTo: "https://control.example.test"' && has 'Hosting__Deployment: "mac-a"' \
  && ok "accept tokens --off withdraws tokens only; jobs, the ceilings and the enrolment stand" || bad "accept --off" "rc=$RC $OUT $(cat "$BLF")"
mp_env "$CLI" backlease accept tokens --from '*.meshweaver.cloud' --models qwen3.8:27b-mlx --residency CH </dev/null >/dev/null 2>&1
has 'Hosting__BackLease__Accept__Tokens__Enabled: "true"' && ok "accept tokens --from … switches tokens back on" || bad "accept tokens on" "$(cat "$BLF")"
# the bootstrap's convergence (fleet-bootstrap.sh, MeshWeaver.Deploy#664) passes EVERY declared list, empty ones as `--x=`: an
# empty value CLEARS that list (a profile that dropped a narrowing), the others stand as given
mp_env "$CLI" backlease accept jobs --from=control.net.meshweaver.cloud --channels=mac --repos=Systemorph/MeshWeaver.Plugins </dev/null >/dev/null 2>&1
OUT="$(mp_env "$CLI" backlease accept jobs --from=control.net.meshweaver.cloud --channels= --repos= </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && has 'Hosting__BackLease__Accept__Jobs__Enabled: "true"' && has 'Hosting__BackLease__Accept__Jobs__From__0: "control.net.meshweaver.cloud"' \
  && ! has 'Accept__Jobs__Channels__0' && ! has 'Accept__Jobs__Repos__0' && has 'Hosting__BackLease__Accept__Tokens__Enabled: "true"' \
  && ok "accept jobs --channels= --repos= clears those narrowings (the bootstrap's converge form); jobs stay on, tokens untouched" || bad "empty list clears" "rc=$RC $OUT $(cat "$BLF")"
# refusals: a bad pattern, tokens without models, a headless accept with nothing to say
OUT="$(mp_env "$CLI" backlease accept jobs --from 'not a host!' </dev/null 2>&1)" && bad "a bad pattern accepted" "$OUT" \
  || case "$OUT" in *"is not an instance pattern"*) ok "a malformed instance pattern is refused, never widened" ;; *) bad "bad pattern message" "$OUT" ;; esac
OUT="$(mp_env "$CLI" backlease accept jobs --from meshweaver </dev/null 2>&1)" && bad "a single-label pattern accepted" "$OUT" || ok "a bare single-label name is not a pattern"
OUT2="$(mp_env "$CLI" backlease accept tokens --from '*' --models= </dev/null 2>&1)" && bad "tokens without models accepted" "$OUT2" \
  || case "$OUT2" in *"name the models"*) ok "tokens switched on without models is refused" ;; *) bad "tokens without models message" "$OUT2" ;; esac
OUT="$(mp_env "$CLI" backlease accept jobs </dev/null 2>&1)" && bad "headless accept with no flags accepted" "$OUT" \
  || case "$OUT" in *"give --from"*) ok "a headless 'accept jobs' with no flags is refused — nothing is assumed" ;; *) bad "headless accept message" "$OUT" ;; esac
# --dry-run validates by the same rules and writes nothing (first-attach.sh checks its answers this way first)
before="$(cat "$BLF")"
mp_env "$CLI" backlease accept jobs --off --dry-run </dev/null >/dev/null 2>&1 && [ "$(cat "$BLF")" = "$before" ] \
  && ok "accept --dry-run validates and writes nothing" || bad "dry run wrote" "$(diff <(printf '%s' "$before") "$BLF")"
mp_env "$CLI" backlease accept tokens --from 'bad pattern!' --dry-run </dev/null >/dev/null 2>&1 && bad "dry run accepted a bad pattern" "" \
  || ok "accept --dry-run refuses a malformed answer"
FA="$HERE/../../backlease/first-attach.sh"
[ "$(grep -n -- '--dry-run >/dev/null' "$FA" | head -1 | cut -d: -f1)" -lt "$(grep -n '^echo "== 0/6 preconditions"' "$FA" | cut -d: -f1)" ] \
  && ok "first-attach validates both opt-in answers BEFORE it changes any infrastructure" || bad "first-attach validates late" ""
grep -q "case \"\$acc_jobs\" in '') ;;" "$FA" && grep -q '\[ "${#jobs_args\[@\]}" -eq 0 \] ||' "$FA" \
  && ok "first-attach leaves an unanswered class at its saved answer (a re-run never resets consent)" || bad "first-attach preserves answers" ""
grep -q 'saved_list ${P}__Jobs__Channels)" \] || jobs_args+=(--channels mac)' "$FA" \
  && ok "first-attach narrows jobs to channel mac only when no channel list is saved (a saved list is the owner's)" || bad "first-attach keeps saved channels" ""
# step 6: the host FOLLOWS the sealed set from then on, unless attached pinned
grep -q 'follow-set.py" --install --profile "$profile" --follow "$follow" --api "$api" --chart "$chart"' "$FA" \
  && [ "$(grep -n '^echo "== 6/6 follow' "$FA" | cut -d: -f1)" -gt "$(grep -n '^helm upgrade --install build-host-mac' "$FA" | cut -d: -f1)" ] \
  && ok "first-attach installs the set follower after the runners exist (step 6)" || bad "first-attach follow step" ""
grep -q 'follow-set.py" --uninstall --profile "$profile"' "$FA" && ok "first-attach --follow off removes the follower (a pinned host stays pinned)" || bad "first-attach follow off" ""
OUT="$(bash "$FA" "${FA_ARGS[@]}" --follow 'Not A Channel' </dev/null 2>&1)"; case "$OUT" in *"--follow must be a channel name or off"*) ok "first-attach refuses a --follow that is not a channel or off" ;; *) bad "first-attach --follow validation" "$OUT" ;; esac
OUT="$(bash "$FA" --token-models 2>&1)"; case "$OUT" in *"--token-models needs model names"*) ok "first-attach names a value flag given last without its value" ;; *) bad "first-attach bare \$2" "$OUT" ;; esac
OUT="$(bash "$FA" --accept-jobs= 2>&1)"; case "$OUT" in *"--accept-jobs needs instance patterns"*) ok "first-attach reads --accept-jobs=<patterns> as --accept-jobs <patterns> (an empty one is named, not skipped)" ;; *) bad "first-attach equals form" "$OUT" ;; esac
OUT="$(bash "$FA" --accept-tokens='*.meshweaver.cloud' 2>&1)"; case "$OUT" in *"unknown argument"*) bad "first-attach refuses --accept-tokens=…" "$OUT" ;; *) ok "first-attach takes --accept-tokens=<patterns> (no unknown-argument refusal)" ;; esac
# a bare `*` is a pattern, never a glob over the working directory's files
(cd "$HERE" && mp_env "$CLI" backlease accept tokens --from '*' --models qwen3.8:27b-mlx </dev/null >/dev/null 2>&1)
has 'Hosting__BackLease__Accept__Tokens__From__0: "*"' && ! has 'Accept__Tokens__From__1' && ok "'*' is written as the pattern '*', never expanded to file names" || bad "star pattern globbed" "$(grep Tokens__From "$BLF")"
OUT="$(mp_env "$CLI" backlease status </dev/null 2>&1)"
case "$OUT" in *"accepts JOBS from"*) ok "backlease status prints the opt-in" ;; *) bad "status prints opt-in" "$OUT" ;; esac
rm -rf "$MP"

echo "── fleet join: the enrolment code opens only with this Mac's key (MacStudioFleet §2b) ──"
FJ="$(mktemp -d)"; mkdir -p "$FJ/home/.memex-local/enrol"
fj_lib() { env HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; $1"; }
# The pure helpers: request encoding, the key fingerprint, the value fingerprint format.
req="$(fj_lib 'fleet_request studio-2 host-a jroe C02X AAAA')"
dec="$(printf '%s' "$req" | tr '_-' '/+' | awk '{ n = length($0) % 4; if (n) $0 = $0 substr("===", 1, 4 - n); print }' | base64 -d 2>/dev/null)"
[ "$dec" = '{"v":1,"deployment":"studio-2","host":"host-a","user":"jroe","machine":"C02X","key":"AAAA"}' ] \
  && ok "fleet_request is base64url of the v1 JSON the control page parses" || bad "fleet_request" "$dec"
case "$req" in *[+/=]*) bad "fleet_request is URL-safe" "$req" ;; *) ok "fleet_request is URL-safe (no + / =)" ;; esac
[ "$(fj_lib 'fleet_fact "a<b>c;d"')" = "abcd" ] && ok "fleet_fact keeps only the characters the control page admits" || bad "fleet_fact" "$(fj_lib 'fleet_fact "a<b>c;d"')"
[ "$(fj_lib 'fleet_value_fingerprint abc')" = "sha256:$(printf abc | shasum -a 256 | cut -c1-12)" ] \
  && ok "fleet_value_fingerprint is the control instance's sha256:<12 hex>" || bad "fleet_value_fingerprint" "$(fj_lib 'fleet_value_fingerprint abc')"
KEY="$FJ/home/.memex-local/enrol/studio-2.key.pem"
# The join's two keys, the way it makes them: <x>.key.pem (RSA-3072) and <x>.kem.pem (ML-KEM-768).
PQ="$(fj_lib 'fleet_pq_openssl; printf %s "$FLEET_OPENSSL"')"
[ -x "$PQ" ] && ok "an OpenSSL with ML-KEM-768 is found ($("$PQ" version | cut -d' ' -f1,2))" || bad "OpenSSL with ML-KEM" "none found: $PQ"
kem_of() { printf '%s.kem.pem' "${1%.key.pem}"; }
new_keys() { ( umask 077; openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$1" 2>/dev/null; "$PQ" genpkey -algorithm ML-KEM-768 -out "$(kem_of "$1")" 2>/dev/null ); }
new_keys "$KEY"
fp="$(fj_lib "fleet_pq_openssl; fleet_key_fingerprint '$KEY' '$(kem_of "$KEY")'")"
want="$({ openssl pkey -in "$KEY" -pubout -outform DER; "$PQ" pkey -in "$(kem_of "$KEY")" -pubout -outform DER; } 2>/dev/null | shasum -a 256 | cut -c1-32)"
[ "$(printf '%s' "$fp" | tr -d ' ')" = "$want" ] && [ "$(printf '%s' "$fp" | awk '{print NF}')" = "8" ] \
  && ok "the fingerprint is the shasum of both DER keys in eight groups of four (what the control page shows)" || bad "key fingerprint" "$fp vs $want"
# Seal a payload exactly as the control instance does (EnrolmentSeal): RSA-OAEP-SHA256, then AES under an ML-KEM secret,
# the ML-KEM ciphertext in front. seal_rsa is the block of before, which must no longer open.
# (the public key goes through a file: bash 3.2's process substitution inside $(…) is not reliable)
seal_inner() { openssl pkey -in "$2" -pubout -out "$FJ/seal-pub.pem" 2>/dev/null
  printf '%s' "$1" | openssl pkeyutl -encrypt -pubin -inkey "$FJ/seal-pub.pem" \
  -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 -pkeyopt rsa_mgf1_md:sha256 2>/dev/null; }
seal_rsa() { seal_inner "$1" "$2" | base64 | tr -d '\n'; }
seal() { seal_inner "$1" "$2" > "$FJ/seal.inner"
  "$PQ" pkey -in "${3:-$(kem_of "$2")}" -pubout -out "$FJ/seal-kem.pem" 2>/dev/null
  "$PQ" pkeyutl -encap -pubin -inkey "$FJ/seal-kem.pem" -out "$FJ/seal.ct" -secret "$FJ/seal.secret" 2>/dev/null
  od -An -v -tx1 "$FJ/seal.secret" | tr -d ' \n' > "$FJ/seal.pass"
  "$PQ" enc -aes-256-cbc -pbkdf2 -iter 10000 -md sha256 -salt -pass "file:$FJ/seal.pass" -in "$FJ/seal.inner" -out "$FJ/seal.outer" 2>/dev/null
  cat "$FJ/seal.ct" "$FJ/seal.outer" | base64 | tr -d '\n'; }
M="$(printf 'a%.0s' $(seq 64))"; C="$(printf 'b%.0s' $(seq 64))"
# (payload built first: bash 3.2 splits escaped quotes nested inside "$(…)")
P2='{"v":1,"d":"studio-2","m":"'"$M"'","c":"'"$C"'"}'; P9='{"v":1,"d":"studio-9","m":"'"$M"'","c":"'"$C"'"}'
sealed="$(seal "$P2" "$KEY")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/code.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" "$CLI" fleet join --control https://control.example.test --id studio-2 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/code.txt" --owner owner1 --owner-email owner1@example.com 2>&1)"; RC=$?
grep -qx '    Auth__GlobalAdmins__0: "owner1"' "$FJ/home/.memex-local/values.local.yaml" && ok "fleet join --owner/--owner-email (executed) records the owner in the overlay" || bad "fleet join --owner flag" "$(grep -n Owner "$FJ/home/.memex-local/values.local.yaml")"
case "$RC:$OUT" in 0:*"joined as 'studio-2'"*) ok "fleet join opens a code sealed to its key and joins" ;; *) bad "fleet join with a good code" "rc=$RC: $OUT" ;; esac
# no managed preferences and no Platform SSO: on an Intune-enrolled developer Mac the real com.memex.local
# profile carries an OwnerId, which would make this "ownerless" join find an owner and the test fail there only
mkdir -p "$FJ/noprefs"; for t in defaults app-sso; do printf '#!/bin/bash\nexit 1\n' > "$FJ/noprefs/$t"; chmod +x "$FJ/noprefs/$t"; done
OUT2="$(env PATH="$FJ/noprefs:$STUBS:$PATH" HOME="$FJ/home2" MEMEX_LOCAL_HOME="$FJ/home2/.memex-local" "$CLI" fleet join --control https://control.example.test --id studio-3 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/code.txt" 2>&1 </dev/null)"; RC2=$?
case "$RC2:$OUT2" in 0:*) bad "an unattended fleet join without an owner joined" "$OUT2" ;; *"no OWNER"*) ok "an unattended fleet join without an owner FAILS before anything is joined" ;; *) bad "ownerless join" "rc=$RC2 $OUT2" ;; esac
case "$OUT" in *"$M"*|*"$C"*) bad "fleet join never prints a key value" "a value is in the output" ;; *) ok "fleet join prints no key value (fingerprints only)" ;; esac
case "$OUT" in *"Hosting/Heartbeats/Enrol/"*) ok "fleet join prints the control instance's approval link" ;; *) bad "approval link" "$OUT" ;; esac
F="$FJ/home/.memex-local/fleet.yaml"
grep -q "Hosting__ModuleReportSecret: \"$M\"" "$F" 2>/dev/null && grep -q "Hosting__ControlInbox__Secret: \"$C\"" "$F" \
  && grep -q 'Hosting__ControlInbox__Url: "https://control.example.test/api/hooks/Hosting/PlatformBuilds"' "$F" \
  && ok "the fleet layer carries both keys and the control inbox URL" || bad "fleet layer content" "$(sed 's/"[ab]\{64\}"/<value>/' "$F" 2>/dev/null)"
# (ls, not stat: GNU `stat -f` is the FILESYSTEM report and prints to stdout, so a BSD-then-GNU fallback mis-reads)
fmode="$(ls -l "$F" 2>/dev/null | cut -c1-10)"
[ "$fmode" = "-rw-------" ] && ok "the fleet layer is 0600" || bad "fleet layer mode" "$fmode"
[ ! -e "$KEY" ] && [ ! -e "$(kem_of "$KEY")" ] && ok "both throw-away keys are deleted once the code is opened" || bad "throw-away key removed" "still at $KEY"
# A code sealed to ANOTHER key is refused by name; one issued for another id is refused by name.
new_keys "$KEY"; OTHER="$FJ/other.key.pem"; new_keys "$OTHER"
# The shared vector: an item the operator's script sealed, opened by the same function; MeshWeaver.Plugins opens it too.
VEC="$HERE/enrolment-seal-vector.json"; vec() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]], end="")' "$VEC" "$1"; }
vec rsaPkcs8 | base64 -d | openssl pkey -inform DER -out "$FJ/vec.key.pem" 2>/dev/null
vec kemPkcs8 | base64 -d | "$PQ" pkey -inform DER -out "$FJ/vec.kem.pem" 2>/dev/null
vec sealed | base64 -d > "$FJ/vec.ct"
fj_lib "fleet_unseal '$FJ/vec.ct' '$FJ/vec.key.pem' '$FJ/vec.kem.pem' '$FJ/vec.out'" >/dev/null 2>&1
[ "$(cat "$FJ/vec.out" 2>/dev/null)" = "$(vec plain)" ] && ok "the shared vector (sealed by the operator) opens" || bad "shared seal vector" "got '$(cat "$FJ/vec.out" 2>/dev/null)'"
[ "$(fj_lib "fleet_pq_openssl; fleet_key_fingerprint '$FJ/vec.key.pem' '$FJ/vec.kem.pem'")" = "$(vec fingerprint)" ] && ok "…and its keys show the vector's fingerprint" || bad "vector fingerprint" ""
# Each half alone is not enough, and an RSA-only block (the format before ML-KEM) is refused.
open_as() { fj_lib "fleet_open_code '$1' '$KEY' '$(kem_of "$KEY")' '$FJ/opened'" >/dev/null 2>&1 && [ "$(cat "$FJ/opened")" = "$P2" ]; }
open_as "mwenrol1.$(seal "$P2" "$KEY")" && ok "a block sealed to both keys opens" || bad "both keys" "did not open"
open_as "mwenrol1.$(seal "$P2" "$KEY" "$(kem_of "$OTHER")")" && bad "another ML-KEM key" "opened" || ok "a block sealed to another ML-KEM key does not open"
open_as "mwenrol1.$(seal "$P2" "$OTHER" "$(kem_of "$KEY")")" && bad "another RSA key" "opened" || ok "a block sealed to another RSA key does not open"
open_as "mwenrol1.$(seal_rsa "$P2" "$KEY")" && bad "an RSA-only block" "opened" || ok "a block sealed to the RSA key alone is refused"
sealed="$(seal "$P2" "$OTHER")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/wrong.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com "$CLI" fleet join --control https://control.example.test --id studio-2 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/wrong.txt" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a code for another key is refused" "exited 0" ;; *"does not open with this Mac's keys"*) ok "a code sealed to another key is refused by name" ;; *) bad "wrong-key refusal" "$OUT" ;; esac
sealed="$(seal "$P9" "$KEY")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/other-id.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com "$CLI" fleet join --control https://control.example.test --id studio-2 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/other-id.txt" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a code for another id is refused" "exited 0" ;; *"issued for 'studio-9'"*) ok "a code issued for another id is refused by name" ;; *) bad "other-id refusal" "$OUT" ;; esac
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com "$CLI" fleet join --control https://control.example.test --id Bad_Id --no-open 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a bad id is refused" "exited 0" ;; *"--id must be lower-case"*) ok "an id that cannot be a record id is refused" ;; *) bad "bad id refusal" "$OUT" ;; esac
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" "$CLI" fleet status 2>&1)"
case "$OUT" in *"JOINED as 'studio-2'"*"sha256:"*) ok "fleet status shows the join and the key fingerprints" ;; *) bad "fleet status" "$OUT" ;; esac
case "$OUT" in *"$M"*|*"$C"*) bad "fleet status never prints a key value" "a value is in the output" ;; *) ok "fleet status prints no key value" ;; esac
# Systemorph/Memex#1325, the status half #597 left: an overlay Hosting__ModuleReportSecret that differs from fleet.yaml's is
# the key the portal signs with, so `fleet status` must not vouch for fleet.yaml's alone. It names BOTH fingerprints and the
# remedy, prints neither value, and an overlay with the SAME key (negative control) keeps the plain fingerprint line.
SOV="$FJ/home/.memex-local/values.local.yaml"; [ ! -e "$SOV" ] || cp "$SOV" "$FJ/sov.before"
SKV='an-older-overlay-key-NEVER-PRINTED'
SMFP="sha256:$(printf '%s' "$M" | shasum -a 256 | cut -c1-12)"; SOFP="sha256:$(printf '%s' "$SKV" | shasum -a 256 | cut -c1-12)"
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\n' "$SKV" > "$SOV"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" "$CLI" fleet status 2>&1)"
grep -q "heartbeat key: .*outranks" <<<"$OUT" && grep -qF "$SOFP" <<<"$OUT" && grep -qF "$SMFP" <<<"$OUT" \
  && grep -q 'remedy: .*values.local.yaml.bak-fleet-key.*memex-local update' <<<"$OUT" \
  && ok "fleet status: a differing overlay heartbeat key is named as the one the portal uses, both fingerprints and the remedy" || bad "fleet status shadowed key" "$OUT"
case "$OUT" in *"$M"*|*"$SKV"*) bad "fleet status never prints a key value (shadowed)" "a value is in the output" ;; *) ok "...and prints neither key value" ;; esac
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\n' "$M" > "$SOV"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" "$CLI" fleet status 2>&1)"
grep -qF "heartbeat key:    $SMFP" <<<"$OUT" && ! grep -q 'outranks' <<<"$OUT" \
  && ok "NEGATIVE CONTROL: fleet status with an overlay holding the SAME key keeps the plain fingerprint line" || bad "fleet status same key" "$OUT"
if [ -e "$FJ/sov.before" ]; then mv "$FJ/sov.before" "$SOV"; else rm -f "$SOV"; fi
# Unattended (a device-management run): no code yet → the link is printed and kept, exit 3, nothing joined.
new_keys "$FJ/home/.memex-local/enrol/studio-3.key.pem"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home" MEMEX_LOCAL_HOME="$FJ/home/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com "$CLI" fleet join --control https://control.example.test --id studio-3 --no-open --no-update --no-accept-jobs --no-accept-tokens --wait 0 --code-file "$FJ/none.code" 2>&1)"; RC=$?
case "$RC:$OUT" in 3:*"WAITING for the approval on control"*) ok "unattended: no code yet → polls within its wait, says what it waits for, exit 3" ;; *) bad "unattended join waits" "rc=$RC: $OUT" ;; esac
grep -q '/Hosting/Heartbeats/Enrol/' "$FJ/home/.memex-local/enrol/studio-3.link" 2>/dev/null && ok "unattended: the approval link is kept in enrol/<id>.link" || bad "link kept" "$(cat "$FJ/home/.memex-local/enrol/studio-3.link" 2>/dev/null)"
[ -f "$FJ/home/.memex-local/enrol/studio-3.key.pem" ] && ok "unattended: the throw-away key is kept for the run that brings the code" || bad "key kept while waiting" "gone"
grep -q 'mode_args+=(-f "$FLEET_FILE")' "$CLI" && ok "helm_deploy layers the fleet file" || bad "helm_deploy layers the fleet file" "no -f \$FLEET_FILE"
# Systemorph/Memex#1325: every deploy re-deploys a shadowing overlay key, so helm_deploy says so where it layers fleet.yaml.
# (fixed-string matching only: BSD and GNU grep read '$(' and '+=(' differently as regular expressions)
HDF="$(fn_body helm_deploy | awk 'index($0, "mode_args+=(-f \"$FLEET_FILE\")") { on = 1 } on { print; n++ } n >= 8 { exit }')"
grep -qF 'fleet_report_key_shadowed' <<<"$HDF" && grep -qF 'warn "  remedy: $(fleet_report_key_remedy)"' <<<"$HDF" \
  && ok "helm_deploy warns, with the remedy, when the overlay's heartbeat key shadows fleet.yaml's" || bad "helm_deploy shadow warning" "$(fn_body helm_deploy | grep -n FLEET)"

# Systemorph/Memex#1325 - the overlay outranks the fleet layer. helm_deploy lists "-f $FLEET_FILE" inside mode_args
# and "-f $OVERLAY" AFTER it, so a Hosting__ModuleReportSecret left in values.local.yaml (the manual pairing an earlier
# fleet doctor asked for) is the key the portal actually signs its heartbeat with, while the key fleet join has just
# written to fleet.yaml is shadowed (control answers the old key with HTTP 401). A join that writes a new key must
# therefore not leave a differing overlay key behind: it removes the line, keeps a copy, and says which key it removed
# (by fingerprint, never by value).
FJ7="$FJ/home7"; mkdir -p "$FJ7/.memex-local/enrol"
KEY7="$FJ7/.memex-local/enrol/studio-7.key.pem"
new_keys "$KEY7"
STALE="$(printf 's%.0s' $(seq 64))"
OV7="$FJ7/.memex-local/values.local.yaml"
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\nconfig:\n  memex_portal:\n    Portal__InstanceName: "Local"\ningress:\n  host: "memex.localhost"\n' "$STALE" > "$OV7"
P7='{"v":1,"d":"studio-7","m":"'"$M"'","c":"'"$C"'"}'
sealed="$(seal "$P7" "$KEY7")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/code7.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ7" MEMEX_LOCAL_HOME="$FJ7/.memex-local" "$CLI" fleet join --control https://control.example.test --id studio-7 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/code7.txt" --owner owner1 --owner-email owner1@example.com 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"joined as 'studio-7'"*) ok "an overlay carrying an older report key: fleet join still joins" ;; *) bad "an overlay carrying an older report key: fleet join still joins" "rc=$RC: $OUT" ;; esac
grep -q "Hosting__ModuleReportSecret: \"$M\"" "$FJ7/.memex-local/fleet.yaml" 2>/dev/null \
  && ok "...and the fleet layer carries the key the code brought" || bad "...and the fleet layer carries the key the code brought" "$(sed 's/"[a-z0-9]\{64\}/<value>/' "$FJ7/.memex-local/fleet.yaml" 2>/dev/null)"
if grep -q 'Hosting__ModuleReportSecret' "$OV7"; then
  bad "fleet join removes an overlay Hosting__ModuleReportSecret that differs from the key it wrote (the overlay would outrank fleet.yaml)" \
      "$(grep -c 'Hosting__ModuleReportSecret' "$OV7") line(s) of the overlay still name a report key (sha256:$(printf '%s' "$STALE" | shasum -a 256 | cut -c1-12)); helm layers the overlay after fleet.yaml, so the portal keeps signing its heartbeat with it"
else ok "fleet join removes an overlay Hosting__ModuleReportSecret that differs from the key it wrote"; fi
if [ -f "$OV7.bak-fleet-key" ] && grep -q "Hosting__ModuleReportSecret: \"$STALE\"" "$OV7.bak-fleet-key"; then
  ok "...keeping a copy of the overlay as it was (values.local.yaml.bak-fleet-key)"
else bad "...keeping a copy of the overlay as it was (values.local.yaml.bak-fleet-key)" "$(ls "$FJ7/.memex-local" 2>&1 | tr '\n' ' ')"; fi
grep -qx '    Portal__InstanceName: "Local"' "$OV7" && grep -qx '  host: "memex.localhost"' "$OV7" && grep -qx '    Auth__GlobalAdmins__0: "owner1"' "$OV7" \
  && ok "...and nothing else in the overlay is touched (the owner the join just recorded stays)" || bad "...and nothing else in the overlay is touched" "$(grep -v 'Hosting__ModuleReportSecret' "$OV7")"
case "$OUT" in
  *"$STALE"*|*"$M"*|*"$C"*) bad "fleet join prints no key value while it removes the overlay key" "a key value is in the output" ;;
  *"Hosting__ModuleReportSecret"*"sha256:"*) ok "fleet join says which overlay key it removed, by fingerprint only" ;;
  *) bad "fleet join says which overlay key it removed, by fingerprint only" "the output never names Hosting__ModuleReportSecret with a sha256: fingerprint: $OUT" ;;
esac
# The negative control for the removal: an overlay with no report key is left alone, and no copy is written.
FJ8="$FJ/home8"; mkdir -p "$FJ8/.memex-local/enrol"
KEY8="$FJ8/.memex-local/enrol/studio-8.key.pem"
new_keys "$KEY8"
OV8="$FJ8/.memex-local/values.local.yaml"
printf 'config:\n  memex_portal:\n    Portal__InstanceName: "Local"\ningress:\n  host: "memex.localhost"\n' > "$OV8"
P8='{"v":1,"d":"studio-8","m":"'"$M"'","c":"'"$C"'"}'
sealed="$(seal "$P8" "$KEY8")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/code8.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ8" MEMEX_LOCAL_HOME="$FJ8/.memex-local" "$CLI" fleet join --control https://control.example.test --id studio-8 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/code8.txt" --owner owner1 --owner-email owner1@example.com 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ ! -e "$OV8.bak-fleet-key" ] && ok "an overlay with no report key is left alone: no copy is written" || bad "an overlay with no report key is left alone: no copy is written" "rc=$RC $(ls "$FJ8/.memex-local" 2>&1 | tr '\n' ' ')"
# The removal holds a map header at ANY indentation: an overlay whose secrets map is indented four spaces loses its only
# key, and a header left bare is a YAML null that drops secrets.memex_portal from the render (fleet.yaml's announcement
# key with it). It is written 'memex_portal: {}'.
FJ9="$FJ/home9"; mkdir -p "$FJ9/.memex-local/enrol"
KEY9="$FJ9/.memex-local/enrol/studio-9.key.pem"
new_keys "$KEY9"
OV9="$FJ9/.memex-local/values.local.yaml"
printf 'secrets:\n    memex_portal:\n        Hosting__ModuleReportSecret: "%s"\nconfig:\n  memex_portal:\n    Portal__InstanceName: "Local"\n' "$STALE" > "$OV9"
P9='{"v":1,"d":"studio-9","m":"'"$M"'","c":"'"$C"'"}'
sealed="$(seal "$P9" "$KEY9")"; printf 'mwenrol1.%s\n' "$sealed" > "$FJ/code9.txt"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ9" MEMEX_LOCAL_HOME="$FJ9/.memex-local" "$CLI" fleet join --control https://control.example.test --id studio-9 --no-open --no-update --no-accept-jobs --no-accept-tokens --code-file "$FJ/code9.txt" --owner owner1 --owner-email owner1@example.com 2>&1)"; RC=$?
if [ "$RC" = 0 ] && ! grep -q 'Hosting__ModuleReportSecret' "$OV9" && grep -qx '    memex_portal: {}' "$OV9" && ! grep -qx '    memex_portal:' "$OV9"; then
  ok "fleet join, a four-space-indented secrets map: the map its removed key leaves empty is written '{}', never a bare header (a YAML null)"
else bad "fleet join, a four-space-indented secrets map: the map its removed key leaves empty is written '{}'" "rc=$RC $(sed 's/"[a-z0-9]\{64\}"/<value>/' "$OV9" 2>&1)"; fi
[ -f "$OV9.bak-fleet-key" ] && [ "$(ls -l "$OV9.bak-fleet-key" | cut -c5-10)" = '------' ] \
  && ok "...and the copy that holds the removed key is readable by its owner only" || bad "...and the copy that holds the removed key is readable by its owner only" "$(ls -l "$OV9.bak-fleet-key" 2>&1)"
# A CRLF overlay (Windows line endings): YAML reads CR LF as one line break, but overlay_value keeps the CR on the value,
# and the rewrite's map-header test does not see '  memex_portal:<CR>' as a header, so it would leave that header bare,
# a YAML null, past every guard (review on #597). The rewrite REFUSES such an overlay as it refuses a tab: unchanged,
# no copy, the remedy named. Run on the function itself, so no other step of the join can decide the result.
FJ10="$(mktemp -d)"; OV10="$FJ10/values.local.yaml"
drop10() { env MEMEX_LOCAL_LIB=1 HOME="$FJ10" MEMEX_LOCAL_HOME="$FJ10" bash -c '. "$0"; fleet_drop_overlay_report_key "$1"' "$CLI" "$1" 2>&1; }
printf 'secrets:\r\n  memex_portal:\r\n    Hosting__ModuleReportSecret: "%s"\r\nconfig:\r\n  memex_portal:\r\n    Portal__InstanceName: "Local"\r\n' "$STALE" > "$OV10"; cp "$OV10" "$FJ10/before"
OUT="$(drop10 "$M")"; RC=$?
[ "$RC" != 0 ] && cmp -s "$OV10" "$FJ10/before" && [ ! -e "$OV10.bak-fleet-key" ] && case "$OUT" in *"CR LF"*"remedy:"*) true ;; *) false ;; esac \
  && ok "fleet join refuses a CRLF overlay whose differing key it would remove: unchanged, no copy, the remedy named (never a bare header)" || bad "fleet join, a CRLF overlay with a differing key" "rc=$RC $OUT"
case "$OUT" in *"$STALE"*|*"$M"*) bad "the CRLF refusal prints no key value" "a key value is in the output" ;; *) ok "...and the refusal prints no key value" ;; esac
# NEGATIVE CONTROL: the same key as fleet.yaml's, in a CRLF overlay, shadows nothing (YAML reads it without the CR): left alone, no refusal.
printf 'secrets:\r\n  memex_portal:\r\n    Hosting__ModuleReportSecret: "%s"\r\n' "$M" > "$OV10"; cp "$OV10" "$FJ10/before"
OUT="$(drop10 "$M")"; RC=$?
[ "$RC" = 0 ] && cmp -s "$OV10" "$FJ10/before" && [ ! -e "$OV10.bak-fleet-key" ] \
  && ok "NEGATIVE CONTROL: a CRLF overlay holding the SAME key is left alone (its CR is a line break, not part of the key)" || bad "a CRLF overlay with the same key" "rc=$RC $OUT"
rm -rf "$FJ10"


echo "── fleet join v2: both answers up front, the signed poll, the itemised code (enrolment v2) ──"
# The v2 request: owner and both answers, base64url of the JSON MachineEnrolment.Parse reads.
req="$(fj_lib 'FLEET_HW_MODEL="Mac mini"; FLEET_HW_ID="Mac17,16"; FLEET_HW_CHIP="Apple M5 Pro"; FLEET_HW_CPU=18; FLEET_HW_GPU=20; FLEET_HW_MEM_BYTES=68719476736; ACC_JOBS_ENABLED=true; ACC_JOBS_FROM="control.example.test"; ACC_JOBS_CHANNELS="mac"; ACC_TOK_ENABLED=false; ACC_TOK_RES=CH; fleet_request_v2 studio-5 host-a jroe C02X AAAA jroe jane.roe@example.com')"
dec="$(printf '%s' "$req" | tr '_-' '/+' | awk '{ n = length($0) % 4; if (n) $0 = $0 substr("===", 1, 4 - n); print }' | base64 -d 2>/dev/null)"
[ "$dec" = '{"v":2,"deployment":"studio-5","host":"host-a","user":"jroe","machine":"C02X","key":"AAAA","owner":{"id":"jroe","email":"jane.roe@example.com"},"jobs":{"on":true,"from":["control.example.test"],"channels":["mac"],"repos":[]},"tokens":{"on":false,"from":[],"models":[],"residency":"CH"},"hw":{"model":"Mac mini","id":"Mac17,16","chip":"Apple M5 Pro","cpu":18,"gpu":20,"memGb":64}}' ] \
  && ok "fleet_request_v2 carries the owner, both explicit answers and the hardware" || bad "fleet_request_v2" "$dec"
# The hardware: a fact it cannot read is LEFT OUT (control then says "Mac host", never a guess); a crafted one is filtered.
HW="$(fj_lib 'FLEET_HW_MODEL="Mac Studio"; FLEET_HW_ID=""; FLEET_HW_CHIP="Apple M5 Max<script>"; FLEET_HW_CPU="18x"; FLEET_HW_GPU=""; FLEET_HW_MEM_BYTES=137438953472; fleet_hw_json')"
[ "$HW" = '{"model":"Mac Studio","chip":"Apple M5 Maxscript","memGb":128}' ] && ok "fleet_hw_json leaves out what it cannot read and filters what it admits" || bad "fleet_hw_json partial" "$HW"
HW="$(fj_lib 'FLEET_HW_MODEL=""; FLEET_HW_ID=""; FLEET_HW_CHIP=""; FLEET_HW_CPU=""; FLEET_HW_GPU=""; FLEET_HW_MEM_BYTES=""; fleet_hw_json')"
[ "$HW" = '{}' ] && ok "fleet_hw_json with nothing readable is an empty object" || bad "fleet_hw_json empty" "$HW"
HW="$(fj_lib 'FLEET_HW_MODEL=""; FLEET_HW_ID=""; FLEET_HW_CHIP=""; FLEET_HW_CPU=""; FLEET_HW_GPU=""; FLEET_HW_MEM_BYTES=068719476736; fleet_hw_json')"
[ "$HW" = '{"memGb":64}' ] && ok "fleet_hw_json reads the memory in base 10 (a leading zero is not octal)" || bad "fleet_hw_json base 10" "$HW"
# Managed preferences answer the two questions (an Intune profile): a plist array or a comma string.
PREFS="$(fj_lib 'managed_pref() { case "$1" in AcceptJobs) echo 1 ;; AcceptJobsFrom) printf "(\n    \"control.example.test\",\n    \"*.example.test\"\n)" ;; AcceptTokens) echo false ;; esac; }; fleet_participation_from_prefs; echo "$ACC_JOBS_ANSWERED $ACC_JOBS_ENABLED [$ACC_JOBS_FROM] $ACC_TOK_ANSWERED $ACC_TOK_ENABLED"')"
[ "$PREFS" = 'yes true [control.example.test *.example.test] yes false' ] && ok "the Intune profile's AcceptJobs/AcceptJobsFrom/AcceptTokens answer both questions" || bad "participation from managed prefs" "$PREFS"
# Unattended with no answer: FAILS before any key or link exists — an unanswered question is never read as no.
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home4" MEMEX_LOCAL_HOME="$FJ/home4/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com "$CLI" fleet join --control https://control.example.test --id studio-4 --no-open --no-update --wait 0 2>&1 </dev/null)"; RC=$?
case "$RC:$OUT" in 0:*|3:*) bad "an unanswered join is refused" "rc=$RC $OUT" ;; *"has not answered whether this Mac takes BUILD JOBS and whether it GENERATES TOKENS"*) ok "unattended with no answers: the join FAILS naming both questions" ;; *) bad "unanswered join" "rc=$RC $OUT" ;; esac
[ ! -e "$FJ/home4/.memex-local/enrol/studio-4.link" ] && ok "…and nothing was sent (no key, no link)" || bad "unanswered join sent a request" "link exists"
# The POLL: pending, then issuing, then ready with an itemised code; every item opens, lands by file, and none is printed.
KEY5="$FJ/home5/.memex-local/enrol/studio-5.key.pem"; mkdir -p "$(dirname "$KEY5")" "$FJ/poll"
new_keys "$KEY5"
openssl pkey -in "$KEY5" -pubout -out "$FJ/pub5.pem" 2>/dev/null
TV="tskey-auth-$(printf 't%.0s' $(seq 20))"; EV="$(printf 'e%.0s' $(seq 40))"
code2='{"v":2,"d":"studio-5","f":{"loginServer":"https://hs.example.test","tenant":"<tenant-id>","clientId":"c1"},"s":{"m":"'"$(seal "$M" "$KEY5")"'","c":"'"$(seal "$C" "$KEY5")"'","t":"'"$(seal "$TV" "$KEY5")"'","e":"'"$(seal "$EV" "$KEY5")"'"}}'
CODE2="mwenrol2.$(printf '%s' "$code2" | base64 | tr -d '\n=' | tr '+/' '-_')"
{ printf '200 {"state":"pending"}\n'; printf '200 {"state":"issuing","waiting":["t","e"]}\n'; printf '200 {"state":"ready","code":"%s"}\n' "$CODE2"; } > "$FJ/poll/answers"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home5" MEMEX_LOCAL_HOME="$FJ/home5/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com FAKE_POLL_DIR="$FJ/poll" MEMEX_FLEET_POLL_EVERY=0 \
  "$CLI" fleet join --control https://control.example.test --id studio-5 --no-open --no-update --no-accept-jobs --no-accept-tokens --wait 1 2>&1 </dev/null)"; RC=$?
case "$RC:$OUT" in 0:*"not approved yet"*"waiting for: t,e"*"the code is ready"*"joined as 'studio-5'"*) ok "fleet join polls pending → issuing → ready and continues by itself" ;; *) bad "polling join" "rc=$RC: $OUT" ;; esac
case "$OUT" in *"$M"*|*"$C"*|*"$TV"*|*"$EV"*) bad "the polling join never prints a value" "a value is in the output" ;; *) ok "the polling join prints no value (fingerprints only)" ;; esac
grep -q "Hosting__ModuleReportSecret: \"$M\"" "$FJ/home5/.memex-local/fleet.yaml" && ok "items m and c land in the fleet layer" || bad "v2 fleet layer" ""
PA="$FJ/home5/.memex-local/enrol/studio-5.preauth"
[ "$(cat "$PA" 2>/dev/null)" = "$TV" ] && [ "$(ls -l "$PA" | cut -c1-10)" = "-rw-------" ] && [ "$(cat "$FJ/home5/.memex-local/enrol/studio-5.login-server")" = "https://hs.example.test" ] \
  && ok "not root: item t is handed to the device bootstrap as a 0600 file, with the login server beside it" || bad "pre-auth hand-off" "$(ls -l "$FJ/home5/.memex-local/enrol")"
[ ! -e "$FJ/home5/.memex-local/enrol/studio-5.items" ] && [ ! -e "$KEY5" ] && [ ! -e "$(kem_of "$KEY5")" ] && ok "the opened items and the throw-away key are removed at the end" || bad "items/key cleanup" "$(ls "$FJ/home5/.memex-local/enrol")"
# Every poll is signed with the throw-away key over 'mwenrol-poll\n{fp}\n{ts}', fp = the full SHA-256 of the key's DER.
B1="$FJ/poll/body.1"; pfp="$(sed -n 's/.*"fp":"\([0-9a-f]*\)".*/\1/p' "$B1")"; pts="$(sed -n 's/.*"ts":\([0-9]*\).*/\1/p' "$B1")"
sed -n 's/.*"sig":"\([^"]*\)".*/\1/p' "$B1" | base64 -d > "$FJ/sig.bin" 2>/dev/null
[ "$(find "$FJ/poll" -name 'body.*' | wc -l | tr -d ' ')" = 3 ] && [ "${#pfp}" = 64 ] && [ -n "$pts" ] && ok "three signed polls, each naming the key by its full SHA-256" || bad "poll bodies" "$(cat "$B1")"
printf 'mwenrol-poll\n%s\n%s' "$pfp" "$pts" | openssl dgst -sha256 -verify "$FJ/pub5.pem" -signature "$FJ/sig.bin" >/dev/null 2>&1 \
  && [ "$pfp" = "$(openssl pkey -pubin -in "$FJ/pub5.pem" -outform DER 2>/dev/null | shasum -a 256 | cut -c1-64)" ] && ok "the poll signs exactly 'mwenrol-poll\\n{fp}\\n{ts}' with the throw-away key (RSA-SHA256)" || bad "poll signature shape" "missing"
# A refused join stops loudly, naming why.
printf '200 {"state":"refused","why":"superseded by a later approval"}\n' > "$FJ/poll/answers"; rm -f "$FJ/poll"/body.*
new_keys "$FJ/home5/.memex-local/enrol/studio-6.key.pem"
OUT="$(env PATH="$STUBS:$PATH" HOME="$FJ/home5" MEMEX_LOCAL_HOME="$FJ/home5/.memex-local" MEMEX_OWNER=owner1 MEMEX_OWNER_EMAIL=owner1@example.com FAKE_POLL_DIR="$FJ/poll" MEMEX_FLEET_POLL_EVERY=0 \
  "$CLI" fleet join --control https://control.example.test --id studio-6 --no-open --no-update --no-accept-jobs --no-accept-tokens --wait 1 2>&1 </dev/null)"; RC=$?
case "$RC:$OUT" in 0:*|3:*) bad "a refused join stops" "rc=$RC" ;; *"REFUSED this join: superseded by a later approval"*) ok "a refused join stops, naming control's reason" ;; *) bad "refused join" "rc=$RC $OUT" ;; esac
grep -q 'drop="$FLEET_DIR/fleet-ca.key"' "$CLI" && grep -q '( cmd_ca adopt --sha256 "$sha" )' "$CLI" \
  && ok "item a takes the ONE §6 path: the 0600 drop enrol/fleet-ca.key, then ca adopt --sha256 <caCertSha256> (the bootstrap adopts the same drop if this fails)" || bad "ca adopt path" "missing"
# The owner's answers reach backlease enroll and first-attach as ONE argv word per flag — a multi-pattern list is never
# split or globbed (executed, in a directory holding a file a glob would match).
mkdir -p "$FJ/globdir" && : > "$FJ/globdir/evil.example.test"
ARGV="$(cd "$FJ/globdir" && fj_lib 'ACC_JOBS_ENABLED=true; ACC_JOBS_FROM="control.example.test *.example.test"; ACC_JOBS_CHANNELS="mac"; ACC_TOK_ENABLED=false; fleet_accept_argv first-attach; printf "[%s]\n" "${FLEET_ACCEPT_ARGV[@]}"')"
[ "$ARGV" = "$(printf '[--accept-jobs=control.example.test *.example.test]\n[--no-accept-tokens]')" ] \
  && ok "first-attach gets the multi-pattern answer as one word, unsplit and unglobbed (no --job-* flags)" || bad "accept argv for first-attach" "$ARGV"
ARGV="$(fj_lib 'ACC_JOBS_ENABLED=true; ACC_JOBS_FROM="a.example b.example"; ACC_JOBS_CHANNELS="mac"; ACC_TOK_ENABLED=true; ACC_TOK_FROM="*.example.test"; ACC_TOK_MODELS="qwen3.6 qwen3.8:27b-mlx"; ACC_TOK_RES=CH; fleet_accept_argv; printf "[%s]\n" "${FLEET_ACCEPT_ARGV[@]}"')"
[ "$(printf '%s\n' "$ARGV" | wc -l | tr -d ' ')" = 5 ] && printf '%s' "$ARGV" | grep -qx '\[--token-models=qwen3.6 qwen3.8:27b-mlx\]' \
  && ok "backlease enroll gets every answer as one word per flag" || bad "accept argv for backlease" "$ARGV"
grep -q 'if \[ "${MEMEX_BUILDHOST_REGISTRY_BUNDLES:-0}" = 1 \] && \[ -s "$k/instance-key" \] && \[ -n "$preg" \]; then h8=1' "$CLI" && ok "the registry bundle index (H8) is opt-in: the key goes to first-attach only with MEMEX_BUILDHOST_REGISTRY_BUNDLES=1 AND the registry URL" || bad "H8 opt-in gate" "missing"
! grep -q 'SC2046' "$CLI" || bad "no unquoted accept substitution remains" "$(grep -n SC2046 "$CLI")"
grep -q -- '--auth-key="file:$dir/t"' "$CLI" && ok "as root the pre-auth key goes to tailscale by FILE reference on the root daemon's socket" || bad "tailscale auth by file" "missing"
grep -q 'cmd_internal on --tenant "$tenant" --client-id "$cid" < "$dir/e"' "$CLI" && grep -q '< "$dir/n" )' "$CLI" \
  && ok "the sign-in and DNS-01 secrets reach internal on / cert config on STDIN" || bad "secrets on stdin" "missing"
grep -q '\[ "$ACC_JOBS_ENABLED" = true \] || { info "build host: jobs are OFF' "$CLI" && grep -q -- '--secrets-from "$secrets" --set-from latest' "$CLI" \
  && ok "the build host is attached ONLY on a jobs opt-in, with its values from files (no vault)" || bad "build host gating" "missing"
rm -rf "$FJ"

echo "── a fleet Mac's template carries Hosting (fleet join / backlease, registry mode) ──"
FH="$(mktemp -d)"; mkdir -p "$FH/home/.memex-local"
fh_lib() { env HOME="$FH/home" MEMEX_LOCAL_HOME="$FH/home/.memex-local" MEMEX_LOCAL_LIB=1 "$@" bash -c ". \"$CLI\"; fleet_host && echo yes || echo no"; }
[ "$(fh_lib)" = "no" ] && ok "not registered, not joined: no fleet-host template" || bad "fleet_host off by default" "$(fh_lib)"
printf 'pluginCatalog:\n  registryUrl: "https://memex.example.test"\n' > "$FH/home/.memex-local/registry.yaml"
[ "$(fh_lib)" = "no" ] && ok "registry mode alone (a personal Mac) is not a fleet host" || bad "registry alone" "$(fh_lib)"
: > "$FH/home/.memex-local/backlease.yaml"
[ "$(fh_lib)" = "yes" ] && ok "a back-leased Mac in registry mode is a fleet host (Hosting by template)" || bad "backlease → fleet host" "$(fh_lib)"
[ "$(fh_lib MEMEX_FLEET_HOST=0)" = "no" ] && ok "MEMEX_FLEET_HOST=0 opts out" || bad "opt-out" "$(fh_lib MEMEX_FLEET_HOST=0)"
rm "$FH/home/.memex-local/backlease.yaml"; : > "$FH/home/.memex-local/fleet.yaml"
[ "$(fh_lib)" = "yes" ] && ok "a joined Mac (fleet join) is a fleet host" || bad "fleet join → fleet host" "$(fh_lib)"
# The real decision, exercised (MEMEX_LOCAL_LIB=1 sources the functions): registry mode inside the agent
# follows GHCR; outside the agent, outside registry mode, with a channel, or opted out, --skip-image stays.
ais() { env HOME="$FH/home" MEMEX_LOCAL_HOME="$FH/home/.memex-local" MEMEX_LOCAL_LIB=1 "$@" bash -c ". \"$CLI\"; autoupdate_image_source \"\$0\" \"\$1\"" "$AIS_SRC" "$AIS_CH"; }
AIS_SRC=skip AIS_CH=""
[ "$(ais MEMEX_IN_AUTOUPDATE=1)" = "ghcr" ] && ok "inside the agent, a registry-mode --skip-image re-apply follows the public GHCR image" || bad "agent + registry → ghcr" "$(ais MEMEX_IN_AUTOUPDATE=1)"
[ "$(ais)" = "skip" ] && ok "a person's --skip-image is honoured (outside the agent)" || bad "outside agent stays skip" "$(ais)"
[ "$(ais MEMEX_IN_AUTOUPDATE=1 MEMEX_AUTOUPDATE_IMAGE=0)" = "skip" ] && ok "MEMEX_AUTOUPDATE_IMAGE=0 opts out" || bad "opt-out" "$(ais MEMEX_IN_AUTOUPDATE=1 MEMEX_AUTOUPDATE_IMAGE=0)"
AIS_CH="3-latest"; [ "$(ais MEMEX_IN_AUTOUPDATE=1)" = "skip" ] && ok "an install following a release channel is not moved to GHCR" || bad "channel stays" "$(ais MEMEX_IN_AUTOUPDATE=1)"; AIS_CH=""
AIS_SRC=build; [ "$(ais MEMEX_IN_AUTOUPDATE=1)" = "build" ] && ok "only --skip-image is affected (an explicit source is kept)" || bad "explicit source kept" "$(ais MEMEX_IN_AUTOUPDATE=1)"; AIS_SRC=skip
rm -f "$FH/home/.memex-local/registry.yaml"
[ "$(ais MEMEX_IN_AUTOUPDATE=1)" = "skip" ] && ok "not in registry mode: the agent's re-apply stays chart-only" || bad "self-registry stays skip" "$(ais MEMEX_IN_AUTOUPDATE=1)"
printf 'pluginCatalog:\n  registryUrl: "https://memex.example.test"\n' > "$FH/home/.memex-local/registry.yaml"
grep -q 'chosen="$(autoupdate_image_source "$image_source" "$channel")"' "$CLI" && ok "cmd_update applies the decision" || bad "cmd_update uses autoupdate_image_source" "missing"
grep -q 'mode_args+=(-f "$share_dir/values.local.fleet-host.yaml")' "$CLI" && ok "helm_deploy layers the fleet-host template" || bad "helm_deploy layers fleet-host" "missing"
rm -rf "$FH"

echo "── a chart-only restart never lands silently below a package's platform floor (2026-11-29) ──"
# The portal's own sentences (core NodeTypeDependencyFloorReader.DescribePlatform / PackagePlatformFloorGate.HeldSentence), parsed.
pfv() { env MEMEX_LOCAL_LIB=1 bash -c '. "$1"; portal_floor_verdicts | floors_above_running' _ "$CLI"; }
GOT="$(printf '%s\n' \
  "warn: package 'Hosting' requires platform ≥ 4.0.14538; this instance runs 4.0.14535" \
  "warn: package 'Hosting' requires platform ≥ 4.0.14538; this instance runs 4.0.14535" \
  "info: Crm held: 4.1.7 needs platform ≥ 4.0.14540, running 4.0.14535 — updates when the platform rolls" \
  "info: package 'Old' requires platform >= 4.0.100; this instance runs 4.0.14535" \
  "info: an unrelated line" | pfv)"
[ "$GOT" = "$(printf 'Hosting 4.0.14538 4.0.14535\n4.1.7 4.0.14540 4.0.14535')" ] \
  && ok "both floor sentences are read back, de-duplicated, and a met floor (≥ ASCII form too) is not a finding" || bad "floor verdicts parsed" "$GOT"
[ -z "$(printf 'nothing about floors\n' | pfv)" ] && ok "a log with no floor sentence yields no finding" || bad "no floor → nothing" "$(printf 'x\n' | pfv)"
# The decision, against a kubectl stub: FLOOR_LOG is the portal log, FLOOR_NOLOG makes it unreadable, FLOOR_NODEPLOY removes the portal.
FS="$(mktemp -d)"; mkdir -p "$FS/stubs" "$FS/home/.memex-local"
cat > "$FS/stubs/kubectl" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" get deploy/memex-portal-deployment "*) [ -z "${FLOOR_NODEPLOY:-}" ] ;;
  *" logs "*) [ -z "${FLOOR_NOLOG:-}" ] || exit 1; printf '%s\n' "${FLOOR_LOG:-}" ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$FS/stubs/kubectl"
sfs() { env HOME="$FS/home" MEMEX_LOCAL_HOME="$FS/home/.memex-local" MEMEX_LOCAL_LIB=1 PATH="$FS/stubs:$STUBS:$PATH" "$@" bash -c '. "$1"; skip_image_floor_source "$2" "$3"' _ "$CLI" "$SFS_SRC" "$SFS_CH"; }
SFS_SRC=skip SFS_CH=""
BELOW="package 'Hosting' requires platform ≥ 4.0.14538; this instance runs 4.0.14535"
printf 'pluginCatalog:\n  registryUrl: "https://memex.example.test"\n' > "$FS/home/.memex-local/registry.yaml"
OUT="$(sfs FLOOR_LOG="$BELOW" 2>"$FS/err")"
[ "$OUT" = "ghcr" ] && grep -q 'Hosting needs platform ≥ 4.0.14538 (running 4.0.14535)' "$FS/err" && grep -q 'pulling the newest' "$FS/err" \
  && ok "registry mode: a --skip-image that would restart below Hosting's floor pulls the newest image instead, naming package and floor" || bad "below floor → ghcr" "$OUT / $(cat "$FS/err")"
OUT="$(sfs FLOOR_LOG="all fine" 2>"$FS/err")"
[ "$OUT" = "skip" ] && [ ! -s "$FS/err" ] && ok "every floor met: the chart-only re-apply stays chart-only, quietly" || bad "floors met → skip" "$OUT / $(cat "$FS/err")"
OUT="$(sfs FLOOR_NOLOG=1 2>"$FS/err")"
[ "$OUT" = "skip" ] && grep -q 'could not read the running portal' "$FS/err" && ok "an unreadable portal log is SAID (never assumed fine) and the cached image is kept" || bad "unreadable floors loud" "$OUT / $(cat "$FS/err")"
OUT="$(sfs FLOOR_NODEPLOY=1 2>"$FS/err")"
[ "$OUT" = "skip" ] && grep -q 'could not read' "$FS/err" && ok "no portal deployed: said, not assumed" || bad "no portal loud" "$OUT / $(cat "$FS/err")"
SFS_CH="4-latest"; OUT="$(sfs FLOOR_LOG="$BELOW" 2>"$FS/err")"; SFS_CH=""
[ "$OUT" = "skip" ] && grep -q "BELOW a package floor" "$FS/err" && grep -q "memex-local update' --channel 4-latest\|memex-local update --channel 4-latest\|update'--channel" "$FS/err" \
  && ok "a release-channel install is not moved to GHCR — it is told, with the command" || bad "channel below floor" "$OUT / $(cat "$FS/err")"
SFS_SRC=build; OUT="$(sfs FLOOR_LOG="$BELOW" 2>/dev/null)"; SFS_SRC=skip
[ "$OUT" = "build" ] && ok "an explicit image source is never second-guessed" || bad "explicit source kept" "$OUT"
rm -f "$FS/home/.memex-local/registry.yaml"
OUT="$(sfs FLOOR_LOG="$BELOW" 2>"$FS/err")"
[ "$OUT" = "skip" ] && grep -q "BELOW a package floor" "$FS/err" && ok "not in registry mode: no GHCR pull, but the floor is said with the remedy" || bad "self-registry below floor" "$OUT / $(cat "$FS/err")"
OUT="$(env HOME="$FS/home" MEMEX_LOCAL_HOME="$FS/home/.memex-local" MEMEX_LOCAL_LIB=1 PATH="$FS/stubs:$STUBS:$PATH" FLOOR_LOG="$BELOW" bash -c '. "$1"; floor_status_report' _ "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && case "$OUT" in *"refused for the platform floor: Hosting needs platform ≥ 4.0.14538"*) true ;; *) false ;; esac \
  && ok "status/doctor name a package refused for its floor (and the remedy)" || bad "floor_status_report" "rc=$RC $OUT"
rm -rf "$FS"
grep -q 'image_source="$(skip_image_floor_source "$image_source" "$channel")"' "$CLI" && ok "cmd_update applies the floor pre-check to --skip-image" || bad "cmd_update pre-check" "missing"
grep -q 'MEMEX_FLOOR_REPULL=1 MEMEX_SKIP_OLLAMA=1 cmd_update --from-ghcr' "$CLI" && ok "…and a restart that still lands below a floor re-runs ONCE as a full pull (migration included)" || bad "post-restart re-pull" "missing"
grep -q 'floor_status_report || true' "$CLI" && [ "$(grep -c 'floor_status_report || true' "$CLI")" -ge 2 ] && ok "status and doctor both report the floors" || bad "status+doctor report" "$(grep -c 'floor_status_report || true' "$CLI")"

echo "── registry mode pulls the public GHCR anonymously; Ollama runs under launchd ──"
grep -q 'image_pull_ghcr() {' "$CLI" && ! awk '/^image_pull_ghcr\(\) \{/,/^}$/' "$CLI" | grep -q 'az ' \
  && ok "image_pull_ghcr exists and calls no az" || bad "image_pull_ghcr without az" "$(awk '/^image_pull_ghcr\(\) \{/,/^}$/' "$CLI")"
awk '/^setup_ollama\(\) \{/,/^}$/' "$CLI" | grep -q 'install_ollama_agent' && ! awk '/^setup_ollama\(\) \{/,/^}$/' "$CLI" | grep -q 'nohup ollama' \
  && ok "setup_ollama starts Ollama under launchd, not as a nohup'd process" || bad "setup_ollama under launchd" "still nohup or no agent"
grep -q '<key>OLLAMA_HOST</key><string>${1:-127.0.0.1}:11434</string>' "$CLI" && grep -q '<key>KeepAlive</key><true/>' "$CLI" \
  && grep -q 'install_ollama_agent 127.0.0.1' <<<"$(awk '/^setup_ollama\(\) \{/,/^}$/' "$CLI")" \
  && ok "the Ollama agent binds the Mac's LOOPBACK by default (unauthenticated: never LAN-wide by default) and is kept alive" || bad "ollama agent plist" "bind or KeepAlive"
# The agent names a STABLE ollama: never the per-process tool selection ($TMPDIR/memex-tools.*), which the CLI's exit
# removes — a fleet Mac's agent pointed there and answered EX_CONFIG after every restart (control triage, 2026-12-06).
OS="$(mktemp -d)"; mkdir -p "$OS/brew/bin" "$OS/home/Library/LaunchAgents" "$OS/home/.memex-local" "$OS/tmp"
printf '#!/bin/bash\n[ "$1" = --version ] && { echo "ollama version is 0.40.21"; exit 0; }\nexit 0\n' > "$OS/brew/bin/ollama"; chmod +x "$OS/brew/bin/ollama"
OUT="$(env PATH="$OS/brew/bin:/usr/bin:/bin" HOME="$OS/home" TMPDIR="$OS/tmp" MEMEX_LOCAL_HOME="$OS/home/.memex-local" MEMEX_LOCAL_LIB=1 \
  bash -c '. "$1"; tools_activate; la_load() { :; }; echo "cmdv=$(command -v ollama)"; install_ollama_agent 127.0.0.1; ollama_agent_program_stale && echo STALE || echo FRESH' _ "$CLI" 2>&1)"
PROG="$(python3 -I -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["ProgramArguments"][0])' "$OS/home/Library/LaunchAgents/com.memex.local.ollama.plist" 2>/dev/null)"
case "$OUT" in *"cmdv=$OS/tmp/memex-tools."*) ;; *) bad "the test's PATH resolves ollama through the tool selection first (else it proves nothing)" "$OUT" ;; esac
[ "$PROG" = "$OS/brew/bin/ollama" ] && case "$OUT" in *FRESH*) true ;; *) false ;; esac \
  && ok "the Ollama agent names the stable binary (Homebrew's bin/ link), never the temporary tool selection" || bad "ollama agent binary" "prog=$PROG out=$OUT"
# an agent already written onto a temporary path is detected — and setup_ollama rewrites it even while Ollama serves
sed "s|<string>$OS/brew/bin/ollama</string>|<string>$OS/tmp/memex-tools.Gone12/ollama</string>|" "$OS/home/Library/LaunchAgents/com.memex.local.ollama.plist" > "$OS/p" && mv "$OS/p" "$OS/home/Library/LaunchAgents/com.memex.local.ollama.plist"
OUT="$(env PATH="$OS/brew/bin:/usr/bin:/bin" HOME="$OS/home" TMPDIR="$OS/tmp" MEMEX_LOCAL_HOME="$OS/home/.memex-local" MEMEX_LOCAL_LIB=1 \
  bash -c '. "$1"; ollama_agent_program_stale && echo STALE || echo FRESH' _ "$CLI" 2>&1)"
case "$OUT" in *STALE*) ok "an agent naming a temporary or missing binary reads as stale" ;; *) bad "stale agent detection" "$OUT" ;; esac
grep -q 'ollama_agent_program_stale; }; then' <<<"$(awk '/^setup_ollama\(\) \{/,/^}$/' "$CLI")" \
  && ok "setup_ollama (up AND update) rewrites a stale agent while Ollama still serves, so the next restart comes back" || bad "setup_ollama heals stale agent" ""
rm -rf "$OS"
# ollama_vm_reach: proven from inside the VM; LAN-wide only as a loud fallback, refusable.
OV="$(mktemp -d)"; mkdir -p "$OV/stubs" "$OV/home/Library/LaunchAgents" "$OV/home/.memex-local"
cat > "$OV/stubs/colima" <<STUB
#!/bin/bash
case "\$*" in status*) exit 0 ;; *"ip route"*) echo "default via 192.168.5.2 dev eth0" ;; *"curl"*) exit "\${FAKE_VM_REACH_RC:-0}" ;; esac
exit 0
STUB
cat > "$OV/stubs/launchctl" <<STUB
#!/bin/bash
echo "\$@" >> "$OV/lc.log"; exit 0
STUB
cat > "$OV/stubs/ollama" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "$OV/stubs/"*
ovr() { env PATH="$OV/stubs:$STUBS:$PATH" HOME="$OV/home" MEMEX_LOCAL_HOME="$OV/home/.memex-local" MEMEX_LOCAL_LIB=1 "$@"; }
OUT="$(ovr bash -c '. "$0"; ollama_vm_reach' "$CLI" 2>&1)"
case "$OUT" in *"reaches Ollama at 192.168.5.2:11434"*) ok "ollama_vm_reach proves the VM reaches the loopback Ollama from INSIDE the VM" ;; *) bad "vm reach ok" "$OUT" ;; esac
touch "$OV/home/Library/LaunchAgents/com.memex.local.ollama.plist"
OUT="$(ovr env FAKE_VM_REACH_RC=7 bash -c '. "$0"; ollama_vm_reach' "$CLI" 2>&1)"
P="$OV/home/Library/LaunchAgents/com.memex.local.ollama.plist"
case "$OUT" in *"EVERY interface"*) grep -q '<string>0.0.0.0:11434</string>' "$P" && ok "unreachable on loopback: the agent moves to every interface, LOUDLY" || bad "lan fallback plist" "$(cat "$P")" ;; *) bad "lan fallback" "$OUT" ;; esac
rm -f "$P"; touch "$P"
OUT="$(ovr env FAKE_VM_REACH_RC=7 MEMEX_OLLAMA_ALLOW_LAN=0 bash -c '. "$0"; ollama_vm_reach' "$CLI" 2>&1)"
case "$OUT" in *"refuses a LAN-wide bind"*) [ ! -s "$P" ] && ok "MEMEX_OLLAMA_ALLOW_LAN=0 refuses the LAN-wide bind (and says the portal has no model)" || bad "allow lan 0 wrote" "$(cat "$P")" ;; *) bad "allow lan 0" "$OUT" ;; esac
lsof_says() { printf '%s\n' "COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME" "ollama 1 u 3u IPv4 0 0t0 TCP $1 (LISTEN)" > "$OV/lsof.out"; }
cat > "$OV/stubs/lsof" <<STUB
#!/bin/bash
cat "$OV/lsof.out" 2>/dev/null
STUB
chmod +x "$OV/stubs/lsof"
lsof_says '127.0.0.1:11434'; ovr bash -c '. "$0"; ollama_listens_lan' "$CLI" && bad "loopback listener read as LAN" "" || ok "an Ollama on 127.0.0.1 is read as loopback-only"
lsof_says '*:11434'; ovr bash -c '. "$0"; ollama_listens_lan' "$CLI" && ok "an Ollama on every interface (*:11434) is read as LAN-reachable" || bad "*:11434 not LAN" ""
: > "$OV/lsof.out"; ovr bash -c '. "$0"; ollama_listens_lan' "$CLI" && bad "no listener read as LAN" "" || ok "no listener is not LAN-reachable"
SO="$(awk '/^setup_ollama\(\) \{/,/^}$/' "$CLI")"
grep -q 'if ollama_listens_lan; then' <<<"$SO" && grep -q 'rebinding it to 127.0.0.1' <<<"$SO" && grep -q 'NOT run by memex-local' <<<"$SO" && grep -q 'ollama_vm_reach || true' <<<"$SO" \
  && ok "an ALREADY running Ollama is checked: memex-local's own is rebound to loopback, a foreign one is named (refused under ALLOW_LAN=0); a failed VM reach never aborts the join" || bad "existing ollama migration" "$SO"
# setup_ollama end to end against an ALREADY running Ollama (curl answers) with a foreign LAN listener:
# warned and carried on by default (never an errexit abort), refused under MEMEX_OLLAMA_ALLOW_LAN=0;
# and memex-local's own agent is rebound, then RE-CHECKED (a foreign process may still hold the port).
cat > "$OV/stubs/curl" <<'STUB'
#!/bin/bash
exit 0
STUB
chmod +x "$OV/stubs/curl"
lsof_says '*:11434'; rm -f "$OV/home/Library/LaunchAgents/com.memex.local.ollama.plist"
OUT="$(ovr env MEMEX_OLLAMA_MODEL=none bash -c 'set -euo pipefail; . "$0"; setup_ollama; echo SETUP_DONE' "$CLI" 2>&1)"
case "$OUT" in *"NOT run by memex-local"*SETUP_DONE*) ok "a foreign LAN Ollama is named and the setup carries on (no errexit abort)" ;; *) bad "foreign ollama default" "$OUT" ;; esac
OUT="$(ovr env MEMEX_OLLAMA_MODEL=none MEMEX_OLLAMA_ALLOW_LAN=0 bash -c 'set -euo pipefail; . "$0"; setup_ollama; echo SETUP_DONE' "$CLI" 2>&1)"
case "$OUT" in *SETUP_DONE*) bad "ALLOW_LAN=0 continued past a foreign LAN Ollama" "$OUT" ;; *"refuses to continue"*) ok "MEMEX_OLLAMA_ALLOW_LAN=0 refuses to continue with a foreign LAN Ollama" ;; *) bad "allow lan 0 foreign" "$OUT" ;; esac
touch "$OV/home/Library/LaunchAgents/com.memex.local.ollama.plist"
OUT="$(ovr env MEMEX_OLLAMA_MODEL=none bash -c 'set -euo pipefail; . "$0"; setup_ollama; echo SETUP_DONE' "$CLI" 2>&1)"
case "$OUT" in *"rebinding it to 127.0.0.1"*"NOT run by memex-local"*SETUP_DONE*) grep -q '<string>127.0.0.1:11434</string>' "$OV/home/Library/LaunchAgents/com.memex.local.ollama.plist" && ok "memex-local's own agent is rebound to loopback, then the port is RE-CHECKED (a listener still beyond loopback is named)" || bad "rebind plist" "" ;; *) bad "rebind then recheck" "$OUT" ;; esac
rm -rf "$OV"
FJ0="$(awk '/^cmd_fleet\(\) \{/,/^}$/' "$CLI")"
grep -q '( cmd_observability ) || warn' <<<"$FJ0" && ok "a failing observability install fails its own step loudly, never the whole join" || bad "observability subshell" ""
# The emptyDir Loki of an earlier install is migrated ONCE (immutable volumeClaimTemplates); a
# persistent one, or none, is left alone. kubectl is pinned to the local cluster.
OM="$(mktemp -d)"; mkdir -p "$OM/stubs"
cat > "$OM/stubs/kubectl" <<STUB
#!/bin/bash
echo "\$@" >> "$OM/k.log"
case "\$*" in
  *"get statefulset loki -o jsonpath"*) printf '%s' "\${FAKE_TEMPLATES:-}"; exit "\${FAKE_READ_RC:-0}" ;;
  *"get statefulset loki"*) exit "\${FAKE_STS_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$OM/stubs/kubectl"
om() { env PATH="$OM/stubs:$STUBS:$PATH" HOME="$OM" MEMEX_LOCAL_HOME="$OM/.memex-local" MEMEX_LOCAL_LIB=1 "$@"; }
OUT="$(om bash -c 'set -euo pipefail; . "$0"; observability_migrate_loki; echo DONE' "$CLI" 2>&1)"
grep -q -- '--context colima -n monitoring delete statefulset loki' "$OM/k.log" && case "$OUT" in *"discarded"*DONE*) true ;; *) false ;; esac \
  && ok "an emptyDir Loki is recreated once, announced (its logs are discarded), on the LOCAL cluster" || bad "loki migration" "$OUT / $(cat "$OM/k.log")"
: > "$OM/k.log"; om env FAKE_TEMPLATES=storage bash -c 'set -euo pipefail; . "$0"; observability_migrate_loki' "$CLI" >/dev/null 2>&1
! grep -q 'delete' "$OM/k.log" && ok "a Loki that already has its claim template is left alone" || bad "persistent loki deleted" "$(cat "$OM/k.log")"
: > "$OM/k.log"; om env FAKE_STS_RC=1 bash -c 'set -euo pipefail; . "$0"; observability_migrate_loki' "$CLI" >/dev/null 2>&1
! grep -q 'delete' "$OM/k.log" && ok "no Loki yet: nothing to migrate" || bad "no loki deleted" "$(cat "$OM/k.log")"
: > "$OM/k.log"; om env FAKE_READ_RC=1 bash -c 'set -euo pipefail; . "$0"; observability_migrate_loki' "$CLI" >/dev/null 2>&1
! grep -q 'delete' "$OM/k.log" && ok "a FAILED read of the claim templates deletes nothing (it is not 'no template')" || bad "failed read deleted" "$(cat "$OM/k.log")"
rm -rf "$OM"
grep -q 'helm --kube-context "${MEMEX_KUBE_CONTEXT:-colima}" upgrade --install loki grafana/loki-stack' "$CLI" && ok "the observability release is pinned to the local cluster's context, like the migration" || bad "observability helm context" ""
grep -q 'storage.tsdb.retention.size: 6GB' "$HERE/../share/values.observability.yaml" && grep -q 'persistentVolume: { size: 8Gi }' "$HERE/../share/values.observability.yaml" \
  && ok "Prometheus is capped by SIZE too (6 GB on the chart's 8Gi volume — an existing PVC is never asked to grow)" || bad "prometheus size cap" ""
# Observability: sized values, layered by the command; fleet join installs it by default.
OBS="$HERE/../share/values.observability.yaml"
grep -q 'retention: 7d' "$OBS" && grep -q 'retention_period: 168h' "$OBS" && grep -q 'alertmanager: { enabled: false }' "$OBS" && [ "$(grep -c 'limits: { memory:' "$OBS")" = 4 ] \
  && ok "observability is sized for the VM: memory limits on all four, 7 days of logs and metrics, no alertmanager" || bad "observability sizing" "$(cat "$OBS")"
OB="$(awk '/^cmd_observability\(\) \{/,/^}$/' "$CLI")"; grep -q 'values.observability.yaml' <<<"$OB" && ok "memex-local observability layers the sized values" || bad "observability values layer" "missing"
FJ="$(awk '/^cmd_fleet\(\) \{/,/^}$/' "$CLI")"
grep -q 'with_obs="yes"' <<<"$FJ" && grep -q 'cmd_observability' <<<"$FJ" && grep -q -- '--no-observability) with_obs="no"' <<<"$FJ" \
  && ok "fleet join installs observability by default (--no-observability skips it)" || bad "fleet join observability" "missing"

echo "── headless host: install_launchd holds the forward as a process, no LaunchAgent ──"
HL="$(mktemp -d)"; mkdir -p "$HL/stubs" "$HL/home"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$FAKE_LAUNCHCTL_LOG"\nexit 0\n' > "$HL/stubs/launchctl"; chmod +x "$HL/stubs/launchctl"
: > "$HL/launchctl.log"
# The forward script runs for real against the stubs (colima ok, kubectl ok, the forward exec exits) and the curl stub answers 200.
OUT="$(env PATH="$HL/stubs:$STUBS:$PATH" HOME="$HL/home" MEMEX_LOCAL_HOME="$HL/home/.memex-local" MEMEX_HEADLESS=1 FAKE_LAUNCHCTL_LOG="$HL/launchctl.log" MEMEX_PF_BIND_BUDGET=2 MEMEX_LOCAL_LIB=1 \
  bash -c '. "$1"; install_launchd' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"Headless host: holding the port-forward"*"port-forward started (pid "*) ok "MEMEX_HEADLESS=1: install_launchd starts the forward as a background process and says so" ;; *) bad "headless install_launchd" "rc=$RC: $OUT" ;; esac
[ -s "$HL/home/.memex-local/port-forward.pid" ] && ok "the forward's pid is recorded in port-forward.pid for the daemon to watch" || bad "pid file written" "$(ls "$HL/home/.memex-local")"
[ ! -s "$HL/launchctl.log" ] && ok "headless: launchctl is never called (no GUI session to bootstrap into)" || bad "headless: no launchctl" "$(cat "$HL/launchctl.log")"
[ ! -e "$HL/home/Library/LaunchAgents/com.memex.local.plist" ] && ok "headless: no LaunchAgent plist is written" || bad "headless: no plist" ""
OUT="$(env PATH="$HL/stubs:$STUBS:$PATH" HOME="$HL/home" MEMEX_LOCAL_HOME="$HL/home/.memex-local" MEMEX_HEADLESS=1 MEMEX_LOCAL_LIB=1 bash -c '. "$1"; uninstall_launchd' _ "$CLI" 2>&1)"
[ ! -e "$HL/home/.memex-local/port-forward.pid" ] && ok "uninstall_launchd (down) removes the headless forward's pid record" || bad "down removes pid" "$OUT"
# The daemon program drives exactly this: MEMEX_HEADLESS=1, retries `up`, then watches the pid.
DAEMON="$HERE/../../macos/libexec/memex-daemon.sh"
case "$(cat "$DAEMON")" in *'export MEMEX_HEADLESS=1'*'CLI="${MEMEX_LOCAL_CLI:-/opt/memex/bin/memex-local}"'*'while :; do'*'if stopped; then'*'"$CLI" up && break'*'port-forward.pid'*) ok "memex-daemon.sh invokes THE package's CLI with MEMEX_HEADLESS=1, checks the stop marker immediately before EVERY 'up' (after each retry pause too), then watches port-forward.pid" ;; *) bad "memex-daemon.sh lifecycle" "" ;; esac
case "$(cat "$DAEMON")" in *'stopped() { [ -f "$stop_marker" ]; }'*'if stopped; then'*'exit 0'*) ok "memex-daemon.sh exits 0 (no KeepAlive restart) while the stop marker from 'memex-local down' exists" ;; *) bad "daemon honours the stop marker" "" ;; esac
# Text form (this suite also runs on Linux, which has no plutil; the macOS suite lints the plist).
case "$(tr -d ' \n\t' < "$HERE/../../macos/launchd/com.memex.local.daemon.plist")" in
  *'<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>'*) ok "the daemon plist restarts only on a FAILED exit (KeepAlive.SuccessfulExit=false)" ;;
  *) bad "KeepAlive.SuccessfulExit=false" "$(grep -n -A3 KeepAlive "$HERE/../../macos/launchd/com.memex.local.daemon.plist")" ;;
esac
# `down` writes the stop marker BEFORE killing the forward; an explicit `up` removes it.
: > "$HL/home/.memex-local/port-forward.pid"; printf '%s' "$$" > "$HL/home/.memex-local/port-forward.pid"
OUT="$(env PATH="$HL/stubs:$STUBS:$PATH" HOME="$HL/home" MEMEX_LOCAL_HOME="$HL/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c '. "$1"; kill() { :; }; uninstall_launchd' _ "$CLI" 2>&1)"
[ -f "$HL/home/.memex-local/daemon.stopped" ] && ok "'down' (uninstall_launchd) leaves the daemon.stopped marker for the daemon" || bad "down writes daemon.stopped" "$OUT"
OUT="$(env PATH="$HL/stubs:$STUBS:$PATH" HOME="$HL/home" MEMEX_LOCAL_HOME="$HL/home/.memex-local" MEMEX_HEADLESS=1 FAKE_LAUNCHCTL_LOG="$HL/launchctl.log" MEMEX_PF_BIND_BUDGET=2 MEMEX_LOCAL_LIB=1 bash -c '. "$1"; install_launchd' _ "$CLI" 2>&1)"
[ ! -f "$HL/home/.memex-local/daemon.stopped" ] && ok "an explicit 'up' (install_launchd) removes the stop marker" || bad "up removes daemon.stopped" "$OUT"
case "$(cat "$DAEMON")" in *'export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/memex/bin"'*) ok "memex-daemon.sh lists /opt/memex/bin LAST (existing installations first)" ;; *) bad "daemon PATH order" "$(grep -n 'export PATH' "$DAEMON")" ;; esac
# The 'up' above started a REAL forward loop (nohup … &). Stop it the way 'down' does — removing the
# directory does not end a process — or every run leaves one behind (measured: 16 on one build host).
env PATH="$HL/stubs:$STUBS:$PATH" HOME="$HL/home" MEMEX_LOCAL_HOME="$HL/home/.memex-local" MEMEX_HEADLESS=1 MEMEX_LOCAL_LIB=1 \
  bash -c '. "$1"; uninstall_launchd' _ "$CLI" >/dev/null 2>&1
pgrep -f "$HL/home/.memex-local/port-forward.sh" >/dev/null 2>&1 && pkill -f "$HL/home/.memex-local/port-forward.sh" 2>/dev/null
sleep 1
pgrep -f "$HL/home/.memex-local/port-forward.sh" >/dev/null 2>&1 \
  && bad "the headless tests leave a port-forward process running" "$(pgrep -fl "$HL/home/.memex-local/port-forward.sh")" \
  || ok "the headless tests leave no port-forward process behind"
rm -rf "$HL"

echo "── SSH-only Mac (no console session): agents load as Background copies in user/<uid> (control triage 2026-11-29) ──"
LA="$(mktemp -d)"; mkdir -p "$LA/stubs" "$LA/home/Library/LaunchAgents" "$LA/home/.memex-local"
LAUID="$(id -u)"
# launchctl: no gui domain (125, as measured over SSH); bootstrap answers LA_BOOT_RC; every call logged
cat > "$LA/stubs/launchctl" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_LAUNCHCTL_LOG"
case "$1 $2" in "print gui/"*) exit 125 ;; "print user/"*) exit 113 ;; esac
[ "$1" = bootstrap ] && exit "${LA_BOOT_RC:-0}"
exit 0
EOF
printf '#!/bin/bash\nexit 1\n' > "$LA/stubs/sudo"
chmod +x "$LA/stubs/launchctl" "$LA/stubs/sudo"
LASH="$HERE/../share/launchd-agent.sh"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>Label</key><string>com.memex.local.backlease</string><key>ProgramArguments</key><array><string>/bin/true</string></array></dict></plist>\n' \
  > "$LA/home/Library/LaunchAgents/com.memex.local.backlease.plist"
lal() { : > "$LA/launchctl.log"; OUT="$(env PATH="$LA/stubs:$PATH" HOME="$LA/home" MEMEX_LOCAL_HOME="$LA/home/.memex-local" FAKE_LAUNCHCTL_LOG="$LA/launchctl.log" "$@" 2>&1)"; RC=$?; }
lal bash "$LASH" load "$LA/home/Library/LaunchAgents/com.memex.local.backlease.plist"
COPY="$LA/home/.memex-local/launchd-bg/com.memex.local.backlease.plist"
[ "$RC" = 0 ] && [ "$OUT" = "user/$LAUID" ] && grep -qx "bootstrap user/$LAUID $COPY" "$LA/launchctl.log" \
  && ok "no gui domain: the agent is bootstrapped into user/<uid> from its Background copy (never gui/<uid>)" || bad "la load headless" "rc=$RC out=$OUT $(cat "$LA/launchctl.log")"
! grep -q "^bootstrap gui/" "$LA/launchctl.log" && ok "…and gui/<uid> is never bootstrapped" || bad "no gui bootstrap" "$(cat "$LA/launchctl.log")"
python3 -I -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); o=plistlib.load(open(sys.argv[2],"rb")); sys.exit(0 if d.get("LimitLoadToSessionType")=="Background" and "LimitLoadToSessionType" not in o and d["ProgramArguments"]==o["ProgramArguments"] else 1)' \
  "$COPY" "$LA/home/Library/LaunchAgents/com.memex.local.backlease.plist" \
  && ok "the copy carries LimitLoadToSessionType=Background and the same job; the LaunchAgents plist is untouched" || bad "background copy" "$(cat "$COPY" 2>&1)"
grep -qx "bootout gui/$LAUID/com.memex.local.backlease" "$LA/launchctl.log" && grep -qx "bootout user/$LAUID/com.memex.local.backlease" "$LA/launchctl.log" \
  && ok "the reload boots the job out of BOTH domains first (idempotent)" || bad "bootout both" "$(cat "$LA/launchctl.log")"
lal env LA_BOOT_RC=5 bash "$LASH" load "$LA/home/Library/LaunchAgents/com.memex.local.backlease.plist"
case "$RC:$OUT" in 0:*) bad "a refused bootstrap is not a success" "$OUT" ;; *"fleet bootstrap"*"sudo launchctl bootstrap user/$LAUID $COPY"*) [ -f "$COPY" ] && ok "a refused user/<uid> bootstrap fails, keeps the copy for the fleet bootstrap and names the root command" || bad "copy kept" "" ;; *) bad "refused bootstrap" "rc=$RC: $OUT" ;; esac
lal bash "$LASH" unload "$LA/home/Library/LaunchAgents/com.memex.local.backlease.plist"
[ ! -e "$COPY" ] && grep -qx "bootout user/$LAUID/com.memex.local.backlease" "$LA/launchctl.log" && ok "unload boots out both domains and removes the Background copy" || bad "la unload" "$(cat "$LA/launchctl.log")"
# install_launchd on an SSH-only Mac whose bootstrap is refused: `up` does not end at 'Bootstrap failed: 125'
lal env LA_BOOT_RC=5 MEMEX_PF_BIND_BUDGET=2 MEMEX_LOCAL_LIB=1 bash -c 'PATH="$3:$2:$PATH"; . "$1"; install_launchd; echo "RC=$?"' _ "$CLI" "$STUBS" "$LA/stubs"
case "$OUT" in *"not loaded — holding"*"RC=0"*) [ -s "$LA/home/.memex-local/port-forward.pid" ] && ok "up over SSH with launchd refusing: the port-forward is held as a background process and up continues" || bad "pf fallback pid" "$OUT" ;; *) bad "pf fallback" "$OUT" ;; esac
HELD="$(cat "$LA/home/.memex-local/port-forward.pid" 2>/dev/null)"
lal env MEMEX_PF_BIND_BUDGET=2 MEMEX_LOCAL_LIB=1 bash -c 'PATH="$3:$2:$PATH"; . "$1"; install_launchd; echo "RC=$?"' _ "$CLI" "$STUBS" "$LA/stubs"
sleep 1
case "$OUT" in *"loaded in user/$LAUID"*"RC=0"*) { [ -z "$HELD" ] || ! kill -0 "$HELD" 2>/dev/null; } && [ ! -e "$LA/home/.memex-local/port-forward.pid" ] \
  && ok "once the launchd job loads, the forward held as a process is stopped and its pid record removed (one forward per port)" || bad "held forward reaped" "pid $HELD still alive: $OUT" ;; *) bad "held forward reaped" "$OUT" ;; esac
env PATH="$LA/stubs:$STUBS:$PATH" HOME="$LA/home" MEMEX_LOCAL_HOME="$LA/home/.memex-local" FAKE_LAUNCHCTL_LOG="$LA/launchctl.log" MEMEX_LOCAL_LIB=1 \
  bash -c '. "$1"; uninstall_launchd' _ "$CLI" >/dev/null 2>&1
pkill -f "$LA/home/.memex-local/port-forward.sh" 2>/dev/null; sleep 1
! grep -nE 'launchctl (bootstrap|bootout) "gui/\$\(id -u\)"' "$CLI" >/dev/null && ok "memex-local loads no agent straight into gui/<uid> any more (every site goes through la_load/la_unload)" \
  || bad "a gui-only launchctl site is left" "$(grep -nE 'launchctl (bootstrap|bootout) "gui/\$\(id -u\)"' "$CLI")"
AR="$(awk '/^cmd_autoroll\(\) \{/,/^}$/' "$CLI")"
grep -q 'if ! la_load "$AUTOROLL_PLIST"; then' <<<"$AR" && grep -A3 'if ! la_load "$AUTOROLL_PLIST"; then' <<<"$AR" | grep -q 'return 1' && grep -q 'la_unload "$AUTOROLL_PLIST"' <<<"$AR" && grep -q 'la_loaded "$AUTOROLL_LABEL"' <<<"$AR" \
  && ! grep -qE 'launchctl (load|unload|list)' <<<"$(grep -v '^ *#' <<<"$AR")" \
  && ok "auto-roll loads, unloads and reads its agent through the launchd rule (never a gui-only 'launchctl load', which aborts with nobody at the console), and FAILS when the agent is not loaded" \
  || bad "auto-roll still uses launchctl load/unload/list" "$(grep -nE 'launchctl (load|unload|list)' <<<"$AR")"
rm -rf "$LA"

echo "── auto-update: a Homebrew install follows the tap by default ────"
# A fake keg: the CLI copied under …/Cellar/memex-local/<v>/libexec, which is what makes it a brew
# install, plus a brew stub that reads/writes the installed version and the keg's share/ in a state dir.
AU="$(mktemp -d)"; mkdir -p "$AU/stubs" "$AU/home" "$AU/prefix/bin" "$AU/prefix/opt/memex-local/libexec/share"
KEG="$AU/prefix/Cellar/memex-local/0.3.1/libexec"; mkdir -p "$KEG"; cp "$CLI" "$KEG/memex-local"
printf 'chart v1\n' > "$AU/prefix/opt/memex-local/libexec/share/values.yaml"
cp "$CLI" "$AU/prefix/opt/memex-local/libexec/memex-local"
printf '0.3.1\n' > "$AU/version"
# A launchctl with STATE (under $AU/ld): load/bootstrap register a job, unload/bootout remove it, list/print answer from it.
# FAKE_NO_GUI=1 is a Mac with nobody at the console: the gui domain does not exist and `load` aborts (rc 134) without a word,
# exactly what the fleet's headless Macs measured. FAKE_BOOTSTRAP_FAILS=1 makes `bootstrap system` refuse (rc 5).
mkdir -p "$AU/ld"
cat > "$AU/stubs/launchctl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LAUNCHCTL_LOG"
st="$FAKE_LAUNCHD_STATE"
case "$1" in
  print)     case "$2" in
               gui/*/*) [ -z "${FAKE_NO_GUI:-}" ] && [ -f "$st/gui" ] ;;
               gui/*)   [ -z "${FAKE_NO_GUI:-}" ] ;;
               system/*) [ -f "$st/system" ] ;;
               *) exit 1 ;;
             esac; exit $? ;;
  load)      [ -n "${FAKE_NO_GUI:-}" ] && exit 134; : > "$st/gui" ;;
  unload)    rm -f "$st/gui" ;;
  list)      [ -f "$st/gui" ] && printf -- '-\t0\tcom.memex.local.autoupdate\n' ;;
  bootstrap) case "$2" in system) [ -n "${FAKE_BOOTSTRAP_FAILS:-}" ] && exit 5; : > "$st/system" ;; esac ;;
  bootout)   case "$2" in system/*) [ -f "$st/system" ] || exit 113; rm -f "$st/system" ;; gui/*) rm -f "$st/gui" ;; esac ;;
esac
exit 0
EOF
cat > "$AU/stubs/brew" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --prefix) if [ -n "${2:-}" ]; then printf '%s/opt/%s\n' "$FAKE_PREFIX" "$2"; else printf '%s\n' "$FAKE_PREFIX"; fi ;;
  list)     printf 'memex-local %s\n' "$(cat "$FAKE_PREFIX/../version")" ;;
  update)   exit 0 ;;
  upgrade)  [ -n "${FAKE_UPGRADE_FAILS:-}" ] && { echo "Error: Your Xcode (26.5) is too outdated."; exit 1; }
            [ -n "${FAKE_NEW_VERSION:-}" ] && printf '%s\n' "$FAKE_NEW_VERSION" > "$FAKE_PREFIX/../version"
            [ -n "${FAKE_NEW_CHART:-}" ] && printf '%s\n' "$FAKE_NEW_CHART" > "$FAKE_PREFIX/opt/memex-local/libexec/share/values.yaml"
            exit 0 ;;
esac
EOF
printf '#!/bin/bash\nprintf "%%s|%%s\\n" "$*" "${MEMEX_IN_AUTOUPDATE:-}" >> "$FAKE_UPDATE_LOG"\n' > "$AU/prefix/bin/memex-local"
chmod +x "$AU/stubs/"* "$AU/prefix/bin/memex-local"
au() {  # au <script> <lib-call…> — run a function of <script> with the fake toolchain
  local script="$1"; shift
  : > "$AU/launchctl.log"; : > "$AU/update.log"
  OUT="$(env PATH="$AU/stubs:$STUBS:$PATH" HOME="$AU/home" MEMEX_LOCAL_HOME="$AU/home/.memex-local" FAKE_PREFIX="$AU/prefix" \
    FAKE_LAUNCHCTL_LOG="$AU/launchctl.log" FAKE_LAUNCHD_STATE="$AU/ld" FAKE_UPDATE_LOG="$AU/update.log" MEMEX_LAUNCHDAEMONS_DIR="$AU/LaunchDaemons" MEMEX_LOCAL_SHARE="$HERE/../share" MEMEX_LOCAL_LIB=1 "$@" \
    bash -c '. "$1"; shift; "$@"' _ "$script" "${AU_CALL[@]}" 2>&1)"; RC=$?
}
PL="$AU/home/Library/LaunchAgents/com.memex.local.autoupdate.plist"

AU_CALL=(autoupdate_default); au "$CLI"
[ ! -f "$PL" ] && ok "a checkout is never armed (not a Homebrew install)" || bad "a checkout is never armed" "$OUT"

AU_CALL=(autoupdate_default); au "$KEG/memex-local"
case "$(cat "$PL" 2>/dev/null)" in
  *'<string>com.memex.local.autoupdate</string>'*"<string>$AU/prefix/bin/memex-local</string><string>autoupdate</string><string>_tick</string>"*)
    ok "a Homebrew install is armed by default, and launchd runs the relinked bin/ entry (not the keg)" ;;
  *) bad "a Homebrew install is armed by default" "plist: $(cat "$PL" 2>/dev/null) out: $OUT" ;;
esac
grep -q "^load $PL" "$AU/launchctl.log" && ok "the agent is loaded into launchd" || bad "the agent is loaded" "$(cat "$AU/launchctl.log")"

AU_CALL=(cmd_autoupdate off); au "$KEG/memex-local"
AU_CALL=(autoupdate_default); au "$KEG/memex-local"
[ ! -f "$PL" ] && ok "'autoupdate off' is remembered: up/update do not re-arm it" || bad "off is remembered" "$OUT"
rm -f "$AU/home/.memex-local/autoupdate.off"

AU_CALL=(autoupdate_default); au "$KEG/memex-local" MEMEX_IN_AUTOUPDATE=1
[ ! -s "$AU/launchctl.log" ] && ok "the agent's own 'update' never re-arms (that would unload the running job)" || bad "no re-arm inside the agent" "$(cat "$AU/launchctl.log")"
AU_CALL=(autoupdate_default); au "$KEG/memex-local" MEMEX_HEADLESS=1
[ ! -s "$AU/launchctl.log" ] && ok "a headless host is never armed" || bad "headless is not armed" "$(cat "$AU/launchctl.log")"

rm -f "$AU/home/.memex-local/autoupdate.checked"
AU_CALL=(cmd_autoupdate _tick); au "$KEG/memex-local" FAKE_UPGRADE_FAILS=1
case "$RC:$OUT" in
  0:*"brew upgrade FAILED"*"Homebrew said: Error: Your Xcode (26.5) is too outdated."*) ok "a refused upgrade keeps Homebrew's own answer and stays on the current version" ;;
  *) bad "a refused upgrade keeps Homebrew's answer" "rc=$RC $OUT" ;;
esac

AU_CALL=(cmd_autoupdate _tick); au "$KEG/memex-local" FAKE_NEW_VERSION=0.3.2
case "$OUT" in *"is current"*|"") ok "the poll is throttled (a second tick inside the interval does nothing)" ;; *) bad "the poll is throttled" "$OUT" ;; esac

rm -f "$AU/home/.memex-local/autoupdate.checked"
AU_CALL=(cmd_autoupdate _tick); au "$KEG/memex-local" FAKE_NEW_VERSION=0.3.2
case "$OUT" in *"upgraded 0.3.1 -> 0.3.2"*"chart and share assets unchanged"*) ok "a script-only release upgrades without re-applying the chart" ;; *) bad "script-only release" "$OUT" ;; esac
[ "$(cat "$AU/update.log")" = "settle|1" ] && ok "… and restarts nothing: only the in-place 'settle' runs (no update, no restart)" || bad "script-only release restarts nothing" "$(cat "$AU/update.log")"

rm -f "$AU/home/.memex-local/autoupdate.checked"
mkdir -p "$AU/home/.memex-local"; : > "$AU/home/.memex-local/autoroll-tick"
AU_CALL=(cmd_autoupdate _tick); au "$KEG/memex-local" FAKE_NEW_VERSION=0.3.3 FAKE_NEW_CHART="chart v2"
case "$(cat "$AU/update.log")" in "settle|1"$'\n'"update --skip-image|1") ok "a release that changed the chart re-applies it once with update --skip-image, flagged as the agent" ;;
  *) bad "a changed chart is re-applied" "update.log=$(cat "$AU/update.log") out=$OUT" ;; esac
cmp -s "$AU/home/.memex-local/autoroll-tick" "$AU/prefix/opt/memex-local/libexec/memex-local" \
  && ok "the auto-roll's tick copy is refreshed from the new keg" || bad "the auto-roll tick copy is refreshed" "$OUT"

echo "── auto-update on a HEADLESS Mac: loud in the gui domain, a system LaunchDaemon with --system ──"
# The fleet's Macs boot with nobody logged in: `autoupdate on` used to abort inside launchctl (rc 134) and say nothing.
ME="$(id -un)"; MYUID="$(id -u)"; DPL="$AU/LaunchDaemons/com.memex.local.autoupdate.plist"
printf '#!/bin/bash\nprintf "NFSHomeDirectory: %%s\\n" "$FAKE_USER_HOME"\n' > "$AU/stubs/dscl"; chmod +x "$AU/stubs/dscl"
rm -f "$AU/ld/"* "$PL" "$AU/home/.memex-local/autoupdate.off"
APX="$(cd -P "$AU/prefix" && pwd)"   # the CLI resolves its own path physically (/var → /private/var on macOS)
HINT="sudo $APX/bin/memex-local autoupdate on --system"

AU_CALL=(cmd_autoupdate on); au "$KEG/memex-local" FAKE_NO_GUI=1
case "$RC:$OUT" in
  1:*"no console (gui) login session"*"$HINT"*"ssh -t <this-mac> $HINT"*) ok "no console session: 'autoupdate on' FAILS loudly and names the sudo command (also over ssh)" ;;
  *) bad "no console session is loud" "rc=$RC $OUT" ;;
esac
grep -q '^load ' "$AU/launchctl.log" && bad "no console session: launchctl load is not attempted" "$(cat "$AU/launchctl.log")" \
  || ok "… and launchctl load (which aborts there) is not attempted"
AU_CALL=(cmd_autoupdate status); au "$KEG/memex-local" FAKE_NO_GUI=1
case "$OUT" in *"Auto-update: stopped"*"no console (gui) login session"*"$HINT"*) ok "status on a headless Mac says why it is stopped and what to run" ;; *) bad "headless status hint" "$OUT" ;; esac
rm -f "$PL"

AU_CALL=(cmd_autoupdate on --system); au "$KEG/memex-local" FAKE_NO_GUI=1
case "$RC:$OUT" in 1:*"only root may do"*"$HINT"*) ok "--system without root changes nothing and prints the sudo command" ;; *) bad "--system without root" "rc=$RC $OUT" ;; esac
[ ! -f "$DPL" ] && ok "… no daemon plist was written" || bad "--system without root writes nothing" "$(cat "$DPL")"

AU_CALL=(cmd_autoupdate on --system); au "$KEG/memex-local" FAKE_NO_GUI=1 MEMEX_TEST_EUID=0 SUDO_USER=""
case "$RC:$OUT" in 1:*"no account to run as"*) ok "--system as root with no SUDO_USER refuses (the daemon never runs as root)" ;; *) bad "no SUDO_USER refuses" "rc=$RC $OUT" ;; esac

mkdir -p "$(dirname "$PL")"; printf 'gui agent\n' > "$PL"
AU_CALL=(cmd_autoupdate on --system); au "$KEG/memex-local" FAKE_NO_GUI=1 MEMEX_TEST_EUID=0 SUDO_USER="$ME" FAKE_USER_HOME="$AU/home"
DP="$(cat "$DPL" 2>/dev/null)"
case "$RC:$DP" in
  0:*"<string>$APX/bin/memex-local</string><string>autoupdate</string><string>_tick</string>"*"<key>UserName</key><string>$ME</string>"*)
    ok "--system as root installs the daemon running the relinked bin/ tick AS the invoking user (SUDO_USER)" ;;
  *) bad "--system installs the daemon" "rc=$RC out=$OUT plist=$DP" ;;
esac
for want in "<key>HOME</key><string>$AU/home</string>" "<key>RunAtLoad</key><true/>" "<key>KeepAlive</key>" "<key>StartInterval</key><integer>900</integer>" \
            "<key>StandardOutPath</key><string>$AU/home/.memex-local/autoupdate.log</string>"; do
  case "$DP" in *"$want"*) ok "daemon plist carries $want" ;; *) bad "daemon plist carries $want" "$DP" ;; esac
done
# the optional keys render on their OWN line (a real newline inside ${VAR:+…}, not a literal \n), and the plist lints
grep -qx "    <key>MEMEX_LOCAL_HOME</key><string>$AU/home/.memex-local</string>" "$DPL" \
  && ok "an optional env key renders as its own plist line" || bad "optional env key on its own line" "$DP"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$DPL" >/dev/null && ok "the daemon plist lints (plutil)" || bad "daemon plist lints" "$(plutil -lint "$DPL" 2>&1)"
fi
[ ! -f "$PL" ] && grep -q "^bootout gui/$MYUID/com.memex.local.autoupdate" "$AU/launchctl.log" \
  && ok "… the gui copy is booted out and removed (one domain at a time)" || bad "gui copy removed" "$(cat "$AU/launchctl.log")"
grep -q '^enable system/com.memex.local.autoupdate' "$AU/launchctl.log" && grep -q "^bootstrap system $DPL" "$AU/launchctl.log" \
  && ok "… enabled and bootstrapped into the system domain" || bad "enable + bootstrap system" "$(cat "$AU/launchctl.log")"
[ -f "$AU/home/.memex-local/autoupdate.log" ] && ok "… the log exists before launchd opens it (so it is the user's, not root's)" || bad "log pre-created" "$(ls -la "$AU/home/.memex-local")"

AU_CALL=(cmd_autoupdate on --system --quiet); au "$KEG/memex-local" FAKE_NO_GUI=1 MEMEX_TEST_EUID=0 SUDO_USER="$ME" FAKE_USER_HOME="$AU/home"
[ "$RC" = 0 ] && [ "$(grep -c '' "$AU/launchctl.log")" -gt 0 ] && grep -q '^bootout system/com.memex.local.autoupdate' "$AU/launchctl.log" \
  && ok "--system is idempotent: a re-run boots the old job out and bootstraps the new one" || bad "--system idempotent" "rc=$RC $(cat "$AU/launchctl.log")"

AU_CALL=(cmd_autoupdate status); au "$KEG/memex-local" FAKE_NO_GUI=1
case "$OUT" in *"RUNNING — system LaunchDaemon"*"as $ME"*) ok "status names the system domain and the account" ;; *) bad "status names the system domain" "$OUT" ;; esac
AU_CALL=(autoupdate_default); au "$KEG/memex-local"
[ ! -f "$PL" ] && ! grep -q '^load ' "$AU/launchctl.log" && ok "up/update do not arm the gui agent beside the daemon" || bad "no gui agent beside the daemon" "$OUT"
AU_CALL=(cmd_autoupdate on); au "$KEG/memex-local"
case "$RC:$OUT" in 0:*"already runs as the system LaunchDaemon"*) ok "'autoupdate on' with the daemon installed keeps it and arms nothing" ;; *) bad "on with the daemon" "rc=$RC $OUT" ;; esac

AU_CALL=(cmd_autoupdate off); au "$KEG/memex-local"
case "$RC:$OUT" in 1:*"sudo $APX/bin/memex-local autoupdate off --system"*) ok "'autoupdate off' without root names the sudo command and leaves the daemon" ;; *) bad "off without root" "rc=$RC $OUT" ;; esac
[ -f "$DPL" ] || bad "off without root leaves the daemon" "gone"
AU_CALL=(cmd_autoupdate off --system); au "$KEG/memex-local" MEMEX_TEST_EUID=0 SUDO_USER="$ME" FAKE_USER_HOME="$AU/home"
[ "$RC" = 0 ] && [ ! -f "$DPL" ] && [ -f "$AU/home/.memex-local/autoupdate.off" ] && [ ! -f "$AU/ld/system" ] \
  && ok "'autoupdate off --system' boots the daemon out, removes it and remembers the opt-out" || bad "off --system" "rc=$RC $OUT"
rm -f "$AU/home/.memex-local/autoupdate.off"

AU_CALL=(cmd_autoupdate on --system); au "$KEG/memex-local" MEMEX_TEST_EUID=0 SUDO_USER="$ME" FAKE_USER_HOME="$AU/home" FAKE_BOOTSTRAP_FAILS=1
case "$RC:$OUT" in 1:*"bootstrap system"*"FAILED"*"NOT running"*) ok "a refused bootstrap is a loud failure, never a green line" ;; *) bad "bootstrap failure is loud" "rc=$RC $OUT" ;; esac
rm -f "$DPL" "$AU/ld/"*
rm -rf "$AU"

# Static: both entry points arm it, and the acr poll cannot store az's preview warning as a digest.
for c in cmd_up cmd_update; do
  body="$(awk -v f="^${c}\\\\(\\\\)" '$0 ~ f { on=1 } on { print } on && /^}$/ { exit }' "$CLI")"
  case "$body" in *'autoupdate_default'*) ok "${c} arms auto-update" ;; *) bad "${c} arms auto-update" "no autoupdate_default call in ${c}()" ;; esac
done
grep -q 'az acr manifest show-metadata .*--only-show-errors 2>&1' "$CLI" \
  && ok "the acr poll passes --only-show-errors (a preview WARNING was stored as the digest)" \
  || bad "the acr poll passes --only-show-errors" "$(grep -n 'az acr manifest show-metadata' "$CLI")"

echo "── the login agent opens the setup wizard when a first start is waiting ──"
PF="$HERE/../share/port-forward.sh"
SO="$(mktemp -d)"; mkdir -p "$SO/stubs" "$SO/home"
# Only the function is exercised: the script itself starts Colima and execs the forward.
awk '/^open_setup_if_waiting\(\) \{/{on=1} on{print} on&&/^}$/{exit}' "$PF" > "$SO/fn.sh"
cat > "$SO/stubs/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in *redirect_url*) printf '%s' "${FAKE_REDIRECT:-}" ;; *) printf '%s' "${FAKE_ROOT_CODE:-302}" ;; esac
EOF
printf '#!/usr/bin/env bash\nprintf "info: Banner\\n  Token: %%s\\n" "$FAKE_TOKEN"\n' > "$SO/stubs/kubectl"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$FAKE_OPEN_LOG"\n' > "$SO/stubs/open"
# the served certificate is trusted unless a test says otherwise (FAKE_UNTRUSTED)
printf '#!/usr/bin/env bash\n[ "$1" = verify-cert ] && [ -z "${FAKE_UNTRUSTED:-}" ]\n' > "$SO/stubs/security"
chmod +x "$SO/stubs/"*
so_run() {
  : > "$SO/open.log"
  OUT="$(env PATH="$SO/stubs:$PATH" HOME="$SO/home" MEMEX_LOCAL_HOME="$SO/home/.memex-local" FAKE_OPEN_LOG="$SO/open.log" \
    HOST_PORT=8443 KUBE_CONTEXT=colima "$@" bash -c '. "$1"; open_setup_if_waiting' _ "$SO/fn.sh" 2>&1)"
}
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok1
[ "$(cat "$SO/open.log")" = "https://memex.localhost:8443/setup?token=tok1" ] \
  && ok "a waiting first start opens the wizard with its token" || bad "a waiting first start opens the wizard" "open: $(cat "$SO/open.log") out: $OUT"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok1
[ ! -s "$SO/open.log" ] && ok "the same token is not reopened (KeepAlive restarts the agent)" || bad "same token not reopened" "$(cat "$SO/open.log")"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok2
[ "$(cat "$SO/open.log")" = "https://memex.localhost:8443/setup?token=tok2" ] \
  && ok "a new portal process (new token) opens it again" || bad "a new token reopens" "$(cat "$SO/open.log")"
so_run FAKE_REDIRECT="https://memex.localhost:8443/login" FAKE_TOKEN=tok3
[ ! -s "$SO/open.log" ] && ok "a set-up instance opens nothing" || bad "a set-up instance opens nothing" "$(cat "$SO/open.log")"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok4 MEMEX_HEADLESS=1
[ ! -s "$SO/open.log" ] && ok "a headless host opens nothing" || bad "a headless host opens nothing" "$(cat "$SO/open.log")"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok9 FAKE_UNTRUSTED=1
[ ! -s "$SO/open.log" ] && case "$OUT" in *"NOT opening the browser"*"not trusted"*) true ;; *) false ;; esac \
  && ok "the login agent never opens the wizard into an untrusted certificate (defect 10), and says why" || bad "agent opens into an untrusted cert" "open: $(cat "$SO/open.log") out: $OUT"
case "$OUT" in *tok9*) bad "the agent's untrusted-certificate line never carries the token" "$OUT" ;; *) ok "the agent's untrusted-certificate line never carries the token" ;; esac
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok9
[ "$(cat "$SO/open.log")" = "https://memex.localhost:8443/setup?token=tok9" ] && ok "…and opens it on a later start, once the certificate is trusted (no marker was written)" || bad "agent retries after trust" "$(cat "$SO/open.log")"
grep -q '^open_setup_if_waiting &$' "$PF" && ok "the agent runs it in the background, before the forward" || bad "the agent runs it in the background" ""
named=""; for m in "$SO/home/.memex-local/"setup-opened.*; do case "$m" in *tok*) named="$m" ;; esac; done
if [ -n "$named" ]; then bad "the marker never names the token" "$named"
else ok "the marker is named by a digest, never the token itself"; fi
printf '#!/usr/bin/env bash\nexit 1\n' > "$SO/stubs/open"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok5
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$FAKE_OPEN_LOG"\n' > "$SO/stubs/open"
so_run FAKE_REDIRECT="https://memex.localhost:8443/setup" FAKE_TOKEN=tok5
[ "$(cat "$SO/open.log")" = "https://memex.localhost:8443/setup?token=tok5" ] \
  && ok "a failed browser launch writes no marker, so the next start retries" || bad "a failed launch is retried" "$(cat "$SO/open.log")"
# The CLI's `up`/`update` hand-off honours the same marker; an explicit `memex-local setup` always opens.
setup_body="$(awk '/^cmd_setup\(\)/{on=1} on{print} on&&/^}$/{exit}' "$CLI")"
# shellcheck disable=SC2016  # literal source text
case "$setup_body" in *'setup-opened.$(printf '"'"'%s'"'"' "$token" | shasum -a 256'*'"$open_browser" = "auto" ] && [ -f "$marker" ]'*) ok "cmd_setup --auto skips a wizard the login agent already opened (same digest marker)" ;;
  *) bad "cmd_setup --auto shares the agent's marker" "" ;; esac
grep -q '^  cmd_setup --auto$' "$CLI" && ok "hand_into_setup (up/update) uses --auto; manual 'memex-local setup' still reopens" || bad "hand_into_setup uses --auto" ""
rm -rf "$SO"
echo "── down --purge removes the portal's node data, not only the namespace ──"
# Behaviour, not text: run cmd_down against recording stubs (colima/helm/kubectl log their argv).
DP="$(mktemp -d)"; mkdir -p "$DP/stubs" "$DP/home"
cat > "$DP/stubs/colima" <<'EOF'
#!/usr/bin/env bash
printf 'colima %s\n' "$*" >> "$FAKE_TOOL_LOG"
[ "$1" = "ssh" ] && [ -n "${FAKE_SSH_FAILS:-}" ] && exit 1
exit 0
EOF
printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "$(basename "$0")" "$*" >> "$FAKE_TOOL_LOG"\nexit 0\n' > "$DP/stubs/helm"
cp "$DP/stubs/helm" "$DP/stubs/kubectl"; chmod +x "$DP/stubs/"*
down_run() {  # down_run [ENV=…] -- <cmd_down args>
  : > "$DP/tools.log"
  OUT="$(env PATH="$DP/stubs:$PATH" HOME="$DP/home" MEMEX_LOCAL_HOME="$DP/home/.memex-local" FAKE_TOOL_LOG="$DP/tools.log" \
    MEMEX_LOCAL_LIB=1 "$@" bash -c '. "$1"; shift; uninstall_launchd() { :; }; cmd_down "$@"' _ "$CLI" ${DOWN_ARGS[@]+"${DOWN_ARGS[@]}"} 2>&1)"; RC=$?
}
DOWN_ARGS=(--purge); down_run
if grep -q '^colima ssh -- sudo rm -rf /var/lib/memex-portal-data$' "$DP/tools.log"; then
  ok "down --purge deletes the portal's node data (instance.json survived a namespace delete)"
else bad "down --purge deletes the portal's node data" "tools: $(tr '\n' ';' < "$DP/tools.log") out: $OUT"; fi
DOWN_ARGS=(); down_run
# The absence of a delete counts only if cmd_down actually ran: it must exit 0 AND reach the tools
# (an aborted invocation — e.g. bash 3.2 + set -u on an empty array — leaves an empty log too).
if [ "$RC" -ne 0 ] || ! grep -q '^helm ' "$DP/tools.log"; then
  bad "plain down keeps the node data" "cmd_down did not run: rc=$RC tools: $(tr '\n' ';' < "$DP/tools.log") out: $OUT"
elif grep -q 'rm -rf' "$DP/tools.log"; then bad "plain down keeps the node data" "tools: $(tr '\n' ';' < "$DP/tools.log")"
else ok "plain down keeps the portal's node data (only --purge deletes it)"; fi
DOWN_ARGS=(--purge); down_run FAKE_SSH_FAILS=1
case "$RC:$OUT" in
  0:*"remove it by hand: colima ssh -- sudo rm -rf /var/lib/memex-portal-data"*) ok "a failed node delete warns with the exact command to finish it" ;;
  *) bad "a failed node delete warns with the recovery command" "rc=$RC $OUT" ;;
esac
rm -rf "$DP"
chart_path="$(grep -A1 'name: memex-data' "$HERE/../../helm/templates/memex-portal/deployment.yaml" | grep -o 'path: [^ ]*' | head -1 | cut -d' ' -f2)"
cli_path="$(sed -n 's/^readonly PORTAL_DATA_DIR="\(.*\)"$/\1/p' "$CLI")"
if [ -n "$cli_path" ] && grep -q "path: $cli_path\$" "$HERE/../../helm/templates/memex-portal/deployment.yaml"; then
  ok "PORTAL_DATA_DIR ($cli_path) is the hostPath the chart mounts"
else bad "PORTAL_DATA_DIR is the chart's hostPath" "cli='$cli_path' chart='$chart_path'"; fi

echo "── publish: a real sign-in, the tailnet name (and an optional public name), the front door on loopback (MacStudioFleet §6) ──"
PB="$(mktemp -d)"; mkdir -p "$PB/stubs" "$PB/home"
# The tailscale stub logs its arguments and answers `status --json` with FAKE_TS_JSON (nothing when unset:
# not connected, so no tailnet name).
cat > "$PB/stubs/tailscale" <<STUB
#!/bin/bash
echo "\$@" >> "$PB/ts.log"
case "\$*" in *"status --json"*) [ -n "\${FAKE_TS_JSON:-}" ] && printf '%s' "\$FAKE_TS_JSON" ;; esac
exit 0
STUB
chmod +x "$PB/stubs/tailscale"
# Self is the MagicDNS name of THIS Mac (mixed case, trailing dot as tailscale prints it); the peer's name
# must never be picked up.
TS_JSON='{"BackendState":"Running","Peer":{"nodekey:aa":{"DNSName":"other-mac.tailnet.example."}},"Self":{"HostName":"Mac-1","DNSName":"Mac-1.Tailnet.Example."}}'
pb() { env PATH="$PB/stubs:$STUBS:$PATH" HOME="$PB/home" MEMEX_LOCAL_HOME="$PB/home/.memex-local" "$@"; }
LAYER="$PB/home/.memex-local/publish.yaml"
refuse_pub() { local why="$1" want="$2"; shift 2
  OUT="$(printf 's3cret' | pb "$CLI" publish on "$@" 2>&1)"; RC=$?
  case "$RC:$OUT" in 0:*) bad "publish refuses $why" "exited 0" ;; *"$want"*) ok "publish refuses $why" ;; *) bad "publish refuses $why" "$OUT" ;; esac
  [ ! -f "$LAYER" ] || { bad "a refused publish writes no layer ($why)" "$(cat "$LAYER")"; rm -f "$LAYER"; }; }
refuse_pub "a tailnet-only publish without a tailnet name" "no tailnet name to publish" --sign-in microsoft --tenant t-1 --client-id c-1
case "$OUT" in *"reports no MagicDNS name"*) ok "a missing tailnet name is SAID (why there is none)" ;; *) bad "missing tailnet name is said" "$OUT" ;; esac
refuse_pub "--tailnet-only with --host" "exclude each other"       --tailnet-only --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1
refuse_pub "a localhost name"          "--host must be"            --host memex.localhost --sign-in microsoft --tenant t-1 --client-id c-1
refuse_pub "no sign-in provider"       "needs a real sign-in"      --host mac-1.example.com --client-id c-1
refuse_pub "an unknown provider"       "--sign-in must be microsoft" --host mac-1.example.com --sign-in dev --client-id c-1
refuse_pub "a provider the chart does not wire yet" "is not wired yet" --host mac-1.example.com --sign-in google --client-id c-1
refuse_pub "a multi-directory tenant"  "a named directory"         --host mac-1.example.com --sign-in microsoft --tenant common --client-id c-1
refuse_pub "a missing client id"       "--client-id <id> is required" --host mac-1.example.com --sign-in microsoft --tenant t-1
OUT="$(printf '' | pb "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "publish refuses an empty secret" "exited 0" ;; *"no client secret on STDIN"*) ok "publish refuses an empty secret" ;; *) bad "publish refuses an empty secret" "$OUT" ;; esac
OUT="$(printf 's3cret-value\n' | pb "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "publish on writes the layer" || bad "publish on writes the layer" "rc=$RC: $OUT"
case "$OUT" in *"no tailnet name: publishing the public name mac-1.example.com only"*) ok "a public name without a tailnet name is published alone, and that is said" ;; *) bad "public-only is said" "$OUT" ;; esac
case "$OUT" in *s3cret-value*) bad "publish never prints the secret" "$OUT" ;; *) ok "publish never prints the secret" ;; esac
[ "$(stat -c %a "$LAYER" 2>/dev/null || stat -f %Lp "$LAYER")" = 600 ] && ok "the layer is 0600" || bad "the layer is 0600" "$(ls -l "$LAYER")"
grep -q '^    - "mac-1.example.com"$' "$LAYER" && grep -q 'Authentication__Microsoft__ClientId: "c-1"' "$LAYER" \
  && grep -q 'Authentication__Microsoft__TenantId: "t-1"' "$LAYER" && grep -q 'Features__Onboarding__InvitationOnly: "true"' "$LAYER" \
  && grep -q 'Authentication__Microsoft__ClientSecret: "s3cret-value"' "$LAYER" \
  && ok "the layer: additional host, provider + tenant, invitation-only, the secret" || bad "the layer's content" "$(sed 's/ClientSecret: .*/ClientSecret: <redacted>/' "$LAYER")"
grep -q -- 'serve --bg --tcp 443 tcp://127.0.0.1:8446' "$PB/ts.log" && ok "publish on serves the network the ENTRY POINT's port only (not the front door)" || bad "tailscale serve" "$(cat "$PB/ts.log" 2>/dev/null)"
case "$(pb "$CLI" publish status 2>&1)" in *"https://mac-1.example.com, sign-in: Microsoft (tenant t-1), admission: invitation-only"*) ok "publish status reads the layer back" ;; *) bad "publish status" "$(pb "$CLI" publish status 2>&1)" ;; esac
# The front door: loopback only while published, every interface otherwise (kubectl is the suite's stub).
PF="$HERE/../share/port-forward.sh"
pfaddr() { env PATH="$PB/stubs:$STUBS:$PATH" MEMEX_LOCAL_HOME="$PB/home/.memex-local" MEMEX_HEADLESS=1 MEMEX_PORT=8443 bash -c '
  colima() { return 0; }; kubectl() { case "$*" in *port-forward*) printf "%s\n" "$*" ;; *) return 0 ;; esac; }; export -f colima kubectl
  sed "s#^\( *\)exec kubectl#\1kubectl#; s#^exec kubectl#kubectl#" "$1" | bash 2>/dev/null | grep port-forward | grep -v memex-network-entry | head -n 1' _ "$PF" 2>/dev/null | grep -o -- '--address .*'; }
[ "$(pfaddr)" = "--address 127.0.0.1,::1 8443:443" ] && ok "published: the front door binds loopback only, on the unprivileged port alone" || bad "published front door" "$(pfaddr)"
E="$PB/home/.memex-local/network-entry.yaml"
grep -q 'header_up X-MeshWeaver-Provenance tailnet' "$E" && grep -q '^    https://mac-1.example.com:8443 {$' "$E" && ! grep -q '__[A-Z]*__' "$E" \
  && ok "the entry point marks every request and serves the public name only" || bad "network entry manifest" "$(head -40 "$E" 2>/dev/null)"
grep -q 'svc/memex-network-entry' "$PF" && grep -q -- '"${entry_port}:8443"' "$PF" && ok "published: the entry point has its own loopback forward" || bad "entry forward" "missing in port-forward.sh"
# The entry port may not collide with the front door or the e2e portal (traffic there carries no mark).
OUT="$(printf 's3cret' | env MEMEX_ENTRY_PORT=8444 PATH="$PB/stubs:$STUBS:$PATH" HOME="$PB/home" MEMEX_LOCAL_HOME="$PB/home/.memex-local" "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "publish refuses an entry port on the e2e port" "exited 0" ;; *"collides with port 8444"*) ok "publish refuses an entry port that collides with the e2e portal's" ;; *) bad "entry port collision" "$OUT" ;; esac
OUT="$(printf 's3cret' | env MEMEX_ENTRY_PORT=8443 PATH="$PB/stubs:$STUBS:$PATH" HOME="$PB/home" MEMEX_LOCAL_HOME="$PB/home/.memex-local" "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "publish refuses the front door's port" "exited 0" ;; *"collides with port 8443"*) ok "publish refuses an entry port that collides with the front door's" ;; *) bad "front-door collision" "$OUT" ;; esac
grep -q 'collides' /dev/null; [ -f "$LAYER" ] && grep -q 'mac-1.example.com' "$LAYER" && ok "(the layer from the earlier publish is untouched by the refusals)" || true
# Stopping the published forward stops BOTH forwards and the entry retry loop (no orphan holds a port).
# kubectl/colima are exported FUNCTIONS: the script prepends /opt/homebrew/bin to PATH, so a PATH stub
# would lose to a real kubectl.
SUP="$(mktemp -d "${TMPDIR:-/tmp}/pfsup.XXXXXX")"; mkdir -p "$SUP/home/.memex-local"; : > "$SUP/home/.memex-local/publish.yaml"
env MEMEX_LOCAL_HOME="$SUP/home/.memex-local" MEMEX_HEADLESS=1 MEMEX_PORT=8443 bash -c '
  colima() { return 0; }; kubectl() { case "$*" in *port-forward*) exec sleep 307 ;; *) return 0 ;; esac; }; export -f colima kubectl
  exec bash "$1"' _ "$PF" >/dev/null 2>&1 &
SPID=$!; sleep 2
kids_before=$(pgrep -f "sleep 307" | wc -l | tr -d ' ')
kill -TERM "$SPID"; wait "$SPID" 2>/dev/null; sleep 1
kids_after=$(pgrep -f "sleep 307" | wc -l | tr -d ' ')
[ "$kids_before" -ge 2 ] && [ "$kids_after" = 0 ] && ok "stopping the published forward stops both forwards (${kids_before} → 0)" || bad "supervisor stops both forwards" "before=$kids_before after=$kids_after"
grep -q '<key>MEMEX_LOCAL_HOME</key>' "$HERE/../share/com.memex.local.plist" && grep -q -- '-e "s|__LOCAL_HOME__|${LOCAL_HOME}|g"' "$CLI" \
  && ok "the LaunchAgent carries the state directory the forward reads publish.yaml from" || bad "MEMEX_LOCAL_HOME reaches the LaunchAgent" "plist or sed missing"
# An empty overlay placeholder for a key the layer owns would ERASE the sign-in (the overlay is layered last).
OV="$PB/home/.memex-local/values.local.yaml"
printf 'config:\n  memex_portal:\n    Authentication__Provider: ""\n    Authentication__Microsoft__ClientId: ""\n    Authentication__Microsoft__TenantId: ""\n    KeepMe: "x"\n' > "$OV"; chmod 600 "$OV"
OUT="$(printf 's3cret-value\n' | pb "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
! grep -q 'Authentication__Microsoft__ClientId: ""' "$OV" && ! grep -q 'Authentication__Microsoft__TenantId: ""' "$OV" \
  && grep -q 'Authentication__Provider: ""' "$OV" && grep -q 'KeepMe: "x"' "$OV" \
  && ok "publish on removes ONLY the empty overlay placeholders of the keys it owns" || bad "overlay placeholders" "$(cat "$OV")"
case "$OUT" in *"removed empty overlay placeholder"*"Authentication__Microsoft__ClientId"*) ok "publish on says which placeholders it removed" ;; *) bad "placeholder report" "$OUT" ;; esac
[ "$(ls -l "$OV" | cut -c1-10)" = "-rw-------" ] && ok "the overlay keeps its 0600 mode" || bad "overlay mode" "$(ls -l "$OV")"
printf 'config:\n  memex_portal:\n    Authentication__Microsoft__ClientId: "mine"\n' > "$OV"
printf 's3cret-value\n' | pb "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 >/dev/null 2>&1
grep -q 'Authentication__Microsoft__ClientId: "mine"' "$OV" && ok "a REAL overlay value is kept (and still wins)" || bad "real overlay value kept" "$(cat "$OV")"
rm -f "$OV"
# publish status checks what the portal ACTUALLY got (the rendered config), not the layer.
cat > "$PB/stubs/kubectl" <<'STUB'
#!/bin/bash
case "$*" in
  *"get configmap memex-portal-config"*ClientId*) printf '%s' "${FAKE_CLIENT_ID:-}" ;;
  *"get configmap memex-portal-config"*TenantId*) printf '%s' "${FAKE_TENANT_ID:-}" ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$PB/stubs/kubectl"
case "$(pb env FAKE_CLIENT_ID=c-1 FAKE_TENANT_ID=t-1 "$CLI" publish status 2>&1)" in *"running portal's config carries the Microsoft client id and tenant"*) ok "publish status confirms the rendered config carries the sign-in" ;; *) bad "status: rendered config ok" "$(pb env FAKE_CLIENT_ID=c-1 FAKE_TENANT_ID=t-1 "$CLI" publish status 2>&1)" ;; esac
case "$(pb env FAKE_CLIENT_ID= FAKE_TENANT_ID= "$CLI" publish status 2>&1)" in *"does NOT carry this layer's Microsoft sign-in"*) ok "publish status warns when the rendered config lost the client id" ;; *) bad "status: rendered config missing" "$(pb "$CLI" publish status 2>&1)" ;; esac
rm -f "$PB/stubs/kubectl"
# A user-space tailscaled under the person's home: its socket is used without being told.
TSOCK="$(mktemp -d "${TMPDIR:-/tmp}/tss.XXXXXX")"; mkdir -p "$PB/home/.tailscale"
python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$PB/home/.tailscale/tailscaled.sock" 2>/dev/null
if [ -S "$PB/home/.tailscale/tailscaled.sock" ]; then
  : > "$PB/ts.log"; pb env -u MEMEX_TAILSCALE_SOCKET MEMEX_LOCAL_LIB=1 bash -c '. "$0"; publish_tailscale status' "$CLI" >/dev/null 2>&1
  grep -q -- "--socket=$PB/home/.tailscale/tailscaled.sock status" "$PB/ts.log" && ok "a user-space tailscaled's socket under the home is used automatically" || bad "tailscale socket auto-detect" "$(cat "$PB/ts.log")"
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$TSOCK/root.sock" 2>/dev/null
  : > "$PB/ts.log"; pb env -u MEMEX_TAILSCALE_SOCKET MEMEX_TAILSCALED_ROOT_SOCKET="$TSOCK/root.sock" MEMEX_LOCAL_LIB=1 bash -c '. "$0"; publish_tailscale status' "$CLI" >/dev/null 2>&1
  grep -q -- "--socket=$TSOCK/root.sock status" "$PB/ts.log" && ok "the fleet's ROOT tailscaled daemon socket is preferred over a user-space one" || bad "root socket preferred" "$(cat "$PB/ts.log")"
  : > "$PB/ts.log"; pb env MEMEX_TAILSCALE_SOCKET=/custom.sock MEMEX_LOCAL_LIB=1 bash -c '. "$0"; publish_tailscale status' "$CLI" >/dev/null 2>&1
  grep -q -- "--socket=/custom.sock status" "$PB/ts.log" && ok "MEMEX_TAILSCALE_SOCKET still wins" || bad "explicit socket wins" "$(cat "$PB/ts.log")"
  rm -f "$PB/home/.tailscale/tailscaled.sock"
else
  printf '  skip  tailscale socket auto-detect — this host cannot create a unix socket here\n'
fi
rm -rf "$TSOCK"
# The network entry point: the caddy binary carries a FILE capability, so a pod with every capability dropped
# must add NET_BIND_SERVICE back or the exec is refused (CrashLoopBackOff); the bridge strips the file cap instead.
grep -q 'capabilities: { drop: \["ALL"\], add: \["NET_BIND_SERVICE"\] }' "$HERE/../share/network-entry.yaml" \
  && ok "the network entry point adds NET_BIND_SERVICE back (caddy's file capability)" || bad "network-entry capabilities" "$(grep -n capabilities "$HERE/../share/network-entry.yaml")"
grep -q 'setcap -r /usr/bin/caddy' "$HERE/../../tailnet-bridge/Dockerfile" && grep -q 'test -z "$(getcap /usr/local/bin/caddy)"' "$HERE/../../tailnet-bridge/Dockerfile" \
  && ok "the bridge image strips caddy's file capability and its test stage proves it" || bad "bridge caddy file cap" "missing in deploy/tailnet-bridge/Dockerfile"
# The tailnet name: read from `tailscale status --json` (.Self.DNSName, dot stripped, lower-cased), never typed.
tsname() { pb env FAKE_TS_JSON="$1" MEMEX_LOCAL_LIB=1 bash -c '. "$0"; tailnet_name' "$CLI" 2>&1; }
[ "$(tsname "$TS_JSON" 2>/dev/null)" = "mac-1.tailnet.example" ] && ok "the tailnet name is .Self.DNSName, trailing dot stripped, lower-cased (not a peer's)" || bad "tailnet name read" "$(tsname "$TS_JSON")"
case "$(tsname '{"BackendState":"Running","Self":{"DNSName":"mac-1."}}')" in *"without a domain"*) ok "a DNSName without a domain is no tailnet name, and that is said" ;; *) bad "domainless DNSName" "$(tsname '{"BackendState":"Running","Self":{"DNSName":"mac-1."}}')" ;; esac
OUT="$(tsname '{"BackendState":"Stopped","Self":{"DNSName":"mac-1.tailnet.example."}}')"
case "$OUT" in *"not running on this Mac (BackendState: Stopped)"*) case "$OUT" in *"mac-1.tailnet.example"*) bad "a stopped backend's name is not published" "$OUT" ;; *) ok "a stopped backend's last DNSName is no tailnet name, and that is said" ;; esac ;; *) bad "stopped backend" "$OUT" ;; esac
# tailscale ABSENT: no tailnet name, and the output says so (a PATH without the stub and without any real tailscale).
NOTS="$(mktemp -d)"; for t in bash env awk sed tr grep cat head paste mktemp dirname; do p="$(command -v "$t")" && ln -s "$p" "$NOTS/$t"; done
OUT="$(env PATH="$NOTS" HOME="$PB/home" MEMEX_LOCAL_HOME="$PB/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c '. "$0"; n="$(tailnet_name)"; printf "name=[%s]\n" "$n"' "$CLI" 2>&1)"
case "$OUT" in *"tailscale is not installed — no tailnet name"*"name=[]"*) ok "tailscale absent: no tailnet name, and the output says so" ;; *) bad "tailscale absent" "$OUT" ;; esac
rm -rf "$NOTS"
# Tailnet-only (the default): the machine's own name is the ONLY published name, no public host anywhere.
: > "$PB/ts.log"
OUT="$(printf 's3cret-value\n' | pb env FAKE_TS_JSON="$TS_JSON" "$CLI" publish on --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "publish on without --host publishes on the private network only" || bad "tailnet-only publish" "rc=$RC: $OUT"
[ "$(awk '/^  additionalHosts:/{on=1;next} on&&/^    - /{print;next} on{exit}' "$LAYER")" = '    - "mac-1.tailnet.example"' ] \
  && ok "tailnet-only: the ingress gets the tailnet name and nothing else" || bad "tailnet-only hosts" "$(grep -A3 additionalHosts "$LAYER")"
grep -q '^    https://mac-1.tailnet.example:8443 {$' "$E" && grep -q 'header_up X-MeshWeaver-Provenance tailnet' "$E" && grep -q 'caddyfile-hosts: "mac-1.tailnet.example"' "$E" \
  && ok "tailnet-only: the entry point serves the tailnet name, marked" || bad "tailnet-only entry" "$(sed -n '/Caddyfile/,/^---/p' "$E")"
grep -q -- 'serve --bg --tcp 443 tcp://127.0.0.1:8446' "$PB/ts.log" && ok "tailnet-only: tailscale serve still hands TCP 443 to the entry point" || bad "tailnet-only serve" "$(cat "$PB/ts.log")"
case "$OUT" in *"redirect URI on the app: https://mac-1.tailnet.example/signin-microsoft"*"publish ca"*) ok "tailnet-only: says the redirect URI for the tailnet name and how a member trusts the CA" ;; *) bad "tailnet-only guidance" "$OUT" ;; esac
case "$(pb "$CLI" publish status 2>&1)" in *"PUBLISHED — https://mac-1.tailnet.example, sign-in: Microsoft (tenant t-1)"*) ok "publish status names the tailnet name" ;; *) bad "tailnet-only status" "$(pb "$CLI" publish status 2>&1)" ;; esac
OUT="$(printf 's3cret-value\n' | pb env FAKE_TS_JSON="$TS_JSON" "$CLI" publish on --tailnet-only --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q '^    - "mac-1.tailnet.example"$' "$LAYER" && ok "--tailnet-only says the default explicitly" || bad "--tailnet-only" "rc=$RC: $OUT"
# Both names: --host ADDS the public name beside the tailnet name — one Caddy site for both, one ingress list.
OUT="$(printf 's3cret-value\n' | pb env FAKE_TS_JSON="$TS_JSON" "$CLI" publish on --host mac-1.example.com --sign-in microsoft --tenant t-1 --client-id c-1 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(awk '/^  additionalHosts:/{on=1;next} on&&/^    - /{print;next} on{exit}' "$LAYER" | sed 's/^ *- *//; s/"//g' | paste -sd, -)" = "mac-1.tailnet.example,mac-1.example.com" ] \
  && ok "public + tailnet: the ingress lists both names" || bad "both names: hosts" "rc=$RC $(grep -A4 additionalHosts "$LAYER")"
CF="$(sed -n '/Caddyfile: |/,/^---/p' "$E")"
[ "$(printf '%s\n' "$CF" | grep -c '^    https://.*:8443 {$')" = 2 ] && [ "$(printf '%s\n' "$CF" | grep -c 'header_up X-MeshWeaver-Provenance tailnet')" = 2 ] \
  && printf '%s\n' "$CF" | grep -A6 '^    https://mac-1.tailnet.example:8443 {$' | grep -q 'tls_server_name mac-1.tailnet.example$' \
  && printf '%s\n' "$CF" | grep -A6 '^    https://mac-1.example.com:8443 {$' | grep -q 'tls_server_name mac-1.example.com$' \
  && ! printf '%s\n' "$CF" | grep -q '__HOST\|site:' && grep -q 'caddyfile-hosts: "mac-1.tailnet.example mac-1.example.com"' "$E" \
  && ok "public + tailnet: one marked Caddy site per name (no unmarked site), each with its own upstream SNI" || bad "two-name Caddyfile" "$CF"
case "$OUT" in *"https://mac-1.tailnet.example/signin-microsoft"*"https://mac-1.example.com/signin-microsoft"*) ok "public + tailnet: a redirect URI for each name" ;; *) bad "both redirect URIs" "$OUT" ;; esac
# The CA lives on a volume (a restart keeps the root a member trusted) and `publish off` keeps it.
grep -q 'strategy: { type: Recreate, rollingUpdate: null }' "$HERE/../share/network-entry.yaml" && ok "Recreate clears the server-defaulted rollingUpdate (an earlier entry point upgrades)" || bad "Recreate strategy" "$(grep -n strategy "$HERE/../share/network-entry.yaml")"
grep -q 'name: XDG_DATA_HOME, value: /data' "$HERE/../share/network-entry.yaml" && grep -q 'claimName: memex-network-entry-data' "$HERE/../share/network-entry.yaml" \
  && ok "the entry point's CA lives on its data volume, not in /tmp" || bad "CA volume" "$(grep -n 'XDG_DATA_HOME\|claimName' "$HERE/../share/network-entry.yaml")"
# publish ca: the root certificate out of the entry point, PEM only on stdout; refuses anything else.
cat > "$PB/stubs/kubectl" <<'STUB'
#!/bin/bash
echo "$@" >> "${KLOG:-/dev/null}"
case "$*" in *"--context colima -n memex exec deploy/memex-network-entry -- cat /data/caddy/pki/authorities/local/root.crt"*) printf '%s' "${FAKE_CA:-}" ;; esac
exit 0
STUB
chmod +x "$PB/stubs/kubectl"
PEM=$'-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----'
[ "$(pb env FAKE_CA="$PEM" "$CLI" publish ca 2>/dev/null)" = "$PEM" ] && ok "publish ca prints the LOCAL cluster's (context colima) entry-point root certificate (PEM only, on stdout)" || bad "publish ca" "$(pb env FAKE_CA="$PEM" "$CLI" publish ca 2>&1)"
OUT="$(pb env FAKE_CA="" "$CLI" publish ca 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "publish ca refuses a missing CA" "exited 0" ;; *"no root certificate"*) ok "publish ca refuses when the entry point has no CA (and says where it looked)" ;; *) bad "publish ca missing" "$OUT" ;; esac
: > "$PB/klog"
pb env KLOG="$PB/klog" "$CLI" publish off >/dev/null 2>&1
grep -q 'delete deployment/memex-network-entry service/memex-network-entry configmap/memex-network-entry' "$PB/klog" && ! grep -q 'pvc\|-f ' "$PB/klog" \
  && ok "publish off deletes the entry point by name and keeps its CA volume" || bad "publish off keeps the CA" "$(cat "$PB/klog")"
rm -f "$PB/stubs/kubectl"
[ ! -f "$LAYER" ] && ok "publish off removes the layer" || bad "publish off" "layer still there"
grep -q -- 'serve --tcp 443 off' "$PB/ts.log" && ok "publish off stops the tailscale serve" || bad "publish off serve" "$(cat "$PB/ts.log")"
[ "$(pfaddr)" = "--address 0.0.0.0,:: 80:80 443:443 8443:443" ] && ok "not published: the front door binds every interface, all three mappings (unchanged)" || bad "unpublished front door" "$(pfaddr)"
rm -rf "$PB"

echo "── cert: a trusted certificate for the private-network name, per name in the entry point ──"
CT="$(mktemp -d)"; mkdir -p "$CT/home"
ct() { env PATH="$STUBS:$PATH" HOME="$CT/home" MEMEX_LOCAL_HOME="$CT/home/.memex-local" "$@"; }
CFG=(--domain studio-2.net.example.test --email ops@example.test --client-id cid-1 --tenant ten-1 --subscription sub-1 --resource-group dns --zone net.example.test)
OUT="$(printf 'dns-s3cret\n' | ct "$CLI" cert config "${CFG[@]}" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "cert config writes the configuration" || bad "cert config" "rc=$RC: $OUT"
case "$OUT" in *dns-s3cret*) bad "cert config never prints the secret" "$OUT" ;; *) ok "cert config never prints the secret" ;; esac
[ "$(ls -l "$CT/home/.memex-local/certs/dns01.secret" | cut -c1-10)" = "-rw-------" ] && [ "$(cat "$CT/home/.memex-local/certs/dns01.secret")" = "dns-s3cret" ] \
  && ok "the DNS identity's secret is kept 0600 apart from the configuration" || bad "secret file" "$(ls -l "$CT/home/.memex-local/certs/")"
! grep -q dns-s3cret "$CT/home/.memex-local/certs/dns01.env" && grep -q '^AZURE_ZONE_NAME=net.example.test$' "$CT/home/.memex-local/certs/dns01.env" \
  && ok "the configuration names the zone and identity, nothing secret" || bad "dns01.env" "$(cat "$CT/home/.memex-local/certs/dns01.env")"
OUT="$(printf 'x\n' | ct "$CLI" cert config --domain studio-2.example.test --email e --client-id c --tenant t --subscription s --resource-group r --zone net.example.test 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a domain outside the zone is refused" "exited 0" ;; *"is not inside the zone"*) ok "a domain outside the zone the identity may write is refused" ;; *) bad "zone refusal" "$OUT" ;; esac
LA="$(ct env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; cert_lego_args' "$CLI" | tr '\n' ' ')"
case "$LA" in "run --accept-tos --email ops@example.test --dns azuredns --domains studio-2.net.example.test --key-type EC256 --renew-days 30 --path $CT/home/.memex-local/certs/lego ") ok "lego v5: one 'run' obtains or renews (within 30 days), DNS-01 in Azure DNS, EC256" ;; *) bad "lego args" "$LA" ;; esac
# The entry point serves the trusted certificate for a name that has one, and its local CA for the others.
mkdir -p "$CT/home/.memex-local/certs/lego/certificates"
printf 'CERT\n' > "$CT/home/.memex-local/certs/lego/certificates/studio-2.net.example.test.crt"; printf 'KEY\n' > "$CT/home/.memex-local/certs/lego/certificates/studio-2.net.example.test.key"
R="$(ct env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; render_network_entry "$1" studio-2.net.example.test mac-1.example.com' "$CLI" "$HERE/../share/network-entry.yaml")"
grep -q 'tls /certs/studio-2.net.example.test.crt /certs/studio-2.net.example.test.key' <<<"$R" && ok "a name with a trusted certificate is served with it" || bad "trusted cert site" "$(grep -n 'tls ' <<<"$R")"
[ "$(grep -c '^[[:space:]]*tls internal$' <<<"$R")" = 1 ] && ok "a name without one keeps the entry point's local CA" || bad "local CA site" "$(grep -n 'tls ' <<<"$R")"
grep -q 'secretName: memex-network-entry-certs, optional: true' <<<"$R" && grep -q 'memex-local/certs-digest: "[0-9a-f]\{16\}"' <<<"$R" \
  && ok "the certificates mount optionally, and a renewal changes the pod's digest (restart onto it)" || bad "certs mount/digest" "$(grep -n 'certs' <<<"$R")"
! grep -q '__TLS__\|__CERTS_DIGEST__' <<<"$R" && ok "no placeholder is left in the rendered entry point" || bad "placeholders left" "$(grep -n '__' <<<"$R")"
R0="$(ct env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; render_network_entry "$1" other.example.com' "$CLI" "$HERE/../share/network-entry.yaml")"
grep -q 'memex-local/certs-digest: "none"' <<<"$R0" && grep -q 'tls internal' <<<"$R0" && ok "with no certificate at all, the entry point is unchanged (local CA)" || bad "no-cert render" "$(grep -n 'tls \|digest' <<<"$R0")"
case "$(ct "$CLI" cert status 2>&1)" in *"studio-2.net.example.test"*) ok "cert status names the configured domain" ;; *) bad "cert status" "$(ct "$CLI" cert status 2>&1)" ;; esac
rm -rf "$CT"

echo "── internal on: the fleet default — the private-network name, its certificate, sign-in, over the network only ──"
IN="$(mktemp -d)"; mkdir -p "$IN/stubs" "$IN/home"
cat > "$IN/stubs/tailscale" <<STUB
#!/bin/bash
echo "\$@" >> "$IN/ts.log"
case "\$*" in *"status --json"*) printf '%s' '{"BackendState":"Running","Self":{"DNSName":"studio-2.net.example.test."}}' ;; esac
exit 0
STUB
chmod +x "$IN/stubs/tailscale"
cat > "$IN/stubs/kubectl" <<STUB
#!/bin/bash
echo "\$@" >> "$IN/k.log"
case "\$*" in
  *"configmap memex-portal-config"*"Microsoft__ClientId"*) printf '%s' "\${FAKE_CM_ID:-}" ;;
  *"configmap memex-portal-config"*"EnableDevLogin"*) printf '%s' "\${FAKE_CM_DEV:-}" ;;
  *"configmap memex-portal-config"*"InvitationOnly"*) printf '%s' "\${FAKE_CM_INV-true}" ;;
  *"rollout status"*) exit "\${FAKE_ROLLOUT_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$IN/stubs/kubectl"
inn() { env PATH="$IN/stubs:$STUBS:$PATH" HOME="$IN/home" MEMEX_LOCAL_HOME="$IN/home/.memex-local" "$@"; }
IL="$IN/home/.memex-local/internal.yaml"
OUT="$(printf '' | inn "$CLI" internal on --tenant t-1 --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "internal on refuses an empty secret" "exited 0" ;; *"empty or too short"*) ok "internal on refuses an EMPTY secret (a failed 'az … |' pipes nothing) and writes nothing" ;; *) bad "empty secret refusal" "$OUT" ;; esac
[ ! -f "$IL" ] && ok "a refused internal on writes no layer" || bad "no layer on refusal" "$(cat "$IL")"
OUT="$(printf 's3cret\n' | inn "$CLI" internal on --tenant t-1 --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a too-short secret is refused" "exited 0" ;; *"too short"*) ok "a too-short secret is refused" ;; *) bad "short secret" "$OUT" ;; esac
OUT="$(printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn "$CLI" internal on --tenant common --client-id c-1 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "a multi-directory tenant is refused" "exited 0" ;; *"a named directory"*) ok "a multi-directory tenant is refused" ;; *) bad "tenant refusal" "$OUT" ;; esac
OUT="$(printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn "$CLI" internal on --tenant t-1 --client-id c-1 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "internal on writes the layer" || bad "internal on" "rc=$RC: $OUT"
case "$OUT" in *abcdefghijklmnopqrstuvwxyz0123*) bad "internal on never prints the secret" "$OUT" ;; *) ok "internal on never prints the secret" ;; esac
grep -q '^#Host: studio-2.net.example.test$' "$IL" && grep -q 'Authentication__Microsoft__ClientId: "c-1"' "$IL" && grep -q 'Authentication__Microsoft__TenantId: "t-1"' "$IL" \
  && grep -q 'Features__Onboarding__InvitationOnly: "true"' "$IL" && [ "$(ls -l "$IL" | cut -c1-10)" = "-rw-------" ] \
  && ok "the layer: the private-network name (read from tailscale), Microsoft sign-in, invitation-only, 0600" || bad "internal layer" "$(sed 's/ClientSecret: .*/ClientSecret: <redacted>/' "$IL")"
grep -q 'Authentication__EnableDevLogin: "false"' "$IL" && ok "internal only turns the passwordless development sign-in OFF explicitly" || bad "dev login off" "$(grep -c DevLogin "$IL")"
[ -s "$IN/k.log" ] && ! grep -v -- '^--context colima ' "$IN/k.log" | grep -q . \
  && ok "every kubectl call of internal on is pinned to the LOCAL cluster (--context colima): a private key never lands in another context" || bad "kubectl context" "$(cat "$IN/k.log")"
! grep -q -- 'serve --bg' "$IN/ts.log" && case "$OUT" in *"NOT opened yet"*) true ;; *) false ;; esac \
  && ok "the private network is NOT opened while the running portal lacks the sign-in (no exposure before update)" || bad "serve before sign-in" "$(cat "$IN/ts.log")"
printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn env FAKE_CM_ID=c-1 FAKE_CM_DEV=true "$CLI" internal on --tenant t-1 --client-id c-1 >/dev/null 2>&1
! grep -q -- 'serve --bg' "$IN/ts.log" && ok "nor while the running portal still has the development sign-in on" || bad "serve with dev login" "$(cat "$IN/ts.log")"
printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn env FAKE_CM_ID=c-1 FAKE_CM_DEV=false FAKE_CM_INV=false "$CLI" internal on --tenant t-1 --client-id c-1 >/dev/null 2>&1
! grep -q -- 'serve --bg' "$IN/ts.log" && ok "nor while the running portal is not invitation-only" || bad "serve without invitation-only" "$(cat "$IN/ts.log")"
printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn env FAKE_CM_ID=c-1 FAKE_CM_DEV=false FAKE_ROLLOUT_RC=1 "$CLI" internal on --tenant t-1 --client-id c-1 >/dev/null 2>&1
! grep -q -- 'serve --bg' "$IN/ts.log" && ok "nor before the portal's rollout has completed (the configmap changes before the pods)" || bad "serve before rollout" "$(cat "$IN/ts.log")"
printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn env FAKE_CM_ID=c-1 FAKE_CM_DEV=false "$CLI" internal on --tenant t-1 --client-id c-1 >/dev/null 2>&1
grep -q -- 'serve --bg --tcp 443 tcp://127.0.0.1:8443' "$IN/ts.log" && ok "once the portal carries the sign-in, tailscale serve forwards TCP 443 to the loopback front door (TLS passthrough)" || bad "tailscale serve" "$(cat "$IN/ts.log")"
grep -q 'internal_args=(--set-string "config.memex_portal.Authentication__EnableDevLogin=false"' "$CLI" && grep -q -- '--set-string "config.memex_portal.Features__Onboarding__InvitationOnly=true")' "$CLI" && grep -q '    -f "$OVERLAY" \\$' "$CLI" \
  && awk '/-f "\$OVERLAY" \\$/{o=NR} /internal_args\[@\]\+/{i=NR} END{exit !(o && i==o+1)}' "$CLI" \
  && ok "helm: dev sign-in forced off and invitation-only forced on AFTER the overlay (an overlay cannot undo either)" || bad "dev login after overlay" "order"
case "$OUT" in *"https://studio-2.net.example.test/signin-microsoft"*"/auth/callback/Microsoft"*"/auth/ea/callback"*) ok "internal on names the three redirect URIs to register" ;; *) bad "redirect URIs" "$OUT" ;; esac
grep -q 'mode_args+=(-f "$INTERNAL_FILE")' "$CLI" && ok "helm_deploy layers the internal-only file" || bad "helm layer" "missing"
M="$(inn env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; internal_ingress_manifest studio-2.net.example.test "nginx.ingress.kubernetes.io/proxy-body-size: \"50m\""' "$CLI")"
grep -q 'name: memex-portal-net$' <<<"$M" && grep -q 'secretName: memex-portal-net-tls' <<<"$M" && grep -q 'host: "studio-2.net.example.test"' <<<"$M" \
  && grep -q 'service: { name: memex-portal-service, port: { number: 8080 } }' <<<"$M" && grep -q '    nginx.ingress.kubernetes.io/proxy-body-size: "50m"' <<<"$M" \
  && ok "a SEPARATE Ingress for the name: its own TLS Secret, the portal's annotations, the portal service" || bad "internal ingress manifest" "$M"

echo "── internal public-host: a public name through the ingress bridge (Memex Deployments/Network, 'A Mac at a public name') ──"
OUT="$(inn "$CLI" internal public-host add moench.example.com 2>&1)"; RC=$?
[ "$RC" = 0 ] && awk '$1 == "#Host:" { h = NR } $1 == "#PublicHost:" && $2 == "moench.example.com" { p = NR } END { exit !(h && p == h + 1) }' "$IL" \
  && [ "$(ls -l "$IL" | cut -c1-10)" = "-rw-------" ] \
  && ok "public-host add records the name in the layer (#PublicHost, right after #Host), still 0600" || bad "public-host add" "rc=$RC: $OUT / $(grep '^#' "$IL")"
case "$OUT" in *"https://moench.example.com/signin-microsoft"*"https://moench.example.com/auth/ea/callback"*) ok "public-host add names the public redirect URIs to register on the Mac's own app" ;; *) bad "public redirect URIs" "$OUT" ;; esac
grep -q 'Authentication__Microsoft__ClientId: "c-1"' "$IL" && grep -q 'Authentication__Microsoft__ClientSecret: "abcdefghijklmnopqrstuvwxyz0123"' "$IL" \
  && ok "public-host add leaves the sign-in (and its secret) untouched" || bad "layer kept" "$(grep -c Authentication "$IL")"
inn "$CLI" internal public-host add moench.example.com >/dev/null 2>&1
[ "$(grep -c '^#PublicHost: moench.example.com$' "$IL")" = 1 ] && ok "adding the same name twice keeps one line" || bad "public-host idempotent" "$(grep '^#PublicHost' "$IL")"
for badname in Moench.example.com moench studio-2.net.example.test x.localhost x.internal 'a b.example.com' 'moench.example.com;id' -moench.example.com moench-.example.com; do
  OUT="$(inn "$CLI" internal public-host add "$badname" 2>&1)" && bad "public-host refuses '$badname'" "exited 0" || case "$OUT" in *"not a public DNS name"*) ok "public-host refuses '$badname'" ;; *) bad "public-host refusal '$badname'" "$OUT" ;; esac
done
M="$(inn env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; internal_ingress_manifest studio-2.net.example.test "" nginx "moench.example.com"' "$CLI")"
grep -q 'host: "studio-2.net.example.test"' <<<"$M" && grep -q 'host: "moench.example.com"' <<<"$M" && grep -q 'hosts: \["studio-2.net.example.test"\]' <<<"$M" \
  && [ "$(grep -c 'service: { name: memex-portal-service, port: { number: 8080 } }' <<<"$M")" = 2 ] \
  && ok "the internal Ingress carries a rule per public name (same backend), its TLS only for the private name" || bad "ingress with public host" "$M"
printf 'abcdefghijklmnopqrstuvwxyz0123\n' | inn "$CLI" internal on --tenant t-1 --client-id c-2 >/dev/null 2>&1
grep -q '^#PublicHost: moench.example.com$' "$IL" && grep -q 'Authentication__Microsoft__ClientId: "c-2"' "$IL" \
  && ok "a re-run of internal on (a rotated secret, the sign-in hand-over) keeps the public names" || bad "internal on keeps public names" "$(grep '^#\|ClientId' "$IL")"
OUT="$(inn "$CLI" internal public-host list 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"public name: https://moench.example.com"*) ok "public-host list names it, and exits 0" ;; *) bad "public-host list" "rc=$RC: $OUT" ;; esac
inn "$CLI" internal public-host remove moench.example.com >/dev/null 2>&1
! grep -q '^#PublicHost:' "$IL" && grep -q '^#Host: studio-2.net.example.test$' "$IL" && ok "public-host remove drops it and keeps the private name" || bad "public-host remove" "$(grep '^#' "$IL")"
# The front door binds loopback only while internal-only (the network reaches it through tailscale serve).
PFI="$HERE/../share/port-forward.sh"
pfi=$(env MEMEX_LOCAL_HOME="$IN/home/.memex-local" MEMEX_HEADLESS=1 MEMEX_PORT=8443 bash -c '
  colima() { return 0; }; kubectl() { case "$*" in *port-forward*) printf "%s\n" "$*" ;; *) return 0 ;; esac; }; export -f colima kubectl
  sed "s#^\( *\)exec kubectl#\1kubectl#; s#^exec kubectl#kubectl#" "$1" | bash 2>/dev/null | grep port-forward | head -n 1' _ "$PFI" 2>/dev/null | grep -o -- '--address .*')
[ "$pfi" = "--address 127.0.0.1,::1 8443:443" ] && ok "internal only: the front door binds loopback only" || bad "internal front door" "$pfi"
inn "$CLI" internal off >/dev/null 2>&1
[ ! -f "$IL" ] && grep -q -- 'serve --tcp 443 off' "$IN/ts.log" && ok "internal off removes the layer and the tailscale serve" || bad "internal off" "$(cat "$IN/ts.log")"
rm -rf "$IN"

echo "── buildhost: build runners sized from the host, KEDA, no helm by hand ──"
lib() { env MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c 'set -euo pipefail; . "$0"; shift; "$@"' "$CLI" _ "$@"; }
P="$(lib buildhost_plan 18 128 8 16 0)"
[ "$P" = "$(printf 'vm_cpu=16\nvm_mem=104\nrunners_min=1\nrunners_max=4\nrunner_cpu=4\nrunner_cpu_request=3500m\nrunner_mem_request=20\nrunner_mem_limit=24\nstage_slots=4\nstage_total=16')" ] \
  && ok "an 18-core / 128 GiB Mac: build VM 16 CPU / 104 GiB, runners 1…4 × 4 CPU (request 3.5: system pods fit), 20–24 GiB, 4 stage slots = 16 stage containers" || bad "plan 18/128" "$P"
P="$(lib buildhost_plan 18 128 8 16 23)"
grep -q '^vm_mem=81$' <<<"$P" && grep -q '^runner_mem_limit=19$' <<<"$P" && grep -q '^runner_mem_request=15$' <<<"$P" \
  && ok "the largest local model's memory is kept out of the build VM (23 GiB model → 81 GiB VM, 19 GiB runners)" || bad "plan with model" "$P"
P="$(lib buildhost_plan 12 36 4 8 0)"
grep -q '^runners_max=2$' <<<"$P" && grep -q '^runner_mem_limit=8$' <<<"$P" && ok "a smaller Mac gets fewer runners (12 cores → 2), never an over-committed one" || bad "plan small" "$P"
P="$(lib buildhost_plan 5 64 4 8 0 2>&1)" && bad "a 5-core host is refused" "$P" || { grep -q 'at least 6' <<<"$P" && ok "a host without room for one runner is refused, with the reason" || bad "few cores reason" "$P"; }
P="$(lib buildhost_plan 18 32 8 16 0 2>&1)" && bad "a memory-starved host is refused" "$P" || { grep -q 'one runner needs 12 GiB' <<<"$P" && grep -q '^kind=memory$' <<<"$P" && ok "a host without memory for ONE runner is refused, with the arithmetic and kind=memory" || bad "low memory reason" "$P"; }
# THE MAC MINI (2026-11-15: wildberg, 18 cores / 64 GiB, portal VM 16, a 23 GiB token model): 4 runners by CPU, 1 by
# memory — planned as ONE runner with the VM's 16 CPU, never refused.
P="$(lib buildhost_plan 18 64 8 16 23)"
grep -q '^vm_mem=17$' <<<"$P" && grep -q '^runners_max=1$' <<<"$P" && grep -q '^runner_cpu=16$' <<<"$P" && grep -q '^stage_slots=6$' <<<"$P" && grep -q '^stage_total=6$' <<<"$P" \
  && grep -q '^runner_mem_limit=13$' <<<"$P" && grep -q '^runner_cpu_request=15500m$' <<<"$P" && grep -q '^limited_by=memory$' <<<"$P" \
  && ok "a 64 GiB Mac mini with a 23 GiB token model gets ONE runner (16 CPU / 13 GiB; 6 stage slots — 2 GiB each, the runner's own floor), limited_by=memory — not a refusal" || bad "plan mini" "$P"
P="$(lib buildhost_plan 18 64 8 16 18)"
grep -q '^runners_max=2$' <<<"$P" && grep -q '^runner_cpu=8$' <<<"$P" && grep -q '^runner_mem_limit=9$' <<<"$P" && grep -q '^stage_slots=4$' <<<"$P" \
  && ok "…and with an 18 GiB token model TWO runners of 8 CPU / 9 GiB (each at least 8 GiB), 4 stage slots each (9 GiB / 2)" || bad "plan mini 18" "$P"
P="$(lib buildhost_plan 18 64 8 16 30 2>&1)" && bad "a mini with a 30 GiB model planned a runner" "$P" \
  || { grep -q '^kind=memory$' <<<"$P" && ok "…and only when not even one runner fits is it refused (kind=memory)" || bad "plan mini refuse" "$P"; }
grep -q 'offer a smaller token model' <<<"$(lib buildhost_plan_remedy memory)" && ! grep -q 'free disk' <<<"$(lib buildhost_plan_remedy memory)" && grep -q 'free disk' <<<"$(lib buildhost_plan_remedy disk)" \
  && ok "a MEMORY refusal names memory remedies (a smaller token model), never 'free disk'; a disk refusal names disk" || bad "remedy by kind" "$(lib buildhost_plan_remedy memory)"
P="$(env MEMEX_BUILD_MIN_WARM=9 MEMEX_LOCAL_LIB=1 bash -c '. "$0"; buildhost_plan 18 128 8 16 0' "$CLI")"
grep -q '^runners_min=4$' <<<"$P" && ok "the warm floor never exceeds the ceiling" || bad "min clamp" "$P"
echo "── buildhost: the owner's caps vm-cpus / max-runners, and the fleet default (2026-11-15) ──"
P="$(env MEMEX_BUILD_VM_CPUS=8 MEMEX_BUILD_MAX_RUNNERS=2 MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 64 8 16 23 200' "$CLI")"
grep -q '^vm_cpu=8$' <<<"$P" && grep -q '^runners_max=1$' <<<"$P" && grep -q '^runner_cpu=8$' <<<"$P" && grep -q '^runner_cpu_request=7500m$' <<<"$P" \
  && ok "the first Mac mini capped at 8 CPU / 2 runners: VM 8 CPU, memory leaves 1 runner, which takes the 8 cores" || bad "plan mini capped" "$P"
P="$(env MEMEX_BUILD_VM_CPUS=8 MEMEX_BUILD_MAX_RUNNERS=2 MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 64 8 16 0 200' "$CLI")"
grep -q '^vm_cpu=8$' <<<"$P" && grep -q '^runners_max=2$' <<<"$P" && grep -q '^runner_cpu=4$' <<<"$P" \
  && ok "the same caps with memory for more: 8 CPU, 2 runners × 4" || bad "plan mini capped roomy" "$P"
P="$(env MEMEX_BUILD_MAX_RUNNERS=2 MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 128 8 16 0' "$CLI")"
grep -q '^vm_cpu=16$' <<<"$P" && grep -q '^runners_max=2$' <<<"$P" && grep -q '^runner_cpu=4$' <<<"$P" && grep -q '^limited_by=settings$' <<<"$P" \
  && ok "max-runners alone caps the runners (limited_by=settings), not the VM" || bad "plan max runners" "$P"
P="$(env MEMEX_BUILD_VM_CPUS=64 MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 128 8 16 0' "$CLI")"
grep -q '^vm_cpu=16$' <<<"$P" && grep -q '^runners_max=4$' <<<"$P" && ok "a cap above the plan never RAISES it (cores − 2 stays the ceiling)" || bad "plan cap above" "$P"
P="$(env MEMEX_BUILD_VM_CPUS=abc MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 128 8 16 0' "$CLI")"
grep -q '^vm_cpu=16$' <<<"$P" && ok "a cap that is not a whole number is ignored (auto)" || bad "plan cap garbage" "$P"
CS="$(mktemp -d)"
csrc() { env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$CS" MEMEX_HOST_MODEL="${CS_MODEL:-Mac mini}" PATH="$STUBS:$PATH" "$@" bash -c '. "$0"; managed_pref() { [ "$1" = BuildVmCpusMacMini ] && printf 8; return 0; }; buildhost_cap_source vm-cpus' "$CLI"; }
case "$(csrc)" in "8"$'\t'"fleet default (com.memex.local BuildVmCpusMacMini)") ok "a Mac mini with no owner setting takes the minis' fleet default (BuildVmCpusMacMini)" ;; *) bad "cap fleet default" "$(csrc)" ;; esac
case "$(CS_MODEL='Mac Studio' csrc)" in "auto"$'\t'"auto") ok "…and a Mac Studio under the SAME profile keeps auto (no MacStudio key)" ;; *) bad "cap studio auto" "$(CS_MODEL='Mac Studio' csrc)" ;; esac
env MEMEX_LOCAL_HOME="$CS" PATH="$STUBS:$PATH" "$CLI" buildhost set vm-cpus 6 >/dev/null 2>&1
case "$(csrc)" in "6"$'\t'"owner setting"*) ok "'buildhost set vm-cpus 6' is the OWNER's setting and wins over the fleet default" ;; *) bad "cap owner wins" "$(csrc) / $(cat "$CS/buildhost-settings" 2>&1)" ;; esac
env MEMEX_LOCAL_HOME="$CS" PATH="$STUBS:$PATH" "$CLI" buildhost set vm-cpus auto >/dev/null 2>&1
case "$(csrc)" in "auto"$'\t'"owner setting"*) ok "an owner's explicit 'auto' wins over the fleet default too (the owner can lift a fleet cap)" ;; *) bad "cap owner auto" "$(csrc)" ;; esac
case "$(csrc MEMEX_BUILD_VM_CPUS=10)" in "10"$'\t'"environment") ok "the environment wins over both (a one-off run)" ;; *) bad "cap env" "$(csrc MEMEX_BUILD_VM_CPUS=10)" ;; esac
OUT="$(env MEMEX_LOCAL_HOME="$CS" PATH="$STUBS:$PATH" "$CLI" buildhost set vm-cpus 2 2>&1)" && bad "vm-cpus 2 was accepted" "$OUT" || ok "'buildhost set vm-cpus' below one runner's CPU is refused"
OUT="$(env MEMEX_LOCAL_HOME="$CS" PATH="$STUBS:$PATH" "$CLI" buildhost set max-runners lots 2>&1)" && bad "max-runners lots was accepted" "$OUT" || ok "'buildhost set' refuses a value that is not a number or auto"
for bad in 2 123; do
  P="$(env MEMEX_BUILD_VM_CPUS=$bad MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_plan 18 128 8 16 0' "$CLI")"
  grep -q '^vm_cpu=16$' <<<"$P" && ok "a vm-cpus cap of $bad (below one runner, or above 99) is ignored — the same range 'settings' and 'set' use, never a misattributed 'host has too few cores'" || bad "cap $bad" "$P"
done
OUT="$(env MEMEX_LOCAL_HOME="$CS" MEMEX_BUILD_VM_CPUS=123 PATH="$STUBS:$PATH" "$CLI" buildhost settings 2>&1)"
case "$OUT" in *"vm-cpus: 123"*"ignored (auto)"*) ok "'buildhost settings' says a value outside the range is ignored — and it is" ;; *) bad "settings ignored" "$OUT" ;; esac
OUT="$(env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$CS" MEMEX_HOST_CORES=18 PATH="$STUBS:$PATH" bash -c '. "$0"; buildhost_cap_source vm-cpus | awk -F"\t" "{ print \$1 \" — \" \$2 }"' "$CLI")"
case "$OUT" in "auto — owner setting ("*) true ;; *) false ;; esac && ok "the plan's settings line splits on the TAB (no BSD-sed \\t that eats every 't')" || bad "settings line" "$OUT"
! grep -q "sed 's/\\\\t/" "$CLI" && ok "no sed 's/\\t/…' in memex-local (BSD sed reads it as the letter t)" || bad "bsd sed tab" "$(grep -n "sed 's/\\\\t/" "$CLI")"
rm -rf "$CS"
# THE MODEL RESERVE (2026-11-15): the largest model this Mac ANSWERS with — the offered token models (idle-only ones not
# reserved) and its own chat model — never a pulled model nobody serves.
MR="$(mktemp -d)"
mr() { env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$MR" MEMEX_OLLAMA_MODEL="${MR_OWN:-qwen2.5:0.5b}" PATH="$STUBS:$PATH" bash -c '. "$0"; ollama() { printf "%s\n" "NAME ID SIZE MODIFIED" "qwen3.6:latest abc 23.4 GB 2 days ago" "qwen3.8:27b-mlx ghi 17.2 GB 1 day ago" "qwen2.5:0.5b def 397 MB 3 days ago"; }; '"$1" "$CLI"; }
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Tokens__Enabled: "true"\n    Hosting__BackLease__Accept__Tokens__Models__0: "qwen3.8:27b-mlx"\n    Hosting__BackLease__Accept__Tokens__Models__1: "qwen3.6"\n' > "$MR/backlease.yaml"
[ "$(mr largest_model_gib)" = 24 ] && ok "the reserve is the largest OFFERED token model, sized from 'ollama list' and rounded UP (qwen3.6 23.4 GB → 24)" || bad "reserve offered" "$(mr largest_model_gib)"
printf '    Hosting__BackLease__Accept__Tokens__IdleOnlyModels__0: "qwen3.6"\n' >> "$MR/backlease.yaml"
[ "$(mr largest_model_gib)" = 18 ] && ok "an IDLE-ONLY model is not reserved (it runs only while the build VM is stopped): qwen3.8:27b-mlx → 18" || bad "reserve idle-only" "$(mr largest_model_gib)"
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Tokens__Enabled: "false"\n    Hosting__BackLease__Accept__Tokens__Models__0: "qwen3.6"\n' > "$MR/backlease.yaml"
[ "$(mr largest_model_gib)" = 1 ] && ok "tokens OFF: only this Mac's own chat model is reserved — a pulled 23 GB model nobody serves reserves nothing" || bad "reserve tokens off" "$(mr largest_model_gib)"
[ "$(MR_OWN=qwen3.8:27b-mlx mr largest_model_gib)" = 18 ] && ok "…and the Mac's own chat model counts whatever the token answer (qwen3.8:27b-mlx → 18)" || bad "reserve own model" "$(MR_OWN=qwen3.8:27b-mlx mr largest_model_gib)"
[ "$(MR_OWN=none mr largest_model_gib)" = 0 ] && ok "…and with no chat model and no tokens nothing is reserved" || bad "reserve none" "$(MR_OWN=none mr largest_model_gib)"
rm -rf "$MR"
# apply against recording stubs: a missing VM is created at the plan; an installed release is sized; never the portal's context.
BH="$(mktemp -d)"; mkdir -p "$BH/stubs"
# launchctl, taskpolicy and lsof are stubbed too: apply loads the priority governor, and a test on a developer's
# Mac must never load a real launchd agent or touch a real VM's policy.
for t in launchctl taskpolicy lsof; do printf '#!/bin/bash\necho "%s $*" >> "%s/log"\nexit 0\n' "$t" "$BH" > "$BH/stubs/$t"; done
for t in colima helm kubectl; do cat > "$BH/stubs/$t" <<STUB
#!/bin/bash
# Version probes (the toolchain resolver's floor check) are answered at the manifest's version; nothing reaches a real binary.
case "\$*" in *version*) case "$t" in colima) echo "colima version 0.10.3" ;; kubectl) echo "Client Version: v1.37.1" ;; helm) echo "v4.3.1+gabc" ;; esac; exit 0 ;; esac
echo "$t \$*" >> "$BH/log"
case "$t \$*" in
  "colima list"*) printf '%s' "\${FAKE_COLIMA_LIST:-}" ;;
  "colima ssh"*"NRestarts"*) n=\$(cat "$BH/nr" 2>/dev/null || echo 0); echo \$n; [ -n "\${FAKE_NR_GROWS:-}" ] && echo \$((n+1)) > "$BH/nr"; true ;;
  "kubectl --context colima-build get --raw /readyz"*) echo ok ;;
  "helm "*" status build-host-mac"*) exit "\${FAKE_RELEASE_RC:-1}" ;;
esac
exit 0
STUB
done; chmod +x "$BH/stubs/"*
# PATH holds the stubs and the system directories ONLY (no Homebrew), and MEMEX_PREFIX names an empty
# prefix: the resolver can find no real colima, helm or kubectl — a test must never start a VM.
mkdir -p "$BH/prefix"
bh() { env PATH="$BH/stubs:$STUBS:/usr/bin:/bin:/usr/sbin:/sbin" MEMEX_PREFIX="$BH/prefix" HOME="$BH" MEMEX_LOCAL_HOME="$BH/.memex-local" MEMEX_NET_NO_MEASURE=1 MEMEX_K3S_STABLE_S=0 MEMEX_K3S_POLL_S=0 MEMEX_K3S_HEALTH_S=2 MEMEX_BUILD_DISK_MAX_GIB=300 MEMEX_HOST_DISK_FREE_GIB="${BH_FREE:-400}" MEMEX_HOST_CORES=18 MEMEX_HOST_MEM_GIB=128 MEMEX_MODEL_GIB=0 MEMEX_COLIMA_CPU=8 MEMEX_COLIMA_MEM=16 MEMEX_CHART_DIR="$HERE/../../helm" "$@"; }
OUT="$(bh "$CLI" buildhost apply 2>&1)"
grep -q 'colima start -p build --cpu 16 --memory 104 --disk 300 --runtime containerd --kubernetes' "$BH/log" && grep -q 'kubectl --context colima-build get crd scaledobjects.keda.sh' "$BH/log" \
  && case "$OUT" in *"buildhost attach"*) true ;; *) false ;; esac \
  && grep -q 'mac: {minReplicas: 1, maxReplicas: 4}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" \
  && ok "apply creates the build VM at the plan (containerd, k3s), checks KEDA in colima-build, writes the sizing the first attach layers, and names 'buildhost attach' for a missing release" || bad "apply create" "$OUT / $(cat "$BH/log")"
grep -q 'colima ssh -p build -- sudo systemctl restart mw-netshape.service' "$BH/log" && [ -f "$BH/.memex-local/netshape-build.env" ] \
  && ok "apply also shapes the build VM's network (mw-netshape.service in the VM) and records the rates" || bad "apply netshape" "$(grep netshape "$BH/log")"
# an owner-capped VM bigger than the cap: named without --resize, shrunk with it; an uncapped one is never shrunk
: > "$BH/log"
OUT="$(bh MEMEX_BUILD_VM_CPUS=8 FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":111669149696}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply 2>&1)"
! grep -q 'colima stop' "$BH/log" && case "$OUT" in *"caps it at 8"*"apply --resize"*) true ;; *) false ;; esac && grep -q 'maxReplicas: 2}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" \
  && ok "a VM above the owner's CPU cap is NOT restarted without --resize; the runners are sized to the cap and the resize is named" || bad "cap no resize" "$OUT / $(cat "$BH/log")"
: > "$BH/log"
bh MEMEX_BUILD_VM_CPUS=8 FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":111669149696}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize >/dev/null 2>&1
grep -q 'colima stop -p build' "$BH/log" && grep -q 'colima start -p build --cpu 8 ' "$BH/log" && ok "--resize SHRINKS a VM above the owner's CPU cap to the cap" || bad "cap resize" "$(cat "$BH/log")"
: > "$BH/log"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":17,"memory":111669149696,"disk":322122547200}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize >/dev/null 2>&1
! grep -q 'colima stop' "$BH/log" && ok "an UNCAPPED VM above the plan is never shrunk (the Mac Studios keep their sizing)" || bad "uncapped no shrink" "$(cat "$BH/log")"
: > "$BH/log"
OUT="$(bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply 2>&1)"
SZ="$BH/.memex-local/buildhost-follow/build/sizing.yaml"
grep -q "helm --kube-context colima-build -n build-mac upgrade build-host-mac .* --reuse-values -f $SZ" "$BH/log" \
  && grep -q 'mac: {minReplicas: 1, maxReplicas: 4}' "$SZ" && grep -q 'requests: {cpu: "3500m", memory: "20Gi"}' "$SZ" && grep -q 'limits: {cpu: "4", memory: "24Gi"}' "$SZ" && grep -q 'stageSlots: 4' "$SZ" \
  && grep -q 'cache: {sizeEnforced: false, maxGi: 80, shares: {treeGi: 24, slicesGi: 30, nugetGi: 8, refsetsGi: 3, preparedGi: 2}}' "$SZ" \
  && ! grep -q 'colima start\|colima stop' "$BH/log" \
  && ok "an installed release is sized in place (--reuse-values, its own context); a VM that covers the plan is not restarted" || bad "apply size" "$OUT / $(cat "$BH/log")"
: > "$BH/log"
OUT="$(bh FAKE_COLIMA_LIST=$'{"name":"default","cpus":8,"memory":17179869184}\n{"name":"build","status":"Running","cpus":8,"memory":25769803776}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply 2>&1)"
! grep -q 'colima stop' "$BH/log" && grep -q 'maxReplicas: 2}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" && case "$OUT" in *"apply --resize"*) true ;; *) false ;; esac \
  && ok "a smaller VM is NOT restarted without --resize: the runners are sized to what it has, and the resize is named" || bad "apply no resize" "$OUT / $(cat "$BH/log")"
: > "$BH/log"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":8,"memory":25769803776}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize >/dev/null 2>&1
grep -q 'colima stop -p build' "$BH/log" && grep -q 'colima start -p build --cpu 16 --memory 104' "$BH/log" && grep -q 'maxReplicas: 4}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" \
  && ok "--resize restarts the build VM at the plan and sizes the runners to it" || bad "apply resize" "$(cat "$BH/log")"
: > "$BH/log"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Stopped","cpus":16,"memory":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply >/dev/null 2>&1
grep -q '^colima start -p build$' "$BH/log" && grep -q 'upgrade build-host-mac' "$BH/log" && ok "a STOPPED build VM is started before its release is sized (never a helm call against a stopped cluster)" || bad "stopped vm" "$(cat "$BH/log")"
grep -q 'kubectl --context colima-build -n keda wait --for=condition=Available deployment --all' "$BH/log" && ok "KEDA is checked for Available deployments, not only its CRD" || bad "keda health" "$(cat "$BH/log")"
grep -q '^launchctl bootstrap gui/[0-9]* .*/Library/LaunchAgents/com.memex.local.buildhost-priority.plist' "$BH/log" \
  && grep -q '<key>MEMEX_BUILD_PROFILE</key><string>build</string>' "$BH/Library/LaunchAgents/com.memex.local.buildhost-priority.plist" \
  && [ -x "$BH/.memex-local/buildhost-priority.sh" ] \
  && ok "apply loads the priority governor (launchd agent for profile build, script copied to ~/.memex-local)" || bad "apply priority governor" "$(cat "$BH/log")"
OUT="$(bh MEMEX_HOST_MEM_GIB=abc "$CLI" buildhost plan 2>&1)" && bad "a non-numeric probe was used" "$OUT" || { case "$OUT" in *"instead of a whole number"*) ok "a host probe that is not a whole number stops the plan (never sized from 0)" ;; *) bad "probe validation" "$OUT" ;; esac; }
OUT="$(bh MEMEX_HOST_MEM_GIB=64 MEMEX_MODEL_GIB=30 "$CLI" buildhost plan 2>&1)" && bad "a mini with a 30 GiB model planned" "$OUT" \
  || { case "$OUT" in *"MEMORY"*"smaller token model"*) case "$OUT" in *"free disk"*) bad "memory refusal names disk" "$OUT" ;; *) ok "buildhost plan's memory refusal names the model reserve and the memory remedy (not disk)" ;; esac ;; *) bad "plan memory refusal" "$OUT" ;; esac; }
echo "── buildhost: the build VM's disk is sized from this Mac, the runners from the disk (2026-11-11) ──"
: > "$BH/log"; bh "$CLI" buildhost apply >/dev/null 2>&1
grep -q -- '--k3s-arg=--kubelet-arg=image-gc-high-threshold=60 --k3s-arg=--kubelet-arg=image-gc-low-threshold=45 --k3s-arg=--kube-controller-manager-arg=terminated-pod-gc-threshold=5' "$BH/log" \
  && ok "a NEW build VM collects unused images early (GC at 60 %, 48 h max age) and keeps at most 5 finished pod records" || bad "gc args on create" "$(grep 'colima start' "$BH/log")"
[ "$(lib buildhost_disk_runs 100)" = 1 ] && [ "$(lib buildhost_disk_runs 200)" = 3 ] && [ "$(lib buildhost_disk_runs 60)" = 1 ] && [ "$(lib buildhost_disk_runs 50)" = 0 ] \
  && [ "$(lib buildhost_cache_gib 197)" = 80 ] && [ "$(lib buildhost_cache_gib 100)" = 49 ] && [ "$(lib buildhost_cache_gib 60)" = 15 ] && [ "$(lib buildhost_cache_gib 40)" = 10 ] \
  && ok "the cache budget grows with the disk up to 80 GiB, always leaving ONE run: 197 GiB → 80 (3 runs), 100 → 49 (1 run), 60 → 15 (1 run), 50 → no run" || bad "disk runs" "$(lib buildhost_disk_runs 100) $(lib buildhost_disk_runs 200) $(lib buildhost_disk_runs 60)"
[ "$(lib buildhost_disk_min)" = 55 ] && ok "the least disk that holds one run is 55 GiB (the 10 GiB minimum cache beside it)" || bad "disk min" "$(lib buildhost_disk_min)"
[ "$(lib buildhost_disk_plan 1600 0 0)" = 200 ] && [ "$(lib buildhost_disk_plan 150 84 0)" = 26 ] && [ "$(lib buildhost_disk_plan 150 0 30)" = 140 ] \
  && ok "the disk: capped at 200; a 256 GB Mac with 150 GiB free and a portal VM that may grow 84 more gets 26 (too small — refused below); what the build VM already holds counts as its own" || bad "disk plan" "$(lib buildhost_disk_plan 1600 0 0) $(lib buildhost_disk_plan 150 84 0) $(lib buildhost_disk_plan 150 0 30)"
P="$(lib buildhost_plan 18 128 8 16 0 100)"
grep -q '^runners_max=1$' <<<"$P" && grep -q '^vm_disk=100$' <<<"$P" && grep -q '^runner_mem_limit=24$' <<<"$P" \
  && ok "an 18-core Mac on a 100 GiB build disk gets 1 runner beside a 49 GiB cache, not 4 (the second Mac Studio's 4 runners on 98 GiB could never claim)" || bad "plan disk cap" "$P"
P="$(lib buildhost_plan 18 128 8 16 0 50 2>&1)" && bad "a 50 GiB disk was planned" "$P" || { grep -q 'holds no run' <<<"$P" && grep -q 'at least 55 GiB' <<<"$P" && ok "a disk that holds no run is refused, with the arithmetic" || bad "small disk reason" "$P"; }
: > "$BH/log"
OUT="$(BH_FREE=60 bh "$CLI" buildhost plan 2>&1)" && bad "a Mac with 60 GiB free planned a build VM" "$OUT" || { case "$OUT" in *"holds no run"*"free disk on this Mac"*) ok "a Mac without the disk for one run is REFUSED at plan time, naming the free disk and the remedy" ;; *) bad "low free disk" "$OUT" ;; esac; }
mkdir -p "$BH/.colima/build"; printf 'kubernetes:\n  enabled: true\n  k3sArgs:\n    - --disable=traefik\n    - --kubelet-arg=root-dir=/var/lib/rancher/kubelet\n' > "$BH/.colima/build/colima.yaml"
: > "$BH/log"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":107374182400,"disk":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize >/dev/null 2>&1
grep -q 'colima start -p build --cpu 16 --memory 104 --disk 300' "$BH/log" && grep -qxF -- '    - --kubelet-arg=image-gc-high-threshold=60' "$BH/.colima/build/colima.yaml" && ! grep -q 'image-maximum-gc-age' "$BH/.colima/build/colima.yaml" && grep -qxF -- '    - --kubelet-arg=root-dir=/var/lib/rancher/kubelet' "$BH/.colima/build/colima.yaml" && grep -q 'maxReplicas: 4}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" \
  && ok "--resize grows a 100 GiB build disk to what the Mac backs (200), adds the GC args to its profile (root-dir kept), and sizes 4 runners" || bad "resize disk+gc" "$(cat "$BH/log"; cat "$BH/.colima/build/colima.yaml")"
: > "$BH/log"
OUT="$(bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":107374182400,"disk":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply 2>&1)"
! grep -q 'colima stop' "$BH/log" && grep -q 'maxReplicas: 1}' "$BH/.memex-local/buildhost-follow/build/sizing.yaml" \
  && ok "without --resize an existing 100 GiB disk is kept and the runners sized to it (1, beside a 49 GiB cache)" || bad "existing disk" "$OUT / $(cat "$BH/log")"
grep -q 'colima ssh -p build -- sudo k3s crictl rmi --prune' "$BH/log" && grep -q 'kubectl --context colima-build -n build-mac get pods --field-selector=status.phase=Failed' "$BH/log" \
  && ok "apply collects unused images and finished pod records in the build VM" || bad "apply gc" "$(cat "$BH/log")"
echo "── buildhost: only k3s arguments measured on this k3s are written; a resize that breaks k3s is rolled back (2026-11-11) ──"
V="$(env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; for a in "${BUILD_K3S_GC_ARGS[@]}" "$KUBELET_ROOT_ARG"; do k3s_arg_verified "$a" || echo "UNVERIFIED $a"; done; for a in "${K3S_ARGS_REFUSED[@]}"; do k3s_arg_verified "$a" && echo "REFUSED-BUT-LISTED $a"; for b in "${BUILD_K3S_GC_ARGS[@]}"; do [ "$a" = "$b" ] && echo "REFUSED-IN-GC $a"; done; done' "$CLI")"
[ -z "$V" ] && ok "every k3s argument the CLI writes is in K3S_ARGS_VERIFIED, and no refused one (image-maximum-gc-age: a config field, not a flag) is written" || bad "k3s arg allowlist" "$V"
grep -q 'image-maximum-gc-age' <<<"$(env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; printf "%s\n" "${BUILD_K3S_GC_ARGS[@]}"' "$CLI")" && bad "image-maximum-gc-age still written" "" || ok "image-maximum-gc-age is not among the written args (k3s v1.35's kubelet refused it and crash-looped 195 times)"
printf 'kubernetes:\n  enabled: true\n  k3sArgs:\n    - --disable=traefik\n    - --kubelet-arg=root-dir=/var/lib/rancher/kubelet\n    - --kubelet-arg=image-maximum-gc-age=48h\n' > "$BH/.colima/build/colima.yaml"
: > "$BH/log"; rm -f "$BH/nr"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":111669149696,"disk":214748364800}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply >/dev/null 2>&1
! grep -q 'image-maximum-gc-age' "$BH/.colima/build/colima.yaml" && compgen -G "$BH/.colima/build/colima.yaml.bak-*" >/dev/null \
  && ok "an apply removes a refused argument an earlier release wrote (backup beside it), before the VM's next start crash-loops on it" || bad "refused arg repair" "$(cat "$BH/.colima/build/colima.yaml")"
printf 'kubernetes:\n  enabled: true\n  k3sArgs:\n    - --disable=traefik\n    - --kubelet-arg=root-dir=/var/lib/rancher/kubelet\n' > "$BH/.colima/build/colima.yaml"
: > "$BH/log"; rm -f "$BH/nr"
OUT="$(bh FAKE_NR_GROWS=1 FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":107374182400,"disk":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize 2>&1)"; RC=$?
[ "$RC" != 0 ] && grep -qi 'rolled back' <<<"$OUT" && ! grep -q 'image-gc-high-threshold' "$BH/.colima/build/colima.yaml" && [ "$(grep -c '^colima start -p build' "$BH/log")" -ge 2 ] && ! grep -q 'upgrade build-host-mac' "$BH/log" \
  && ok "a resize after which k3s keeps restarting is ROLLED BACK: the profile restored, the VM restarted on it, nothing sized, and the run fails naming it" || bad "resize rollback" "rc=$RC $OUT / $(cat "$BH/.colima/build/colima.yaml")"
: > "$BH/log"; rm -f "$BH/nr"
OUT="$(bh FAKE_COLIMA_LIST='{"name":"build","status":"Running","cpus":16,"memory":107374182400,"disk":107374182400}' FAKE_RELEASE_RC=0 "$CLI" buildhost apply --resize 2>&1)"
grep -q "k3s is healthy: API ready, k3s NRestarts 0 (stable)" <<<"$OUT" && grep -q 'upgrade build-host-mac' "$BH/log" \
  && ok "a resize whose k3s comes back and stays up (API ready, NRestarts stable) goes on to size the runners" || bad "resize healthy" "$OUT"
# a build VM the idle governor stopped for an idle-only model is NOT started by apply (review on #293: executed, not grepped)
mkdir -p "$BH/.memex-local/backlease"; printf '{"state":"stopped","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$BH/.memex-local/backlease/buildhost.json"
: > "$BH/log"
OUT="$(bh FAKE_COLIMA_LIST='{"name":"build","status":"Stopped","cpus":16,"memory":111669149696,"disk":322122547200}' "$CLI" buildhost apply 2>&1)"; RC=$?
[ "$RC" = 0 ] && ! grep -q '^colima start' "$BH/log" && grep -q "starts it the moment CI asks" <<<"$OUT" \
  && ok "buildhost apply never starts a build VM the governor stopped for an idle-only model (and says so)" || bad "apply respects idle state" "rc=$RC $OUT / $(grep colima "$BH/log")"
printf '{"state":"running","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$BH/.memex-local/backlease/buildhost.json"; : > "$BH/log"
bh FAKE_COLIMA_LIST='{"name":"build","status":"Stopped","cpus":16,"memory":111669149696,"disk":322122547200}' "$CLI" buildhost apply >/dev/null 2>&1
grep -q '^colima start -p build' "$BH/log" && ok "…while a state of 'running' (the VM merely stopped) is started as before" || bad "apply starts when running" "$(grep colima "$BH/log")"
rm -rf "$BH"

echo "── buildhost priority: fleet jobs at the lowest priority, every idle core otherwise ──"
GOV="$HERE/../share/buildhost-priority.sh"
# Isolated from the machine's own governor: an empty MEMEX_LOCAL_HOME (no recorded buildhost-priority.env to
# load) and the policy defaults pinned, so an installed override cannot change what these tests expect.
GOVHOME="$(mktemp -d)"
gov() { env -u COLIMA_HOME -u MEMEX_BUILD_PROFILE MEMEX_LOCAL_HOME="$GOVHOME" MEMEX_BUILD_PRIO_YIELD_AT=200 MEMEX_BUILD_PRIO_RESUME_BELOW=150 \
  MEMEX_BUILD_PRIO_RESUME_AFTER=15 MEMEX_BUILD_PRIO_OLLAMA_BUSY=10 MEMEX_BUILD_PRIO_INTERVAL=2 MEMEX_BUILD_PRIO_LIB=1 \
  bash -c 'set -u; . "$0"; shift; "$@"' "$GOV" _ "$@"; }
[ "$(gov decide full 250 0 0 2)" = "yield 0" ] && ok "others above two cores → the build VM yields at once" || bad "yield on others" "$(gov decide full 250 0 0 2)"
[ "$(gov decide full 100 12 0 2)" = "yield 0" ] && ok "Ollama computing → the build VM yields, however idle the rest" || bad "yield on ollama" "$(gov decide full 100 12 0 2)"
[ "$(gov decide full 199 9 0 2)" = "full 0" ] && ok "below both thresholds the build VM keeps every idle core" || bad "full when idle" "$(gov decide full 199 9 0 2)"
[ "$(gov decide yield 100 0 10 2)" = "yield 12" ] && [ "$(gov decide yield 100 0 14 2)" = "full 0" ] \
  && ok "back to full only after the rest stayed calm for 15 s (hysteresis, no flapping)" || bad "resume hysteresis" "$(gov decide yield 100 0 14 2)"
[ "$(gov decide yield 160 0 14 2)" = "yield 0" ] && ok "between the resume and yield thresholds the calm clock restarts" || bad "calm reset" "$(gov decide yield 160 0 14 2)"
GT="$(mktemp -d)"
printf '  0 10:00.00 kernel_task\n  10 0:01.00 /usr/bin/foo\n  20 1:00:00.00 VZ\n  30 0:00.50 /opt/homebrew/bin/ollama runner\n' | gov sample_cpu /dev/null "$GT/a" "20" > "$GT/r1"
printf '  0 20:00.00 kernel_task\n  10 0:03.50 /usr/bin/foo\n  20 2:00:00.00 VZ\n  30 0:01.50 /opt/homebrew/bin/ollama runner\n  40 0:00.20 /opt/homebrew/Cellar/ollama/0.40.14/libexec/lib/ollama/llama-server --model x\n' | gov sample_cpu "$GT/a" "$GT/b" "20" > "$GT/r2"
[ "$(cat "$GT/r1")" = "0 0" ] && [ "$(cat "$GT/r2")" = "370 120" ] \
  && ok "CPU is the delta since the last sample (h:mm:ss parsed), excluding the build VM and kernel_task; Ollama (serve, runner, llama-server) counted apart" || bad "sample_cpu" "$(cat "$GT/r1") / $(cat "$GT/r2")"
mkdir -p "$GT/home/.colima/_lima/colima-build" "$GT/stubs"; : > "$GT/home/.colima/_lima/colima-build/disk"
printf '#!/bin/bash\n[ "$1" = -t ] && case "$2" in */colima-build/disk) echo 4242 ;; esac\n' > "$GT/stubs/lsof"; chmod +x "$GT/stubs/lsof"
[ "$(env PATH="$GT/stubs:$PATH" HOME="$GT/home" MEMEX_LOCAL_HOME="$GOVHOME" COLIMA_HOME= MEMEX_BUILD_PRIO_LIB=1 bash -c '. "$0"; vm_pids' "$GOV")" = 4242 ] \
  && ok "the build VM process is the one holding the build profile's disk open — never found by name" || bad "vm_pids" ""
[ "$(env -u COLIMA_HOME HOME="$GT/home" MEMEX_LOCAL_HOME="$GOVHOME" MEMEX_BUILD_PRIO_LIB=1 MEMEX_BUILD_PROFILE=default bash -c '. "$0"; instance_dir default' "$GOV")" = "$GT/home/.colima/_lima/colima" ] \
  && ok "profile default maps to Lima instance colima, any other to colima-<profile>" || bad "instance_dir" ""
rm -rf "$GT"
OUT="$(env MEMEX_LOCAL_HOME="$GOVHOME" bash "$GOV" --install --profile 'Bad Name' 2>&1)" && bad "a bad profile was accepted" "$OUT" || ok "the governor refuses a profile that is not a Colima profile name"
GH="$(mktemp -d)"; mkdir -p "$GH/stubs"
for t in launchctl taskpolicy lsof; do printf '#!/bin/bash\necho "%s $*" >> "%s/log"\nexit 0\n' "$t" "$GH" > "$GH/stubs/$t"; done; chmod +x "$GH/stubs/"*
gh_env() { env PATH="$GH/stubs:$PATH" HOME="$GH" MEMEX_LOCAL_HOME="$GH/.ml" "$@"; }
OUT="$(gh_env COLIMA_HOME="/srv/my colima" MEMEX_BUILD_PRIO_YIELD_AT=300 MEMEX_HEADLESS=1 bash "$GOV" --install --profile build 2>&1)"
GP="$(cut -d' ' -f1 "$GH/.ml/buildhost-priority.pid" 2>/dev/null)"
[ -n "$GP" ] && kill -0 "$GP" 2>/dev/null && ! grep -q 'bootstrap' "$GH/log" 2>/dev/null && [ ! -e "$GH/Library/LaunchAgents/com.memex.local.buildhost-priority.plist" ] \
  && ok "headless (no GUI session) the governor runs as a background process recorded in a pid file, no LaunchAgent" || bad "headless install" "$OUT / $(cat "$GH/log" 2>/dev/null)"
CF="$(gh_env MEMEX_BUILD_PRIO_LIB=1 env -u COLIMA_HOME -u MEMEX_BUILD_PRIO_YIELD_AT bash -c '. "$0"; echo "$COLIMA_HOME|$YIELD_AT|$PROFILE"' "$GOV")"
[ "$CF" = "/srv/my colima|300|build" ] && [ "$(gh_env MEMEX_BUILD_PRIO_YIELD_AT=500 MEMEX_BUILD_PRIO_LIB=1 bash -c '. "$0"; echo "$YIELD_AT"' "$GOV")" = 500 ] \
  && ok "the install's COLIMA_HOME, profile and overrides are recorded apart from the state and reload at every start; a shell's override still wins" || bad "recorded config" "$CF"
gh_env bash "$GOV" --install --profile build >/dev/null 2>&1
[ -n "$GP" ] && ! kill -0 "$GP" 2>/dev/null && [ -e "$GH/Library/LaunchAgents/com.memex.local.buildhost-priority.plist" ] \
  && ok "switching to a GUI session stops the headless governor before the agent loads (one governor per Mac)" || bad "headless → gui" "$(cat "$GH/log")"
gh_env MEMEX_HEADLESS=1 bash "$GOV" --install --profile build >/dev/null 2>&1
GP="$(cut -d' ' -f1 "$GH/.ml/buildhost-priority.pid" 2>/dev/null)"
[ ! -e "$GH/Library/LaunchAgents/com.memex.local.buildhost-priority.plist" ] && grep -q 'bootout' "$GH/log" \
  && ok "switching to headless unloads and removes the LaunchAgent, so a later login cannot start a second governor" || bad "gui → headless" "$(cat "$GH/log")"
gh_env bash "$GOV" --uninstall >/dev/null 2>&1
[ -n "$GP" ] && ! kill -0 "$GP" 2>/dev/null && [ ! -e "$GH/.ml/buildhost-priority.pid" ] && [ ! -e "$GH/.ml/buildhost-priority.env" ] \
  && ok "--uninstall stops the headless process and removes the recorded configuration" || { bad "headless uninstall" ""; [ -n "$GP" ] && kill "$GP" 2>/dev/null; }
sleep 300 & SP=$!
echo "$SP Mon_Jan_1_00:00:00_2001" > "$GH/.ml/buildhost-priority.pid"
gh_env bash "$GOV" --uninstall >/dev/null 2>&1
echo "$SP $(ps -o lstart= -p "$SP" | tr -s ' ' '_' | sed 's/^_//; s/_$//')" > "$GH/.ml/buildhost-priority.pid"
gh_env bash "$GOV" --uninstall >/dev/null 2>&1
kill -0 "$SP" 2>/dev/null && ok "a pid record that names another process (a reused pid after a reboot) is never signalled" || bad "stale pid signalled" ""
kill "$SP" 2>/dev/null
rm -rf "$GH" "$GOVHOME"
grep -q 'MEMEX_HEADLESS=1 .*buildhost-priority.sh" --install' "$HERE/../../macos/libexec/memex-daemon.sh" \
  && ok "the unattended daemon starts the governor headless after every boot, once installed" || bad "daemon starts governor" ""

FJB="$(awk '/^cmd_fleet\(\) \{/,/^}$/' "$CLI")"
grep -q '( cmd_buildhost apply ) || { vm_ok=no; warn' <<<"$FJB" && grep -qF 'fleet_keep_buildhost_items "$items"' <<<"$FJB" && grep -q -- '--no-buildhost) with_build="no"' <<<"$FJB" \
  && ok "fleet join runs buildhost apply by default (--no-buildhost skips it); a failure there never ends the join and KEEPS the build items for 'buildhost attach'" || bad "fleet join buildhost" ""
# back-lease: the owner DECLARES how full a leased Mac may get.
[ "$(lib percent_arg 85 --x)" = 85 ] && [ "$(lib percent_arg 85% --x)" = 85 ] && ok "a threshold is a whole percentage (85 or 85%)" || bad "percent ok" ""
lib percent_arg 5 --x >/dev/null 2>&1 && bad "5% accepted" "" || ok "a threshold below 10% is refused"
lib percent_arg 99 --x >/dev/null 2>&1 && bad "99% accepted" "" || ok "a threshold above 95% is refused"
lib percent_arg 0.7 --x >/dev/null 2>&1 && bad "0.7 accepted" "" || ok "a fraction is refused (whole percentages only)"
BL="$(mktemp -d)"
env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$BL" HOME="$BL" bash -c '. "$0"; write_backlease_file https://control.example.test mac-1 30 "" 85 60 90 80' "$CLI" >/dev/null 2>&1
grep -q 'Hosting__BackLease__HostLoadMax: "85%"' "$BL/backlease.yaml" && grep -q 'Hosting__BackLease__HostMemoryMax: "60%"' "$BL/backlease.yaml" && grep -q 'Hosting__BackLease__VmCpuMax: "90%"' "$BL/backlease.yaml" && grep -q 'Hosting__BackLease__VmMemoryMax: "80%"' "$BL/backlease.yaml" \
  && ok "the back-lease layer declares the host load/memory and VM CPU/memory ceilings for the heartbeat" || bad "backlease thresholds" "$(ls "$BL"; cat "$BL"/backlease.yaml 2>/dev/null)"
rm -rf "$BL"

echo "── further instances: the executor, its contract, the layers ─────"
# share/instances.py against stub kubectl/helm/dig (the cluster this runner does not have). What it proves: the
# job contract (claim once, Refused with a reason, result + inventory shape), the per-instance layers (none of the
# first instance's back-lease/fleet/publish/bridge keys), the bridge layer on the first instance only, and the
# capacity refusal. What it cannot: a real helm release on a real VM — that is the live proof on a Mac.
IX="$(mktemp -d)"; mkdir -p "$IX/stubs" "$IX/home/.memex-local"
cat > "$IX/stubs/kubectl" <<'EOF'
#!/usr/bin/env bash
# answers the reads share/instances.py makes; logs every call
[ "${1:-}" = version ] && { echo "Client Version: v1.37.1"; exit 0; }
printf '%s\n' "$*" >> "$IX_LOG/kubectl.log"
a=" $* "
case "$a" in
  *" get nodes "*) printf '{"items":[{"status":{"allocatable":{"cpu":"%s","memory":"%s"}}}]}' "${FAKE_ALLOC_CPU:-8}" "${FAKE_ALLOC_MEM:-16341600Ki}" ;;
  *" get pods -A "*) printf '{"items":[{"status":{"phase":"Running"},"spec":{"containers":[{"resources":{"requests":{"cpu":"%s","memory":"%s"}}}]}}]}' "${FAKE_REQ_CPU:-300m}" "${FAKE_REQ_MEM:-240Mi}" ;;
  *" -n memex get configmap memex-portal-config "*) printf '{"data":{"Authentication__Microsoft__ClientId":"00000000-client","Authentication__Microsoft__TenantId":"00000000-tenant","Hosting__Deployment":"mac-1","Hosting__BackLease__Enabled":"true","Embedding__Provider":"OpenAICompatible","Embedding__Endpoint":"http://ollama.memex.svc.cluster.local:11434/v1","Embedding__Model":"bge-m3","OpenAICompatible__DataResidency":"CH"}}' ;;
  *" -n memex get secret memex-portal-secrets "*) printf '{"data":{"Authentication__Microsoft__ClientSecret":"%s"}}' "$(printf 'sign-in-secret-value-0123' | base64)" ;;
  *" -n memex get deployment memex-portal-deployment "*) [ -n "${FAKE_FIRST_UNREADABLE:-}" ] && exit 1; printf '{"spec":{"template":{"spec":{"containers":[{"name":"memex-portal","image":"%s"}]}}}}' "${FAKE_FIRST_IMAGE:-ghcr.io/systemorph/memex-portal-ai:latest}" ;;
  *" -n memex-proof get jobs "*) printf '{"items":[{"metadata":{"name":"memex-migration-1","creationTimestamp":"2026-11-08T00:00:00Z"}},{"metadata":{"name":"memex-migration-2","creationTimestamp":"2026-11-09T00:00:00Z"}}]}' ;;
  *" -n memex-proof get job memex-migration-2 "*) if [ -n "${FAKE_MIG_FAIL:-}" ]; then printf '{"status":{"failed":7,"conditions":[{"type":"Failed","status":"True"}]}}'; else printf '{"status":{"succeeded":1,"conditions":[{"type":"Complete","status":"True"}]}}'; fi ;;
  *" -n memex get jobs "*) printf '{"items":[{"metadata":{"creationTimestamp":"2026-11-08T00:00:00Z"},"spec":{"template":{"spec":{"containers":[{"image":"ghcr.io/systemorph/memex-migration:latest"}]}}}}]}' ;;
  *" get namespace "*) [ -e "$IX_LOG/ns-exists" ] && printf '{}' || exit 1 ;;
  *" create namespace "*) printf 'apiVersion: v1\nkind: Namespace\n' ;;
  *" get deployment memex-portal-deployment "*) printf '{"spec":{"replicas":1,"template":{"spec":{"containers":[{"name":"memex-portal","image":"%s"}]}}},"status":{"readyReplicas":1}}' "${FAKE_INST_IMAGE:-ghcr.io/systemorph/memex-portal-ai:latest}" ;;
  *" get --raw "*) printf 'Healthy\ntiming: 3ms\n' ;;
  *" exec "*) printf 'mac-1-proof\n' ;;
  *" rollout restart "*) touch "$IX_LOG/restarted" ;;
  *" rollout status "*) n=$(( $(cat "$IX_LOG/status-n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$IX_LOG/status-n"; [ "$n" -gt "${FAKE_NOT_READY:-0}" ] || { echo 'error: deployment "memex-portal-deployment" exceeded its progress deadline' >&2; exit 1; } ;;
  *" get pods -l app.kubernetes.io/component=memex-portal "*) [ -n "${FAKE_POD_STATUS:-}" ] || FAKE_POD_STATUS='{}'; printf '{"items":[{"metadata":{"name":"portal-%s","creationTimestamp":"2026-11-08T00:00:00Z"},"status":%s}]}' "$([ -e "$IX_LOG/restarted" ] && echo b || echo a)" "$FAKE_POD_STATUS" ;;
  *" logs portal-a "*) printf '%s\n' "${FAKE_INSTALL_LOG:-[DefaultInstall] reconciled: 1 installed, 0 up to date, 0 failed [Hosting]}" ;;
  *" logs portal-b "*) printf '%s\n' '[DefaultInstall] reconciled: 0 installed, 1 up to date, 0 failed [Hosting]' ;;
  *" get pods "*) printf '{"items":[]}' ;;
  *" get pv "*) printf '{"items":[]}' ;;
  *" apply "*) cat >/dev/null ;;
  *) : ;;
esac
exit 0
EOF
printf '#!/usr/bin/env bash\n[ "${1:-}" = version ] && { echo v4.3.1; exit 0; }\nprintf "%%s\\n" "$*" >> "$IX_LOG/helm.log"\nexit 0\n' > "$IX/stubs/helm"
printf '#!/usr/bin/env bash\nexit 0\n' > "$IX/stubs/dig"
chmod +x "$IX/stubs/"*
cat > "$IX/home/.memex-local/registry.yaml" <<'EOF'
pluginCatalog:
  registryUrl: "https://registry.example.com"
  instanceId: "mac-1"
EOF
cat > "$IX/home/.memex-local/backlease.yaml" <<'EOF'
config:
  memex_portal:
    Hosting__Deployment: "mac-1"
    Hosting__ReportTo: "https://control.example.com"
EOF
IXB="$IX/home/.memex-local/instances"
# The default install is waited for 30 s here, not 20 min: a stub that answers nonsense must fail a check, not hang the suite.
ix() { env MEMEX_INSTANCES_ACTIVATE_MAX_S=30 PATH="$IX/stubs:$STUBS:$PATH" HOME="$IX/home" MEMEX_LOCAL_HOME="$IX/home/.memex-local" IX_LOG="$IX" MEMEX_LOCAL_SHARE="$HERE/../share" "$@"; }
job() {  # job <jobId> <json>
  mkdir -p "$IXB/jobs"; printf '%s' "$2" > "$IXB/jobs/.$1.tmp" && mv "$IXB/jobs/.$1.tmp" "$IXB/jobs/$1.json"; }
res() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["status"]+"|"+d["message"])' "$IXB/results/$1.json" 2>/dev/null; }
runonce() { ix "$CLI" instances agent run-once >"$IX/agent.out" 2>&1; }
SPEC='{"hostName":"proof.mac-1.net.example.com","displayName":"Proof","owner":{"id":"owner1","email":"owner1@example.com"},"resources":{"cpu":2,"memoryGi":6,"storageGi":20},"packages":["Plugins/Hosting","Plugins/Notes"],"ai":{"chatModel":"","embeddings":true}}'
J() { printf '{"schema":1,"jobId":"%s","operation":"%s","name":"%s","requestedBy":"owner1","requestedAt":"2026-11-08T12:00:00Z"%s}' "$1" "$2" "$3" "${4:-}"; }

# Refusals — each a Refused result naming why, never a silent drop.
job local-instance-bad-name-create-a "$(J local-instance-bad-name-create-a create Bad_Name ",\"spec\":$SPEC")"
job local-instance-memex-create-a "$(J local-instance-memex-create-a create memex ",\"spec\":$SPEC")"
job local-instance-kube-x-create-a "$(J local-instance-kube-x-create-a create kube-x ",\"spec\":$SPEC")"
job local-instance-pkg-create-a "$(J local-instance-pkg-create-a create proof ",\"spec\":${SPEC/Plugins\/Notes/not a package}")"
job local-instance-proof-remove-a "$(J local-instance-proof-remove-a remove proof)"
job local-instance-proof-wipe-a "$(J local-instance-proof-wipe-a wipe proof)"
job local-instance-json-a '{"schema":1, "jobId": '
job 'Bad Name' "$(J x stop proof)"
runonce
for c in "local-instance-bad-name-create-a|is not ^[a-z]" "local-instance-memex-create-a|reserved" "local-instance-kube-x-create-a|reserved" \
         "local-instance-pkg-create-a|is not <Source>/<Package>" "local-instance-proof-remove-a|confirm equal to the name" \
         "local-instance-proof-wipe-a|is not one of create" "local-instance-json-a|not valid JSON"; do
  id="${c%%|*}"; want="${c#*|}"; r="$(res "$id")"
  case "$r" in "Refused|"*"$want"*) ok "a job is Refused with its reason: $id ($want)" ;; *) bad "refusal $id" "got '$r' — $(cat "$IX/agent.out")" ;; esac
done
# The bridge is writable by the first instance's pod: a planted symlink is never followed.
printf 'secret-on-the-mac' > "$IX/outside.txt"; ln -s "$IX/outside.txt" "$IXB/jobs/local-instance-link-stop-a.json"; runonce
case "$(res local-instance-link-stop-a)" in "Refused|"*"symbolic link is never followed"*) ok "a job that is a symbolic link is Refused, never read" ;; *) bad "symlink job" "$(res local-instance-link-stop-a)" ;; esac
grep -rq 'secret-on-the-mac' "$IXB" && bad "a symlinked job's target leaked into the bridge" "" || ok "the symlink's target never reaches a result"
mv "$IXB/results" "$IX/results-real"; ln -s "$IX" "$IXB/results"; job local-instance-x-stop-a "$(J local-instance-x-stop-a stop proof)"
ix "$CLI" instances agent run-once >"$IX/agent.out" 2>&1
grep -q 'symbolic link' "$IX/agent.out" && [ ! -e "$IX/local-instance-x-stop-a.json" ] && ok "a results/ replaced by a symlink stops the executor (nothing written through it)" || bad "results symlink" "$(cat "$IX/agent.out")"
rm "$IXB/results" "$IXB/jobs/local-instance-x-stop-a.json"; mv "$IX/results-real" "$IXB/results"
[ -f "$IXB/results/invalid-bad-name.json" ] && ok "a job file whose name is not a job id is answered Refused too (invalid-<name>)" || bad "invalid file name" "$(ls "$IXB/results")"
[ -z "$(find "$IXB/jobs" "$IXB/running" -name '*.json' 2>/dev/null)" ] && ok "every refused job left jobs/ and running/" || bad "leftovers" "$(ls -R "$IXB")"

# A create that succeeds against the stubs — result shape, claim-once, the layers.
rm -f "$IXB"/results/*
job local-instance-proof-create-a "$(J local-instance-proof-create-a create proof ",\"spec\":$SPEC")"
runonce
R="$IXB/results/local-instance-proof-create-a.json"
python3 - "$R" <<'PY2' && ok "a create ends Succeeded with the contract's result shape (steps, log, url, actionsForOwner, finishedAt)" || bad "result shape" "$(cat "$R" 2>/dev/null; cat "$IX/agent.out")"
import json, sys
d = json.load(open(sys.argv[1]))
want = {"schema", "jobId", "operation", "name", "status", "message", "startedAt", "updatedAt", "finishedAt", "steps", "log", "url", "actionsForOwner"}
assert want <= set(d), set(d) ^ want
assert d["schema"] == 1 and d["status"] == "Succeeded" and d["finishedAt"], d
assert d["url"] == "https://proof.mac-1.net.example.com", d["url"]
assert all(set(s) == {"name", "status", "detail"} and s["status"] in ("Done", "Running", "Failed", "Skipped", "Pending") for s in d["steps"]), d["steps"]
assert any("signin-microsoft" in a and "00000000-client" in a for a in d["actionsForOwner"]), d["actionsForOwner"]
assert any("dns.extraRecords" in a for a in d["actionsForOwner"]), d["actionsForOwner"]
assert len(d["log"]) <= 200
assert [s["status"] for s in d["steps"] if s["name"] == "Activation"] == ["Done"], d["steps"]
PY2
grep -rq 'sign-in-secret-value-0123' "$IXB" && bad "a secret reached the bridge" "$(grep -rl 'sign-in-secret-value-0123' "$IXB")" || ok "no secret reaches the bridge (results, inventory)"
[ ! -e "$IXB/running/local-instance-proof-create-a.json" ] && ok "a terminal job leaves running/" || bad "running left" ""
before="$(cat "$R")"; job local-instance-proof-create-a "$(J local-instance-proof-create-a create proof ",\"spec\":$SPEC")"; runonce
[ "$(cat "$R")" = "$before" ] && [ ! -e "$IXB/jobs/local-instance-proof-create-a.json" ] && [ "$(grep -c '^upgrade' "$IX/helm.log")" = 1 ] \
  && ok "a job whose id already has a terminal result is not re-run (one helm upgrade, result untouched)" || bad "re-run" "$(grep -c '^upgrade' "$IX/helm.log") helm runs"
ST="$IX/home/.memex-local/instance-state/proof"
python3 - "$ST/values.json" "$ST/secret-values.json" <<'PY2' && ok "the instance's own layers: owner keys, registry id <machine>-<name>, its host + TLS, Hosting first then the spec's packages, resources, a local data volume — and none of the first instance's back-lease/fleet/bridge keys" || bad "instance layers" "$(cat "$ST/values.json")"
import json, sys
v = json.load(open(sys.argv[1])); s = json.load(open(sys.argv[2]))
c = v["config"]["memex_portal"]
assert c["Auth__GlobalAdmins__0"] == "owner1" and c["Instance__Owner__Id"] == "owner1" and c["Instance__Owner__Email"] == "owner1@example.com"
assert v["pluginCatalog"]["instanceId"] == "mac-1-proof" and v["pluginCatalog"]["homeUrl"] == "https://proof.mac-1.net.example.com"
assert v["pluginCatalog"]["registryUrl"] == "https://registry.example.com"
assert v["ingress"]["host"] == "proof.mac-1.net.example.com" and v["ingress"]["tlsSecret"] == "memex-proof-tls"
assert [c["PluginCatalog__InstallByDefault__%d" % i] for i in range(2)] == ["Plugins/Hosting", "Plugins/Notes"]
assert c["PluginCatalog__InstallPreInstalledPackages"] == "true"
# the installer's own lines are readable, as `memex-local up` makes them on the first instance (MeshWeaver#9485)
assert c.get("Logging__LogLevel__MeshWeaver.PluginCatalog") == "Information", c
# requests BELOW limits: the surge-first roll schedules the old and the new pod together (half each = the spec)
assert v["resources"]["portal"]["limits"] == {"cpu": "2", "memory": "6Gi"}, v["resources"]
assert v["resources"]["portal"]["requests"] == {"cpu": "1", "memory": "3072Mi"}, v["resources"]
# one NAMED registry per <Source> the packages use (Hosting first → Plugins), each at the registry URL
assert v["pluginCatalog"]["registries"] == [{"name": "Plugins", "url": "https://registry.example.com", "ref": "HEAD"}], v["pluginCatalog"]
assert v["persistDataVolume"] is False and v["persistence"]["data"]["create"] is True and v["persistence"]["data"]["size"] == "20Gi"
assert c["Authentication__Microsoft__ClientId"] == "00000000-client" and c["Authentication__EnableDevLogin"] == "false"
assert c["Embedding__Endpoint"] == "http://ollama.memex-proof.svc.cluster.local:11434/v1", c["Embedding__Endpoint"]
assert c["OpenAICompatible__Endpoint"].startswith("http://ollama.memex-proof.svc.cluster.local"), c["OpenAICompatible__Endpoint"]
text = json.dumps(v)
for banned in ("Hosting__BackLease", "Hosting__Deployment", "Hosting__ReportTo", "Hosting__Fleet", "Hosting__LocalInstances", "host-instances", "backlease", "extraVolumes", "Bootstrap"):
    assert banned not in text, banned
p = s["secrets"]["memex_portal"]
assert p["Ai__KeyProtection__MasterKey"] and p["memex_postgres_password"] and p["Authentication__Microsoft__ClientSecret"]
PY2
[ "$(stat -c %a "$ST/secrets.json" 2>/dev/null || stat -f %Lp "$ST/secrets.json")" = 600 ] && [ "$(stat -c %a "$ST/secret-values.json" 2>/dev/null || stat -f %Lp "$ST/secret-values.json")" = 600 ] \
  && ok "the instance's secrets are 0600 and live outside the mounted bridge" || bad "secret modes" "$(ls -l "$ST")"
H="$(grep '^upgrade' "$IX/helm.log" | head -1)"
case "$H" in
  *backlease.yaml*|*fleet.yaml*|*publish.yaml*|*internal.yaml*|*instances-host.yaml*|*values.local.yaml\ *|*self-registry*) bad "a first-instance layer reached the instance's helm call" "$H" ;;
  *"--install memex-proof "*"-n memex-proof"*"values.local.defaults.yaml"*"registry-mode.yaml"*"fleet-host.yaml"*"instance-state/proof/values.json"*"secret-values.json"*) ok "helm: release + namespace memex-proof, layers defaults → model → registry mode → fleet host → the instance's own (no back-lease, fleet, publish, internal, bridge or overlay)" ;;
  *) bad "helm layering" "$H" ;;
esac
python3 - "$IXB/inventory.json" <<'PY2' && ok "inventory.json: the contract's shape, the instance listed with its health and registry id, the first instance not listed" || bad "inventory" "$(cat "$IXB/inventory.json" 2>/dev/null)"
import json, sys
d = json.load(open(sys.argv[1]))
assert {"schema", "sampledAt", "machine", "networkName", "agentVersion", "capacity", "instances"} <= set(d), set(d)
assert d["machine"] == "mac-1" and set(d["capacity"]) == {"vmCpu", "vmMemoryGi", "requestedCpu", "requestedMemoryGi"}
assert [i["name"] for i in d["instances"]] == ["proof"], d["instances"]
i = d["instances"][0]
want = {"name", "namespace", "release", "hostName", "url", "state", "ready", "health", "healthDetail", "nameResolves", "certificateExpires", "image", "owner", "resources", "packages", "createdAt", "registeredAs"}
assert want <= set(i), set(i) ^ want
assert i["state"] == "Running" and i["health"] == "Healthy" and i["nameResolves"] is False and i["registeredAs"] == "mac-1-proof", i
PY2
# Several sources → one named registry each, in first-use order; limits clamped to the VM; requests half the limits.
python3 -I - "$HERE/../share/instances.py" <<'PY2' && ok "named registries: one per <Source> (Plugins first, each once); resources: requests half the limits, limits clamped to the VM" || bad "registries/resources units" ""
import importlib.util, sys
spec = importlib.util.spec_from_file_location("instances", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
assert m.package_sources(["Plugins/Hosting", "Plugins/Essentials", "Reinsurance/Claims", "Acme/X", "Reinsurance/Portfolio"]) == ["Plugins", "Reinsurance", "Acme"]
r = m.portal_resources({"resources": {"cpu": 4, "memoryGi": 7}}, {"vmCpu": 6, "vmMemoryGi": 9.7})
assert r == {"requests": {"cpu": "2", "memory": "3584Mi"}, "limits": {"cpu": "4", "memory": "7Gi"}}, r
r = m.portal_resources({"resources": {"cpu": 8, "memoryGi": 12}}, {"vmCpu": 6, "vmMemoryGi": 9.5})
assert r == {"requests": {"cpu": "3", "memory": "4864Mi"}, "limits": {"cpu": "6", "memory": "9728Mi"}}, r
r = m.portal_resources({"resources": {"cpu": 2, "memoryGi": 2}}, {"vmCpu": 0.2, "vmMemoryGi": 0.8})
assert r == {"requests": {"cpu": "200m", "memory": "819Mi"}, "limits": {"cpu": "200m", "memory": "819Mi"}}, r  # floors never above the limit
r = m.portal_resources({"resources": {"cpu": 0.5, "memoryGi": 2}})
assert r == {"requests": {"cpu": "250m", "memory": "1024Mi"}, "limits": {"cpu": "500m", "memory": "2Gi"}}, r
PY2
# update: helm upgrade (a fresh migration Job) → the NEWEST Job completes → only THEN the restart.
: > "$IX/kubectl.log"; : > "$IX/helm.log"
job local-instance-proof-update-a "$(J local-instance-proof-update-a update proof ',"spec":{}')"; runonce
case "$(res local-instance-proof-update-a)" in "Succeeded|"*) ;; *) bad "update" "$(res local-instance-proof-update-a) $(cat "$IX/agent.out")" ;; esac
W="$(grep -n 'get job memex-migration-2' "$IX/kubectl.log" | head -1 | cut -d: -f1)"
RR="$(grep -n 'rollout restart deployment/memex-portal-deployment' "$IX/kubectl.log" | head -1 | cut -d: -f1)"
[ -n "$W" ] && [ -n "$RR" ] && [ "$W" -lt "$RR" ] && [ "$(grep -c '^upgrade' "$IX/helm.log")" = 1 ] \
  && ok "update: helm upgrade, then the newest migration Job (memex-migration-2) completes, then the portal restarts" || bad "update order" "$(cat "$IX/kubectl.log")"
python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); assert v["pluginCatalog"]["registries"][0]["name"] == "Plugins"' "$ST/values.json" \
  && ok "update re-renders the named registries (they are part of the instance's own layer, never hand-added)" || bad "update keeps registries" "$(cat "$ST/values.json")"
# A migration that does not complete fails the update and never restarts the portal onto the unmigrated database.
: > "$IX/kubectl.log"
job local-instance-proof-update-b "$(J local-instance-proof-update-b update proof ',"spec":{}')"; ix FAKE_MIG_FAIL=1 "$CLI" instances agent run-once >"$IX/agent.out" 2>&1
case "$(res local-instance-proof-update-b)" in "Failed|"*"migration Job memex-migration-2"*"FAILED"*"not restarted"*) ! grep -q 'rollout restart' "$IX/kubectl.log" \
  && ok "a FAILED migration Job fails the update at once (polled, never a 600 s wait), naming the Job, and the portal is NOT restarted" || bad "restart after failed migration" "$(cat "$IX/kubectl.log")" ;;
  *) bad "failed migration" "$(res local-instance-proof-update-b)" ;; esac
# A FIRST START THAT TAKES LONGER (MeshWeaver.Deploy#742): not ready at the first deadline is not "Failed" while the
# portal is still starting, and the restart that loads the modules the default install landed is done here, once.
ixs() { rm -f "$IX/status-n" "$IX/restarted"; : > "$IX/kubectl.log"; job "$1" "$(J "$1" start proof)"; shift
  ix MEMEX_INSTANCES_PORTAL_POLL_S=0 MEMEX_INSTANCES_ACTIVATE_GRACE_S=0 "$@" "$CLI" instances agent run-once >"$IX/agent.out" 2>&1; }
KILLED='{"containerStatuses":[{"name":"memex-portal","state":{"waiting":{"reason":"CrashLoopBackOff"}},"lastState":{"terminated":{"exitCode":143,"reason":"Error"}}}]}'
ixs local-instance-proof-start-slow FAKE_NOT_READY=3 FAKE_POD_STATUS="$KILLED"
case "$(res local-instance-proof-start-slow)" in "Succeeded|"*) [ "$(cat "$IX/status-n")" = 4 ] && ok "a portal still starting at the deadline is waited for, and the start ends Succeeded" || bad "slow start polls" "$(cat "$IX/status-n")" ;; *) bad "slow start" "$(res local-instance-proof-start-slow) $(cat "$IX/agent.out")" ;; esac
[ "$(grep -c 'rollout restart' "$IX/kubectl.log")" = 1 ] && ok "…and with no landed module waiting there is no further restart (control)" || bad "extra restart" "$(cat "$IX/kubectl.log")"
ixs local-instance-proof-start-crash FAKE_NOT_READY=99 FAKE_POD_STATUS="${KILLED/143/139}"
case "$(res local-instance-proof-start-crash)" in "Failed|"*"did not become ready: container memex-portal keeps ending"*"139"*) [ "$(cat "$IX/status-n")" = 1 ] && ok "a portal that keeps crashing fails at the deadline, naming why" || bad "crash polls" "$(cat "$IX/status-n")" ;; *) bad "crashing start" "$(res local-instance-proof-start-crash)" ;; esac
ixs local-instance-proof-start-never FAKE_NOT_READY=99 MEMEX_INSTANCES_READY_MAX_S=0
case "$(res local-instance-proof-start-never)" in "Failed|"*"still starting after"*) ok "the wait is bounded: past it the start fails and says it is still starting" ;; *) bad "bounded wait" "$(res local-instance-proof-start-never)" ;; esac
LANDED='[DefaultInstall] reconciled: 1 installed, 0 up to date, 0 failed [Hosting] — MODULE SET proposed: sequence 1 — the landed modules load at the next restart'
python3 -I - "$HERE/../share/instances.py" "$LANDED" <<'PY2' && ok "landed modules: one restart after the grace period, none when the portal restarts itself, none when nothing landed; an unfinished install is said, never a failure" || bad "activation units" ""
import importlib.util, sys
spec = importlib.util.spec_from_file_location("instances", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
landed, clean = sys.argv[2], "[DefaultInstall] reconciled: 0 installed, 1 up to date, 0 failed [Hosting]"
assert m.install_verdict("booting") == "pending" and m.install_verdict(landed) == "restart" and m.install_verdict(landed + "\n" + clean) == "done"
assert m.install_verdict("First-startup plugin provisioning failed; it is re-attempted") == "done"
assert m.start_failure(None) and m.start_failure({"status": {"conditions": [{"type": "PodScheduled", "status": "False", "message": "Insufficient cpu"}]}}).endswith("Insufficient cpu")
crash = lambda code, why: {"status": {"containerStatuses": [{"name": "p", "state": {"waiting": {"reason": "CrashLoopBackOff"}}, "lastState": {"terminated": {"exitCode": code, "reason": why}}}]}}
assert m.start_failure(crash(137, "Error")) is None and m.start_failure(crash(137, "OOMKilled")) and m.start_failure(crash(1, "Error"))
assert m.start_failure({"status": {"containerStatuses": [{"name": "p", "state": {"waiting": {"reason": "ImagePullBackOff"}}}]}})
assert m.start_failure({"status": {"containerStatuses": [{"name": "p", "state": {"running": {}}}]}}) is None

class P:
    def __init__(self): self.steps, self.actions = [], []
    def step(self, n, s, d=""): self.steps.append((n, s))
    def action(self, a): self.actions.append(a)
    def log(self, l): pass

def play(logs, grace=0, most=1000, selfrestart=False):
    """logs: pod name -> log. The pod is `a` until a restart; time moves by the poll's sleeps only."""
    t, state, calls, p = [0.0], {"pod": "a"}, [], P()
    class R: returncode, stderr = 0, ""
    def run(args, *a, **k):
        r = R(); r.stdout = ""
        if "logs" in args: r.stdout = logs[state["pod"]]
        if "restart" in args: calls.append("restart"); state["pod"] = "b"
        return r
    def sleep(s):
        t[0] += 15
        if selfrestart and t[0] >= 30: state["pod"] = "b"
    m.run, m.wait_migration = run, lambda *a, **k: calls.append("migrated")
    m.newest_portal_pod = lambda name: {"metadata": {"name": state["pod"]}}
    m.time = type("T", (), {"time": staticmethod(lambda: t[0]), "sleep": staticmethod(sleep)})
    m.ACTIVATE_GRACE_S, m.ACTIVATE_MAX_S = grace, most
    m.activate_landed_modules("proof", p)
    return calls, p
calls, p = play({"a": landed, "b": clean}, grace=60)
assert calls == ["migrated", "restart"] and p.steps[-1] == ("Activation", "Done"), (calls, p.steps)
calls, p = play({"a": landed, "b": clean}, grace=60, selfrestart=True)
assert calls == [] and p.steps[-1] == ("Activation", "Done"), (calls, p.steps)
calls, p = play({"a": clean})
assert calls == [] and p.steps[-1] == ("Activation", "Done")
calls, p = play({"a": "booting"}, most=60)
assert calls == [] and p.steps[-1] == ("Activation", "Skipped") and p.actions
PY2
for op in op_create op_update op_start; do
  sed -n "/^def $op(/,/^def /p" "$HERE/../share/instances.py" | grep -q '^    activate_landed_modules(name, progress)$' && ok "$op loads the modules its default install landed" || bad "$op activation" ""
done
# follow-images (memex-local update, after moving the node's images): every running instance migrates, then restarts.
: > "$IX/kubectl.log"
OUT="$(ix "$CLI" instances follow-images 2>&1)"; RC=$?
W="$(grep -n 'get job memex-migration-2' "$IX/kubectl.log" | head -1 | cut -d: -f1)"; RR="$(grep -n 'rollout restart' "$IX/kubectl.log" | head -1 | cut -d: -f1)"
[ "$RC" = 0 ] && [ -n "$W" ] && [ -n "$RR" ] && [ "$W" -lt "$RR" ] && ok "instances follow-images: the running instance is migrated, then restarted" || bad "follow-images" "rc=$RC $OUT $(cat "$IX/kubectl.log")"
grep -q 'instances_exec follow-images' "$CLI" && ok "memex-local update hands every further instance to follow-images after it moved the images" || bad "update → follow-images" ""
# follow-first: the first instance moved on by itself (its in-pod self-update onto an explicit tag) — the executor files an
# ordinary update for every running instance that still runs another image (control triage 2026-12-06: one instance sat
# on a stale :latest under IfNotPresent while the first ran 4.0.15031, and every package was refused for its floor).
rm -f "$IXB"/jobs/*.json
OUT="$(ix "$CLI" instances follow-first 2>&1)"
case "$OUT" in *"every running instance runs the first instance's image"*) [ -z "$(ls "$IXB/jobs" 2>/dev/null)" ] && ok "follow-first: the same image as the first instance → nothing is filed" || bad "follow same image filed" "$(ls "$IXB/jobs")" ;; *) bad "follow same image" "$OUT" ;; esac
OUT="$(ix FAKE_FIRST_IMAGE=ghcr.io/systemorph/memex-portal-ai:4.0.15031 "$CLI" instances follow-first 2>&1)"
FJ=""; for f in "$IXB"/jobs/local-instance-proof-follow-*.json; do [ -f "$f" ] && { FJ="$(basename "$f")"; break; }; done
[ -n "$FJ" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["operation"]=="update" and d["name"]=="proof" and d["requestedBy"]=="memex-local" and d["schema"]==1 and d["jobId"]+".json"==sys.argv[2] else 1)' "$IXB/jobs/$FJ" "$FJ" \
  && ok "follow-first: an instance on another image than the first's gets an ordinary update job filed (requestedBy memex-local)" || bad "follow job filed" "$OUT $(ls "$IXB/jobs")"
ix FAKE_FIRST_IMAGE=ghcr.io/systemorph/memex-portal-ai:4.0.15031 "$CLI" instances follow-first >/dev/null 2>&1
FN=0; for f in "$IXB"/jobs/local-instance-proof-follow-*.json; do [ -f "$f" ] && FN=$((FN + 1)); done; [ "$FN" = 1 ] && ok "…and none is filed twice while one is waiting" || bad "follow job duplicated" "$(ls "$IXB/jobs")"
: > "$IX/helm.log"; ix FAKE_FIRST_IMAGE=ghcr.io/systemorph/memex-portal-ai:4.0.15031 "$CLI" instances agent run-once >"$IX/agent.out" 2>&1
case "$(res "${FJ%.json}")" in "Succeeded|"*) python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); sys.exit(0 if v["portal"]["image"].endswith(":4.0.15031") else 1)' "$ST/values.json" \
  && ok "the executor runs it like any update: the instance is re-rendered onto the first instance's explicit image, migrated, restarted" || bad "follow update image" "$(cat "$ST/values.json")" ;;
  *) bad "follow update ran" "$(res "${FJ%.json}") $(cat "$IX/agent.out")" ;; esac
rm -f "$IXB"/jobs/*.json
OUT="$(ix FAKE_FIRST_UNREADABLE=1 "$CLI" instances follow-first 2>&1)"
[ -z "$(ls "$IXB/jobs" 2>/dev/null)" ] && ok "follow-first: the first instance's image unreadable → nothing is filed (never a guess onto a fallback tag)" || bad "follow unreadable filed" "$(ls "$IXB/jobs")"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["stopped"]=True; json.dump(d,open(p,"w"))' "$ST/spec.json"
ix FAKE_FIRST_IMAGE=ghcr.io/systemorph/memex-portal-ai:4.0.16000 "$CLI" instances follow-first >/dev/null 2>&1
[ -z "$(ls "$IXB/jobs" 2>/dev/null)" ] && ok "a stopped instance gets no follow job (it follows at its start)" || bad "follow stopped filed" "$(ls "$IXB/jobs")"
python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["stopped"]=False; json.dump(d,open(p,"w"))' "$ST/spec.json"
grep -q 'follow_first()' <<<"$(awk '/^def agent\(once\):/,/^def exec_job/' "$HERE/../share/instances.py")" && ok "the executor's loop runs follow-first while idle (every MEMEX_INSTANCES_FOLLOW_S)" || bad "agent loop follow" ""
touch "$IX/ns-exists"
job local-instance-proof2-create-a "$(J local-instance-proof2-create-a create proof ",\"spec\":$SPEC")"; runonce
case "$(res local-instance-proof2-create-a)" in "Refused|"*"already exists"*) ok "creating a name that exists is Refused" ;; *) bad "duplicate create" "$(res local-instance-proof2-create-a)" ;; esac
job local-instance-proof-remove-b "$(J local-instance-proof-remove-b remove proof ',"confirm":"proof"')"; runonce
case "$(res local-instance-proof-remove-b)" in "Succeeded|"*) ;; *) bad "remove" "$(res local-instance-proof-remove-b)" ;; esac
grep -q 'registry claim' "$IXB/results/local-instance-proof-remove-b.json" && grep -q 'delete namespace memex-proof' "$IX/kubectl.log" && [ ! -d "$ST" ] \
  && ok "remove deletes the namespace and the instance's state, and says the registry claim is not released" || bad "remove effects" "$(cat "$IXB/results/local-instance-proof-remove-b.json")"
rm -f "$IX/ns-exists"
# Capacity: a VM with 1.5 CPU left refuses a 2-CPU instance, naming the numbers.
job local-instance-big-create-a "$(J local-instance-big-create-a create big ",\"spec\":${SPEC/proof.mac/big.mac}")"
ix FAKE_ALLOC_CPU=2 FAKE_REQ_CPU=500m "$CLI" instances agent run-once >/dev/null 2>&1
case "$(res local-instance-big-create-a)" in "Refused|not enough room"*"free 1.50 CPU"*"needs 2 CPU"*) ok "capacity: a create the VM has no room for is Refused, naming the numbers" ;; *) bad "capacity" "$(res local-instance-big-create-a)" ;; esac
[ ! -d "$IX/home/.memex-local/instance-state/big" ] && ok "a refused create leaves no state behind" || bad "refused create left state" ""
# The CLI refuses the same things directly.
OUT="$(ix "$CLI" instances remove proof 2>&1)"; RC=$?
[ "$RC" = 3 ] && ok "the CLI refuses a remove with no --confirm (exit 3)" || bad "cli remove" "rc=$RC $OUT"
# The bridge layer: the first instance only.
ix MEMEX_LOCAL_LIB=1 bash -c '. "$0"; write_instances_layer' "$CLI" 2>/dev/null
IF="$IX/home/.memex-local/instances-host.yaml"
grep -q 'Hosting__LocalInstances__Root: "/host-instances"' "$IF" && grep -q 'Hosting__LocalInstances__Machine: "mac-1"' "$IF" \
  && grep -q 'name: host-instances' "$IF" && grep -q "path: \"$IXB\"" "$IF" && grep -q 'mountPath: "/host-instances"' "$IF" \
  && grep -q 'name: backlease-readings' "$IF" && grep -q 'mountPath: /host-readings, readOnly: true' "$IF" \
  && ok "the first instance's bridge layer: the RW mount at /host-instances, the three keys, and the back-lease readings volume restated (a later -f replaces extraVolumes)" || bad "bridge layer" "$(cat "$IF")"
HD="$(awk '/^helm_deploy\(\) \{/,/^}$/' "$CLI")"
grep -q 'mode_args+=(-f "$INSTANCES_FILE")' <<<"$HD" && [ "$(grep -n 'mode_args+=(-f "$BACKLEASE_FILE")' <<<"$HD" | cut -d: -f1)" -lt "$(grep -n 'mode_args+=(-f "$INSTANCES_FILE")' <<<"$HD" | cut -d: -f1)" ] \
  && ok "helm_deploy layers the bridge on the first instance, after back-lease" || bad "bridge in helm_deploy" ""
# share/boot-progress.py — the terminal's reading of the portal's /_boot/progress (what changed between
# two readings, the heartbeat with the ETA, errors, the ready line); pure, so its self-test needs no cluster.
OUT="$(python3 -I "$HERE/../share/boot-progress.py" --self-test 2>&1)" && ok "boot-progress.py prints phases, landed modules, errors and the ETA heartbeat from the portal's own report" || bad "boot-progress.py self-test" "$OUT"
grep -q 'instances-host' "$HERE/../share/instances.py" && bad "instances.py names the bridge layer" "" || ok "a created instance never gets the bridge layer (instances.py does not know it)"
grep -c 'ensure_instances_agent  ' "$CLI" | grep -qx 2 && ok "up and update install the executor agent (registry mode)" || bad "agent install" "$(grep -n ensure_instances_agent "$CLI")"

# THE BUILD HOST'S SIZE through the bridge (MeshWeaver.Plugins Hosting/BuildHostSize §2): the `buildhost` operation and the
# inventory's buildHost block, against a stand-in memex-local (what it was asked, and the apply outcome FAKE_APPLY says).
cat > "$IX/stubs/memex-local-stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$IX_LOG/memex-local.log"
case "$*" in
  "buildhost settings --json") printf '{"vmCpus":{"value":"8","source":"owner","detail":"owner setting (~/.memex-local/buildhost-settings)","valid":true},"maxRunners":{"value":"2","source":"fleet","detail":"fleet default (com.memex.local BuildMaxRunnersMacMini)","valid":true}}\n' ;;
  "buildhost set "*) echo "ok build host setting $3 = $4" ;;
  "buildhost apply --resize")
    case "${FAKE_APPLY:-ok}" in
      ok) echo "==> Resizing the build VM 16 CPU / 17 GiB / 120 GiB disk → 8 / 17 / 120"; echo " ok  the resized build VM's k3s is healthy: NRestarts=0"; echo " ok  runners sized: up to 4 stage containers at once" ;;
      noop) echo " ok  build VM 8 CPU / 17 GiB covers the plan"; echo " ok  runners sized: up to 4 stage containers at once" ;;
      rollback) echo "==> Resizing the build VM 16 CPU → 8"; echo "warn the resized build VM's k3s is NOT healthy (NRestarts=3)" >&2
                echo "err  buildhost: the resize was ROLLED BACK — k3s did not stay up with the new profile; it runs again on the previous one (NRestarts=0)" >&2; exit 1 ;;
      fail) echo "err  buildhost: helm could not size the release build-host" >&2; exit 1 ;;
    esac ;;
esac
exit 0
EOF
cat > "$IX/stubs/colima" <<'EOF'
#!/usr/bin/env bash
if [ "$*" = "list --json" ]; then
  echo '{"name":"default","cpus":8,"memory":17179869184,"disk":107374182400}'
  echo '{"name":"build","cpus":8,"memory":18253611008,"disk":128849018880}'
fi
exit 0
EOF
chmod +x "$IX/stubs/memex-local-stub" "$IX/stubs/colima"
mkdir -p "$IX/home/.memex-local/buildhost-follow/build"
printf 'buildHosts:\n  mac: {minReplicas: 0, maxReplicas: 1}\n  resources:\n    requests: {cpu: "7500m", memory: "9Gi"}\n    limits: {cpu: "8", memory: "13Gi"}\n' > "$IX/home/.memex-local/buildhost-follow/build/sizing.yaml"
# (MEMEX_COLIMA_BIN: memex-local's tool resolver puts its own colima ahead of PATH, so the stand-in is named explicitly)
bh() { ix MEMEX_LOCAL_BIN="$IX/stubs/memex-local-stub" MEMEX_COLIMA_BIN="$IX/stubs/colima" "$@" "$CLI" instances agent run-once >"$IX/agent.out" 2>&1; }
BJ() { printf '{"schema":1,"jobId":"%s","operation":"buildhost","name":null,"requestedBy":"owner1","requestedAt":"2026-11-15T12:00:00Z","spec":%s}' "$1" "$2"; }
: > "$IX/memex-local.log"
job buildhost-a "$(BJ buildhost-a '{"vmCpus":"3","maxRunners":"2"}')"
job buildhost-b "$(BJ buildhost-b '{"vmCpus":"auto","maxRunners":"100"}')"
job buildhost-c "$(BJ buildhost-c '{"vmCpus":"8","maxRunners":"2; rm -rf /"}')"
job buildhost-d "$(printf '{"schema":1,"jobId":"buildhost-d","operation":"buildhost","name":"proof","requestedBy":"owner1","spec":{"vmCpus":"8","maxRunners":"2"}}')"
job buildhost-e "$(BJ buildhost-e '{"vmCpus":"8","maxRunners":"2","disk":"999"}')"
bh
for c in "buildhost-a|below one runner's 4 CPU" "buildhost-b|not auto or a whole number from 1 to 99" "buildhost-c|not auto or a whole number" \
         "buildhost-d|carries no name" "buildhost-e|unknown fields"; do
  id="${c%%|*}"; want="${c#*|}"; r="$(res "$id")"
  case "$r" in "Refused|"*"$want"*) ok "buildhost: a size the executor would not apply is Refused with its reason: $id ($want)" ;; *) bad "buildhost refusal $id" "got '$r' — $(cat "$IX/agent.out")" ;; esac
done
grep -q '^buildhost set \|^buildhost apply' "$IX/memex-local.log" && bad "a refused buildhost job reached memex-local" "$(cat "$IX/memex-local.log")" || ok "buildhost: a refused job runs nothing on the Mac"
: > "$IX/memex-local.log"
job buildhost-ok "$(BJ buildhost-ok '{"vmCpus":8,"maxRunners":"auto"}')"; bh
python3 - "$IXB/results/buildhost-ok.json" "$IX/memex-local.log" <<'PY2' && ok "buildhost: Succeeded — set vm-cpus 8, set max-runners auto, then apply --resize; steps set, resize, k3s healthy, runners sized" || bad "buildhost ok" "$(cat "$IXB/results/buildhost-ok.json" "$IX/memex-local.log" "$IX/agent.out" 2>/dev/null)"
import json, sys
d = json.load(open(sys.argv[1])); calls = [l for l in open(sys.argv[2]).read().splitlines() if not l.startswith("buildhost settings")]
assert d["status"] == "Succeeded" and d["operation"] == "buildhost" and d["name"] is None, d
assert calls == ["buildhost set vm-cpus 8", "buildhost set max-runners auto", "buildhost apply --resize"], calls
st = {s["name"]: s["status"] for s in d["steps"]}
assert st == {"Validate": "Done", "set": "Done", "resize": "Done", "k3s healthy": "Done", "runners sized": "Done"}, st
assert any("runners sized" in l for l in d["log"]), d["log"]
assert "resized" in d["message"], d["message"]
PY2
job buildhost-noop "$(BJ buildhost-noop '{"vmCpus":"8","maxRunners":"2"}')"; bh FAKE_APPLY=noop
python3 - "$IXB/results/buildhost-noop.json" <<'PY2' && ok "buildhost: a size the VM already has restarts nothing (resize Skipped) and still sizes the runners" || bad "buildhost noop" "$(cat "$IXB/results/buildhost-noop.json")"
import json, sys
d = json.load(open(sys.argv[1])); st = {s["name"]: s["status"] for s in d["steps"]}
assert d["status"] == "Succeeded" and st["resize"] == "Skipped" and st["k3s healthy"] == "Skipped" and st["runners sized"] == "Done", (d["status"], st)
PY2
job buildhost-rb "$(BJ buildhost-rb '{"vmCpus":"8","maxRunners":"2"}')"; bh FAKE_APPLY=rollback
case "$(res buildhost-rb)" in "Failed|"*"ROLLED BACK"*"previous profile"*) ok "buildhost: a resize k3s did not survive ends Failed, naming the rollback" ;; *) bad "buildhost rollback" "$(res buildhost-rb) — $(cat "$IXB/results/buildhost-rb.json")" ;; esac
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); st={s["name"]:s["status"] for s in d["steps"]}; assert st["resize"]=="Failed" and st["k3s healthy"]=="Failed", st' "$IXB/results/buildhost-rb.json" \
  && ok "buildhost: the rolled-back run's steps say resize Failed, k3s healthy Failed" || bad "rollback steps" "$(cat "$IXB/results/buildhost-rb.json")"
job buildhost-f "$(BJ buildhost-f '{"vmCpus":"8","maxRunners":"2"}')"; bh FAKE_APPLY=fail
case "$(res buildhost-f)" in "Failed|"*"helm could not size"*) ok "buildhost: a failed apply ends Failed with its last line" ;; *) bad "buildhost fail" "$(res buildhost-f)" ;; esac
python3 - "$IXB/inventory.json" <<'PY2' && ok "inventory.json: buildHost {vm {cpu, memoryGi, diskGi}, runners {min, max, cpu}, settings {vmCpus, maxRunners} with value and source}" || bad "inventory buildHost" "$(cat "$IXB/inventory.json")"
import json, sys
b = json.load(open(sys.argv[1]))["buildHost"]
assert b["vm"] == {"cpu": 8, "memoryGi": 17.0, "diskGi": 120.0}, b["vm"]
assert b["runners"] == {"min": 0, "max": 1, "cpu": 8}, b["runners"]
assert b["settings"]["vmCpus"]["value"] == "8" and b["settings"]["vmCpus"]["source"] == "owner", b["settings"]
assert b["settings"]["maxRunners"]["value"] == "2" and b["settings"]["maxRunners"]["source"] == "fleet", b["settings"]
PY2
rm -f "$IX/stubs/colima" "$IX/home/.memex-local/buildhost-follow/build/sizing.yaml"
ix MEMEX_LOCAL_BIN="$IX/nowhere" MEMEX_COLIMA_BIN="$IX/stubs/colima" "$CLI" instances agent run-once >/dev/null 2>&1
python3 -c 'import json,sys; b=json.load(open(sys.argv[1]))["buildHost"]; assert b == {"vm": None, "runners": None, "settings": None}, b' "$IXB/inventory.json" \
  && ok "inventory.json: a build host nothing could read is null in each part, never 0 or false" || bad "inventory buildHost unmeasured" "$(cat "$IXB/inventory.json")"
# THE MARKERS op_buildhost reads from `buildhost apply` are pinned here against memex-local's own wording: if apply's
# text drifts, this goes red instead of a completed resize being reported as Skipped or a rollback losing its reason.
for m in "Resizing the build VM" "k3s is healthy" "the resize was ROLLED BACK" "runners sized" "sizing is written"; do
  grep -qF "$m" "$CLI" && grep -qF "$m" "$HERE/../share/instances.py" || bad "buildhost marker '$m' is in both memex-local's apply and instances.py" "$(grep -cF "$m" "$CLI") in memex-local"
done
ok "buildhost: every marker the executor reads from 'buildhost apply' is memex-local's own wording (pinned)"
# instances_exec calls THIS memex-local back ($0 made absolute), never whichever one PATH finds first.
grep -q 'case "\$0" in' <<<"$(sed -n '/^instances_exec() {/,/^}/p' "$CLI")" && ok "instances_exec hands the executor this memex-local (\$0), not PATH's" || bad "MEMEX_LOCAL_BIN from \$0" ""
OUT="$(ix "$CLI" instances buildhost 2>&1)"; RC=$?
[ "$RC" = 2 ] && grep -q 'memex-local buildhost set' <<<"$OUT" && ok "the CLI points 'instances buildhost' at 'memex-local buildhost set' (exit 2)" || bad "cli buildhost" "rc=$RC $OUT"
S2="$(mktemp -d)"; printf 'vm-cpus=8\nmax-runners=2"x\n' > "$S2/buildhost-settings"
OUT="$(env MEMEX_LOCAL_HOME="$S2" HOME="$S2" MEMEX_HOST_MODEL="Mac Studio" "$CLI" buildhost settings --json 2>&1)"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["vmCpus"]=={"value":"8","source":"owner","detail":d["vmCpus"]["detail"],"valid":True} and d["maxRunners"]["valid"] is False and d["maxRunners"]["value"]=="invalid", d' "$OUT" \
  && ok "buildhost settings --json: value, source and validity per setting, an unsafe value never echoed" || bad "settings --json" "$OUT"
rm -rf "$S2" "$IX"

echo "── back-lease sampler: host.ownerCpuPercent is the owner's CPU over the interval (Hosting/BackLease §14.5) ──"
OC="$(mktemp -d)"; mkdir -p "$OC/stubs" "$OC/dir" "$OC/home/.colima/_lima/colima-build" "$OC/home/.colima/_lima/colima"
: > "$OC/home/.colima/_lima/colima-build/disk"; : > "$OC/home/.colima/_lima/colima/disk"
# the build VM is pid 20 (holds the build profile's disk), the portal VM pid 21 (the default profile's)
printf '#!/bin/bash\n[ "$1" = -t ] && case "$2" in */colima-build/disk) echo 20 ;; */_lima/colima/disk) echo 21 ;; esac\n' > "$OC/stubs/lsof"; chmod +x "$OC/stubs/lsof"
printf '#!/bin/bash\ncat "%s/ps.now"\n' "$OC" > "$OC/stubs/fakeps"; chmod +x "$OC/stubs/fakeps"
SAMPLER="$HERE/../share/backlease-sampler.sh"
oc() { env PATH="$OC/stubs:$PATH" HOME="$OC/home" COLIMA_HOME= MEMEX_LOCAL_HOME="$OC/none" MEMEX_LOCAL_SHARE= MEMEX_BUILD_PRIO_SCRIPT="${OC_GOV-$GOV}" \
  MEMEX_BACKLEASE_DIR="$OC/dir" MEMEX_BACKLEASE_INTERVAL=30 MEMEX_SAMPLER_PS="$OC/stubs/fakeps" MEMEX_SAMPLER_NOW="$1" MEMEX_BACKLEASE_SAMPLER_LIB=1 \
  bash -c '. "$0"; owner_cpu' "$SAMPLER"; }
printf '  0 1:00.00 kernel_task\n  10 0:10.00 /Applications/Safari\n  20 1:00:00.00 VZ build\n  21 30:00.00 VZ portal\n  30 0:05.00 /opt/homebrew/bin/ollama serve\n  31 0:05.00 /opt/homebrew/Cellar/ollama/0.40.14/libexec/lib/ollama/llama-server --model x\n' > "$OC/ps.now"
[ -z "$(oc 1000)" ] && ok "the first sample reports NO ownerCpuPercent (absent, never a guess)" || bad "first sample" "$(oc 1000)"
# 30 s later: Safari +30 s CPU (100 %), a new owner process +15 s (50 %); the VMs, Ollama and kernel_task all busy
printf '  0 9:00.00 kernel_task\n  10 0:40.00 /Applications/Safari\n  11 0:15.00 /usr/bin/make\n  20 2:00:00.00 VZ build\n  21 45:00.00 VZ portal\n  30 1:05.00 /opt/homebrew/bin/ollama serve\n  31 9:05.00 /opt/homebrew/Cellar/ollama/0.40.14/libexec/lib/ollama/llama-server --model x\n' > "$OC/ps.now"
[ "$(oc 1030)" = 150 ] && ok "ownerCpuPercent = the owner's CPU-time delta over the interval, excluding Ollama (serve + llama-server), both VMs and kernel_task" || bad "ownerCpuPercent value" "$(oc 1030)"
[ -z "$(oc 1200)" ] && ok "a gap longer than three intervals reports nothing (a stale window is not a reading)" || bad "stale gap" "$(oc 1200)"
[ -z "$(OC_GOV="$OC/missing.sh" oc 1230)" ] && ok "no governor library to measure with → the field is absent" || bad "no governor" ""
# the splice: only into a JSON object — a degraded host reading stays valid JSON
osp() { env HOSTJSON="$1" MEMEX_BACKLEASE_DIR="$OC/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_host() { printf "%s" "$HOSTJSON"; }; owner_cpu() { printf 150; }; host_cpu() { :; }; net_rate() { :; }
  sample_models() { printf "[]"; }; sample_vm() { printf null; }; colima() { return 1; }; curl() { return 1; }; sw_vers() { echo 1; }; system_profiler() { :; }
  OUT="$1"; write_sample; cat "$OUT"' "$SAMPLER" "$OC/out.json"; }
osp '{"cores":2}' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["host"]=={"cores":2,"ownerCpuPercent":150}' 2>/dev/null \
  && ok "ownerCpuPercent is spliced into the host object" || bad "splice into object" "$(osp '{"cores":2}')"
osp 'null' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["host"] is None' 2>/dev/null \
  && ok "a degraded (non-object) host reading stays valid JSON — nothing is spliced into it" || bad "splice into null" "$(osp null)"
# a baseline that cannot be rotated is no reading, and the stamp never runs ahead of the baseline it measures from
rm -f "$OC/dir/owner-cpu."*; printf '  10 0:50.00 /Applications/Safari\n' > "$OC/ps.now"
oc 2000 >/dev/null; chmod 555 "$OC/dir"; r1="$(oc 2030)"; chmod 755 "$OC/dir"
printf '  10 1:50.00 /Applications/Safari\n' > "$OC/ps.now"
r2="$(oc 2060)"
[ -z "$r1" ] && [ "$r2" = 100 ] && ok "a failed baseline rotation reports nothing, and the next reading divides by the baseline's own age (100 %, never doubled)" || bad "rotation failure" "r1=$r1 r2=$r2"
OUT="$(MEMEX_BACKLEASE_SAMPLER_LIB=1 MEMEX_BACKLEASE_DIR="$OC/dir" bash "$SAMPLER" 2>&1)"; RC=$?
[ "$RC" = 2 ] && case "$OUT" in *"for sourcing only"*) true ;; *) false ;; esac \
  && ok "library mode fails CLOSED: executed with the variable set, the sampler stops loudly instead of sampling" || bad "lib guard fails open" "rc=$RC $OUT"
rm -rf "$OC"

echo "── back-lease sampler: host.cpuPercent and the network rate (Hosting/FleetMetricHistory) ──"
NR="$(mktemp -d)"; mkdir -p "$NR/dir"
SAMPLER="$HERE/../share/backlease-sampler.sh"
printf 'Processes: 1 total\nCPU usage: 10.00%% user, 5.00%% sys, 85.00%% idle \nProcesses: 1 total\nCPU usage: 30.50%% user, 7.25%% sys, 62.25%% idle \n' > "$NR/top.out"
hc() { env MEMEX_BACKLEASE_DIR="$NR/dir" MEMEX_SAMPLER_TOP="cat $1" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; host_cpu' "$SAMPLER"; }
[ "$(hc "$NR/top.out")" = 37.8 ] && ok "cpuPercent = 100 − idle of the SECOND top sample (a delta, never the boot average)" || bad "cpuPercent" "$(hc "$NR/top.out")"
printf 'garbage\n' > "$NR/top.bad"
[ -z "$(hc "$NR/top.bad")" ] && ok "an unparseable top reports no cpuPercent (absent, never 0)" || bad "cpu garbage" "$(hc "$NR/top.bad")"
ns() { # $1 = now, $2 = en0 Ibytes, $3 = en0 Obytes
  printf 'Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll\nlo0   16384 <Link#1>                       9     0      99999        9     0      99999     0\nen0   1500  <Link#11>   aa:bb:cc:dd:ee:ff  100   0  %s  100   0  %s  0\nen0   1500  192.168.1     192.168.1.10   100   0  555  100   0  555  -\nen1   1500  <Link#12>   aa:bb:cc:dd:ee:00  1     0  1000  1   0  2000  0\nutun0 1380  <Link#20>                      5     0      77777        5     0      77777     0\n' "$2" "$3" > "$NR/netstat.out"
  env MEMEX_BACKLEASE_DIR="$NR/dir" MEMEX_BACKLEASE_INTERVAL=30 MEMEX_SAMPLER_NOW="$1" MEMEX_SAMPLER_NETSTAT="cat $NR/netstat.out" MEMEX_BACKLEASE_SAMPLER_LIB=1 \
    bash -c '. "$0"; net_rate' "$SAMPLER"; }
[ -z "$(ns 1000 1000000 500000 2>&1)" ] && ok "the first network sample reports nothing (no window yet), and says nothing on stderr" || bad "net first" "$(ns 1000 1000000 500000 2>&1)"
[ "$(ns 1030 4000000 1100000)" = "100000 20000" ] && ok "netIn/Out = the en* link-level byte delta over the interval (loopback, utun and address rows excluded)" || bad "net rate" "$(ns 1030 4000000 1100000)"
[ -z "$(ns 1200 5000000 1200000)" ] && ok "a gap longer than three intervals reports nothing" || bad "net gap" "$(ns 1200 5000000 1200000)"
[ -z "$(ns 1230 100 100)" ] && ok "a counter that went backwards (reboot, reset) reports nothing, never a negative rate" || bad "net reset" "$(ns 1230 100 100)"
[ "$(ns 1260 3100 2100)" = "100 67" ] && ok "after a reset the next window measures again" || bad "net after reset" "$(ns 1260 3100 2100)"
ws() { env HOSTJSON="$1" MEMEX_BACKLEASE_DIR="$NR/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_host() { printf "%s" "$HOSTJSON"; }; owner_cpu() { :; }; host_cpu() { printf 12.5; }; net_rate() { printf "100 200"; }
  sample_models() { printf "[]"; }; sample_vm() { printf null; }; colima() { return 1; }; curl() { return 1; }; sw_vers() { echo 1; }; system_profiler() { :; }
  OUT="$1"; write_sample; cat "$OUT"' "$SAMPLER" "$NR/out.json"; }
ws '{"cores":2}' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["host"]=={"cores":2,"cpuPercent":12.5,"netInBytesPerSec":100,"netOutBytesPerSec":200}' 2>/dev/null \
  && ok "cpuPercent and the network rate are spliced into the host object" || bad "net/cpu splice" "$(ws '{"cores":2}')"
ws 'null' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["host"] is None' 2>/dev/null \
  && ok "a degraded host reading stays valid JSON with the new fields too" || bad "net/cpu splice into null" "$(ws null)"
wsj() { env HOSTJSON='{"cores":2}' NET="$1" MEMEX_BACKLEASE_DIR="$NR/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_host() { printf "%s" "$HOSTJSON"; }; owner_cpu() { :; }; host_cpu() { :; }; net_rate() { printf "%s" "$NET"; }
  sample_models() { printf "[]"; }; sample_vm() { printf null; }; colima() { return 1; }; curl() { return 1; }; sw_vers() { echo 1; }; system_profiler() { :; }
  OUT="$1"; write_sample; cat "$OUT"' "$SAMPLER" "$NR/out.json"; }
bad_net=0; for v in '1 2junk' 'x 2' '1 ' ' 2' '12'; do
  wsj "$v" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["host"]=={"cores":2}' 2>/dev/null || bad_net=1
done
[ "$bad_net" = 0 ] && ok "a malformed network reading (non-numeric, half-empty, one token) splices nothing and the JSON stays valid" || bad "net guard" "$(wsj '1 2junk')"
rm -rf "$NR"

echo "── back-lease sampler: versions — memex-local's keg and the build host's set (Hosting MachineReadings.Versions) ──"
VR="$(mktemp -d)"; mkdir -p "$VR/stubs" "$VR/dir"
SAMPLER="$HERE/../share/backlease-sampler.sh"
# kubectl stub: answers for the build profile's context (the value in $VR/bh) and for the bare `colima` context
# of MEMEX_BUILD_PROFILE=default (the value in $VR/bh.default); any other context fails
printf '#!/bin/bash\ncase " $* " in *" --context colima-build "*) cat "%s/bh" 2>/dev/null ;; *" --context colima "*) cat "%s/bh.default" 2>/dev/null ;; *) exit 1 ;; esac\n' "$VR" "$VR" > "$VR/stubs/kubectl"; chmod +x "$VR/stubs/kubectl"
# sv SHARE [PROFILE] — PROFILE is MEMEX_BUILD_PROFILE, empty (→ build) unless given, never the ambient value
sv() { env PATH="$VR/stubs:$PATH" MEMEX_LOCAL_SHARE="$1" MEMEX_BUILD_PROFILE="${2:-}" MEMEX_BACKLEASE_DIR="$VR/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_versions' "$SAMPLER"; }
printf '3.1.12855' > "$VR/bh"
[ "$(sv /opt/homebrew/Cellar/memex-local/0.3.440/libexec/share)" = '{"memex-local":"0.3.440","build-host":"3.1.12855"}' ] \
  && ok "versions carry the keg's memex-local version and the build host's platform-version annotation" || bad "versions" "$(sv /opt/homebrew/Cellar/memex-local/0.3.440/libexec/share)"
[ "$(sv /some/checkout/deploy/homebrew/share)" = '{"build-host":"3.1.12855"}' ] \
  && ok "a share outside a Homebrew keg reports no memex-local version (absent, never the 0.3.0 series constant)" || bad "no keg" "$(sv /some/checkout/deploy/homebrew/share)"
: > "$VR/bh"
[ "$(sv '')" = '{}' ] && ok "no keg and no build host → an empty versions object, still valid JSON" || bad "empty versions" "$(sv '')"
printf '3.1.1"bad' > "$VR/bh"
[ "$(sv '')" = '{}' ] && ok "a value that is not version-shaped is dropped, never spliced into the JSON" || bad "version guard" "$(sv '')"
# a multi-line value whose FIRST line is version-shaped: a line-by-line match would pass it and splice the rest
printf '3.1.12855\n","injected":"x' > "$VR/bh"
[ "$(sv '')" = '{}' ] && ok "a multi-line value is dropped whole, even when its first line is version-shaped" || bad "multi-line version guard" "$(sv '')"
# MEMEX_BUILD_PROFILE=default reads the bare `colima` context, the same rule as memex-local's build_ctx
: > "$VR/bh"; printf '3.1.12900' > "$VR/bh.default"
[ "$(sv '' default)" = '{"build-host":"3.1.12900"}' ] && ok "MEMEX_BUILD_PROFILE=default reads the build host from the bare colima context" || bad "default profile" "$(sv '' default)"
rm -f "$VR/bh.default"
vw() { env PATH="$VR/stubs:$PATH" MEMEX_BUILD_PROFILE= MEMEX_LOCAL_SHARE=/opt/homebrew/Cellar/memex-local/0.3.440/libexec/share MEMEX_BACKLEASE_DIR="$VR/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_host() { printf "{\"cores\":2}"; }; owner_cpu() { :; }; host_cpu() { :; }; net_rate() { :; }
  sample_models() { printf "[]"; }; sample_vm() { printf null; }; colima() { return 1; }; curl() { return 1; }; sw_vers() { echo 1; }; system_profiler() { :; }
  OUT="$1"; write_sample; cat "$OUT"' "$SAMPLER" "$VR/out.json"; }
printf '3.1.12855' > "$VR/bh"
vw | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["versions"]=={"memex-local":"0.3.440","build-host":"3.1.12855"}' 2>/dev/null \
  && ok "the written readings.json carries the versions object" || bad "versions in readings.json" "$(vw)"
rm -rf "$VR"

echo "── back-lease sampler: the build VM's own health reading (a dead build VM is never silent) ──"
BV="$(mktemp -d)"; mkdir -p "$BV/stubs" "$BV/dir" "$BV/home"
SAMPLER="$HERE/../share/backlease-sampler.sh"
# colima stub: `status -p build` exits per $BV/colima (default 0); kubectl stub answers nodes / pods from files, or hangs on $BV/hang
cat > "$BV/stubs/colima" <<EOF
#!/bin/bash
[ -e "$BV/colima.fail" ] && exit 1
exit 0
EOF
cat > "$BV/stubs/kubectl" <<EOF
#!/bin/bash
[ -e "$BV/hang" ] && exec sleep 30
case " \$* " in
  *" get nodes "*) cat "$BV/nodes" 2>/dev/null ;;
  *" get pods "*) cat "$BV/pods" 2>/dev/null ;;
esac
exit 0
EOF
chmod +x "$BV/stubs/colima" "$BV/stubs/kubectl"
bv() { env PATH="$BV/stubs:$PATH" HOME="$BV/home" COLIMA_HOME= MEMEX_BUILD_PROFILE="${1:-}" MEMEX_BACKLEASE_DIR="$BV/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 \
  bash -c '. "$0"; build_vm_health' "$SAMPLER" 2>"$BV/err"; }
[ -z "$(bv)" ] && ok "a Mac with no build VM profile reports no buildvm reading (absent, never ok)" || bad "no build vm" "$(bv)"
mkdir -p "$BV/home/.colima/_lima/colima-build"
printf 'node1   Ready   control-plane   3d   v1.31\n' > "$BV/nodes"; printf 'Running Running' > "$BV/pods"
[ "$(bv)" = ok ] && ok "VM running, node Ready, a runner pod Running → ok" || bad "healthy build vm" "$(bv)"
: > "$BV/colima.fail"
[ "$(bv)" = "the build VM is not running" ] && grep -q "unhealthy" "$BV/err" && ok "a stopped VM is named, and said on stderr (the launchd log)" || bad "vm down" "$(bv)"
rm -f "$BV/colima.fail"
: > "$BV/nodes"
[ "$(bv)" = "the build VM's kube API does not answer or a node is not Ready" ] && ok "colima up but the kube API silent (containerd/k3s dead) → named" || bad "api dead" "$(bv)"
printf 'node1   NotReady   control-plane   3d   v1.31\n' > "$BV/nodes"
[ "$(bv)" = "the build VM's kube API does not answer or a node is not Ready" ] && ok "a NotReady node → named" || bad "node notready" "$(bv)"
printf 'node1   Ready   control-plane   3d   v1.31\n' > "$BV/nodes"; : > "$BV/pods"
[ "$(bv)" = "no build-host runner pod is Running in the build VM" ] && ok "no runner pod Running (runner dead or release missing) → named" || bad "no runner" "$(bv)"
printf 'Pending' > "$BV/pods"
[ "$(bv)" = "no build-host runner pod is Running in the build VM" ] && ok "a Pending-only runner is not Running" || bad "pending runner" "$(bv)"
: > "$BV/hang"
S0=$SECONDS; R="$(bv)"; DT=$((SECONDS - S0))
[ "$R" = "the build VM's kube API does not answer or a node is not Ready" ] && [ "$DT" -lt 25 ] && ok "a hung kubectl is killed at the bound and reported, never waited on" || bad "hang bound" "R=$R dt=$DT"
rm -f "$BV/hang"
[ -z "$(bv default)" ] && ok "MEMEX_BUILD_PROFILE=default has no separate build VM → no reading" || bad "default profile" "$(bv default)"
# a customized COLIMA_HOME: the _lima fallback follows it (review on #421) — the build VM is found there, not missed
mkdir -p "$BV/ch/_lima/colima-build"; printf 'node1   Ready   control-plane   3d   v1.31\n' > "$BV/nodes"; printf 'Running' > "$BV/pods"; rm -rf "$BV/home/.colima"
R="$(env PATH="$BV/stubs:$PATH" HOME="$BV/home" COLIMA_HOME="$BV/ch" MEMEX_BUILD_PROFILE= MEMEX_BACKLEASE_DIR="$BV/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; build_vm_health' "$SAMPLER" 2>/dev/null)"
[ "$R" = ok ] && ok "a build VM found only under \$COLIMA_HOME/_lima is still read (the fallback honours COLIMA_HOME)" || bad "COLIMA_HOME fallback" "$R"
mkdir -p "$BV/home/.colima/_lima/colima-build"
printf 'Running' > "$BV/pods"
bw() { env PATH="$BV/stubs:$PATH" HOME="$BV/home" COLIMA_HOME= MEMEX_BUILD_PROFILE= MEMEX_BACKLEASE_DIR="$BV/dir" MEMEX_BACKLEASE_SAMPLER_LIB=1 bash -c '. "$0"; sample_host() { printf "{\"cores\":2}"; }; owner_cpu() { :; }; host_cpu() { :; }; net_rate() { :; }
  sample_models() { printf "[]"; }; sample_vm() { printf null; }; curl() { return 1; }; sw_vers() { echo 1; }; system_profiler() { :; }
  OUT="$1"; write_sample; cat "$OUT"' "$SAMPLER" "$BV/out.json" 2>/dev/null; }
bw | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["health"]["buildvm"]=="ok"' 2>/dev/null \
  && ok "the written readings.json carries health.buildvm (the heartbeat forwards it)" || bad "buildvm in readings.json" "$(bw)"
: > "$BV/colima.fail"
bw | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["health"]["buildvm"]=="the build VM is not running"' 2>/dev/null \
  && ok "a dead build VM reaches the heartbeat as health.buildvm with the reason" || bad "buildvm failure in readings.json" "$(bw)"
# WHY it is off (MeshWeaver.Deploy#663): control keeps a deliberate pause a warning, and may page only for a VM nobody paused.
pause_is() { bw | python3 -c 'import json,sys; d=json.load(sys.stdin)["health"]; sys.exit(0 if d["buildvm"]=="the build VM is not running" and d["buildvmPause"].startswith(sys.argv[1]) else 1)' "$1" 2>/dev/null; }
[ -e "$BV/colima.fail" ] || : > "$BV/colima.fail"
pause_is ok && ok "a dead build VM nobody paused says so: health.buildvmPause = ok" || bad "no pause" "$(bw)"
for m in .job-builds-paused .job-colima-build-stopped; do
  : > "$BV/home/$m"; pause_is 'paused on purpose: a job on this Mac paused its builds (since 20' && ok "a job's pause marker (~/$m) is reported, with its time" || bad "marker $m" "$(bw)"; rm -f "$BV/home/$m"
done
: > "$BV/home/.job-colima-default-stopped"; pause_is ok && ok "a marker for another VM is no pause of the build VM" || bad "other VM's marker" "$(bw)"; rm -f "$BV/home/.job-colima-default-stopped"
printf '{"state":"stopped","since":"2026-12-24T08:00:00Z","reason":"x"}' > "$BV/dir/buildhost.json"
pause_is 'paused on purpose: the build VM is stopped for an idle-only model' && ok "a VM the governor stopped is a pause" || bad "governor pause" "$(bw)"
printf '{"state":"running","since":"2026-12-24T08:00:00Z","reason":"x"}' > "$BV/dir/buildhost.json"
pause_is ok && ok "…and one it left running is not" || bad "governor running" "$(bw)"; rm -f "$BV/dir/buildhost.json"
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Jobs__Enabled: "false"\n' > "$BV/backlease.yaml"
pause_is 'paused on purpose: this Mac takes no build jobs' && ok "a Mac whose owner turned build jobs off is paused" || bad "jobs off" "$(bw)"
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Jobs__Enabled: "true"\n' > "$BV/backlease.yaml"
pause_is ok && ok "…and one that takes them is not" || bad "jobs on" "$(bw)"
rm -f "$BV/colima.fail"; : > "$BV/home/.job-builds-paused"
bw | python3 -c 'import json,sys; d=json.load(sys.stdin)["health"]; assert d["buildvm"]=="ok" and d["buildvmPause"]=="ok"' 2>/dev/null \
  && ok "a build VM that works reports no pause, whatever marker lies around" || bad "pause on a healthy VM" "$(bw)"
rm -f "$BV/home/.job-builds-paused" "$BV/backlease.yaml"
rm -rf "$BV"

echo "── idle-only models: CI first, a large model only while the build VM is stopped for it (Hosting/BackLease §15.9) ──"
IO="$(mktemp -d)"; mkdir -p "$IO/home" "$IO/stubs"
printf '#!/bin/bash\necho "launchctl $*" >> "%s/launchctl.log"\nexit 0\n' "$IO" > "$IO/stubs/launchctl"; chmod +x "$IO/stubs/launchctl"
io() { env PATH="$IO/stubs:$STUBS:$PATH" HOME="$IO/home" MEMEX_LOCAL_HOME="$IO/home/.memex-local" COLIMA_HOME="$IO/home/.colima" "$@"; }
IOF="$IO/home/.memex-local/backlease.yaml"; ioh() { grep -qF "$1" "$IOF" 2>/dev/null; }
io "$CLI" registry https://memex.example.test --id ci-io >/dev/null 2>&1
# the governor exists for a Mac that takes fleet jobs (CI first): enrolled with a YES to jobs
io "$CLI" backlease enroll --control https://control.example.test --deployment studio-9 --accept-jobs=control.example.test --accept-tokens='*.meshweaver.cloud' --token-models qwen3.8:27b-mlx --residency CH </dev/null >/dev/null 2>&1
OUT="$(io "$CLI" backlease accept tokens --idle-only-models gpt-oss:120b </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && ioh 'Hosting__BackLease__Accept__Tokens__IdleOnlyModels__0: "gpt-oss:120b"' && ioh 'Hosting__BackLease__Accept__Tokens__Models__0: "qwen3.8:27b-mlx"' \
  && ioh 'Hosting__BackLease__Accept__Tokens__Models__1: "gpt-oss:120b"' \
  && ok "accept tokens --idle-only-models declares the model idle-only AND served (the claim names it), the other models kept" || bad "idle-only declaration" "rc=$RC $OUT $(grep Tokens "$IOF")"
case "$OUT" in *"idle-only models: gpt-oss:120b — served only while the build VM is stopped"*) ok "the opt-in summary names the idle-only models and the rule" ;; *) bad "idle-only summary" "$OUT" ;; esac
case "$OUT" in *"no build VM (Colima profile build)"*) [ ! -e "$IO/home/Library/LaunchAgents/com.memex.local.buildhost-idle.plist" ] \
  && ok "with no build profile nothing yields: no idle governor is installed, and that is said" || bad "no profile, no agent" "$OUT" ;; *) bad "no build profile said" "$OUT" ;; esac
mkdir -p "$IO/home/.colima/build"
OUT="$(io "$CLI" backlease accept tokens --idle-only-models gpt-oss:120b </dev/null 2>&1)"
PL="$IO/home/Library/LaunchAgents/com.memex.local.buildhost-idle.plist"
grep -q '<string>buildhost</string>' "$PL" 2>/dev/null && grep -q '<string>idle</string>' "$PL" && grep -q '<string>run</string>' "$PL" \
  && grep -q "<string>$IO/home/.memex-local</string>" "$PL" && grep -q 'launchctl bootstrap gui/[0-9]* .*com.memex.local.buildhost-idle.plist' "$IO/launchctl.log" \
  && ok "with a build profile the launchd agent com.memex.local.buildhost-idle is written and loaded (memex-local buildhost idle run)" || bad "idle agent install" "$OUT / $(cat "$PL" 2>/dev/null)"
command -v plutil >/dev/null 2>&1 && { plutil -lint "$PL" >/dev/null 2>&1 && ok "the idle agent's plist is valid" || bad "idle plist lint" "$(plutil -lint "$PL" 2>&1)"; }
io "$CLI" backlease accept tokens --models qwen3.8:27b-mlx </dev/null >/dev/null 2>&1
ioh 'Tokens__Models__1: "gpt-oss:120b"' && ioh 'IdleOnlyModels__0: "gpt-oss:120b"' && ok "narrowing --models keeps a declared idle-only model served" || bad "models keep idle-only" "$(grep Tokens "$IOF")"
OUT="$(io "$CLI" backlease status </dev/null 2>&1)"
case "$OUT" in *"idle-only models: gpt-oss:120b"*"no build-host state yet"*) ok "backlease status shows the idle-only models and the build host's state" ;; *) bad "status idle line" "$OUT" ;; esac
OUT="$(io "$CLI" backlease accept tokens --idle-only-models 'bad name!' </dev/null 2>&1)" && bad "a bad idle-only model accepted" "$OUT" || ok "an idle-only model that is not a model name is refused"
# withdrawn while the VM is stopped for it: the agent stays to give the VM back first; withdrawn while running: removed
mkdir -p "$IO/home/.memex-local/backlease"; printf '{"state":"stopped","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$IO/home/.memex-local/backlease/buildhost.json"
OUT="$(io "$CLI" backlease accept tokens --idle-only-models none </dev/null 2>&1)"
! ioh 'IdleOnlyModels__0' && [ -e "$PL" ] && grep -q "gives it back to CI first" <<<"$OUT" \
  && ok "--idle-only-models none while the VM is stopped for a model: declaration gone, governor kept to drain and restart the VM" || bad "withdraw while stopped" "$OUT"
OUT="$(io "$CLI" buildhost idle off </dev/null 2>&1)" && bad "idle off while stopped accepted" "$OUT" || ok "buildhost idle off refuses while the VM is stopped for an idle-only model"
printf '{"state":"running","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$IO/home/.memex-local/backlease/buildhost.json"
io "$CLI" backlease accept tokens --idle-only-models none </dev/null >/dev/null 2>&1
[ ! -e "$PL" ] && [ ! -e "$IO/home/.memex-local/backlease/buildhost.json" ] && ok "--idle-only-models none with the VM back: governor removed, no state file (the worker serves none)" || bad "withdraw while running" "$(ls "$IO/home/.memex-local/backlease")"
io "$CLI" backlease enroll --control https://control.example.test --deployment studio-9 --accept-jobs=control.example.test --accept-tokens='*.meshweaver.cloud' --token-models qwen3.8:27b-mlx \
  --token-idle-only-models gpt-oss:120b --residency CH </dev/null >/dev/null 2>&1
ioh 'IdleOnlyModels__0: "gpt-oss:120b"' && ioh 'Tokens__Models__1: "gpt-oss:120b"' && [ -e "$PL" ] \
  && ok "backlease enroll --token-idle-only-models declares it and loads the governor (the same path as accept)" || bad "enroll idle flag" "$(grep Tokens "$IOF")"
printf '{"state":"stopped","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$IO/home/.memex-local/backlease/buildhost.json"
OUT="$(io "$CLI" backlease off </dev/null 2>&1)"
[ ! -e "$IOF" ] && [ -e "$PL" ] && [ -e "$IO/home/.memex-local/backlease/buildhost.json" ] && grep -q "gives it back to CI first" <<<"$OUT" \
  && ok "backlease off while the VM is stopped for a model: the layer goes, the governor stays to restart the VM (it drains with nothing declared)" || bad "off while stopped" "$OUT"
# the owner said NO to jobs (fleet bootstrap 1.14.0 keeps it): no CI to yield to — the governor would START the build VM
# for CI and unload models, so it is removed (even while it holds the VM stopped) and never installed again
OUT="$(io "$CLI" backlease enroll --control https://control.example.test --deployment studio-9 --no-accept-jobs --accept-tokens='*.meshweaver.cloud' \
  --token-models qwen3.8:27b-mlx --token-idle-only-models gpt-oss:120b --residency CH </dev/null 2>&1)"
ioh 'Accept__Jobs__Enabled: "false"' && [ ! -e "$PL" ] && [ ! -e "$IO/home/.memex-local/backlease/buildhost.json" ] && grep -q "takes NO fleet jobs" <<<"$OUT" \
  && ok "jobs NO: the idle governor is removed (state file too, the worker serves no idle-only model) — it would start the build VM for CI" || bad "jobs no keeps governor" "$OUT $(ls "$IO/home/Library/LaunchAgents" 2>&1)"
io "$CLI" backlease accept tokens --idle-only-models gpt-oss:120b </dev/null >/dev/null 2>&1
[ ! -e "$PL" ] && ok "jobs NO: re-declaring idle-only models installs no governor" || bad "jobs no reinstalls governor" "$(cat "$IO/launchctl.log" | tail -2)"

# ── the governor itself: share/buildhost-idle.py against a stub control + Ollama, a stub colima and kubectl ──
IDLE="$HERE/../share/buildhost-idle.py"
python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read(), feature_version=(3, 9))" "$IDLE" && ok "buildhost-idle.py parses at the Python 3.9 grammar (macOS's python3)" || bad "idle py grammar" ""
G="$IO/gov"; mkdir -p "$G/ml/backlease" "$G/colima/build" "$G/bin"
KEY="test-key-not-a-secret-0123"
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\n' "$KEY" > "$G/ml/fleet.yaml"
cat > "$G/server.py" <<'PY'
import hashlib, hmac, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer
d = sys.argv[1]; key = sys.argv[2]
def answer(name):
    seq = json.load(open(os.path.join(d, "scenario.json"))).get(name, [[404, ""]])
    n = os.path.join(d, "n." + name); i = int(open(n).read()) if os.path.exists(n) else 0
    open(n, "w").write(str(i + 1)); return seq[min(i, len(seq) - 1)]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, st, body):
        self.send_response(st); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body.encode())
    def do_GET(self):
        if self.path == "/api/builds/queue?channel=mac": st, b = answer("queue"); self.reply(st, b if isinstance(b, str) else json.dumps(b))
        elif self.path == "/api/ps": st, b = answer("ps"); self.reply(st, b if isinstance(b, str) else json.dumps(b))
        else: self.reply(404, "")
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        rec = {"path": self.path, "body": body, "h": {k.lower(): v for k, v in self.headers.items() if k.lower().startswith("x-")}}
        if self.path == "/api/fleet-models/demand":
            text = "%s\n%s\nPOST /demand\n\n\n%s" % (self.headers.get("X-MeshWeaver-Deployment"), self.headers.get("X-MeshWeaver-Timestamp"), body)
            rec["sigOk"] = hmac.compare_digest(self.headers.get("X-Hub-Signature-256", ""), "sha256=" + hmac.new(key.encode(), text.encode(), hashlib.sha256).hexdigest())
            st, b = answer("demand")
        elif self.path == "/api/generate": st, b = 200, "{}"
        else: st, b = 404, ""
        open(os.path.join(d, "requests.jsonl"), "a").write(json.dumps(rec) + "\n")
        self.reply(st, b if isinstance(b, str) else json.dumps(b))
srv = HTTPServer(("127.0.0.1", 0), H)
open(os.path.join(d, "port"), "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
python3 "$G/server.py" "$G" "$KEY" & GSRV=$!
for _ in $(seq 1 50); do [ -s "$G/port" ] && break; sleep 0.1; done
PORT="$(cat "$G/port" 2>/dev/null)"
printf '#!/bin/bash\necho "colima $*" >> "%s/calls"\nexit "${FAKE_COLIMA_RC:-0}"\n' "$G" > "$G/bin/colima"
printf '#!/bin/bash\necho "kubectl $*" >> "%s/calls"\n[ "$2" = current-context ] && echo colima\nexit 0\n' "$G" > "$G/bin/kubectl"
chmod +x "$G/bin/"*
layer() { printf 'config:\n  memex_portal:\n    Hosting__Deployment: "studio-9"\n    Hosting__ReportTo: "http://127.0.0.1:%s"\n%s' "$PORT" "$1" > "$G/ml/backlease.yaml"; }
DECL='    Hosting__BackLease__Accept__Tokens__IdleOnlyModels__0: "gpt-oss:120b"\n'
layer "$(printf "$DECL")"
scen() { printf '%s' "$1" > "$G/scenario.json"; rm -f "$G"/n.*; }
gov_once() { env PATH="$G/bin:$PATH" MEMEX_LOCAL_HOME="$G/ml" COLIMA_HOME="$G/colima" MEMEX_IDLE_OLLAMA="http://127.0.0.1:$PORT" \
  MEMEX_IDLE_KEY_FILES="$G/ml/fleet.yaml" MEMEX_IDLE_NOW="${NOW:-1763028000}" MEMEX_IDLE_GIVEBACK=600 MEMEX_IDLE_DRAIN_MAX=1800 \
  python3 -I "$IDLE" once 2>&1; }
gstate() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$G/ml/backlease/buildhost.json" 2>/dev/null; }
reset_gov() { rm -f "$G/ml/backlease/buildhost.json" "$G/ml/buildhost-idle.memory.json" "$G/calls" "$G/requests.jsonl"; }
DQ1='{"host":"studio-9","models":{"gpt-oss:120b":{"queued":1,"running":0}}}'
DR1='{"host":"studio-9","models":{"gpt-oss:120b":{"queued":0,"running":1}}}'
D00='{"host":"studio-9","models":{"gpt-oss:120b":{"queued":0,"running":0}}}'
Q0='{"channel":"mac","claimable":0,"running":0,"demand":0}'; Q1='{"channel":"mac","claimable":1,"running":0,"demand":1}'
if [ -n "$PORT" ]; then
  # running → stopped: no CI demand, an idle-only job queued
  reset_gov; scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$DQ1]]}"
  OUT="$(gov_once)"
  [ "$(gstate)" = stopped ] && grep -q '^colima stop -p build$' "$G/calls" && grep -q '^kubectl config use-context colima$' "$G/calls" \
    && ok "running → stopped: no mac demand and a queued idle-only job → colima stop -p build (kubectl context kept), then 'stopped'" || bad "running → stopped" "$OUT / $(cat "$G/calls" 2>/dev/null) / $(gstate)"
  python3 -c 'import json,sys
r = [json.loads(l) for l in open(sys.argv[1]) if "/demand" in l]
assert r and all(x["sigOk"] for x in r), r
x = r[0]; assert x["h"]["x-meshweaver-deployment"] == "studio-9" and x["h"]["x-meshweaver-timestamp"] == "1763028000", x
assert json.loads(x["body"]) == {"host": "studio-9", "models": ["gpt-oss:120b"]}, x' "$G/requests.jsonl" 2>/dev/null \
    && ok "the demand read is signed with the Mac's own key over \"<dep>\\n<ts>\\nPOST /demand\\n\\n\\n<body>\" (verified by the stub control)" || bad "signed demand" "$(cat "$G/requests.jsonl")"
  S="$(env MEMEX_LOCAL_HOME="$G/ml" python3 -I -c 'import importlib.util,sys
s = importlib.util.spec_from_file_location("bi", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
print(repr(m.signed_text("studio-9", "1763028000", "/demand", "{\"host\":\"studio-9\",\"models\":[\"gpt-oss:120b\"]}")))
print(m.sign("a\nb", "k"))' "$IDLE")"
  [ "$(sed -n 1p <<<"$S")" = "'studio-9\\n1763028000\\nPOST /demand\\n\\n\\n{\"host\":\"studio-9\",\"models\":[\"gpt-oss:120b\"]}'" ] \
    && [ "$(sed -n 2p <<<"$S")" = "sha256=$(printf 'a\nb' | openssl dgst -sha256 -hmac k | awk '{ print $NF }')" ] \
    && ok "the signed text has the two empty lines (residency, user) and the signature is sha256=hex(HMAC-SHA256) (checked against openssl)" || bad "signed text" "$S"
  # every file must exist (a missing operand is no pass), and the governor's own output is searched too (review on #293)
  # grep's exit is read whole: 1 = no match is the only pass, 0 = a leak, 2 = an error (an unreadable operand) is no pass
  KL=("$G/ml/buildhost-idle.log" "$G/ml/backlease/buildhost.json" "$G/ml/buildhost-idle.memory.json")
  grep -qF "$KEY" "${KL[@]}"; KRC=$?
  grep -qF "$KEY" <<<"$OUT"; KRO=$?
  if [ "$KRC" = 1 ] && [ "$KRO" = 1 ]; then ok "the key appears in no log, state, memory file or governor output"
  elif [ "$KRC" = 0 ] || [ "$KRO" = 0 ]; then bad "the key leaked" ""
  else bad "key-leak check: grep could not read every file (exit $KRC)" "${KL[*]}"; fi
  python3 -c 'import json,re,sys; d = json.load(open(sys.argv[1])); assert set(d) == {"state","since","reason"} and re.match(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$", d["since"])' "$G/ml/backlease/buildhost.json" \
    && [ -z "$(find "$G/ml/backlease" -name '.*tmp' -print)" ] && grep -q 'os.replace(tmp, path)' "$IDLE" && grep -q 'os.path.dirname(path)' "$IDLE" \
    && ok "the state file is {state, since (ISO-8601 UTC), reason}, written as a temp file in the same directory and renamed — no temp left behind" || bad "atomic state file" "$(cat "$G/ml/backlease/buildhost.json")"
  # stopped → draining → running: CI asks
  : > "$G/calls"; scen "{\"queue\":[[200,$Q1]],\"demand\":[[200,$DR1]]}"
  NOW=1763028060 gov_once >/dev/null
  [ "$(gstate)" = draining ] && ! grep -q '^colima' "$G/calls" && ok "stopped → draining the moment the mac queue has demand; nothing started while a step runs" || bad "stopped → draining" "$(gstate) $(cat "$G/calls")"
  NOW=1763028075 gov_once >/dev/null
  [ "$(gstate)" = draining ] && ! grep -q '^colima' "$G/calls" && ok "draining holds while an idle-only step is still running (never preempted)" || bad "draining holds" "$(gstate) $(cat "$G/calls")"
  scen "{\"queue\":[[200,$Q1]],\"demand\":[[200,$D00]]}"
  NOW=1763028090 gov_once >/dev/null
  python3 -c 'import json,sys
g = [json.loads(json.loads(l)["body"]) for l in open(sys.argv[1]) if "/api/generate" in l]
assert g == [{"model": "gpt-oss:120b", "keep_alive": 0}], g' "$G/requests.jsonl" 2>/dev/null \
    && [ "$(gstate)" = running ] && grep -q '^colima start -p build$' "$G/calls" \
    && ok "draining → running once no idle-only step runs: ONLY the idle-only model unloaded (keep_alive 0), colima start -p build, then 'running'" || bad "draining → running" "$(gstate) $(cat "$G/calls") $(grep generate "$G/requests.jsonl")"
  # a model that does not unload holds the drain: the VM never starts under it (review on #293)
  reset_gov; printf '{"state":"draining","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$G/ml/backlease/buildhost.json"
  printf '{"drainSince":1763028000}' > "$G/ml/buildhost-idle.memory.json"
  scen "{\"queue\":[[200,$Q1]],\"demand\":[[200,$D00]],\"ps\":[[200,{\"models\":[{\"name\":\"gpt-oss:120b\"},{\"name\":\"qwen3.8:27b-mlx\"}]}]]}"
  NOW=1763028100 gov_once >/dev/null
  [ "$(gstate)" = draining ] && ! grep -q '^colima start' "$G/calls" 2>/dev/null && grep -q 'gpt-oss:120b still resident' "$G/ml/buildhost-idle.log" \
    && ok "an idle-only model still resident after the unload keeps the state 'draining': the VM is not started under it" || bad "resident holds drain" "$(gstate) $(cat "$G/calls" 2>/dev/null)"
  scen "{\"queue\":[[200,$Q1]],\"demand\":[[200,$D00]],\"ps\":[[200,{\"models\":[{\"name\":\"qwen3.8:27b-mlx\"}]}]]}"
  NOW=1763028115 gov_once >/dev/null
  [ "$(gstate)" = running ] && grep -q '^colima start -p build$' "$G/calls" \
    && ok "…and once only other models are resident (qwen3.8 is left alone) the VM starts" || bad "resident cleared" "$(gstate)"
  reset_gov; printf '{"state":"draining","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$G/ml/backlease/buildhost.json"
  printf '{"drainSince":1763028000}' > "$G/ml/buildhost-idle.memory.json"
  scen "{\"queue\":[[200,$Q1]],\"demand\":[[200,$D00]],\"ps\":[[200,{\"models\":[{\"name\":\"gpt-oss:120b\"}]}]]}"
  NOW=1763029900 gov_once >/dev/null
  [ "$(gstate)" = running ] && grep -q 'starting the VM anyway, CI first' "$G/ml/buildhost-idle.log" \
    && ok "a model that never unloads holds the drain at most 30 min, then CI wins (logged)" || bad "resident bounded" "$(gstate)"
  # CI first when control cannot answer: the queue 404s, or nothing listens
  reset_gov; scen "{\"queue\":[[404,\"\"]],\"demand\":[[200,$DQ1]]}"
  gov_once >/dev/null
  [ "$(gstate)" = running ] && ! grep -q '^colima stop' "$G/calls" 2>/dev/null && ok "the build queue answering 404: state stays 'running', nothing stops (CI first)" || bad "queue 404" "$(gstate) $(cat "$G/calls" 2>/dev/null)"
  reset_gov; scen "{\"queue\":[[200,$Q0]],\"demand\":[[404,\"\"]]}"
  gov_once >/dev/null
  [ "$(gstate)" = running ] && ! grep -q '^colima' "$G/calls" 2>/dev/null && ok "the demand route answering 404 (a control before 3.1.x): no idle demand, state 'running', nothing stops" || bad "demand 404" "$(gstate)"
  reset_gov; layer "$(printf "$DECL")" ; sed -i.bak "s|127.0.0.1:$PORT|127.0.0.1:1|" "$G/ml/backlease.yaml"
  gov_once >/dev/null
  [ "$(gstate)" = running ] && ! grep -q '^colima' "$G/calls" 2>/dev/null && ok "control unreachable: state 'running', nothing stops" || bad "unreachable" "$(gstate)"
  printf '{"state":"stopped","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$G/ml/backlease/buildhost.json"
  gov_once >/dev/null
  [ "$(gstate)" = draining ] && ok "control unreachable while stopped: the VM is given back to CI (draining) — an unread queue counts as demand" || bad "unreachable while stopped" "$(gstate)"
  layer "$(printf "$DECL")"
  # the re-check right before the stop
  reset_gov; scen "{\"queue\":[[200,$Q0],[200,$Q1]],\"demand\":[[200,$DQ1]]}"
  gov_once >/dev/null
  [ "$(gstate)" = running ] && ! grep -q '^colima stop' "$G/calls" 2>/dev/null && grep -q 'stop cancelled' "$G/ml/buildhost-idle.log" \
    && ok "a mac build queued between the read and the stop cancels the stop (the queue is read again right before colima stop)" || bad "stop recheck" "$(gstate) $(cat "$G/calls" 2>/dev/null)"
  # a failed colima stop leaves it running
  reset_gov; scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$DQ1]]}"
  FAKE_COLIMA_RC=1 gov_once >/dev/null
  [ "$(gstate)" = running ] && grep -q 'ERROR: colima stop' "$G/ml/buildhost-idle.log" && ok "a failed colima stop is logged and the state stays 'running' (never 'stopped' with the VM up)" || bad "stop fails" "$(gstate)"
  # give back after ten minutes without idle-only demand
  reset_gov; scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$DQ1]]}"; gov_once >/dev/null
  scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$DR1]]}"; NOW=1763028500 gov_once >/dev/null
  scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$D00]]}"; NOW=1763029000 gov_once >/dev/null
  [ "$(gstate)" = stopped ] && ok "stopped holds while the model was in use within the last 10 min" || bad "giveback too early" "$(gstate)"
  NOW=1763029101 gov_once >/dev/null
  [ "$(gstate)" = draining ] && ok "stopped → draining after 10 min with no idle-only job queued or running (the VM goes back to CI)" || bad "giveback" "$(gstate)"
  # no queued idle job: nothing stops; no build profile: nothing at all
  reset_gov; scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$D00]]}"; gov_once >/dev/null
  [ "$(gstate)" = running ] && ! grep -q '^colima' "$G/calls" 2>/dev/null && ok "no idle-only job queued: the build VM keeps running for CI" || bad "no idle demand" "$(gstate)"
  reset_gov; rmdir "$G/colima/build"; scen "{\"queue\":[[200,$Q0]],\"demand\":[[200,$DQ1]]}"; gov_once >/dev/null
  ! grep -q '^colima' "$G/calls" 2>/dev/null && [ "$(gstate)" = running ] && ok "no build profile on the Mac: no colima call, the state says 'running'" || bad "no profile" "$(cat "$G/calls" 2>/dev/null)"
  mkdir -p "$G/colima/build"
  # withdrawn while stopped: drains and restarts; nothing declared and no state: no file at all
  printf '{"state":"stopped","since":"2026-11-13T10:00:00Z","reason":"t"}\n' > "$G/ml/backlease/buildhost.json"; layer ""
  gov_once >/dev/null; gov_once >/dev/null
  [ "$(gstate)" = running ] && grep -q '^colima start -p build$' "$G/calls" && ok "a declaration withdrawn while stopped: draining, then the VM starts and the state is 'running'" || bad "withdrawn while stopped" "$(gstate) $(cat "$G/calls")"
  reset_gov; gov_once >/dev/null
  [ ! -e "$G/ml/backlease/buildhost.json" ] && ok "nothing declared and no state: no state file is written (absent = no idle-only model served)" || bad "no decl writes" ""
  printf 'garbage' > "$G/ml/backlease/buildhost.json"
  [ "$(env MEMEX_LOCAL_HOME="$G/ml" python3 -I -c 'import importlib.util,sys
s = importlib.util.spec_from_file_location("bi", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.read_state())' "$IDLE")" = None ] \
    && ok "an unreadable state file reads as no state" || bad "garbage state" ""
else
  bad "the stub control did not start" ""
fi
kill "$GSRV" 2>/dev/null; wait "$GSRV" 2>/dev/null
rm -rf "$IO"

echo "── token slots: the machine's capacity; the owner's ceiling is optional (Hosting/BackLease §14.5) ──"
TS="$(mktemp -d)"; mkdir -p "$TS/home"
printf '#!/bin/bash\nexit 0\n' > "$TS/launchctl"; chmod +x "$TS/launchctl"
ts() { env PATH="$TS:$STUBS:$PATH" HOME="$TS/home" MEMEX_LOCAL_HOME="$TS/home/.memex-local" "$@"; }
TSF="$TS/home/.memex-local/backlease.yaml"; tsh() { grep -qF "$1" "$TSF" 2>/dev/null; }
ts "$CLI" registry https://memex.example.test --id ci-ts >/dev/null 2>&1
ts env MEMEX_PROFILE=mac-studio "$CLI" backlease enroll --control https://control.example.test --deployment studio-1 --accept-tokens='*.meshweaver.cloud' --token-models qwen3.8:27b-mlx --residency CH </dev/null >/dev/null 2>&1
tsh 'Hosting__BackLease__Accept__Tokens__Slots: "2"' && ! tsh 'Tokens__MaxConcurrency' && ! tsh 'Tokens__YieldAtPercent' \
  && ok "a mac-studio with tokens on gets Slots 2 and NO owner ceiling (the whole machine); no YieldAtPercent unless asked" || bad "mac-studio slots" "$(grep Tokens "$TSF")"
ts env MEMEX_PROFILE= MEMEX_HOST_MODEL_NAME="Mac Studio" "$CLI" backlease accept tokens --slots none </dev/null >/dev/null 2>&1
tsh 'Hosting__BackLease__Accept__Tokens__Slots: "2"' && ok "with no profile, Mac Studio hardware is measured as 2 slots" || bad "hardware slots" "$(grep Tokens "$TSF")"
ts env MEMEX_PROFILE= MEMEX_HOST_MODEL_NAME="MacBook Pro" "$CLI" backlease accept tokens --slots none </dev/null >/dev/null 2>&1
! tsh 'Tokens__Slots' && ok "a host nobody measured writes no Slots (the code's default applies)" || bad "no slots on other hosts" "$(grep Tokens "$TSF")"
ts "$CLI" backlease accept tokens --slots 4 --max-concurrency 1 --yield-at 150 </dev/null >/dev/null 2>&1
tsh 'Tokens__Slots: "4"' && tsh 'Tokens__MaxConcurrency: "1"' && tsh 'Tokens__YieldAtPercent: "150"' \
  && ok "--slots (calibrated), --max-concurrency (owner ceiling) and --yield-at are written as given" || bad "slots overrides" "$(grep Tokens "$TSF")"
ts "$CLI" backlease accept tokens --max-concurrency none --yield-at none </dev/null >/dev/null 2>&1
! tsh 'Tokens__MaxConcurrency' && ! tsh 'Tokens__YieldAtPercent' && tsh 'Tokens__Slots: "4"' \
  && ok "'none' clears the owner ceiling and the yield threshold; the calibrated slots stand" || bad "none clears" "$(grep Tokens "$TSF")"
OUT="$(ts "$CLI" backlease accept tokens --slots 40 </dev/null 2>&1)" && bad "40 slots accepted" "$OUT" || ok "slots outside 1–32 are refused"
# a layer from the first opt-in release (tokens on, MaxConcurrency 1 by default, no Slots): update adds the slots and keeps the ceiling
sed -i '' -e '/Tokens__Slots/d' -e 's/Tokens__MaxConcurrency: .*/Tokens__MaxConcurrency: "1"/' "$TSF" 2>/dev/null
grep -q 'Tokens__MaxConcurrency' "$TSF" || printf '    Hosting__BackLease__Accept__Tokens__MaxConcurrency: "1"\n' >> "$TSF"
ts env MEMEX_PROFILE=mac-studio MEMEX_LOCAL_LIB=1 bash -c '. "$0"; backlease_migrate_accept' "$CLI" >/dev/null 2>&1
tsh 'Tokens__Slots: "2"' && tsh 'Tokens__MaxConcurrency: "1"' \
  && ok "update gives a pre-slots layer its measured slots and keeps the recorded ceiling (never widened without the owner)" || bad "pre-slots migration" "$(grep Tokens "$TSF")"
OUT="$(ts "$CLI" backlease accept tokens --yield-at 5 </dev/null 2>&1)" && bad "yield-at 5 accepted" "$OUT" || ok "a yield threshold outside 10–3200 % is refused"
rm -rf "$TS"

echo "── vm network shaper: fleet traffic yields to the owner's network ──"
NS="$HERE/../share/vm-netshape.sh"
NSHOME="$(mktemp -d)"
ns() { env -u MEMEX_NET_UP_KBIT -u MEMEX_NET_DOWN_KBIT -u MEMEX_NET_SHARE_PCT -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT \
  MEMEX_LOCAL_HOME="$NSHOME" MEMEX_NETSHAPE_LIB=1 bash -c 'set -u; . "$0"; shift; "$@"' "$NS" _ "$@"; }
[ "$(ns caps 40000 200000 25 '' '')" = "10000 50000" ] && ok "the caps are the declared share of the measured link, each direction" || bad "share caps" "$(ns caps 40000 200000 25 '' '')"
[ "$(ns caps 40000 200000 25 3000 0)" = "3000 0" ] && ok "a declared rate wins over the share; 0 means uncapped" || bad "declared caps" "$(ns caps 40000 200000 25 3000 0)"
[ "$(ns caps 0 0 25 '' '')" = "4000 40000" ] && ok "an unknown link takes the fallback caps, never no cap" || bad "fallback caps" "$(ns caps 0 0 25 '' '')"
[ "$(ns caps 500 800 10 '' '')" = "2000 2000" ] && ok "a share below the floor is floored (2000 kbit/s: a bad probe must not throttle the line)" || bad "floor" "$(ns caps 500 800 10 '' '')"
R="$(env MEMEX_LOCAL_HOME="$NSHOME" MEMEX_NET_UP_KBIT=3000 MEMEX_NET_DOWN_KBIT=20000 bash "$NS" --render)"
sh -n <<<"$R" && ok "the in-VM script parses as POSIX sh" || bad "render parse" ""
case "$R" in *'UP_KBIT=3000'*'DOWN_KBIT=20000'*'match ip "$3" "$n" flowid 1:10'*'mirred egress redirect dev "$2"'*'--set-dscp-class CS1'*'stop) clear'*) ok "the in-VM script caps both directions, exempts the Mac's subnet, marks DSCP CS1 and can remove itself" ;; *) bad "render content" "$R" ;; esac
# #655: IPv6 left through col0 uncapped and unmarked. Every default-route device (IPv4 AND IPv6) feeds ONE ifb per
# direction, so the cap is a total; IPv6 is marked too. The netns test (netshape-netns-test.sh, Linux CI as root)
# runs this script against real devices.
case "$R" in *'ip -6 route show default'*'match ip6 "$3" "$n" flowid 1:10'*'redirect egress "$IFB_UP"'*'redirect ingress "$IFB"'*'mark ip6tables'*) ok "the in-VM script shapes and marks IPv6 too, through one ifb per direction over every default-route device" ;; *) bad "render IPv6" "$R" ;; esac
OUT="$(env MEMEX_LOCAL_HOME="$NSHOME" MEMEX_NET_UP_KBIT=fast bash "$NS" --render 2>&1)" && bad "a non-numeric rate was accepted" "$OUT" || ok "a rate that is not a whole number is refused"
OUT="$(env MEMEX_LOCAL_HOME="$NSHOME" bash "$NS" --apply --profile 'Bad Name' 2>&1)" && bad "a bad profile was accepted" "$OUT" || ok "the shaper refuses a profile that is not a Colima profile name"
mkdir -p "$NSHOME/.ml"; printf '[ -n "${MEMEX_NET_LINK_UP_KBIT:-}" ] || MEMEX_NET_LINK_UP_KBIT=20000\n[ -n "${MEMEX_NET_LINK_DOWN_KBIT:-}" ] || MEMEX_NET_LINK_DOWN_KBIT=100000\n' > "$NSHOME/.ml/netshape-build.env"
[ "$(env -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT MEMEX_LOCAL_HOME="$NSHOME/.ml" MEMEX_NET_PROFILE=default MEMEX_NETSHAPE_LIB=1 MEMEX_NET_NO_MEASURE=1 bash -c '. "$0"; link_rates' "$NS")" = "20000 100000" ] \
  && ok "another profile's measurement is reused (one uplink per Mac — the line is measured once)" || bad "link reuse" ""
# a 0/0 record (a failed measurement, as recorded before) is no reading: the sibling's measurement is reused instead
printf '[ -n "${MEMEX_NET_LINK_UP_KBIT:-}" ] || MEMEX_NET_LINK_UP_KBIT=0\n[ -n "${MEMEX_NET_LINK_DOWN_KBIT:-}" ] || MEMEX_NET_LINK_DOWN_KBIT=0\n' > "$NSHOME/.ml/netshape-default.env"
[ "$(env MEMEX_NET_LINK_UP_KBIT=0 MEMEX_NET_LINK_DOWN_KBIT=0 MEMEX_LOCAL_HOME="$NSHOME/.ml" MEMEX_NET_PROFILE=default MEMEX_NETSHAPE_LIB=1 MEMEX_NET_NO_MEASURE=1 bash -c '. "$0"; link_rates' "$NS")" = "20000 100000" ] \
  && ok "a recorded 0/0 link does not stick: another profile's measurement is reused" || bad "0/0 record sticks" ""
# apply against a stub VM: a failed measurement records NO link (so the next apply measures or reuses again), and
# MEMEX_NET_SHAPE=off — read by the shaper itself, so first-attach.sh honours it too — touches neither the VM nor the record
NSV="$(mktemp -d)"; mkdir -p "$NSV/bin" "$NSV/home"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/colima.log"; cat >/dev/null; exit 0\n' "$NSV" > "$NSV/bin/colima"; chmod +x "$NSV/bin/colima"
nsapply() { env -u MEMEX_NET_UP_KBIT -u MEMEX_NET_DOWN_KBIT -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT PATH="$NSV/bin:$PATH" \
  MEMEX_LOCAL_HOME="$NSV/home" MEMEX_NET_NO_MEASURE=1 "$@" bash "$NS" --apply --profile build </dev/null 2>&1; }
OUT="$(nsapply env)"
{ [ -s "$NSV/colima.log" ] && [ -f "$NSV/home/netshape-build.env" ] && ! grep -q 'MEMEX_NET_LINK_UP_KBIT' "$NSV/home/netshape-build.env"; } \
  && ok "apply installs the shaper in the VM and records no link when the measurement failed" || bad "apply after a failed measurement" "$OUT | $(cat "$NSV/home/netshape-build.env" 2>/dev/null)"
rm -f "$NSV/colima.log" "$NSV/home/netshape-build.env"
OUT="$(nsapply env MEMEX_NET_SHAPE=off)"; RC=$?
{ [ "$RC" = 0 ] && [ ! -e "$NSV/colima.log" ] && [ ! -e "$NSV/home/netshape-build.env" ]; } && case "$OUT" in *"MEMEX_NET_SHAPE=off"*) true ;; *) false ;; esac \
  && ok "MEMEX_NET_SHAPE=off is honoured by the shaper itself: no VM call, no record, exit 0" || bad "MEMEX_NET_SHAPE=off in vm-netshape.sh" "rc=$RC $OUT"
case "$(cat "$HERE/../../backlease/first-attach.sh")" in *'netshape="$here/../homebrew/share/vm-netshape.sh"; [ -f "$netshape" ] || netshape="$here/../vm-netshape.sh"'*'bash "$netshape" --apply'*) ok "first-attach.sh shapes through vm-netshape.sh --apply from a checkout AND from the brew layout (so the switch above covers it)" ;; *) bad "first-attach shaper call" "" ;; esac
rm -rf "$NSV"
# `memex-local net --profile build` (no subcommand) is `status` for that profile, as vm-netshape.sh defaults a bare flag
NSS="$(mktemp -d)"; printf '#!/bin/bash\nprintf "%%s" "$*"\n' > "$NSS/vm-netshape.sh"
netbare() { env NSS_DIR="$NSS" MEMEX_LOCAL_LIB=1 bash -c '. "$0"; resolve_share() { printf "%s" "$NSS_DIR"; }; shift_net_cmd default --profile build' "$CLI" 2>&1; }
[ "$(netbare)" = "--status --profile build" ] \
  && ok "'net --profile build' with no subcommand runs status for that profile" || bad "net bare flag" "$(netbare)"
rm -rf "$NSS"
# The measurement (2026-11-10, the second Mac Studio: one combined run recorded 370 kbit/s up on a symmetric fibre
# line and capped uploads at a trickle). networkQuality is stubbed: each run answers the next line of a script, per
# direction (-d = upload only, -u = download only); "fail" answers nothing.
NQ="$(mktemp -d)"; mkdir -p "$NQ/bin" "$NQ/home"
cat > "$NQ/bin/networkQuality" <<'NQEOF'
#!/bin/bash
case " $* " in *" -d "*) dir=up ;; *" -u "*) dir=down ;; *) echo "combined run: $*" >> "$NQ_DIR/combined"; dir=down ;; esac
n=$(( $(cat "$NQ_DIR/n.$dir" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$NQ_DIR/n.$dir"
v="$(sed -n "${n}p" "$NQ_DIR/$dir")"
[ "$v" = fail ] || [ -z "$v" ] && exit 1
if [ "$dir" = up ]; then printf '{"ul_throughput": %s}' "$(( v * 1000 ))"; else printf '{"dl_throughput": %s}' "$(( v * 1000 ))"; fi
NQEOF
chmod +x "$NQ/bin/networkQuality"
nq() { rm -f "$NQ"/n.* "$NQ/combined"; printf '%s\n' $1 > "$NQ/up"; printf '%s\n' $2 > "$NQ/down"; shift 2
  env -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT -u MEMEX_NET_MIN_KBIT PATH="$NQ/bin:$PATH" NQ_DIR="$NQ" MEMEX_LOCAL_HOME="$NQ/home" \
    MEMEX_NETSHAPE_LIB=1 "$@" bash -c '. "$0"; measure_link' "$NS" 2>"$NQ/err"; }
M="$(nq "370 980000 950000" "937000 940000 fail")"
[ "$M" = "950000 938500" ] && [ ! -e "$NQ/combined" ] \
  && ok "the link is the MEDIAN of per-direction runs: one bad upload probe (370 kbit/s) cannot set the cap" || bad "median of samples" "got '$M' $(cat "$NQ/combined" 2>/dev/null)"
grep -q 'up 370 980000 950000 -> median 950000; down 937000 940000 -> median 938500' "$NQ/err" \
  && ok "the raw samples are logged, per direction, with the median taken" || bad "samples logged" "$(cat "$NQ/err")"
[ "$(cat "$NQ/n.up")" = 3 ] && [ "$(cat "$NQ/n.down")" = 3 ] \
  && ok "three runs per direction by default (MEMEX_NET_SAMPLES)" || bad "sample count" "up=$(cat "$NQ/n.up") down=$(cat "$NQ/n.down")"
M="$(nq "fail fail fail" "937000 940000 941000")"
[ -z "$M" ] && grep -q 'up none -> median none' "$NQ/err" \
  && ok "no upload run answered → no reading (the fallback caps apply), and the log says so" || bad "all upload runs fail" "got '$M' $(cat "$NQ/err")"
M="$(nq "370 400 380" "237972 240000 239000")"
[ "$M" = "380 239000" ] && grep -q 'WARN: the measured uplink 380 kbit/s is under 1/50' "$NQ/err" \
  && ok "an implausible asymmetry (uplink < 1/50 of the downlink) is warned about by name" || bad "asymmetry warn" "got '$M' $(cat "$NQ/err")"
[ "$(ns caps 380 239000 25 '' '')" = "2000 59750" ] && ok "a cap derived from a bad uplink is held at the floor (MEMEX_NET_MIN_KBIT, default 2000), never 95 kbit/s" || bad "floor on derived cap" "$(ns caps 380 239000 25 '' '')"
[ "$(MEMEX_NET_MIN_KBIT=500 ns caps 380 239000 25 '' '')" = "500 59750" ] && ok "the floor is the owner's to set (MEMEX_NET_MIN_KBIT)" || bad "floor override" ""
[ "$(ns caps 380 239000 25 300 '')" = "300 59750" ] && ok "a DECLARED rate is not raised by the floor (it is the owner's)" || bad "declared below floor" ""
# the record the second Mac Studio carries (370/237972) is not reused: it is re-measured (and here, with measuring
# off, it reads as no link → fallback), and a sibling profile's implausible record is not borrowed either
[ "$(env MEMEX_NET_LINK_UP_KBIT=370 MEMEX_NET_LINK_DOWN_KBIT=237972 MEMEX_LOCAL_HOME="$NQ/home" MEMEX_NETSHAPE_LIB=1 MEMEX_NET_NO_MEASURE=1 bash -c '. "$0"; link_rates' "$NS" 2>"$NQ/err")" = "0 0" ] \
  && grep -q 'implausible — measuring again' "$NQ/err" && ok "an implausible RECORD (370 up / 237972 down) is said and measured again, never reused" || bad "implausible record reused" "$(cat "$NQ/err")"
printf '[ -n "${MEMEX_NET_LINK_UP_KBIT:-}" ] || MEMEX_NET_LINK_UP_KBIT=370\n[ -n "${MEMEX_NET_LINK_DOWN_KBIT:-}" ] || MEMEX_NET_LINK_DOWN_KBIT=237972\n' > "$NQ/home/netshape-build.env"
[ "$(env -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT MEMEX_LOCAL_HOME="$NQ/home" MEMEX_NET_PROFILE=default MEMEX_NETSHAPE_LIB=1 MEMEX_NET_NO_MEASURE=1 bash -c '. "$0"; link_rates' "$NS" 2>/dev/null)" = "0 0" ] \
  && ok "another profile's implausible record is not borrowed" || bad "implausible sibling borrowed" ""
# end to end through --measure: the record keeps the raw samples as a comment
NQV="$NQ/vm"; mkdir -p "$NQV"; printf '#!/bin/bash\ncat >/dev/null; exit 0\n' > "$NQ/bin/colima"; chmod +x "$NQ/bin/colima"
rm -f "$NQ"/n.*; printf '%s\n' 900000 920000 910000 > "$NQ/up"; printf '%s\n' 930000 940000 950000 > "$NQ/down"
OUT="$(env -u MEMEX_NET_UP_KBIT -u MEMEX_NET_DOWN_KBIT -u MEMEX_NET_LINK_UP_KBIT -u MEMEX_NET_LINK_DOWN_KBIT PATH="$NQ/bin:$PATH" NQ_DIR="$NQ" MEMEX_LOCAL_HOME="$NQ/home" bash "$NS" --measure --profile build </dev/null 2>&1)"
grep -q 'MEMEX_NET_LINK_UP_KBIT=910000' "$NQ/home/netshape-build.env" && grep -q '^# networkQuality samples .*up 900000 920000 910000 -> median 910000' "$NQ/home/netshape-build.env" \
  && case "$OUT" in *"capped at 227500 kbit/s up, 235000 kbit/s down"*) true ;; *) false ;; esac \
  && ok "--measure records the medians, keeps the raw samples in the record, and caps at the share of the medians" || bad "--measure record" "$OUT | $(cat "$NQ/home/netshape-build.env")"
rm -rf "$NQ"
rm -rf "$NSHOME"

echo "── the second Mac Studio's defects, pinned (2026-11-09) ─────────────"
OB="$(mktemp -d)"; mkdir -p "$OB/stubs" "$OB/brewbin" "$OB/home/.memex-local" "$OB/sys"
# a PATH with the system's tools but NO kubectl/colima (and none of Homebrew's): what the person's shell had
for f in /usr/bin/* /bin/*; do b="$(basename "$f")"; case "$b" in kubectl|colima|helm|mkcert|security|open) continue ;; esac; [ -e "$OB/sys/$b" ] || ln -s "$f" "$OB/sys/$b"; done
# kubectl that serves the setup banner; curl that says the portal answers
printf '#!/usr/bin/env bash\ncase "$*" in *logs*) printf "info: Setup\\n  Token: tok-ob-123\\n" ;; *version*) echo "Client Version: v1.37.1" ;; esac\nexit 0\n' > "$OB/brewbin/kubectl"
printf '#!/usr/bin/env bash\nprintf 302\n' > "$OB/stubs/curl"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$FAKE_OPEN_LOG"\n' > "$OB/stubs/open"
printf '#!/usr/bin/env bash\n[ "$1" = verify-cert ] && [ -z "${FAKE_UNTRUSTED:-}" ]\n' > "$OB/stubs/security"
chmod +x "$OB/stubs/"* "$OB/brewbin/"*
PGPW="pgsecret-$(openssl rand -hex 12)"
printf 'secrets:\n  memex_postgres_password: "%s"\n' "$PGPW" > "$OB/home/.memex-local/values.local.yaml"
obrun() { OUT="$(env -i HOME="$OB/home" MEMEX_LOCAL_HOME="$OB/home/.memex-local" PATH="$OB/stubs:$OB/sys" FAKE_OPEN_LOG="$OB/open.log" "$@" bash "$CLI" setup 2>&1)"; RC=$?; : ; }
# Defect 5 (the PATH half is memex_toolchain_path, #217): a command that needs kubectl/colima and finds none FAILS
# naming it — never an empty answer. Sourced, so no toolchain directory is added: the PATH is exactly this one.
obsrc() { OUT="$(env -i HOME="$OB/home" MEMEX_LOCAL_HOME="$OB/home/.memex-local" PATH="$OB/stubs:$OB/sys" MEMEX_LOCAL_LIB=1 bash -c '. "$0"; '"$1" "$CLI" 2>&1)"; RC=$?; }
obsrc 'cmd_setup --no-open'
case "$RC:$OUT" in 0:*) bad "setup without kubectl fails" "$OUT" ;; *"required tool 'kubectl' not found"*"brew install kubernetes-cli"*) ok "setup without kubectl FAILS naming kubectl (defect 5: it used to print nothing)" ;; *) bad "setup names kubectl" "rc=$RC $OUT" ;; esac
for c in verify status logs; do
  obsrc "cmd_$c"
  case "$RC:$OUT" in 0:*) bad "$c without the tools fails" "$OUT" ;; *"required tool '"*"' not found"*) ok "$c without colima/kubectl FAILS naming the missing tool" ;; *) bad "$c names the tool" "rc=$RC $OUT" ;; esac
done
cp "$OB/brewbin/kubectl" "$OB/stubs/kubectl"
# Defect 7: setup never prints the in-cluster Postgres password — only where it is and its fingerprint.
obrun FAKE_UNTRUSTED=1
case "$OUT" in *"$PGPW"*) bad "setup never prints the Postgres password" "the value is in the output" ;; *) ok "setup never prints the in-cluster Postgres password (defect 7)" ;; esac
case "$OUT" in *"Password=<memex_postgres_password in $OB/home/.memex-local/values.local.yaml>"*"its fingerprint: sha256:"*) ok "…it names where the password is, with its fingerprint" ;; *) bad "password pointer" "$OUT" ;; esac
# Defect 10: the browser is never opened into an untrusted certificate.
[ ! -s "$OB/open.log" ] && case "$OUT" in *"not opening the browser"*"not trusted"*) true ;; *) false ;; esac \
  && ok "setup does NOT open the wizard while the served certificate is untrusted, and says what is missing (defect 10)" || bad "no open when untrusted" "open: $(cat "$OB/open.log") $OUT"
: > "$OB/open.log"; obrun
[ "$(cat "$OB/open.log")" = "https://memex.localhost:8443/setup?token=tok-ob-123" ] && ok "…and opens it once the certificate is trusted" || bad "open when trusted" "$(cat "$OB/open.log") $OUT"
! grep -nE '(^|[^_])open "\$\{url\}\?token' "$CLI" && ok "no code path opens the token URL without the trust check" || bad "unguarded open" "$(grep -n 'open "${url}?token' "$CLI")"

# Participation (contract §5): the build host only on the owner's YES to jobs; no extra token models after a NO.
pb() { env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$OB/home/.memex-local" HOME="$OB/home" bash -c '. "$0"; '"$1" "$CLI" 2>&1; }
BL="$OB/home/.memex-local/backlease.yaml"
rm -f "$BL"
[ "$(pb 'participation_build_host yes && echo BUILD || echo NONE')" = NONE ] && ok "no recorded answer → no build host (no answer is not a yes)" || bad "unanswered builds" ""
[ "$(pb 'ACC_JOBS_ANSWERED=yes; ACC_JOBS_ENABLED=true; participation_build_host yes && echo BUILD || echo NONE')" = BUILD ] && ok "no layer, but --accept-jobs on this join → build host" || bad "flag yes" ""
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Jobs__Enabled: "false"\n    Hosting__BackLease__Accept__Tokens__Enabled: "false"\n' > "$BL"
[ "$(pb 'participation_build_host yes && echo BUILD || echo NONE')" = NONE ] && ok "jobs NO recorded → no build host" || bad "jobs no builds" ""
[ "$(pb 'ACC_JOBS_ANSWERED=yes; ACC_JOBS_ENABLED=true; participation_build_host yes && echo BUILD || echo NONE')" = NONE ] && ok "…the recorded NO wins over a stale flag value" || bad "recorded no" ""
OUT="$(pb 'MEMEX_HOST_CORES=8 MEMEX_HOST_MEM_GIB=64 cmd_buildhost apply; echo SURVIVED')"
case "$OUT" in *SURVIVED*) bad "buildhost apply refused after a NO to jobs" "$OUT" ;; *"owner said NO to fleet jobs"*) ok "buildhost apply is REFUSED after the owner's NO to jobs" ;; *) bad "buildhost refusal" "$OUT" ;; esac
[ "$(pb 'participation_answer Tokens')" = false ] && ok "the recorded token answer is read" || bad "token answer" ""
printf 'config:\n  memex_portal:\n    Hosting__BackLease__Accept__Jobs__Enabled: "true"\n' > "$BL"
[ "$(pb 'participation_build_host yes && echo BUILD || echo NONE')" = BUILD ] && ok "jobs YES recorded → build host" || bad "jobs yes" ""
[ "$(pb 'participation_build_host no && echo BUILD || echo NONE')" = NONE ] && ok "--no-buildhost wins over a YES" || bad "no-buildhost" ""
grep -q '^        if participation_build_host "\$with_build"; then$' "$CLI" && ok "fleet join installs the build host only through participation_build_host" || bad "join gate" ""
case "$(fn_body setup_ollama)" in *'"$(participation_answer Tokens)" = false'*"are not pulled"*) ok "setup_ollama pulls no extra token models after the owner's NO to tokens" ;; *) bad "extras gate" "" ;; esac
rm -f "$BL"

# Defect 4 (Mac half): `memex-local ca adopt` — the fleet local CA, name-constrained, key never printed.
MINT="$HERE/../../macos/fleet-ca/mint-fleet-ca.sh"
CA="$OB/ca"; mkdir -p "$CA/caroot" "$CA/bin" "$CA/home/.memex-local/enrol"
bash "$MINT" --key-file "$CA/fleet.key" --cert-out "$CA/fleet.pem" >/dev/null 2>&1
bash "$MINT" --key-file "$CA/other.key" --cert-out "$CA/other.pem" >/dev/null 2>&1
FSHA="$(openssl x509 -in "$CA/fleet.pem" -outform DER | shasum -a 256 | cut -d' ' -f1)"
KEYB64="$(cat "$CA/fleet.key")"
# mkcert: CAROOT from the environment; a leaf "issued" by signing nothing — the test is about what adopt does
cat > "$CA/bin/mkcert" <<'MK'
#!/usr/bin/env bash
case "$1" in -CAROOT) printf '%s\n' "$CAROOT"; exit 0 ;; esac
printf '%s\n' "$*" >> "$FAKE_MKCERT_LOG"
[ -f "$CAROOT/rootCA-key.pem" ] || exit 1
c=""; k=""; prev=""; for a in "$@"; do [ "$prev" = -cert-file ] && c="$a"; [ "$prev" = -key-file ] && k="$a"; prev="$a"; done
printf 'leaf\n' > "$c"; printf 'leafkey\n' > "$k"
MK
chmod +x "$CA/bin/mkcert"
adopt() { OUT="$(env PATH="$CA/bin:$PATH" CAROOT="$CA/caroot" HOME="$CA/home" MEMEX_LOCAL_HOME="$CA/home/.memex-local" FAKE_MKCERT_LOG="$CA/mkcert.log" MEMEX_KUBE_CONTEXT=none "$@" 2>&1)"; RC=$?; }
printf 'old\n' > "$CA/caroot/rootCA.pem"; printf 'oldkey\n' > "$CA/caroot/rootCA-key.pem"
cp "$CA/fleet.key" "$CA/home/.memex-local/enrol/fleet-ca.key"; chmod 600 "$CA/home/.memex-local/enrol/fleet-ca.key"
# the forms the minted fleet CA is stored in: the key as ONE line of base64 PKCS#8 DER (the vault object, enrolment
# item `a`), the certificate permitting DNS:localhost alone (RFC 5280: it covers every name below localhost)
[ "$(wc -l < "$CA/fleet.key" | tr -d ' ')" = 1 ] && ! grep -q -- '-----BEGIN' "$CA/fleet.key" \
  && openssl x509 -in "$CA/fleet.pem" -noout -text | grep -q '^ *DNS:localhost$' && ! openssl x509 -in "$CA/fleet.pem" -noout -text | grep -q 'DNS:\.localhost' \
  && ok "the adopted pair is in the stored form: one line of base64 PKCS#8 DER, a CA permitting DNS:localhost alone" || bad "stored form" "$(cat "$CA/fleet.key" | wc -l)"
adopt "$CLI" ca adopt --cert "$CA/fleet.pem" --sha256 "$FSHA"
case "$RC:$OUT" in 0:*"fleet local CA adopted"*"re-issued under the fleet CA"*) ok "ca adopt installs the fleet CA (the join's drop, the declared sha256) and re-issues the portal's certificate" ;; *) bad "ca adopt" "rc=$RC $OUT" ;; esac
case "$OUT" in *"$KEYB64"*|*"PRIVATE KEY"*) bad "ca adopt never prints the key" "$OUT" ;; *) ok "ca adopt never prints the key (fingerprints only)" ;; esac
[ "$(openssl x509 -in "$CA/caroot/rootCA.pem" -outform DER | shasum -a 256 | cut -d' ' -f1)" = "$FSHA" ] \
  && [ "$(openssl pkey -in "$CA/caroot/rootCA-key.pem" -pubout -outform DER | shasum -a 256)" = "$(openssl x509 -in "$CA/fleet.pem" -noout -pubkey | openssl pkey -pubin -outform DER | shasum -a 256)" ] \
  && ok "mkcert's CAROOT now holds the fleet CA and its key" || bad "caroot contents" "$(ls -la "$CA/caroot")"
[ "$(ls -l "$CA/caroot/rootCA-key.pem" | cut -c1-10)" = "-r--------" ] && ok "the CA key is 0400" || bad "key mode" "$(ls -l "$CA/caroot/rootCA-key.pem")"
ls "$CA/caroot"/replaced-*/rootCA.pem >/dev/null 2>&1 && [ "$(cat "$CA/caroot"/replaced-*/rootCA.pem)" = old ] && ok "the previous local CA is moved aside, never deleted" || bad "previous CA kept" "$(ls -R "$CA/caroot")"
[ ! -e "$CA/home/.memex-local/enrol/fleet-ca.key" ] && ok "the join's key drop is removed once adopted" || bad "drop removed" ""
grep -q -- "-cert-file $CA/home/.memex-local/memex.localhost.pem -key-file $CA/home/.memex-local/memex.localhost-key.pem memex.localhost \*.memex.localhost" "$CA/mkcert.log" \
  && ok "the portal's certificate (memex.localhost, *.memex.localhost) is re-issued under the adopted CA" || bad "re-issue" "$(cat "$CA/mkcert.log")"
adopt bash -c 'cat "$1" | "$2" ca adopt --key-stdin --cert "$3" --sha256 "$4"' _ "$CA/fleet.key" "$CLI" "$CA/fleet.pem" "$FSHA"
case "$RC:$OUT" in 0:*"adopted"*) ok "--key-stdin adopts (idempotent: the same CA again)" ;; *) bad "key stdin" "rc=$RC $OUT" ;; esac
[ "$(ls -d "$CA/caroot"/replaced-* | wc -l | tr -d ' ')" = 1 ] && ok "re-adopting the same CA moves nothing aside" || bad "re-adopt aside" "$(ls "$CA/caroot")"
chmod 600 "$CA/other.key"
adopt "$CLI" ca adopt --key-file "$CA/other.key" --cert "$CA/fleet.pem" --sha256 "$FSHA"
case "$RC:$OUT" in 0:*) bad "a key of another CA is refused" "$OUT" ;; *"does not belong to the certificate"*) ok "a key that does not belong to the declared certificate is REFUSED" ;; *) bad "wrong key" "rc=$RC $OUT" ;; esac
adopt "$CLI" ca adopt --key-file "$CA/fleet.key" --cert "$CA/other.pem" --sha256 "$FSHA"
case "$RC:$OUT" in 0:*) bad "a certificate other than the declared one is refused" "$OUT" ;; *"not the declared"*) ok "a certificate whose sha256 is not the declared one is REFUSED" ;; *) bad "wrong cert" "rc=$RC $OUT" ;; esac
chmod 644 "$CA/fleet.key"
adopt "$CLI" ca adopt --key-file "$CA/fleet.key" --cert "$CA/fleet.pem" --sha256 "$FSHA"
case "$RC:$OUT" in 0:*) bad "a key file readable by others is refused" "$OUT" ;; *"not 0600"*) ok "a key file others can read is REFUSED" ;; *) bad "key mode refusal" "rc=$RC $OUT" ;; esac
chmod 600 "$CA/fleet.key"
adopt "$CLI" ca adopt --key-file "$CA/fleet.key" --cert "$CA/fleet.pem"
case "$RC:$OUT" in 0:*) bad "no declared fingerprint is refused" "$OUT" ;; *"no declared fleet CA fingerprint"*) ok "without a declared fingerprint (--sha256 / FleetCaSha256) nothing is adopted" ;; *) bad "no sha" "rc=$RC $OUT" ;; esac
# a CA that is NOT name-constrained to the loopback names — the right key for it, still refused
mkca() { printf '[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=t\n[v3]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\n%s\n' "$2" > "$CA/$1.cnf"
  openssl ecparam -name prime256v1 -genkey -noout -out "$CA/$1.ec" 2>/dev/null
  openssl req -new -x509 -key "$CA/$1.ec" -config "$CA/$1.cnf" -extensions v3 -days 2 -out "$CA/$1.pem" 2>/dev/null
  ( umask 077; openssl pkcs8 -topk8 -nocrypt -in "$CA/$1.ec" -outform DER | openssl base64 -A > "$CA/$1.key" ); }
mkca wide 'nameConstraints=critical,permitted;DNS:localhost,permitted;DNS:example.com'
adopt "$CLI" ca adopt --key-file "$CA/wide.key" --cert "$CA/wide.pem" --sha256 "$(openssl x509 -in "$CA/wide.pem" -outform DER | shasum -a 256 | cut -d' ' -f1)"
case "$RC:$OUT" in 0:*) bad "a CA permitting more than the loopback names is refused" "$OUT" ;; *"permit 'DNS:example.com'"*) ok "a CA that permits a name beyond localhost is REFUSED" ;; *) bad "wide CA" "rc=$RC $OUT" ;; esac
mkca bare ''
adopt "$CLI" ca adopt --key-file "$CA/bare.key" --cert "$CA/bare.pem" --sha256 "$(openssl x509 -in "$CA/bare.pem" -outform DER | shasum -a 256 | cut -d' ' -f1)"
case "$RC:$OUT" in 0:*) bad "an unconstrained CA is refused" "$OUT" ;; *"no CRITICAL Name Constraints"*) ok "an UNCONSTRAINED CA is refused" ;; *) bad "bare CA" "rc=$RC $OUT" ;; esac
mkca soft 'nameConstraints=permitted;DNS:localhost'
adopt "$CLI" ca adopt --key-file "$CA/soft.key" --cert "$CA/soft.pem" --sha256 "$(openssl x509 -in "$CA/soft.pem" -outform DER | shasum -a 256 | cut -d' ' -f1)"
case "$RC:$OUT" in 0:*) bad "non-critical constraints are refused" "$OUT" ;; *"no CRITICAL Name Constraints"*) ok "Name Constraints that are not CRITICAL are refused" ;; *) bad "soft CA" "rc=$RC $OUT" ;; esac
[ "$(env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; norm_sha256 "$1"' "$CLI" "sha256:$(printf '%s' "$FSHA" | tr a-f A-F | sed 's/../&:/g; s/:$//')")" = "$FSHA" ] \
  && ok "a fingerprint with colons, upper case or a sha256: prefix is normalised" || bad "norm_sha256" ""
# setup_tls does not ask for a trust change when the CA is already trusted (the adopted fleet CA)
case "$(fn_body setup_tls)" in *'ca_cert_trusted "$caroot/rootCA.pem"; then'*'no trust change needed'*'MEMEX_CA_TRUST:-}" = defer'*'TRUST_STORES=nss mkcert -install'*'else'*'mkcert -install'*) ok "up runs 'mkcert -install' only when the local CA is not already trusted (and never under MEMEX_CA_TRUST=defer)" ;; *) bad "setup_tls trust" "$(fn_body setup_tls)" ;; esac
rm -rf "$OB"

echo "── the CLI still knows every command it documents ────────────────"

help_out="$("$CLI" help 2>&1)"
for cmd in up down status setup logs update registry verify port-forward observability doctor profile channel cert internal backlease buildhost net fleet llm residency relay publish autoupdate instances ca; do
  case "$help_out" in
    *"$cmd"*) ;;
    *) bad "help documents '$cmd'" "not in the usage text"; continue ;;
  esac
  if grep -q "^    ${cmd})" "$CLI"; then ok "help documents '$cmd', and main dispatches it"
  else bad "help documents '$cmd'" "no dispatch arm in main()"; fi
done

echo "── the toolchain is found from the install, not the caller's PATH ──"
KEG="$(mktemp -d)"; mkdir -p "$KEG/Cellar/memex-local/9.9.9/libexec" "$KEG/bin"; cp "$CLI" "$KEG/Cellar/memex-local/9.9.9/libexec/memex-local"
cp -R "$(dirname "$CLI")/../share" "$KEG/Cellar/memex-local/9.9.9/libexec/share" 2>/dev/null || true
KB="$(cd "$KEG/bin" && pwd -P)"
TP="$(env -i HOME="$HOME" PATH=/usr/bin:/bin MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_SHARE="$(cd "$(dirname "$CLI")/../share" && pwd)" bash -c '. "$0"; memex_toolchain_path; printf "%s" "$PATH"' "$KEG/Cellar/memex-local/9.9.9/libexec/memex-local" 2>/dev/null)"
case ":$TP:" in *":$KB:"*) ok "an installed keg finds its Homebrew prefix's bin/ even from a shell without it on PATH (memex-local setup finds kubectl)" ;; *) bad "toolchain PATH from the keg" "$TP" ;; esac
TP2="$(env -i HOME="$HOME" PATH="$KB:/usr/bin:/bin" MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_SHARE="$(cd "$(dirname "$CLI")/../share" && pwd)" bash -c '. "$0"; memex_toolchain_path; memex_toolchain_path; printf "%s" "$PATH"' "$KEG/Cellar/memex-local/9.9.9/libexec/memex-local" 2>/dev/null)"
[ "$(printf '%s' "$TP2" | tr ':' '\n' | grep -cx "$KB")" = "1" ] && ok "the prefix's bin/ is added once (idempotent), and a caller's PATH keeps its order" || bad "toolchain PATH idempotent" "$TP2"
TP3="$(env -i HOME="$HOME" PATH=/usr/bin:/bin MEMEX_LOCAL_LIB=1 bash -c '. "$0"; memex_toolchain_path; printf "%s" "$PATH"' "$CLI" 2>/dev/null)"
want="/usr/bin:/bin"; [ "$(uname -s)" = Darwin ] && [ -d /usr/local/bin ] && want="$want:/usr/local/bin"
[ "$TP3" = "$want" ] && ok "a source checkout gets no prefix (only a Mac's /usr/local/bin): the test stubs and a Linux runner are untouched" || bad "checkout PATH unchanged" "$TP3"
rm -rf "$KEG"
grep -q 'need kubectl kubernetes-cli' <(sed -n '/^cmd_setup() {/,/^}/p' "$CLI") && grep -q 'could not read the portal log with kubectl' "$CLI" \
  && ok "setup resolves kubectl and FAILS naming it — never an empty token" || bad "setup kubectl loud" "missing"
! grep -q 'Password=\${pg_pw}' "$CLI" && grep -q 'Password=<memex_postgres_password in' "$CLI" \
  && ok "setup never prints the in-cluster Postgres password" || bad "postgres password masked" "still printed"

echo "── setup --apply: the first-run setup through its API, consent explicit ──"
SAPY="$(env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; printf "%s" "$SETUP_ANSWERS_PY"' "$CLI")"
SA="$(mktemp -d)"
if env SETUP_NAME=studio-2 SETUP_COMPANY=Acme SETUP_OWNER_NAME="Jane Roe" SETUP_OWNER_EMAIL=jane.roe@example.com SETUP_ACCEPT=no \
     SETUP_EMBED_ENDPOINT=http://e/v1 SETUP_EMBED_MODEL=m python3 -I -c "$SAPY" "$SA/a.json" 2>"$SA/err"; then bad "no consent → nothing sent" "accepted"
else grep -q 'identity.consent' "$SA/err" && [ ! -e "$SA/a.json" ] && ok "setup --apply without --accept-terms sends nothing and names identity.consent" || bad "consent named" "$(cat "$SA/err")"; fi
env SETUP_NAME=studio-2 SETUP_COMPANY= SETUP_OWNER_NAME= SETUP_OWNER_EMAIL=jane.roe@example.com SETUP_ACCEPT=yes \
  SETUP_EMBED_ENDPOINT=http://e/v1 SETUP_EMBED_MODEL=m python3 -I -c "$SAPY" "$SA/b.json" 2>"$SA/err2" \
  && bad "missing company/owner → refused" "accepted" || { grep -q 'identity.company' "$SA/err2" && grep -q 'identity.ownerName' "$SA/err2" && ok "every missing answer is named by its field" || bad "missing fields named" "$(cat "$SA/err2")"; }
env SETUP_NAME=studio-2 SETUP_COMPANY=Acme SETUP_OWNER_NAME="Jane Roe" SETUP_OWNER_EMAIL=jane.roe@example.com SETUP_ACCEPT=yes SETUP_REGISTRY=https://registry.example.com \
  SETUP_EMBED_ENDPOINT=http://e/v1 SETUP_EMBED_MODEL=m python3 -I -c "$SAPY" "$SA/c.json" \
  && python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); i=d["identity"]; assert i["consent"] is True and i["name"]=="studio-2" and i["company"]=="Acme" and i["registry"]=="https://registry.example.com"; assert d["embedding"]=={"endpoint":"http://e/v1","model":"m"}; assert "storage" not in d' "$SA/c.json" \
  && ok "a complete answer carries identity + consent + this install's embeddings, and leaves storage to the wizard's pre-selected default" || bad "complete answers" "$(cat "$SA/c.json" 2>/dev/null)"
grep -q 'X-Setup-Token: %s' "$CLI" && ! grep -qE 'curl[^\n]*X-Setup-Token: \$' "$CLI" && ok "the setup token travels in a 0600 header file, never on a command line" || bad "token header file" "missing"
rm -rf "$SA"

# fleet join: the enrolment's registry-plan coupon (item r) becomes this install's registration key — so its portal
# registers on, or redeems itself up to, the fleet's plan without a global administrator raising it by hand.
RK="$(mktemp -d)"; mkdir -p "$RK/home/.memex-local" "$RK/items"
rk() { env HOME="$RK/home" MEMEX_LOCAL_HOME="$RK/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; fleet_apply_registry_key \"\$0\"" "$RK/items" 2>&1; }
rk_file() { cat "$RK/home/.memex-local/registry.yaml" 2>/dev/null; }
rk_open() { env HOME="$RK/home" MEMEX_LOCAL_HOME="$RK/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; write_registry_file \"\$0\" '' \"\$1\"" "$1" "$2"; }
rk_open https://registry.example.test 595714be-0000-4000-8000-000000000001
printf 'mwr_fleet-coupon-NEVER-PRINTED' > "$RK/items/r"
RKO="$(rk)"
rk_file | grep -q '^    PluginCatalog__BootstrapKey: "mwr_fleet-coupon-NEVER-PRINTED"$' \
  && ok "fleet join: the coupon (item r) is written as the registry file's bootstrap key" || bad "coupon written" "$(rk_file)"
rk_file | grep -q 'registryUrl: "https://registry.example.test"' && rk_file | grep -q 'instanceId: "595714be-0000-4000-8000-000000000001"' \
  && ok "…keeping the registry URL and the pinned instance id" || bad "url and id kept" "$(rk_file)"
# GNU first: GNU `stat -f` is the FILESYSTEM report and exits 0, so a BSD-first fallback never reaches `-c` on Linux
[ "$(stat -c '%a' "$RK/home/.memex-local/registry.yaml" 2>/dev/null || stat -f '%Lp' "$RK/home/.memex-local/registry.yaml")" = "600" ] \
  && ok "…in a 0600 file" || bad "registry file mode" "$(ls -l "$RK/home/.memex-local/registry.yaml")"
case "$RKO" in *NEVER-PRINTED*|*mwr_*) bad "…and the coupon is never printed" "said: $RKO" ;; *"registry plan:"*sha256:*) ok "…and the coupon is never printed (a fingerprint only)" ;; *) bad "coupon fingerprint said" "said: $RKO" ;; esac
[ "$(printf '%s' "$RKO" | grep -o 'sha256:[0-9a-f]*')" = "$(printf 'sha256:%s' "$(printf '%s' 'mwr_fleet-coupon-NEVER-PRINTED' | shasum -a 256 | cut -c1-12)")" ] \
  && ok "…and the fingerprint said is the one of the key written" || bad "fingerprint of the written key" "said: $RKO"
printf '  mwr_fleet-coupon-NEVER-PRINTED \n' > "$RK/items/r"; RKO="$(rk)"
rk_file | grep -q '^    PluginCatalog__BootstrapKey: "mwr_fleet-coupon-NEVER-PRINTED"$' \
  && [ "$(printf '%s' "$RKO" | grep -o 'sha256:[0-9a-f]*' | tail -n1)" = "$(printf 'sha256:%s' "$(printf '%s' 'mwr_fleet-coupon-NEVER-PRINTED' | shasum -a 256 | cut -c1-12)")" ] \
  && ok "fleet join: a padded drop is trimmed, and the fingerprint is of the trimmed key" || bad "trimmed key" "$RKO / $(rk_file)"
env HOME="$RK/home" MEMEX_LOCAL_HOME="$RK/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; write_registry_file https://registry.example.test mwr_older-key-NEVER-PRINTED ''"
printf 'mwr_fleet-coupon-NEVER-PRINTED' > "$RK/items/r"; RKO="$(rk)"
rk_file | grep -q 'BootstrapKey: "mwr_fleet-coupon-NEVER-PRINTED"' && case "$RKO" in *"replacing the registration key already in"*) true ;; *) false ;; esac \
  && case "$RKO" in *NEVER-PRINTED*|*mwr_*) false ;; *) true ;; esac \
  && ok "fleet join: a key already in the file is replaced by the coupon, and that is SAID (fingerprints only)" || bad "replace said" "$RKO / $(rk_file)"
RKO="$(rk)"
case "$RKO" in *"replacing"*) bad "re-applying the same coupon is silent" "said: $RKO" ;; *) ok "…while re-applying the same coupon says nothing about replacing" ;; esac
rk_open https://registry.example.test ""
RKO="$(rk)"
rk_file | grep -q 'PluginCatalog__BootstrapKey: "mwr_' && ! rk_file | grep -q 'instanceId:' \
  && ok "fleet join: with no pinned id the wizard's id stays in charge (no id is invented)" || bad "no id invented" "$(rk_file)"
rk_open https://registry.example.test ""; rm -f "$RK/items/r"; RKO="$(rk)"
! rk_file | grep -q 'BootstrapKey' && case "$RKO" in *"no coupon in the code"*) true ;; *) false ;; esac \
  && ok "fleet join: a code without item r leaves the registry file as it was, and says so" || bad "no r" "$RKO / $(rk_file)"
printf 'mwi_not-a-registration-key' > "$RK/items/r"; RKO="$(rk)"
! rk_file | grep -q 'BootstrapKey' && case "$RKO" in *"not a registration key"*) true ;; *) false ;; esac \
  && ok "fleet join: an item r that is not mwr_ is refused and nothing is written" || bad "non-mwr r" "$RKO / $(rk_file)"
rm -f "$RK/home/.memex-local/registry.yaml"; printf 'mwr_fleet-coupon-NEVER-PRINTED' > "$RK/items/r"; RKO="$(rk)"
[ ! -e "$RK/home/.memex-local/registry.yaml" ] && case "$RKO" in *"not in REGISTRY MODE"*) true ;; *) false ;; esac \
  && ok "fleet join: outside registry mode the coupon is not kept, and that is said" || bad "not registry mode" "$RKO"
grep -q '        fleet_apply_registry_key "$items"' "$CLI" && ok "fleet join applies the coupon with the other items" || bad "join applies r" "missing"

# MeshWeaver.Deploy#742: the first instance's registry file must NAME its source. Every InstallByDefault entry is
# <Source>/<Package> (the fleet-host template's Plugins/Hosting, the wizard's Plugins/*) and the platform matches the
# <Source> against the NAMES of its registries; registryUrl alone is one source named by its URL, so nothing installed.
rk_open https://registry.example.test 595714be-0000-4000-8000-000000000001
rk_file | grep -q '^  registries:$' && rk_file | grep -q '^    - name: "Plugins"$' && rk_file | grep -q '^      url: "https://registry.example.test"$' \
  && rk_file | grep -q 'registryUrl: "https://registry.example.test"' \
  && ok "registry file: the registry is also written as the NAMED source Plugins, same URL (#742)" || bad "registry file names its source (#742)" "$(rk_file)"
# An older file (registryUrl only) is rewritten on deploy with its URL, key and pinned id kept.
printf 'pluginCatalog:\n  registryUrl: "https://registry.example.test"\n  instanceId: "595714be-0000-4000-8000-000000000002"\n  homeUrl: "https://memex.localhost"\nsecrets:\n  memex_portal:\n    PluginCatalog__BootstrapKey: "mwr_old-file-NEVER-PRINTED"\n' > "$RK/home/.memex-local/registry.yaml"
RKO="$(env HOME="$RK/home" MEMEX_LOCAL_HOME="$RK/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; ensure_registry_source_named" 2>&1)"
rk_file | grep -q '^    - name: "Plugins"$' && rk_file | grep -q 'instanceId: "595714be-0000-4000-8000-000000000002"' \
  && rk_file | grep -q 'BootstrapKey: "mwr_old-file-NEVER-PRINTED"' && rk_file | grep -q 'registryUrl: "https://registry.example.test"' \
  && case "$RKO" in *NEVER-PRINTED*|*mwr_*) false ;; *"named source 'Plugins'"*) true ;; *) false ;; esac \
  && ok "registry file: an older file without the named source is rewritten on deploy — URL, key and id kept, key never printed (#742)" \
  || bad "older registry file migrated (#742)" "$RKO / $(rk_file)"
RKO="$(env HOME="$RK/home" MEMEX_LOCAL_HOME="$RK/home/.memex-local" MEMEX_LOCAL_LIB=1 bash -c ". \"$CLI\"; ensure_registry_source_named" 2>&1)"
[ -z "$RKO" ] && ok "…and a file that already names its source is left alone, silently" || bad "named file left alone" "$RKO"
if awk '/^helm_deploy\(\)/ { on=1 } on { print } on && /^}$/ { exit }' "$CLI" | grep -q '^    ensure_registry_source_named$'; then
  ok "helm_deploy names the registry source before layering the registry file (#742)"
else bad "helm_deploy calls ensure_registry_source_named (#742)" "missing"; fi
# Rendered: the first instance's ConfigMap (registry mode + the fleet-host template) names a registry for EVERY
# InstallByDefault source — the reading the portal's "[DefaultInstall] … name a source this installation does not
# have" line takes. Fails on a registry file that carries registryUrl only.
if command -v helm >/dev/null 2>&1; then
  rk_open https://registry.example.test ""
  cm="$(helm template memex "$HERE/../../helm" -f "$HERE/../../helm/values.yaml" -f "$HERE/../share/values.local.defaults.yaml" \
        -f "$HERE/../share/values.local.registry-mode.yaml" -f "$RK/home/.memex-local/registry.yaml" \
        -f "$HERE/../share/values.local.fleet-host.yaml" --set-json 'pluginCatalog.installByDefault=[]' 2>&1)"
  srcs="$(sed -n 's/^ *PluginCatalog__InstallByDefault__[0-9]*: "\([^/"]*\)\/.*/\1/p' <<<"$cm" | sort -u)"
  names="$(sed -n 's/^ *PluginCatalog__Registries__[0-9]*__Name: "\(.*\)"$/\1/p' <<<"$cm" | sort -u)"
  missing=""; for s_ in $srcs; do grep -qx "$s_" <<<"$names" || missing="$missing $s_"; done
  if [ -n "$srcs" ] && [ -z "$missing" ] && grep -q 'PluginCatalog__Registries__0__Url: "https://registry.example.test"' <<<"$cm"; then
    ok "rendered: the first instance names a registry for every InstallByDefault source ($(echo $srcs)) (#742)"
  else
    bad "rendered: first instance names a registry per InstallByDefault source (#742)" "sources: [$(echo $srcs)] names: [$(echo $names)] missing:[$missing]"
  fi
else
  printf '  skip  rendered first-instance registry naming check — helm is not on PATH here (the file checks above still ran)\n'
fi
rm -rf "$RK"
echo "── kubelet's root on the portal VM's data disk (2026-11-10) ──────────"
KR="$(mktemp -d)"; mkdir -p "$KR/stubs" "$KR/home/.memex-local" "$KR/colima/default"
cat > "$KR/stubs/colima" <<'KEOF'
#!/bin/bash
echo "$*" >> "$KR_DIR/colima.log"
case "$1" in
  status) [ "${KR_RUNNING:-yes}" = yes ] ;;
  ssh) cat >/dev/null
       # KR_SSH_EMPTY_FIRST=N: the first N reads see no pods/ yet (kubelet still starting)
       n=$(( $(grep -c '^ssh' "$KR_DIR/colima.log") ))
       [ -n "${KR_SSH_ERR:-}" ] && { echo "$KR_SSH_ERR" >&2; exit 1; }
       [ "$n" -le "${KR_SSH_EMPTY_FIRST:-0}" ] && exit 1
       printf '%s' "${KR_SSH-81G free of 98G}" ;;
  *) exit 0 ;;
esac
KEOF
printf '#!/bin/bash\necho "$*" >> "$KR_DIR/kubectl.log"; exit 0\n' > "$KR/stubs/kubectl"; chmod +x "$KR/stubs/colima" "$KR/stubs/kubectl"
kr() { env PATH="$KR/stubs:$PATH" HOME="$KR/home" COLIMA_HOME="$KR/colima" MEMEX_LOCAL_HOME="$KR/home/.memex-local" KR_DIR="$KR" MEMEX_LOCAL_LIB=1 "$@"; }
printf 'cpu: 12\nkubernetes:\n  enabled: true\n  version: v1.35.0+k3s1\n  k3sArgs:\n    - --disable=traefik\n\n  port: 0\nnetwork:\n  address: false\n' > "$KR/old.yaml"
# a NEW profile: both args, because a --k3s-arg replaces colima's default list (--disable=traefik)
rm -f "$KR/colima.log"; OUT="$(kr KR_RUNNING=no bash -c '. "$0"; start_colima' "$CLI" 2>&1)"
grep -q -- 'start --kubernetes --cpu .* --k3s-arg=--disable=traefik --k3s-arg=--kubelet-arg=root-dir=/var/lib/rancher/kubelet$' "$KR/colima.log" \
  && ok "a new portal VM starts with kubelet's root on the data disk (and traefik still disabled)" || bad "start_colima k3s args" "$(cat "$KR/colima.log")"
# an EXISTING profile without root-dir is detected, and the warning names the repair
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"
OUT="$(kr bash -c '. "$0"; kubelet_root_check' "$CLI" 2>&1)"
case "$OUT" in *"ROOT disk"*"memex-local kubelet-root apply"*) ok "an existing profile without root-dir is warned about, naming 'kubelet-root apply'" ;; *) bad "kubelet root warn" "$OUT" ;; esac
for f in cmd_doctor cmd_verify; do fn_body "$f" | grep -q kubelet_root_check && ok "$f reports where kubelet's root is" || bad "$f kubelet check" "missing"; done
sed -n '/^cmd_fleet() {/,/^}/p' "$CLI" | sed -n '/Preflight (MacStudioFleet/,/step "Throw-away keys for this join/p' | grep -q kubelet_root_check \
  && ok "fleet join's preflight reports where kubelet's root is" || bad "fleet join preflight kubelet" "missing"
# the repair refuses unattended without --yes, and changes nothing
OUT="$(kr bash -c '. "$0"; cmd_kubelet_root apply' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" != 0 ] && cmp -s "$KR/old.yaml" "$KR/colima/default/colima.yaml" && case "$OUT" in *"--yes"*) true ;; *) false ;; esac \
  && ok "kubelet-root apply without a terminal refuses unless --yes, and edits nothing" || bad "apply needs --yes" "rc=$RC $OUT"
rm -f "$KR/colima.log" "$KR/kubectl.log"
OUT="$(kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
A="$(kr bash -c '. "$0"; colima_k3s_args "$1"' "$CLI" "$KR/colima/default/colima.yaml")"
{ [ "$RC" = 0 ] && [ "$A" = "$(printf -- '--disable=traefik\n--kubelet-arg=root-dir=/var/lib/rancher/kubelet')" ] \
  && compgen -G "$KR/colima/default/colima.yaml.bak-*" >/dev/null && grep -q '^  port: 0$' "$KR/colima/default/colima.yaml" \
  && [ "$(grep -c '' "$KR/colima/default/colima.yaml")" = "$(( $(grep -c '' "$KR/old.yaml") + 1 ))" ] \
  && [ "$(grep -E '^(stop|start)' "$KR/colima.log" | tr '\n' ' ')" = "stop start " ]; } \
  && case "$OUT" in *"portal and everything in it is DOWN"*"81G free of 98G"*) true ;; *) false ;; esac \
  && ok "kubelet-root apply adds the arg (one line, the rest untouched, a backup beside it), says the portal is down, restarts the VM and proves the data disk" \
  || bad "kubelet-root apply" "rc=$RC args=[$A] log=$(tr '\n' ' ' < "$KR/colima.log") $OUT"
grep -q '^ssh -- sudo sh -c test -d /var/lib/rancher/kubelet/pods' "$KR/colima.log" \
  && ok "kubelet-root apply reads the root-owned kubelet dir AS ROOT (an unprivileged test -d read 'permission denied' as absent — moench)" \
  || bad "kubelet-root apply sudo" "$(grep '^ssh' "$KR/colima.log")"
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"; rm -f "$KR/colima.log"
OUT="$(KR_SSH_EMPTY_FIRST=2 MEMEX_KUBELET_ROOT_WAIT_S=0 kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^ssh -- sudo' "$KR/colima.log")" = 3 ] \
  && ok "kubelet-root apply waits for kubelet to create pods/ instead of failing on the first read" \
  || bad "kubelet-root apply wait" "rc=$RC $(grep -c '^ssh' "$KR/colima.log") reads $OUT"
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"; rm -f "$KR/colima.log"
OUT="$(KR_SSH_ERR='sudo: a password is required' MEMEX_KUBELET_ROOT_WAIT_TRIES=2 MEMEX_KUBELET_ROOT_WAIT_S=0 kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" != 0 ] && case "$OUT" in *"UNKNOWN"*"a password is required"*) true ;; *) false ;; esac && case "$OUT" in *"did not take the root-dir"*) false ;; *) true ;; esac \
  && ok "a read that ERRORS is reported as unknown with its answer, never as 'kubelet did not take the root-dir'" \
  || bad "kubelet-root apply read error" "rc=$RC $OUT"
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"; rm -f "$KR/colima.log"
OUT="$(MEMEX_KUBELET_ROOT_WAIT_TRIES=0 kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^ssh -- sudo' "$KR/colima.log")" = 1 ] \
  && ok "MEMEX_KUBELET_ROOT_WAIT_TRIES=0 still reads once (no verdict without a read)" || bad "wait tries 0" "rc=$RC $OUT"
cp "$KR/colima/default/colima.yaml" "$KR/after.yaml"; rm -f "$KR/colima.log"
OUT="$(kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" = 0 ] && cmp -s "$KR/after.yaml" "$KR/colima/default/colima.yaml" && ! grep -qE '^(stop|start)' "$KR/colima.log" 2>/dev/null \
  && ok "kubelet-root apply is idempotent: a profile that has the arg is left alone and the VM is not restarted" || bad "apply idempotent" "rc=$RC $OUT"
# the VM restarted but kubelet did not take the root-dir → loud, never a green line
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"
OUT="$(kr KR_SSH= bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" != 0 ] && case "$OUT" in *"did not take the root-dir"*) true ;; *) false ;; esac \
  && ok "a restart after which kubelet's root is not on the data disk FAILS, naming it" || bad "apply unverified" "rc=$RC $OUT"
cp "$KR/old.yaml" "$KR/colima/default/colima.yaml"; sed -i.x 's/    - --disable=traefik/    - --kubelet-arg=root-dir=\/var\/lib\/kubelet-elsewhere/' "$KR/colima/default/colima.yaml"; rm -f "$KR/colima/default/colima.yaml.x" "$KR/colima.log"
OUT="$(kr bash -c '. "$0"; cmd_kubelet_root apply --yes' "$CLI" </dev/null 2>&1)"; RC=$?
[ "$RC" != 0 ] && grep -q 'kubelet-elsewhere' "$KR/colima/default/colima.yaml" && ! grep -qE '^stop' "$KR/colima.log" 2>/dev/null \
  && ok "a profile with a DIFFERENT root-dir is not overwritten and the VM is not restarted" || bad "different root-dir" "rc=$RC $OUT"
rm -rf "$KR"

echo "── fleet join waits for this Mac's first heartbeat (2026-11-10) ────────"
HB="$(mktemp -d)"; mkdir -p "$HB/stubs" "$HB/home/.memex-local"
cat > "$HB/stubs/kubectl" <<'KEOF'
#!/bin/bash
r="$(cat "$HB_DIR/restarts" 2>/dev/null || echo 0)"
case "$*" in
  *"rollout restart"*) echo $(( r + 1 )) > "$HB_DIR/restarts" ;;
  *" logs "*) f="$HB_DIR/log.$r"; [ -f "$f" ] || f="$HB_DIR/log.last"; cat "$f" 2>/dev/null ;;
esac
exit 0
KEOF
chmod +x "$HB/stubs/kubectl"
REC='info: MeshWeaver.PluginCatalog.InstanceAutoRegistrationService[0]
      [DefaultInstall] reconciled: 3 installed, 9 up to date, 0 failed [DefaultViews, GraphViews, Plugins/Hosting] — MODULES LANDED ahead of content: [MeshWeaver.Hosting] — MODULE SET proposed: sequence 4 — the landed modules load at the next restart'
POSTED='dbug: Hosting[0]
      [BackLease] heartbeat armed on mesh/x: every 00:00:30 to https://control.example.test/api/hooks/Hosting/Heartbeats, readings from /host-readings/readings.json
dbug: Hosting[0]
      [BackLease] heartbeat posted to https://control.example.test/api/hooks/Hosting/Heartbeats: HTTP 200'
hbw() { rm -f "$HB/restarts" "$HB"/log.*; printf '%s\n' "$1" > "$HB/log.0"; printf '%s\n' "$2" > "$HB/log.1"; printf '%s\n' "$2" > "$HB/log.last"; shift 2
  OUT="$(env PATH="$HB/stubs:$PATH" HOME="$HB/home" MEMEX_LOCAL_HOME="$HB/home/.memex-local" HB_DIR="$HB" MEMEX_HEARTBEAT_POLL_SEC=0 MEMEX_LOCAL_LIB=1 "$@" \
    bash -c '. "$0"; fleet_wait_heartbeat "${HBW_MIN:-1}"' "$CLI" 2>&1)"; RC=$?; RESTARTS="$(cat "$HB/restarts" 2>/dev/null || echo 0)"; }
hbw "$REC" "$REC
$POSTED"
[ "$RC" = 0 ] && [ "$RESTARTS" = 1 ] && case "$OUT" in *"restarting the portal once"*"heartbeat posted to https://control.example.test/api/hooks/Hosting/Heartbeats HTTP 200"*) true ;; *) false ;; esac \
  && ok "Hosting landed for the next restart → ONE restart → ends ok naming the heartbeat's POST and its HTTP 200" || bad "restart then heartbeat" "rc=$RC restarts=$RESTARTS $OUT"
hbw "$REC" "$(printf '%s\n' "$REC" | sed 's/sequence 4/sequence 5/')" HBW_MIN=0
[ "$RC" != 0 ] && [ "$RESTARTS" = 1 ] && case "$OUT" in *"not restarting a second time"*"no heartbeat after 0 min"*"memex-local fleet heartbeat"*) true ;; *) false ;; esac \
  && ok "the portal is restarted at most ONCE; a wait that runs out FAILS naming the last state and the way to resume" || bad "single restart + timeout" "rc=$RC restarts=$RESTARTS $OUT"
TIER='warn: MeshWeaver.PluginCatalog.InstanceAutoRegistrationService[0]
      [DefaultInstall] 1 package(s) the registry declares in this instance'"'"'s default set are REFUSED by its plan tier and are not installed: ⛔ Not installed on this instance: Hosting needs plan tier enterprise, this instance is on free.. Raise the instance'"'"'s plan on the registry to receive them; nothing on this instance can.
      [DefaultInstall] reconciled: 0 installed, 9 up to date, 0 failed [DefaultViews, GraphViews]'
hbw "$TIER" "$TIER"
[ "$RC" != 0 ] && [ "$RESTARTS" = 0 ] && case "$OUT" in *"REFUSES Hosting"*"plan tier enterprise"*"is on free"*"Remedy:"*) true ;; *) false ;; esac \
  && ok "a plan tier that refuses Hosting STOPS the wait at once, naming the tier, the plan and the remedy — no restart" || bad "tier refusal" "rc=$RC restarts=$RESTARTS $OUT"
hs() { printf '%s\n' "$1" | env MEMEX_LOCAL_LIB=1 bash -c '. "$0"; heartbeat_state' "$CLI"; }
# the registry does not LIST Hosting to this instance (2026-11-12: a fleet Mac on plan free waited 13 days on "absent")
printf 'plugins:\n  registry:\n    registryUrl: "https://registry.example.test"\n    instanceId: "mini-7"\n' > "$HB/home/.memex-local/registry.yaml"
NOTLISTED_OLD='warn: MeshWeaver.PluginCatalog.InstanceAutoRegistrationService[0]
      The default install matched no packages for the operator'"'"'s patterns (wanted [Plugins/Hosting]; 40 pre-installed package(s) were still selected). Check PluginCatalog:InstallByDefault against the registry listing.
      [DefaultInstall] reconciled: 0 installed, 40 up to date, 0 failed [DefaultViews, GraphViews]'
hbw "$NOTLISTED_OLD" "$NOTLISTED_OLD"
[ "$RC" != 0 ] && [ "$RESTARTS" = 0 ] && case "$OUT" in *"does not LIST Hosting"*"'mini-7'"*"plan unknown"*"Instance grants"*"memex-local registry https://registry.example.test --key mwr_"*"memex-local update"*"memex-local fleet heartbeat"*) true ;; *) false ;; esac \
  && ok "platform ≤ 3.1.13051's 'matched no packages (wanted [Plugins/Hosting])' STOPS the wait at once: not listed, instance id, plan unknown, the tier remedy" || bad "not listed (old line)" "rc=$RC restarts=$RESTARTS $OUT"
NOTLISTED_NEW='fail: MeshWeaver.PluginCatalog.InstanceAutoRegistrationService[0]
      [DefaultInstall] PluginCatalog:InstallByDefault names Plugins/Hosting exactly, and the default install selects NOTHING for it: the registry'"'"'s listing for this instance does not carry that package (this instance is on plan free; listing complete: True). Raise the plan on the registry.
      [DefaultInstall] reconciled: 0 installed, 40 up to date, 0 failed [DefaultViews, GraphViews]'
hbw "$NOTLISTED_NEW" "$NOTLISTED_NEW"
[ "$RC" != 0 ] && [ "$RESTARTS" = 0 ] && case "$OUT" in *"does not LIST Hosting"*"'mini-7'"*"plan free"*"Instance grants"*"--key mwr_"*"memex-local fleet heartbeat"*) true ;; *) false ;; esac \
  && ok "MeshWeaver#8128's 'selects NOTHING for it' Error line STOPS the wait at once, naming the instance, the plan read from the line and the remedy" || bad "not listed (new line)" "rc=$RC restarts=$RESTARTS $OUT"
[ "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's/on plan free;/on plan unknown (the registry'"'"'s answer named no plan);/')")" = "notlisted|unknown" ] \
  && ok "…a plan the registry did not name reads 'unknown'" || bad "not listed unknown plan" "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's/on plan free;/on plan unknown (the registry answer named no plan);/')")"
[ "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's/on plan free; listing complete: True)/on plan pro)/')")" = "notlisted|pro" ] \
  && ok "…a plan closed by ')' with no listing tail is still read" || bad "not listed plan without tail" "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's/on plan free; listing complete: True)/on plan pro)/')")"
[ "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's|names Plugins/Hosting|names Hosting|')")" = "notlisted|free" ] \
  && ok "…and Hosting is matched bare as well as under a source prefix" || bad "not listed bare id" "$(hs "$(printf '%s\n' "$NOTLISTED_NEW" | sed 's|names Plugins/Hosting|names Hosting|')")"
REFUSED_NEW='fail: MeshWeaver.PluginCatalog.InstanceAutoRegistrationService[0]
      [DefaultInstall] PluginCatalog:InstallByDefault names Plugins/Hosting exactly, and the registry REFUSES it by plan tier: Hosting needs plan tier enterprise, this instance is on free. Raise the plan on the registry.'
[ "$(hs "$REFUSED_NEW")" = "tier|enterprise|free" ] && ok "MeshWeaver#8128's 'REFUSES it by plan tier' line is the tier state (tier enterprise, plan free)" || bad "refused new line" "$(hs "$REFUSED_NEW")"
hbw "$REFUSED_NEW" "$REFUSED_NEW"
[ "$RC" != 0 ] && case "$OUT" in *"REFUSES Hosting"*"plan tier enterprise"*"is on free"*"Instance grants"*) true ;; *) false ;; esac \
  && ok "…and it STOPS the wait with the tier remedy" || bad "refused new line wait" "rc=$RC $OUT"
[ "$(hs 'The default install matched no packages for the operator'"'"'s patterns (wanted [Plugins/*]; 40 pre-installed package(s) were still selected).
[DefaultInstall] reconciled: 0 installed, 40 up to date, 0 failed [DefaultViews]' | cut -d'|' -f1)" = absent ] \
  && ok "a 'matched no packages' line whose wanted list names no Hosting (a wildcard) stays absent" || bad "wildcard not Hosting" ""
[ "$(hs 'The default install matched no packages for the operator'"'"'s patterns (wanted [Plugins/HostingExtras]; 1 pre-installed package(s) were still selected).
[DefaultInstall] reconciled: 0 installed, 1 up to date, 0 failed [DefaultViews]' | cut -d'|' -f1)" = absent ] \
  && ok "…nor one wanting a package that merely starts with 'Hosting'" || bad "HostingExtras wanted" ""
[ "$(hs "$NOTLISTED_OLD
$REC" | cut -d'|' -f1)" = restart ] && ok "a later reconcile that DID select Hosting wins over an earlier not-listed line" || bad "not listed then installed" "$(hs "$NOTLISTED_OLD
$REC")"
rm -f "$HB/home/.memex-local/registry.yaml"
hbw "" "" HBW_MIN=0
[ "$RC" != 0 ] && case "$OUT" in *"last state: reconciling"*) true ;; *) false ;; esac && ok "no reconcile at all: the bounded wait ends red, never hangs" || bad "no reconcile" "rc=$RC $OUT"
hbw "$(printf '%s\n' "$REC" | sed 's/ — MODULE SET.*//')
$POSTED" "" 
[ "$RC" = 0 ] && [ "$RESTARTS" = 0 ] && ok "Hosting already loaded (no restart pending): no restart, ends at the heartbeat" || bad "no restart needed" "rc=$RC restarts=$RESTARTS $OUT"
hbw "$(printf '%s\n' "$POSTED" | sed '$d' | sed '$d')" "" MEMEX_LOG_LEVEL=Information
[ "$RC" = 0 ] && case "$OUT" in *"ARMED"*"Debug line"*"level Information"*) true ;; *) false ;; esac \
  && ok "at a log level that hides the Debug 'posted' line, an armed heartbeat ends it and says to confirm on control" || bad "armed at Information" "rc=$RC $OUT"
[ "$(hs '[DefaultInstall] reconciled: 1 installed, 0 up to date, 0 failed [HostingExtras] — MODULE SET proposed: sequence 2 — the landed modules load at the next restart' | cut -d'|' -f1)" = absent ] \
  && ok "a package that merely starts with 'Hosting' is not Hosting" || bad "Hosting id match" "$(hs '[DefaultInstall] reconciled: 1 installed, 0 up to date, 0 failed [HostingExtras]')"
[ "$(hs '[BackLease] heartbeat posted to https://c.example.test/x: HTTP 401' | cut -d'|' -f1)" != posted ] && ok "a POST answered 401 is not a heartbeat that reached control" || bad "401 counted" ""
[ "$(hs '[BackLease] heartbeat NOT accepted by https://c.example.test/x: HTTP 401 unknown deployment' )" = "rejected|https://c.example.test/x: HTTP 401 unknown deployment" ] \
  && ok "a heartbeat control did not accept is reported with control's answer" || bad "rejected detail" "$(hs '[BackLease] heartbeat NOT accepted by https://c.example.test/x: HTTP 401 unknown deployment')"
sed -n '/^cmd_fleet() {/,/^}/p' "$CLI" | sed -n '/^    join)/,/^      ;;/p' | grep -q 'fleet_wait_heartbeat "\$hb_min"' \
  && ok "fleet join's tail waits for the heartbeat" || bad "join tail wiring" "missing"
OUT="$(env PATH="$HB/stubs:$PATH" HOME="$HB/home" MEMEX_LOCAL_HOME="$HB/home/.memex-local" "$CLI" fleet heartbeat --wait x 2>&1)" && bad "--wait x accepted" "$OUT" || ok "fleet heartbeat refuses a --wait that is not whole minutes"
rm -rf "$HB"

echo "── first-attach brings PyYAML when python3 has none (2026-11-10) ──────"
PY="$(mktemp -d)"; mkdir -p "$PY/bin"; REALPY="$(command -v python3)"
cat > "$PY/bin/python3" <<STUB
#!/bin/bash
if [ "\$1" = -c ] && [ "\$2" = 'import yaml' ]; then exit 1; fi
if [ "\$1" = -m ] && [ "\$2" = venv ]; then
  mkdir -p "\$3/bin"
  printf '#!/bin/bash\nexit 0\n' > "\$3/bin/python3"
  printf '#!/bin/bash\necho "\$*" >> "$PY/pip.log"\nexit 0\n' > "\$3/bin/pip"
  chmod +x "\$3/bin/python3" "\$3/bin/pip"; exit 0
fi
exec "$REALPY" "\$@"
STUB
chmod +x "$PY/bin/python3"
OUT="$(PATH="$PY/bin:$FAO/bin:$PATH" MEMEX_ATTACH_VENV="$PY/venv" MEMEX_HEADLESS=1 bash "$FA" "${FA_ARGS[@]}" --owner bob --owner-email bob@example.com </dev/null 2>&1)"
grep -q "PyYAML for the attach" <<<"$OUT" && grep -q "install -q --disable-pip-version-check pyyaml" "$PY/pip.log" 2>/dev/null && ! grep -q "No module named 'yaml'" <<<"$OUT" \
  && ok "first-attach creates a private venv with PyYAML when python3 lacks it (the second Mac Studio died at 0/6 without it)" \
  || bad "first-attach pyyaml" "$(tail -c 700 <<<"$OUT") | pip: $(cat "$PY/pip.log" 2>/dev/null)"
OUT2="$(PATH="$PY/bin:$FAO/bin:$PATH" MEMEX_ATTACH_VENV="$PY/venv" MEMEX_HEADLESS=1 bash "$FA" "${FA_ARGS[@]}" --owner bob --owner-email bob@example.com </dev/null 2>&1)"
[ "$(grep -c pyyaml "$PY/pip.log")" = 1 ] && ! grep -q "PyYAML for the attach" <<<"$OUT2" \
  && ok "…and reuses that venv on the next attach (no second install)" || bad "first-attach pyyaml reuse" "$(cat "$PY/pip.log")"
rm -rf "$PY"

echo "── fleet join attaches the build host WITHOUT the registry bundle index by default (2026-11-10) ──────"
JH="$(mktemp -d)"; mkdir -p "$JH/code" "$JH/home"
printf '{"f":{"buildApi":"https://ops.example.test/api/builds","buildRegistry":"r.example.test","pullUser":"u","pluginsRegistry":"https://reg.example.test"}}' > "$JH/code/code.json"
printf 'w' > "$JH/code/w"; printf 'p' > "$JH/code/p"; printf 'mwi_k' > "$JH/code/k"
# the stub first-attach records its argv and the files of the --secrets-from directory, and exits FA_RC
cat > "$JH/fa.sh" <<FASTUB
#!/bin/bash
echo "\$*" > "$JH/args"
d="\$(printf '%s' "\$*" | sed -n 's/.*--secrets-from \([^ ]*\).*/\1/p')"
ls "\$d" > "$JH/files"
exit "\${FA_RC:-0}"
FASTUB
fja() { env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$JH/home" MEMEX_FIRST_ATTACH="$JH/fa.sh" "$@" bash -c '. "$0"; ACC_JOBS_ENABLED=true; ACC_TOK_ENABLED=false; fleet_apply_buildhost "$1"' "$CLI" "$JH/code" 2>&1; }
OUT="$(fja)"
! grep -q -- "--plugins-registry" "$JH/args" && ! grep -qx instance-key "$JH/files" && grep -q "bundle index stays off" <<<"$OUT" \
  && ok "fleet join's build-host attach leaves the registry bundle index OFF by default (an H8 host never claims on the assemblies-only AI bundle)" \
  || bad "join h8 default" "args=$(cat "$JH/args") files=$(tr '\n' ' ' < "$JH/files") $OUT"
grep -q -- "--profile build " "$JH/args" && [ ! -e "$JH/home/enrol/buildhost" ] && ! compgen -G "$JH/home/enrol/attach.*" >/dev/null \
  && ok "a SUCCESSFUL attach removes the kept build items and its secrets directory (the cluster's Secrets hold them now)" || bad "attach cleanup" "$(ls -la "$JH/home/enrol" 2>&1) $OUT"
OUT="$(fja MEMEX_BUILDHOST_REGISTRY_BUNDLES=1)"
grep -q -- "--plugins-registry https://reg.example.test" "$JH/args" && grep -qx instance-key "$JH/files" \
  && ok "…and MEMEX_BUILDHOST_REGISTRY_BUNDLES=1 opts in (key file + --plugins-registry)" || bad "join h8 opt-in" "args=$(cat "$JH/args") $OUT"
echo "── a join whose build step failed KEEPS the build items; 'buildhost attach' finishes it, no rejoin (2026-11-15) ──"
OUT="$(fja FA_RC=1)"
K="$JH/home/enrol/buildhost"
[ "$(cat "$K/worker" 2>/dev/null)" = w ] && [ "$(cat "$K/pull")" = p ] && [ "$(cat "$K/api")" = https://ops.example.test/api/builds ] && [ "$(cat "$K/pull-user")" = u ] \
  && [ "$(stat -c%a "$K/worker" 2>/dev/null || stat -f%Lp "$K/worker")" = 600 ] && [ "$(stat -c%a "$K" 2>/dev/null || stat -f%Lp "$K")" = 700 ] \
  && grep -q "memex-local buildhost attach" <<<"$OUT" \
  && ok "a FAILED attach keeps the worker/pull tokens and the facts (0600 in a 0700 dir) and names 'buildhost attach'" || bad "attach keep on failure" "$(ls -la "$K" 2>&1) $OUT"
OUT="$(env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$JH/home" MEMEX_FIRST_ATTACH="$JH/fa.sh" bash -c '. "$0"; ACC_JOBS_ENABLED=true; ACC_TOK_ENABLED=false; buildhost_attach' "$CLI" 2>&1)"
grep -q -- "--secrets-from" "$JH/args" && grep -qx worker "$JH/files" && grep -qx pull "$JH/files" && [ ! -e "$K" ] \
  && ok "buildhost_attach re-runs the attach from the KEPT items alone (no code, no key) and removes them on success" || bad "attach from kept" "$OUT"
OUT="$(env MEMEX_LOCAL_LIB=1 MEMEX_LOCAL_HOME="$JH/home" MEMEX_FIRST_ATTACH="$JH/fa.sh" bash -c '. "$0"; buildhost_attach' "$CLI" 2>&1)" && bad "an attach with nothing kept succeeded" "$OUT" \
  || { grep -q "memex-local fleet join" <<<"$OUT" && ok "with nothing kept the attach refuses and names the rejoin (control's Approve re-issues the items)" || bad "attach nothing kept" "$OUT"; }
FA="$HERE/../../backlease/first-attach.sh"
pl="$(grep -n -- '--profile) profile=' "$FA" | head -1 | cut -d: -f1)"; sl="$(grep -n '^sizing="' "$FA" | head -1 | cut -d: -f1)"
[ -n "$pl" ] && [ -n "$sl" ] && [ "$pl" -lt "$sl" ] && grep -q 'host-fits-node.py" "$alloc" "$here/build-host-mac.values.yaml" ${fit_args' "$FA" && grep -q 'build-host-mac.values.yaml" ${sizing_args' "$FA" \
  && ok "the real first-attach parses --profile before it reads <home>/buildhost-follow/<profile>/sizing.yaml, and both the fit check and the helm install layer it" || bad "first-attach sizing wiring" "profile@$pl sizing@$sl"
rm -rf "$JH"

echo "── the tap tarball carries every directory the formula installs (2026-11-10) ──────"
TB="$(mktemp -d)"
if out="$(bash "$HERE/../../../deploy/homebrew/scripts/make-tarball.sh" 0.0.0-test "$TB/t.tar.gz" HEAD 2>&1)"; then
  E="$(tar -tzf "$TB/t.tar.gz")"
  grep -qxF "memex-local-0.0.0-test/deploy/backlease/first-attach.sh" <<<"$E" \
    && ok "the tarball ships deploy/backlease/first-attach.sh (fleet join's build-host attach skipped without it on the second Mac Studio)" \
    || bad "tarball backlease" "$(grep -c '' <<<"$E") entries, no first-attach.sh"
  miss=""
  for d in $(grep -oE 'Dir\["deploy/[A-Za-z0-9_.-]+' "$HERE/../../../deploy/homebrew/Formula/memex-local.rb" | sed 's/^Dir\["//' | sort -u); do
    grep -qE "^memex-local-0.0.0-test/$d/." <<<"$E" || miss="$miss $d"
  done
  [ -z "$miss" ] && ok "every Dir[] the formula installs from is in the tarball" || bad "tarball dirs" "missing:$miss"
else
  bad "make-tarball" "$out"
fi
rm -rf "$TB"

echo "── the token models and the default chat model fit THIS Mac's memory (2026-11-11) ──────"
tm() { env MEMEX_LOCAL_LIB=1 MEMEX_TOKEN_MODELS_UNCHECKED=0 PATH="$STUBS:$PATH" bash -c '. "$0"; ollama() { return 1; }; ACC_TOK_MODELS="$1"; ACC_JOBS_ENABLED="$2"; token_models_fit 2>/dev/null; printf "%s" "$ACC_TOK_MODELS"' "$CLI" "$@"; }
[ "$(MEMEX_HOST_MEM_GIB=128 MEMEX_COLIMA_MEM=16 tm 'qwen3.8:27b-mlx qwen3.6' true)" = "qwen3.8:27b-mlx qwen3.6" ] \
  && ok "a 128 GB Mac Studio with jobs keeps both fleet token models" || bad "128 keeps" "$(MEMEX_HOST_MEM_GIB=128 MEMEX_COLIMA_MEM=16 tm 'qwen3.8:27b-mlx qwen3.6' true)"
[ "$(MEMEX_HOST_MEM_GIB=56 MEMEX_COLIMA_MEM=16 tm 'qwen3.8:27b-mlx qwen3.6' true)" = "qwen3.8:27b-mlx" ] \
  && ok "a 56 GB Mac with jobs keeps qwen3.8 (18 GiB) and drops qwen3.6 (22 GiB > 56−16−8−12 = 20)" || bad "56 drops" "$(MEMEX_HOST_MEM_GIB=56 MEMEX_COLIMA_MEM=16 tm 'qwen3.8:27b-mlx qwen3.6' true)"
[ "$(MEMEX_HOST_MEM_GIB=48 MEMEX_COLIMA_MEM=16 MEMEX_OLLAMA_MODEL=qwen3:8b tm 'qwen3.8:27b-mlx qwen3.6' true)" = "qwen3:8b" ] \
  && ok "a 48 GB Mac mini with jobs holds neither fleet model (budget 12 GiB) and serves its own qwen3:8b" || bad "48 none" "$(MEMEX_HOST_MEM_GIB=48 MEMEX_COLIMA_MEM=16 MEMEX_OLLAMA_MODEL=qwen3:8b tm 'qwen3.8:27b-mlx qwen3.6' true)"
OUT="$(env MEMEX_LOCAL_LIB=1 MEMEX_TOKEN_MODELS_UNCHECKED=0 MEMEX_HOST_MEM_GIB=24 MEMEX_COLIMA_MEM=12 MEMEX_OLLAMA_MODEL=qwen3:8b bash -c '. "$0"; ollama() { return 1; }; ACC_TOK_MODELS="qwen3.8:27b-mlx qwen3.6"; ACC_JOBS_ENABLED=false; token_models_fit; printf "MODELS=%s" "$ACC_TOK_MODELS"' "$CLI" 2>&1)"
case "$OUT" in *"cannot hold: qwen3.8:27b-mlx(18 GiB) qwen3.6(22 GiB)"*"serves its own chat model 'qwen3:8b'"*"MODELS=qwen3:8b") ok "a 24 GB Mac mini serves its own chat model when no declared token model fits, and says why" ;; *) bad "24 fallback" "$OUT" ;; esac
[ "$(MEMEX_HOST_MEM_GIB=128 MEMEX_COLIMA_MEM=16 tm 'my-own:model' false)" = "my-own:model" ] && ok "a model of unknown size is kept (said as unchecked), never silently dropped" || bad "unknown kept" ""
d() { env MEMEX_LOCAL_LIB=1 MEMEX_PROFILE= MEMEX_OLLAMA_MODEL= MEMEX_HOST_ARCH=arm64 MEMEX_COLIMA_MEM=16 "$@" bash -c '. "$0"; host_default_model' "$CLI"; }
[ "$(d MEMEX_HOST_MEM_GIB=48 MEMEX_HOST_TAKES_JOBS=0)" = "qwen3.8:27b-mlx" ] && [ "$(d MEMEX_HOST_MEM_GIB=48 MEMEX_HOST_TAKES_JOBS=1)" = "qwen3:8b" ] && [ "$(d MEMEX_HOST_MEM_GIB=64 MEMEX_HOST_TAKES_JOBS=1)" = "qwen3.8:27b-mlx" ] \
  && ok "the default chat model leaves room for a build VM on a jobs YES: 48 GB → qwen3:8b with jobs, qwen3.8 without; 64 GB → qwen3.8 either way" || bad "jobs-aware default" "$(d MEMEX_HOST_MEM_GIB=48 MEMEX_HOST_TAKES_JOBS=1)"

echo "── fleet doctor: control's view of this Mac, each reading green or red with a remedy (2026-11-11) ──────"
FD="$(mktemp -d)"; mkdir -p "$FD/home/.memex-local" "$FD/stubs"
mkdir -p "$FD/state"; echo "escrowed 2026-11-12T09:00:00Z" > "$FD/state/bootstrap-token"; echo "ok 2026-11-12T09:00:00Z mini-owner" > "$FD/state/operator-ssh"
printf 'config:\n  memex_portal:\n    Hosting__Deployment: "mini-1"\n    Hosting__ModuleReportSecret: "s3cr3t-heartbeat-key-value"\n    Hosting__ControlInbox__Url: "http://127.0.0.1:1/api/hooks/Hosting/PlatformBuilds"\n' > "$FD/home/.memex-local/fleet.yaml"
cat > "$FD/srv.py" <<'PY'
import hashlib, hmac, http.server, json, sys, time
mode = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n)
        if mode == "404": self.send_response(404); self.end_headers(); return
        want = "sha256=" + hmac.new(b"s3cr3t-heartbeat-key-value", body, hashlib.sha256).hexdigest()
        d = json.loads(body)
        if self.path != "/api/fleet/self-status" or self.headers.get("X-Hub-Signature-256") != want or d.get("deployment") != "mini-1" or abs(d["ts"] - time.time()) > 300:
            self.send_response(401); self.end_headers(); return
        out = {"deployment": "mini-1", "now": "2026-11-11T10:00:00Z", "heartbeat": {"lastAt": "2026-11-11T09:59:48Z", "ageSeconds": 12},
               "record": {"present": mode != "norecord", "path": "Deployments/mini-1", "kind": "mac-host"},
               "enrolment": {"path": "Admin/MachineEnrolments/mini-1-x", "state": "joined", "open": None},
               "hostStatus": {"present": mode != "norecord", "at": "2026-11-11T09:59:48Z"}}
        b = json.dumps(out).encode(); self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
import os
s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[2] + ".tmp", "w") as f: f.write(str(s.server_address[1]))
os.replace(sys.argv[2] + ".tmp", sys.argv[2])
s.serve_forever()
PY
printf '#!/bin/bash\nprintf "NAME ID SIZE MODIFIED\\nqwen3:8b abc 5.2 GB now\\n"\n' > "$FD/stubs/ollama"
printf '#!/bin/bash\nexit 0\n' > "$FD/stubs/curl"; chmod +x "$FD/stubs/"*
fd() { local port=""; rm -f "$FD/port" "$FD/port.tmp"; python3 "$FD/srv.py" "$1" "$FD/port" 2>"$FD/srv.err" & local pid=$!; for _ in $(seq 1 150); do [ -s "$FD/port" ] && port="$(cat "$FD/port")" && break; sleep 0.2; done
  [ -n "$port" ] || { echo "the test server did not start: $(tail -c 400 "$FD/srv.err" 2>/dev/null)"; kill "$pid" 2>/dev/null; return 2; }
  printf 'config:\n  memex_portal:\n    Hosting__ReportTo: "http://127.0.0.1:%s"\n    Hosting__Deployment: "mini-1"\n    Hosting__BackLease__Accept__Jobs__Enabled: "false"\n    Hosting__BackLease__Accept__Tokens__Enabled: "false"\n' "$port" > "$FD/home/.memex-local/backlease.yaml"
  env PATH="$FD/stubs:$STUBS:$PATH" HOME="$FD/home" MEMEX_LOCAL_HOME="$FD/home/.memex-local" MEMEX_OLLAMA_MODEL=qwen3:8b MEMEX_FLEET_STATE_DIR="$FD/state" "$CLI" fleet doctor 2>&1; local rc=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return "$rc"; }
OUT="$(fd ok)"; RC=$?
[ "$RC" = 0 ] && grep -q "control's last heartbeat from 'mini-1': 12 s ago" <<<"$OUT" && grep -q 'Deployments/mini-1 on control (kind mac-host)' <<<"$OUT" && grep -q 'enrolment: joined' <<<"$OUT" \
  && grep -q 'model qwen3:8b: installed and answering' <<<"$OUT" && grep -q 'every reading is green' <<<"$OUT" \
  && ok "fleet doctor reads control's signed view (heartbeat age, record, enrolment, host status) and the model, all green → exit 0" || bad "doctor green" "rc=$RC $OUT"
case "$OUT" in *s3cr3t*) bad "fleet doctor printed the heartbeat key" "" ;; *) ok "fleet doctor never prints the heartbeat key (a fingerprint only)" ;; esac
grep -q 'bootstrap token: escrowed to the MDM' <<<"$OUT" && grep -q "operator SSH: Remote Login on, the operator's keys installed" <<<"$OUT" \
  && ok "fleet doctor reads the bootstrap's own readings: bootstrap token escrowed and operator SSH green" || bad "doctor bootstrap readings" "$OUT"
echo "not-escrowed 2026-11-12T09:00:00Z command since 2026-11-12T08:00:00Z" > "$FD/state/bootstrap-token"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'bootstrap token: NOT escrowed' <<<"$OUT" && grep -q 'remedy: sign out and back in.*sudo profiles install -type bootstraptoken' <<<"$OUT" \
  && ok "an un-escrowed bootstrap token is RED: sign out and back in first, then 'sudo profiles install -type bootstraptoken'" || bad "doctor bootstrap token red" "rc=$RC $OUT"
mkdir -p "$FD/home/.memex-local/enrol"; printf 'x' > "$FD/home/.memex-local/enrol/mini-1.signin"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'sign-in: handed over by the join .* but NOT installed yet' <<<"$OUT" && ok "a handed-over sign-in that is not installed yet is RED in fleet doctor, with its remedy" || bad "doctor pending signin" "rc=$RC $OUT"
rm -f "$FD/home/.memex-local/enrol/mini-1.signin"
rm -f "$FD/state/bootstrap-token"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'bootstrap token: no reading' <<<"$OUT" && ok "no bootstrap-token reading at all is RED (the bootstrap has not run here), never a pass" || bad "doctor no reading" "rc=$RC $OUT"
echo "escrowed 2026-11-12T09:00:00Z" > "$FD/state/bootstrap-token"
mv "$FD/home/.memex-local/fleet.yaml" "$FD/fleet.yaml.kept"
printf 'failed 2026-11-12T11:00:00Z exit 1: err  setup --apply: the portal refused the answers — signIn: Choose at least one way to sign in\n' > "$FD/state/stage"
printf 'skipped 2026-11-12T11:00:00Z the setup comes first\n' > "$FD/state/join"
OUT="$(env PATH="$FD/stubs:$STUBS:$PATH" HOME="$FD/home" MEMEX_LOCAL_HOME="$FD/home/.memex-local" MEMEX_FLEET_STATE_DIR="$FD/state" "$CLI" fleet doctor 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'not joined' <<<"$OUT" && grep -q "the fleet bootstrap is stuck at: failed .*signIn: Choose at least one way to sign in" <<<"$OUT" && grep -q "the fleet bootstrap's join: skipped" <<<"$OUT" \
  && ok "not joined on a fleet Mac: fleet doctor names the bootstrap's join reading and the stage it is stuck at, with why" || bad "doctor not joined stage" "rc=$RC $OUT"
mv "$FD/fleet.yaml.kept" "$FD/home/.memex-local/fleet.yaml"; rm -f "$FD/state/stage" "$FD/state/join"
OUT="$(fd norecord)"; RC=$?
[ "$RC" = 1 ] && grep -q 'control has no Deployments/mini-1 record' <<<"$OUT" && grep -q 'remedy: the Approve opens it as a pull request' <<<"$OUT" \
  && ok "a missing Deployments record is RED with its remedy, and the doctor exits 1" || bad "doctor no record" "rc=$RC $OUT"
NL='[DefaultInstall] PluginCatalog:InstallByDefault names Plugins/Hosting exactly, and the default install selects NOTHING for it: the registry'"'"'s listing for this instance does not carry that package (this instance is on plan free; listing complete: True).'
OUT="$(FAKE_MODULE_LOAD="$NL" fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'the registry does not LIST Hosting to this instance.*(plan free)' <<<"$OUT" && grep -q 'remedy: a platform admin of .*Instance grants.*--key mwr_.*memex-local update.*memex-local fleet heartbeat' <<<"$OUT" \
  && ok "fleet doctor is RED when the portal log says the registry does not list Hosting, with the plan remedy" || bad "doctor not listed" "rc=$RC $OUT"
OUT="$(FAKE_MODULE_LOAD='The default install matched no packages for the operator'"'"'s patterns (wanted [Plugins/Hosting]; 40 pre-installed package(s) were still selected).' fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'does not LIST Hosting.*(plan unknown)' <<<"$OUT" && ok "…also for platform ≤ 3.1.13051's 'matched no packages' line (plan unknown)" || bad "doctor not listed old" "rc=$RC $OUT"
OUT="$(FAKE_MODULE_LOAD='[DefaultInstall] PluginCatalog:InstallByDefault names Plugins/Hosting exactly, and the registry REFUSES it by plan tier: Hosting needs plan tier enterprise, this instance is on free.' fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -q 'REFUSES Hosting.*plan tier enterprise, this instance is on free' <<<"$OUT" && grep -q 'remedy: .*plan tier enterprise.*Instance grants' <<<"$OUT" \
  && ok "…and RED with the tier named when the registry refuses Hosting by plan tier" || bad "doctor tier" "rc=$RC $OUT"
OUT="$(fd 404)"; RC=$?
[ "$RC" = 1 ] && grep -q 'does not answer /api/fleet/self-status yet' <<<"$OUT" && ok "a control that does not serve the endpoint is RED (unread), never a pass" || bad "doctor 404" "rc=$RC $OUT"
# a jobs-YES Mac whose runner logs carry no claim line (and no seed): the doctor still reads to the END — a grep that matches
# nothing must never end it under set -e (the second Mac's first doctor stopped silently after "build disk", exit 1)
cat > "$FD/stubs/colima" <<'STUB'
#!/bin/bash
case "$*" in
  *version*) echo "colima version 0.10.3" ;;
  "list --json") echo '{"name":"build","status":"Running","cpus":16,"memory":92341796864,"disk":214748364800}' ;;
  ssh*df*) echo "155 GiB free of 196 GiB" ;;
  *) : ;;
esac
exit 0
STUB
cat > "$FD/stubs/kubectl" <<'STUB'
#!/bin/bash
case "$*" in
  *version*) echo "Client Version: v1.37.1" ;;
  *"get pods"*) printf 'build-host-mac-a 1/1 Running 0 1m\nbuild-host-mac-b 1/1 Running 0 1m\n' ;;
  *logs*) echo "build-run: nothing relevant" ;;
esac
exit 0
STUB
chmod +x "$FD/stubs/colima" "$FD/stubs/kubectl"
fdj() { local port; rm -f "$FD/port"; python3 "$FD/srv.py" ok "$FD/port" 2>"$FD/srv.err" & local pid=$!; for _ in $(seq 1 150); do [ -s "$FD/port" ] && port="$(cat "$FD/port")" && break; sleep 0.2; done
  printf 'config:\n  memex_portal:\n    Hosting__ReportTo: "http://127.0.0.1:%s"\n    Hosting__Deployment: "mini-1"\n    Hosting__BackLease__Accept__Jobs__Enabled: "true"\n    Hosting__BackLease__Accept__Tokens__Enabled: "false"\n' "$port" > "$FD/home/.memex-local/backlease.yaml"
  env PATH="$FD/stubs:$STUBS:$PATH" HOME="$FD/home" MEMEX_LOCAL_HOME="$FD/home/.memex-local" MEMEX_OLLAMA_MODEL=qwen3:8b MEMEX_FLEET_STATE_DIR="$FD/state" "$CLI" fleet doctor 2>&1; local rc=$?
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return "$rc"; }
# THE KEY THE PORTAL USES (Systemorph/Memex#1325, eiger 2026-12-08): helm layers the overlay AFTER fleet.yaml, so an overlay
# Hosting__ModuleReportSecret outranks the one the join wrote. Doctor must fingerprint THAT key (never only fleet.yaml's) and go
# red when the two differ, naming both fingerprints and the remedy. The fake control above accepts the fleet.yaml key only.
FKV='s3cr3t-heartbeat-key-value'; OKV='older-overlay-key-NEVER-PRINTED'
FFP="sha256:$(printf '%s' "$FKV" | shasum -a 256 | cut -c1-12)"; OFP="sha256:$(printf '%s' "$OKV" | shasum -a 256 | cut -c1-12)"
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\n' "$OKV" > "$FD/home/.memex-local/values.local.yaml"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 1 ] && grep -qF "$OFP" <<<"$OUT" && grep -qF "$FFP" <<<"$OUT" && grep -q 'Hosting__ModuleReportSecret' <<<"$OUT" && grep -q 'values.local.yaml' <<<"$OUT" \
  && [ "$(grep -F "$FFP" <<<"$OUT" | grep -vcF "$OFP")" = 0 ] \
  && ok "fleet doctor: an overlay heartbeat key that differs from fleet.yaml's is RED and names BOTH fingerprints; no green line vouches for the key the portal does not use" || bad "doctor overlay key shadows fleet.yaml" "rc=$RC $OUT"
grep -q 'remedy: .*values.local.yaml.bak-fleet-key.*Hosting__ModuleReportSecret.*memex-local update' <<<"$OUT" \
  && ok "...and its remedy is exact: keep a copy (values.local.yaml.bak-fleet-key), delete the one overlay line, memex-local update" || bad "doctor overlay key remedy" "$OUT"
case "$OUT" in *"$OKV"*|*"$FKV"*) bad "fleet doctor printed a heartbeat key" "" ;; *) ok "...and prints neither key (fingerprints only)" ;; esac
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "%s"\n' "$FKV" > "$FD/home/.memex-local/values.local.yaml"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 0 ] && grep -qF "$FFP" <<<"$OUT" && ! grep -q 'bak-fleet-key' <<<"$OUT" \
  && ok "NEGATIVE CONTROL: an overlay holding the SAME key as fleet.yaml shadows nothing: green, the fingerprint named" || bad "doctor overlay with the same key" "rc=$RC $OUT"
printf 'config:\n  memex_portal:\n    Portal__InstanceName: "mini-1"\n' > "$FD/home/.memex-local/values.local.yaml"
OUT="$(fd ok)"; RC=$?
[ "$RC" = 0 ] && grep -qF "$FFP" <<<"$OUT" \
  && ok "NEGATIVE CONTROL: an overlay with no heartbeat key leaves fleet.yaml's key the effective one: green, the fingerprint named" || bad "doctor overlay without a key" "rc=$RC $OUT"
rm -f "$FD/home/.memex-local/values.local.yaml"
OUT="$(fdj)"; RC=$?
[ "$RC" = 1 ] && grep -q 'no release follower installed' <<<"$OUT" && grep -q 'reading(s) red' <<<"$OUT" && grep -q 'runner: no claim line in the last 400 log lines' <<<"$OUT" && grep -q 'package seed: not installed yet' <<<"$OUT" && grep -q 'model qwen3:8b' <<<"$OUT" && grep -q 'fleet doctor:' <<<"$OUT" \
  && ok "fleet doctor on a jobs-YES Mac reads to the END when the runner logs carry no claim line (exit 1 for exactly its one red reading — no follower in the fixture — never a silent stop after the disk reading)" || bad "doctor jobs path" "rc=$RC $OUT"
rm -rf "$FD"

echo "── fleet join: a sign-in that cannot be installed yet is HANDED OVER by file; one that fails makes the join fail (2026-11-12) ──"
SH="$(mktemp -d)"; mkdir -p "$SH/items" "$SH/home/.memex-local/enrol"
printf 'super-secret-client-value-1234' > "$SH/items/e"
printf '{"v":2,"d":"mini-1","f":{"tenant":"00000000-0000-0000-0000-0000000000aa","clientId":"11111111-1111-1111-1111-111111111111"},"s":{}}' > "$SH/items/code.json"
sh_run() { env HOME="$SH/home" MEMEX_LOCAL_HOME="$SH/home/.memex-local" MEMEX_LOCAL_LIB=1 PATH="$STUBS:$PATH" bash -c '. "$0"; id=mini-1; '"$SHE" "$CLI" 2>&1; }
# 1. no private-network name yet (the bootstrap brings the network up after the join): handed over, 0600, never printed
SHE='tailnet_name() { :; }; rc=0; fleet_apply_signin "'"$SH/items"'" || rc=$?; echo "RC=$rc"'
OUT="$(sh_run)"
case "$OUT" in *"handed to the device bootstrap"*"RC=0"*) [ "$(cat "$SH/home/.memex-local/enrol/mini-1.signin")" = "super-secret-client-value-1234" ] && [ "$(ls -l "$SH/home/.memex-local/enrol/mini-1.signin" | cut -c1-10)" = "-rw-------" ] \
  && grep -q '^clientId=11111111-1111-1111-1111-111111111111$' "$SH/home/.memex-local/enrol/mini-1.signin-facts" && grep -q '^tenant=00000000-0000-0000-0000-0000000000aa$' "$SH/home/.memex-local/enrol/mini-1.signin-facts" \
  && ok "no private-network name yet: the sign-in is HANDED OVER (0600 secret + tenant/client id), never dropped" || bad "signin handover files" "$(ls -l "$SH/home/.memex-local/enrol")" ;; *) bad "signin handover" "$OUT" ;; esac
case "$OUT" in *super-secret*) bad "the sign-in secret is never printed" "" ;; *) ok "the handed-over sign-in secret is never printed" ;; esac
# 2. a name, and `internal on` fails: the step FAILS (the join turns non-zero)
SHE='tailnet_name() { echo mini-1.net.example.test; }; cmd_internal() { return 1; }; rc=0; fleet_apply_signin "'"$SH/items"'" || rc=$?; echo "RC=$rc"'
OUT="$(sh_run)"
case "$OUT" in *"'internal on' failed — NOT installed"*"RC=1"*) ok "a sign-in that does not land fails the step (exit 1), never a warning that reads ok" ;; *) bad "signin failure" "$OUT" ;; esac
# 3. a secret without its client id: NOT installed, failed
printf '{"v":2,"d":"mini-1","f":{},"s":{}}' > "$SH/items/code.json"
SHE='tailnet_name() { echo n; }; rc=0; fleet_apply_signin "'"$SH/items"'" || rc=$?; echo "RC=$rc"'
OUT="$(sh_run)"; case "$OUT" in *"no tenant/clientId — NOT installed"*"RC=1"*) ok "a secret without its tenant/client id is NOT installed and fails the step" ;; *) bad "signin no facts" "$OUT" ;; esac
grep -q 'fleet_apply_signin "\$items" || signin_failed=1' "$CLI" && grep -q 'exit 4' "$CLI" && ok "the join exits 4 when its sign-in did not land (a join without a sign-in never reads ok)" || bad "join exit 4" ""
rm -rf "$SH"

echo "── the local ingress never pins browsers to https for localhost: HSTS max-age=0 (2026-11-11) ──────"
HS="$(mktemp -d)"; mkdir -p "$HS/stubs"
cat > "$HS/stubs/helm" <<STUB
#!/bin/bash
echo "helm \$*" >> "$HS/log"; exit 0
STUB
cat > "$HS/stubs/kubectl" <<STUB
#!/bin/bash
echo "kubectl \$*" >> "$HS/log"
case "\$*" in *"get configmap ingress-nginx-controller"*) cat "$HS/cm" 2>/dev/null || exit 1 ;; esac
exit 0
STUB
chmod +x "$HS/stubs/"*
hs() { env MEMEX_LOCAL_LIB=1 PATH="$HS/stubs:$PATH" bash -c '. "$0"; '"$1" "$CLI" 2>&1; }
: > "$HS/log"; hs install_ingress_nginx >/dev/null
grep -q -- '--set-string controller.config.hsts=true --set-string controller.config.hsts-max-age=0 --set-string controller.config.hsts-include-subdomains=true --set-string controller.config.hsts-preload=false' "$HS/log" \
  && ok "a fresh install's ingress-nginx answers Strict-Transport-Security max-age=0; includeSubDomains (never the 1-year default that broke loopback OAuth)" || bad "install hsts" "$(cat "$HS/log")"
printf 'allow-snippet-annotations=false\n' > "$HS/cm"; : > "$HS/log"
OUT="$(hs ensure_ingress_no_hsts)"
grep -q 'kubectl -n ingress-nginx patch configmap ingress-nginx-controller --type merge -p {"data":{"hsts":"true","hsts-max-age":"0","hsts-include-subdomains":"true","hsts-preload":"false"}}' "$HS/log" \
  && ok "an EXISTING install gets the same keys patched into the controller's ConfigMap on update (no chart re-run)" || bad "update hsts patch" "$OUT / $(cat "$HS/log")"
printf 'hsts=true\nhsts-include-subdomains=true\nhsts-max-age=0\nhsts-preload=false\n' > "$HS/cm"; : > "$HS/log"
hs ensure_ingress_no_hsts >/dev/null; ! grep -q 'patch' "$HS/log" && ok "…and a ConfigMap that already says so is left alone (idempotent)" || bad "hsts idempotent" "$(cat "$HS/log")"
rm -f "$HS/cm"; OUT="$(hs ensure_ingress_no_hsts)"
grep -q 'no ConfigMap ingress-nginx/ingress-nginx-controller to set HSTS on' <<<"$OUT" && ok "a missing controller ConfigMap is SAID (a warning naming it), never a silent skip" || bad "hsts not found" "$OUT"
grep -q 'ensure_ingress_no_hsts' <<<"$(sed -n '/^cmd_update() {/,/^}/p' "$CLI")" && ok "every update runs it (existing installs on eiger and the second Mac heal on their next update)" || bad "update calls hsts" ""
A="$(sed -n '/^cmd_autoupdate() {/,/^}/p' "$CLI")"
grep -q 'memex-local" settle' <<<"$A" && [ "$(grep -n 'memex-local" settle' <<<"$A" | cut -d: -f1)" -lt "$(grep -n 'chart and share assets unchanged' <<<"$A" | head -1 | cut -d: -f1)" ] \
  && grep -q 'ensure_ingress_no_hsts' <<<"$(sed -n '/^cmd_settle() {/,/^}/p' "$CLI")" \
  && ok "the autoupdate agent runs 'settle' after EVERY upgrade, before the assets-unchanged skip — a script-only repair (HSTS) reaches existing Macs" || bad "autoupdate settle" ""
rm -rf "$HS"

echo "── fleet steer: control's record steers this Mac's update line, every tick, from the first boot (2026-11-18) ──────"
# The regression: Memex#1084 set Continuous + 4.* on three mac-host records and no Mac moved — the record only SEEDED the
# portal's Admin/UpdatePolicy on first boot. Now the Mac asks control (the signed /api/fleet/self-status) for the line its
# record declares, renders it after the overlay, and re-applies the chart when it changed. The fake control answers what
# "$FS/record" holds, so one test = one record state; the re-apply is observed through a cmd_update stand-in.
FS="$(mktemp -d)"; mkdir -p "$FS/home/.memex-local"
printf 'config:\n  memex_portal:\n    Hosting__Deployment: "mini-1"\nsecrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "s3cr3t-heartbeat-key-value"\n' > "$FS/home/.memex-local/fleet.yaml"
cat > "$FS/srv.py" <<'PY'
import base64, hashlib, hmac, http.server, json, os, sys, time
rec = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0)); body = self.rfile.read(n)
        want = "sha256=" + hmac.new(b"s3cr3t-heartbeat-key-value", body, hashlib.sha256).hexdigest()
        d = json.loads(body)
        if self.path == "/api/hooks/Hosting/Heartbeats":
            # a host report: recorded only when signed with the Mac's OWN key, as control's inbox decides
            if self.headers.get("X-Hub-Signature-256") != want:
                self.send_response(401); self.end_headers(); return
            with open(rec + ".reports", "a") as f: f.write(body.decode() + "\n")
            self.send_response(200); self.end_headers(); return
        if self.path == "/api/fleet/harness-token":
            # control's rule: a token only for the Mac's OWN signature AND a harness-sync command it holds; the commit is the command's
            held = [c for c in (json.load(open(rec + ".commands")) if os.path.exists(rec + ".commands") else [])
                    if c.get("id") == d.get("commandId") and c.get("operation") == "harness-sync"]
            if self.headers.get("X-Hub-Signature-256") != want or d.get("deployment") != "mini-1":
                self.send_response(401); self.end_headers(); return
            if not held:
                self.send_response(409); self.end_headers(); return
            with open(rec + ".tokens", "a") as f: f.write(d["commandId"] + "\n")
            b = json.dumps({"token": "ghs_FAKE_TOKEN_VALUE", "repository": "Systemorph/MeshWeaver.Plugins", "commit": held[0]["commit"],
                            "path": "devtools/issue-replay"}).encode()
            self.send_response(200); self.end_headers(); self.wfile.write(b); return
        mode = open(rec).read().strip()
        if mode == "401" or self.path != "/api/fleet/self-status" or self.headers.get("X-Hub-Signature-256") != want or d.get("deployment") != "mini-1" or abs(d["ts"] - time.time()) > 300:
            self.send_response(401); self.end_headers(); return
        out = {"deployment": "mini-1", "record": {"present": True, "path": "Deployments/mini-1", "kind": "mac-host"}}
        if mode != "old-control":
            out["desired"] = json.loads(mode)
        if os.path.exists(rec + ".commands"):
            out["commands"] = json.load(open(rec + ".commands"))
        b = json.dumps(out).encode(); self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
    # ── a fake GitHub REST API for the harness sync: only the App token control minted opens it ──
    # the fake runner records its cwd and argv, then logs its model done — what the supervisor waits for
    FILES = {"runner.py": b"import json, os, sys\nopen(os.environ['BENCH_RUNNER_LOG'], 'a').write(json.dumps({'cwd': os.getcwd(), 'argv': sys.argv}) + '\\n')\n"
                          b"print(sys.argv[sys.argv.index('--models') + 1] + ' all tasks done')\n",
             "agent.py": b"pass\n", "push.py": b"pass\n",
             "solution_paths.py": b"import sys\nprint('solution paths ' + ' '.join(sys.argv[1:]))\n", "serving/serve-qwen.sh": b"#!/bin/zsh\n"}
    def blob(self, data): return hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()
    def do_GET(self):
        if self.headers.get("Authorization") != "Bearer ghs_FAKE_TOKEN_VALUE":
            self.send_response(401); self.end_headers(); return
        p = self.path.split("?")[0]; out = None
        if p.startswith("/repos/Systemorph/MeshWeaver.Plugins/compare/"):
            commit = p.rsplit("/", 1)[1].split("...")[0]
            out = {"status": "diverged" if commit.startswith("dead") else "ahead"}
        elif p.startswith("/repos/Systemorph/MeshWeaver.Plugins/contents/devtools/issue-replay"):
            sub = p[len("/repos/Systemorph/MeshWeaver.Plugins/contents/devtools/issue-replay"):].strip("/")
            names = sorted({k.split("/")[0] if not sub else k.split("/", 1)[1] for k in self.FILES if (k.startswith(sub + "/") if sub else True)})
            out = [{"name": n, "type": "file", "sha": self.blob(self.FILES[(sub + "/" + n) if sub else n])}
                   if ((sub + "/" + n) if sub else n) in self.FILES else {"name": n, "type": "dir", "sha": "0" * 40} for n in names]
        elif p.startswith("/repos/Systemorph/MeshWeaver.Plugins/git/blobs/"):
            sha = p.rsplit("/", 1)[1]
            for name, data in self.FILES.items():
                if self.blob(data) == sha:
                    # "$rec.tamper" makes the fake serve agent.py with bytes that are NOT its blob id
                    served = data + (b"# tampered\n" if name == "agent.py" and os.path.exists(rec + ".tamper") else b"")
                    out = {"sha": sha, "content": base64.b64encode(served).decode(), "encoding": "base64"}; break
        if out is None:
            self.send_response(404); self.end_headers(); return
        b = json.dumps(out).encode(); self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[2] + ".tmp", "w") as f: f.write(str(s.server_address[1]))
os.replace(sys.argv[2] + ".tmp", sys.argv[2])
s.serve_forever()
PY
printf 'old-control' > "$FS/record"
python3 "$FS/srv.py" "$FS/record" "$FS/port" 2>"$FS/srv.err" & FS_PID=$!
for _ in $(seq 1 150); do [ -s "$FS/port" ] && break; sleep 0.2; done
FS_PORT="$(cat "$FS/port" 2>/dev/null)"
printf 'config:\n  memex_portal:\n    Hosting__ReportTo: "http://127.0.0.1:%s"\n    Hosting__Deployment: "mini-1"\n' "$FS_PORT" > "$FS/home/.memex-local/backlease.yaml"
LINE="$FS/home/.memex-local/update-line.yaml"
# one pass; `colima_running` and `cmd_update` are stood in so a re-apply is RECORDED (with its flags and env), never run
steer() { env MEMEX_LOCAL_LIB=1 HOME="$FS/home" MEMEX_LOCAL_HOME="$FS/home/.memex-local" PATH="$STUBS:$PATH" \
  bash -c '. "$0"; colima_running() { return 0; }; cmd_update() { echo "UPDATE $* image=${MEMEX_AUTOUPDATE_IMAGE:-} in=${MEMEX_IN_AUTOUPDATE:-}" >> "'"$FS"'/updates"; [ -z "${FAKE_UPDATE_FAIL:-}" ]; }; kubectl() { echo "KUBECTL $*" >> "'"$FS"'/updates"; }; fleet_steer "$@"' "$CLI" "$@" 2>&1; }
record() { printf '%s' "$1" > "$FS/record"; }
if [ -z "$FS_PORT" ]; then bad "fleet steer: the fake control did not start" "$(tail -c 400 "$FS/srv.err")"; else
: > "$FS/updates"
OUT="$(steer yes)"; RC=$?
[ "$RC" = 3 ] && [ ! -f "$LINE" ] && [ ! -s "$FS/updates" ] && grep -q 'UNREAD — control answers no desired update line' <<<"$OUT" \
  && ok "a control whose image predates the desired block is UNREAD: nothing written, nothing re-applied (exit 3)" || bad "steer old control" "rc=$RC $OUT"
record '{"declared": true, "updatePolicy": "Continuous", "updatePattern": "4.*", "reason": null}'
OUT="$(steer yes)"; RC=$?
[ "$RC" = 0 ] && grep -q 'SelfUpdate__DefaultPolicy: "Continuous"' "$LINE" && grep -q 'SelfUpdate__DefaultPattern: "4.\*"' "$LINE" \
  && grep -q "changed this Mac's update line: none -> Continuous 4.\*" <<<"$OUT" \
  && [ "$(cat "$FS/updates")" = "UPDATE --skip-image image=0 in=" ] \
  && ok "REGRESSION: the record declares Continuous 4.* → the Mac renders both keys and re-applies the chart ONCE (update --skip-image, no image pull)" || bad "steer declare" "rc=$RC $OUT / $(cat "$FS/updates")"
# GNU first: GNU `stat -f` is the FILESYSTEM report and exits 0, so a BSD-first read never reaches `-c` on Linux
[ "$(stat -c '%a' "$LINE" 2>/dev/null || stat -f '%Lp' "$LINE")" = 600 ] && ok "the update-line layer is written 0600, like every other layer" || bad "steer mode" "$(ls -l "$LINE")"
: > "$FS/updates"; cp "$LINE" "$FS/line.before"
OUT="$(steer yes)"; RC=$?
[ "$RC" = 0 ] && [ ! -s "$FS/updates" ] && cmp -s "$LINE" "$FS/line.before" && grep -q 'in step with Deployments/mini-1' <<<"$OUT" \
  && ok "NEGATIVE CONTROL: an unchanged record re-applies NOTHING (the tick is a no-op; no restart every 15 min)" || bad "steer idempotent" "rc=$RC $OUT / $(cat "$FS/updates")"
record '{"declared": true, "updatePolicy": "Stable", "updatePattern": null, "reason": null}'
OUT="$(steer yes)"; RC=$?
[ "$RC" = 0 ] && grep -q 'SelfUpdate__DefaultPolicy: "Stable"' "$LINE" && ! grep -q 'SelfUpdate__DefaultPattern' "$LINE" && [ "$(wc -l < "$FS/updates" | tr -d ' ')" = 1 ] \
  && ok "a record CHANGE is followed: Stable with no pattern drops the pattern key and re-applies again" || bad "steer change" "rc=$RC $OUT"
: > "$FS/updates"; cp "$LINE" "$FS/line.before"
for bad_desired in '{"declared": true, "updatePolicy": "Continous", "updatePattern": "4.*"}' \
                   '{"declared": true, "updatePolicy": "Continuous", "updatePattern": "4.*\"\n    X: y"}' \
                   '401'; do
  record "$bad_desired"; OUT="$(steer yes)"; RC=$?
  [ "$RC" = 3 ] && cmp -s "$LINE" "$FS/line.before" && [ ! -s "$FS/updates" ] \
    && ok "fails closed — UNREAD, the rendered line untouched: $(printf '%s' "$bad_desired" | head -c 60)" || bad "steer fail closed $bad_desired" "rc=$RC $OUT"
done
record '{"declared": false, "updatePolicy": null, "updatePattern": null, "reason": "the record declares no updatePolicy"}'
OUT="$(steer yes)"; RC=$?
[ "$RC" = 0 ] && [ ! -f "$LINE" ] && [ -s "$FS/updates" ] && grep -q 'withdrawn: the record declares no updatePolicy' <<<"$OUT" \
  && ok "a record that STOPS declaring a line withdraws it (the layer is removed and the chart re-applied — the node is then the admin's)" || bad "steer withdraw" "rc=$RC $OUT"
: > "$FS/updates"
OUT="$(steer yes)"; RC=$?
[ "$RC" = 0 ] && [ ! -s "$FS/updates" ] && ok "…and withdrawing nothing re-applies nothing" || bad "steer withdraw idempotent" "rc=$RC $OUT"
record '{"declared": true, "updatePolicy": "Continuous", "updatePattern": "4.*", "reason": null}'
OUT="$(steer no)"; RC=$?
[ "$RC" = 0 ] && [ -f "$LINE" ] && [ ! -s "$FS/updates" ] && grep -q 'not re-applied (--no-apply)' <<<"$OUT" \
  && ok "--no-apply writes the line and leaves the re-apply to the next up/update (what a join does before its own update)" || bad "steer no-apply" "rc=$RC $OUT"
case "$OUT" in *s3cr3t*) bad "fleet steer printed the heartbeat key" "" ;; *) ok "fleet steer never prints the heartbeat key" ;; esac
# a Mac enrolled by `backlease enroll` before the one-command join keeps its key in the OVERLAY, not fleet.yaml
mv "$FS/home/.memex-local/fleet.yaml" "$FS/fleet.kept"
printf 'secrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "s3cr3t-heartbeat-key-value"\n' > "$FS/home/.memex-local/values.local.yaml"
rm -f "$LINE"; OUT="$(steer no)"; RC=$?
[ "$RC" = 0 ] && [ -f "$LINE" ] && ok "a back-lease-enrolled Mac (key in the overlay, no fleet.yaml) is steered too — moench's shape" || bad "steer overlay key" "rc=$RC $OUT"
mv "$FS/fleet.kept" "$FS/home/.memex-local/fleet.yaml"

# ── host commands (Hosting/BackLease §5.2): a governed Restart/Roll control hands this Mac, run once, reported signed ──
REPORTS="$FS/record.reports"; : > "$REPORTS"; : > "$FS/updates"
printf '[{"id":"restart-1","operation":"restart","imageTag":null,"action":"Ops/Actions/restart-studio"}]' > "$FS/record.commands"
OUT="$(steer yes)"; RC=$?
grep -q 'KUBECTL rollout restart deploy/memex-portal-deployment' "$FS/updates" && grep -q 'KUBECTL rollout status deploy/memex-portal-deployment' "$FS/updates" \
  && grep -q '"commandId":"restart-1"' "$REPORTS" && grep -q '"outcome":"Done"' "$REPORTS" && grep -q '"action":"Ops/Actions/restart-studio"' "$REPORTS" \
  && grep -q '"event":"host-action-result"' "$REPORTS" && grep -q 'report to control: HTTP 200' <<<"$OUT" \
  && ok "REGRESSION: a Restart control hands this Mac restarts its portal and reports Done, signed with its OWN key (the fake inbox verified it)" \
  || bad "host restart" "rc=$RC $OUT / $(cat "$FS/updates") / $(cat "$REPORTS")"
: > "$FS/updates"; : > "$REPORTS"
OUT="$(steer yes)"; RC=$?
! grep -q 'KUBECTL rollout restart' "$FS/updates" && grep -q '"commandId":"restart-1"' "$REPORTS" && grep -q 'already ran' <<<"$OUT" \
  && ok "NEGATIVE CONTROL: a command still listed (its report not landed yet) is NOT run again — only its outcome is reported again" \
  || bad "host command once" "rc=$RC $OUT / $(cat "$FS/updates")"
: > "$FS/updates"; : > "$REPORTS"
printf '[{"id":"roll-1","operation":"update","imageTag":"4.0.13600","action":"Ops/Actions/roll-studio"}]' > "$FS/record.commands"
OUT="$(steer yes)"
grep -q '^UPDATE --tag 4.0.13600 image=0' "$FS/updates" && grep -q '"commandId":"roll-1"' "$REPORTS" && grep -q '"outcome":"Done"' "$REPORTS" \
  && ok "a Roll control hands this Mac runs 'memex-local update --tag <the approved tag>' and reports Done" || bad "host roll" "$OUT / $(cat "$FS/updates")"
: > "$FS/updates"; : > "$REPORTS"
printf '[{"id":"roll-2","operation":"update","imageTag":"4.0.13601","action":"Ops/Actions/roll-studio-2"}]' > "$FS/record.commands"
OUT="$(FAKE_UPDATE_FAIL=1 steer yes)"
grep -q '"commandId":"roll-2"' "$REPORTS" && grep -q '"outcome":"Failed"' "$REPORTS" && grep -q 'update --tag 4.0.13601 FAILED' "$REPORTS" \
  && ok "a roll that fails on the Mac is REPORTED Failed with what failed, never silent" || bad "host roll fails" "$OUT / $(cat "$REPORTS")"
: > "$FS/updates"; : > "$REPORTS"
printf '[{"id":"x-1","operation":"wipe-disk","imageTag":null,"action":"Ops/Actions/x"},{"id":"roll-3","operation":"update","imageTag":"4.0; rm -rf /","action":"Ops/Actions/roll-3"},{"id":"bad id!","operation":"restart","action":"Ops/Actions/y"},{"id":"up-1","operation":"restart","action":"../../etc"}]' > "$FS/record.commands"
OUT="$(steer yes)"
[ ! -s "$FS/updates" ] && grep -q '"commandId":"x-1".*"outcome":"Failed".*unknown operation wipe-disk' "$REPORTS" \
  && grep -q '"commandId":"roll-3".*"outcome":"Failed".*no valid image tag' "$REPORTS" \
  && ! grep -q 'bad id' "$REPORTS" && ! grep -q 'etc' "$REPORTS" \
  && ok "fails closed: an unknown operation and a malformed tag run NOTHING and are reported Failed by name; a malformed id or a climbing path is dropped" \
  || bad "host fail closed" "$OUT / $(cat "$FS/updates") / $(cat "$REPORTS")"
case "$(cat "$REPORTS")" in *s3cr3t*) bad "a host report carried the heartbeat key" "" ;; *) ok "a host report never carries the heartbeat key (only its signature)" ;; esac
: > "$FS/updates"; : > "$REPORTS"
printf '[{"id":"restart-9","operation":"restart","action":"Ops/Actions/r9"}]' > "$FS/record.commands"
OUT="$(steer no)"
[ ! -s "$FS/updates" ] && [ ! -s "$REPORTS" ] && ok "--no-apply runs no command (a join's pre-update pass hands nothing to the machine)" || bad "host no-apply" "$OUT"

# ── bench operations (Hosting/BackLease §5.2a): harness-sync <commit> and bench <job>, fixed and validated ──
BH="$FS/home/bench"; mkdir -p "$BH/harness" "$BH/harness-v6" "$FS/stubs"
echo keep > "$BH/harness/sentinel"; echo keep > "$BH/harness-v6/sentinel"
printf '#!/bin/sh\n[ "$1" = list ] && printf "NAME ID SIZE\\nqwen3.8-mw-base:latest x 1\\n"; exit 0\n' > "$FS/stubs/ollama"; chmod +x "$FS/stubs/ollama"
C1=0123456789abcdef0123456789abcdef01234567; C2=89abcdef0123456789abcdef0123456789abcdef
bsteer() { MEMEX_BENCH_HOME="$BH" MEMEX_GITHUB_API="http://127.0.0.1:$FS_PORT" BENCH_PYTHON=python3 MEMEX_BENCH_FAKE_PROCS="$FS/procs" \
  BENCH_CAFFEINATE='' BENCH_JOB_POLL=1 BENCH_RUNNER_LOG="$FS/runner.log" PATH="$FS/stubs:$PATH" steer yes; }
sync_cmd() { printf '[{"id":"%s","operation":"harness-sync","commit":"%s","action":"Ops/Actions/%s"}]' "$1" "$2" "$1" > "$FS/record.commands"; }
: > "$REPORTS"; : > "$FS/procs"
sync_cmd sync-1 "$C1"; OUT="$(bsteer)"
[ "$(readlink "$BH/harness-current")" = "harness@${C1:0:12}" ] && [ -f "$BH/harness@${C1:0:12}/runner.py" ] && [ -f "$BH/harness@${C1:0:12}/serving/serve-qwen.sh" ] \
  && grep -q "\"commit\": \"$C1\"" "$BH/harness@${C1:0:12}/.memex-harness.json" \
  && grep -q '"commandId":"sync-1".*"outcome":"Done"' "$REPORTS" && grep -q 'sync-1' "$FS/record.tokens" \
  && ok "a harness sync installs devtools/issue-replay at the approved commit into harness@<sha12> (every file checked against its blob id) and points harness-current at it" \
  || bad "harness sync" "$OUT / $(cat "$REPORTS") / $(ls -la "$BH")"
[ "$(cat "$BH/harness/sentinel" "$BH/harness-v6/sentinel")" = "$(printf 'keep\nkeep')" ] && [ ! -L "$BH/harness" ] \
  && ok "the bench harness and harness-v6 directories are never touched (running experiments use them)" || bad "harness untouched" "$(ls -la "$BH")"
case "$OUT$(cat "$REPORTS")" in *ghs_FAKE*) bad "the App token leaked into the log or a report" "" ;; *) ok "the App token never reaches the log or a report" ;; esac
! grep -rq 'ghs_FAKE' "$BH" "$FS/home/.memex-local" 2>/dev/null && ok "…nor any file on the Mac" || bad "token on disk" "$(grep -rl ghs_FAKE "$BH" "$FS/home/.memex-local")"
# a runner working from the CURRENT harness defers the repoint — reported Deferred, NOT ledgered, asked again next tick
printf '4242\t%s\t/usr/bin/python3 runner.py --models m\n' "$BH/harness@${C1:0:12}" > "$FS/procs"; : > "$REPORTS"
sync_cmd sync-2 "$C2"; OUT="$(bsteer)"
[ "$(readlink "$BH/harness-current")" = "harness@${C1:0:12}" ] && grep -q '"commandId":"sync-2".*"outcome":"Deferred".*pid 4242' "$REPORTS" \
  && [ ! -f "$FS/home/.memex-local/host-commands/sync-2.outcome" ] && [ ! -d "$BH/harness@${C2:0:12}" ] \
  && ok "REGRESSION: a runner mid-task on the current harness DEFERS the sync — harness-current unchanged, nothing fetched, nothing ledgered" \
  || bad "harness defer" "$OUT / $(cat "$REPORTS")"
: > "$REPORTS"; OUT="$(bsteer)"
grep -q '"commandId":"sync-2".*"outcome":"Deferred"' "$REPORTS" && ! grep -q 'already ran' <<<"$OUT" \
  && ok "…and the next tick asks again (a deferral is re-evaluated, never replayed from the ledger)" || bad "harness defer again" "$OUT"
: > "$FS/procs"; : > "$REPORTS"; OUT="$(bsteer)"
[ "$(readlink "$BH/harness-current")" = "harness@${C2:0:12}" ] && grep -q '"commandId":"sync-2".*"outcome":"Done".*was harness@' "$REPORTS" \
  && [ -f "$BH/harness@${C1:0:12}/runner.py" ] \
  && ok "once the runner is gone the sync lands: harness-current repointed atomically, the old harness kept for whoever still holds it" || bad "harness after defer" "$OUT / $(cat "$REPORTS")"
: > "$REPORTS"; sync_cmd sync-3 "dead456789abcdef0123456789abcdef01234567"; OUT="$(bsteer)"
grep -q '"commandId":"sync-3".*"outcome":"Failed".*not on Systemorph/MeshWeaver.Plugins main' "$REPORTS" && [ ! -d "$BH/harness@dead456789ab" ] \
  && [ "$(readlink "$BH/harness-current")" = "harness@${C2:0:12}" ] \
  && ok "a commit that is not on main is refused (GitHub compare) — nothing installed, harness-current unchanged" || bad "harness off main" "$OUT / $(cat "$REPORTS")"
: > "$REPORTS"; touch "$FS/record.tamper"; sync_cmd sync-4 "bad0456789abcdef0123456789abcdef01234567"; OUT="$(bsteer)"; rm -f "$FS/record.tamper"
grep -q '"commandId":"sync-4".*"outcome":"Failed".*does not match its blob id' "$REPORTS" && ! ls -d "$BH"/harness@bad0* >/dev/null 2>&1 \
  && ok "a file whose bytes are not its blob id fails the sync — nothing installed, the partial download removed" || bad "harness tamper" "$OUT / $(cat "$REPORTS") / $(ls "$BH")"
: > "$REPORTS"; printf '[{"id":"sync-5","operation":"harness-sync","commit":"main","action":"Ops/Actions/s5"}]' > "$FS/record.commands"; OUT="$(bsteer)"
grep -q '"commandId":"sync-5".*"outcome":"Failed".*no valid commit' "$REPORTS" && ! grep -q 'sync-5' "$FS/record.tokens" \
  && ok "a commit that is no 40-hex id runs nothing (no token is even asked for) and is reported Failed by name" || bad "harness bad commit" "$OUT / $(cat "$REPORTS")"
# bench jobs: the DECLARATION control validated, re-validated here, rendered without a shell
JOB='{"name":"gen-r2","kind":"gen","deployment":"mini-1","models":["qwen3.8-mw-base"],"root":"~/bench/gen","tasks":null,"only":"all","args":{"max-steps":"120","wall":"7200"},"push":false,"afterModel":null,"afterRoot":null}'
bench_cmd() { printf '[{"id":"%s","operation":"bench","benchVerb":"%s","benchJob":%s,"action":"Ops/Actions/%s"}]' "$1" "$2" "$3" "$1" > "$FS/record.commands"; }
: > "$REPORTS"; : > "$FS/runner.log"; bench_cmd bench-1 start "$JOB"; OUT="$(bsteer)"
for _ in $(seq 1 50); do grep -q 'gen-r2 finished' "$BH/jobs/gen-r2.log" 2>/dev/null && break; sleep 0.2; done
grep -q '"commandId":"bench-1".*"outcome":"Done".*gen-r2 started' "$REPORTS" && grep -q 'gen-r2 finished' "$BH/jobs/gen-r2.log" \
  && python3 -c 'import json,sys; r=json.loads(open(sys.argv[1]).readline()); a=r["argv"]; import os
assert os.path.realpath(r["cwd"]) == os.path.realpath(sys.argv[2]), r["cwd"]
assert a[a.index("--models")+1] == "qwen3.8-mw-base" and "--no-push" in a and a[a.index("--")+1:] == ["--max-steps","120","--wall","7200"], a
assert a[a.index("--root")+1] == os.path.join(sys.argv[3], "gen"), a' "$FS/runner.log" "$BH/harness@${C2:0:12}" "$BH" \
  && ok "a bench START runs the declared job under its supervisor from the harness-current it resolved once: the model, the root, --no-push for gen, only the allow-listed args" \
  || bad "bench start" "$OUT / $(cat "$REPORTS") / $(cat "$BH/jobs/gen-r2.log" 2>/dev/null) / $(cat "$FS/runner.log")"
: > "$REPORTS"; bench_cmd bench-2 status "$JOB"; OUT="$(bsteer)"
grep -q '"commandId":"bench-2".*"outcome":"Done".*gen-r2: not running; last log line: .*gen-r2 finished' "$REPORTS" \
  && ok "a bench STATUS says whether the job runs and its last log line — and changes nothing" || bad "bench status" "$(cat "$REPORTS")"
: > "$REPORTS"; bench_cmd bench-3 stop "$JOB"; OUT="$(bsteer)"
[ -f "$BH/jobs/gen-r2.stop" ] && grep -q '"commandId":"bench-3".*"outcome":"Done".*stop file written' "$REPORTS" \
  && ok "a bench STOP writes the job's stop file (the runner drains after its current task)" || bad "bench stop" "$(cat "$REPORTS")"
: > "$REPORTS"; : > "$FS/runner.log"
bench_cmd bench-4 start '{"name":"evil","kind":"gen","deployment":"mini-1","models":["m"],"root":"~/bench/gen","args":{"repo":"~/code"}}'; OUT="$(bsteer)"
grep -q '"commandId":"bench-4".*"outcome":"Failed".*not on the allow-list' "$REPORTS" && [ ! -s "$FS/runner.log" ] && [ ! -f "$BH/jobs/evil.json" ] \
  && ok "fails closed: an argument outside the allow-list runs NOTHING and is reported Failed by name" || bad "bench allow-list" "$(cat "$REPORTS")"
: > "$REPORTS"; bench_cmd bench-5 start '{"name":"gen-x","kind":"gen","deployment":"mini-1","models":["m"],"root":"~/bench/../code"}'; OUT="$(bsteer)"
grep -q '"commandId":"bench-5".*"outcome":"Failed".*root' "$REPORTS" && ok "…and so does a root outside ~/bench" || bad "bench root" "$(cat "$REPORTS")"
: > "$REPORTS"; : > "$FS/runner.log"; bench_cmd bench-7 start "${JOB/\"deployment\":\"mini-1\"/\"deployment\":\"mini-2\"}"; OUT="$(bsteer)"
grep -q '"commandId":"bench-7".*"outcome":"Failed".*not this Mac' "$REPORTS" && [ ! -s "$FS/runner.log" ] \
  && ok "a declaration naming ANOTHER Mac runs nothing here — the job is bound to its machine on the Mac too" || bad "bench other mac" "$(cat "$REPORTS")"
# the supervisor's backoff wait is SLICED: a stop arriving mid-wait is honoured within seconds, never after the full wait
BHPY="$(dirname "$CLI")/../share/bench-host.py"
python3 -c 'import importlib.util, sys, time
s = importlib.util.spec_from_file_location("bh", sys.argv[1]); m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
t = time.time(); m.nap(1800, lambda: time.time() - t > 0.3); assert time.time() - t < 6, time.time() - t
t = time.time(); m.nap(0.2, lambda: False); assert 0.15 < time.time() - t < 2' "$BHPY" \
  && ok "a backoff of up to 30 min wakes within seconds once the stop file (or the finished log) appears" || bad "bench backoff sliced" ""
: > "$REPORTS"; bench_cmd bench-6 start '{"name":"paths","kind":"solution-paths","deployment":"mini-1","root":"~/bench/gen"}'; OUT="$(bsteer)"
grep -q '"commandId":"bench-6".*"outcome":"Done".*solution paths .*--flush' "$REPORTS" \
  && ok "a solution-paths job runs solution_paths.py --root <root> --all, then --flush, to the end" || bad "bench solution paths" "$(cat "$REPORTS")"
case "$(cat "$REPORTS")" in *s3cr3t*) bad "a bench report carried the heartbeat key" "" ;; *) ok "no bench report carries the heartbeat key" ;; esac
rm -f "$FS/record.commands"
fi
kill "$FS_PID" 2>/dev/null; wait "$FS_PID" 2>/dev/null
# the wiring: the layer comes AFTER the overlay (the record wins on a fleet Mac), every autoupdate tick runs a pass BEFORE the
# brew throttle (so a record change is not held for 6 h), inside the agent (no re-arm), and the join steers once it has a beat
HD="$(fn_body helm_deploy)"
[ "$(grep -n -- '-f "$OVERLAY"' <<<"$HD" | cut -d: -f1)" -lt "$(grep -n 'steer_args\[@\]' <<<"$HD" | cut -d: -f1)" ] \
  && ok "helm_deploy layers the update line AFTER the overlay" || bad "steer layer order" ""
A="$(sed -n '/^cmd_autoupdate() {/,/^}/p' "$CLI")"
[ "$(grep -n 'fleet_steer yes' <<<"$A" | cut -d: -f1)" -lt "$(grep -n 'AUTOUPDATE_CHECKED" -mmin' <<<"$A" | cut -d: -f1)" ] \
  && grep -q 'export MEMEX_IN_AUTOUPDATE=1; fleet_steer yes' <<<"$A" \
  && ok "every autoupdate tick steers, before the 6-hour brew throttle, inside the agent" || bad "tick steers" ""
grep -q 'fleet_steer yes ||' <<<"$(sed -n '/^cmd_fleet() {/,/^}/p' "$CLI")" && ok "fleet join steers once the first heartbeat landed (a new enrolment follows its record from first boot)" || bad "join steers" ""
grep -q 'MEMEX_AUTOUPDATE_IMAGE=0 cmd_update --skip-image' <<<"$(fn_body fleet_steer)" && ok "the steer re-apply pulls no image (the portal's own self-updater moves it, on the declared line)" || bad "steer skip image" ""
rm -rf "$FS"

echo "── fleet set-control: a joined Mac moves to a new control URL, every stored copy, no re-join ──"
SC="$(mktemp -d)"; mkdir -p "$SC/stubs" "$SC/home/.memex-local/enrol/buildhost" "$SC/home/Library/LaunchAgents"
# launchctl records its calls; colima answers "not running" unless SC_COLIMA=up (the apply is exercised with cmd_update stubbed)
printf '#!/bin/bash\necho "$*" >> "%s/launchctl.calls"\nexit 0\n' "$SC" > "$SC/stubs/launchctl"
printf '#!/bin/bash\n[ "${SC_COLIMA:-}" = up ]\n' > "$SC/stubs/colima"
chmod +x "$SC/stubs/launchctl" "$SC/stubs/colima"
SCH="$SC/home/.memex-local"
sc_seed() {
  printf 'config:\n  memex_portal:\n    Hosting__Deployment: "studio-2"\n    Hosting__ControlInbox__Url: "https://control.example.test/api/hooks/Hosting/PlatformBuilds"\nsecrets:\n  memex_portal:\n    Hosting__ModuleReportSecret: "m-secret-value"\n    Hosting__ControlInbox__Secret: "c-secret-value"\n' > "$SCH/fleet.yaml"
  printf 'config:\n  memex_portal:\n    Hosting__Deployment: "studio-2"\n    Hosting__ReportTo: "https://control.example.test"\n    Hosting__BackLease__Enabled: "true"\n    Hosting__BackLease__Accept__Jobs__From: "control.example.test"\n' > "$SCH/backlease.yaml"
  chmod 600 "$SCH/fleet.yaml" "$SCH/backlease.yaml"
  printf 'https://control.example.test/api/builds' > "$SCH/enrol/buildhost/api"
  printf 'w-token' > "$SCH/enrol/buildhost/worker"
  python3 -c 'import plistlib,sys; plistlib.dump({"Label": "com.memex.local.buildhost-follow.build", "ProgramArguments": ["/usr/bin/python3", "/x/follow-set.py", "--once", "--profile", "build", "--follow", "latest", "--api", "https://control.example.test/api/builds", "--chart", "/x/helm"], "StartInterval": 300}, open(sys.argv[1], "wb"))' \
    "$SC/home/Library/LaunchAgents/com.memex.local.buildhost-follow.build.plist"
  rm -f "$SCH/set-control.pending" "$SC/launchctl.calls"
}
sc() { env PATH="$SC/stubs:$STUBS:$PATH" HOME="$SC/home" MEMEX_LOCAL_HOME="$SCH" "$@"; }
sc_seed
cp "$SCH/fleet.yaml" "$SC/fleet.before"; cp "$SCH/backlease.yaml" "$SC/backlease.before"
OUT="$(sc "$CLI" fleet set-control https://control.net.example.test --no-apply 2>&1)"; RC=$?
api_of() { python3 -c 'import plistlib,sys; a=plistlib.load(open(sys.argv[1],"rb"))["ProgramArguments"]; print(a[a.index("--api")+1])' "$SC/home/Library/LaunchAgents/com.memex.local.buildhost-follow.build.plist"; }
[ "$RC" = 0 ] \
  && grep -qx '    Hosting__ControlInbox__Url: "https://control.net.example.test/api/hooks/Hosting/PlatformBuilds"' "$SCH/fleet.yaml" \
  && grep -qx '    Hosting__ReportTo: "https://control.net.example.test"' "$SCH/backlease.yaml" \
  && [ "$(cat "$SCH/enrol/buildhost/api")" = https://control.net.example.test/api/builds ] \
  && [ "$(api_of)" = https://control.net.example.test/api/builds ] \
  && ok "set-control rewrites every stored copy, each keeping its path (fleet inbox, back-lease ReportTo, kept build api, follow agent --api)" \
  || bad "set-control rewrites" "rc=$RC $OUT / $(cat "$SCH/fleet.yaml" "$SCH/backlease.yaml" "$SCH/enrol/buildhost/api") / $(api_of)"
[ "$(diff "$SC/fleet.before" "$SCH/fleet.yaml" | grep -c '^[<>]')" = 2 ] && [ "$(diff "$SC/backlease.before" "$SCH/backlease.yaml" | grep -c '^[<>]')" = 2 ] \
  && grep -q 'Hosting__ModuleReportSecret: "m-secret-value"' "$SCH/fleet.yaml" && grep -q 'Hosting__ControlInbox__Secret: "c-secret-value"' "$SCH/fleet.yaml" \
  && grep -q 'Accept__Jobs__From: "control.example.test"' "$SCH/backlease.yaml" && [ "$(cat "$SCH/enrol/buildhost/worker")" = w-token ] \
  && ok "…and nothing else: one line per layer changed, both secrets, the opt-in and the kept tokens untouched" || bad "set-control touched more" "$(diff "$SC/fleet.before" "$SCH/fleet.yaml"; diff "$SC/backlease.before" "$SCH/backlease.yaml")"
[ "$(ls -l "$SCH/fleet.yaml" | cut -c1-10)" = "-rw-------" ] && [ "$(ls -l "$SCH/backlease.yaml" | cut -c1-10)" = "-rw-------" ] \
  && ok "…both layers stay 0600" || bad "layer modes" "$(ls -l "$SCH")"
grep -q 'bootout' "$SC/launchctl.calls" 2>/dev/null && grep -q 'bootstrap' "$SC/launchctl.calls" && ok "…the follow agent is reloaded (bootout, bootstrap)" || bad "agent reload" "$(cat "$SC/launchctl.calls" 2>/dev/null)"
case "$OUT" in *"Hosting__ControlInbox__Url https://control.example.test/api/hooks/Hosting/PlatformBuilds -> https://control.net.example.test/api/hooks/Hosting/PlatformBuilds"*"not applied (--no-apply)"*) ok "…it prints what it changed, and --no-apply says it did not apply" ;; *) bad "set-control output" "$OUT" ;; esac
case "$OUT" in *secret-value*|*w-token*) bad "set-control prints no secret" "$OUT" ;; *) ok "…and prints no secret" ;; esac
[ "$(cat "$SCH/set-control.pending" 2>/dev/null)" = https://control.net.example.test ] && ok "…an apply not done yet is recorded (set-control.pending)" || bad "pending marker" "$(ls "$SCH")"
# the apply: `update --skip-image` (as fleet steer), the pending marker cleared only once it succeeded
OUT="$(SC_COLIMA=up sc env MEMEX_LOCAL_LIB=1 bash -c '. "$1"; cmd_update() { echo "UPDATE $*"; }; fleet_set_control https://control.net.example.test yes' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"apply did not finish — applying now"*"UPDATE --skip-image"*"applied"*) [ ! -e "$SCH/set-control.pending" ] && ok "a second run with the apply pending applies it (update --skip-image) and clears the marker" || bad "pending cleared" "$(ls "$SCH")" ;; *) bad "pending apply" "rc=$RC $OUT" ;; esac
: > "$SC/launchctl.calls"; cp "$SCH/fleet.yaml" "$SC/fleet.after"
OUT="$(SC_COLIMA=up sc env MEMEX_LOCAL_LIB=1 bash -c '. "$1"; cmd_update() { echo "UPDATE $*"; }; fleet_set_control https://control.net.example.test yes' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*"already points at https://control.net.example.test — nothing changed"*) case "$OUT" in *UPDATE*) bad "an idempotent run re-applies nothing" "$OUT" ;; *) cmp -s "$SC/fleet.after" "$SCH/fleet.yaml" && [ ! -s "$SC/launchctl.calls" ] && ok "idempotent: a second run says so and changes, reloads and applies nothing" || bad "idempotent run changed" "$(cat "$SC/launchctl.calls")" ;; esac ;; *) bad "idempotent run" "rc=$RC $OUT" ;; esac
# a failed apply keeps the marker (the next run — or the device bootstrap — applies again)
sc_seed
OUT="$(SC_COLIMA=up sc env MEMEX_LOCAL_LIB=1 bash -c '. "$1"; cmd_update() { return 1; }; fleet_set_control https://control.net.example.test yes' _ "$CLI" 2>&1)"; RC=$?
[ "$RC" = 1 ] && [ -f "$SCH/set-control.pending" ] && ok "a failed re-apply fails the command and keeps the pending marker" || bad "failed apply" "rc=$RC $OUT"
# refusals: http://, a path, upper case, not joined
sc_seed; cp "$SCH/fleet.yaml" "$SC/fleet.before"
for u in http://control.net.example.test https://control.net.example.test/api https://Control.Net.example.test 'https://control.net.example.test?x=1' https://user@control.net.example.test https://control.net.example.test:; do
  OUT="$(sc "$CLI" fleet set-control "$u" --no-apply 2>&1)"; RC=$?
  if [ "$RC" != 0 ] && cmp -s "$SC/fleet.before" "$SCH/fleet.yaml" && [ ! -e "$SCH/set-control.pending" ]; then ok "set-control refuses '$u' and changes nothing"; else bad "set-control refuses '$u'" "rc=$RC $OUT"; fi
done
OUT="$(sc "$CLI" fleet set-control http://control.net.example.test 2>&1)"; case "$OUT" in *"must be https://"*) ok "…naming the rule (https)" ;; *) bad "https rule named" "$OUT" ;; esac
OUT="$(sc "$CLI" fleet set-control https://control.net.example.test/api 2>&1)"; case "$OUT" in *"ORIGIN only"*) ok "…naming the rule (origin only, paths are kept)" ;; *) bad "origin rule named" "$OUT" ;; esac
rm -f "$SCH/fleet.yaml"
OUT="$(sc "$CLI" fleet set-control https://control.net.example.test --no-apply 2>&1)"; RC=$?
case "$RC:$OUT" in 0:*) bad "set-control on an unjoined Mac is refused" "exited 0: $OUT" ;; *"has not joined the fleet"*) grep -q 'control.example.test"$' "$SCH/backlease.yaml" && ok "set-control on a Mac that has not joined is REFUSED, touching nothing (not even the back-lease layer)" || bad "unjoined touched backlease" "$(cat "$SCH/backlease.yaml")" ;; *) bad "unjoined refusal" "rc=$RC $OUT" ;; esac
# a failing follow agent step leaves the fleet layer (the origin the bootstrap compares) on the OLD origin, so it is retried
sc_seed; printf 'not a plist' > "$SC/home/Library/LaunchAgents/com.memex.local.buildhost-follow.build.plist"
OUT="$(sc "$CLI" fleet set-control https://control.net.example.test --no-apply 2>&1)"; RC=$?
[ "$RC" = 1 ] && grep -q 'Url: "https://control.example.test/' "$SCH/fleet.yaml" && ok "a follow-agent step that fails keeps the fleet layer on the old origin (retried) and fails the command" || bad "agent failure ordering" "rc=$RC $OUT / $(cat "$SCH/fleet.yaml")"
# …and with a step failed the half-moved layers are NOT applied: no update, the pending marker kept, no success line (review on #443)
sc_seed; printf 'not a plist' > "$SC/home/Library/LaunchAgents/com.memex.local.buildhost-follow.build.plist"
OUT="$(SC_COLIMA=up sc env MEMEX_LOCAL_LIB=1 bash -c '. "$1"; cmd_update() { echo "UPDATE $*"; }; fleet_set_control https://control.net.example.test yes' _ "$CLI" 2>&1)"; RC=$?
case "$RC:$OUT" in 1:*UPDATE*|1:*"applied — the portal"*) bad "a half-moved Mac is not applied" "$OUT" ;; 1:*"not applied — the move is unfinished"*) [ -f "$SCH/set-control.pending" ] && ok "a failed step: the half-moved layers are not applied, the pending marker stays, exit 1" || bad "marker kept on failed step" "$(ls "$SCH")" ;; *) bad "failed step apply" "rc=$RC $OUT" ;; esac
rm -rf "$SC"

echo "── tailnet DNS: a private-network name resolves inside the portal VM (CoreDNS forwards it to MagicDNS) ──"
TD="$(mktemp -d)"; mkdir -p "$TD/stubs" "$TD/home/.memex-local"
TDH="$TD/home/.memex-local"
# dig answers from $TD/dns ("<host> <ip>" lines) and records the resolver it was asked
cat > "$TD/stubs/dig" <<STUB
#!/bin/bash
srv=""; host=""
for a in "\$@"; do case "\$a" in @*) srv="\${a#@}" ;; +*|A) ;; *) host="\$a" ;; esac; done
echo "\$srv \$host" >> "$TD/dig.calls"
awk -v h="\$host" '\$1 == h { print \$2 }' "$TD/dns" 2>/dev/null
exit 0
STUB
# kubectl keeps the ConfigMap value in $TD/cm (absent = no key) and records every call
cat > "$TD/stubs/kubectl" <<STUB
#!/bin/bash
echo "\$*" >> "$TD/kubectl.calls"
case " \$* " in
  *" get configmap "*) [ -f "$TD/cm" ] && cat "$TD/cm"; exit 0 ;;
  *" create configmap "*) for a in "\$@"; do case "\$a" in --from-file=*) cp "\${a#*=memex-tailnet.server=}" "$TD/cm.pending" ;; esac; done; echo "kind: ConfigMap"; exit 0 ;;
  *" apply -f - "*) cat >/dev/null; mv -f "$TD/cm.pending" "$TD/cm"; exit 0 ;;
  *" patch configmap "*) rm -f "$TD/cm"; exit 0 ;;
  *" exec "*) [ "\${TD_RESOLVES:-}" = 1 ]; exit \$? ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TD/stubs/dig" "$TD/stubs/kubectl"
td() { env PATH="$TD/stubs:$STUBS:$PATH" HOME="$TD/home" MEMEX_LOCAL_HOME="$TDH" MEMEX_LOCAL_LIB=1 "$@"; }
td_seed() {
  printf 'config:\n  memex_portal:\n    Hosting__ControlInbox__Url: "https://control.net.example.test/api/hooks/Hosting/PlatformBuilds"\n' > "$TDH/fleet.yaml"
  printf 'config:\n  memex_portal:\n    Hosting__ReportTo: "https://control.net.example.test"\n' > "$TDH/backlease.yaml"
  printf 'control.net.example.test 100.70.1.2\ncontrol.example.test 20.1.2.3\n' > "$TD/dns"
  rm -f "$TD/cm" "$TD/kubectl.calls" "$TD/dig.calls"
}
# the range
R=""; for ip in 100.64.0.1 100.127.255.254 100.100.100.100; do td bash -c '. "$1"; is_tailnet_ip "$2"' _ "$CLI" "$ip" || R="$R $ip"; done
for ip in 100.63.255.255 100.128.0.1 10.0.0.1 1.2.3.4 100. 100 100.64 100.64.5 100.64.1.2.3 .100.64.1 100.64..1 abc ''; do td bash -c '. "$1"; is_tailnet_ip "$2"' _ "$CLI" "$ip" && R="$R !$ip"; done
[ -z "$R" ] && ok "is_tailnet_ip: 100.64.0.0/10 only (both edges), nothing else" || bad "is_tailnet_ip" "$R"
# which names: only the one MagicDNS answers with a tailnet address, asked of MagicDNS itself
td_seed
OUT="$(td bash -c '. "$1"; tailnet_dns_names' _ "$CLI" 2>&1)"
[ "$OUT" = control.net.example.test ] && grep -qx '100.100.100.100 control.net.example.test' "$TD/dig.calls" \
  && ok "the private control name (fleet inbox + back-lease, deduplicated) is forwarded; asked of 100.100.100.100" || bad "names" "$OUT / $(cat "$TD/dig.calls" 2>/dev/null)"
printf 'config:\n  memex_portal:\n    Hosting__ControlInbox__Url: "https://control.example.test/api/hooks/Hosting/PlatformBuilds"\n' > "$TDH/fleet.yaml"
printf 'config:\n  memex_portal:\n    Hosting__ReportTo: "https://control.example.test"\n' > "$TDH/backlease.yaml"
OUT="$(td bash -c '. "$1"; tailnet_dns_names' _ "$CLI" 2>&1)"
[ -z "$OUT" ] && ok "a public name (MagicDNS answers a public address) is never forwarded" || bad "public name" "$OUT"
OUT="$(td env MEMEX_TAILNET_DNS_ZONES='tailnet.example.test Bad_Zone' bash -c '. "$1"; tailnet_dns_names' _ "$CLI" 2>/dev/null)"
[ "$OUT" = tailnet.example.test ] && ok "a declared zone is forwarded; an invalid one is ignored" || bad "declared zones" "$OUT"
td_seed; printf 'https://bad_host.net.example.test\n' > "$TDH/set-control.pending"; printf 'bad_host.net.example.test 100.70.9.9\n' >> "$TD/dns"
OUT="$(td bash -c '. "$1"; tailnet_dns_names' _ "$CLI" 2>/dev/null)"
[ "$OUT" = control.net.example.test ] && ok "a private host that is not a valid DNS name is never written into CoreDNS's config" || bad "invalid discovered host" "$OUT"
rm -f "$TDH/set-control.pending"
td_seed
OUT="$(td env MEMEX_TAILNET_DNS_ZONES=none bash -c '. "$1"; tailnet_dns_names' _ "$CLI" 2>&1)"
[ -z "$OUT" ] && ok "MEMEX_TAILNET_DNS_ZONES=none turns the forward off" || bad "none" "$OUT"
# MagicDNS answering nothing (tailscaled down) proves nothing: no forward
printf '' > "$TD/dns"
OUT="$(td bash -c '. "$1"; tailnet_dns_names; echo "rc=$?"' _ "$CLI" 2>&1)"
[ "$OUT" = "rc=0" ] && ok "MagicDNS answering nothing: no name, and no abort under set -e" || bad "no answer" "$OUT"
# apply: writes the server block, restarts CoreDNS; a second apply changes nothing; a move back removes it
td_seed
OUT="$(td bash -c '. "$1"; tailnet_dns_apply; echo "rc=$?"' _ "$CLI" 2>&1)"
grep -qx 'control.net.example.test:53 {' "$TD/cm" && grep -qx '    forward . 100.100.100.100' "$TD/cm" && grep -q 'rollout restart deploy/coredns' "$TD/kubectl.calls" \
  && grep -q -- '-n kube-system create configmap coredns-custom' "$TD/kubectl.calls" && case "$OUT" in *"rc=0"*) true ;; *) false ;; esac \
  && ok "apply: kube-system/coredns-custom carries a server block forwarding the private name to MagicDNS, and CoreDNS restarts" || bad "apply" "$OUT / $(cat "$TD/cm" 2>/dev/null) / $(cat "$TD/kubectl.calls")"
: > "$TD/kubectl.calls"
OUT="$(td bash -c '. "$1"; tailnet_dns_apply' _ "$CLI" 2>&1)"
! grep -q 'rollout\|create\|patch' "$TD/kubectl.calls" && case "$OUT" in *unchanged*) true ;; *) false ;; esac \
  && ok "a second apply is idempotent: no write, no CoreDNS restart" || bad "idempotent" "$OUT / $(cat "$TD/kubectl.calls")"
printf 'control.net.example.test 20.1.2.3\n' > "$TD/dns"; : > "$TD/kubectl.calls"
OUT="$(td bash -c '. "$1"; tailnet_dns_apply' _ "$CLI" 2>&1)"
[ ! -f "$TD/cm" ] && grep -q 'patch configmap coredns-custom --type=json' "$TD/kubectl.calls" && grep -q 'rollout restart deploy/coredns' "$TD/kubectl.calls" \
  && ok "a Mac whose names are public again: our key is removed (a json patch of that key only) and CoreDNS restarts" || bad "removal" "$OUT / $(cat "$TD/kubectl.calls")"
# a cluster that refuses the write is a warning, never an abort of the deploy that follows
td_seed
OUT="$(env PATH="$TD/stubs:$STUBS:$PATH" HOME="$TD/home" MEMEX_LOCAL_HOME="$TDH" MEMEX_LOCAL_LIB=1 bash -c '. "$1"; kubectl() { case " $* " in *" get "*) return 0 ;; esac; return 1; }; tailnet_dns_apply; echo "rc=$?"' _ "$CLI" 2>&1)"
case "$OUT" in *"could not write kube-system/coredns-custom"*"rc=0"*) ok "a refused write warns and lets the deploy continue" ;; *) bad "refused write" "$OUT" ;; esac
# doctor: declared + resolving is green; not declared is red with the remedy
td_seed
OUT="$(td bash -c '. "$1"; tailnet_dns_report' _ "$CLI" 2>&1)"
case "$OUT" in *"NOT told to resolve it"*"remedy: memex-local update --skip-image"*) ok "doctor: a private name with no forward is red, naming the remedy" ;; *) bad "doctor red" "$OUT" ;; esac
td bash -c '. "$1"; tailnet_dns_apply' _ "$CLI" >/dev/null 2>&1
OUT="$(td env TD_RESOLVES=1 bash -c '. "$1"; tailnet_dns_report' _ "$CLI" 2>&1)"
case "$OUT" in *"the portal resolves control.net.example.test"*) ok "doctor: declared and resolved from inside the portal pod is green" ;; *) bad "doctor green" "$OUT" ;; esac
OUT="$(td bash -c '. "$1"; tailnet_dns_report' _ "$CLI" 2>&1)"
case "$OUT" in *"declared but the portal does not resolve it"*) ok "doctor: declared but unresolved in the pod is red (the route to MagicDNS is the next suspect)" ;; *) bad "doctor unresolved" "$OUT" ;; esac
# wiring: up and update (and so set-control, which applies with update --skip-image) declare it BEFORE the deploy
for fn in cmd_up cmd_update; do
  B="$(fn_body "$fn")"
  a="$(grep -n 'tailnet_dns_apply' <<<"$B" | head -1 | cut -d: -f1)"; h="$(grep -n '^  helm_deploy' <<<"$B" | head -1 | cut -d: -f1)"
  [ -n "$a" ] && [ -n "$h" ] && [ "$a" -lt "$h" ] && ok "$fn declares the tailnet forward before helm_deploy" || bad "$fn wiring" "apply=$a deploy=$h"
done
grep -q 'tailnet_dns_report' <<<"$(fn_body cmd_doctor)" && ok "memex-local doctor reports the tailnet forward" || bad "doctor wiring" ""
rm -rf "$TD"

echo "── a file MODE is read GNU-first everywhere: stat -c%a || stat -f%Lp (MeshWeaver.Deploy#656, #657) ──"
# GNU `stat -f` is FILESYSTEM status: `stat -f '%Lp' F` prints it for F and fails on the operand '%Lp', and the `||`
# fallback's '600' lands BEHIND that text — the mode compare reads garbage on Linux. BSD stat refuses `-c`, so the
# GNU-first order is right on both. The pattern is assembled so this check never matches itself.
bsd_first="stat -f[ ]*['\"]?%Lp['\"]?[^|]*[|][|][ ]*stat -c"
hits="$(grep -rnE "$bsd_first" "$HERE/../.." --include='*.sh' --include='memex-local' --include='*.bash' 2>/dev/null || true)"
[ -z "$hits" ] && ok "no shipped script or test reads a file mode BSD-first" || bad "BSD-first stat mode read" "$hits"

echo
printf 'passed %d, failed %d\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
