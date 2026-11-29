#!/bin/bash
# memex-local LAUNCHD DOMAIN — ONE place that decides where a memex-local LaunchAgent is loaded.
#
# 🖥️ WHY (control triage, 2026-11-29). Every memex-local agent (the port-forward com.memex.local, .backlease, .instances,
# .cert, .relay, .ollama, .buildhost-idle, .buildhost-follow.<profile>) was loaded with `launchctl bootstrap gui/<uid>`.
# That domain exists only while the person is logged in at the CONSOLE (Aqua). A fleet Mac that boots with nobody at
# the console and is reached over SSH answers `launchctl print gui/<uid>` with "125: Domain does not support specified
# action": `memex-local up` stopped at "Installing durable launchd port-forward" with "Bootstrap failed: 125", the
# autoupdate tick's `update --skip-image` failed the same way, and every agent stayed down. Bootstrapping the SAME
# plist into user/<uid> fails too ("5: Input/output error"), because a LaunchAgent defaults to the Aqua session type.
# What works (proven by hand on a headless Mac Studio): a COPY of the plist with LimitLoadToSessionType=Background,
# bootstrapped into user/<uid>.
#
# So:
#   • a console session (gui/<uid> answers)  → the plist in ~/Library/LaunchAgents is bootstrapped into gui/<uid>, as
#                                               before; a Background copy from an earlier headless load is booted out
#                                               and removed (one copy of each agent)
#   • no console session                     → a Background copy at $MEMEX_LAUNCHD_BG_DIR/<label>.plist
#                                               (~/.memex-local/launchd-bg) is bootstrapped into user/<uid>. When launchd
#                                               refuses that to a non-root caller (a `sudo -u` session without its own
#                                               security session), `sudo -n` is tried; failing that, the copy stays
#                                               written and the fleet bootstrap (root, hourly —
#                                               deploy/macos/intune/fleet-bootstrap.sh `reload_background_agents`)
#                                               loads it. That hourly pass is also what brings the Background agents
#                                               back after a reboot with nobody logged in: nothing else loads
#                                               ~/.memex-local/launchd-bg at boot.
# The ~/Library/LaunchAgents plist stays the source of truth (every caller writes it and tests for it); the Background
# copy is derived from it on every load.
#
# Usage: sourced by memex-local (`. share/launchd-agent.sh`), or as a command for the Python helpers:
#   launchd-agent.sh load <plist>      load (idempotent: the job is booted out of both domains first)
#   launchd-agent.sh unload <plist>    boot the job out of both domains and remove its Background copy
#   launchd-agent.sh domain <label>    print gui/<uid> or user/<uid> — the domain the job is loaded in; exit 1 if none
# Bash 3.2 clean; no root needed.

MEMEX_LAUNCHD_BG_DIR="${MEMEX_LAUNCHD_BG_DIR:-${MEMEX_LOCAL_HOME:-$HOME/.memex-local}/launchd-bg}"

la_uid() { id -u; }
# A console (Aqua) session for this user? Only then does gui/<uid> exist.
la_gui_session() { launchctl print "gui/$(la_uid)" >/dev/null 2>&1; }
la_label() { basename "$1" .plist; }
la_bg_copy() { printf '%s/%s.plist' "$MEMEX_LAUNCHD_BG_DIR" "$(la_label "$1")"; }

# The domain the job <label> is loaded in now (gui/<uid> or user/<uid>), or exit 1.
la_domain_of() {
  local uid; uid="$(la_uid)"
  if launchctl print "gui/$uid/$1" >/dev/null 2>&1; then printf 'gui/%s' "$uid"; return 0; fi
  if launchctl print "user/$uid/$1" >/dev/null 2>&1; then printf 'user/%s' "$uid"; return 0; fi
  return 1
}
la_loaded() { la_domain_of "$1" >/dev/null; }
# "loaded (gui/501)" / "loaded (user/501, Background — no console session)" — for status lines.
la_where() {
  local d; d="$(la_domain_of "$1")" || return 1
  case "$d" in user/*) printf '%s, Background session — no console login' "$d" ;; *) printf '%s' "$d" ;; esac
}

# Write the Background copy of <plist>: the same job, LimitLoadToSessionType=Background.
la_write_bg_copy() {
  local src="$1" copy; copy="$(la_bg_copy "$src")"
  mkdir -p "$MEMEX_LAUNCHD_BG_DIR" || return 1
  python3 -I - "$src" "$copy" <<'PY'
import os, plistlib, sys
src, dst = sys.argv[1], sys.argv[2]
with open(src, "rb") as fh:
    doc = plistlib.load(fh)
doc["LimitLoadToSessionType"] = "Background"
with open(dst + ".tmp", "wb") as fh:
    plistlib.dump(doc, fh)
os.replace(dst + ".tmp", dst)
PY
}

# Boot the job out of BOTH domains and remove its Background copy. Never fails.
la_unload() {
  local label uid; label="$(la_label "$1")"; uid="$(la_uid)"
  launchctl bootout "gui/$uid/$label" >/dev/null 2>&1 || true
  launchctl bootout "user/$uid/$label" >/dev/null 2>&1 || true
  rm -f "$(la_bg_copy "$1")"
}

# Load <plist> into the domain this session has. 0 = loaded; non-zero = not loaded, with one line on stderr naming why
# and what loads it. LA_LAST_DOMAIN names the domain used.
LA_LAST_DOMAIN=""
la_load() {
  local src="$1" uid copy out rc
  uid="$(la_uid)"
  la_unload "$src"
  if la_gui_session; then
    LA_LAST_DOMAIN="gui/$uid"
    launchctl bootstrap "gui/$uid" "$src"
    return
  fi
  LA_LAST_DOMAIN="user/$uid"
  la_write_bg_copy "$src" || { echo "launchd: could not write the Background copy of $src under $MEMEX_LAUNCHD_BG_DIR" >&2; return 1; }
  copy="$(la_bg_copy "$src")"
  out="$(launchctl bootstrap "user/$uid" "$copy" 2>&1)"; rc=$?
  if [ "$rc" != 0 ] && [ "$uid" != 0 ] && sudo -n true >/dev/null 2>&1; then
    out="$(sudo -n launchctl bootstrap "user/$uid" "$copy" 2>&1)"; rc=$?
  fi
  if [ "$rc" != 0 ]; then
    echo "launchd: no console session, and launchctl bootstrap user/$uid $copy exited $rc${out:+ ($out)} — the copy stays written; the fleet bootstrap (root, hourly) loads it, or by hand: sudo launchctl bootstrap user/$uid $copy" >&2
    return "$rc"
  fi
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    load)   [ -n "${2:-}" ] || { echo "usage: launchd-agent.sh load <plist>" >&2; exit 2; }; la_load "$2"; rc=$?; [ "$rc" = 0 ] && echo "$LA_LAST_DOMAIN"; exit "$rc" ;;
    unload) [ -n "${2:-}" ] || { echo "usage: launchd-agent.sh unload <plist>" >&2; exit 2; }; la_unload "$2" ;;
    domain) [ -n "${2:-}" ] || { echo "usage: launchd-agent.sh domain <label>" >&2; exit 2; }; la_domain_of "$2" && echo ;;
    *) echo "usage: launchd-agent.sh {load <plist>|unload <plist>|domain <label>}" >&2; exit 2 ;;
  esac
fi
