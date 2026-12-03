#!/bin/bash
# T31 — RX large-send / checksum header validation, and small-MSS GSO
#
# Covers 9486c89 ("check headers in the RX large send and checksum helpers") and
# the small-MSS GSO disable prerequisite: the RX path now validates the header
# before trusting it, and TX must not coalesce segments smaller than the MSS.
#
#   sudo IFACE=env9 PEER=192.168.100.2 ./t31-gso-headers.sh
#
# Two modes:
#   active  - drive iperf3 against an iperf3 server on PEER (MSS sweep).
#   passive - no server on PEER: sample during traffic someone else drives
#             (EXTERNAL_IPERF). Only error counters and large-send deltas are
#             checked; the MSS sweep is skipped.
#
# Hard failures: error counters move, dmesg WARN/oops, ping breaks.
# Warnings: GSO/large-send did not engage (peer/kernel dependent).
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

: "${T31_SECS:=8}"
: "${T31_SMALL_MSS:=200}"     # below IBMVETH_MIN_LSO_MSS (224)
: "${T31_MID_MSS:=536}"       # above it: GSO must stay enabled
: "${T31_PASSIVE_SECS:=5}"

need_root
need_peer
save_dmesg_mark
iface_up
ping_ok

snapshot() {
	INV0=$(stat_val rx_invalid_buffer); INV0=${INV0:-0}
	SNF0=$(stat_val tx_send_failed);    SNF0=${SNF0:-0}
	MAP0=$(stat_val tx_map_failed);     MAP0=${MAP0:-0}
	TXL0=$(stat_val tx_large_packets);  TXL0=${TXL0:-0}
	RXL0=$(stat_val rx_large_packets);  RXL0=${RXL0:-0}
}

check_errors() { # $1=label
	local inv snf map
	inv=$(stat_val rx_invalid_buffer); inv=${inv:-0}
	snf=$(stat_val tx_send_failed);    snf=${snf:-0}
	map=$(stat_val tx_map_failed);     map=${map:-0}
	[[ "$inv" -eq "$INV0" ]] || die "$1: rx_invalid_buffer +$((inv-INV0)) (a frame failed header validation)"
	[[ "$snf" -eq "$SNF0" ]] || die "$1: tx_send_failed +$((snf-SNF0))"
	[[ "$map" -eq "$MAP0" ]] || die "$1: tx_map_failed +$((map-MAP0))"
}

run_iperf() { # $1=seconds $2=extra args
	# shellcheck disable=SC2086
	iperf3 -c "$PEER" -t "$1" -p "${IPERF_PORT_FIRST:-5201}" $2 >/dev/null 2>&1
}

have_iperf3 || { log "SKIP T31: iperf3 not installed"; exit 0; }

t31_cleanup() {
	[[ "${T31_STARTED_SERVER:-0}" = 1 ]] && stop_peer_server
	restore_state
}
trap t31_cleanup EXIT

log "=== T31 GSO / header validation on $IFACE (mss=$T31_SMALL_MSS) ==="
snapshot

ACTIVE=0
run_iperf 2 "" && ACTIVE=1
if [[ "$ACTIVE" = 0 && "${AUTO_PEER_IPERF:-0}" = 1 ]] && peer_ssh_ready; then
	log "no server on $PEER — starting one on $PEER_SSH"
	if start_peer_server; then
		T31_STARTED_SERVER=1
		run_iperf 2 "" && ACTIVE=1
	fi
fi

if [[ "$ACTIVE" = 1 ]]; then
	# ------------------------------------------------------------ active ----
	log "peer iperf3 server reachable — active MSS sweep"

	log "--- 1. MSS $T31_SMALL_MSS < MIN_LSO_MSS: GSO must be disabled ---"
	snapshot
	run_iperf "$T31_SECS" "--set-mss $T31_SMALL_MSS" || warn "iperf3 small-MSS run failed"
	check_errors "small-mss"
	txl=$(stat_val tx_large_packets); txl=${txl:-0}
	[[ "$txl" -eq "$TXL0" ]] || \
		die "tx_large_packets +$((txl-TXL0)) at MSS $T31_SMALL_MSS: GSO/LSO was used below IBMVETH_MIN_LSO_MSS"
	ok "tx_large_packets unchanged at MSS $T31_SMALL_MSS (GSO disabled as intended)"
	# ndo_features_check warns once per device lifetime; a consumed warning is
	# still consistent with the disable, so this is a warning only.
	dmesg 2>/dev/null | grep -q 'too small for LSO' \
		&& ok "driver logged 'MSS too small for LSO'" \
		|| warn "no 'MSS too small for LSO' in dmesg (warn_once may already be consumed)"
	ping_ok || die "ping broken after small-MSS run"

	log "--- 1b. MSS $T31_MID_MSS > MIN_LSO_MSS: GSO must stay enabled ---"
	snapshot
	run_iperf "$T31_SECS" "--set-mss $T31_MID_MSS" || warn "iperf3 mid-MSS run failed"
	check_errors "mid-mss"
	txl=$(stat_val tx_large_packets); txl=${txl:-0}
	[[ "$txl" -gt "$TXL0" ]] && ok "tx_large_packets +$((txl-TXL0)) at MSS $T31_MID_MSS (GSO kept)" \
		|| warn "tx_large_packets unchanged at MSS $T31_MID_MSS (large-send not engaged)"

	log "--- 2. default MSS (forward, TX GSO) ---"
	snapshot
	run_iperf "$T31_SECS" "" || warn "iperf3 forward run failed"
	check_errors "gso-forward"
	txl=$(stat_val tx_large_packets); txl=${txl:-0}
	[[ "$txl" -gt "$TXL0" ]] && ok "tx_large_packets +$((txl-TXL0))" \
		|| warn "tx_large_packets unchanged (large-send not engaged; fw_enabled_large_send=$(stat_val fw_enabled_large_send))"

	log "--- 3. reverse (RX large send / header validation) ---"
	snapshot
	run_iperf "$T31_SECS" "-R" || warn "iperf3 reverse run failed"
	check_errors "rx-large-send"
	rxl=$(stat_val rx_large_packets); rxl=${rxl:-0}
	[[ "$rxl" -gt "$RXL0" ]] && ok "rx_large_packets +$((rxl-RXL0)) through the header check" \
		|| warn "rx_large_packets unchanged (inbound frames not large; peer MTU/MSS limits)"
else
	# ----------------------------------------------------------- passive ----
	log "no iperf3 server on $PEER — passive mode (needs EXTERNAL_IPERF traffic)"
	snapshot
	p0=$(sum_rx_packets); p0=${p0:-0}
	sleep "$T31_PASSIVE_SECS"
	p1=$(sum_rx_packets); p1=${p1:-0}
	delta=$((p1 - p0))
	if [[ "$delta" -lt 100 ]]; then
		log "SKIP T31: no inbound traffic during ${T31_PASSIVE_SECS}s (rx +$delta packets)."
		log "  Start the lab iperf (EXTERNAL_IPERF=1) or an iperf3 server on $PEER, then re-run."
		exit 0
	fi
	log "inbound traffic present: rx +$delta packets"
	check_errors "passive"
	rxl=$(stat_val rx_large_packets); rxl=${rxl:-0}
	[[ "$rxl" -gt "$RXL0" ]] && ok "rx_large_packets +$((rxl-RXL0)) under passive traffic" \
		|| warn "rx_large_packets unchanged under passive traffic (frames may be small)"
	ok "passive mode: RX header validation clean under traffic"
fi

check_no_oops
check_no_lockup
ping_ok || die "ping broken at end of T31"
ok "T31 PASS (header validation clean; error counters flat)"
