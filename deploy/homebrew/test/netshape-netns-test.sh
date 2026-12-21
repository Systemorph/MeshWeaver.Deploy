#!/bin/bash
# The in-VM network shaper (deploy/homebrew/share/vm-netshape.sh --render) against REAL Linux devices, in network
# namespaces: a "VM" namespace with an IPv4 uplink (eth0) and a SEPARATE IPv6 uplink (col0), the shape a Colima VM
# with the extra col0 interface has (MeshWeaver.Deploy#655: IPv6 left through col0, uncapped and unmarked).
#
# Asserts: both uplinks are redirected into ONE ifb per direction (a total cap, not one per device); internet-bound
# IPv4 AND IPv6 land in the capped class 1:20 and are DSCP-marked; on-link traffic lands in the exempt class 1:10;
# `stop` removes every trace. Needs root, iproute2, iptables, ip6tables and the ifb module (the Linux CI runner).
set -u
[ "$(id -u)" = 0 ] || { echo "netshape-netns-test: needs root (run with sudo)" >&2; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"
NS="$HERE/../share/vm-netshape.sh"
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ✗ $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; }

modprobe ifb numifbs=0 2>/dev/null || { echo "netshape-netns-test: the ifb module cannot be loaded — no reading" >&2; exit 1; }

VM=mwns-vm; N4=mwns-net4; N6=mwns-net6
cleanup_ns() { ip netns del "$VM" 2>/dev/null; ip netns del "$N4" 2>/dev/null; ip netns del "$N6" 2>/dev/null; return 0; }
cleanup_ns; WORK="$(mktemp -d)"; trap 'cleanup_ns; rm -rf "$WORK"' EXIT
in_vm() { ip netns exec "$VM" "$@"; }

ip netns add "$VM"; ip netns add "$N4"; ip netns add "$N6"
# IPv4 uplink: VM eth0 192.168.5.2/24 → gateway 192.168.5.1; an "internet" address 198.51.100.1 behind it
ip link add eth0 netns "$VM" type veth peer name wan4 netns "$N4"
in_vm ip addr add 192.168.5.2/24 dev eth0; in_vm ip link set eth0 up; in_vm ip link set lo up
ip netns exec "$N4" ip addr add 192.168.5.1/24 dev wan4; ip netns exec "$N4" ip link set wan4 up
ip netns exec "$N4" ip link set lo up; ip netns exec "$N4" ip addr add 198.51.100.1/32 dev lo
in_vm ip route add default via 192.168.5.1 dev eth0
# IPv6 uplink on a DIFFERENT device: VM col0 fd00:6::2/64 → gateway fd00:6::1; an "internet" address 2001:db8::1
ip link add col0 netns "$VM" type veth peer name wan6 netns "$N6"
in_vm ip -6 addr add fd00:6::2/64 dev col0 nodad; in_vm ip link set col0 up
ip netns exec "$N6" ip -6 addr add fd00:6::1/64 dev wan6 nodad; ip netns exec "$N6" ip link set wan6 up
ip netns exec "$N6" ip link set lo up; ip netns exec "$N6" ip -6 addr add 2001:db8::1/128 dev lo nodad
in_vm ip -6 route add default via fd00:6::1 dev col0

MEMEX_LOCAL_HOME="$WORK" MEMEX_NET_UP_KBIT=8000 MEMEX_NET_DOWN_KBIT=16000 bash "$NS" --render > "$WORK/mw-netshape"
echo "── apply ──"
OUT="$(in_vm sh "$WORK/mw-netshape" apply 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "apply exits 0 on a VM with separate IPv4 and IPv6 uplinks" || bad "apply rc=$RC" "$OUT"

for d in eth0 col0; do
  F="$(in_vm tc filter show dev "$d" egress 2>&1)"
  case "$F" in *"Egress Redirect to device ifb-mw-up"*) ok "$d's egress goes to the one upload ifb" ;; *) bad "$d egress not redirected" "$F" ;; esac
  F="$(in_vm tc filter show dev "$d" ingress 2>&1)"
  case "$F" in *"Egress Redirect to device ifb-mw"*) ok "$d's ingress goes to the one download ifb" ;; *) bad "$d ingress not redirected" "$F" ;; esac
done
C="$(in_vm tc class show dev ifb-mw-up 2>&1)"
case "$C" in *"class htb 1:20"*"rate 8Mbit"*) ok "the upload cap (8000 kbit/s) is one HTB class on ifb-mw-up" ;; *) bad "upload class" "$C" ;; esac
C="$(in_vm tc class show dev ifb-mw 2>&1)"
case "$C" in *"class htb 1:20"*"rate 16Mbit"*) ok "the download cap (16000 kbit/s) is one HTB class on ifb-mw" ;; *) bad "download class" "$C" ;; esac

# bytes sent by HTB class $2 on device $1
sent() { in_vm tc -s class show dev "$1" | awk -v c="class htb $2 " 'index($0, c) == 1 { f = 1; next } f && /Sent/ { print $2; exit }'; }
pk6() { in_vm ip6tables -t mangle -L MW-NETSHAPE -v -x -n | awk '/DSCP/ && /col0/ { print $1; exit }'; }
pk4() { in_vm iptables -t mangle -L MW-NETSHAPE -v -x -n | awk '/DSCP/ && /eth0/ { print $1; exit }'; }
u20="$(sent ifb-mw-up 1:20)"; d20="$(sent ifb-mw 1:20)"; u10="$(sent ifb-mw-up 1:10)"; m6="$(pk6)"; m4="$(pk4)"
in_vm ping -6 -c 3 -i 0.2 -W 2 2001:db8::1 >/dev/null 2>&1 && ok "IPv6 to the internet still flows through the shaper" || bad "IPv6 ping through the shaper failed" ""
U20="$(sent ifb-mw-up 1:20)"; D20="$(sent ifb-mw 1:20)"; M6="$(pk6)"
[ "${U20:-0}" -gt "${u20:-0}" ] && ok "internet-bound IPv6 (via col0) is in the CAPPED upload class" || bad "IPv6 upload not in 1:20" "before=$u20 after=$U20"
[ "${D20:-0}" -gt "${d20:-0}" ] && ok "IPv6 replies from the internet are in the CAPPED download class" || bad "IPv6 download not in 1:20" "before=$d20 after=$D20"
[ "${M6:-0}" -gt "${m6:-0}" ] && ok "internet-bound IPv6 is DSCP-marked (ip6tables)" || bad "IPv6 not marked" "before=$m6 after=$M6 $(in_vm ip6tables -t mangle -S MW-NETSHAPE 2>&1)"
u20="$(sent ifb-mw-up 1:20)"
in_vm ping -c 3 -i 0.2 -W 2 198.51.100.1 >/dev/null 2>&1 && ok "IPv4 to the internet still flows through the shaper" || bad "IPv4 ping through the shaper failed" ""
U20="$(sent ifb-mw-up 1:20)"; M4="$(pk4)"
[ "${U20:-0}" -gt "${u20:-0}" ] && ok "internet-bound IPv4 shares the SAME capped class (one total cap)" || bad "IPv4 upload not in 1:20" "before=$u20 after=$U20"
[ "${M4:-0}" -gt "${m4:-0}" ] && ok "internet-bound IPv4 is DSCP-marked (iptables)" || bad "IPv4 not marked" "before=$m4 after=$M4"
u20="$(sent ifb-mw-up 1:20)"
in_vm ping -c 3 -i 0.2 -W 2 192.168.5.1 >/dev/null 2>&1; in_vm ping -6 -c 3 -i 0.2 -W 2 fd00:6::1 >/dev/null 2>&1
U10="$(sent ifb-mw-up 1:10)"; U20b="$(sent ifb-mw-up 1:20)"
{ [ "${U10:-0}" -gt "${u10:-0}" ] && [ "${U20b:-0}" = "${u20:-0}" ]; } \
  && ok "traffic to the Mac's on-link subnets (IPv4 and IPv6) is exempt from the cap" || bad "on-link traffic not exempt" "1:10 $u10→$U10, 1:20 $u20→$U20b"

echo "── stop ──"
OUT="$(in_vm sh "$WORK/mw-netshape" stop 2>&1)" || bad "stop failed" "$OUT"
L="$(in_vm ip -o link show 2>&1)"; Q="$(in_vm tc qdisc show 2>&1)"
{ ! printf '%s' "$L" | grep -q 'ifb-mw' && ! printf '%s' "$Q" | grep -qE 'clsact|htb'; } \
  && ok "stop removes both ifbs and every qdisc it added" || bad "stop left shaping behind" "$L
$Q"
{ ! in_vm iptables -t mangle -S MW-NETSHAPE >/dev/null 2>&1 && ! in_vm ip6tables -t mangle -S MW-NETSHAPE >/dev/null 2>&1; } \
  && ok "stop removes the IPv4 and IPv6 marking chains" || bad "stop left a marking chain" ""
OUT="$(in_vm sh "$WORK/mw-netshape" apply 2>&1)" && OUT2="$(in_vm sh "$WORK/mw-netshape" apply 2>&1)" \
  && ok "apply is repeatable (a second apply replaces the first)" || bad "re-apply failed" "$OUT $OUT2"

echo "netshape-netns-test: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
