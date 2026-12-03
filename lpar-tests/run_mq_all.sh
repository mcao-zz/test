#!/bin/bash
# run_mq_all.sh — full MQ firmware suite (env9 / max_rx >= 2)
#
# Formerly run-all.sh (that name remains a compatibility wrapper).
#
#   0) Optional: reload ibmveth with dyndbg=+p (DYNDBG=1, default)
#   1) Quiet: smoke, t8, t12, t24, t22, t19, t26, t27, t29, t16, t23, t20
#   2) Interactive: start DUT iperf servers, prompt for lp7 clients,
#      prove bulk inbound + MQ RX spread under load
#   3) Heavy: re-prove MQ RX, t22 under RX, t14, re-prove, close/parallel/t28/-L
#      with MQ RX proofs between stages (lp7 clients must stay up)
#   4) Final MQ RX proof + ping
#
# Sibling suites:
#   ./run_rx_1_all.sh   — MQ firmware forced to ethtool -L rx 1 (not legacy)
#   ./run_legacy_all.sh — true non-MQ FW (max_rx == 1), e.g. net0
#
# Help:  ./suite-help.sh   or   ./run_mq_all.sh --help   (see SUITE-HELP.txt)
# Prefer lab.conf for IFACE/PEER/KO; one-shot knobs OK on the sudo line.
#
#   sudo EXTERNAL_IPERF=1 ./run_mq_all.sh
#   sudo SKIP_PARALLEL=1 T14_CYCLE=full ./run_mq_all.sh
#   ./run_mq_all.sh --external-iperf
#
# Quick knobs: SKIP_HEAVY SKIP_QUIET SKIP_PARALLEL STRESS_SECS T14_CYCLE
#   EXTERNAL_IPERF DYNDBG SIMPLE_IPERF CHECK_HEALTH LAB_FULL NONINTERACTIVE
# Full list: SUITE-HELP.txt
#
set -euo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)

# Accept CLI flags / KEY=VAL before sourcing (sudo-safe when passed as args).
while [[ $# -gt 0 ]]; do
	case "$1" in
		--external-iperf|-E)
			EXTERNAL_IPERF=1
			shift
			;;
		--help|-h|help)
			exec "$DIR/suite-help.sh" mq
			;;
	EXTERNAL_IPERF=*|IBMVETH_KO=*|IFACE=*|PEER=*|DYNDBG=*|SIMPLE_IPERF=*|SKIP_*=*|NONINTERACTIVE=*|MIN_*=*|MAX_NOBUF_DELTA=*|MAX_ERR_DELTA=*|MQ_*=*|IPERF_*=*|LAB_FULL=*|DUT_IP=*|RESTART_IPERF=*|CHECK_HEALTH=*|CHECK_MEM=*|MEM_GROW_MB=*|MEM_FAIL=*|HEALTH_FAIL=*|HEALTH_UNLOAD=*|T14_CYCLE=*|T2[0-9]_*=*|MC_CHECK=*|RX_CYCLE=*|DELAY=*|KMEMLEAK_SCAN=*|KERNEL_SRC=*|PREFLIGHT=*|EXPECT_KERNEL=*|CONTINUE_ON_FAIL=*|PARALLEL_MAX_ERR_DELTA=*|STRESS_SECS=*|HEAVY_ROUNDS=*)
			export "${1?}"
			shift
			;;
		--check-health|--check-mem)
			CHECK_HEALTH=1
			shift
			;;
		*)
			echo "unknown option: $1 (try --help)" >&2
			exit 1
			;;
	esac
done

# Remember CLI-provided gate knobs before env.sh applies hard defaults.
_CLI_MIN_RX_DELTA=${MIN_RX_DELTA-}
_CLI_RX_SAMPLE_SECS=${RX_SAMPLE_SECS-}
_CLI_MIN_ACTIVE_RX_QUEUES=${MIN_ACTIVE_RX_QUEUES-}
_HAD_CLI_MIN_RX_DELTA=${MIN_RX_DELTA+1}
_HAD_CLI_RX_SAMPLE_SECS=${RX_SAMPLE_SECS+1}
_HAD_CLI_MIN_ACTIVE_RX_QUEUES=${MIN_ACTIVE_RX_QUEUES+1}

# shellcheck source=env.sh
. "$DIR/env.sh"

: "${DYNDBG:=1}"
: "${SIMPLE_IPERF:=0}"
: "${EXTERNAL_IPERF:=0}"
: "${CHECK_HEALTH:=1}"
: "${CHECK_MEM:=0}"
# T14 mode (quick|full). Do NOT reuse RX_CYCLE — env.sh defaults that to the
# ethtool-L-cycle numeric list ("16 1 8 …"), which made "=quick" a no-op.
: "${T14_CYCLE:=quick}"
# Compat: if user set RX_CYCLE=quick|full on the sudo line, honor it for T14.
case "${RX_CYCLE:-}" in
	quick|full) T14_CYCLE=$RX_CYCLE ;;
esac
export T14_CYCLE
log "T14_CYCLE=$T14_CYCLE (set T14_CYCLE=full for exhaustive resize; RX_CYCLE stays L-cycle list)"
# CHECK_MEM is an alias for CHECK_HEALTH; CHECK_HEALTH=0 wins if set explicitly after
if [[ "$CHECK_MEM" = 1 ]]; then
	CHECK_HEALTH=1
fi
export CHECK_HEALTH
if [[ "$CHECK_HEALTH" = 1 ]]; then
	log "CHECK_HEALTH=1 — per-test + end-of-suite (mem/softnet/IRQ/dmesg); CHECK_HEALTH=0 to disable"
fi

# Lab already runs long-lived iperf server+client — do not manage iperf.
# Soft thresholds: env.sh sets MIN_RX_DELTA=10000; override unless CLI set them.
if [[ "$EXTERNAL_IPERF" = 1 ]]; then
	: "${RESTART_IPERF:=0}"
	: "${NONINTERACTIVE:=1}"
	if [[ -n "${_HAD_CLI_MIN_RX_DELTA:-}" ]]; then
		MIN_RX_DELTA="$_CLI_MIN_RX_DELTA"
	else
		MIN_RX_DELTA=100
	fi
	if [[ -n "${_HAD_CLI_RX_SAMPLE_SECS:-}" ]]; then
		RX_SAMPLE_SECS="$_CLI_RX_SAMPLE_SECS"
	else
		RX_SAMPLE_SECS=10
	fi
	if [[ -n "${_HAD_CLI_MIN_ACTIVE_RX_QUEUES:-}" ]]; then
		MIN_ACTIVE_RX_QUEUES="$_CLI_MIN_ACTIVE_RX_QUEUES"
	else
		MIN_ACTIVE_RX_QUEUES=1
	fi
	export EXTERNAL_IPERF RESTART_IPERF NONINTERACTIVE
	export MIN_RX_DELTA RX_SAMPLE_SECS MIN_ACTIVE_RX_QUEUES
	export IPERF=0
	log "EXTERNAL_IPERF=1 — skip iperf start/stop/restart; soft gate MIN_RX_DELTA=$MIN_RX_DELTA / ${RX_SAMPLE_SECS}s"
fi

# Soft under-load path for slow/lossy lab fabrics (still useful for close/-L/hfunc).
if [[ "$SIMPLE_IPERF" = 1 ]]; then
	: "${MIN_RX_DELTA:=20}"
	: "${RX_SAMPLE_SECS:=10}"
	: "${MIN_ACTIVE_RX_QUEUES:=1}"
	: "${IPERF_PORTS:=5201}"
	: "${MQ_PROOF_RX:=8}"
	# Multi-queue spread / T14 new-queue proofs need many flows — skip in simple mode.
	: "${SKIP_MQ_PROOF:=1}"
	: "${SKIP_T14:=1}"
	export MIN_RX_DELTA RX_SAMPLE_SECS MIN_ACTIVE_RX_QUEUES IPERF_PORTS MQ_PROOF_RX
	export SKIP_MQ_PROOF SKIP_T14 SIMPLE_IPERF
	log "SIMPLE_IPERF=1 — one-port load; soft gate; skip MQ-spread proofs and T14"
fi

need_root
need_peer
if [[ "${PREFLIGHT:-1}" = 1 ]]; then
	preflight_adapter mq || die "preflight failed on $IFACE (PREFLIGHT=0 skips it)"
fi
assert_peer_on_iface

log "Logs under $LOGDIR"
log "IFACE=$IFACE PEER=$PEER ROOT=$ROOT DYNDBG=$DYNDBG SIMPLE_IPERF=$SIMPLE_IPERF EXTERNAL_IPERF=$EXTERNAL_IPERF CHECK_HEALTH=$CHECK_HEALTH IBMVETH_KO=${IBMVETH_KO:-modprobe}"
log "MQ proof: MIN_RX_DELTA=$MIN_RX_DELTA / ${RX_SAMPLE_SECS}s, MIN_ACTIVE_RX_QUEUES=$MIN_ACTIVE_RX_QUEUES, MQ_PROOF_RX=$MQ_PROOF_RX"
log "See $ROOT/TEST-PLAN.txt / TEST-PLAN-DEEP-DIVE.txt"
[[ "${SKIP_T24:-0}" = 1 ]] || note_kernel_src

run() {
	local name=$1 rc=0
	shift
	log "######## START $name ########"
	if [[ "${CONTINUE_ON_FAIL:-0}" = 1 ]]; then
		# Keep going after a failing test so one red phase does not throw
		# away the rest of a 20-minute qualification run. Tests run as child
		# processes, so their die/exit only fails that step.
		"$@" || rc=$?
	else
		"$@"
	fi
	if [[ $rc -eq 0 ]]; then
		log "######## DONE  $name ########"
		_RUN_RESULTS+=("PASS  $name")
	else
		log "######## ${_C_RED}FAIL${_C_RST}  $name (rc=$rc) ########"
		_RUN_RESULTS+=("FAIL  $name (rc=$rc)")
		_RUN_FAILS=$(( _RUN_FAILS + 1 ))
		last_result_failed=1
	fi
	if [[ "${CHECK_HEALTH:-0}" = 1 ]]; then
		# A promoted health failure (HEALTH_FAIL=1) must not kill a
		# continue-on-fail run either; record it as this test's failure.
		if ! health_check_after "$name" && [[ "${CONTINUE_ON_FAIL:-0}" = 1 ]]; then
			_RUN_RESULTS+=("FAIL  $name (health)")
			_RUN_FAILS=$(( _RUN_FAILS + 1 ))
		fi
	fi
	return 0
}

# Per-test result tally, printed at the end. With CONTINUE_ON_FAIL=1 a failing
# step is recorded and the suite keeps running (still exits non-zero at the end).
_RUN_RESULTS=()
_RUN_FAILS=0
last_result_failed=0

cleanup() {
	stop_iperf_servers
	kmemleak_note_paused
}
trap 'cleanup; restore_state' EXIT

# Baseline before phase 0 so dyndbg reload growth is visible.
health_baseline_init

# ------------------------------------------------------------------
# Phase 00 — harness self-test (no hardware, no traffic)
#
# The per-queue wedge verdicts t32/t33 print are only worth anything if the
# detector cannot be fooled; t99 pins every known false-positive fixture (dead
# load generator, RSS-idle queue, -L geometry change, counter reset). Run it
# first so a red suite is not built on a broken detector.
# ------------------------------------------------------------------
if [[ "${SKIP_T99:-0}" != 1 ]]; then
	log "========== PHASE 00: HARNESS SELF-TEST =========="
	run t99-selftest bash "$DIR/t99-harness-selftest.sh"
fi

# ------------------------------------------------------------------
# Phase 0 — Debug module load (dyndbg=+p) before any tests
# ------------------------------------------------------------------
if [[ "$DYNDBG" = 1 ]]; then
	log "========== PHASE 0: DYNDBG MODULE LOAD =========="
	run dyndbg-load ensure_ibmveth_dyndbg
	# Avoid a second reload in lab-smoke (verify -D); keep verbose checks.
	export VERIFY_RELOAD=0
else
	log "DYNDBG=0 — skipping initial dyndbg reload (lab-smoke may still -D)"
	export VERIFY_RELOAD="${VERIFY_RELOAD:-1}"
fi

# ------------------------------------------------------------------
# Phase 1 — Functional / geometry (no harness-managed iperf required)
# ------------------------------------------------------------------
if [[ "${SKIP_QUIET:-0}" != 1 ]]; then
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "========== PHASE 1: FUNCTIONAL (lab iperf already up — do under-RX here; skip heavy dupes) =========="
	else
		log "========== PHASE 1: QUIET (no lp7 iperf — geometry/debug/reload only) =========="
	fi
	[[ "${SKIP_LAB:-0}" = 1 ]] || run lab-smoke "$DIR/lab-smoke.sh"
	[[ "${SKIP_SMOKE:-0}" = 1 ]] || run smoke "$DIR/smoke.sh"
	# T13: true legacy FW only (ethtool -l max RX == 1). Not SQ-on-MQ.
	if [[ "${SKIP_T13:-0}" != 1 ]]; then
		_max=$(max_rx)
		if [[ "$_max" -eq 1 ]]; then
			run t13-legacy bash "$DIR/t13-legacy.sh"
		else
			log "skip T13 (max_rx=$_max — MQ firmware; RX=1 ≠ legacy)"
		fi
	fi
	[[ "${SKIP_STATS:-0}" = 1 ]] || run t12-stats "$DIR/t12-stats-debugfs.sh"
	[[ "${SKIP_T24:-0}" = 1 ]] || run t24-qstats "$DIR/t24-qstats-abi.sh"
	# EXTERNAL_IPERF: one UNDER_RX coherence pass here; skip heavy re-run.
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		[[ "${SKIP_T22:-0}" = 1 ]] || \
			run t22-coherence env UNDER_RX=1 "$DIR/t22-stats-coherence.sh"
	else
		[[ "${SKIP_T22:-0}" = 1 ]] || run t22-coherence "$DIR/t22-stats-coherence.sh"
	fi
	[[ "${SKIP_T10:-0}" = 1 ]] || run t10-lifetime "$DIR/t10-stats-lifetime.sh"
	[[ "${SKIP_T11:-0}" = 1 ]] || run t11-debugfs "$DIR/t11-debugfs-geometry.sh"
	[[ "${SKIP_T25:-0}" = 1 ]] || run t25-fallback "$DIR/t25-mq-fallback.sh"
	[[ "${SKIP_STASH:-0}" = 1 ]] || run t8-stash "$DIR/t8-down-stash.sh"
	[[ "${SKIP_T17:-0}" = 1 ]] || run t17-down-irqs "$DIR/t17-down-no-live-irqs.sh"
	[[ "${SKIP_CHANNELS:-0}" = 1 ]] || run t19-channels "$DIR/t19-set-channels.sh"
	[[ "${SKIP_T26:-0}" = 1 ]] || run t26-tx-shrink "$DIR/t26-tx-shrink.sh"
	[[ "${SKIP_T27:-0}" = 1 ]] || run t27-reopen-rx-mode "$DIR/t27-reopen-rx-mode.sh"
	[[ "${SKIP_T29:-0}" = 1 ]] || run t29-jumbo-mq "$DIR/t29-jumbo-mq.sh"
	[[ "${SKIP_T32:-0}" = 1 ]] || run t32-open-fail-reset "$DIR/t32-open-fail-reset.sh"
	[[ "${SKIP_T30:-0}" = 1 ]] || run t30-netpoll-rx "$DIR/t30-netpoll-rx.sh"
	[[ "${SKIP_HCALL:-0}" = 1 ]] || run t16-hcall "$DIR/t16-hcall-deltas.sh"
	# T23 before T20: both reload; T23 checks probe Current RX while still down.
	[[ "${SKIP_T23:-0}" = 1 ]] || run t23-probe-real bash "$DIR/t23-probe-real-rx.sh"
	[[ "${SKIP_T20:-0}" = 1 ]] || run t20-reload "$DIR/t20-reload-restore-mq.sh"
	# close-sq / L-cycle: under EXTERNAL_IPERF, heavy close-mq + L-under-rx cover this.
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "EXTERNAL_IPERF=1 — skip phase-1 close-sq / L-cycle (heavy close-mq + L-under-rx)"
	else
		[[ "${SKIP_CLOSE_SQ:-0}" = 1 ]] || \
			run close-sq env RX=1 ROUNDS=10 IPERF=0 "$DIR/close-under-load.sh"
		[[ "${SKIP_L_CYCLE:-0}" = 1 ]] || run L-cycle env LOOPS=2 IPERF=0 "$DIR/ethtool-L-cycle.sh"
	fi
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		ok "phase 1 functional complete"
	else
		ok "quiet phase complete"
	fi
else
	log "SKIP_QUIET=1 — skipping phase 1"
fi

# ------------------------------------------------------------------
# Phase 2 — Inbound gate + MQ RX proof
# ------------------------------------------------------------------
if [[ "${SKIP_HEAVY:-0}" != 1 ]]; then
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "========== PHASE 2: INBOUND GATE (EXTERNAL_IPERF — prove lab traffic) =========="
	else
		log "========== PHASE 2: HEAVY GATE — start lp7 iperf NOW (not during quiet) =========="
	fi
	iface_up
	ping_ok
	kmemleak_pause
	prompt_start_inbound_iperf

	# ------------------------------------------------------------------
	# Phase 3 — Heavy under proven inbound MQ RX
	# ------------------------------------------------------------------
	log "========== PHASE 3: HEAVY (under proven inbound MQ RX) =========="

	# Gate already proved MQ; under EXTERNAL_IPERF phase 1 also did T22 under RX.
	if [[ "${EXTERNAL_IPERF:-0}" = 1 ]]; then
		log "EXTERNAL_IPERF=1 — skip mq-rx-pre / t22-rx (done in phase 1 + gate)"
	else
		[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
			run mq-rx-pre "$DIR/t-mq-rx-under-load.sh" pre-heavy

		[[ "${SKIP_T22:-0}" = 1 ]] || \
			run t22-coherence-rx env UNDER_RX=1 "$DIR/t22-stats-coherence.sh"
	fi

	# T14 under inbound: each -L step checks error Δ, bulk RX, new-queue traffic
	[[ "${SKIP_T14:-0}" = 1 ]] || \
		run t14-cycle env UNDER_RX=1 "$DIR/t14-rx-cycle.sh"
	# T14 ends at RX=1 — restore MQ and re-prove inbound still alive + spread.
	[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
		run mq-rx-post-t14 "$DIR/t-mq-rx-under-load.sh" post-t14

	[[ "${SKIP_CLOSE_MQ:-0}" = 1 ]] || \
		run close-mq env RX=8 ROUNDS="${HEAVY_ROUNDS:-20}" IPERF=0 \
			"$DIR/close-under-load.sh"
	[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
		run mq-rx-post-close "$DIR/t-mq-rx-under-load.sh" post-close-mq

	# Parallel: outbound optional; proof relies on inbound from lp7.
	[[ "${SKIP_PARALLEL:-0}" = 1 ]] || \
		run parallel env DURATION="${STRESS_SECS:-300}" IPERF=0 \
			"$DIR/parallel-stress.sh"
	[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
		run mq-rx-post-parallel "$DIR/t-mq-rx-under-load.sh" post-parallel

	[[ "${SKIP_T28:-0}" = 1 ]] || \
		run t28-mem-pressure "$DIR/t28-mem-pressure-rx.sh"
		[[ "${SKIP_T31:-0}" = 1 ]] || run t31-gso-headers "$DIR/t31-gso-headers.sh"
	[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
		run mq-rx-post-t28 "$DIR/t-mq-rx-under-load.sh" post-t28

	[[ "${SKIP_L_IPERF:-0}" = 1 ]] || \
		run L-under-rx env LOOPS=3 IPERF=0 "$DIR/ethtool-L-cycle.sh"
	[[ "${SKIP_MQ_PROOF:-0}" = 1 ]] || \
		run mq-rx-final "$DIR/t-mq-rx-under-load.sh" post-heavy-final

	ok "heavy phase complete (MQ RX under load proven)"
else
	log "SKIP_HEAVY=1 — skipping inbound gate + heavy phase"
fi

# ------------------------------------------------------------------
# Phase 4 — Cleanup + final ping
# ------------------------------------------------------------------
log "========== PHASE 4: CLEANUP =========="
stop_iperf_servers
ping_ok
check_no_lockup
[[ "${SKIP_KMEMLEAK:-0}" = 1 ]] || kmemleak_report
health_check_after "suite-end"
health_summary
health_unload_probe
[[ "${CHECK_HEALTH:-0}" = 1 ]] && log "Health log: $LOGDIR/health-check.log"

if [[ ${#_RUN_RESULTS[@]} -gt 0 ]]; then
	log "========== PER-TEST RESULTS (CONTINUE_ON_FAIL=${CONTINUE_ON_FAIL:-0}) =========="
	local_r=""
	for local_r in "${_RUN_RESULTS[@]}"; do
		log "  $local_r"
	done
	log "  --- ${#_RUN_RESULTS[@]} step(s), ${_RUN_FAILS} failed"
fi
if [[ "${_RUN_FAILS:-0}" -gt 0 ]]; then
	log "${_C_RED}SUITE FAILED${_C_RST}: $_RUN_FAILS step(s) failed — see $LOGDIR and the per-test list above"
	exit 1
fi

log "ALL REQUESTED TESTS PASSED — see $LOGDIR"
log "Deep-dive by patch: $ROOT/TEST-PLAN-DEEP-DIVE.txt"
