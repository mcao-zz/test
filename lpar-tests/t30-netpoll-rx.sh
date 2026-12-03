#!/bin/bash
# T30 — netpoll TX path while RX queues are resized / replenished
#
# Covers 8d9ecac ("ibmveth: fix netpoll races with RX replenish"): ibmveth_poll()
# also runs from netpoll context (netconsole), where it must not race with the
# RX replenish path or touch IRQ state that is being resized underneath it.
#
#   sudo IFACE=env9 PEER=192.168.100.2 ./t30-netpoll-rx.sh
#
# netconsole is the only way to drive the driver's netpoll path from userspace.
# It must already be active (boot cmdline) or loadable as a module; a built-in
# netconsole without CONFIG_NETCONSOLE_DYNAMIC cannot be configured at runtime
# and the test SKIPs with the cmdline to add.
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

: "${T30_SECS:=20}"
: "${T30_PING_BURST:=200}"

need_root
need_peer
save_dmesg_mark

np_active() {
	local p=/sys/module/netconsole/parameters/netconsole
	[[ -r $p && -n "$(tr -d ' \n' <"$p")" ]] && return 0
	# A boot-cmdline netconsole leaves the param empty on some kernels.
	dmesg 2>/dev/null | grep -q 'netconsole: network logging started'
}
# modinfo -n prints "<path>" for a module and "name: netconsole (builtin)" here.
np_is_builtin() { modinfo -n netconsole 2>/dev/null | grep -q builtin; }

np_cleanup() {
	[[ "${T30_LOADED:-0}" = 1 ]] && rmmod netconsole 2>/dev/null || true
	return 0
}
trap 'np_cleanup; restore_state' EXIT

log "=== T30 netpoll + RX resize on $IFACE ==="

iface_up
ping_ok
src_ip=$(save_iface_ipv4)
src_ip=${src_ip%%/*}
# NB: with a "dev" filter ip neigh omits the dev column, so parse lladdr.
peer_mac=$(ip neigh show "$PEER" dev "$IFACE" 2>/dev/null | \
	awk '{ for (i = 1; i < NF; i++) if ($i == "lladdr") { print $(i+1); exit } }')
[[ -n "$src_ip" ]] || die "no IPv4 address on $IFACE"
[[ -n "$peer_mac" ]] || die "no neighbour entry for $PEER on $IFACE (ping -I $IFACE $PEER first)"

if np_active; then
	log "netconsole already active (boot cmdline), reusing it"
elif np_is_builtin; then
	# Built-in without CONFIG_NETCONSOLE_DYNAMIC: params cannot be set now.
	log "SKIP T30: netconsole is built-in and not dynamic, so the netpoll path"
	log "  cannot be enabled at runtime on this kernel."
	log "  Add to the kernel cmdline, reboot, then re-run (it will be reused):"
	log "    netconsole=$src_ip@$src_ip/$IFACE,$PEER:$peer_mac"
	exit 0
elif modinfo netconsole >/dev/null 2>&1; then
	log "loading netconsole -> $PEER ($peer_mac) via $IFACE ($src_ip)"
	modprobe netconsole "netconsole=$src_ip@$src_ip/$IFACE,$PEER:$peer_mac" \
		|| die "modprobe netconsole failed"
	T30_LOADED=1
	sleep 1
	np_active || die "netconsole loaded but not active (check dmesg)"
else
	log "SKIP T30: no netconsole support in this kernel (CONFIG_NETCONSOLE)"
	exit 0
fi

ok "netpoll path armed via netconsole"

# Resize RX up/down while netpoll is live. Each step also puts inbound traffic
# through the poll path, which is where the replenish race would show up.
snap_core_errors >/dev/null 2>&1 || true
for n in "$(max_rx)" 1 "$(max_rx)" 2 "$(max_rx)"; do
	ethtool_rx "$n" || die "-L rx $n failed under netpoll"
	assert_rx_geometry "$n"
	# -f requires root; loss is not a failure here (netconsole shares the path)
	ping -f -c "$T30_PING_BURST" -i 0.01 -W 1 "$PEER" >/dev/null 2>&1 || \
		warn "ping flood lost packets at rx=$n (netpoll contention)"
	check_no_oops
	check_no_lockup
	log "ok: rx=$n under netpoll"
done

check_core_error_deltas "netpoll-resize" || die "error counters moved during netpoll resize"
ping_ok || die "traffic path broken after netpoll resize cycling"

if [[ "${T30_LOADED:-0}" = 1 ]]; then
	np_cleanup
	T30_LOADED=0
	sleep 1
	ping_ok || die "traffic path broken after netconsole unload"
fi

ok "T30 PASS (netpoll active across RX resize 1..$(max_rx))"
