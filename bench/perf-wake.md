# Post-PR 8 Priority 1 wake-path profiling and changes

Scope: TODO Post-PR 8 Priority 1 (`async_wake` per-iteration latency and
throughput, watchdog/check audit, wake-to-callback and atomic-traffic
evaluation). Baseline is commit `d6ed6b9`; all measurements below are local
Linux x86_64 diagnostics on a shared host and are provisional, not CI or parity
evidence. This note preserves the pre-integration P1 evidence on `df271ba`;
integrated verification on main `d811174` is recorded in TESTING.md.

## Host and measurement caveat

- Host: AMD Ryzen AI 7 350, 16 logical CPUs, Linux x86_64.
- Other workers were active during measurement; `/proc/loadavg` was
  approximately `4.55 3.76 3.89` during the final diagnostic runs. Run-to-run
  variance is large, so medians and controlled variants are reported rather
  than single runs.
- Every workload spec matches the benchmark unless stated: 32 active handles,
  5000 iterations, seed `0x9e3779b97f4a7c15`.
- The diagnostics are Linux-only and run from the repository root with outputs
  under `zig-out/bin/`; no temporary files or external build paths are needed.

## What changed

1. `src/loop/snapshot.zig`: `take_handles` walks each active bitmap word once
   per cyclic range instead of restarting the tail scan after every active bit.
   The sparse async phase scan is now `words + active_handles` steps per budget
   while preserving cursor rotation, wrap, generation tags, partial last-word
   masking, and pending/active checks. The unused `next_active_in_range` helper
   was removed.
2. `src/loop/async_driver.zig`: `run_phase` still snapshots active async handles
   but rechecks `state_word == active` before swapping pending and calling the
   callback. Exposed loop-thread helpers such as `begin_close` and `abort_start`
   can change `state_word` before the hot record transitions, and an earlier
   callback in the same batch can invoke them on a peer handle; the atomic
   recheck keeps callback delivery limited to active handles.
3. `src/loop/drive.zig`: empty poll batches skip `process_events` only when no
   signal watcher is active or closing. Signal fallback pending collection is
   an empty-event side effect, so signal-active and signal-closing loops retain
   the slow path.
4. `src/platform/wake_gate.zig`: `exit_sleep` loads the state with `.seq_cst`
   first. The common wake-observed path observes `.notified`, preserves it, and
   returns without a failing `.seq_cst` CAS; the sleeping path still CASes
   `.sleeping` to `.awake` and handles a racing notification through the failed
   `.seq_cst` CAS. The producer `notify` swap and loop `enter_sleep` CAS remain
   `.seq_cst`, so the Store-Load lost-wakeup proof is unchanged. A deterministic
   test seam injects the producer notify between the load and CAS.
5. `tests/perf-test/workload_core_helpers.zig` and
   `tests/perf-test/workloads.zig`: `AsyncWakeControls` adds `timeout_ns` and
   `stall_helper` test controls. Unbounded blocking combinations (`.blocking`
   with `.watchdog = false`, regardless of `abort_check`) and a zero timeout are
   rejected with `error.InvalidArgument` before handle registration; the safe
   profiling equivalent for watchdog-free runs is `.drive = .bounded`. Defaults
   remain production blocking `loop.run`, watchdog timer, and abort check.
6. `bench/diagnostics/`: committed diagnostic drivers for phase, producer, gate,
   and controlled variant measurements. `build.zig` adds the opt-in
   `diagnostics` step and `-Ddiagnostics-optimize=safe|fast` (default `fast`),
   and `zig build check` compiles the diagnostic drivers on Linux targets.
   Producer instrumentation requires an explicit guarded root opt-in: a
   `tempus_profile` namespace carrying `tempus_diagnostic_profile_abi = 1` and
   the complete hook surface. Absent or unrelated root declarations named
   `tempus_profile` stay disabled and compile out completely
   (`tempus.async.profiling_enabled == false`). Profiling uses thread-local
   timing cursors and portable counters (64-bit atomics on 64-bit targets,
   spinlock-protected 64-bit totals on 32-bit targets) under a documented
   per-thread single-producer contract so concurrent senders cannot race.
   Phase profiling uses the existing cold `phase_hook`, and the gate driver
   uses only public `WakeGate` methods.
7. Deterministic tests cover sparse async rotation wrap/nonpending/partial-word
   cases, the async snapshot state recheck, empty-poll signal fallback on both
   Linux backends, the `exit_sleep` CAS-failure race, timeout/stall behavior for
   every safe control variant on both Linux backends, rejection of unsafe
   blocking controls, and absent/unrelated/valid guarded diagnostic root
   detection.

## Red/green regression coverage

The initial controlled-variant seam (`perf_workloads.AsyncWakeControls`) was
added red-first: before the type existed, the test build failed with
`error: root source file struct 'workloads' has no member named
'AsyncWakeControls'`. Final review follow-up adds deterministic tests that pin
each corrected failure mode: the async snapshot peer `abort_start` case fails if
`run_phase` drops its `state_word` recheck; the `WakeGate` race seam exercises
the failed `.seq_cst` exit CAS and asserts the racing `.notified` state is
preserved; controlled-variant tests assert `error.InvalidArgument` for unsafe
blocking-without-watchdog and zero-timeout controls and `error.Timeout` for
stalled helpers across every safe variant on epoll and io_uring; empty-poll
signal fallback tests assert callback delivery on both Linux backends with zero
ready events; and sparse async tests cover wrap, nonpending peers, and partial
last-word masks. The final green gate is the Debug and ReleaseSafe
`923 pass, 1 skip` result recorded below.

## Reproducible diagnostic commands

Build the drivers (ReleaseFast by default; add `-Ddiagnostics-optimize=safe` for
ReleaseSafe):

```sh
nix develop --no-update-lock-file -c zig build diagnostics
```

Phase attribution (one blocking `async_wake` workload per process):

```sh
./zig-out/bin/tempus-diagnostic-phase --backend=epoll --handles=32 --iterations=5000
./zig-out/bin/tempus-diagnostic-phase --backend=io_uring --handles=32 --iterations=5000
```

Producer send and async-phase-scan attribution (only this executable compiles in
the diagnostic clock hooks):

```sh
./zig-out/bin/tempus-diagnostic-producer --backend=epoll --handles=32 --iterations=5000
./zig-out/bin/tempus-diagnostic-producer --backend=io_uring --handles=32 --iterations=5000
```

WakeGate sequence microbenchmark (`enter_sleep -> notify -> exit_sleep ->
consume_awake` and `notify -> consume_awake`, 7 samples):

```sh
./zig-out/bin/tempus-diagnostic-gate --rounds=2000000 --samples=7
```

Controlled variant medians (rotates variant order each round; unsafe blocking
combinations are rejected by validation, and the watchdog-free profiling rows
use bounded nonblocking drives):

```sh
./zig-out/bin/tempus-diagnostic-variants --backend=epoll --rounds=7 --handles=32 --iterations=5000
./zig-out/bin/tempus-diagnostic-variants --backend=io_uring --rounds=7 --handles=32 --iterations=5000
```

## Phase and producer attribution

Phase hook timings include the diagnostic clock and hook calls; compare shares,
not absolute times. Medians of three runs per backend, totals over 5000
operations:

| Backend | Total ns | Poll ns | Completions ns |
| --- | ---: | ---: | ---: |
| epoll | 18,251,554 | 14,337,773 | 2,571,758 |
| io_uring | 15,329,223 | 12,414,699 | 2,085,508 |

Update-time, timer, idle, prepare, check, and close phases each summed to well
under 0.5 ms over the 5000 operations. The blocking poll wait dominates
(approximately 78-81% of measured totals); completions (async callback delivery
plus the helper ack wake) is the next largest segment.

Producer instrumentation around `Async.send` and the async phase scan also
includes diagnostic clock overhead. Medians of three runs per backend:

| Backend | send total pieces (cas / pending / wake / end ns) | phase scan (clear / take / resolve / dispatch ns) |
| --- | --- | --- |
| epoll | 319,248 / 263,755 / 2,671,967 / 267,242 | 221,576 / 526,549 / 235,539 / 2,436,929 |
| io_uring | 267,933 / 178,927 / 3,365,067 / 183,215 | 212,335 / 496,735 / 226,311 / 2,308,006 |

The producer `wake_fn` call dominates send cost (the eventfd write plus gate
and metrics atomics); state CAS, pending swap, and sender end accounting are
each a small fraction. In the async phase scan, `take_handles` and callback
dispatch dominate; clear and resolve are small, consistent with removing the
per-hit tail rescan.

WakeGate sequence microbenchmark (`--rounds=2000000 --samples=7`, picoseconds
per round, diagnostic clock around each full sample):

```text
gate rounds=2000000 samples=7 full_median_ps=13730 notify_consume_median_ps=8981
```

## Controlled variants: watchdog/check and blocking vs bounded

Rotated 7-round medians from `tempus-diagnostic-variants` (32 handles, 5000
iterations):

| Variant | epoll ops/s | epoll p50 ns | io_uring ops/s | io_uring p50 ns |
| --- | ---: | ---: | ---: | ---: |
| blocking, watchdog + check | 254,403 | 1743 | 298,423 | 1624 |
| blocking, no check | 267,037 | 1673 | 281,963 | 1713 |
| bounded, watchdog + check | 620,266 | 261 | 1,206,623 | 200 |
| bounded, no watchdog (check) | 640,101 | 250 | 1,144,369 | 210 |
| bounded, watchdog (no check) | 651,078 | 240 | 1,546,428 | 190 |
| bounded, neither | 647,972 | 241 | 1,642,203 | 200 |

Watchdog/check deltas vary with load, so there is no measured basis to remove
the production watchdog or abort check; they remain defaults. Bounded
nonblocking drives are substantially faster and lower latency than blocking
runs because they do not block in poll between turns; competitor harnesses
drive their loops nonblocking, which remains the main caveat in head-to-head
`async_wake` comparisons. Production `loop.run`, `.seq_cst` wake ordering,
timeout deadline checks, and callback fairness are unchanged.

## Earlier provisional ReleaseFast comparison context

Earlier paired timing runs from this worktree (recorded before the final review
fixes, against a locally built `d6ed6b9` baseline with the same pinned external
cache setup used by `scripts/bench_compare/`) observed epoll throughput median
`+6.3%` (range `-14.5%` to `+25.7%`) and io_uring throughput median `+3.7%`
(range `-12.4%` to `+16.0%`). The earlier `14,991-14,993` (epoll) and
`9,996-9,998` (io_uring) figures were Tempus loop backend counters
(`metrics.syscalls` in the bench JSON), not whole-process syscall counts.

Actual separate whole-process `strace -f -qq -c` passes for the ReleaseFast
`async_wake` workload (32 handles, 5000 iterations) on the final rebased tree
measured `23,245`, `24,385`, and `24,878` total syscalls for epoll (median
`24,385`) and `14,718`, `15,813`, and `16,050` for io_uring (median `15,813`).
These totals include process startup and teardown and are collected in separate
passes from timing:

```sh
strace -f -qq -c -- ./zig-out/bin/tempus-bench --section=backends \
  --workload=async_wake --backend=force_epoll
strace -f -qq -c -- ./zig-out/bin/tempus-bench --section=backends \
  --workload=async_wake --backend=force_io_uring
```

The same rebased-tree backend counters were `14,989-14,997` (epoll) and
`9,996-10,000` (io_uring) per 5000 operations. Backend counters are never
whole-process syscall counts. Treat the timing deltas as provisional historical
evidence; the reproducible drivers above and the hosted comparison in
`bench/README.md` are the current records.

## Verification commands actually run

Final verification after rebasing onto `df271ba` (Linux x86_64 Zig 0.17.1,
pinned Nix shell) ran:

```sh
nix develop --no-update-lock-file -c zig fmt --check .
nix develop --no-update-lock-file -c zig build
nix develop --no-update-lock-file -c zig build check
nix develop --no-update-lock-file -c zig build check -Dtarget=x86-linux-musl
nix develop --no-update-lock-file -c zig build check -Dtarget=arm-linux-musleabihf
nix develop --no-update-lock-file -c zig build test --summary all
nix develop --no-update-lock-file -c zig build diagnostics
nix develop --no-update-lock-file -c zig build bench-install -Dbench-optimize=fast
./zig-out/bin/tempus-diagnostic-phase --backend=epoll --handles=8 --iterations=256
./zig-out/bin/tempus-diagnostic-phase --backend=io_uring --handles=8 --iterations=256
./zig-out/bin/tempus-diagnostic-producer --backend=epoll --handles=8 --iterations=256
./zig-out/bin/tempus-diagnostic-producer --backend=io_uring --handles=8 --iterations=256
./zig-out/bin/tempus-diagnostic-gate --rounds=20000 --samples=3
./zig-out/bin/tempus-diagnostic-variants --backend=epoll --rounds=2 --handles=8 --iterations=256
./zig-out/bin/tempus-diagnostic-variants --backend=io_uring --rounds=2 --handles=8 --iterations=256
git diff --check
```

Compact wake trials completed all 256/256 operations with zero failures and
produced both backends' phase, producer, gate, and six-variant summaries. The
separate `strace` passes above are recorded in the earlier comparison context.
`zig build test --summary all` result: Debug `923 pass, 1 skip` and ReleaseSafe
`923 pass, 1 skip` (`1846/1848` total, 2 skipped). Linux `x86_64`,
`x86-linux-musl`, and `arm-linux-musleabihf` compile checks passed including the
diagnostic drivers. Native kqueue, Windows IOCP, and runtime cross-target suites
were not rerun on this Linux host; Linux epoll, io_uring, and shared
deterministic suites ran here.
