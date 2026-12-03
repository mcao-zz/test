#!/bin/bash
# T32 — open-fail unwind, and ifdown racing an RX -L reopen (reset path)
#
# Covers:
#   af0524b  h_free the logical LAN when open fails after register
#   84bec0b  unwind TX LTB + multicast filter on open failure
#   fd052c6  release buffer-pool kobjects when probe fails
#   1412235  disable the reset work before unregister in remove
#   60838e9  do not reopen a device that was set down before reset ran
#   95811c8  do not close twice after a failed reopen
#
# Two parts:
#   A. close/reset race (always): ifdown issued while an RX -L reopen runs.
#   B. open-fail injection (needs debugfs failslab + stack filter).
#      Skipped when the kernel lacks CONFIG_FAULT_INJECTION; this is the same
#      limitation t28 has. Probe-fail (kobject release) additionally needs a
#      module reload, which is unsafe when the mgmt interface is ibmveth.
#
#   sudo IFACE=env9 PEER=192.168.100.2 ./t32-open-fail-reset.sh
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

: "${T32_ROUNDS:=5}"
: "${T32_PROB:=60}"
: "${T32_FAIL_TIMES:=200}"
: "${T32_RESET_RX:=4}"

need_root
need_peer
save_dmesg_mark
iface_up
ping_ok

FS=/sys/kernel/debug/failslab
fail_on() { # $1=probability
	[[ -w $FS/probability ]] || return 1
	echo 32 >"$FS/stacktrace-depth" 2>/dev/null || true
	echo "$T32_PROB" >"$FS/interval" 2>/dev/null || true
	echo "$1" >"$FS/probability"
	echo "$T32_FAIL_TIMES" >"$FS/times"
	return 0
}
fail_off() {
	[[ -w $FS/probability ]] && echo 0 >"$FS/probability" 2>/dev/null || true
	return 0
}
cleanup() { fail_off; }
trap 'cleanup; restore_state' EXIT

base_rx=$(current_rx)
log "=== T32 open-fail / reset race on $IFACE (rx baseline $base_rx) ==="

# ---------------------------------------------------------------- part A ----
# Known finding on 7.4.0-rc4 (s2-v2 tip): ~2/10 of these races leave the
# device UP with the requested queue count and IRQ count, but RX dead. A clean
# down/up recovers it, so the driver does not self-heal from this ordering.
log "--- A. ifdown racing an RX -L reopen ($T32_ROUNDS rounds) ---"
race_fail=0
for i in $(seq 1 "$T32_ROUNDS"); do
	rx=$(( (i % 2) ? T32_RESET_RX : base_rx ))
	ethtool -L "$IFACE" rx "$rx" >/dev/null 2>&1 &
	lpid=$!
	iface_down
	wait "$lpid" 2>/dev/null || true
	iface_up

	alive=0
	for _ in $(seq 1 10); do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && { alive=1; break; }
		sleep 1
	done

	if [[ "$alive" = 1 ]]; then
		log "  round $i ok (rx=$(current_rx) irqs=$(count_iface_irqs))"
	else
		race_fail=$((race_fail + 1))
		warn "round $i: link up but RX dead (rx=$(current_rx) irqs=$(count_iface_irqs))"
		dmesg 2>/dev/null | tail -40 >"$LOGDIR/t32-race-$i.dmesg" 2>/dev/null || true
		log "  dmesg excerpt -> $LOGDIR/t32-race-$i.dmesg"
		# Recover so the rest of the suite is not left with a dead adapter.
		iface_down
		sleep 1
		iface_up
		ping -c 2 -W 2 -I "$IFACE" "$PEER" >/dev/null 2>&1 || \
			die "round $i: RX dead and a clean down/up did not recover it"
		log "  recovered with a clean down/up"
	fi
	check_no_oops
	check_no_lockup
done
if [[ "$race_fail" -eq 0 ]]; then
	ok "part A: $T32_ROUNDS ifdown/-L races, all self-healed"
else
	die "part A: $race_fail/$T32_ROUNDS races left RX dead while link was UP and irqs matched; only a clean down/up recovered (per-round dmesg in $LOGDIR)"
fi

# ---------------------------------------------------------------- part B ----
if [[ ! -w $FS/probability ]]; then
	log "SKIP T32-B: no debugfs failslab (CONFIG_FAULT_INJECTION unset in this kernel)"
	log "T32 PASS (part A only)"
	exit 0
fi
if [[ ! -r /sys/module/ibmveth/sections/.text ]]; then
	log "SKIP T32-B: ibmveth has no module .text section (built-in?) — cannot scope failures"
	log "T32 PASS (part A only)"
	exit 0
fi

log "--- B. force ibmveth_open() to fail, then prove a clean open ---"
start=$(printf '%d' "$(cat /sys/module/ibmveth/sections/.text)")
# Size of the module text is not exported; scope generously instead.
end=$((start + 0x200000))
echo "$start" >"$FS/require-start" 2>/dev/null || true
echo "$end" >"$FS/require-end" 2>/dev/null || true

iface_down
fails=0
fail_on "$T32_PROB" || { log "SKIP T32-B: failslab knobs not writable"; log "T32 PASS (part A only)"; exit 0; }
for i in $(seq 1 8); do
	if ! ip link set "$IFACE" up 2>/dev/null; then fails=$((fails+1)); iface_down; fi
	if ip link show "$IFACE" | grep -qE '(^|,|<)UP(,|>)'; then iface_down; fi
done
fail_off
sleep 1
log "  open attempts failed under injection: $fails/8"

# IRQs must not survive a failed open.
irqs_down=$(count_iface_irqs)
[[ "$irqs_down" -eq 0 ]] || die "T32-B: $irqs_down live IRQ(s) while down after failed opens"

iface_up
assert_rx_alive_after_up || die "T32-B: RX not alive after a clean open following failures"
ping_recover 15 || die "T32-B: traffic path broken after failed-open recovery"
check_no_oops
check_no_lockup
check_core_error_deltas "post-open-fail" || die "T32-B: error counters moved after failed opens"
(( fails > 0 )) && ok "injection caused $fails failed open(s), recovery clean" \
	|| warn "no open failed: injection never hit ibmveth (scope too wide/narrow?)"

# Probe-fail (fd052c6) needs a module reload: only safe when mgmt is not ibmveth
mg=$(mgmt_iface)
if [[ -n "$mg" && "$(iface_driver "$mg")" = ibmveth ]]; then
	log "SKIP T32-C: probe-fail/kobject test needs a module reload; mgmt $mg is ibmveth"
else
	log "--- C. reload with injection to hit probe failure path ---"
	fail_on "$T32_PROB" || true
	rmmod ibmveth 2>/dev/null || true
	load_ibmveth "+p" 2>/dev/null || warn "module load failed under injection (expected sometimes)"
	fail_off
	load_ibmveth "+p" || die "T32-C: module reload failed after injection"
	sleep 2
	iface_up
	ping_recover 20 || die "T32-C: traffic path broken after probe-fail cycle"
	check_no_oops
	ok "part C: probe-fail cycle recovered"
fi

ok "T32 PASS"
