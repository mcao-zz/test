#!/bin/bash
# T10 / T11 — parallel -L cycling + ifdown/up (correlator / close races)
#
# After stress: snapshot ethtool -S / IRQs / dmesg; fail if error Δ exceeds
# MAX_ERR_DELTA; require ping recovery within PING_RECOVER_SECS.
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

: "${DURATION:=300}"   # seconds
: "${IPERF:=1}"
: "${PING_RECOVER_SECS:=30}"
# rx_no_buffer is dominated by the churn this test *does*: every ifdown/up and
# every ethtool -L reopen frees the queue buffers and drops whatever arrives
# until the queue is refilled. Measured on ltcd51-lp19, 300 s, 4-stream inbound
# at ~0.2M pkt/s: 8263 events, of which 60% in down intervals, 37% in resize
# intervals, 3% steady-state, and ~0 in the calm bucket at the end. Per
# transition that is 24-34 events regardless of load or time.
#
# So the meaningful gate is no_buffer *per transition* (NOBUF_PER_TRANSITION),
# not the absolute count: an absolute limit only encodes how many transitions
# the run happened to do. A real replenish bug shows up as that per-transition
# cost growing with load, or as events continuing while the link is stable.
# PARALLEL_MAX_ERR_DELTA stays as a generous absolute backstop.
: "${NOBUF_PER_TRANSITION:=64}"   # measured 24-34; 64 = ~2x margin

need_root
need_peer
save_dmesg_mark
snap_core_errors

log "=== parallel stress ${DURATION}s on $IFACE ==="
iface_up
ethtool_rx 4 || true

mapfile -t RXS < <(clamp_rx_list)
pids=()
RESIZE_CNT="$LOGDIR/parallel-resizes.txt"
BOUNCE_CNT="$LOGDIR/parallel-bounces.txt"
: >"$RESIZE_CNT"; : >"$BOUNCE_CNT"
cleanup() {
	local p
	for p in "${pids[@]:-}"; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT

# Worker 1: ethtool -L forever
(
	i=0
	while true; do
		n=${RXS[$((i % ${#RXS[@]}))]}
		ethtool -L "$IFACE" rx "$n" 2>/dev/null && echo x >>"$RESIZE_CNT"
		i=$((i + 1))
		sleep "$CYCLE_SLEEP"
	done
) &
pids+=($!)

# Worker 2: ifdown/up
(
	while true; do
		ip link set "$IFACE" down 2>/dev/null || true
		sleep 1
		ip link set "$IFACE" up 2>/dev/null && echo x >>"$BOUNCE_CNT"
		sleep 2
	done
) &
pids+=($!)

# Worker 3: traffic
if [[ "$IPERF" = 1 ]] && have_iperf3; then
	"$IPERF3" -c "$PEER" -t "$DURATION" -P "$IPERF_PARALLEL" \
		>"$LOGDIR/iperf-parallel.log" 2>&1 &
	pids+=($!)
else
	ping -f "$PEER" >/dev/null 2>&1 &
	pids+=($!)
fi

log "workers pids=${pids[*]}; sleeping $DURATION s"
end=$((SECONDS + DURATION))
while [[ $SECONDS -lt $end ]]; do
	sleep 10
	check_no_lockup
	log "… still running ($((end - SECONDS))s left)"
done

cleanup
trap - EXIT
sleep 2
iface_up

# Artifacts
ethtool -S "$IFACE" >"$LOGDIR/parallel-ethtool-S.txt" 2>/dev/null || true
grep "${IFACE}" /proc/interrupts >"$LOGDIR/parallel-interrupts.txt" 2>/dev/null || true
dmesg_delta "$LOGDIR/parallel-dmesg.txt"
log "artifacts: $LOGDIR/parallel-{ethtool-S,interrupts,dmesg}.txt"

# Under close/resize races, transient errors can tick — bounded threshold.
# The absolute number is only a backstop now (churn dominates it); the real gate
# is no_buffer per transition, see the knobs at the top.
: "${PARALLEL_MAX_ERR_DELTA:=20000}"
_saved_max=$MAX_ERR_DELTA
MAX_ERR_DELTA=$PARALLEL_MAX_ERR_DELTA
check_core_error_deltas "post-parallel"
MAX_ERR_DELTA=$_saved_max

# no_buffer accounting: events per churn transition, and events in calm state.
resizes=$(wc -l <"$RESIZE_CNT" 2>/dev/null || echo 0)
bounces=$(wc -l <"$BOUNCE_CNT" 2>/dev/null || echo 0)
transitions=$(( resizes + bounces ))
nobuf_total=$(stat_val rx_no_buffer); nobuf_total=${nobuf_total:-0}
nobuf_delta=$(( nobuf_total - ${SNAP_NOBUF:-0} ))
if [[ $transitions -gt 0 ]]; then
	per=$(( nobuf_delta / transitions ))
	log "no_buffer accounting: Δ=$nobuf_delta over $transitions transitions ($resizes -L, $bounces down/up) = $per/transition (lim $NOBUF_PER_TRANSITION)"
	if [[ $per -gt $NOBUF_PER_TRANSITION ]]; then
		die "post-parallel: rx_no_buffer Δ=$per per transition > $NOBUF_PER_TRANSITION (Δ=$nobuf_delta, $transitions transitions) — replenish not keeping up"
	fi
	ok "no_buffer per transition: $per <= $NOBUF_PER_TRANSITION"
else
	log "no_buffer accounting: no churn transitions counted (suspicious — check workers)"
fi

ping_recover "$PING_RECOVER_SECS"
check_no_lockup

if grep -qiE 'Oops|BUG:|Call Trace|hard LOCKUP|soft lockup' "$LOGDIR/parallel-dmesg.txt"; then
	die "Oops/BUG/lockup in parallel dmesg delta"
fi
if grep -qi 'bad correlator' "$LOGDIR/parallel-dmesg.txt"; then
	log "NOTE: bad correlator messages seen (expected under stress if rate-limited)"
fi

log "PARALLEL-STRESS PASS"
