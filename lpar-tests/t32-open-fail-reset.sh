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
#  (pending) arm the RX queues before NAPI is enabled (v3.2), and retry a
#            refill that left a pool short (v2-refill) — both target the same
#            wedge; see the variant notes below
#
# The race is INTERMITTENT: ~1-2 in 10 rounds for part A observed on
# 7.4.0-rc4-gcbf7c71206c5, and 5/15 once for part A2. Run with T32_ROUNDS=30
# for a confidence run.
#
# Two observations count as a wedge, and both are FAILs:
#
#   all-queue wedge  link UP, the requested queue count and an IRQ line per
#                    queue, ping dead, no WARN/oops, and no RX queue moved.
#   queue wedge      link UP and ping fine, aggregate rx_packets moving, but a
#                    queue that was moving before the churn is flat now. This
#                    is the lab's "1 of 8 queues receives nothing" case, which
#                    a ping/aggregate-only check cannot see: the other queues
#                    keep delivering, so rx_packets still looks healthy.
#
# Diagnosis is per queue (env.sh: snapshot_rx_queue_stats + rx_queue_report),
# not from aggregate driver deltas, because those move differently depending on
# which fix is in the tree (t32_variant() labels the running one):
#
#   s2-v2 (unfixed)   wedged queue: irq +0, replenish +0, poll cycles +0
#   v3.2 arm in open  ibmveth_replenish_task() runs in open(), so
#                     replenish_add_buff_success moves even on a wedged queue —
#                     "replenish flat" no longer means "never armed"
#   v2-refill         refill_work kicks NAPI every HZ/10, so replenish_task_
#                     cycles moves on a wedged queue
#
# The verdicts below therefore key on which queue's irq/packets are flat and
# report the driver counters as context. RX no-buffer drops are sampled *after*
# ifdown: the driver only reads PHYP's per-queue drop word in a replenish (poll)
# and once before H_FREE_LOGICAL_LAN, so a queue that never polled shows a
# frozen count for exactly as long as it is dropping frames.
#
# A ping failure alone is NOT accepted as that signature (it is also what a
# flooded path looks like). The claimed bug is persistent -- the queue "only
# starts delivering after another clean down/up" -- so a round that loses ping
# is watched for T32_GRACE_SECS with the link untouched:
#   recovers on its own  -> path/ICMP/ARP loss under the peer flood, counted as
#                           SOFT and reported separately, never as a wedge
#   still dead           -> per-round driver counters are captured and the
#                           round counts as a real FAIL
# The captured counters decide the mechanism. Only a window where no queue
# moved at all means "never armed"; a queue that moved in the baseline and is
# flat now means "starved after the churn".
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
: "${T32_GRACE_SECS:=10}"   # link-untouched re-ping window before a dead round is real
: "${T32_RX_MIN_PKT:=64}"   # pkts in T32_DIAG_SECS that prove the RX path delivers
: "${T32_PERQUEUE:=1}"      # 1 = per-queue starved detection (needs qstats for pkt/hw_drops)
: "${T32_QSEEN_MIN:=0}"      # queues that must move in the baseline before a queue
                            # verdict is trusted; 0 = all of them (RSS rehash guard)

# Baseline per-queue snapshot pair (which queues are live under the offered
# traffic). Empty until t32_baseline() proves spread; the per-queue verdicts
# are advisory-only without it, so a queue that RSS simply does not use is
# never reported as starved.
T32_BASE0=""
T32_BASE1=""
T32_QWEDGED=0
T32_QNOTE=""

need_root
need_peer
save_dmesg_mark
iface_up
ping_ok

# An idle device and a masked one look identical (no IRQ, no replenish, no
# poll), so the masked-vs-delivering diagnosis is only meaningful while frames
# are being offered. Start peer traffic when we own it; otherwise report raw
# deltas and no verdict.
T32_TRAFFIC=0
T32_SERVERS=0
if [[ "${AUTO_PEER_IPERF:-0}" = 1 ]] && peer_ssh_ready; then
	# Peer clients need a listener on this side, exactly like the heavy gate.
	RESTART_IPERF=1 start_iperf_servers >/dev/null 2>&1 && T32_SERVERS=1
	# UDP on purpose: TCP streams need RTO backoff to resume after the link
	# flap, which reads as "no frames" and fakes a dead round.
	if PEER_IPERF_UDP=1 start_peer_iperf; then
		T32_TRAFFIC=1
		log "inbound peer traffic running for the duration of t32"
	fi
fi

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
cleanup() {
	fail_off
	[[ "${T32_TRAFFIC:-0}" = 1 ]] && stop_peer_iperf
	[[ "${T32_SERVERS:-0}" = 1 ]] && stop_iperf_servers
}
trap 'cleanup; restore_state' EXIT

# Characterise a dead-but-UP adapter: was it ever armed (buffers posted) and
# did its IRQs fire? replenish_add_buff_success flat == the first poll never ran,
# which is the signature of the open -> first-poll kick being lost.
# Snapshot the per-queue interrupt counters, keyed by queue, so a dead round can
# be split into "PHYP masked it" vs "IRQ fired but NAPI delivered nothing".
# Label the tree under test, so a verdict read from a log later can be
# interpreted. Shared with t33 (env.sh: ibmveth_variant).
t32_variant() {
	ibmveth_variant
}

# Per-queue snapshot into $LOGDIR/t32-<name>.q (env.sh: rx_qsnap).
t32_qsnap() { # $1=name
	rx_qsnap "$LOGDIR/t32-$1.q"
}

# Record which queues move under the offered load *before* any churn. Without
# this pair a queue that RSS never touches is indistinguishable from a starved
# one, so the queue verdicts below are only trusted when T32_QSEEN_MIN queues
# (all of them by default) were moving in the baseline. Fewer flows than queues
# is the classic way to fake a starvation report: a reopen rehashes RSS and a
# previously-busy queue stops being addressed.
t32_baseline() {
	local seen nq need
	T32_BASE0="$LOGDIR/t32-base0.q"
	T32_BASE1="$LOGDIR/t32-base1.q"
	t32_qsnap base0
	sleep "$T32_DIAG_SECS"
	t32_qsnap base1
	seen=$(rx_queue_report "$T32_BASE0" "$T32_BASE1" "$T32_BASE0" "$T32_BASE1" 2>/dev/null |
		awk '$4 == "moving" { n++ } END { print n + 0 }')
	nq=$(rx_snap_n "$T32_BASE1")
	# An empty snapshot (qstats and /proc/interrupts both unreadable) must never
	# count as a proven baseline, or every later round compares against nothing
	# and reports "no queue moved".
	if [[ "$nq" -le 0 ]]; then
		T32_BASE0=""
		T32_BASE1=""
		warn "per-queue verdicts disabled: baseline snapshot is empty (no qstats and no matching /proc/interrupts lines for $IFACE)"
		return 1
	fi
	# T32_QSEEN_MIN=0 (default) means "every queue". A reopen can rehash the RSS
	# indirection table, so if the baseline mix does not cover all queues, a queue
	# that is flat afterwards may simply not be addressed any more — which is
	# indistinguishable from starvation. Only trust the verdict when the offered
	# mix provably reaches every queue (~64-128 UDP tuples from
	# PEER_IPERF_PARALLEL x the 16 IPERF_PORTS).
	need=$T32_QSEEN_MIN
	[[ "$need" -gt 0 ]] || need=$nq
	if [[ "${seen:-0}" -lt "$need" ]]; then
		T32_BASE0=""
		T32_BASE1=""
		warn "per-queue verdicts disabled: only ${seen:-0}/$nq RX queue(s) moving in the baseline (need $need; with fewer flows an RSS rehash after the reopen is indistinguishable from starvation) — raise PEER_IPERF_PARALLEL / IPERF_PORTS"
		return 1
	fi
	log "baseline: $seen/$nq RX queue(s) moving, $(rx_snap_sum "$T32_BASE1") pkts total (per-queue verdicts enabled)"
	return 0
}

# Per-queue window after a churn: samples two snapshots T32_DIAG_SECS apart and
# compares them against the baseline. Sets T32_QWEDGED (count) and T32_QNOTE.
t32_queue_check() { # $1=tag $2=round
	local tag=$1 n=$2
	# Separate statement: with set -u, `local tag=$1 ... f="$LOGDIR/...-$tag-..."`
	# expands every RHS before assigning any of them, so $tag is unbound (and,
	# worse, would silently pick up the caller's value).
	local q0="$LOGDIR/t32-$tag-$n-n0.q" q1="$LOGDIR/t32-$tag-$n-n1.q"
	local rep starved brate wrate
	T32_QWEDGED=0
	T32_QNOTE=""
	[[ "$T32_PERQUEUE" = 1 ]] || return 0
	[[ -n "$T32_BASE0" ]] || return 0
	# A load generator that exited mid-round leaves every queue flat. Without
	# this the harness reports N starved queues that were never starved.
	if [[ "${T32_TRAFFIC:-0}" = 1 ]] && ! peer_traffic_alive; then
		warn "$tag $n: peer load generator exited mid-round — queue verdict skipped (not a wedge)"
		return 0
	fi
	t32_qsnap "$tag-$n-n0"
	sleep "$T32_DIAG_SECS"
	t32_qsnap "$tag-$n-n1"
	rep=$(rx_queue_report "$T32_BASE0" "$T32_BASE1" "$q0" "$q1" 2>/dev/null)
	[[ -n "$rep" ]] || return 0
	# Rate sanity: if the offered load itself collapsed, every queue goes flat and
	# a wedge would be fabricated. Window and baseline pairs are both one
	# T32_DIAG_SECS apart, so the packet sums are directly comparable.
	brate=$(( $(rx_snap_sum "$T32_BASE1") - $(rx_snap_sum "$T32_BASE0") ))
	wrate=$(( $(rx_snap_sum "$q1") - $(rx_snap_sum "$q0") ))
	if [[ "$wrate" -lt $(( brate / 4 )) ]]; then
		warn "$tag $n: delivery rate collapsed (window $wrate vs baseline $brate pkts) — queue verdict skipped, not a wedge"
		return 0
	fi
	printf '%s\n' "$rep" >"$LOGDIR/t32-$tag-$n.queues"
	starved=$(printf '%s\n' "$rep" | awk '$4 == "STARVED" { print $1 }' | tr '\n' ' ')
	# Geometry can change mid-round (part A alternates ethtool -L rx 4/8), so a
	# queue can legitimately disappear. rx_queue_report marks those "gone"
	# rather than STARVED; note the change so a reader is not surprised.
	if [[ "$(printf '%s\n' "$rep" | awk '$4 == "gone" { n++ } END { print n + 0 }')" -gt 0 ]]; then
		log "  $tag $n: RX geometry changed during the round (queues gone: $(printf '%s\n' "$rep" | awk '$4 == "gone" { printf "%s ", $1 }'))"
	fi
	if [[ "$(printf '%s\n' "$rep" | awk '$4 == "reset" { n++ } END { print n + 0 }')" -gt 0 ]]; then
		log "  $tag $n: per-queue counters reset during the round (queues: $(printf '%s\n' "$rep" | awk '$4 == "reset" { printf "%s ", $1 }')) — deltas for them are meaningless"
	fi
	if [[ -n "${starved// /}" ]]; then
		T32_QWEDGED=$(set -- $starved; echo $#)
		T32_QNOTE="RX queue(s) ${starved% } moved before the churn and are flat now: aggregate rx_packets still moves because the other queues deliver (per-queue evidence in $LOGDIR/t32-$tag-$n.queues)"
	fi
	return 0
}

# The driver reads PHYP's per-queue no-buffer word only in a replenish (poll) and
# once before H_FREE_LOGICAL_LAN. A queue that never polls therefore reports a
# frozen count for as long as it is dropping, and only ifdown refreshes it:
# sample here, between down and up, not while the device is up.
t32_drop_sample() { # $1=tag $2=round
	local tag=$1 n=$2 nb f
	nb=$(stat_val rx_no_buffer); nb=${nb:-0}
	f="$LOGDIR/t32-$tag-$n.drops"
	snapshot_rx_queue_stats >"$f" 2>/dev/null || : >"$f"
	log "  post-ifdown rx_no_buffer=$nb (all queues, after free_all_queues refreshed PHYP's count)"
	awk '$4 > 0 || $5 > 0 { printf "    queue %s: hw_drops=%s alloc_fail=%s\n", $1, $4, $5 }' "$f" 2>/dev/null |
		tee -a "$f.txt" | while read -r l; do log "$l"; done || true
	return 0
}

t32_irq_snap() {
	grep -E " ${IFACE}\$|ibmveth-.*-rx" /proc/interrupts 2>/dev/null |
		awk '{ name=$NF; for (i = 2; i < NF; i++) n += $i; print name, n }'
}

t32_diag_round() { # $1=tag $2=round
	local tag=$1 n=$2 rb0 rb1 rx0 rx1 cyc0 cyc1 sum0 sum1 verdict
	local iv0 iv1 nb0 nb1

	rb0=$(stat_val replenish_add_buff_success); rb0=${rb0:-0}
	cyc0=$(stat_val replenish_task_cycles); cyc0=${cyc0:-0}
	iv0=$(stat_val rx_invalid_buffer); iv0=${iv0:-0}
	nb0=$(stat_val rx_no_buffer); nb0=${nb0:-0}
	rx0=$(sum_rx_packets); rx0=${rx0:-0}
	t32_irq_snap >"$LOGDIR/t32-$tag-$n.irq0"
	t32_qsnap "$tag-$n-d0"
	sleep "$T32_DIAG_SECS"
	rb1=$(stat_val replenish_add_buff_success); rb1=${rb1:-0}
	cyc1=$(stat_val replenish_task_cycles); cyc1=${cyc1:-0}
	iv1=$(stat_val rx_invalid_buffer); iv1=${iv1:-0}
	nb1=$(stat_val rx_no_buffer); nb1=${nb1:-0}
	rx1=$(sum_rx_packets); rx1=${rx1:-0}
	t32_irq_snap >"$LOGDIR/t32-$tag-$n.irq1"
	t32_qsnap "$tag-$n-d1"

	sum0=$(awk '{s += $2} END {print s+0}' "$LOGDIR/t32-$tag-$n.irq0")
	sum1=$(awk '{s += $2} END {print s+0}' "$LOGDIR/t32-$tag-$n.irq1")

	# Verdicts key on which *queue* is flat, not on aggregate driver deltas:
	# under the pending fixes replenish/poll cycles move on a wedge too (see the
	# variant notes in the header), so those deltas are context, not evidence.
	if [[ "${T32_TRAFFIC:-0}" != 1 ]]; then
		verdict="no traffic offered — raw deltas only (rerun with AUTO_PEER_IPERF=1 for a mask-vs-poll verdict)"
	elif [[ $((rx1 - rx0)) -gt $T32_RX_MIN_PKT ]]; then
		# Frames reached the stack. A saturated queue never completes NAPI
		# (budget always exhausted -> napi_complete_done() false), so its IRQ
		# counter stays flat by design: flat irq here is NOT masking.
		verdict="RX delivering (+$((rx1 - rx0)) pkts in ${T32_DIAG_SECS}s, poll cycles +$((cyc1 - cyc0)), irq +$((sum1 - sum0))): saturated polling, not a masked queue"
	elif [[ $((sum1 - sum0)) -eq 0 && $((rb1 - rb0)) -eq 0 && $((cyc1 - cyc0)) -eq 0 ]]; then
		verdict="no queue moved and nothing in the driver ticked: irq +0, replenish +0, poll cycles +0, rx +0 (masked / first poll never ran)"
	elif [[ $((iv1 - iv0)) -gt 0 ]]; then
		verdict="poll spinning on invalid buffers: rx_invalid_buffer +$((iv1 - iv0)), buffers posted +$((rb1 - rb0)), irq +$((sum1 - sum0))"
	elif [[ $((sum1 - sum0)) -eq 0 && $((rb1 - rb0)) -gt 0 ]]; then
		# Reachable on the arm-in-open tree (open() replenished) and on refill
		# (work kicked NAPI) without either delivering a frame.
		verdict="armed/replenished (+$((rb1 - rb0))) yet no irq (+0) and rx +$((rx1 - rx0)): buffers posted but PHYP raised nothing"
	elif [[ $((sum1 - sum0)) -gt 0 ]]; then
		verdict="IRQ delivering, NAPI not delivering frames: irq +$((sum1 - sum0)), rx +$((rx1 - rx0))"
	elif [[ $((cyc1 - cyc0)) -gt 0 ]]; then
		verdict="poll running but no frames: poll cycles +$((cyc1 - cyc0)), irq +$((sum1 - sum0)), rx +$((rx1 - rx0))"
	else
		verdict="unclassified: irq +$((sum1 - sum0)), replenish +$((rb1 - rb0)), poll cycles +$((cyc1 - cyc0))"
	fi

	# Per-queue table decides between an all-queue wedge and one starved queue.
	t32_queue_check "$tag" "$n"
	if [[ -s "$LOGDIR/t32-$tag-$n.queues" ]]; then
		log "  queue  base_pk  now_pk  status"
		log "  -----  -------  ------  ------"
		while read -r q bpd npd st; do
			log "  rx$q    $(printf '%7s' "$bpd")  $(printf '%6s' "$npd")  $st"
		done <"$LOGDIR/t32-$tag-$n.queues"
	fi

	warn "$tag $n: $verdict"
	[[ "$T32_QWEDGED" -gt 0 ]] && warn "$tag $n: $T32_QNOTE"
	log "  rx_pkts +$((rx1 - rx0))  irq_calls +$((sum1 - sum0))  replenish_add +$((rb1 - rb0))  poll_cycles +$((cyc1 - cyc0))"
	log "  rx_invalid_buffer +$((iv1 - iv0))  rx_no_buffer +$((nb1 - nb0)) (live read: poll-side only, see the post-ifdown sample)"
	log "  link=$(ip -br link show "$IFACE" | awk '{print $2}') irqs=$(count_iface_irqs) rx=$(current_rx) variant=$(t32_variant)"
	dmesg 2>/dev/null | tail -25 >"$LOGDIR/t32-$tag-$n.dmesg" 2>/dev/null || true
	log "  dmesg excerpt -> $LOGDIR/t32-$tag-$n.dmesg"
}

# RX packets delivered over $1 seconds (netdev_stat_ops total, all queues).
t32_rx_window() {
	local s=$1 r0 r1
	r0=$(sum_rx_packets); r0=${r0:-0}
	sleep "$s"
	r1=$(sum_rx_packets); r1=${r1:-0}
	echo $((r1 - r0))
}

# Everything a lost ping can hide behind that is not the driver: a stale ARP
# entry, a full TX qdisc on either side, ICMP accounting. Captured next to the
# driver counters so a verdict can be re-checked afterwards.
t32_path_evidence() { # $1=tag $2=round
	local tag=$1 n=$2
	local f="$LOGDIR/t32-$tag-$n.path"
	{
		echo "== local neighbour ($PEER dev $IFACE) =="
		ip -s neigh show "$PEER" dev "$IFACE" 2>/dev/null || echo "(no entry)"
		echo "== local link stats =="
		ip -s link show "$IFACE" 2>/dev/null | tail -8
		echo "== local qdisc =="
		# sed, not head: pipefail turns head's early exit into SIGPIPE/141.
		tc -s qdisc show dev "$IFACE" 2>/dev/null | sed -n '1,8p' || true
		echo "== local icmp =="
		nstat -az IcmpInMsgs IcmpInErrors IcmpOutMsgs IcmpOutErrors 2>/dev/null ||
			grep -E '^(Icmp|Ip):' /proc/net/snmp
	} >"$f" 2>&1
	log "  path evidence -> $f"
}

# Peer-side view, deliberately kept OUT of the per-round path: it costs an ssh
# round trip, and during a flood a *fresh* handshake takes 90 s+ (the peer's TX
# queue is full of the test's own UDP). Called only for a round that already
# survived the link-untouched grace window, and bounded regardless.
t32_peer_evidence() { # $1=tag $2=round
	local tag=$1 n=$2
	local f="$LOGDIR/t32-$tag-$n.path"
	{
		echo "== peer side (icmp + qdisc drops) =="
		echo "(wedged round: the local view is above, this is what the peer saw)"
		timeout 15 peer_ssh "nstat -az 2>/dev/null | grep -E '^(Icmp|IpExt)' | head -8; tc -s qdisc show 2>/dev/null | head -12" 2>/dev/null ||
			echo "(peer ssh unavailable or timed out)"
	} >>"$f" 2>&1
	log "  peer evidence appended -> $f"
}

# Re-ping with the link untouched. The documented wedge stays dead until a
# clean down/up, so self-healing here means the ping itself was lost.
t32_self_heals() { # $1=seconds
	local deadline=$((SECONDS + $1))
	while [[ $SECONDS -lt $deadline ]]; do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && return 0
	done
	return 1
}

# One judgement for both parts: wedge (persistent, counters flat) vs soft
# (recovered by itself, counters moving). Echoes nothing; sets T32_CLASS.
t32_classify() { # $1=tag $2=round $3=attempts-already-spent
	local tag=$1 n=$2 rxdelta
	rxdelta=$(t32_rx_window "$T32_DIAG_SECS")
	t32_path_evidence "$tag" "$n"
	if [[ "${T32_GRACE_SECS:-0}" -gt 0 ]] && t32_self_heals "$T32_GRACE_SECS"; then
		T32_CLASS="soft"
		T32_SOFT_NOTE="ping lost for $3 ping attempt(s), then recovered with the link untouched (RX +$rxdelta pkts in ${T32_DIAG_SECS}s, irq=$(count_iface_irqs) rx=$(current_rx)): path/ICMP loss under load, not a wedged queue"
		return 0
	fi
	if [[ "$rxdelta" -gt "${T32_RX_MIN_PKT:-64}" ]]; then
		# Aggregate RX moved, but with 8 queues one starved queue hides behind
		# the other seven. Check per queue before calling this path loss.
		t32_queue_check "$tag" "$n"
		if [[ "$T32_QWEDGED" -gt 0 ]]; then
			T32_CLASS="queue-wedge"
			t32_peer_evidence "$tag" "$n"
			T32_SOFT_NOTE="$T32_QNOTE"
			return 0
		fi
		T32_CLASS="soft"
		T32_SOFT_NOTE="still not answering ping after ${T32_GRACE_SECS}s but RX moved +$rxdelta pkts in ${T32_DIAG_SECS}s and every backed queue is still moving (irq=$(count_iface_irqs) rx=$(current_rx)): traffic is being received, so the queue is not masked"
		return 0
	fi
	T32_CLASS="wedge"
	t32_peer_evidence "$tag" "$n"
	T32_SOFT_NOTE=""
	return 0
}

base_rx=$(current_rx)
log "=== T32 open-fail / reset race on $IFACE (rx baseline $base_rx) ==="
log "    variant=$(t32_variant) kernel=$(uname -r) — verdicts are per queue, not on aggregate replenish/poll deltas"
log "    verdicts: a lost ping counts as a wedge only if it is still dead after ${T32_GRACE_SECS}s with the link untouched and RX is flat (<${T32_RX_MIN_PKT} pkts in ${T32_DIAG_SECS}s)"
# Which queues the offered traffic actually reaches, sampled before any churn.
t32_baseline || true

# ---------------------------------------------------------------- part A ----
# Known finding on 7.4.0-rc4 (s2-v2 tip): ~2/10 of these races leave the
# device UP with the requested queue count and IRQ count, but RX dead. A clean
# down/up recovers it, so the driver does not self-heal from this ordering.
log "--- A. ifdown racing an RX -L reopen ($T32_ROUNDS rounds) ---"
race_fail=0
race_soft=0
race_qwedge=0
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

	# Every round gets a per-queue check, not only the dead ones: with ping up
	# and aggregate RX moving, one starved queue out of N is the only symptom.
	if [[ "$alive" = 1 ]]; then
		t32_queue_check race "$i"
		if [[ "$T32_QWEDGED" -gt 0 ]]; then
			race_qwedge=$((race_qwedge + 1))
			warn "part A round $i: $T32_QNOTE"
			t32_diag_round race "$i"
			iface_down
			t32_drop_sample race "$i"
			sleep 1
			iface_up
			log "  recovered with a clean down/up (rx=$(current_rx))"
			check_no_oops
			check_no_lockup
			continue
		fi
		log "  round $i ok (rx=$(current_rx) irqs=$(count_iface_irqs))"
	else
		t32_classify race "$i" 10
		if [[ "$T32_CLASS" = soft ]]; then
			race_soft=$((race_soft + 1))
			warn "part A round $i: $T32_SOFT_NOTE"
			continue
		fi
		if [[ "$T32_CLASS" = queue-wedge ]]; then
			race_qwedge=$((race_qwedge + 1))
			warn "part A round $i: ping dead but some queues still deliver — $T32_SOFT_NOTE"
		else
			race_fail=$((race_fail + 1))
		fi
		t32_diag_round race "$i"
		# Recover so the rest of the suite is not left with a dead adapter.
		iface_down
		t32_drop_sample race "$i"
		sleep 1
		iface_up
		ping -c 2 -W 2 -I "$IFACE" "$PEER" >/dev/null 2>&1 || \
			die "round $i: RX dead and a clean down/up did not recover it"
		log "  recovered with a clean down/up"
	fi
	check_no_oops
	check_no_lockup
done
if [[ "$race_fail" -eq 0 && "$race_qwedge" -eq 0 ]]; then
	ok "part A: $T32_ROUNDS ifdown/-L races, all self-healed (soft: $race_soft)"
else
	warn "part A: $race_fail/$T32_ROUNDS races left RX dead while link was UP and irqs matched, $race_qwedge/$T32_ROUNDS left at least one RX queue starved (soft: $race_soft)"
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
churn_soft=0
churn_qwedge=0
# A plain down/up puts the queues back on the open() path, which unmasks them
# before things settle; take a fresh baseline in that state.
t32_baseline || true
for i in $(seq 1 "$T32_CHURN_ROUNDS"); do
	ip link set "$IFACE" down
	ip link set "$IFACE" up

	alive=0
	for _ in $(seq 1 "$T32_CHURN_WAIT"); do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && { alive=1; break; }
	done

	if [[ "$alive" = 1 ]]; then
		t32_queue_check churn "$i"
		if [[ "$T32_QWEDGED" -gt 0 ]]; then
			churn_qwedge=$((churn_qwedge + 1))
			warn "part A2 round $i: $T32_QNOTE"
			t32_diag_round churn "$i"
			ip link set "$IFACE" down
			t32_drop_sample churn "$i"
			sleep 1
			ip link set "$IFACE" up
			log "  recovered with a clean down/up (rx=$(current_rx))"
			check_no_oops
		fi
		continue
	fi

	t32_classify churn "$i" "$T32_CHURN_WAIT"
	if [[ "$T32_CLASS" = soft ]]; then
		churn_soft=$((churn_soft + 1))
		warn "part A2 round $i: $T32_SOFT_NOTE"
		continue
	fi
	if [[ "$T32_CLASS" = queue-wedge ]]; then
		churn_qwedge=$((churn_qwedge + 1))
		warn "part A2 round $i: ping dead but some queues still deliver — $T32_SOFT_NOTE"
	else
		churn_fail=$((churn_fail + 1))
	fi

	t32_diag_round churn "$i"

	ip link set "$IFACE" down
	t32_drop_sample churn "$i"
	sleep 1
	ip link set "$IFACE" up
	ping -c 2 -W 2 -I "$IFACE" "$PEER" >/dev/null 2>&1 || \
		die "round $i: RX dead and a clean down/up did not recover it"
	check_no_oops
done
if [[ "$churn_fail" -eq 0 && "$churn_qwedge" -eq 0 ]]; then
	ok "part A2: $T32_CHURN_ROUNDS plain down/up rounds, all healed (soft: $churn_soft)"
else
	warn "part A2: $churn_fail/$T32_CHURN_ROUNDS plain down/up rounds came up with RX dead, $churn_qwedge/$T32_CHURN_ROUNDS with an RX queue starved (soft: $churn_soft)"
fi
if (( race_fail + churn_fail > 0 )); then
	die "T32 FAIL: part A $race_fail/$T32_ROUNDS, part A2 $churn_fail/$T32_CHURN_ROUNDS wedged rounds (still dead after ${T32_GRACE_SECS}s with the link untouched, RX flat) — per-round evidence in $LOGDIR/t32-*"
fi
if (( race_qwedge + churn_qwedge > 0 )); then
	die "T32 FAIL: part A $race_qwedge/$T32_ROUNDS, part A2 $churn_qwedge/$T32_CHURN_ROUNDS rounds left a previously-active RX queue starved while the link was UP and the other queues kept delivering (per-queue evidence in $LOGDIR/t32-*.queues, post-ifdown drops in $LOGDIR/t32-*.drops) — neither the arm-in-open nor the refill fix is in this kernel, or it did not cover this ordering"
fi
if (( race_soft + churn_soft > 0 )); then
	warn "t32 soft rounds: $((race_soft + churn_soft)) lost ping and self-healed without a link touch (path/ICMP loss under the peer flood; the RX path delivered — see $LOGDIR/t32-*.path)"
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
