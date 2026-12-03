#!/bin/bash
# T33 — RX queue wedge matrix: does a churn leave a queue starved, per kernel?
#
# t32 asks "did the device come up dead". t33 asks the narrower, more sensitive
# question the lab kept hitting: did *one* queue come up starved while the other
# queues kept delivering? That signature is invisible to ping and to aggregate
# rx_packets, which is why t32 used to pass on it.
#
# It is meant to be run once per kernel build, in the same lab, on the same
# adapter, so the results line up as a matrix over the two pending fixes:
#
#   neither        s2-v2 tip (veth-mq-s2-v2)
#   arm-only       veth-mq-s2-v3.2        (buffers posted + unmask in open())
#   refill-only    veth-mq-s2-v2-refill   (failed refill reschedules NAPI)
#   both           v3.2 merged with the refill commit
#
#   sudo IFACE=env9 PEER=192.168.100.2 VARIANT=arm-only ./t33-rx-arm-refill.sh
#
# Evidence per round (in $LOGDIR):
#   t33-<cell>-<n>.queues   qid base_pk_delta now_pk_delta status
#   t33-<cell>-<n>.drops    per-queue hw_drops/alloc_fail, sampled after ifdown
#   t33-<cell>-<n>.dmesg    tail around the round
#   t33-matrix.txt          one line per cell, for the cross-kernel table
#
# Why the post-ifdown sample: ibmveth reads PHYP's per-queue no-buffer word only
# in a replenish (which needs a poll) and once before H_FREE_LOGICAL_LAN. A queue
# that never polls therefore shows a frozen drop count for as long as it drops;
# ifdown is the one moment the count is refreshed for a dead queue.
#
# Knobs:
#   ROUNDS=20      rounds per cell
#   RXS="4 8"      RX queue counts to sweep
#   MODES="churn lchurn"   churn=plain down/up, lchurn=down/up racing ethtool -L,
#                          nochurn=no link action at all: the harness null test
#   TRAFFIC=1      offer peer traffic (0 makes the queue verdict meaningless)
#
# The null test is the answer to "is this a driver bug or a harness artifact":
# with mode=nochurn nothing is done to the device, so run_round() applies the
# exact same per-queue verdict to an untouched adapter. Any STARVED verdict in
# that cell is, by construction, the harness misreading an idle/frozen queue and
# not a driver state. Run it between cells; a non-zero queue_wedge there means
# the per-queue opinion must be fixed before any churn cell is believed.
#   VARIANT=auto   label for the results line (auto = detect from kallsyms)
#   WAIT=8         seconds to wait for frames after a churn
#   DIAG=3         per-queue classification window
#   REQ_MOVED=0    queues that must move in the baseline before a queue verdict is
#                  trusted; 0 = all of them (a reopen rehashes RSS, so a partial
#                  baseline makes a legitimately unaddressed queue look starved)
#   GRACE=10       link-untouched re-ping window before a dead ping counts (see
#                  the dead-ping branch in run_cell: a lost ICMP under the flood
#                  is not a wedge)
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

: "${ROUNDS:=20}"
: "${RXS:=4 8}"
: "${MODES:=churn lchurn}"
: "${WAIT:=8}"
: "${DIAG:=3}"
: "${TRAFFIC:=1}"
: "${VARIANT:=auto}"
: "${REQ_MOVED:=0}"     # queues that must move in the baseline; 0 = all of them
: "${GRACE:=10}"         # link-untouched re-ping window before a dead ping is a wedge
: "${PEER_MIN:=100}"     # frames in DIAG that prove a queue delivers
: "${ALTPAR:=8}"         # peer flows: spread the hash over 8 queues

need_root
need_peer
iface_up
ping_ok

VARIANT=${VARIANT/auto/$(ibmveth_variant)}
KERNEL=$(uname -r)
MATRIX="$LOGDIR/t33-matrix.txt"

T33_SERVERS=0
T33_PEER=0
if [[ "$TRAFFIC" = 1 ]]; then
	# One UDP flow hashes to one queue, so a "flat" queue would look starved
	# purely from RSS. Spread with parallel flows, and UDP so no TCP state has
	# to recover after the flap.
	export PEER_IPERF_UDP=1
	export PEER_IPERF_PARALLEL=$ALTPAR
	RESTART_IPERF=1 start_iperf_servers >/dev/null 2>&1 && T33_SERVERS=1
	if start_peer_iperf; then
		T33_PEER=1
	else
		die "peer traffic failed to start (see $LOGDIR/peer-iperf.log); TRAFFIC=0 runs without a queue verdict"
	fi
else
	warn "TRAFFIC=0: no offered frames, so a starved queue is indistinguishable from an idle one — aggregate/ping evidence only"
fi

cleanup() {
	[[ "$T33_PEER" = 1 ]] && stop_peer_iperf
	[[ "$T33_SERVERS" = 1 ]] && stop_iperf_servers
	restore_state
}
trap cleanup EXIT
save_dmesg_mark

qsum() { # total RX frames delivered over $1 seconds
	local s=$1 a b
	a=$(sum_rx_packets); a=${a:-0}
	sleep "$s"
	b=$(sum_rx_packets); b=${b:-0}
	echo $((b - a))
}

# Re-ping without touching the link: a wedge does not heal by itself, and an
# ICMP reply lost in the inbound flood does. Same rule as t32 (T32_GRACE_SECS).
self_heals() { # $1=seconds
	local deadline=$((SECONDS + $1))
	while [[ $SECONDS -lt $deadline ]]; do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && return 0
	done
	return 1
}

# Take the per-cell baseline: which queues does this flow mix actually reach?
# A queue that never moves here is idle-by-RSS, not starved, and must not be
# counted as a failure later.
cell_baseline() { # $1=cell ; sets T33_B0/T33_B1, returns 1 if spread not proven
	local cell=$1 moved nq need
	T33_B0="$LOGDIR/t33-$cell-b0.q"
	T33_B1="$LOGDIR/t33-$cell-b1.q"
	rx_qsnap "$T33_B0"
	sleep "$DIAG"
	rx_qsnap "$T33_B1"
	moved=$(rx_queue_report "$T33_B0" "$T33_B1" "$T33_B0" "$T33_B1" |
		awk '$4 == "moving" { n++ } END { print n + 0 }')
	nq=$(rx_snap_n "$T33_B1")
	if [[ "$nq" -le 0 ]]; then
		warn "$cell: baseline snapshot is empty (no qstats and no matching /proc/interrupts lines for $IFACE) — queue verdicts disabled for this cell"
		return 1
	fi
	need=$REQ_MOVED
	[[ "$need" -gt 0 ]] || need=$nq
	if [[ "${moved:-0}" -lt "$need" ]]; then
		warn "$cell: only ${moved:-0}/$nq queue(s) moving in the baseline (need $need) — queue verdicts will be advisory only; raise ALTPAR/iperf ports"
		return 1
	fi
	log "$cell: baseline ${moved}/$nq queue(s) moving, $(rx_snap_sum "$T33_B1") pkts"
	return 0
}

# One round. Sets T33_VERDICT to ok|queue|all|soft.
run_round() { # $1=cell $2=round $3=trusted(0/1)
	local cell=$1 n=$2 trusted=$3 q0 q1 rep rx starved moved all_flat nq brate wrate
	q0="$LOGDIR/t33-$cell-$n-n0.q"
	q1="$LOGDIR/t33-$cell-$n-n1.q"
	# A generator that died mid-round leaves everything flat: inconclusive, not a
	# wedge. Check before sampling so the window is not wasted.
	if [[ "$T33_PEER" = 1 ]] && ! peer_traffic_alive; then
		warn "$cell round $n: peer load generator exited mid-round — round inconclusive, restarting traffic"
		start_peer_iperf >/dev/null 2>&1 && T33_PEER=1
		sleep 2
	fi
	rx_qsnap "$q0"
	sleep "$DIAG"
	rx_qsnap "$q1"
	# A per-queue verdict is only meaningful at the queue count the baseline was
	# taken at: at a different count the "extra" queues read as flat through no
	# fault of the driver, which is exactly the false positive lchurn produced.
	if [[ "$trusted" = 1 && "${T33_CELL_RX:-0}" -gt 0 && "$(current_rx)" != "$T33_CELL_RX" ]]; then
		T33_VERDICT="ok"
		warn "$cell round $n: queue count is $(current_rx) but the baseline is rx=$T33_CELL_RX — per-queue verdict skipped"
		return
	fi
	rep=$(rx_queue_report "$T33_B0" "$T33_B1" "$q0" "$q1")
	printf '%s\n' "$rep" >"$LOGDIR/t33-$cell-$n.queues"

	rx=$(qsum 1)
	# Rate sanity: a collapsed load makes every queue look flat. Window and
	# baseline pairs are both DIAG apart, so the sums are comparable.
	brate=$(( $(rx_snap_sum "$T33_B1") - $(rx_snap_sum "$T33_B0") ))
	wrate=$(( $(rx_snap_sum "$q1") - $(rx_snap_sum "$q0") ))
	if [[ "$trusted" = 1 && "$wrate" -lt $(( brate / 4 )) ]]; then
		T33_VERDICT="ok"
		warn "$cell round $n: delivery rate collapsed (window $wrate vs baseline $brate) — verdict skipped, not a wedge"
		return
	fi
	starved=$(printf '%s\n' "$rep" | awk '$4 == "STARVED" { print $1 }' | tr '\n' ' ')
	moved=$(printf '%s\n' "$rep" | awk '$4 == "moving" { n++ } END { print n + 0 }')
	all_flat=$([[ "$moved" -eq 0 && "$rx" -le "$PEER_MIN" ]] && echo 1 || echo 0)
	nq=$(printf '%s\n' "$rep" | wc -l | tr -d ' ')

	if [[ "$trusted" != 1 ]]; then
		# No spread proof: only the loud failure (nothing delivers at all).
		[[ "$all_flat" = 1 ]] && { T33_VERDICT="all"; return; }
		T33_VERDICT="ok"
		return
	fi
	if [[ -n "${starved// /}" ]]; then
		T33_VERDICT="queue"
		T33_STARVED="queue(s) ${starved% } moved in the baseline and are flat now while $moved/$nq still deliver (rx +$rx in 1s)"
		return
	fi
	[[ "$all_flat" = 1 ]] && { T33_VERDICT="all"; return; }
	T33_VERDICT="ok"
	return
}

# ifdown refreshes PHYP's per-queue drop count (H_FREE_LOGICAL_LAN path), so
# this is where a starved queue's dropped frames finally show up.
drop_sample() { # $1=cell $2=round
	local cell=$1 n=$2 nb f rows
	nb=$(stat_val rx_no_buffer); nb=${nb:-0}
	f="$LOGDIR/t33-$cell-$n.drops"
	snapshot_rx_queue_stats >"$f" 2>/dev/null || : >"$f"
	rows=$(awk '$4 > 0 || $5 > 0 {
		printf "rx%s hw_drops=%s alloc_fail=%s; ", $1, $4, $5 }' "$f")
	log "  post-ifdown: rx_no_buffer=$nb ${rows:+per-queue: $rows}"
}

recover() { # $1=cell $2=round
	local cell=$1 n=$2
	iface_down
	drop_sample "$cell" "$n"
	sleep 1
	iface_up
	ping -c 2 -W 2 -I "$IFACE" "$PEER" >/dev/null 2>&1 ||
		die "$cell round $n: RX dead and a clean down/up did not recover it"
	log "  recovered with a clean down/up (rx=$(current_rx))"
}

run_cell() { # $1=rx $2=mode
	local rx=$1 mode=$2 cell="$1-$2" i alive lp ok_n=0 q_n=0 all_n=0 verdicts=""
	T33_CELL_RX=$rx
	ethtool_rx "$rx" >/dev/null 2>&1 || { warn "rx=$rx unsupported on this adapter"; return 0; }
	sleep 1
	# ethtool clamps to the adapter maximum, so a cell labelled rx=8 on a legacy
	# adapter would silently be rx=1 (and its baseline/verdict meaningless).
	if [[ "$(current_rx)" != "$rx" ]]; then
		warn "$cell: ethtool -L rx $rx did not take (current $(current_rx)) — cell skipped"
		return 0
	fi
	iface_up
	alive=0
	for _ in $(seq 1 "$WAIT"); do
		ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && { alive=1; break; }
	done
	[[ "$alive" = 1 ]] || die "$cell: baseline ping failed, cannot sweep"

	local trusted=1
	cell_baseline "$cell" || trusted=0

	for ((i = 1; i <= ROUNDS; i++)); do
		case "$mode" in
		nochurn)
			# Harness null test: no link action, same verdict. Anything flagged
			# here is a measurement artifact, not a wedged queue.
			sleep "$WAIT" ;;
		churn)
			ip link set "$IFACE" down
			ip link set "$IFACE" up ;;
		lchurn)
			# -L racing the down: the reset path reopens the device while the
			# queue count is changing, which is where the wedge was seen.
			ethtool -L "$IFACE" rx "$(( rx == 4 ? 8 : 4 ))" >/dev/null 2>&1 &
			lp=$!
			iface_down
			wait "$lp" 2>/dev/null || true
			iface_up
			# Put the cell's count back before measuring. The baseline was taken
			# at rx=$rx, so verifying at the other count reports the queues that
			# the resize removed as "starved": measured 10/10 false positives in
			# the rx=8 cell, where queues 4-7 were flat simply because rx was 4.
			ethtool -L "$IFACE" rx "$rx" >/dev/null 2>&1 || true ;;
		esac

		alive=0
		for _ in $(seq 1 "$WAIT"); do
			ping -c 1 -W 1 -I "$IFACE" "$PEER" >/dev/null 2>&1 && { alive=1; break; }
			sleep 1
		done

		if [[ "$alive" != 1 ]]; then
			# Dead ping is the ambiguous case t32 already guards against: under an
			# inbound UDP flood the ICMP/ARP reply is lost with no driver fault.
			# Require the link untouched for GRACE seconds, then let the per-queue
			# verdict say whether anything is still delivering.
			verdicts=soft
			if ! self_heals "$GRACE"; then
				run_round "$cell" "$i" "$trusted"
				case "$T33_VERDICT" in
				queue)  verdicts=queue ;;
				all)    verdicts=all ;;
				*)      verdicts="soft(after ${GRACE}s, every backed queue still moving)" ;;
				esac
			fi
			dmesg 2>/dev/null | tail -20 >"$LOGDIR/t33-$cell-$i.dmesg"
			warn "$cell round $i: ping dead (verdict $verdicts) — dmesg in $LOGDIR/t33-$cell-$i.dmesg"
			case "$verdicts" in
			queue) q_n=$((q_n + 1)) ;;
			all)   all_n=$((all_n + 1)) ;;
			*)     ok_n=$((ok_n + 1)) ;;
			esac
			recover "$cell" "$i"
			check_no_oops
			continue
		fi

		run_round "$cell" "$i" "$trusted"
		case "$T33_VERDICT" in
		queue)
			q_n=$((q_n + 1))
			warn "$cell round $i: $T33_STARVED"
			dmesg 2>/dev/null | tail -20 >"$LOGDIR/t33-$cell-$i.dmesg"
			recover "$cell" "$i" ;;
		all)
			all_n=$((all_n + 1))
			warn "$cell round $i: no queue delivered any frame (all-queue wedge)"
			dmesg 2>/dev/null | tail -20 >"$LOGDIR/t33-$cell-$i.dmesg"
			recover "$cell" "$i" ;;
		*)
			ok_n=$((ok_n + 1)) ;;
		esac
		check_no_oops
	done

	local line
	line=$(printf 'variant=%s kernel=%s iface=%s rx=%s mode=%s rounds=%d ok=%d queue_wedge=%d all_wedge=%d traffic=%s trusted=%d' \
		"$VARIANT" "$KERNEL" "$IFACE" "$rx" "$mode" "$ROUNDS" "$ok_n" "$q_n" "$all_n" "$TRAFFIC" "$trusted")
	printf '%s\n' "$line" | tee -a "$MATRIX"
	if (( q_n + all_n == 0 )); then
		ok "$cell: $ROUNDS rounds clean (queue evidence trusted=$trusted)"
	else
		warn "$cell: $q_n/$ROUNDS rounds left a queue starved, $all_n/$ROUNDS left all queues dead"
	fi
}

log "=== T33 RX wedge matrix: variant=$VARIANT kernel=$KERNEL iface=$IFACE ==="
log "    adapter rx max=$(max_rx) current=$(current_rx) irqs=$(count_iface_irqs)"
log "    cells: rx=[$RXS] modes=[$MODES] rounds=$ROUNDS diag=${DIAG}s flows=$ALTPAR results -> $MATRIX"
for rx in $RXS; do
	for mode in $MODES; do
		run_cell "$rx" "$mode"
	done
done
dmesg_delta "$LOGDIR/t33-dmesg-delta.txt" || true
if [[ -s "$MATRIX" ]]; then
	log "results so far:"
	while read -r l; do log "  $l"; done <"$MATRIX"
fi
log "Run t33 again on the next kernel build with a different VARIANT= to build the comparison table."
