# HARNESS-CONTRACT.md

Shared interface between the per-queue wedge detector (`env.sh`) and the tests
that consume it (`t32`, `t33`, `t99`). Written because two people/sessions edit
these files. Change the contract here first, then the code, then `t99`.

## Frozen vocabulary (env.sh: rx_queue_report)

`rx_queue_report <base0> <base1> <now0> <now1>` prints `qid base_pk_delta
now_pk_delta status`. `base` = snapshots taken under the offered load *before*
the churn (which queues the flow mix actually reaches); `now` = the window being
judged. Snapshots come from `rx_qsnap`/`snapshot_rx_queue_stats`
(`qid irq rx_packets hw_drops alloc_fail`).

| status | meaning | may fail a test? |
|---|---|---|
| `moving` | irq or packets advanced in the window | no |
| `idle` | never moved in the baseline either (RSS never addressed it) | no |
| `STARVED` | moved in the baseline, flat now, **and** at least one other queue is moving | **yes** |
| `flat` | moved in the baseline, flat now, but *no* queue is moving | no — inconclusive |
| `gone` | absent from the window (device down, `ethtool -L` shrank the count) | no |
| `reset` | a counter went backwards (queue reallocated); delta meaningless | no |

**Only `STARVED` is evidence.** Everything else is a guard against fabricating
one. Do not add a new failure status without a fixture in `t99`.

## Mandatory guards before any queue verdict

1. **Baseline coverage** — `T32_QSEEN_MIN=0` / `REQ_MOVED=0` means *all* queues
   must have been moving. A reopen rehashes the RSS indirection table, so with
   fewer flows than queues a legitimately unaddressed queue looks starved.
   Needs a spread mix (~64-128 UDP tuples: `PEER_IPERF_PARALLEL` ×
   `IPERF_PORTS`, UDP so no TCP RTO after the flap).
2. **Empty snapshot** — `rx_snap_n <= 0` disables verdicts; never compare
   against a baseline that does not exist.
3. **Load generator alive** — `peer_traffic_alive`; a peer iperf that exited
   mid-round leaves every queue flat.
4. **Rate sanity** — window delivery must be >= baseline/4, else the offered
   load collapsed and every queue looks flat.
5. **Geometry** — `ethtool -L rx N` must be verified with `current_rx` after the
   call; a clamped request makes the cell mislabelled.
6. **Ping is not evidence** — a wedge needs the link untouched for
   `T32_GRACE_SECS`/`GRACE` (10 s); ICMP loss under an inbound flood is normal.

## Shared env.sh helpers (do not fork or rename)

| helper | contract |
|---|---|
| `_qstats_rx_packets` | `qid rx_packets` (legacy callers) |
| `_qstats_rx_q` | `qid rx_packets rx_hw_drops rx_alloc_fail` — attrs 8/13/12 |
| `snapshot_rx_queue_stats` | `qid irq rx_packets hw_drops alloc_fail` |
| `snapshot_rx_queue_activity` | `qid irq rx_packets` (irq + qstats only) |
| `rx_qsnap <file>` | snapshot to file, falls back to irq+packets without qstats |
| `rx_queue_report` | the verdict table above |
| `rx_snap_sum` / `rx_snap_n` | packet total / queue count of a snapshot file |
| `peer_traffic_alive` | generator pid still running |
| `ibmveth_variant` | `refill-work` / `pre-s2` / `s2-v2-or-arm-in-open` |

## Test ownership and outputs

- `t32-open-fail-reset.sh` — all-queue *and* queue wedge on churn; evidence in
  `$LOGDIR/t32-<tag>-<n>.{queues,drops,dmesg}`.
- `t33-rx-arm-refill.sh` — one cell row per kernel build, appended to
  `$LOGDIR/t33-matrix.txt`:
  `variant= kernel= iface= rx= mode= rounds= ok= queue_wedge= all_wedge= traffic= trusted=`
  (`mode=nochurn` is the null test: any `queue_wedge` there is a harness bug).
- `t99-harness-selftest.sh` — no hardware, no root, no traffic. **Must stay
  green before any result from t32/t33 is quoted.** Runs as Phase 00 of
  `run_mq_all.sh` (`SKIP_T99=1` to bypass).

## Known limits (say so when reporting)

- "poll never ran" is inferred (`irq +0 ∧ packets +0`), not observed. A
  per-queue `poll_calls` counter in `netdev_stat_ops` would make it direct.
- `rx_no_buffer`/`hw_drops` are only refreshed by a replenish (poll) and by
  `ifdown` → sample drops *after* ifdown, never during a wedge.
- "All queues flat" is an inference that load is still offered; guards 3/4
  mitigate, the `nochurn` null test is the mitigation of last resort.
