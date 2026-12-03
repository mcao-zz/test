#!/bin/bash
# mgmt-nic.sh — move the LPAR's main (management) IP between NICs, safely.
#
# Why this exists: the suites reload the driver under test with rmmod, which
# unloads EVERY netdev of that driver. If the default route sits on one of them,
# the reload drops your own ssh session (and any jump host). Which driver that
# is changes with the work:
#
#   testing ibmveth (net0/env*, trunk adapters)  -> keep mgmt on the ibmvnic
#   testing ibmvnic (env3, SR-IOV vNIC)          -> keep mgmt on ibmveth/net0
#
# Both directions are the same operation, so this script takes a target iface
# and does not care which driver either side is.
#
#   ./mgmt-nic.sh status                 # mgmt iface, IP, gateway, driver
#   ./mgmt-nic.sh verify <iface>         # L2 probe only, changes nothing
#   ./mgmt-nic.sh move <iface> [opts]    # move the main IP there
#   ./mgmt-nic.sh rollback               # undo the last move
#
# move options:
#   -y, --yes             do not ask for confirmation
#   -n, --dry-run         print the changes, execute nothing
#   --old-ip <cidr|none>  what the old NIC keeps (default: none — no IPv4)
#   --metric <n>          route metric on the new NIC (default 100)
#
# GATED ON A REAL L2 PROBE. A target NIC must answer ARP for the current
# gateway, otherwise moving the IP there strands the LPAR with no network and
# no ssh — exactly the trap a vNIC port with a different VLAN/PVID sets.
# Check the VIOS side first (the vNIC port's PVID must be the mgmt VLAN).
# MGMT_SKIP_L2_CHECK=1 overrides the gate (HMC/serial console only).
#
# Persistent via NetworkManager when the NIC has an NM connection, else
# runtime-only via ip(8) with a warning (lost on reboot).
set -uo pipefail

LAB_DIR=$(cd "$(dirname "$0")" && pwd)
STATE=/var/tmp/mgmt-nic.state
me=$0

say() { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

need_root() { [[ $(id -u) -eq 0 ]] || die "run as root (nmcli system connections)"; }

mgmt_iface() { ip route show default 2>/dev/null | awk '$1=="default"{print $5; exit}'; }
iface_driver() { basename "$(readlink -f "/sys/class/net/$1/device/driver" 2>/dev/null)" 2>/dev/null; }
iface_ipv4() { ip -4 -o addr show dev "$1" 2>/dev/null | awk '{print $4}' | head -1; }
mgmt_gw() { ip route show default 2>/dev/null | awk '$1=="default"{print $3; exit}'; }

# Print a command for preview, keeping empty args visible (nmcli uses "" to
# clear a value; a bare double space reads like a typo).
show_cmd() {
	local a out=""
	for a in "$@"; do
		[[ -z "$a" ]] && a='""'
		out+="${out:+ }$a"
	done
	say "  $out"
}

# NM connection name bound to an interface, if any.
nm_conn_for() {
	local want=$1 n d
	while IFS=: read -r n d; do
		[[ "$d" = "$want" && -n "$n" ]] && { printf '%s\n' "$n"; return 0; }
	done < <(nmcli -t -f NAME,DEVICE connection show 2>/dev/null)
	# Not active: look at the profile's interface-name binding.
	while IFS= read -r n; do
		[[ "$(nmcli -g connection.interface-name connection show "$n" 2>/dev/null)" = "$want" ]] || continue
		printf '%s\n' "$n"
		return 0
	done < <(nmcli -t -f NAME connection show 2>/dev/null)
	return 1
}

status() {
	local mg ip gw drv conn
	mg=$(mgmt_iface)
	if [[ -z "$mg" ]]; then
		say "no default route: this LPAR is unreachable — set mgmt up from the console"
		return 1
	fi
	ip=$(iface_ipv4 "$mg")
	gw=$(mgmt_gw)
	drv=$(iface_driver "$mg")
	conn=$(nm_conn_for "$mg" 2>/dev/null)
	say "mgmt iface : $mg  (driver ${drv:-unknown}${conn:+, NM connection '$conn'})"
	say "mgmt IPv4  : ${ip:-none}"
	say "gateway    : ${gw:-none}"
	say "dns        : $(awk '/^nameserver/{printf "%s ", $2}' /etc/resolv.conf 2>/dev/null)"
	say ""
	say "driver under test / reload safety:"
	local d
	for d in ibmveth ibmvnic; do
		if [[ "$drv" = "$d" ]]; then
			say "  $d: mgmt IS on $d — reloading $d would drop this LPAR"
		else
			say "  $d: safe to reload (mgmt is on ${drv:-unknown})"
		fi
	done
	say ""
	say "interfaces (${mg} is mgmt):"
	ip -br -4 addr show 2>/dev/null | sed 's/^/  /'
}

# Is <iface> on the mgmt L2? Send ARP for the current gateway out of <iface>.
# A reply means the gateway's segment is reachable from that NIC's VLAN.
verify_l2() {
	local iface=${1:-} gw
	[[ -n "$iface" ]] || die "usage: $me verify <iface>"
	[[ -d "/sys/class/net/$iface" ]] || die "no such interface: $iface"
	gw=$(mgmt_gw)
	[[ -n "$gw" ]] || die "no default gateway to probe (no default route)"
	command -v arping >/dev/null || die "arping not installed (iputils) — needed for the L2 probe"

	if ! ip -o link show "$iface" | grep -q '[<,]UP[,>]'; then
		warn "$iface is down; bringing it up for the probe"
		ip link set "$iface" up
		sleep 2
	fi

	say "L2 probe: arping $gw out of $iface (driver $(iface_driver "$iface" || echo '?'))"
	# No 'arping | grep -q': pipefail + grep's early exit would SIGPIPE arping
	# and the pipeline status would look like a failed probe.
	arping -I "$iface" -c 3 -w 3 "$gw" >/tmp/mgmt-nic-arping.txt 2>&1 || true
	sed 's/^/  /' /tmp/mgmt-nic-arping.txt
	if grep -q "reply" /tmp/mgmt-nic-arping.txt; then
		say "OK: $gw answered out of $iface — $iface is on the mgmt L2"
		return 0
	fi
	say "FAIL: $gw did not answer out of $iface"
	say "      -> $iface is NOT on the mgmt VLAN: moving the main IP there would"
	say "         strand this LPAR (no default route, no ssh)."
	say "      -> For a vNIC (ibmvnic) port, fix the port's PVID/VLAN on the VIOS"
	say "         side, then re-run: $me verify $iface"
	return 1
}

save_state() {
	{
		printf 'OLD_IFACE=%q\n' "$1"
		printf 'OLD_ADDR=%q\n' "$2"
		printf 'OLD_GW=%q\n' "$3"
		printf 'OLD_CONN=%q\n' "$4"
		printf 'NEW_IFACE=%q\n' "$5"
		printf 'NEW_CONN=%q\n' "$6"
		printf 'NEW_CONN_CREATED=%q\n' "$7"
		printf 'WHEN=%q\n' "$(date -Is)"
	} > "$STATE"
	say "rollback state saved: $STATE  (undo with: $me rollback)"
}

rollback() {
	[[ -f "$STATE" ]] || die "no saved state ($STATE) — nothing to roll back"
	# shellcheck disable=SC1090
	. "$STATE"
	need_root
	say "rolling back: $NEW_IFACE -> $OLD_IFACE ($OLD_ADDR)"
	if [[ "${NEW_CONN_CREATED:-0}" = 1 && -n "${NEW_CONN:-}" ]]; then
		nmcli connection down "$NEW_CONN" >/dev/null 2>&1
		nmcli connection delete "$NEW_CONN" >/dev/null 2>&1
		say "  deleted NM connection '$NEW_CONN'"
	elif [[ -n "${NEW_CONN:-}" ]]; then
		nmcli connection modify "$NEW_CONN" ipv4.gateway "" ipv4.route-metric 200 >/dev/null 2>&1
		say "  demoted NM connection '$NEW_CONN' (no gateway, metric 200)"
	fi
	if [[ -n "${OLD_CONN:-}" ]]; then
		nmcli connection modify "$OLD_CONN" \
			ipv4.addresses "$OLD_ADDR" ipv4.gateway "$OLD_GW" ipv4.route-metric 100 >/dev/null 2>&1
		nmcli connection up "$OLD_CONN" >/dev/null 2>&1
		say "  restored '$OLD_CONN' on $OLD_IFACE with $OLD_ADDR"
	else
		ip addr add "$OLD_ADDR" dev "$OLD_IFACE" 2>/dev/null
		ip route replace default via "$OLD_GW" dev "$OLD_IFACE" 2>/dev/null
		say "  restored $OLD_IFACE with $OLD_ADDR via ip(8) (runtime only)"
	fi
	sleep 2
	ip route show default | sed 's/^/  /'
}

move() {
	local target=${1:-} shift_n=1
	shift || true
	local yes=0 dry=0 old_ip="none" metric=100
	while [[ $# -gt 0 ]]; do
		case $1 in
			-y|--yes) yes=1 ;;
			-n|--dry-run) dry=1 ;;
			--old-ip) old_ip=$2; shift ;;
			--metric) metric=$2; shift ;;
			*) die "unknown option: $1" ;;
		esac
		shift
	done
	[[ -n "$target" ]] || die "usage: $me move <iface> [-y] [-n] [--old-ip cidr|none] [--metric n]"
	[[ -d "/sys/class/net/$target" ]] || die "no such interface: $target"

	local old addr gw drv_new
	old=$(mgmt_iface)
	[[ -n "$old" ]] || die "no default route now — fix this from the console first"
	[[ "$old" = "$target" ]] && { say "$target already carries the main IP — nothing to do"; return 0; }

	addr=$(iface_ipv4 "$old")
	gw=$(mgmt_gw)
	[[ -n "$addr" && -n "$gw" ]] || die "cannot read the current mgmt IP/gateway ($old: addr='$addr' gw='$gw')"
	drv_new=$(iface_driver "$target")

	say "move main IP $addr (gw $gw) : $old -> $target (driver ${drv_new:-?})"
	if [[ "${MGMT_SKIP_L2_CHECK:-0}" = 1 ]]; then
		warn "MGMT_SKIP_L2_CHECK=1: skipping the L2 probe — console access required"
	elif ! verify_l2 "$target"; then
		die "refusing to move: $target is not on the mgmt L2 (see above)"
	fi

	local old_conn new_conn new_created=0
	old_conn=$(nm_conn_for "$old" 2>/dev/null || true)
	if new_conn=$(nm_conn_for "$target" 2>/dev/null); then :; else
		new_conn=$target; new_created=1
	fi

	local -a new_cmds old_cmds
	if [[ $new_created = 1 ]]; then
		new_cmds=(nmcli connection add type ethernet con-name "$new_conn" ifname "$target"
			ipv4.method manual ipv4.addresses "$addr" ipv4.gateway "$gw"
			ipv4.route-metric "$metric" connection.autoconnect yes)
	else
		new_cmds=(nmcli connection modify "$new_conn"
			ipv4.method manual ipv4.addresses "$addr" ipv4.gateway "$gw"
			ipv4.route-metric "$metric" connection.autoconnect yes)
	fi
	if [[ -n "$old_conn" ]]; then
		old_cmds=(nmcli connection modify "$old_conn" ipv4.gateway "" ipv4.route-metric 200)
		[[ "$old_ip" = none ]] && old_cmds+=(ipv4.addresses "") || old_cmds+=(ipv4.addresses "$old_ip")
	else
		warn "$old has no NM connection: demoting it at runtime only (not reboot-safe)"
		old_cmds=(ip addr flush dev "$old")
	fi

	say ""
	say "will run:"
	show_cmd "${new_cmds[@]}"
	show_cmd "${old_cmds[@]}"
	say "  nmcli connection up $new_conn"
	[[ -n "$old_conn" ]] && say "  nmcli connection up $old_conn"
	if [[ $dry = 1 ]]; then say ""; say "(dry run: nothing executed)"; return 0; fi
	if [[ $yes = 0 ]]; then
		say ""
		read -r -p "Proceed? The session on $old may drop. [y/N] " a
		[[ "$a" = y || "$a" = Y ]] || { say "aborted"; return 1; }
	fi

	save_state "$old" "$addr" "$gw" "$old_conn" "$target" "$new_conn" "$new_created"

	"${new_cmds[@]}" >/dev/null || { warn "creating/configuring $new_conn failed"; rollback; return 1; }
	"${old_cmds[@]}" >/dev/null || warn "could not demote $old ($old_conn)"
	nmcli connection up "$new_conn" >/dev/null 2>&1 || { warn "bringing $new_conn up failed"; rollback; return 1; }
	[[ -n "$old_conn" ]] && nmcli connection up "$old_conn" >/dev/null 2>&1
	sleep 2

	local now new_addr now_gw
	now=$(mgmt_iface)
	new_addr=$(iface_ipv4 "$target")
	now_gw=$(mgmt_gw)
	if [[ "$now" != "$target" || "$new_addr" != "$addr" ]]; then
		warn "post-check failed: default dev='${now:-none}' ${target}=${new_addr:-none} (wanted $target/$addr)"
		rollback
		return 1
	fi
	if ! ping -c 3 -W 2 -I "$target" "$gw" >/dev/null 2>&1; then
		warn "post-check: gateway $gw not reachable out of $target"
		rollback
		return 1
	fi
	say ""
	say "OK: main IP moved to $target"
	say "    addr=$new_addr gw=$now_gw dns=$(awk '/^nameserver/{printf "%s ", $2}' /etc/resolv.conf)"
	say "    $target driver=${drv_new:-?} -> reloading that driver now drops mgmt;"
	say "    reloading the OLD driver ($(iface_driver "$old")) is safe."
	say "    undo with: $me rollback"
}

case ${1:-} in
	status|"") status ;;
	verify) shift; verify_l2 "${1:-}" ;;
	move) shift; move "$@" ;;
	rollback) rollback ;;
	-h|--help|help) sed -n '2,40p' "$me" ;;
	*) die "unknown command: $1 (try --help)" ;;
esac
