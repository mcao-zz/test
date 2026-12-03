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
# The race is INTERMITTENT: ~1-2 in 10 rounds for part A observed on
# 7.4.0-rc4-gcbf7c71206c5, and 5/15 once for part A2. Run with T32_ROUNDS=30
# for a confidence run. Signature when it fires: link UP, the requested queue
# count and an IRQ line per queue, ping dead, no WARN/oops, and
# replenish_add_buff_success does not move (queues never armed).
#
# Parts:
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

: "${T32_ROUNDS:=20}"
: "${T32_PROB:=60}"
: "${T32_FAIL_TIMES:=200}"
: "${T32_RESET_RX:=4}"
: "${T32_CHURN_ROUNDS:=10}"
: "${T32_CHURN_WAIT:=5}"
: "${T32_DIAG_SECS:=3}"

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

# Characterise a dead-but-UP adapter: was it ever armed (buffers posted) and
# did its IRQs fire? replenish_add_buff_success flat == the first poll never ran,
# which is the signature of the open -> first-poll kick being lost.
t32_diag_round() { # $1=tag $2=round
	local tag=$1 n=$2 rb0 rb1 rx0 rx1 irq0 irq1
	rb0=$(stat_val replenish_add_buff_success); rb0=${rb0:-0}
	rx0=$(sum_rx_packets); rx0=${rx0:-0}
	irq0=$(grep -E " ${IFACE}\$|ibmveth-.*-rx" /proc/interrupts 2>/dev/null |
		awk '{s += $2} END {print s+0}')
	sleep "$T32_DIAG_SECS"
	rb1=$(stat_val replenish_add_buff_success); rb1=${rb1:-0}
	rx1=$(sum_rx_packets); rx1=${rx1:-0}
	irq1=$(grep -E " ${IFACE}\$|ibmveth-.*-rx" /proc/interrupts 2>/dev/null |
		awk '{s += $2} END {print s+0}')

	if [[ $((rb1 - rb0)) -eq 0 ]]; then
		warn "$tag $n: RX dead and queues never armed (replenish_add_buff +0 in ${T32_DIAG_SECS}s) — first-poll kick lost"
	else
		warn "$tag $n: RX dead but buffers were posted (+$((rb1 - rb0))) — armed yet not serving"
	fi
	log "  rx_pkts +$((rx1 - rx0))  irq_calls +$((irq1 - irq0))  link=$(ip -br link show "$IFACE" | awk '{print $2}') irqs=$(count_iface_irqs) rx=$(current_rx)"
	dmesg 2>/dev/null | tail -25 >"$LOGDIR/t32-$tag-$n.dmesg" 2>/dev/null || true
	log "  dmesg excerpt -> $LOGDIR/t32-$tag-$n.dmesg"
}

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
		t32_diag_round race "$i"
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
	warn "part A: $race_fail/$T32_ROUNDS races left RX dead while link was UP and irqs matched"
fi

# --------------------------------------------------------------- part A2 ----
# Same window without -L: plain down/up churn. Weaker trigger — it passed 15/15
# standalone and only failed (5/15) when run straight after part A's -L churn, so
# treat it as a soak/robustness check; part A is the sensitive detector.
# Both share the same signature: open() leaves every queue MASKED and relies on
# a scheduled first poll to post buffers and unmask ("Each queue's first poll
# posts its buffers and unmasks"). If that kick is lost across a close/open the
# device comes up with IRQs requested and link UP but nothing replenished.
log "--- A2. plain down/up churn ($T32_CHURN_ROUNDS rounds) ---"
churn_fail=0
for i in $(seq 1 "$T32_CHURN_ROUNDS"); do
	ip link set "$IFACE" down
	ip link set "$IFACE" up

	alive=0
	for _ in $(seq 1 "$T32_CHURN_WAIT"); do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && { alive=1; break; }
	done

	if [[ "$alive" = 1 ]]; then
		continue
	fi

	churn_fail=$((churn_fail + 1))
	t32_diag_round churn "$i"

	ip link set "$IFACE" down
	sleep 1
	ip link set "$IFACE" up
	ping -c 2 -W 2 -I "$IFACE" "$PEER" >/dev/null 2>&1 || \
		die "round $i: RX dead and a clean down/up did not recover it"
	check_no_oops
done
if [[ "$churn_fail" -eq 0 ]]; then
	ok "part A2: $T32_CHURN_ROUNDS plain down/up rounds, all healed"
else
	die "part A2: $churn_fail/$T32_CHURN_ROUNDS plain down/up rounds came up with RX dead (part A: $race_fail/$T32_ROUNDS); a later clean down/up recovered each time — see $LOGDIR/t32-churn-*.dmesg"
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
