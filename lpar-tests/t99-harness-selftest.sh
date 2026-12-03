#!/bin/bash
# T99 — self-test for the per-queue wedge detector (no hardware, no root, no peer)
#
# The whole point of t32/t33 is that a "wedged queue" verdict can be trusted, so
# every state the detector can be fooled by is pinned here as a fixture:
#
#   1  healthy, everything moving                     -> no wedge
#   2  load generator died, every queue flat          -> no wedge (inconclusive)
#   3  baseline never moved (traffic never spread)    -> no wedge (all idle)
#   4  ethtool -L shrank 8 -> 4 mid-round             -> no wedge (gone, not starved)
#   5  per-queue counters reset / reallocated         -> no wedge (reset)
#   6  one queue flat, siblings delivering            -> WEDGE on exactly that queue
#   7  three queues flat, siblings delivering         -> WEDGE on exactly those
#   8  queue idle in the baseline, flat now           -> no wedge (RSS never used it)
#
# Run it after touching env.sh or either test:
#   ./t99-harness-selftest.sh
#
# Exit status 0 = detector agrees with every fixture; non-zero = false positive
# (a wedge reported where there is none) or false negative (a real wedge missed).
set -uo pipefail
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$DIR/env.sh"

T=$(mktemp -d /tmp/t99.XXXXXX)
trap 'rm -rf "$T"' EXIT
FAILS=0
PASSES=0

# snap <file> "<qid irq packets hw_drops alloc_fail>" ... one line per queue
snap() {
	local f="$T/$1"
	shift
	printf '%s\n' "$@" >"$f"
}

# expect <name> <expected-starved-ids|"none"> <b0> <b1> <n0> <n1>
expect() {
	local name=$1 want=$2 got
	got=$(rx_queue_report "$T/$3" "$T/$4" "$T/$5" "$T/$6" |
		awk '$4 == "STARVED" { printf "%s ", $1 }')
	got=${got% }
	if [[ "$want" = none ]]; then
		if [[ -z "$got" ]]; then
			PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$name"
		else
			FAILS=$((FAILS + 1)); printf '  FAIL %s: FALSE POSITIVE, flagged queue(s) [%s]\n' "$name" "$got"
		fi
	else
		if [[ "$got" = "$want" ]]; then
			PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$name"
		else
			FAILS=$((FAILS + 1)); printf '  FAIL %s: wanted starved [%s], got [%s]\n' "$name" "$want" "$got"
		fi
	fi
}

q8() { # all 8 queues, given per-queue irq and packets
	printf '%s\n' \
		"0 $1 $2 0 0" "1 $1 $2 0 0" "2 $1 $2 0 0" "3 $1 $2 0 0" \
		"4 $1 $2 0 0" "5 $1 $2 0 0" "6 $1 $2 0 0" "7 $1 $2 0 0"
}

printf '=== t99: per-queue wedge detector fixtures ===\n'

# Baseline: all 8 queues carry traffic (1000 -> 6000 packets).
mapfile -t B< <(q8 60 6000)
mapfile -t B0< <(q8 10 1000)
snap b0 "${B0[@]}"
snap b1 "${B[@]}"

# 1 healthy
mapfile -t N< <(q8 160 26000)
snap n1 "${N[@]}"
expect "1 healthy, all queues moving" none b0 b1 b1 n1

# 2 generator died: nothing moves at all (one stray packet on every queue)
mapfile -t D< <(q8 60 6000)
snap dead0 "${D[@]}"
snap dead1 "${D[@]}"
expect "2 load generator died (all flat)" none b0 b1 dead0 dead1

# 3 baseline never proved spread (no traffic before the churn either)
mapfile -t Z< <(q8 0 0)
snap z0 "${Z[@]}"
expect "3 no baseline movement (traffic never spread)" none z0 z0 b1 n1

# 4 ethtool -L shrank 8 -> 4: queues 4..7 do not exist any more
snap shrunk0 "0 60 6000 0 0" "1 60 6000 0 0" "2 60 6000 0 0" "3 60 6000 0 0"
snap shrunk1 "0 160 26000 0 0" "1 160 26000 0 0" "2 160 26000 0 0" "3 160 26000 0 0"
expect "4 queue count shrank mid-round (gone)" none b0 b1 shrunk0 shrunk1

# 5 counters reset on q1 after reallocation (delta goes backwards)
snap rst0 "0 60 6000 0 0" "1 5 100 0 0" "2 60 6000 0 0" "3 60 6000 0 0" \
	"4 60 6000 0 0" "5 60 6000 0 0" "6 60 6000 0 0" "7 60 6000 0 0"
snap rst1 "0 160 26000 0 0" "1 5 90 0 0" "2 160 26000 0 0" "3 160 26000 0 0" \
	"4 160 26000 0 0" "5 160 26000 0 0" "6 160 26000 0 0" "7 160 26000 0 0"
expect "5 per-queue counters reset" none b0 b1 rst0 rst1

# 6 one genuine wedge: q5 flat while the others deliver
snap w5 "0 160 26000 0 0" "1 160 26000 0 0" "2 160 26000 0 0" "3 160 26000 0 0" \
	"4 160 26000 0 0" "5 60 6000 0 0" "6 160 26000 0 0" "7 160 26000 0 0"
expect "6 one queue starved" "5" b0 b1 b1 w5

# 7 three wedges
snap w357 "0 160 26000 0 0" "1 160 26000 0 0" "2 160 26000 0 0" "3 160 26000 0 0" \
	"4 160 26000 0 0" "5 60 6000 0 0" "6 60 6000 0 0" "7 60 6000 0 0"
expect "7 three queues starved" "5 6 7" b0 b1 b1 w357

# 8 queue 6 never carried traffic in the baseline (RSS) and is flat now
snap bq6_0 "0 10 1000 0 0" "1 10 1000 0 0" "2 10 1000 0 0" "3 10 1000 0 0" \
	"4 10 1000 0 0" "5 10 1000 0 0" "6 10 1000 0 0" "7 10 1000 0 0"
snap bq6_1 "0 60 6000 0 0" "1 60 6000 0 0" "2 60 6000 0 0" "3 60 6000 0 0" \
	"4 60 6000 0 0" "5 60 6000 0 0" "6 60 1000 0 0" "7 60 6000 0 0"
expect "8 queue idle in baseline (RSS) is not starved" none bq6_0 bq6_1 b1 n1

printf '=== %d passed, %d failed ===\n' "$PASSES" "$FAILS"
[[ "$FAILS" -eq 0 ]] || exit 1
