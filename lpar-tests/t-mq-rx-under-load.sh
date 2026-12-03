#!/bin/bash
# Prove multi-queue inbound RX under load (bulk Δ + spread across queues).
# Requires lp7 → DUT iperf already running (see run-all Phase 2).
#
#   sudo IFACE=env9 PEER=192.168.100.2 ./t-mq-rx-under-load.sh
#   MQ_PROOF_RX=8 MIN_RX_DELTA=10000 MIN_ACTIVE_RX_QUEUES=2 ...
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

need_root
need_peer
iface_up
ping_ok

label=${1:-mq-rx-under-load}
# Tests that touch the peer's iperf3 (t31 starts a server there) or kill DUT
# listeners can leave no inbound flow; with AUTO_PEER_IPERF=1 re-establish it
# instead of failing the proof for the wrong reason.
ensure_auto_peer_iperf || true
prove_mq_rx_under_load "$label"
log "T-MQ-RX-UNDER-LOAD PASS"
