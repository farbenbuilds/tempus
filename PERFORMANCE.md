# tempus Performance Design Guide

This is a targeted design guide for performance work in tempus. M0-M13 are
implemented and verified on combined `main` `2f7ff24` (PR #70), and the M14
hardening tree is merged (PR #72/#73/#74/#75/#76/#77 plus Python
release/benchmark scripts, unittest tests, and package validation); PR #76
passed all 31 hosted checks. Merged PR
#77 adds bounded sparse loop scans and pending stream/completion liveness
tracking in `src/loop/stream_driver/liveness.zig` and `tests/loop-test/`, with
layout entries in `tests/check-test/layout_test.zig`. Per-run
verification evidence, merged PR results, and historical `/bench` runs live in
[TESTING.md](TESTING.md). The M13 measurements below are the recorded basis for
performance claims; the Global Parity Gate remains partially open for external
throughput, latency, RSS, and kernel syscall-count gaps before M17 migration.
`0.1.0` is unreleased; M15 is policy-gated, and M16, examples, and M17
downstream migration remain planned or future. The M14 slice adds no new parity
claims; a diagnostic external rerun on native Linux, including separate
whole-process `strace` counts, is recorded after the historical M13 results and
does not replace them. On that host every Tempus-versus-reference row failed at
least one threshold; the historical `2f7ff24` WSL2 run remains without external
syscall counts because `strace` was unavailable there. Later sections record
the PR #82-#85 cross-thread wakeup optimization, the hosted `ubuntu-24.04`
ReleaseFast head-to-head comparison (final refreshed charts and table in
[bench/README.md](bench/README.md) at PR #97 `a6145b9` from run `53260651276`
at `07c173b`; historical run `53169994833` and PR #89 `d84a213` remain
recorded below), local Priority 1 wake-path diagnostics in
[bench/perf-wake.md](bench/perf-wake.md), Priority 2 persistent epoll and
Priority 3 io_uring/optional-feature evidence in
[bench/perf-epoll.md](bench/perf-epoll.md) and
[bench/perf-ring.md](bench/perf-ring.md), and Priority 4 RSS capacity
diagnostics in [bench/perf-rss.md](bench/perf-rss.md). Merged PR #92
(`82207c0`), #93 (`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96
(`07c173b`) each recorded 31 checks passed and 2 skipped on final heads; run
`53260651276` passed both compare and refresh jobs and PR #97 (`a6145b9`,
`[skip ci]`) merged the refreshed charts after `report.py --check` on the
downloaded artifact. None of these results declares the Global Parity Gate
passed. The comparison tooling also includes pinned prothegee/zix
`22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed` as a TCP/UDP competitor in
`scripts/bench_compare/harnesses/zix_*.zig`: measured `tcp_echo` and
`udp_exchange` preserve the full requested pair count with per-pair quotas on
one `.URING` server worker and one nonblocking client loop, an io_uring
capability probe runs outside the timed region with `probe_ns`/`setup_ns`
reported separately, and both runtime fallback warnings and traced-pass fallback
records are detected so epoll fallback is never labelled `io_uring`. The
generated report labels the unavoidable topology/affinity difference (one
in-process pinned server worker and shared endpoint versus one unpinned loop
thread with per-pair endpoints) and treats zix rows as not directly
rank-comparable; no ranking is claimed. Four absent public zix primitives emit
explicit skipped records. Generated results remain owned by the hosted refresh
workflow.
See [TESTING.md](TESTING.md) for per-run counts and guard notes. libuv is an API
semantics guide only; it is not an implementation template, and design choices
are optimized for Zig rather than C or ABI parity. No source is copied, vendored,
or linked. All library code is pure Zig 0.17.1 using only the Zig standard
library and native OS interfaces. No third-party libraries are allowed,
including in tests and examples. Development tools stay separate from the
library.

## Workflow and Evidence

Every implementation, feature, or performance change starts with a deterministic
failing test for the intended reason. Make the minimal change that fixes it,
refactor with the suite green, and rerun the focused test plus the full suite in
Debug and ReleaseSafe. No optimization lands before its test. No benchmark claim
is made until the benchmark exists and runs in this tree.

## Execution Model Constraints

Prefer a caller-supplied `std.Io`, typically `std.Io.Threaded`, over creating a
second pool. `std.Io.async` may execute immediately on the caller under
saturation, including on the loop thread, so never rely on it to offload blocking
loop work. Required concurrency uses `std.Io.concurrent` with
`error.ConcurrencyUnavailable` treated as backpressure before acceptance.
`concurrent_limit` belongs to `std.Io.Threaded.InitOptions`, not to
`std.Io.concurrent`; for another caller-supplied executor, Tempus enforces its
own admission bound. Keep loop-thread completion, cancellation, and lifetime
semantics unchanged: accepted-request and close callbacks run exactly once on the
loop thread on a later turn, observer and timer callbacks may repeat within
budgets, and buffers stay borrowed until the callback even after cancellation.

## Data-Oriented Design

- Separate hot per-iteration paths from cold setup: keep registration, error
  mapping, close draining, and diagnostics off the poll-to-callback path.
- Prefer contiguous batches over pointer chasing. Process completions, ready
  events, and timers from arrays of records, and use SoA layout where measured
  hot loops benefit. Do not apply layout changes without measurement.
- Keep caller-owned handles and requests at stable addresses; reference them from
  dense indexes into loop-owned arrays rather than scattering cold metadata
  across them.
- Use generation counters beside dense slots so stale or reused indexes fail
  deterministically instead of aliasing a new object.
- Give hot loop-owned fields and per-thread state explicit alignment, and keep
  independently written completion or control fields off the same cache line to
  avoid false sharing. Prove offsets with comptime assertions.
- No per-request allocation is a Tempus goal; caller-supplied `std.Io` futures
  may allocate internally. Never grow a queue without a bound and never busy-wait.
  Prefer embedded intrusive links and bounded queue capacity with typed rejection
  errors. When a ready-event batch cannot be posted because the completion queue
  is full, retain the unprocessed events in loop-owned bounded storage, drain
  queued completions first, and retry them before the next poll instead of
  dropping or spinning. Reserve completion capacity for target and optional
  cancel callbacks under the queue lock before destructive backend work, roll it
  back on error, and commit contiguous pairs under the lock.
- M5 observers and async use contiguous loop-owned state too: rotating phase
  cursors snapshot bounded handle batches, recheck state before each callback,
  and poll registrations carry generation-tagged tokens for stale-event rejection.
  Poll rearm retries `QueueFull`/`Busy` within a bound and rolls back exhausted
  slots; async sender accounting coalesces repeated sends into one pending wake,
  returns typed backpressure at sender saturation, and delivers a bounded
  completion-phase batch. Layout or throughput claims still await measurement.

## Functional State Transitions

Write loop, request, and handle transitions as pure functions from current state
to next state plus an explicit list of loop-side effects: poll registration,
close, post to the loop, or callback delivery. Separate deciding a transition
from executing its effects. This makes cancellation, close ordering, and overload
deterministic and testable with a fake backend and injected clock, and keeps
state machines iterative with bounded loops. Explicit operation cancellation
uses a distinct caller-owned cancel request; the target callback runs before the
cancel callback and both settle before handle release and close. Loop-side
effects run only on the loop thread. Executor tasks execute blocking work without
holding internal locks and may post a completion and wake the poller across
threads; that worker posting and wake is not a loop effect, and callbacks still
run on a later loop turn.

## SIMD for Asynchronous I/O

Vectorization targets measured hotspot candidates only: byte scanning and framing
in stream paths, checksum or length validation, copying and scatter/gather, and
address or endpoint comparison. Do not add SIMD where I/O latency dominates.

- Start with a portable scalar oracle as the correctness definition. Express the
  SIMD path as a checked alternative with identical results, including empty
  input, partial vectors, and unaligned boundaries.
- Handle vector tails explicitly and verify alignment before vector loads. Never
  read past caller buffer length.
- Gate vector code by comptime ISA checks with a portable scalar fallback. Cover
  x86_64, aarch64 (with 32-bit ARM where supported), and riscv64. No
  architecture-specific assembly in the baseline; use Zig `@Vector` types and
  builtins available in Zig 0.17.1.
- Keep behavior identical across targets: a missing instruction must select the
  scalar path, not change semantics.

## Tests Before Benchmarks

1. Add deterministic differential tests first, comparing the scalar oracle and
   vector path over fixed seeds, boundary lengths, alignments, and tails. A
   failing differential test must fail for the intended reason.
2. Only after behavior is proven, benchmark in this tree. Measure throughput,
   tail and average latency, allocation count, and memory footprint under the
   real input shapes. Report methodology, inputs, and targets alongside numbers.
   For fair comparison against references, benchmark `zio.ev` through its
   callback layer and `libxev` in separate harnesses.
3. Adopt a change only when measured results justify it. Reject unmeasured,
   regressive, or complexity-increasing changes. Keep the scalar path as the
   correctness reference.

## Linux io_uring Comparison

- Backend selection rules live in [CODING_CONVENTION.md](CODING_CONVENTION.md)
  and correctness scenarios in [TESTING.md](TESTING.md): OS selection is
  comptime, backend probing is per loop at init, an explicitly forced ring
  fails typed when unavailable, and there is no live switch or replay.
- Keep SQ/CQ submission and completion batches bounded, drain fairly, apply
  backpressure, and keep request, fd, and buffer storage stable until the
  terminal target CQE, including cancellation and multishot `F_MORE` sequences.
- Registered files/buffers and multishot accept/recv remain opt-in and
  capability-gated, disabled by default, with no kernel-version assumptions;
  enabling them by default requires measurement on the host. Before any speed
  claim, benchmark with fixed seeds against forced epoll: uWebZockets parity,
  throughput, p99 latency, CPU time, syscall counts, and memory footprint under
  identical workloads. No speed claim is made before recorded results.

## M16 candidate comparisons

Apply M13 after correctness. Compare the mutex and slot scan with intrusive MPSC and free-index candidates
at matched producer counts, slot occupancy and batch budgets. Report throughput, tail latency, contention,
slot probes, wake calls, memory per node and slot, and allocation counts. Keep the baseline if gains do
not justify complexity. Verify guard elision and frame layout with actual sizes, including alignment.
Measure staging and shard ping-pong under saturation and idle recovery. Separate caller setup and std.Io
costs from Tempus hot paths. Allocator names alone cannot establish allocation behavior.
M17 owns the external uWebZockets parity gate.

## Verification

Documentation-only checks are `git diff --check`,
`pre-commit run --all-files`, relative link resolution, 120 columns and no emoji.
Documentation has no line-count limit. Keep imported skills unchanged.
Once implementation exists, follow the gates in
`CONTRIBUTING.md` and `TESTING.md`.

M14 measurement validation is `tests/perf-test/validator.zig`, a pure validator
for benchmark records. It rejects workload failures, incomplete operations,
unexpected byte counts, post-init Tempus allocations, leaked live bytes after
deinit, and batch maxima exceeding configured limits; `validator_cases.zig` and
`tests/perf-test/perf_gate_test.zig` exercise the accept and rejection cases.
`bench/parity.zig` calls the validator for every emitted measurement record
before output, computing expected bytes for `tcp_echo`/`udp_exchange` as
`2 * iterations * payload_len` and zero for the other workloads and checking
timer, completion, ready, and close batch maxima against `bench_loop_config()`.
Both `zig build bench` and `zig build check` compile the validator-backed
benchmark path; local runs exited 0 with validation enabled.

The manual/`/bench` workflow in `.github/workflows/bench.yml` is configured with
workflow-level `permissions: {}` and runs only on `main` with trusted checkout
at `github.sha`: an exact `/bench` pull request comment from a user with current
`admin` or `write` permission on an open pull request, or a manual
`workflow_dispatch` with a `pr` input, resolves and pins a full 40-char head
SHA using `scripts/bench_authorize.py`. The authorization job has `contents:
read` and `pull-requests: read`; the benchmark job has `contents: read` only,
checks out the pinned revision, verifies the SHA, runs `zig build bench >
bench-results.txt`, requires nonempty output, and uploads
`bench-results-<pr>-<sha>` with 7-day retention. The comment job has
`contents: read` and `pull-requests: write`, checks out trusted code at
`github.sha`, and uses `scripts/bench_report.py` to validate the PR number,
revision, and artifact URL and post a link rather than escaped benchmark
output. Original live PR #74 `workflow_dispatch` and issue-comment `/bench`
runs remain historical in [TESTING.md](TESTING.md); refactored `/bench` run
`53107901809` on PR #78 head `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed
`authorize`, `bench`, and `comment`, with artifact
`bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6` carrying 12 backend
and 6 parity records and zero failures. Run IDs, artifact record results, and
the SIMD record note live there. A passing workflow run is not a parity pass.
Packaging and release
checks (`zig build package`, `zig build verify-release`, and optional matching
tag verification) are documented in [CONTRIBUTING.md](CONTRIBUTING.md), with
developer-only Python unittest validation and clean package-subset tests in
`scripts/test_verify_release.py` and benchmark script tests in
`scripts/test_bench_authorize.py`/`scripts/test_bench_report.py`; the scripts
and tests are excluded from fetch and not needed to build the library or run
`zig build test`; version `0.1.0` is unreleased.

## M13 Measured Results (main `2f7ff24`)

M13 PRs merged on `main`: PR #66 (`0853285`) scalar-oracle stream/UDP SIMD
kernels with differential tests; PR #67 (`8c1ef23`) layout proofs, hot-path
counters, and perf gates; PR #68 (`c2893bc`) Linux backend parity tests and the
zero-dependency benchmark suite; PR #69 (`2bc3f3e`) loop-thread wake-syscall
elimination and small-part SIMD fixes; PR #70 (`2f7ff24`) empty handle-kind scan
skipping, O(1) per-kind active/closing counts, and io_uring userspace CQ reap
accounting. The benchmark suite lives in `bench/{main,harness,simd_bench,parity}.zig`
and runs with `zig build bench` (options `-Dbench-section=all|simd|backends|parity`,
`-Dbench-workload=<name>`, `-Dbench-backend=auto|force_epoll|force_io_uring`);
`zig build check` compiles the `bench/` executable on all 21 cross targets,
including compile-only `arm-linux-musleabihf`.

### Host, flags, and methodology

- Host: AMD Ryzen AI 7 350 8C/16T x86_64 AVX2; WSL2 Linux
  `6.18.40.1-microsoft-standard-WSL2`; Zig 0.17.1; `ReleaseSafe`; fixed seed
  `0x9e3779b97f4a7c15` (11400714819323198485).
- Benchmark process isolation: one fresh process per workload; each backend and
  SIMD cell is the median of 3 isolated runs unless noted. Every workload
  reports completed ops, bytes, failures, throughput, p50/p99 latency, CPU time,
  post-init Tempus allocations, live bytes after deinit, and per-process peak
  RSS (`VmHWM`). All recorded Linux backend runs had `failures=0`,
  `alloc_calls=0`, and `live_bytes_after_deinit=0`.
- SIMD table: 5-trial alternating-order median scalar versus vector comparison
  (37 records across 64/1024/16384-byte stream inputs and 8/16/128-byte UDP
  inputs), `active_isa=x86_avx2`, `active_width=32`.
- External comparison: strictly external harnesses in WSL outside the
  repository against pinned libxev
  `a8090ddf385af40c05c1d24c202646eaeed23ec8` and lalinsky/zio
  `732606d7bba70570f9482ea481b1d83f569937aa` (`zio.ev` callback layer),
  ReleaseSafe, Zig 0.17.1, 3 fresh isolated processes per workload, medians.
  No repository file was modified by those harnesses.
- `strace` was unavailable in WSL Ubuntu-24.04, so external kernel syscall
  counts were not measured and are not fabricated. `libxev` `Loop.init` takes
  no allocator (`alloc_calls` reported null); `zio.ev` and tempus both report
  `0` post-init allocations. Pinned libxev `--backend=epoll` selected and
  compiled the same generic harness and completed `timer_churn` and
  `async_wake`, but `tcp_echo`, `udp_exchange`, `cancellation`, and
  `close_drain` hit the harness timeout because pinned libxev epoll
  cancel/stop_completion on fd completions does not deliver `error.Canceled` to
  the target callback. `zio.ev` uses completion cancellation for `close_drain`
  without handle-close callbacks; tempus elapsed includes handle close-drain.
- `src/core/layout.zig` proves ABI-aware sizes, alignments, offsets, and
  cache-line separation for M1-M5 hot records through comptime assertions;
  `src/loop/metrics.zig` holds zero-allocation `BackendCounters`,
  `TimerCounters`, `LoopCounters`, and `Snapshot`/`delta` values. Counters and
  layout proofs are verified by `tests/perf-test/perf_gate_test.zig`,
  `tests/check-test/m13_perf_surface_test.zig`, and
  `tests/loop-test/kind_count_test.zig`, not asserted from wall-clock guesses.
- PR #70 fixed io_uring reap accounting so ready CQEs are reaped in userspace
  and `reap_syscalls` is 0 when no extra reap syscall is needed. Backend syscall
  accounting is verified in `tests/perf-test/perf_gate_test.zig` and
  `src/platform/io_uring.zig`: `io_uring` reports
  `syscalls = submit_syscalls + reap_syscalls + wake_syscalls`, where
  `poll_syscalls` is the derived subset of `submit_syscalls + reap_syscalls`
  issued during `poll()` (including `0` `reap_syscalls` when CQEs drain from
  the userspace mmap); `epoll` reports
  `syscalls = poll_syscalls + register_calls + update_calls + unregister_calls
  + cancel_calls + finish_calls + wake_syscalls`, counting unregister, cancel,
  and finish `epoll_ctl` syscalls plus `eventfd` wake writes and drain reads.

### SIMD scalar versus AVX2 (`2f7ff24`)

Speedup is scalar ns/op divided by vector ns/op from the 37-record table; `copy`,
`gather`, and `scatter` include the PR #69 small-copy fast path that removed the
PR #68 `gather@64`/`scatter@64` regressions.

| Kernel | 64 B | 1024 B | 16384 B | Notes |
| --- | ---: | ---: | ---: | --- |
| `find_byte` | 12.82x | 19.43x | 18.77x | stream scan |
| `find_delimiter` | 13.55x | 20.39x | 17.97x | stream framing |
| `find_crlf` | 11.48x | 8.67x | 18.25x | stream framing |
| `validate_byte_range` | 11.04x | 20.48x | 19.07x | stream validation |
| `validate_header` | 11.24x | 18.92x | 18.64x | stream validation |
| `checksum32` | 3.29x | 7.71x | 8.05x | checksum |
| `validate_checksum` | 2.66x | 7.31x | 7.88x | checksum |
| `copy` | 8.23x | 16.06x | 13.44x | copy with tails |
| `gather` | 1.27x | 7.86x | 14.59x | small-copy fast path |
| `scatter` | 1.27x | 7.25x | 14.38x | small-copy fast path |

UDP endpoint/address kernels in the same 37-record run:

| Kernel | Input bytes | Speedup | Notes |
| --- | ---: | ---: | --- |
| `endpoint_match` | 16 | 1.29x | vector compare |
| `endpoint_match` | 128 | 1.78x | vector compare |
| `endpoint_match_batch` | 16 | 1.15x | batch compare |
| `endpoint_match_batch` | 128 | 1.77x | batch compare |
| `endpoint_equal` | 8 | 0.95x | flagged regressed; 0.98-1.14 ns/op noise band |
| `address16_equal` | 16 | 1.00x | parity |
| `dns_address_equal` | 16 | 1.00x | parity |

`endpoint_equal` showed 0.9453x in the `2f7ff24` single-pass table and 1.001x
in the PR #70 run; both scalar and vector paths sit at ~0.98-1.14 ns/op, within
sub-0.1 ns measurement noise, and the scalar oracle remains the correctness
reference. `tests/simd-test/differential_test.zig` and `simd_cases.zig` verify
the scalar oracle and gated vector paths agree over fixed seeds, empty, tail,
unaligned, and boundary lengths before benchmarking.

### Linux forced epoll versus forced io_uring (`2f7ff24`)

Isolated per-workload processes, median of 3 runs, all with `failures=0`,
`alloc_calls=0`, and `live_bytes_after_deinit=0`. p50/p99 in microseconds; CPU in
milliseconds; RSS in KiB; `syscalls` and `wake_sys` are Tempus internal counters.

| Workload (spec) | Backend | ops/s | p50 us | p99 us | CPU ms | RSS KiB | syscalls | wake_sys |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `timer_churn` (256 h, 10k it) | io_uring | 5,137,228 | 41.05 | 100.27 | 1.91 | 3040 | 1 | 0 |
| `timer_churn` (256 h, 10k it) | epoll | 4,937,247 | 43.49 | 104.21 | 1.99 | 3036 | 157 | 0 |
| `async_wake` (32 h, 5k it) | io_uring | 12,928 | 38.93 | 97.93 | 367.69 | 3832 | 15,001 | 10,000 |
| `async_wake` (32 h, 5k it) | epoll | 13,915 | 36.14 | 86.60 | 333.05 | 3824 | 15,001 | 10,000 |
| `tcp_echo` (16 pairs, 2k, 1 KiB) | io_uring | 68,783 | 208.86 | 353.58 | 28.52 | 3040 | 252 | 0 |
| `tcp_echo` (16 pairs, 2k, 1 KiB) | epoll | 44,031 | 326.45 | 516.79 | 44.50 | 3028 | 8,348 | 0 |
| `udp_exchange` (16 pairs, 5k, 512 B) | io_uring | 78,783 | 187.64 | 541.62 | 62.18 | 3040 | 627 | 0 |
| `udp_exchange` (16 pairs, 5k, 512 B) | epoll | 57,380 | 261.00 | 460.96 | 85.28 | 3036 | 20,659 | 0 |
| `cancellation` (64 h, 2k it) | io_uring | 558,788 | 88.85 | 413.75 | 3.51 | 3044 | 32 | 0 |
| `cancellation` (64 h, 2k it) | epoll | 312,046 | 166.26 | 678.65 | 6.29 | 3036 | 4,032 | 0 |
| `close_drain` (64 h, 1k it) | io_uring | 1,570,144 | 17.48 | 57.62 | 0.62 | 3044 | 1 | 0 |
| `close_drain` (64 h, 1k it) | epoll | 1,643,253 | 17.72 | 29.85 | 0.60 | 3036 | 16 | 0 |

PR #70 loop changes removed redundant loop-thread wake syscalls
(`timer_churn` io_uring wake_sys 0, syscalls 1; `tcp_echo`/`udp_exchange`/
`cancellation`/`close_drain` io_uring wake_sys 0) and skipped empty handle-kind
scans using O(1) active/closing per-kind counts. `async_wake` still pays
`wake_sys=10,000` for cross-thread wake round trips. Counters show
`max_completion_batch=32`/`64`, `max_ready_batch=16`/`32`/`64`,
`max_timer_batch=64`, and bounded timer sift depths (`max_sift_down=7` for the
256-handle timer churn), matching the configured batch budgets and O(log n) heap
timer operations; the current timer design merges these with an O(1) intrusive
immediate FIFO under strict age-relative deadline/sequence ordering.

### External libxev and zio.ev comparison

`tempus` rows use `2f7ff24` `io_uring` metrics from the JSON above; `libxev`
and `zio.ev` rows are the pinned external harness medians. p50/p99 in
microseconds; CPU in milliseconds; RSS in KiB; `alloc` is post-init allocations
(`null` when the library exposes no allocator hook).

| Workload / library | ops/s | p50 us | p99 us | CPU ms | alloc | RSS KiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `timer_churn` libxev | 598,687 | 408.94 | 828.84 | 16.40 | null | 2728 |
| `timer_churn` zio.ev | 18,952,172 | 13.14 | 18.48 | 0.52 | 0 | 2792 |
| `timer_churn` tempus | 5,137,228 | 41.05 | 100.27 | 1.91 | 0 | 3040 |
| `async_wake` libxev | 122,153 | 2.45 | 6.11 | 61.59 | null | 3520 |
| `async_wake` zio.ev | 179,512 | 0.48 | 0.81 | 39.40 | 0 | 3576 |
| `async_wake` tempus | 12,928 | 38.93 | 97.93 | 367.69 | 0 | 3832 |
| `tcp_echo` libxev | 79,422 | 175.97 | 288.04 | 24.72 | null | 2728 |
| `tcp_echo` zio.ev | 72,419 | 200.07 | 338.18 | 27.08 | 0 | 2788 |
| `tcp_echo` tempus | 68,783 | 208.86 | 353.58 | 28.52 | 0 | 3040 |
| `udp_exchange` libxev | 114,016 | 135.13 | 178.25 | 43.05 | null | 2728 |
| `udp_exchange` zio.ev | 112,140 | 137.91 | 186.44 | 43.77 | 0 | 2788 |
| `udp_exchange` tempus | 78,783 | 187.64 | 541.62 | 62.18 | 0 | 3040 |
| `cancellation` libxev | 733,192 | 54.90 | 119.17 | 2.68 | null | 2728 |
| `cancellation` zio.ev | 853,082 | 75.38 | 111.32 | 2.30 | 0 | 2792 |
| `cancellation` tempus | 558,788 | 88.85 | 413.75 | 3.51 | 0 | 3044 |
| `close_drain` libxev | 652,508 | 66.47 | 100.42 | 1.50 | null | 2728 |
| `close_drain` zio.ev | 12,158,350 | 2.57 | 3.67 | 0.08 | 0 | 2728 |
| `close_drain` tempus | 1,570,144 | 17.48 | 57.62 | 0.62 | 0 | 3044 |

Earlier external-harness rows also recorded `tempus` at baseline `c2893bc`
(PR #68) in the external report; the table above pairs the external medians
with the final `2f7ff24` `io_uring` numbers. Pinned libxev epoll selected and
completed only `timer_churn` and `async_wake` before the described timeout;
`zio.ev` `close_drain` uses completion cancellation without handle-close
callbacks, while tempus includes handle close-drain.

### Global Parity Gate status and open gaps

The Global Measurable Performance Parity Gate is **not yet fully passed**; the
following is the honest per-workload status against the pinned external
references at `2f7ff24`:

- Verified strengths: tempus beats libxev on `timer_churn` (8.6x throughput)
  and `close_drain` (2.4x throughput); matches `zio.ev` on `tcp_echo` (95.0%
  throughput, 1.04x p50); reports `0` post-init Tempus allocations on every
  workload; verifies comptime layout proofs, bounded batch counters, and timer
  operations in tests: O(1) intrusive immediate FIFO plus O(log n) heap
  operations with strict age-relative deadline/sequence ordering.
- Open external throughput/latency gaps: `async_wake` vs both libxev and
  `zio.ev`; `udp_exchange` vs both references; `cancellation` vs both
  references; `tcp_echo` vs libxev; `timer_churn` and `close_drain` vs
  `zio.ev`.
- Open memory/RSS gaps: tempus peak RSS is approximately 1.07-1.12x the
  external harness processes at matched workloads, spanning `1.072x` on
  `async_wake` vs `zio.ev` to `1.116x` on `cancellation`/`close_drain` vs
  `libxev` (e.g. 3040/2728 KiB and 3044/2728 KiB), above the gate's 1.05x RSS
  threshold.
- Open syscall-accounting gap: external kernel syscall counts could not be
  collected because `strace` is unavailable in WSL Ubuntu-24.04; only Tempus
  internal syscall counters are recorded, so the syscall-per-readiness-operation
  comparison against libxev/zio.ev remains unmeasured and must not be claimed.
- The M14 diagnostic native Linux rerun below records separate whole-process
  `strace` counts, but they are not readiness-operation-only and it failed at
  least one threshold on every Tempus-versus-reference row on that host. It is
  diagnostic evidence only and does not close these gaps or replace the
  historical M13 record.
- These gaps are explicitly recorded open parity targets before the M17
  uWebZockets migration; M17 repeats the gate on the downstream application.
  Verification evidence, merged PR and `/bench` results, and historical records
  live in TESTING.md; `0.1.0` is unreleased, M15 C facade policy and M16
  experiments remain planned or future, and examples remain planned.

## M14 diagnostic external rerun (native Linux, diagnostic only)

This rerun is diagnostic evidence only and makes no parity claim. It ran on
2027-01-01 (UTC) from an external harness directory outside the repository
using scripts that verified pinned sources, built ReleaseSafe harnesses,
verified correctness before timing, collected separate `strace` runs, and then
measured timing under load and busy-process guards. No repository file was
modified by the external harness. The historical `2f7ff24` WSL2 run above is
kept intact: its external kernel syscall counts remain unavailable because
`strace` was not available in that environment. The current native Linux run
has separate whole-process `strace` counts described below; those counts are
not readiness-operation-only and do not retroactively fill or change the
historical record.

### Rerun snapshot, host, and pins

- Snapshot: tempus `4679786d6e16dbe651c365c605609aeb8e415f72` with a dirty
  working tree from concurrent M14 edits across documentation, agent
  configuration, build files, and source files, plus untracked
  `.github/workflows/bench.yml`, `CHANGELOG.md`, and `scripts/`; working-tree
  diff sha256
  `a01269bec0c73837de0ee2894dc2c0ab0abb1ba2d3330ab837a9d7e72818a4a6`.
  The runner verified the HEAD, status, and diff snapshot unchanged across the
  timing loop. This is not a clean commit or release snapshot.
- Host: AMD Ryzen AI 7 350 w/ Radeon 860M (16 logical CPUs), Artix Linux,
  Linux `7.3.10-artix1-1` x86_64; load average at metadata capture
  `3.19 4.95 4.33 2/1784 8287`. Baseline desktop load was about 3.2; timing
  used `TIMING_MAX_LOAD=5.0` and checked that no concurrent `zig build`/`test`
  process was active before timing.
- Toolchain and flags: Zig 0.17.1, `-Doptimize=ReleaseSafe` (`ReleaseSafe`).
- Pins: libxev `a8090ddf385af40c05c1d24c202646eaeed23ec8`; lalinsky/zio
  `732606d7bba70570f9482ea481b1d83f569937aa` (`zio.ev` callback layer).

### Workloads and run protocol

Workloads match `tests/perf-test/workloads.zig` `bench_spec` with the fixed
seed `0x9e3779b97f4a7c15`: `timer_churn` 256 handles/10k iterations;
`async_wake` 32/5k; `tcp_echo` 16 pairs/2k rounds/1024 B; `udp_exchange`
16 pairs/5k rounds/512 B; `cancellation` 64/2k; `close_drain` 64/1k. The
scripts verified pinned sources, built with Zig 0.17.1 ReleaseSafe, passed 30
correctness records covering small test specs and full benchmark specs before
timing, then ran 18 separate `strace` measurements and 54 timing processes
(three fresh isolated processes per library/workload in rotated order).
Record validation checked completed operations, zero failures, and exact byte
counts; timing and `strace` runs were kept separate. External harnesses are
separate executables built from the pinned snapshots with libc on Linux and
are never linked into tempus; tempus was measured through its existing
`bench/` parity entrypoint.

### Diagnostic timing medians

Median of three fresh isolated processes per row; p50/p99 in microseconds, CPU
in milliseconds, RSS in KiB; `alloc` is post-loop-init reportable allocations
(`null` when the library exposes no hook). Every row selected `io_uring`.

| Workload | Library | Backend | ops/s | p50 us | p99 us | CPU ms | RSS KiB | alloc |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `timer_churn` | tempus | io_uring | 3,603,797 | 52.46 | 136.53 | 2.75 | 3376 | 0 |
| `timer_churn` | libxev | io_uring | 4,751,162 | 48.95 | 227.19 | 1.68 | 3408 | null |
| `timer_churn` | zio | io_uring | 7,919,531 | 28.42 | 81.78 | 1.26 | 3072 | 0 |
| `async_wake` | tempus | io_uring | 200,760 | 3.21 | 5.65 | 31.82 | 4092 | 0 |
| `async_wake` | libxev | io_uring | 288,390 | 1.83 | 4.61 | 16.77 | 4124 | null |
| `async_wake` | zio | io_uring | 273,288 | 1.69 | 3.79 | 18.06 | 3792 | 0 |
| `tcp_echo` | tempus | io_uring | 155,115 | 75.60 | 175.85 | 11.04 | 3376 | 0 |
| `tcp_echo` | libxev | io_uring | 219,837 | 61.88 | 174.31 | 7.40 | 3408 | null |
| `tcp_echo` | zio | io_uring | 204,687 | 60.41 | 164.71 | 7.92 | 3068 | 0 |
| `udp_exchange` | tempus | io_uring | 229,505 | 55.43 | 169.73 | 19.36 | 3372 | 0 |
| `udp_exchange` | libxev | io_uring | 222,343 | 78.85 | 116.78 | 18.81 | 3408 | null |
| `udp_exchange` | zio | io_uring | 352,447 | 40.25 | 83.93 | 11.96 | 3076 | 0 |
| `cancellation` | tempus | io_uring | 979,855 | 48.80 | 233.88 | 2.03 | 3376 | 0 |
| `cancellation` | libxev | io_uring | 1,275,969 | 37.13 | 262.38 | 1.56 | 3408 | null |
| `cancellation` | zio | io_uring | 1,211,135 | 47.32 | 220.54 | 1.64 | 3064 | 0 |
| `close_drain` | tempus | io_uring | 1,085,108 | 23.81 | 52.48 | 0.92 | 3376 | 0 |
| `close_drain` | libxev | io_uring | 2,322,060 | 15.17 | 85.13 | 0.43 | 3400 | null |
| `close_drain` | zio | io_uring | 9,205,136 | 3.30 | 5.98 | 0.11 | 3076 | 0 |

### Separate whole-process `strace` counts

These runs are separate from timing and wrap only the target benchmark
executable with `strace -f -qq -c`. Totals include process startup and teardown
with no filtering; syscalls/op divides by completed operations. This is a
transparent whole-process measurement, not a readiness-operation-only count
and not a timing input.

| Workload | Library | total syscalls | syscalls/op | top syscalls |
| --- | --- | ---: | ---: | --- |
| `timer_churn` | tempus | 134 | 0.01 | munmap=39, mmap=35, rt_sigaction=8, io_uring_register=6 |
| `timer_churn` | libxev | 160 | 0.02 | io_uring_enter=79, mmap=18, munmap=15, rt_sigaction=8 |
| `timer_churn` | zio | 123 | 0.01 | io_uring_enter=40, mmap=18, munmap=15, rt_sigaction=8 |
| `async_wake` | tempus | 25,100 | 5.02 | futex=9961, write=5000, io_uring_enter=4998, read=4994 |
| `async_wake` | libxev | 25,157 | 5.03 | futex=9992, io_uring_enter=5001, read=5001, write=5000 |
| `async_wake` | zio | 24,376 | 4.88 | futex=10001, io_uring_enter=5014, read=4631, write=4630 |
| `tcp_echo` | tempus | 641 | 0.32 | io_uring_enter=255, fcntl=128, close=54, munmap=39 |
| `tcp_echo` | libxev | 430 | 0.21 | io_uring_enter=253, socket=32, mmap=18, bind=16 |
| `tcp_echo` | zio | 416 | 0.21 | io_uring_enter=253, socket=32, mmap=18, bind=16 |
| `udp_exchange` | tempus | 888 | 0.18 | io_uring_enter=630, munmap=39, close=38, mmap=35 |
| `udp_exchange` | libxev | 869 | 0.17 | io_uring_enter=628, setsockopt=64, socket=32, bind=32 |
| `udp_exchange` | zio | 807 | 0.16 | io_uring_enter=628, socket=32, bind=32, getsockname=32 |
| `cancellation` | tempus | 357 | 0.18 | close=70, socket=64, bind=64, munmap=39 |
| `cancellation` | libxev | 370 | 0.18 | setsockopt=128, socket=64, bind=64, io_uring_enter=33 |
| `cancellation` | zio | 262 | 0.13 | socket=64, bind=64, io_uring_enter=51, mmap=18 |
| `close_drain` | tempus | 134 | 0.13 | munmap=39, mmap=35, rt_sigaction=8, close=6 |
| `close_drain` | libxev | 1,112 | 1.11 | close=505, eventfd2=500, clock_gettime=18, mmap=18 |
| `close_drain` | zio | 83 | 0.08 | mmap=18, munmap=15, rt_sigaction=8, close=6 |

### Caveats and harness differences

- Dirty snapshot: the rerun measured a dirty M14 working tree rather than a
  clean commit or release; the timing loop confirmed the snapshot did not
  change during measurement. It does not replace the historical `2f7ff24`
  evidence or establish release readiness.
- Backend and allocation differences: all rows recorded `io_uring` (libxev
  default Linux backend; zio.ev auto backend selected `io_uring`). libxev
  exposes no allocator hook on `Loop.init`, so its allocation count is `null`;
  zio.ev and tempus report `0` post-loop-init allocations.
- `close_drain` API differences: tempus includes handle close-drain; libxev
  measures cancellation completion plus async eventfd deinit without a
  handle-close callback; zio.ev measures completion cancellation without a
  separate handle-close callback. These rows are not identical lifecycle
  operations.
- `async_wake` harness difference: the external harness uses a helper thread
  and a watchdog-free run bounded by the runner timeout, while tempus's
  workload also registers watchdog timer/check auxiliaries for its own timeout
  handling.
- libxev UDP cancellation difference: its `UDPSendMsg` read callback converts
  the received sockaddr even on a canceled receive; the harness initialized
  that storage to a valid IPv4 address before cancellation to avoid the pinned
  snapshot's unreachable panic.
- `strace` is whole-process accounting, not readiness-only: it wraps startup
  through teardown with no filtering, so the syscalls/op column is not a
  per-readiness-operation syscall comparison.
- No parity claims: this rerun establishes no parity gate pass. On this host
  every Tempus-versus-reference row failed at least one `TODO.md` threshold,
  the Global Parity Gate remains partially open, and the historical M13 status
  above is not rewritten.

## Local timer_churn comparison (timer immediate FIFO)

This local in-tree `zig build bench` comparison recorded `timer_churn` (256
handles, 10k iterations, fixed seed `0x9e3779b97f4a7c15`) before and after the
intrusive immediate-FIFO fix on Linux x86_64 with Zig 0.17.1 ReleaseSafe. Every
row recorded zero failures, zero post-init Tempus allocations (`alloc_calls=0`),
and zero live bytes after deinit. These are local in-tree numbers, not an
external harness comparison, and explicitly not an external parity pass; they
do not alter the M13 or M14 records or close the Global Parity Gate.

| Section | Backend | Before ops/s | After ops/s | After p50/p99 ns |
| --- | --- | ---: | ---: | ---: |
| `backends` | io_uring | 15,984,424 | 19,524,919 | 11,972 / 34,465 |
| `backends` | epoll | 16,231,104 | 17,755,618 | 12,003 / 35,227 |
| `parity` | io_uring | 18,103,446 | 19,770,152 | 11,853 / 34,094 |

In both runs, `max_sift_up` and `max_sift_down` were 0 because eligible
zero-delay arms used the immediate FIFO path.

## Cross-thread wakeup optimization (PR #82-#85)

PR #82 (`be94f67`) recorded the wakeup root-cause audit and candidate plan in
[TODO.md](TODO.md). PR #83 (`e660e3f`) added the cache-line-isolated
`WakeGate`/`WakeMetrics`/`WakeHint` records in `src/platform/wake_gate.zig` with
comptime layout proofs. PR #84 (`9eac93c`) wired the gate and separated metrics
into Linux epoll and io_uring, including the live Linux `IORING_OP_READ` wake
drain go/no-go gate: init probes `WakeMode` once (`read_in_ring` when the kernel
polls the nonblocking eventfd in-ring, otherwise the `POLL_ADD` plus drain
fallback on `-EAGAIN`), the 8-byte wake buffer is heap-stable across backend
moves and freed only after `cleanup_in_flight()` and `ring.deinit()`, ready
completions are preserved on wake errors, and normal returns call
`exit_sleep()` then `consume_awake()` while errors preserve `.notified`. PR #85
(`c5a50eb`) added the same gate, metrics, and `metrics()` exposure to kqueue
(`src/platform/kqueue/{events,wake}.zig`) and IOCP
(`src/platform/windows/{readiness,wake}.zig`).

Observed WSL2 Linux ReleaseSafe `async_wake` measurement on the development
host (32 handles, 5,000 iterations, seed `0x9e3779b97f4a7c15`): io_uring
backend syscalls dropped from `15,001` baseline to `9,693` (-35.4%),
`wake_syscalls` from `10,000` to `4,815` (-51.8%), and throughput rose from
`10,725` to `13,832-15,116 ops/s`; epoll recorded `14,415` syscalls and
`15,577 ops/s` over its `15,001`-syscall, `11,533 ops/s` baseline. These are
local internal-counter measurements, not a hosted run and not a parity pass.

## Priority 2 persistent epoll stream registration (post-PR 8 backlog)

Merged as PR #95. The persistent Linux epoll stream registration slice and its
deterministic fault, close-gate, fd-reuse, reclamation, and one-shot
preservation tests are recorded in [bench/perf-epoll.md](bench/perf-epoll.md).
On the pre-merge rebased tree preserving the compact P4 profile, ReleaseFast
whole-process `epoll_ctl` counts are `113` (`tcp_echo`), `65` (`udp_exchange`),
and `129` (`cancellation`) versus baseline `8097`/`20033`/`4001`, backend
syscall totals are `364`/`691`/`160` with unchanged `poll_syscalls`
(`252`/`627`/`32`), and combined compact init allocation is `54,016 B` epoll /
`54,088 B` io_uring. Timing remains provisional single-host diagnostic data and
does not close the Global Parity Gate.

## Priority 3 io_uring polish and optional-feature evaluation (post-PR 8 backlog)

Merged as PR #94. Local profiling, deterministic tests, and benchmark evidence
are recorded in [bench/perf-ring.md](bench/perf-ring.md): intrusive slot free
lists, staged wrap, duplicate stale-token lookup, and CQ-headroom bounds in
`src/platform/io_uring/{state,types,cqe,ops}.zig`; on the compact P4 profile,
cancellation improved about 10.6% throughput (`1,847,675` to `2,044,435` ops/s,
p50 `25.54` to `24.75 us`, p99 `165.59` to `133.60 us`, CPU/op `539` to `487 ns`)
with unchanged syscall counts and other workloads stayed within host variance.
Optional multishot receive and registered-buffer benchmarks show multishot
cutting syscalls without a throughput win and registered fixed I/O slightly
slower than the default pipe path. On the local AMD Ryzen AI 7 350 host,
ReleaseFast 50,000-iteration `bench-optional-install` medians (spin wait, 64 B
payload, four-buffer provided ring) were: scalar/default `564,780` ops/s,
`1.61 us` p50, `1,198 ns/op` CPU, `50,000` backend syscalls, `200,089` strace
total (`50,005` `io_uring_enter`); multishot `560,679` ops/s, `1.62 us` p50,
`1,172 ns/op` CPU, `1` backend syscall, `150,095` strace total (`7`
`io_uring_enter`); registered default `1,683,422` ops/s, `0.47 us` p50,
`592 ns/op` CPU, `100,000` backend syscalls, `200,082` strace total
(`100,004` `io_uring_enter`); registered fixed `1,584,356` ops/s, `0.50 us`
p50, `629 ns/op` CPU, `100,000` backend syscalls, `200,084` strace total
(`100,004` `io_uring_enter`). Bounded-block wait roughly halved registered-path
throughput (`872,228` default, `864,382` fixed) because each finite wait stages
a timeout SQE. All optional flags remain disabled by default; optional
multishot and registered paths remain backend-level and are not wired into
`stream_driver`, TCP, or UDP adapters, and registered fixed I/O covers
`READ_FIXED`/`WRITE_FIXED` pipe operations only. These measurements do not
justify enabling defaults and are not a parity pass.

## Priority 4 RSS capacity profile (post-PR 8 backlog)

Merged as PR #92. The benchmark init-time attribution and compact capacity
profile are recorded in [bench/perf-rss.md](bench/perf-rss.md). The shared benchmark profile in
`tests/perf-test/perf_bench_config.zig` reduces requested loop init allocation
from 206,592 B to 52,992 B (-74.3%) for epoll and from 179,784 B to 53,064 B
(-70.5%) for io_uring with zero unattributed bytes and zero post-init
allocations. Per-init VmHWM/VmRSS snapshots are scoped to isolated Linux
single-workload runs; multi-workload/default and non-Linux runs emit an explicit
non-isolated/unsupported scope with zero RSS. The 52,992 B and 53,064 B totals
are standalone Priority 4 numbers; a separate combined epoll+RSS snapshot grows
init bytes by 1,024 B on both backends to 54,016 B and 54,088 B because the
shared wait record grows by 16 B per slot. Representative isolated init RSS
deltas are 184,320 B (180 KiB) for epoll and 274,432 B (268 KiB) for io_uring.
These are diagnostic measurements and do not close the Global Parity Gate.

## Hosted `ubuntu-24.04` ReleaseFast head-to-head comparison (run `53260651276`)

The final generated comparison table and SVG charts live in
[bench/README.md](bench/README.md), merged by PR #97 (`a6145b9`, `[skip ci]`)
from the downloaded machine-readable artifact of
`.github/workflows/bench-compare.yml` run `53260651276` at `07c173b`. Both
`Compare ReleaseFast Benchmarks` and `Refresh Bench Charts and Summary` passed,
and `python3 scripts/bench_compare/report.py --check` on the downloaded artifact
reports `bench/README.md` and all four charts up to date. The artifact carries
36 records: 31 measured and 5 explicit skipped rows. This is workflow and
artifact evidence only; it does not close the Global Parity Gate or declare
`0.1.0` released.

### Host, flags, and methodology

- Host: `linux x86_64`, kernel `7.0.0-1020-azure`, CPU
  `AMD EPYC 9V74 80-Core Processor`, Zig `0.17.1`, `ReleaseFast`, fixed seed
  `0x9e3779b97f4a7c15` (11400714819323198485).
- AMD versus Intel variance: the historical run below (`53169994833`) used an
  `Intel(R) Xeon(R) 6973P-C` host, while this final run used the AMD EPYC 9V74
  host and local diagnostics used an AMD Ryzen AI 7 350 host. Absolute
  cross-run differences mix host/CPU changes with code changes (`tcp_echo`
  io_uring `203.0k` -> `75.4k`, `async_wake` io_uring `42.7k` -> `62.3k`) and
  are not regression, speedup, or cross-host ranking evidence. Compare series
  only within one host and run.
- Pinned revisions: `tempus`
  `07c173be9888bbed8f0d130222c0edefff4a62ae`, `libxev`
  `a8090ddf385af40c05c1d24c202646eaeed23ec8`, `libuv`
  `3d2c5a560f3a20c56a88efdcac93be21fe740596`, `zio`
  `732606d7bba70570f9482ea481b1d83f569937aa`, `zix`
  `22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed`.
- Every timing trial is a fresh isolated process; throughput, p50, p99, and
  peak RSS are medians of 3 fresh processes per series and workload with
  rotated series order. Syscalls come from one separate `strace -f -qq -c`
  pass per series and workload and include process startup and teardown;
  `backend_syscalls` in table notes are Tempus internal counters and are never
  merged with whole-process totals.
- Every record is validated before aggregation (fixed spec and seed,
  `completed == iterations`, expected byte counts, zero failures, non-negative
  metrics); skipped rows carry explicit reasons and are never fabricated.
- Peak RSS is aligned across harnesses on Linux by reading `VmHWM` from
  `/proc/self/status` (`tempus` in `bench/harness.zig`, competitors via
  `scripts/bench_compare/harnesses/common.zig` and `libuv_bench.c`). When
  `/proc/self/status` is unavailable, competitor harnesses fall back to
  `getrusage(RUSAGE_SELF).ru_maxrss` while `tempus` returns 0.

### Observed Tempus rows

| Workload | Backend | ops/s | p50 | p99 | Peak RSS | Syscalls | Backend syscalls |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `timer_churn` | io_uring | 15.61M | 14.9 us | 40.9 us | 2.77 MiB | 90 | 0 |
| `timer_churn` | epoll | 14.39M | 16.2 us | 42.3 us | 2.75 MiB | 230 | 157 |
| `async_wake` | io_uring | 62.3k | 9.0 us | 14.3 us | 3.39 MiB | 12,108 | 10,000 |
| `async_wake` | epoll | 63.3k | 8.3 us | 11.8 us | 3.38 MiB | 24,986 | 15,001 |
| `tcp_echo` | io_uring | 75.4k | 198.2 us | 306.1 us | 2.71 MiB | 598 | 252 |
| `tcp_echo` | epoll | 66.1k | 228.0 us | 302.3 us | 2.70 MiB | 12,773 | 364 |
| `udp_exchange` | io_uring | 87.3k | 180.2 us | 199.8 us | 2.75 MiB | 845 | 627 |
| `udp_exchange` | epoll | 72.2k | 218.3 us | 239.8 us | 2.73 MiB | 30,908 | 691 |
| `cancellation` | io_uring | 702.4k | 76.8 us | 229.4 us | 2.70 MiB | 314 | 32 |
| `cancellation` | epoll | 895.0k | 54.6 us | 279.0 us | 2.69 MiB | 2,425 | 160 |
| `close_drain` | io_uring | 8.27M | 3.8 us | 5.5 us | 2.68 MiB | 90 | 0 |
| `close_drain` | epoll | 7.99M | 4.1 us | 5.9 us | 2.65 MiB | 89 | 16 |

### Observed competitor rows (throughput and whole-process syscalls)

| Workload | `libxev` io_uring | `libuv` epoll | `zio` io_uring |
| --- | ---: | ---: | ---: |
| `timer_churn` | 262.4k (145) | 9.00M (103) | 15.91M (55) |
| `async_wake` | 116.6k (25,230) | 245.8k (24,307) | 67.9k (25,039) |
| `tcp_echo` | 77.7k (417) | 67.3k (9,057) | 74.4k (391) |
| `udp_exchange` | 89.4k (862) | 71.7k (27,090) | 89.7k (788) |
| `cancellation` | 743.4k (354) | skipped (`no_async_udp_recv_cancel_callback`) | 777.7k (239) |
| `close_drain` | 568.8k (1,081) | 5.49M (78) | 7.09M (55) |

### Observed Zix rows (not rank-comparable)

| Workload | ops/s | p50 | p99 | Peak RSS | Syscalls |
| --- | ---: | ---: | ---: | ---: | ---: |
| `tcp_echo` | 96.8k | 145.0 us | 206.7 us | 2.18 MiB | 10,004 |
| `udp_exchange` | 114.8k | 117.6 us | 249.1 us | 1.93 MiB | 23,932 |

Zix skips `timer_churn` (`no_timer_primitive`), `async_wake`
(`no_async_wake_primitive`), `cancellation`
(`no_request_cancellation_primitive`), and `close_drain`
(`no_close_drain_primitive`). Topology and affinity differ from every other
series: zix uses one in-process `.URING` server worker pinned to a CPU slot
serving one shared endpoint, a single-thread nonblocking client loop, 4-byte
big-endian TCP framing, and a harness-owned runtime-sized UDP client because
`Udp.Client(Packet)` requires a comptime-fixed packet size. Setup and probe
medians were `1.61 ms` / `109.2 us` for `tcp_echo` and `5.33 ms` / `116.5 us`
for `udp_exchange`; the probe runs outside the timer, setup stays inside the
timed region, and zix has no shutdown API so fresh process exit bounds teardown
while the live in-process server remains in Peak RSS. Fallback warnings and
traced-pass fallback records are rejected as skipped. Treat these as observed
zix results only; they are not a like-for-like ranking and no winner is
declared against or for zix.

### Caveats and open Global Parity Gate gaps

- `libuv` `cancellation` is skipped with explicit reason
  `no_async_udp_recv_cancel_callback` because libuv has no asynchronous UDP
  receive cancellation callback; the harness emits a skipped record instead of
  a fabricated number.
- `async_wake` uses a helper thread in the external harness bounded by the
  runner timeout without a watchdog, while Tempus also registers watchdog timer
  and check auxiliaries for its own timeout handling. `close_drain` covers
  different lifecycle operations: Tempus includes handle close-drain while
  `libxev` and `zio` measure cancellation completion without a separate
  handle-close callback. If a Linux kernel blocks `io_uring`, forced Tempus
  io_uring rows are skipped with reason `io_uring_unavailable`; `libxev`,
  `zio`, and `zix` use io_uring on Linux as well.
- Final open gaps before M17: `async_wake` throughput and latency remain open
  (`62.3k` io_uring / `63.3k` epoll vs `libuv` `245.8k`, `libxev` `116.6k`, and
  `zio` `67.9k`; p50 `9.0` / `8.3 us` vs `1.1` / `2.9` / `7.5 us`). Peak RSS
  remains open at `2.65-3.39 MiB` vs `libxev` `0.88-1.03 MiB`, `libuv`
  `2.21-2.37 MiB`, and `zio` `2.29-3.01 MiB`. `zio` leads `timer_churn`
  (`15.91M` vs `15.61M` io_uring / `14.39M` epoll). Tempus leads
  `close_drain` throughput (`8.27M` io_uring / `7.99M` epoll vs `zio` `7.09M`
  and `libuv` `5.49M`) but trails `zio` there on p50/p99 (`3.8` / `5.5 us` vs
  `2.6` / `4.1 us`), Peak RSS (`2.68` / `2.65 MiB` vs `2.29 MiB`), and
  syscalls (`90` / `89` vs `55`). Tempus io_uring trails `libxev` on
  `tcp_echo` throughput (`75.4k` vs `77.7k`, slightly ahead of `zio` `74.4k`),
  trails `libxev`/`zio` on `udp_exchange` throughput (`87.3k` vs
  `89.4k`/`89.7k`), and trails them on `cancellation` throughput (`702.4k` vs
  `743.4k`/`777.7k`); epoll `cancellation` leads those throughput numbers
  (`895.0k`) but has higher p99 (`279.0 us` vs `zio` `127.0 us`).
- Whole-process syscalls: Tempus io_uring leads `async_wake` (`12,108` vs
  `24,307`-`25,230`), while epoll `async_wake` is `24,986`. Tempus io_uring
  `tcp_echo` (`598`) and `udp_exchange` (`845`) beat `libuv` (`9,057`/`27,090`)
  but trail `libxev`/`zio` (`417`/`391` and `862`/`788`); epoll `tcp_echo`
  (`12,773`) and `udp_exchange` (`30,908`) still trail `libuv`. Tempus io_uring
  remains above `zio` on `timer_churn` (`90` vs `55`), `cancellation` (`314` vs
  `239`), and `close_drain` (`90` vs `55`).
- The Global Measurable Performance Parity Gate is **not passed**: these hosted
  numbers are observed evidence for one AMD EPYC 9V74 `ubuntu-24.04` host and
  pinned revisions, not a parity pass. Version `0.1.0` remains unreleased, M17
  repeats the gate on downstream uWebZockets, and the M13 and M14 diagnostic
  records above remain unchanged.

## Historical hosted `ubuntu-24.04` ReleaseFast comparison (run `53169994833`, PR #89 `d84a213`)

This section is retained as the historical Intel Xeon comparison and is not the
current hosted result; its numbers are on an `Intel(R) Xeon(R) 6973P-C` host.
The historical comparison table and SVG charts were generated by PR #89
(`d84a213`) from the machine-readable artifact of live
`.github/workflows/bench-compare.yml` run `53169994833` (`Compare ReleaseFast
Benchmarks` job `164649680910` recorded
`strace=True`, 30 validated records, and 3 isolated trials; `Refresh Bench
Charts and Summary` job `164650605275` also passed). `refresh` pushed the five
refreshed files to `bench/refresh-charts`
because `main` has review protection and Actions pull-request creation is
disabled; PR #89 squash-merged them. This is workflow evidence only and does
not close the Global Parity Gate.

### Host, flags, and methodology

- Host: `linux x86_64`, kernel `7.0.0-1020-azure`, CPU
  `Intel(R) Xeon(R) 6973P-C`, Zig `0.17.1`, `ReleaseFast`, fixed seed
  `0x9e3779b97f4a7c15` (11400714819323198485).
- Pinned revisions: `tempus`
  `3b6e21bd0dde662574dd89ecbad8b69547f8e2ca`, `libxev`
  `a8090ddf385af40c05c1d24c202646eaeed23ec8`, `libuv`
  `3d2c5a560f3a20c56a88efdcac93be21fe740596`, `zio`
  `732606d7bba70570f9482ea481b1d83f569937aa`.
- Every timing trial is a fresh isolated process; throughput, p50, p99, and
  peak RSS are medians of 3 fresh processes per series and workload with
  rotated series order. Syscalls come from one separate `strace -f -qq -c`
  pass per series and workload and include process startup and teardown;
  `backend_syscalls` in table notes are Tempus internal counters and are never
  merged with whole-process totals.
- Every record is validated before aggregation (fixed spec and seed,
  `completed == iterations`, expected byte counts, zero failures, non-negative
  metrics); skipped rows carry explicit reasons and are never fabricated.
- Peak RSS is aligned across all four harnesses on Linux by reading `VmHWM`
  from `/proc/self/status` (`tempus` in `bench/harness.zig`, competitors via
  `scripts/bench_compare/harnesses/common.zig` and `libuv_bench.c`). When
  `/proc/self/status` is unavailable, competitor harnesses (`common.zig` /
  `libuv_bench.c`) fall back to `getrusage(RUSAGE_SELF).ru_maxrss`, while
  `tempus` (`bench/harness.zig`) returns 0; this keeps the external harnesses
  from inheriting the Python runner's RSS.

### Observed Tempus rows

| Workload | Backend | ops/s | p50 | p99 | Peak RSS | Syscalls | Backend syscalls |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `timer_churn` | io_uring | 17.87M | 12.0 us | 50.8 us | 2.79 MiB | 77 | 0 |
| `timer_churn` | epoll | 18.37M | 12.4 us | 42.0 us | 2.77 MiB | 215 | 157 |
| `async_wake` | io_uring | 42.7k | 10.7 us | 18.7 us | 3.41 MiB | 14,703 | 10,000 |
| `async_wake` | epoll | 51.5k | 10.0 us | 14.2 us | 3.41 MiB | 24,595 | 14,999 |
| `tcp_echo` | io_uring | 203.0k | 72.4 us | 119.7 us | 2.74 MiB | 585 | 252 |
| `tcp_echo` | epoll | 117.6k | 127.4 us | 191.8 us | 2.73 MiB | 20,742 | 8,348 |
| `udp_exchange` | io_uring | 213.5k | 73.1 us | 97.6 us | 2.77 MiB | 832 | 627 |
| `udp_exchange` | epoll | 115.0k | 135.1 us | 166.5 us | 2.76 MiB | 50,861 | 20,659 |
| `cancellation` | io_uring | 1.30M | 40.6 us | 159.6 us | 2.72 MiB | 301 | 32 |
| `cancellation` | epoll | 575.9k | 100.9 us | 199.1 us | 2.71 MiB | 6,282 | 4,032 |
| `close_drain` | io_uring | 9.38M | 3.3 us | 5.8 us | 2.69 MiB | 77 | 0 |
| `close_drain` | epoll | 9.14M | 3.4 us | 6.2 us | 2.68 MiB | 74 | 16 |

### Observed competitor rows (throughput and whole-process syscalls)

| Workload | `libxev` io_uring | `libuv` epoll | `zio` io_uring |
| --- | ---: | ---: | ---: |
| `timer_churn` | 320.9k (145) | 10.95M (103) | 13.92M (55) |
| `async_wake` | 86.1k (25,776) | 148.7k (23,785) | 48.0k (24,046) |
| `tcp_echo` | 217.6k (417) | 170.6k (9,057) | 217.2k (391) |
| `udp_exchange` | 230.1k (862) | 184.3k (27,090) | 231.2k (788) |
| `cancellation` | 1.45M (354) | skipped (`no_async_udp_recv_cancel_callback`) | 1.52M (239) |
| `close_drain` | 1.48M (1,080) | 7.60M (78) | 7.32M (55) |

### Caveats and open Global Parity Gate gaps

- `libuv` `cancellation` is skipped with explicit reason
  `no_async_udp_recv_cancel_callback` because libuv has no asynchronous UDP
  receive cancellation callback; the harness emits a skipped record instead of
  a fabricated number.
- `async_wake` uses a helper thread in the external harness bounded by the
  runner timeout without a watchdog, while Tempus also registers watchdog timer
  and check auxiliaries for its own timeout handling. `close_drain` covers
  different lifecycle operations: Tempus includes handle close-drain while
  `libxev` and `zio` measure cancellation completion without a separate
  handle-close callback. If a Linux kernel blocks `io_uring`, forced Tempus
  io_uring rows are skipped with reason `io_uring_unavailable`; `libxev` and
  `zio` default to io_uring on Linux as well.
- Tempus leads in `timer_churn` and `close_drain` syscall totals; its
  `async_wake` whole-process syscall lead is on `tempus (io_uring)` at `14,703`
  vs `23,785-25,776`, while `tempus (epoll)` recorded `24,595` (versus `libuv`
  `23,785`, `zio` `24,046`, and `libxev` `25,776`). Tempus beats `libuv` on
  `tcp_echo` and `udp_exchange`.
- Residual gaps remain open before M17: `async_wake` throughput and latency
  (`42.7k` io_uring / `51.5k` epoll vs `libuv` `148.7k` and `libxev` `86.1k`),
  slight throughput and latency gaps vs `zio`/`libxev` on `tcp_echo`,
  `udp_exchange`, and `cancellation`, and Peak RSS (`2.68-3.41 MiB` vs `libxev`
  `0.89-1.19 MiB` and `zio` `2.33-3.05 MiB`).
- The Global Measurable Performance Parity Gate is **not passed**: these hosted
  numbers are observed evidence for one `ubuntu-24.04` host and pinned
  revisions, not a parity pass. Version `0.1.0` remains unreleased, M17 repeats
  the gate on downstream uWebZockets, and the M13 and M14 diagnostic records
  above remain unchanged.

## Post-PR 8 Priority 1 local wake diagnostics

The Priority 1 audit added in-tree reproducible diagnostics under
`bench/diagnostics/` (`zig build diagnostics`, ReleaseFast by default) and
local Linux x86_64 measurements recorded in
[bench/perf-wake.md](bench/perf-wake.md). Production builds compile out the
producer hooks completely (`tempus.async.profiling_enabled == false`) unless a
diagnostic root supplies the guarded ABI opt-in, and profiling uses thread-local
timing cursors with atomic counters; phase timing uses the existing cold
`phase_hook`, and gate timing uses only public `WakeGate` methods. The
diagnostics measure 32 handles and 5000 iterations with seed
`0x9e3779b97f4a7c15` on a shared host during concurrent load, so values are
local provisional evidence and not parity results.

Observed medians of three runs:

- Phase attribution: epoll total `18.25 ms` with `14.34 ms` poll and `2.57 ms`
  completions; io_uring total `15.33 ms` with `12.41 ms` poll and `2.09 ms`
  completions. Update-time, timer, idle, prepare, check, and close phases each
  stayed under `0.5 ms` total.
- Producer attribution: send `wake_fn` and callback dispatch dominate; epoll
  `wake_ns=2,671,967` and io_uring `wake_ns=3,365,067` over 5000 sends.
  Phase-scan `take_ns` was `526,549` (epoll) and `496,735` (io_uring), with
  clear/resolve small.
- WakeGate sequence: `full_median_ps=13,730` and
  `notify_consume_median_ps=8,981` for 2,000,000 rounds over 7 samples.
- Controlled 7-round variant medians: blocking watchdog+check reached
  `254,403` ops/s (epoll) and `298,423` ops/s (io_uring); bounded variants
  reached `620,266` to `651,078` ops/s (epoll) and `1,144,369` to
  `1,642,203` ops/s (io_uring). Unsafe blocking watchdog-free combinations are
  rejected before acceptance, while bounded watchdog-free variants remain
  available as safe profiling equivalents.

These diagnostics do not change the open `async_wake` throughput/latency or
Peak RSS gaps against `libuv`/`libxev`/`zio` recorded above; the Global Parity
Gate remains open and `0.1.0` remains unreleased.
