# tempus Implementation and libxev Replacement Roadmap

M0-M13 are implemented and verified; per-run evidence, merged PR results, and
historical `/bench` runs and baselines live in [TESTING.md](TESTING.md), measured
results and open parity gaps in [PERFORMANCE.md](PERFORMANCE.md), and ownership
in [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md). The M14 hardening tree is merged
(merged PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark scripts,
unittest tests, and package validation); PR #76 passed all 31 hosted checks.
`0.1.0` is unreleased. Merged PR #82-#89 record the cross-thread wakeup
optimization (`WakeGate`, Linux io_uring in-ring `IORING_OP_READ` wake drain
with `POLL_ADD` fallback, kqueue/IOCP parity), the ReleaseFast head-to-head
comparison runner and charts in `bench/README.md`, and the split-permission
`.github/workflows/bench-compare.yml`; historical live run `53169994833`
passed both compare and refresh jobs and PR #89 merged the refreshed charts at
`d84a213` (workflow evidence only, not a parity pass). Merged PR #92
(`82207c0`) adds the Priority 4 benchmark RSS capacity profile and init-memory
attribution in [bench/perf-rss.md](bench/perf-rss.md) without changing library
defaults; merged PR #93 (`df271ba`) adds the pinned prothegee/zix TCP/UDP
comparison harness; merged PR #95 (`4a333f3`) adds Priority 2 persistent Linux
epoll stream registration; merged PR #94 (`d811174`) adds Priority 3 Linux
io_uring slot/cancel polish plus optional-feature benchmarks; merged PR #96
(`07c173b`) adds Priority 1 wake-path diagnostics, scan fast paths, and tests.
Each PR #92-#96 recorded 31 checks passed and 2 skipped on its final head.
Their local evidence is recorded in [bench/perf-rss.md](bench/perf-rss.md),
[bench/perf-epoll.md](bench/perf-epoll.md), [bench/perf-ring.md](bench/perf-ring.md),
and [bench/perf-wake.md](bench/perf-wake.md). Run `53260651276` at `07c173b`
passed both compare and refresh jobs and PR #97 (`a6145b9`, `[skip ci]`)
merged the final `bench/README.md` results and `bench/charts/*.svg`, verified
with `report.py --check` on the downloaded artifact; none of the tracks is a
parity pass. The Global Parity Gate
remains open before M17: historical M13 throughput/latency/RSS and external
syscall-count gaps remain, the final hosted `ubuntu-24.04` ReleaseFast
comparison at `a6145b9` still shows open `async_wake` throughput/latency and
Peak RSS gaps, and the M14 native
Linux diagnostic rerun recorded separate whole-process `strace` counts while
failing at least one threshold on every Tempus-versus-reference row on that host
(diagnostic only). M15 covers performance follow-up and a C17 API, starting with a scoped policy change
for the C boundary. M16, examples, and the uWebZockets migration remain planned or
future; M17 parity remains deferred to the downstream repository. Kqueue runtime
suites run only on native kqueue targets. No released API exists. See
[CODEBASE.md](CODEBASE.md) for implemented
paths.

## Milestone guide

The end goal is to run farbenbuilds/uWebZockets on tempus with the same observable transport behavior.
First establish how the loop accepts work, who owns borrowed data and when callbacks release it. Then
exercise those rules across operating systems and measure the result against the pinned alternatives.

**Completed slice:** [M9](#m9-filesystem-baseline-fs_poll-and-bounded-blocking-work)
is complete for the verified correctness scope, including filesystem requests,
`FsPoll` descriptor readiness, update/stop/cancel/close-drain wiring, bounded
capacity, and no per-request Tempus allocation. [M12](#m12-process-and-signal-watchers)
process and signal watchers and [M13](#m13-simd-differential-tests-layout-proof-and-measured-parity-gates)
SIMD/layout/metrics, Linux backend parity tests, and the zero-dependency
benchmark suite are implemented and verified; evidence and historical records
live in TESTING.md, with measured results in PERFORMANCE.md and open external
parity gaps carried before M17 downstream migration. The M14 hardening tree adds
merged PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark scripts,
unittest tests, and package validation; PR #76 passed all 31 hosted checks,
original `/bench` runs remain historical in TESTING.md, and refactored
`/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment` with 12 backend and 6 parity artifact records and zero failures
(workflow evidence only, not a parity pass). M8 pipes and
TTY reuse the stream
core's write queue, shutdown ordering, cancellation, and close drain over POSIX
descriptor readiness and Windows overlapped named pipe handles.

| Milestone | Scope | Status |
| --- | --- | --- |
| [M0](#m0-build-graph-public-wiring-and-deterministic-test-support) | Build and tests | Complete |
| [M1](#m1-core-loop-handles-requests-timers-completions-and-data-layout) | Loop lifecycle | Complete |
| [M2](#m2-shared-posix-layer-and-linux-io_uring-backend) | Linux backends | Complete |
| [M3](#m3-kqueue-and-iocp-backends-behind-one-internal-contract) | kqueue and IOCP | Complete |
| [M4](#m4-caller-supplied-stdio-executor-work-requests-and-bounded-concurrency) | Bounded executor | Complete |
| [M5](#m5-observers-async-handle-and-timer-integration) | Observers and Async | Complete |
| [M6](#m6-stream-core-and-tcp) | Streams and TCP | Implemented (Linux and Windows x86_64 verified locally) |
| [M7](#m7-udp) | UDP | Implemented (Linux and Windows x86_64 verified locally) |
| [M8](#m8-pipes-and-tty) | Pipes and TTY | Implemented (Linux/Windows verified) |
| [M9][m9-status] | File I/O | Complete (Linux/Windows verified; M17 parity deferred) |
| [M10](#m10-filesystem-tree-links-copy-sendfile-and-fs_event) | File ops/events | Verified; M17 parity deferred |
| [M11](#m11-dns-and-os-random) | DNS and entropy | Verified; M17 parity deferred |
| [M12](#m12-process-and-signal-watchers) | Processes and signals | Verified; M17 parity deferred |
| [M13][m13-status] | Performance | Implemented at `2f7ff24` and `db85413`; open gaps before M17 |
| [M14](#m14-cross-platform-matrix-stress-packaging-ci-and-release-readiness) | Release readiness | Merged; M13 open |
| [M15](#m15-performance-and-c17-api) | Performance and C17 API | Planned, policy update first for C |
| [M16](#m16-completion-and-executor-scaling-lifetime-checks-and-optional-loop-adapters) | Scaling | Planned |
| [M17](#m17-replace-libxev-in-farbenbuildsuwebzockets) | Downstream migration | Planned in uWebZockets |

[m9-status]: #m9-filesystem-baseline-fs_poll-and-bounded-blocking-work
[m13-status]: #m13-simd-differential-tests-layout-proof-and-measured-parity-gates

M10 and M11 are verified on Linux, Windows, macOS Intel, and FreeBSD amd64 by combined-tree
evidence at commit `9681053` (historical); M13 is implemented and verified at `2f7ff24`
with the timer immediate FIFO merged at `db85413` and recorded measurements in
PERFORMANCE.md, the open Global Parity Gate retained, and M17 parity remains deferred;
the `macos-15` ARM runner queued in hosted run `52817360535` is not claimed.

### How to use a milestone

- **Choosing work** - Read the intended outcome and dependencies first. A milestone number indicates
  roadmap order. M15 includes the C API policy decision. The C API does not block M16 or M17.
- **Implementing a slice** - Match the checklist path to the [source map](CODEBASE.md#source-layout)
  and [owner](AGENT_DIRECTORY.md#roster). Use [TESTING.md](TESTING.md) to demonstrate the failure
  before changing the implementation. For completed milestones these failures describe regression cases.
- **Reviewing a change** - Check the observable outcome and the local gate, including cancellation and
  overload. A checked file task alone does not establish runtime support or performance parity.
  Consult the [reference map](#upstream-counterparts-by-milestone) for design comparisons.
- **Making a performance claim** - Follow [PERFORMANCE.md](PERFORMANCE.md) and the
  [global gate](#global-measurable-performance-parity-gate-evaluated-after-correctness).
  M13 measures library workloads. M17 repeats the comparison in the downstream application.

## Non-Negotiable Rules for Every Milestone

- Use Zig 0.17.1 std and native OS interfaces only, including tests, examples, benchmarks and fuzzers.
  Keep development tools separate. Never copy, vendor or link reference code. Keep competitor harnesses external.
- Select backends at comptime without runtime vtables and probe once at init. Prefer Linux io_uring
  with epoll/eventfd fallback.
  No liburing or environment configuration. A C ABI, C callbacks and C headers require the M15 policy change.
- Follow CODEBASE.md and CODING_CONVENTION.md. Use TESTING.md for deterministic red, minimal green,
  refactor and focused/full Debug and ReleaseSafe reruns. Follow PERFORMANCE.md and CONTRIBUTING.md.
- Use caller-supplied `std.Io`, typically `std.Io.Threaded`. Set an explicit concurrency limit and
  use `std.Io.concurrent` for required concurrency. Never create a second pool.
  `std.Io.async` may run inline. Never rely on it for blocking work. Treat `error.ConcurrencyUnavailable`
  as backpressure before acceptance, without blocking or calling back.
- Keep stable caller storage and borrow buffers through cancellation until callback. Only the loop thread
  delivers callbacks, never inline from submit/cancel/close. Accepted requests and closes complete once.
  Observers and timers may repeat within budgets. Bound queues, batches, retries and waits.
- Preserve typed errors and separate raw codes. Distinguish EOF, cancellation, timeout and transport errors.
- Use pure transitions with explicit effects, contiguous hot/cold arrays, generations and comptime offset checks.
  Differential-test comptime-gated vectors against scalar code before benchmarking. No baseline assembly.
- Use `- [ ] path/file.ext - feature` with real extensions, CODEBASE.md paths and tests under `tests/<area>-test/`.

## Upstream Counterparts by Milestone

See [COUNTERPARTS.md](COUNTERPARTS.md) for pinned paths, differences and M11's additional c-ares/c-ares reference.

| Milestone | libuv focus | libxev focus | zio focus |
| --- | --- | --- | --- |
| M0 | CMakeLists.txt, include/uv.h | build.zig, src/main.zig, src/api.zig | build.zig, src/zio.zig, src/ev/tests.zig |
| M1 | docs/design.rst, unix/core.c, timer.c | loop.zig, backend/, heap.zig | ev/loop.zig, completion.zig, heap.zig |
| M2 | unix/linux.c, unix/core.c | backend/io_uring.zig, backend/epoll.zig | ev/backends/linux.zig, linux/*.zig |
| M3 | unix/kqueue.c, win/core.c | backend/kqueue.zig, backend/iocp.zig | ev/backends/kqueue.zig, iocp.zig |
| M4 | threadpool.c, docs/threadpool.rst | ThreadPool.zig, loop.zig | ev/thread_pool.zig, blocking.zig, runtime.zig |
| M5 | unix/loop-watcher.c, poll.c, async.c, timer.c | watcher/{timer,async,stream}.zig | ev/loop.zig, completion.zig |
| M6 | unix/stream.c, tcp.c, net-common.c | watcher/stream.zig, tcp.zig | net.zig, ev/completion.zig |
| M7 | unix/udp.c | watcher/udp.zig | net.zig, ev/completion.zig |
| M8 | unix/pipe.c, tty.c | watcher/stream.zig | fs.zig, ev/completion.zig |
| M9 | unix/fs.c, fs-common.c, fs-poll.c, linux.c | watcher/file.zig | fs.zig, ev/completion.zig, linux/io_uring.zig |
| M10 | unix/fs.c, fs-common.c, fsevents.c | watcher/file.zig, stream.zig | fs.zig, ev/loop.zig |
| M11 | unix/getaddrinfo.c, getnameinfo.c, random.c | none | dns/, random.zig |
| M12 | unix/process.c, signal.c, win/process.c, win/signal.c | watcher/process.zig | process.zig, signal.zig |
| M13 | test/benchmark-*.c, docs/metrics.rst | bench/*.zig, queue.zig, heap.zig | ev/queue.zig, ev/heap.zig, ev/test/ |
| M14 | test/runner.c, .github/, SUPPORTED_PLATFORMS.md | build.zig, .github/ | build.zig, check.sh, .github/ |
| M15 | include/uv.h, docs/src/api.rst | src/c_api.zig, include/xev.h | not listed |
| M16 | queue.h, threadpool.c, async.c | queue.zig, ThreadPool.zig | ev/queue.zig, ev/completion.zig |
| M17 | docs/design.rst | src/main.zig, watcher/, backend/ | ev/root.zig, ev/loop.zig, ev/completion.zig |

## Global Measurable Performance Parity Gate (Evaluated After Correctness)

No speed claim is made until measurements exist in this tree. Benchmark only after deterministic tests
pass, using identical workloads in separate external harnesses: pinned libxev
`a8090ddf385af40c05c1d24c202646eaeed23ec8`, pinned lalinsky/zio
`732606d7bba70570f9482ea481b1d83f569937aa`, and tempus ReleaseSafe. Workloads:
timer churn, async wake round-trip, loopback TCP echo/read/write, UDP datagram exchange, cancellation,
and close-drain under matched handle counts and fixed seeds. Record host CPU, OS, Zig version, flags,
run counts, allocation counts, syscalls, throughput, p50/p99 latency, and peak RSS. Passing thresholds:
throughput at least 95% of each reference; p50 and p99 latency at most 1.10x each reference; peak RSS
at most 1.05x at matched handles; Tempus allocations per accepted request equal zero; syscalls per
completed readiness operation no greater than each reference; per-iteration work bounded by the
configured batch budget, ready-event count, and O(log n) timer operations. Any failed gate blocks the
milestone and the uWebZockets replacement rollout. Each milestone below also states its local gate.

## M0: Build Graph, Public Wiring, and Deterministic Test Support

Make the build and deterministic test harness available before adding asynchronous behavior.

**Depends on:** nothing; first code change.

**Test first (red):** `tests/check-test/root_surface_test.zig` imports the `tempus` module and checks
the public declarations; it first failed because the module and build graph did not exist.

**Failure evidence:** unresolved module/declaration error, not a setup or compiler-version mismatch.

**Acceptance:** Debug and ReleaseSafe test steps, check step, and target override scaffolding build; no
third-party dependency appears in the manifest; library sources contain no test blocks.

**Gate:** module compiles with zero dependencies; formatting and check steps pass; parity was
deferred to M13 and is now recorded in PERFORMANCE.md.

### File tasks for M0

- [x] build.zig - define Zig 0.17.1 module/library, check/test/override steps; zon has no dependencies.
- [x] src/root.zig - expose public entry point and planned re-exports with explicit types.
- [x] src/core/error.zig - define error taxonomy, raw OS code result storage, nonallocating map hooks.
- [x] tests/main.zig - aggregate every category test file Tachyon-style for Debug and ReleaseSafe.
- [x] tests/support.zig - deterministic fake backend, injected clock, manual gates, bounded waits.
- [x] tests/check-test/root_surface_test.zig - prove module surface, no deps, no library test blocks.

## M1: Core Loop, Handles, Requests, Timers, Completions, and Data Layout

Give callers a predictable point at which they can reuse a request, buffer or handle.

**Depends on:** M0.

**Test first (red):** `tests/loop-test/phase_order_test.zig` and `tests/loop-test/timer_order_test.zig`
fail because loop phases, pure transitions, and timer heap behavior are absent.

**Failure evidence:** missing loop/handle/request behavior on the deterministic fake backend, identical
failure with wall-clock removed.

**Acceptance:** eight-phase iteration order, bounded batch budgets, cached monotonic time, ref/unref
alive rules, async close ordering, timer rearm/stop, handle walk, run/run_now/stop/update_time/now;
pure transitions return explicit effect lists; hot arrays have generation counters and comptime layout
assertions; callbacks never run inline.

**Gate:** O(log n) timer operations, zero Tempus per-request allocation, bounded batches and queues;
external libxev/zio parity measured in M13.

### File tasks for M1

- [x] src/loop/loop.zig - implement lifecycle, phase order, time cache, effects, alive and ref/unref rules.
- [x] src/core/handle.zig - implement base state, ref/active flags, adoption, close drain and ordering.
- [x] src/core/request.zig - iterative state machine, embedded links, one active submission, cancel state.
- [x] src/core/completion.zig - locked bounded FIFO splice, lock release before callbacks, next batch.
- [x] src/loop/timer.zig - loop min-heap with stored index, one-shot/repeat rearm, disarm, timeout derive.
- [x] tests/loop-test/phase_order_test.zig - prove phase order, budgets, alive, stop, deferral.
- [x] tests/loop-test/timer_order_test.zig - prove deadline order, rearm, stop, boundary clock values.
- [x] tests/request-test/lifecycle_test.zig - prove state progression, links, reuse, generation checks.

## M2: Shared POSIX Layer and Linux io_uring Backend

Run the same Linux loop when io_uring is available and when policy or capabilities require epoll.

**Depends on:** M1.

**Test first (red):** `tests/platform-test/io_uring_test.zig` fails to submit, poll, cancel, and reap
through the compile-time Linux backend; `tests/platform-test/epoll_test.zig` fails registration, wake,
poll, timeout, and cancellation translation when the ring is unavailable or forced off.

**Failure evidence:** fake-backend contract passes while io_uring lacks setup/opcode probes, SQ/CQ
submission, fallback, or terminal CQE safety, and epoll lacks registration, wake, timeout, or
cancellation translation.

**Acceptance:** Linux prefers io_uring via Zig 0.17.1 `std.os.linux.IoUring` without liburing: OS
selected at compile time and setup and opcode probes run once per loop at init; automatic fallback to
epoll and eventfd when the ring is unavailable, blocked, or lacks a required baseline opcode, while
resource and unexpected errors propagate; test-only override forces ring or epoll, with no live backend
switch or request replay. Ring path: bounded SQ/CQ batches, fair drain, backpressure, safe cancellation,
and stable request/fd/buffer storage until the terminal target CQE; optional registered files/buffers
and multishot accept/recv opt-in, capability-gated, and disabled by default, with no kernel-version
assumptions. Epoll fallback:
readiness for sockets, pipes, and pollable descriptors; eventfd wake; nonblocking syscalls for ready
operations; portable timer timeout; close only after backend references end; descriptor
adoption/duplication rules; raw OS error mapping preserved; no callback inline during cancel or close;
loops/pipes/ephemeral loopback only in tests.

**Gate:** correctness only: at most one blocking poll per iteration, no busy wait, bounded ready-event
processing, exactly-once safe cancellation and close, no inline callback, and selection/fallback proven
by tests. Benchmarks, including forced-epoll comparison, were deferred to M13 and are now
recorded in PERFORMANCE.md; uWebZockets parity is deferred to M17.

### File tasks for M2

- [x] src/platform/posix.zig - shared POSIX descriptors, sockets, paths, clock, errors, syscall ops.
- [x] src/platform/linux.zig - fallback epoll register/update, eventfd wake, readiness, cancel, close.
- [x] src/platform/linux.zig - compile-time OS, per-loop init setup/opcode probes, forced override, fallback.
- [x] src/platform/io_uring.zig - ring submit/poll, bounded SQ/CQ batching, fair drain, backpressure.
- [x] src/platform/io_uring.zig - safe cancellation, terminal target CQE retention, error propagation.
- [x] src/platform/io_uring/optional.zig - opt-in, capability-gated registered files/buffers and multishot accept/recv.
- [x] tests/platform-test/epoll_test.zig - prove readiness, wake, timeout, rearm, cancel, stale fd.
- [x] tests/platform-test/io_uring_test.zig - prove denied/available selection, fallback, CQE races.
- [x] tests/contract-test/close_drain_test.zig - prove close rejects, drains, callback once, no free.

## M3: kqueue and IOCP Backends Behind One Internal Contract

Keep callback and cancellation semantics stable across readiness and completion backends.

**Depends on:** M2; backend contract and fake backend.

**Test first (red):** `tests/platform-test/kqueue_test.zig` and `tests/platform-test/iocp_test.zig`
fail the shared register/update/arm-wake/poll/translate/cancel contract.

**Failure evidence:** contract scenarios fail on the selected backend; cross-target compile-only
checks report missing backend symbols before implementation.

**Acceptance:** compile-time dispatch only, no runtime vtables; BSD/macOS kqueue filters and
EVFILT_USER wake; queued target submitted before cancellation so target and distinct caller-owned
cancel callbacks deliver once in order before release and close; kqueue flushes ready targets before
cancel with full filter-bit merge across bounded batches, updates filters transactionally with
rollback and generation advance on failed registration, and rejects duplicate tokens including pending
cancels; Windows IOCP with PostQueuedCompletionStatus wake, CancelIoEx plus matching completion record,
distinct HANDLE/SOCKET wrappers with caller-owned bound registrations, idempotent repeated bind on
the same wrapper, reservation before bind so pre-bind validation or capacity rejections never associate
a wrapper while a post-bind OS submission failure still leaves it associated even if the slot rolls
back, foreign port/key rejection before acceptance, wrapper invalidation at close, and fresh bind on raw
handle reuse, plus buffers retained until the matching packet; ready-event batches retained on QueueFull,
drained after completions with atomic reservation of target/cancel capacity before destructive backend
work, and retried without extra poll; epoll can cancel undelivered readiness while kqueue preserves an
already ready target; unavailable features return NotSupported including 32-bit kqueue user-data
generation truncation; raw OS codes preserved including 995, with WSAEINTR 10004 mapped in direct
event_result; runtime gates only where runners exist.

**Gate:** one poll per iteration, no busy wait, no leaked OS handle, callback-once invariants;
cross-reference parity via M13.

### File tasks for M3

- [x] src/platform/kqueue.zig - readiness, EVFILT_USER wake, transactional filters, flush before
  cancel with multi-filter merge, reported-readiness deduplication, bounded batch draining, fault
  retention, duplicate tokens, close; 64-bit user data, 32-bit NotSupported.
- [x] src/platform/windows.zig - IOCP overlapped core, caller-owned binding records with OS proof,
  reserve-before-bind rejection without association, post-bind submission failure retaining association
  after slot rollback, wrapper close invalidation, queue wake, CancelIoEx record wait, wrappers.
- [x] tests/platform-test/kqueue_test.zig - prove wake, readiness, submit-before-cancel ordering,
  transactional update, duplicate tokens, batch-limit flush, and retained close without duplicate
  flush.
- [x] tests/platform-test/kqueue_ops_test.zig - prove loop cancellation callbacks, retained close
  draining without extra poll, multi-filter socket merge, and injected fault rollback/retention.
- [x] tests/platform-test/iocp_test.zig - prove wake, cancel record, close drain, handle separation,
  capacity/batch, loop 995 mapping, and direct event_result 10004 mapping.
- [x] tests/platform-test/iocp_ops_test.zig - prove socket round trip, socket cancel retention, loop
  cancellation callbacks, and retained packet retry through normal run_now.
- [x] tests/platform-test/iocp_binding_test.zig - prove foreign pipe/socket backend rejection,
  same-port key mismatch, idempotent wrapper rebind, deterministic handle reuse with repeated I/O,
  pre-bind rejected submission without association, wrapper close error handling, and invalidation
  after close.

## M4: Caller-Supplied std.Io Executor, Work Requests, and Bounded Concurrency

Let blocking work progress without tying up the loop or creating another thread pool.

**Depends on:** M1 completion path; M2/M3 wake.

**Test first (red):** `tests/concurrency-test/inline_test.zig`, `overload_test.zig`, and
`cancellation_race_test.zig` fail because work requests, bounded concurrency, and completion handoff
are absent.

**Failure evidence:** inline `std.Io.async` task completion is conflated with user callback, overload
queues or blocks instead of rejecting before acceptance, or cancellation double-completes.

**Acceptance:** caller owns `std.Io`/`std.Io.Threaded` and outlives outstanding work; no second pool or
per-request Tempus allocation; `std.Io.async` never offloads blocking loop work; `std.Io.concurrent`
uses explicit `concurrent_limit`; `error.ConcurrencyUnavailable` rejects before acceptance with no
callback, no loop block, and caller retry; worker runs blocking call without internal locks, stores
result, posts completion, wakes poller; loop never invokes user code under lock; cancellation race
linearizes to one terminal outcome; shutdown drains queued work and never touches freed state;
deterministic gate/seed replay yields identical ordering in Debug and ReleaseSafe.

**Gate:** zero Tempus per-request allocations, bounded concurrent slots and queue depth, exactly-once
callback and no loop-thread blocking; external executor parity via M13.

### File tasks for M4

- [x] src/executor/executor.zig - caller std.Io binding, explicit limit, backpressure, posting, cross wake.
- [x] src/executor/work.zig - generic work request, caller result storage, Busy/Canceled, loop callback.
- [x] src/executor/state.zig - lifecycle, slot state, and config validation transitions.
- [x] src/platform/platform.zig - LinuxExecutor, KqueueExecutor, and WindowsExecutor specializations.
- [x] tests/executor-test/executor_test.zig - prove inline task deferral, slots, posting, shutdown.
- [x] tests/executor-test/executor_state_test.zig - prove state transitions, validation, rollback.
- [x] tests/work-test/work_test.zig - prove work lifecycle, cancellation, close drain, callback once.
- [x] tests/loop-test/ops_rollback_test.zig - prove submitted-request rollback and cancel publish.
- [x] tests/concurrency-test/inline_test.zig - pinned async smoke test asserts deferred user callback.
- [x] tests/concurrency-test/overload_test.zig - limited(1) gate asserts backpressure and retry.
- [x] tests/concurrency-test/cancellation_race_test.zig - both orderings give one terminal outcome.
- [x] tests/concurrency-test/cancellation_support.zig - shared cancellation race fixtures.
- [x] tests/concurrency-test/cancellation_replay_test.zig - fixed-seed cancellation replay.
- [x] tests/concurrency-test/live_executor_test.zig - live OS-backend executor poller wake.
- [x] tests/support/deferred_io.zig - deterministic deferred std.Io task fixture.
- [x] tests/support/gated_io.zig - gated std.Io fixture for overload and ordering.
- [x] tests/check-test/root_surface_test.zig - work and executor root re-export coverage.

## M5: Observers, Async Handle, and Timer Integration

Let callers observe loop phases and wake the loop from another thread without racing close.

**Depends on:** M1 loop phases and timer; M2/M3 readiness and wake; M4 bounded concurrency.

**Test first (red):** observer/async tests under `tests/observers-test/` and `tests/async-test/`
plus `tests/support/{observer_backend,blocking_wake_backend}.zig` cover phases, budgets, poll rearm/rollback,
kqueue live poll, Windows IOCP NotSupported, typed send, races, stop/close drain, and wake.

**Failure evidence:** wrong-phase/inline callback, stale token, lost/duplicate wake, rearm
double-fire, or request/close callback ordering.

**Acceptance:** observers follow phase budgets and may repeat; poll registers only while started,
updates persistent or one-shot registrations with bounded retry/rollback, rejects stale tokens,
and drains close cancels; Linux epoll/kqueue are persistent, io_uring one-shot, Windows IOCP
returns NotSupported; timers rearm in deadline order; `Async.send` returns typed Closing/Busy/
QueueFull, coalesces wake, defers loop-thread completion callbacks, and close drains in-flight
producers before the once-only close callback; producers keep handle/loop alive until sends return.

**Gate:** bounded phases, no busy wait, stale/lost wake safety; local Debug/ReleaseSafe suites and
check passed; parity via M13; combined-tree hosted results at `9681053` are recorded in TESTING.md;
the `macos-15` ARM test job remained queued and is not claimed.

### File tasks for M5

- [x] src/loop/observers.zig - idle/prepare/check/poll state, token registry, phase budgets.
- [x] src/loop/async.zig - async lifecycle, typed thread-safe send, coalesced wake, close drain.
- [x] src/loop/observers_driver.zig - poll register/update/rearm/cancel retry, stale tokens, close drain.
- [x] src/loop/poll_rearm.zig - bounded rearm retry/rollback and backend capability helpers.
- [x] src/loop/async_driver.zig - async start/stop, completion-phase batch, wake wiring, close drain.
- [x] src/loop/snapshot.zig - bounded fair rotating handle snapshots with mutation rechecks.
- [x] src/loop/drive.zig - eight-phase driver wiring timer, observer, poll, async, close phases.
- [x] tests/observers-test/observers_test.zig - phase order, budgets, poll lifecycle, mutations.
- [x] tests/observers-test/observers_oneshot_test.zig - one-shot rearm, stale tokens, cancel retry.
- [x] tests/observers-test/observers_rearm_test.zig - rearm QueueFull retry/rollback, cancel races.
- [x] tests/observers-test/observers_platform_test.zig - kqueue live poll, Windows IOCP NotSupported.
- [x] tests/async-test/async_test.zig - coalescing, typed send, deferral, stop/close, live wake.
- [x] tests/async-test/async_race_test.zig - blocking run/close drain and concurrent send races.
- [x] tests/support/observer_backend.zig - deterministic persistent/one-shot poll backend fixture.
- [x] tests/support/blocking_wake_backend.zig - deterministic blocking poll/wake fixture.

## M6: Stream Core and TCP

Let a TCP peer slow down or disconnect without losing queued bytes or stranding a borrowed buffer.

**Depends on:** M1 request/handle; M2/M3 readiness; M4 cancellation semantics.

**Test first (red):** the stream core subset was added test-first in
`tests/stream-test/{stream,cancel_race,write_progress}_test.zig` with
deterministic fake-transport fixtures
`tests/support/{stream_transport,stream_fixture}.zig`; TCP loopback, bounded
accept queue, typed-error, close drain, and reentrant tests live in
`tests/tcp-test/tcp_test.zig`, refused-connect typed error and raw OS code
coverage lives in `tests/tcp-test/tcp_refusal_test.zig`, and deterministic
driver coverage lives in
`tests/tcp-test/{stream_capability,stream_fallback,stream_teardown,token_routing}_test.zig`
and fixtures `tests/support/{fake_stream_backend,stream_stubs,socket_pair}.zig`. Platform
socket tests live in `tests/platform-test/socket_test.zig` and Windows stream
tests in `tests/platform-test/iocp_stream_test.zig`.

**Failure evidence:** stream tests first failed on the missing stream module,
then prove full queues, a second read, truncation, cancel states and close
ordering; TCP tests first failed on the missing `src/network/tcp/tcp.zig` module and
now pass on io_uring direct SQEs and forced epoll readiness fallback with bounded
ephemeral loopback traffic. Deterministic driver tests prove per-kind ring
capability selection before acceptance without replay or staged SQEs, token
namespace isolation and stale/forged token rejection, shared-waiter
rearm/teardown rollback, late partial write progress after accepted cancel
settling once while retaining the prefix, accepted-socket SIGPIPE suppression
and raw setup errno, and Windows pre-bind validation leaving wrappers unbound
and rebindable.

**Acceptance:** generic stream read, write queue, shutdown, and close drain; TCP listen, accept,
connect, read, write, and shutdown; one active read per stream; caller-configured bounded write and
accept queues returning QueueFull without loss; partial progress explicit; buffers borrowed through
callback and cancellation; cancellation outcomes Canceled/Busy/state-consistent; end-of-stream distinct
from error; adoption and one-time descriptor close; ephemeral loopback sockets only; direct SQEs for
accept, connect, send, and receive on sockets the ring supports, with one-shot readiness fallback
elsewhere and no replay; tests cover success, typed error, cancel, and close paths.

**Delivered (stream core and TCP):** generic stream read, write queue, shutdown,
and asynchronous close drain over comptime transport hooks; real loop callbacks
through caller-owned handle/request/completion state; caller-configured bounded
write queue returning `QueueFull` without loss; partial progress explicit with
no replay; borrowed buffers through callback and cancellation; cancellation
outcomes `Canceled`/`Busy`/state-consistent; EOF distinct from raw errors; close
cancels queued work and drains active work before its once-only callback and
transport close. Late partial write progress after accepted cancellation settles
once as `Canceled` while retaining the accepted prefix amount and suppressing
suffix resubmission. Synthetic stream cancellations without a backend OS
completion keep `OsDomain.none`/0; explicit `loop.cancel_operation` and
backend-reported cancellation completions preserve raw `ECANCELED`/995 codes.
TCP listen, accept, connect, read, write, shutdown,
adoption, caller-owned stable accept/connect requests, bounded accept queues,
typed errors with raw OS codes, one-time descriptor close, cancel races,
reentrant callbacks, and disjoint observer/operation/stream token namespaces
with isolated generations and stream wait flag are implemented in
`src/network/tcp/*.zig` over `src/loop/stream_driver.zig` and
`src/loop/stream_driver/types.zig`. Linux ring core
capabilities (poll_add, timeout, async_cancel, read/write) are separate from
per-kind accept/connect/send/recv/sendmsg/recvmsg support: supported kinds use
direct accept/connect/send/recv/sendmsg/recvmsg SQEs with stable storage, and
unsupported kinds select
readiness before acceptance with no replay or staged SQE. Epoll, kqueue, and
ring readiness use nonblocking syscalls with EAGAIN/would-block rearm and
`SO_ERROR` connect checks. Windows IOCP uses overlapped AcceptEx/ConnectEx with
context update, validates accept state/address length and probes extensions
before binding so pre-bind rejections leave wrappers unbound and rebindable,
and retains slots/accepted sockets through cancellation until the matching
packet. POSIX accepted sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where
available; sends use `MSG_NOSIGNAL` where available and setup failures preserve
raw errno. Known limits: IPv4 endpoints only, fixed queue/slot bounds,
no Windows readiness stream fallback, `NotSupported` on 32-bit kqueue generation
user data, and opt-in multishot/registered buffers disabled by default. Local
Linux Debug/ReleaseSafe tests verify Linux and deterministic paths; native
Windows x86_64 Zig 0.17.1 verification on commit d7e2e76 passed 528/567 per
suite with 39 skipped per suite in both modes, including IOCP stream and
loopback TCP tests (see [TESTING.md](TESTING.md) for central evidence and guard
notes). Kqueue stream tests run only on native kqueue targets; combined-tree
evidence at `9681053` is recorded in [TESTING.md](TESTING.md).

**Gate:** bounded queues and batches, no per-request allocation, direct SQE network operations on
supported sockets with one-shot fallback and no replay, callback on loop thread once; TCP parity via M13.

### File tasks for M6

- [x] src/stream/stream.zig - stream state, one read, bounded queues, shutdown, drain, cancellation.
- [x] src/stream/requests.zig - stream request wrappers, progress, cancellation state.
- [x] src/stream/admission.zig - race-aware admission, rollback handoff, close cancellation.
- [x] src/network/tcp/tcp.zig - listen/accept/connect/read/write/shutdown, adoption, typed errors, raw code.
- [x] src/network/tcp/listener.zig - bounded accept queue, close drain, and listener lifecycle.
- [x] src/network/tcp/transport.zig - TCP transport hooks, connect flow, read/write/shutdown cancellation.
- [x] src/network/tcp/requests.zig - caller-owned stable accept/connect request wrappers.
- [x] src/loop/stream_driver.zig - generation-tagged direct/readiness socket driver, shared waiters, cancellation.
- [x] src/loop/stream_driver/types.zig - token/token-namespace helpers, slot/wait state, ready syscalls.
- [x] src/platform/contract.zig - shared token namespaces, ring core vs per-kind capability masks, stream op kinds.
- [x] src/platform/socket.zig - cross-platform socket wrapper and Windows pre-bind/overlapped helpers.
- [x] src/platform/posix/net.zig - POSIX socket results, accepted-socket setup, raw errno, SIGPIPE-safe sends.
- [x] src/platform/windows/net.zig - Winsock declarations, extensions, and socket calls.
- [x] src/platform/linux.zig - per-kind stream capability queries, direct/readiness fallback, ring waiters.
- [x] src/platform/windows.zig - overlapped AcceptEx/ConnectEx/send/recv with pre-bind validation.
- [x] tests/stream-test/stream_test.zig - prove QueueFull, one read, shutdown, buffer lifetime.
- [x] tests/stream-test/cancel_race_test.zig - prove cancel admission races, close retry,
  direct adopted-socket partial cancel progress, and synthetic cancel with no raw OS code.
- [x] tests/stream-test/write_progress_test.zig - prove suffix retry, cumulative progress, bounded drains.
- [x] tests/tcp-test/tcp_test.zig - prove loopback ops, EOF, cancel, close drain, reentrant calls.
- [x] tests/tcp-test/tcp_refusal_test.zig - prove refused connect preserves typed error and raw OS code.
- [x] tests/tcp-test/stream_capability_test.zig - prove ring per-kind gaps, no staged SQE, ring readiness fallback.
- [x] tests/tcp-test/stream_fallback_test.zig - prove pre-acceptance fallback without replay and accept-once.
- [x] tests/tcp-test/stream_teardown_test.zig - prove rearm/finish failure rollback and close retry ordering.
- [x] tests/tcp-test/token_routing_test.zig - prove namespace isolation, stale/forged tokens, owner-only routing.
- [x] tests/platform-test/socket_test.zig - prove accepted SO_NOSIGPIPE, typed peer-close send, raw setup
  errno, and UDP configure/local-endpoint failure capture with validation clearing.
- [x] tests/platform-test/iocp_stream_test.zig - prove Windows pre-bind validation, cancel slot retention, close drain.
- [x] tests/support/fake_stream_backend.zig - deterministic direct/readiness stream backend fixture.
- [x] tests/support/stream_stubs.zig - concretely typed unsupported stream hooks (`support.UnsupportedStreamBackend`).
- [x] tests/support/socket_pair.zig - connected nonblocking loopback socket pair fixture.
- [x] tests/check-test/layout_test.zig - verify implemented source and TCP/UDP test/helper paths.

## M7: UDP

Preserve datagram boundaries and make truncation visible to the receiver.

**Status:** Implemented (Linux and Windows x86_64 verified locally).

**Depends on:** M1 request/handle; M2/M3 readiness; M6 stream error conventions.

**Test first (red):** `tests/udp-test/udp_test.zig` fails bind/send/receive and lifecycle scenarios.

**Failure evidence:** address handling is wrong, receive buffer truncation/error is silent, or cancel
and close race with buffer use.

**Acceptance:** UDP bind, send, receive, and address/endpoint handling; one active receive per socket
state; caller-owned buffers and address storage validated before acceptance; direct SQE send/receive on
supported sockets with one-shot readiness fallback and no replay; cancellation and close drain; typed
errors with raw OS code; NotSupported where a platform option is unavailable; ephemeral loopback only,
no external traffic.

**Gate:** bounded receives and drain budgets, zero per-request allocation, direct SQE send/receive on
supported sockets with one-shot fallback, no replay, no over-read of caller buffer; UDP parity via M13.

### File tasks for M7

- [x] src/network/udp/udp.zig - bind/send/receive, address conversion, state, cancel/close, platform options.
- [x] src/network/udp/udp.zig - direct SQE send/receive on supported sockets, caller endpoint storage.
- [x] src/network/udp/udp.zig - one-shot readiness fallback where direct SQE is unsupported, no replay.
- [x] tests/udp-test/udp_test.zig - loopback exchange, boundary datagrams, colliding bind raw
  failure/retry, cancel, close, errors.
- [x] tests/udp-test/udp_deterministic_lifecycle_test.zig - pre-acceptance bounds, send cancel/close,
  simultaneous sends, zero-length datagrams, retry.
- [x] tests/platform-test/iocp_udp_test.zig - Windows IOCP truncation, cancel slot retention, close ordering.
- [x] tests/platform-test/socket_test.zig - UDP configure/local-endpoint raw failure capture and validation clearing.

Implemented with helpers `src/network/udp/requests.zig` and
`src/platform/datagram.zig`, Linux independent SENDMSG/RECVMSG probes in
`src/platform/io_uring/sys.zig`, Linux input `MSG_TRUNC` recvmsg (other POSIX
targets report copied length with the output truncation flag), Windows
overlapped WSARecvFrom/WSASendTo with synchronous or deferred WSAEMSGSIZE
truncation, synchronous UDP setup/configure/bind/local-endpoint raw failures
captured on the socket before cleanup with validation clearing, and
deterministic, lifecycle, ring capability, platform socket, and native IOCP UDP
tests in `tests/udp-test/` and `tests/platform-test/{iocp_udp,socket}_test.zig`.
Local Linux Debug and ReleaseSafe runs pass; native Windows x86_64 Zig 0.17.1
verification on commit d7e2e76 passed 528/567 per suite with 39 skipped per
suite in both modes, including IOCP UDP and loopback UDP tests (see
[TESTING.md](TESTING.md) for central evidence and guard notes). Kqueue UDP
suites run only on native kqueue targets; combined-tree evidence at `9681053`
is recorded in [TESTING.md](TESTING.md).

## M8: Pipes and TTY

Reuse stream ownership rules for pipes and make terminal capability limits explicit.

**Status:** Implemented (Linux and Windows x86_64 Debug and ReleaseSafe verified
locally; Windows coverage is IOCP named pipes and hermetic TTY tests without a
physical console, not POSIX pipe/PTY; Windows/macOS/BSD cross-target checks pass;
kqueue pipe/TTY runs only on native kqueue targets; combined-tree hosted results
at `9681053` are recorded in TESTING.md).

**Depends on:** M6 generic stream; M2/M3 descriptor backends.

**Test first (red):** `tests/pipe-test/pipe_test.zig` first failed to compile because `tempus.pipe` was
absent; after the pipe slice, `tests/tty-test/tty_test.zig` first failed to compile because `tempus.tty`
and `platform.tty` were absent.

**Failure evidence:** unresolved M8 module and declaration errors, then pipe tests proving EOF,
QueueFull, cancellation, close drain, partial-write readiness resumption, shutdown ordering,
active-write close drain, Unix half-close shutdown, broken-write raw `EPIPE` without process-wide
SIGPIPE changes, Linux pending-SIGPIPE preservation and mask restoration, and descriptor adoption;
TTY tests proving PTY controls, split query/resize capabilities, read/write, cancellation, close
drain, and explicit `NotSupported` on non-terminal descriptors.

**Acceptance:** Unix sockets and anonymous pipes with stream read/write/close drain; terminal and
console streams with platform-specific control behind platform modules; unavailable operations return
NotSupported; EOF, cancellation, and errors distinct; adoption closes once; bounded queues; tests use
pipes, loopback sockets, and in-memory/console substitutes without host state dependence.

**Gate:** bounded operations, no leaked descriptors, callback once on loop thread; pipe/TTY parity via
M13.

### File tasks for M8

- [x] src/stream/pipe.zig - Unix/anonymous pipe adoption, read/write, shutdown, drain, named pipe hooks.
- [x] src/stream/tty.zig - terminal/console operations with capability checks and NotSupported results.
- [x] tests/pipe-test/pipe_test.zig - prove EOF, QueueFull, cancel, close, descriptor adoption.
- [x] tests/pipe-test/readiness_test.zig - partial-write resumption, shutdown ordering, close drain, hook gate.
- [x] tests/pipe-test/sigpipe_test.zig - Linux pending SIGPIPE preservation and mask restoration.
- [x] tests/tty-test/tty_test.zig - prove available TTY behavior and NotSupported without emulation.

Implemented with `src/platform/pipe.zig`, `src/platform/tty.zig`,
`src/platform/windows/pipe.zig`, `src/platform/windows/stream.zig`,
`src/loop/stream_driver/pipe.zig`, and `src/loop/stream_driver/attach.zig`.
POSIX descriptors use one-shot epoll/kqueue/io_uring poll readiness with EAGAIN
rearm and no direct pipe SQE or replay; Unix sockets support half-close shutdown
while anonymous pipe ends reject it explicitly; Unix sockets keep
`MSG_NOSIGNAL`/`SO_NOSIGPIPE`, macOS/NetBSD use per-descriptor
`F_SETNOSIGPIPE`, and Linux or FreeBSD/OpenBSD use per-thread signal masking
without global signal changes. Linux preserves pre-existing pending SIGPIPE,
consumes only newly generated pending SIGPIPE with bounded interrupted-wait
retries and checked mask restoration, and selects `rt_sigtimedwait_time64`
where required; unsupported targets return `NotSupported` instead of an unsafe
raw write. Windows adopts only overlapped named pipe handles through
`BoundHandle` and IOCP handle slots, rejecting synchronous and anonymous
handles; pipe writes distinguish `BrokenPipe` from read EOF with raw Windows
codes for immediate and deferred completions. TTY capabilities split window
query and resize flags, non-terminal controls return `NotSupported`, and
Windows console bounds widen signed coordinates with ABI assertions before
validation. TTY testing uses hermetic pseudo-terminals on Linux and supported
kqueue targets; Windows console mapping and rejection tests avoid requiring a
host console. `tests/platform-test/iocp_pipe_test.zig` plus
`iocp_binding_test.zig` cover Windows named-pipe adoption, broken writes, active
cancellation, close drain, and synchronous-handle rejection.

## M9: Filesystem Baseline, fs_poll, and Bounded Blocking Work

Keep file operations off the loop thread when native asynchronous submission is unavailable.

**Status:** Correctness complete; Linux and Windows x86_64 verified locally in
Debug and ReleaseSafe (Windows baseline, admission/planning, deterministic
`FsPoll`, and IOCP `NotSupported`; M13 measured results are in PERFORMANCE.md
and M17 parity remains deferred).

**Depends on:** M2 ring backend and descriptor/path helpers; M4 caller-supplied executor and work requests.

**Test first (red):** `tests/fs-test/fs_test.zig` and `tests/fs-test/fs_poll_test.zig` fail because
filesystem requests and fs_poll are absent. Scope note: fs_poll means descriptor readiness on
caller-borrowed pollable files/descriptors over the shared M5 poll driver; libuv path polling
(`fs-poll.c`, `fs_poll.rst`) is reference context only and no path polling is implemented.

**Failure evidence:** blocking FS call runs on loop thread, temporary OS storage outlives callback,
or insufficient caller result capacity silently truncates.

**Acceptance:** supported file read and write via io_uring when the ring backend is selected, with borrowed
caller buffers and capacity checks; operations the ring cannot serve are classified before submit and
planned onto bounded caller-supplied std.Io concurrency, with no replay and no post-submit backend switch;
asynchronous open, close, stat, access, chmod, chown, utime, link, mkdir, rename, and unlink with callbacks
on the loop thread; fs_poll readiness on pollable files/descriptors; paths, buffers, and result storage
borrowed until callback and validated before submission; OS internal allocations released before callback;
typed capacity errors; raw OS errors preserved; cancellation Busy/Canceled rules; shutdown drains work.

**Gate:** zero per-request allocation in Tempus, bounded concurrency and queue depth, no blocking syscall
on loop thread, one backend plan per request before submit, no replay, no temp allocation leak; M9
correctness is complete, M13 baseline SIMD/backend results are recorded in PERFORMANCE.md, and
downstream FS parity under M17 remains deferred and is not claimed here.

### File tasks for M9

- [x] src/filesystem/fs.zig - supported file read/write via ring, borrowed buffers, capacity, terminal CQE.
- [x] src/filesystem/fs.zig - unsupported FS operations planned before submit on bounded std.Io executor, no replay.
- [x] src/filesystem/fs.zig - baseline open/close/stat/metadata requests, paths, typed errors.
- [x] tests/fs-test/fs_test.zig - prove all baseline ops, errors, capacity, cancel, close, raw code.
- [x] src/filesystem/fs.zig - fs_poll readiness and update/cancel/close wiring.
- [x] tests/fs-test/fs_poll_test.zig - prove readiness, update, cancel, close, no inline callback.
- [x] tests/fs-test/fs_poll_update_test.zig - prove transactional updates, duplicate rejection, reuse.

## M10: Filesystem Tree, Links, Copy, sendfile, and fs_event

Expose partial progress and platform limits during file copies, transfers and change notification.

**Depends on:** M9 filesystem baseline and M4 concurrency; M2/M3 native event support.

**Test first (red):** `tests/fs-test/fs_tree_test.zig`, `copy_test.zig`, and `fs_event_test.zig` fail
because extended filesystem operations and event watchers are absent.

**Failure evidence:** realpath/copy buffers are insufficient, copy progress is hidden, or unsupported
fs_event silently emulates different semantics.

**Status:** Implemented and verified on Linux, Windows, macOS Intel, and FreeBSD amd64 by
combined-tree evidence at commit `9681053` (M13 results are in PERFORMANCE.md and M17 parity
remains deferred; the `macos-15` ARM test job remained queued without a runner in hosted run
`52817360535` and is not claimed).

**Acceptance:** readlink, realpath, walk, and copyfile always select the bounded worker plan before
submission; sendfile selects sequenced positional direct io_uring alternating read/write chunks when
ring read/write is supported and otherwise selects the bounded worker plan before submission, with one
plan preselected and no replay or post-submit backend switch; native fs_event where supported; walk and
sendfile progress explicit; bounded buffers and capacities; unsupported targets return NotSupported;
fs_event callbacks delivered on the loop thread in completion phase, never from a worker; close drain
cancels watchers; no external data or host-specific locale assumptions in tests.

**Implementation notes:** readlink, realpath, walk, and copyfile run on the worker plan selected before
submit onto bounded std.Io concurrency with no replay. sendfile preselects sequenced positional direct
`io_uring` alternating read/write chunks when ring read/write is supported and otherwise the bounded
worker plan; no request replays or switches backend after submission. Worker copyfile/sendfile supports
cooperative cancellation and coherent, monotonic 64-bit `Progress` published through tagged 32-bit
slots safe on 32-bit targets such as `x86-linux-musl`. M10 implementation modules include
`src/filesystem/sendfile.zig`, `src/filesystem/worker.zig`, and
`src/loop/fs_event_driver/token.zig` alongside the existing filesystem and watcher modules. Native
`fs_event` uses Linux inotify over epoll or io_uring readiness, kqueue vnode events on BSD/macOS, and
Windows overlapped ReadDirectoryChangesW with cancel/drain. Path preparation runs on the caller-supplied
bounded executor and touches only caller state; backend registration runs on the loop in the completion
phase, pending starts drain on stop and close, and failures preserve raw OS codes. Caller paths,
buffers, and per-watcher scratch stay borrowed; callbacks run in the completions phase only. Flags
expose create, delete, modify, rename, attrib, revoked, and overflow with platform differences: Linux
maps only known inotify flags so terminal records carrying unmapped bits such as `IN_ISDIR` do not emit
spurious empty-flag events, kqueue maps vnode notes, and Windows maps create/delete/modify/rename and
reports overflow for notify-enum-dir. Watcher hardening adds terminal revocation and `finish_terminal`
cleanup, generation-tagged observer tokens in `src/loop/fs_event_driver/token.zig`, Windows
`max_transfer_len` validation, and overflow-safe `FILE_NOTIFY_INFORMATION` parsing. Path/tree hardening
covers Windows final path prefix preservation, long paths and split UTF-16 surrogate boundary
conversion, strict reparse record length/unit validation, Linux dirent validation, and junction
readlink/realpath, walk non-descent, copyfile alias rejection, and cleanup. Windows supports recursive
watches and rejects file watches. Unsupported options and watchers return `NotSupported`. copyfile bounds
regular sources by initial size and rejects destination aliases before truncating; sendfile preserves
positional offsets. Historical Windows native verification on baseline a4b1fbd reported 568/609 tests
per suite (41 skipped) and 570/611 per suite (41 skipped) after splitting tree tests; see
[TESTING.md](TESTING.md) for that historical evidence and combined-tree counts.

**Gate:** zero per-request Tempus allocation, bounded watcher/queue resources, no blocking loop calls,
one backend plan per request before submit, no replay; M13 baseline results are in
PERFORMANCE.md and extended FS parity remains under M17.

### File tasks for M10

- [x] src/filesystem/fs.zig - readlink, realpath, walk, copyfile on the worker plan; sendfile selects
  direct ring chunks when ring read/write is supported and otherwise the worker plan.
- [x] src/filesystem/sendfile.zig - sequenced positional direct io_uring alternating read/write chunks.
- [x] src/filesystem/worker.zig - worker transfer execution, cooperative cancellation, and coherent
  monotonic 64-bit `Progress` via tagged 32-bit slots safe on 32-bit targets such as `x86-linux-musl`.
- [x] src/filesystem/fs_event.zig, src/loop/fs_event_driver.zig, src/loop/fs_event_driver/token.zig,
  src/platform/fs_event.zig, and src/platform/fs_event/*.zig - native Linux inotify (epoll/io_uring),
  kqueue vnode, and Windows overlapped ReadDirectoryChangesW watchers with caller storage, executor path
  preparation, loop-completion registration, pending-start stop/close drain, completions-phase
  callbacks, raw failure codes, rearm, stale-event rejection, terminal revocation and `finish_terminal`
  cleanup, strictly mapped inotify flags, observer tokens, Windows `max_transfer_len` validation and
  overflow-safe `FILE_NOTIFY_INFORMATION` parsing, cancellation, and close drain.
- [x] tests/fs-test/fs_tree_test.zig and fs-test/tree_hardening_test.zig with
  tests/support/{fs_tree_fixture,fs_tree_seams}.zig - prove readlink, realpath, walk, capacities, raw
  codes, symlink safety, Windows path prefix preservation, long paths and split UTF-16 surrogate
  boundaries, strict reparse record length/unit validation, Linux dirent validation, and junction
  readlink/realpath, walk non-descent, copyfile alias rejection, and cleanup; non-symlink coverage runs
  without symlink privileges while symlink fixtures isolate permission skips.
- [x] tests/fs-test/copy_test.zig and fs-test/copy_hardening_test.zig with copy_fixture.zig,
  direct_cases.zig, and live_cases.zig - prove preselected direct ring sendfile chunks and worker plan,
  copy progress, coherent 64-bit progress, cooperative cancel, bounds, aliases, offsets, and raw failures.
- [x] tests/fs-test/fs_event_test.zig and fs_event_hardening_test.zig with fs_event_live_cases.zig and
  tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases}.zig and
  fs_event_windows_protocol_cases.zig - prove delivery, rearm, cancel, drain, terminal revocation, async
  path preparation, backpressure, races, raw failures, protocol bounds, and NotSupported path.

## M11: DNS and OS Random

Resolve names and obtain OS entropy within the caller's storage and concurrency budgets.

**Depends on:** M4 bounded caller-supplied concurrency and work requests; M1 request lifecycle.

**Test first (red):** `tests/dns-test/dns_test.zig` and `tests/random-test/random_test.zig` fail
because resolution requests and entropy requests are absent.

**Failure evidence:** DNS resolution allocates beyond caller capacity, uses executor inline behavior,
runs blocking lookup on the loop thread, or keeps OS storage until callback.

**Acceptance:** getaddrinfo and getnameinfo over bounded concurrency with caller-provided result
capacity; temporary OS storage released before callback; insufficient capacity is typed; OS random via
native entropy sources; callbacks on loop thread once; cancellation and close semantics; tests use
numeric/loopback lookups and a deterministic resolver seam, no external DNS traffic or locale
dependence.

**DNS reference:** DNS uses `c-ares/c-ares` as a reference just like libuv, libxev, and zio. Read
pinned `bc91829cce983a35ec01f5dbc05465858a3df469` (v1.34.9, 2026-10-20) as a design and API reference
only; never copy, vendor, or link it. Verified entry points are in [COUNTERPARTS.md](COUNTERPARTS.md).

**Gate:** zero Tempus per-request allocation, bounded concurrent DNS slots, no loop blocking, no OS
allocation retained at callback; M13 baseline results are in PERFORMANCE.md and
DNS/random downstream parity remains under M17 where applicable.

### File tasks for M11

- [x] src/network/dns.zig - getaddrinfo/getnameinfo over the bounded caller executor, caller result
  capacity and nameinfo buffers, deterministic `DnsTypeWith` seam, early OS storage release, and
  typed capacity/validation failures.
- [x] src/platform/dns.zig and src/platform/dns/{types,posix,windows}.zig - portable family/socket
  type/protocol/address/options types, POSIX libc and Windows wide Winsock wrappers, resolver flag
  mapping, WSAStartup/WSACleanup balance, UTF-8/UTF-16 conversion, and typed raw error mapping.
- [x] src/random/random.zig - asynchronous OS entropy requests over the bounded caller executor,
  caller buffer, deterministic `RandomTypeWith` seam, queued/active cancel policy, and loop-thread
  completion.
- [x] src/platform/random.zig - Linux `getrandom`, BSD/macOS `getentropy` in 256-byte chunks,
  Windows `BCryptGenRandom`, unsupported-target `NotSupported`, chunked partial-progress fill, and
  raw OS failure preservation.
- [x] src/platform/tty.zig - Linux native kernel termios query/set with bounded EINTR retries so
  libc linkage does not use the mismatched userspace termios layout; non-terminal `NotSupported`.
- [x] tests/dns-test/{dns_test,dns_platform_test,dns_lifecycle_test}.zig - deterministic resolver
  seam, capacity, borrowed storage, gated worker completions, native numeric/loopback round trips,
  EAI/WSA typed mapping and raw codes, native conversion capacity/copying, queued/active cancel,
  backpressure, admission rollback, shutdown drain, and completions-phase loop-thread callbacks.
- [x] tests/random-test/random_test.zig - native zero/boundary lengths, deterministic seam, raw
  failures, chunked partial progress, buffer lifetime, gated worker, cancel, backpressure, and
  shutdown drain.
- [x] tests/check-test/m11_surface_test.zig - root/platform M11 exports, aliases, request layout,
  and `EntropyUnavailable` error surface.
- [x] Local standalone validation for tree `e9dab433` is recorded in TESTING.md.
- [x] Hosted and combined-tree validation for commit `9681053` is recorded in TESTING.md;
  M13 is now implemented and measured at `2f7ff24` with results in PERFORMANCE.md, and M17
  downstream parity remains deferred.

**Implemented status:** M11 is implemented and verified on Linux, Windows, macOS Intel, and FreeBSD
amd64 by the combined-tree evidence at commit `9681053`; the M11 modules and deterministic/native-gated
tests cover the bounded executor lifecycle, caller storage, cancellation and shutdown drain, resolver
flags, native mapping/conversion, Linux/BSD/macOS/Windows native sources, and target linkage.
Earlier local standalone Windows and Linux Nix evidence on `e9dab433` is retained in TESTING.md as
historical, and the `macos-15` ARM test job queued in `52817360535` is not claimed.

## M12: Process and Signal Watchers

Deliver process exits and signals safely through the loop, including during shutdown.

**Status:** Implemented and verified on Linux, Windows, macOS Intel, and FreeBSD
amd64 by combined-tree verification at commit `2e9b0b1`; per-run counts, run
IDs, and historical results live in TESTING.md. M13 is now implemented and
measured at `2f7ff24` with results in PERFORMANCE.md, and M17 parity remains
deferred. Code `2e9b0b1` hardens kqueue registration-miss recovery,
termination-failure preservation, and bounded signal cancel teardown; `72b3fd6`
resolved the `eadaa93` hosted regressions.

**Depends on:** M4 concurrency fallback; M5 async/observers; M2/M3 platform event mechanisms.

**Test paths:** `tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
`process_race_test.zig`, `process_live_test.zig`,
`process_live_platform_test.zig`, `process_signal_live_test.zig`,
`process_kqueue_test.zig`, and `process_fixture.zig`, and
`tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
`tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`, and
`tests/support/{process_backend,fake_signal_backend}.zig`; combined-tree
verification at `2e9b0b1` is recorded in [TESTING.md](TESTING.md), with earlier
`72b3fd6` and `eadaa93` local results retained there as historical evidence.

**Failure evidence:** signal callback executes from signal handler or worker, child exit notification
is lost, or unsupported platform behavior is silently emulated.

**Acceptance:** process spawn, exit notification, and kill; signal watchers via signalfd/kqueue
filters/Windows console equivalents and bounded caller-supplied concurrency where no native watcher
exists; callbacks only on loop thread in completion phase; close/stop drains watchers; tests spawn
only self-owned child processes and signal self-owned watchers; no external or destructive operations;
NotSupported where absent.

**Implementation notes:** process lifecycle modules in
`src/process/{process,handle,driver,delivery}.zig` and signal watcher modules in
`src/process/signal.zig`, `src/loop/signal_driver.zig`,
`src/loop/signal_driver/{token,fallback}.zig`, `src/platform/process*`,
`src/platform/signal*`, and `src/platform/kqueue/signal.zig` implement caller-owned handles with
completion-phase loop-thread callbacks, typed errors with raw OS codes, and cancel/close drain.
Spawned children are Tempus-owned while active, but cancel/close cleanup is bounded and termination
is not guaranteed: exhausted cleanup retains the native PID/HANDLE and preserved raw failure in
`CleanupRecord` (`cleanup_record()`), recoverable through nonblocking driver `retry_cleanup`
(`CleanupOutcome` pending/reaped/failure) or `take_cleanup` (caller takes retained OS ownership);
`Process` storage must stay alive until resolved or taken, including after close; while exhausted
`spawn`/`adopt` reject `Busy` on an open handle (`Closing` while closing, `InvalidArgument` once
close completes and unregisters the handle), with root aliases
`ProcessCleanup`/`ProcessCleanupOutcome`. Adopted
children remain caller-owned with POSIX exclusive-reaping preconditions and Windows duplicated
borrowed process handles. Platform backends cover Linux pidfd/signalfd with bounded executor
fallbacks, shared Linux per-signal ownership across native/executor plans, platform-default signal
scope (`auto`), quiescent senders, watcher-signal pending drain, kqueue process/signal filters with
sleep-free raw-`ESRCH` registration-miss recovery and `worker_wait` handoff, disposition guard,
termination-failure preservation into bounded cleanup when `terminate_sent` was not sent, Windows
bounded process waits and console registry, and bounded `max_cancel_attempts = 8` signal teardown
with kqueue `force_unregister` slot release and exclusive observer token markers for
fs_event/process/signal. Full APIs, ownership
rules, mask coordination, limits, and fallback behavior are in
[CODEBASE.md](CODEBASE.md#processes-and-signals); combined-tree verification at `2e9b0b1` is
recorded in [TESTING.md](TESTING.md) (earlier `72b3fd6` and `eadaa93` local results remain
historical); M13 results are in PERFORMANCE.md and M17 parity remains deferred.

**Gate:** bounded child/watcher structures, zero per-request Tempus allocation, no callback from
handler/worker, no loop blocking; M13 measured SIMD/backend/baseline results are recorded and
M17 downstream parity remains deferred.
Combined-tree verification at `2e9b0b1` passed local and hosted gates recorded in TESTING.md;
`macos-15` ARM runtime remains unclaimed.

### File tasks for M12

- [x] src/process/{process,handle,driver,delivery}.zig - spawn, exit notice, kill, handle adoption,
  cancel, close drain, typed errors, caller-owned handle state, bounded cleanup, `CleanupRecord`/
  `CleanupOutcome`, `cleanup_record`, nonblocking `retry_cleanup`, and `take_cleanup` retained
  PID/HANDLE ownership transfer.
- [x] src/loop/process_driver.zig and src/loop/process_driver/token.zig - poll/completion routing,
  retry, close hooks, and exclusive observer token markers.
- [x] src/platform/process.zig and src/platform/process/{types,posix,linux,kqueue,windows}.zig -
  POSIX spawn/adopt/wait, Linux pidfd readiness/reap/signal, kqueue `EVFILT_PROC` with raw-POSIX-`ESRCH`
  registration-miss classification, sleep-free `WNOHANG` recovery, `worker_wait` handoff, and
  termination-failure preservation, Windows `CreateProcessW`/duplicate-handle adoption/bounded wait,
  nonblocking cleanup reap/terminate paths, and bounded wait fallback.
- [x] src/process/signal.zig, src/loop/signal_driver.zig, and
  src/loop/signal_driver/{token,fallback}.zig - signal watcher handles, delivery/rearm/stop/close
  drain, bounded `max_cancel_attempts = 8` teardown retries, Linux bounded executor fallback, and
  exclusive observer token markers.
- [x] src/platform/signal.zig, src/platform/signal/{types,linux,linux_owner,kqueue,windows,fallback}.zig, and
  src/platform/kqueue/signal.zig - portable kinds/scope/plan, Linux signalfd, shared per-signal
  ownership and mask/pending-drain ownership, kqueue filters/disposition guard with forced
  `force_unregister` slot/guard release, Windows console registry, and Linux `sigtimedwait` fallback.
- [x] tests/process-test/process_test.zig, process_lifecycle_test.zig, process_race_test.zig,
  process_live_test.zig, process_live_platform_test.zig, process_signal_live_test.zig,
  process_kqueue_test.zig, and process_fixture.zig, and tests/support/process_backend.zig -
  deterministic and live self-owned child spawn/adopt/kill/cancel/close, ownership, saturation,
  retry, raw error, token cases, cleanup exhaustion/recovery via `retry_cleanup`/`take_cleanup`,
  retained PID/HANDLE records after close, raw-`ESRCH` registration-miss/PATH scratch, `worker_wait`
  progress routing and adopt saturation rollback, termination-failure retention, platform-specific
  lifecycle/borrowed-handle cases, shared process/signal live loop lifecycle, and kqueue
  PID/descriptor duplicate-class checks.
- [x] tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig,
  tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig, and
  tests/support/fake_signal_backend.zig -
  deterministic and live self-owned signal arm/rearm/stop/order/cancel/drain, bounded cancel retry
  exhaustion, forced kqueue slot/guard release, mask ownership/pending preservation, fallback slices,
  kqueue/Windows cases, and no external signals.
- [x] Historical local combined verification for commit `eadaa93` is recorded in TESTING.md;
  hosted run `52965583350` failures for the `x86-linux-musl` atomic and `macos-15-intel` immediate
  child exit cases were resolved by `72b3fd6`.
- [x] Combined-tree verification for commit `2e9b0b1` is recorded in TESTING.md.
- [x] Final M12 verification gate - verified at `2e9b0b1` on Linux, Windows, macOS Intel, and
  FreeBSD amd64 by local and hosted evidence in TESTING.md; `macos-15` ARM runtime remains
  unclaimed at that run; M13 is now verified at `2f7ff24` with results in PERFORMANCE.md, and
  M17 parity remains deferred.

## M13: SIMD Differential Tests, Layout Proof, and Measured Parity Gates

Establish comparable costs and prove vectorized paths agree with the scalar implementation.

**Status:** Implemented and measured on combined `main` `2f7ff24` across PRs
#66 (`0853285`), #67 (`8c1ef23`), #68 (`c2893bc`), #69 (`2bc3f3e`), and #70
(`2f7ff24`). Merged PR #78 (`db85413`) adds the intrusive immediate timer FIFO
in `src/loop/timer_fifo.zig` with strict age-relative deadline/sequence
ordering; its pull request recorded 31/31 hosted checks green, while local
verification recorded 1716/1718 tests with 2 skipped, 21 cross-target checks,
and `zig build bench` with zero failures. The post-merge `main` push test run
`53113021143` at `83f0a30` completed successfully; no parity pass is claimed.
Hosted and local verification counts live in TESTING.md.
Recorded SIMD, Linux epoll-vs-io_uring, and external libxev/zio.ev measurements
live in [PERFORMANCE.md](PERFORMANCE.md). The Global Parity Gate remains open:
external throughput/latency gaps on `async_wake`, `udp_exchange`,
`cancellation`, `tcp_echo` vs libxev, and `timer_churn`/`close_drain` vs
`zio.ev`, peak RSS at approximately 1.07-1.12x, and missing external
readiness-operation syscall counts remain open parity targets before M17
migration. The M14 native Linux diagnostic rerun recorded separate whole-process
`strace` counts and failed at least one threshold on every
Tempus-versus-reference row on that host; it is diagnostic only and does not
close the gate or replace historical M13 results.

**Depends on:** M2 and M6-M12 behavior and M1/M4/M5 layout instrumentation; all correctness suites green.

**Test first (red):** `tests/simd-test/differential_test.zig` fails because scalar oracle and gated
vector implementations diverge or are missing; `tests/perf-test/perf_gate_test.zig` fails because
allocation, batch, or queue counters are absent.

**Failure evidence:** vector path differs from scalar on empty, tail, unaligned, or boundary lengths;
a differential failure must identify the exact length, alignment, and offset.

**Acceptance:** scalar oracle is the correctness definition; comptime ISA checks select `@Vector`
paths with portable scalar fallback on x86_64, aarch64, 32-bit arm where supported, and riscv64;
explicit tails and alignment; never read past caller buffer length; no architecture-specific assembly;
fixed-seed differential tests cover empty, partial vectors, unaligned boundaries, and tails before any
benchmark; data-oriented hot/cold layout changes only with measurement; external isolated harnesses
measure libxev, lalinsky/zio, and tempus under the Global Measurable Performance Parity Gate; forced
epoll is benchmarked against io_uring on identical fixed-seed workloads, recording throughput, p50/p99
latency, CPU time, syscall counts, and memory; no speed claim is made before recorded results.

**Gate (OPEN):** the global thresholds above plus zero Tempus allocations per accepted request,
measured layout offsets, and recorded forced-epoll versus ring results; any regression rejects the
change and keeps the scalar path. M13 implementation verifies zero post-init Tempus allocations,
comptime layout proofs, bounded batch counters, and O(1) immediate-timer FIFO plus O(log n) heap
timer operations; the external
throughput/latency/RSS and external syscall-count portions of the global gate remain open and must
not be claimed passed, including after the diagnostic M14 rerun.

**Implementation notes:** `src/core/simd.zig` (`tempus.simd`) provides comptime ISA gating (`Isa`,
`active_isa`, `active_width`, `vector_enabled`), aligned/unaligned `@Vector` helpers, and zero
assembly. `src/core/layout.zig` (`tempus.layout`) proves ABI-aware size/alignment/offset/cache-line
separation for M1-M5 hot records at comptime. `src/stream/simd.zig` (re-exported as
`tempus.stream.simd`/`tempus.stream_simd`) and `src/stream/stream_dispatch.zig` provide scalar-oracle
and gated vector `find_byte`, `find_delimiter`, `find_crlf`, `validate_byte_range`, `validate_header`,
`validate_length`, `checksum32`, `validate_checksum`, `copy`, `gather`, and `scatter` with explicit
tails and copy fast paths while keeping `stream.zig` within 600 lines. `src/network/udp/simd.zig`
(`tempus.udp.simd`/`tempus.udp_simd`) provides scalar-oracle and gated vector `endpoint_equal`,
`endpoint_match`, `endpoint_match_batch`, `address16_equal`, and `dns_address_equal`.
`src/loop/metrics.zig` (`tempus.metrics`) provides zero-allocation `BackendCounters`,
`TimerCounters`, `LoopCounters`, and `Snapshot`/`delta`. `src/loop/lifecycle.zig` extracts loop
storage init/deinit; loop, timer, async, fs_event, signal, process, and Linux epoll/io_uring modules
record hot-path counters, use O(1) active/closing per-kind handle counts with empty-kind phase fast
paths, post completions on the loop thread without redundant wake syscalls, and account io_uring
userspace CQ reaping so `reap_syscalls` stays 0 for ready CQEs. Line-budget extractions include
`src/platform/io_uring/ops.zig` and `src/platform/linux/stream_ops.zig`. `bench/{main,harness,simd_bench,parity}.zig`
is the zero-dependency ReleaseSafe benchmark suite wired through `zig build bench`
(`-Dbench-section=all|simd|backends|parity`, `-Dbench-workload=<name>`,
`-Dbench-backend=auto|force_epoll|force_io_uring`) and compiled by `zig build check` on all 21
cross targets including `arm-linux-musleabihf`. Tests include
`tests/simd-test/{differential_test,simd_cases}.zig`,
`tests/perf-test/{perf_gate_test,perf_fixtures,perf_live_fixtures,linux_backend_test}.zig`,
  `tests/perf-test/{workloads,workload_helpers,workload_core_helpers}.zig`,
  `tests/perf-test/{workload_lifecycle_helpers,workload_tcp_helpers,workload_udp_helpers}.zig`,
`tests/loop-test/kind_count_test.zig`, `tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig`,
`tests/support/{counting_allocator,fake_backends}.zig`, and `tests/check-test/style_tree.zig`
extended to scan `bench/`.

### File tasks for M13

- [x] src/stream/stream.zig - re-exports src/stream/simd.zig scalar-oracle and gated vector scan,
  framing, validation, copy with tails, with src/stream/stream_dispatch.zig keeping stream.zig
  under 600 lines.
- [x] src/network/udp/udp.zig - re-exports src/network/udp/simd.zig scalar-oracle address/endpoint
  compare behind comptime ISA checks.
- [x] tests/simd-test/differential_test.zig - fixed seeds, boundaries, alignments, no-overread.
- [x] tests/perf-test/perf_gate_test.zig - zero per-request alloc, batch/queue/syscall invariants.
- [x] tests/perf-test/linux_backend_test.zig - forced epoll vs ring, fixed seeds, recorded parity.
- [x] src/core/simd.zig, src/core/layout.zig, src/stream/simd.zig, src/stream/stream_dispatch.zig,
  src/network/udp/simd.zig, src/loop/{metrics,lifecycle}.zig, and Linux backend metrics/reap
  accounting and line-budget extractions
  (`src/platform/{epoll.zig,io_uring.zig,io_uring/ops.zig,io_uring/sys.zig,linux.zig}` and
  `src/platform/linux/stream_ops.zig`).
- [x] bench/{main,harness,simd_bench,parity}.zig - zero-dependency ReleaseSafe benchmark suite wired
  via `zig build bench`, with `-Dbench-section`, `-Dbench-workload`, and `-Dbench-backend` options,
  measured SIMD/backend/external outputs recorded in PERFORMANCE.md, and cross-target check coverage.
- [x] tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig, tests/loop-test/kind_count_test.zig,
  tests/support/{counting_allocator,fake_backends}.zig, and bench scanning in `style_tree.zig`.
- [x] PR #70 hosted and local combined verification for `2f7ff24` is recorded in TESTING.md,
  with open external parity gaps recorded in PERFORMANCE.md.
- [x] PR #78 timer immediate FIFO and merged verification - merged `db85413` adds
  `src/loop/timer_fifo.zig`, `tests/loop-test/{handle_reuse,timer_fastpath}_test.zig`, and timer
  ordering/reset coverage with 31/31 hosted checks green and local 1716/1718 tests with 2 skipped,
  21 cross-target checks, and `zig build bench` zero failures recorded in TESTING.md; the Global
  Parity Gate remains open.

## M14: Cross-Platform Matrix, Stress, Packaging, CI, and Release Readiness

Distinguish tested runtime support from compile coverage before making release claims.

**Status:** Merged PR #72 (`413dbf7`), PR #74 (`5115013`), PR #73 (`5addf75`),
PR #75 (`57e8f9a` as merge `3a14e4b`), and PR #76 (head
`2e70490a4387de4a754ac9851f57741808d32977`, merged as `f5fc026`) cover the
stress/parity fixtures, fixture setup regression tests, Linux backend parity,
validator-backed benchmark validation, manual/`/bench` workflow, 32-bit ARM
embedded handle alignment, and release/packaging verification. PR #76 adds
developer-only Python 3 standard-library scripts `scripts/verify_release.py`,
`scripts/bench_authorize.py`, and `scripts/bench_report.py` with unittest tests
under `scripts/` (excluded from `build.zig.zon` package paths and not needed to
build the library or run `zig build test`), manifest dependency/path and
semver/README/tag/archive/library/installed-metadata validation, clean-source
package-subset builds without scripts or Python, package metadata installation,
`build.zig.zon` version `0.1.0` aligned with `CHANGELOG.md`, the 21-target
compile matrix including `arm-linux-musleabihf`, Python release test jobs, and
`verify-release` CI steps. Pre-refactor local package/verify-release, matching
tag verification (`v0.1.0` and `0.1.0` accepted; a mismatch rejected),
Debug/ReleaseSafe, `zig build bench`, and `pre-commit run --all-files` results
remain historical in TESTING.md, along with original PR #74 `/bench` workflow
runs and 18 backend/parity artifact records with zero failures. Hosted check
details for merged PR #72/#73/#74/#75/#76 are recorded in TESTING.md; PR #76
passed all 31 hosted checks, and refactored `/bench` run `53107901809` on PR #78
head `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment`, posting artifact `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
with 12 backend and 6 parity records and zero failures (workflow evidence only,
not a parity pass). Merged PR #77 adds bounded sparse loop scans and pending
stream/completion liveness tracking in `src/loop/stream_driver/liveness.zig` and
`tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
with entries in `tests/check-test/layout_test.zig`. Merged PR #79 (`7f44c9a`)
records PR #76 hosted checks and the refactored `/bench` run with 31/31 hosted
checks green. Merged PR #80 (`83f0a30`) adds filesystem executor-backpressure
retry/reuse coverage with 31/31 hosted checks green and local 1696/1698 tests,
2 skipped, and 16 repeated suites. Hosted checks are recorded for the pull
requests, and the post-merge `main` push test run `53113021143` at `83f0a30`
completed successfully.
**Open gates:** the M13 Global Parity Gate remains open (the M14 diagnostic
rerun does not close it); `0.1.0` remains unreleased. Release readiness and
matching tag verification are tracked, while release publication is not a gate.

**Depends on:** M1-M13; M3 platform backends; M9/M10 filesystem; M12 process/signal.

**Test first (red):** `tests/stress-test/cancellation_close_stress_test.zig` fails under repeated
fixed-seed cancellation/close races and `tests/contract-test/platform_parity_test.zig` fails missing
cross-backend contract parity on available runners.

**Failure evidence:** double callback, callback after free, termination timeout/gate hang, stale
generation use, or a target fails to compile before runtime claims.

**Acceptance:** full `tests/main.zig` suite passes Debug and ReleaseSafe; runtime gates on Linux
x86_64/aarch64, macOS aarch64, and Windows x86_64 where runners exist; compile matrix covers Linux
x86_64/aarch64/riscv64, BSD x86_64/aarch64/riscv64, macOS x86_64/aarch64, Windows x86_64/aarch64, and
32-bit arm where toolchain and libc support are stable; RISC-V compile-first until runners exist;
stress tests cover cancellation, close ordering, buffer borrowing, exactly-once callbacks, queue
bounds, timer order, and boundary arithmetic; CI is configured for format, check,
Debug/ReleaseSafe tests, target compile matrix, pre-commit, and artifact/package
verification using only verified commands; package
manifest has no third-party dependencies; release process is semantic-versioned with aligned manifest,
tag, documentation, and changelog; development tooling remains outside the library.

**Gate (OPEN):** all suite, cross-target, stress, and M13 parity gates pass; no platform support
claim beyond actual runtime evidence; no unverified command documented. Release readiness and
matching tag verification are part of the gate; release publication is not. The gate remains open
solely for the M13 Global Parity Gate. Hosted verification for PR #76 (31/31 checks), PR #78 (`db85413`), PR #79
(`7f44c9a`), and PR #80 (`83f0a30`) (31/31 checks green on each pull request), and refactored
`/bench` run `53107901809` on PR #78 head `546c3479d9486ac552c04b01d86ec7ad39834ef6` (12 backend and
6 parity artifact records, zero failures) are recorded as workflow evidence only in TESTING.md, while
merged PR #75 and original PR #74 `/bench` runs remain historical; the post-merge `main` push
test run `53113021143` at `83f0a30` completed successfully.

### File tasks for M14

- [x] build.zig - cross-target check/test overrides, runtime gates, `package` metadata install, and
  development-only Python `verify-release` step wiring (pre-refactor local package/verify-release
  remains historical in TESTING.md).
- [x] build.zig.zon and CHANGELOG.md - version `0.1.0` aligned with `[0.1.0] - Unreleased`; manifest
  package paths are `build.zig`, `build.zig.zon`, `src`, `CHANGELOG.md`, `LICENSE`, and `README.md`,
  excluding `scripts`, `flake.nix`, and `flake.lock` from fetch; no release published.
- [x] tests/main.zig - wire all categories including stress and contract tests without filters.
- [x] tests/stress-test/cancellation_close_stress_test.zig - fixed-seed cancel/close race invariants,
  deterministic timer order/boundary cases, zero queue/timer capacity rejection, and fixture setup
  regression coverage.
- [x] tests/contract-test/platform_parity_test.zig and tests/support/tcp_session.zig - native runtime
  close/cancel/buffer/error invariants and Linux forced epoll/io_uring parity.
- [x] tests/perf-test/validator.zig, validator_cases.zig, perf_gate_helpers.zig, and bench/parity.zig -
  pure measurement validation cases and per-record bench validation.
- [x] scripts/test_verify_release.py, scripts/test_bench_authorize.py, and
  scripts/test_bench_report.py - unittest coverage for option/manifest/semver/README/tag/
  archive/library/package-metadata validation, clean-source package-subset builds without
  scripts or Python, and benchmark workflow authorization/report validation. Zig style
  scanning covers `build.zig`, `bench/`, `src/`, and `tests/`, not `scripts/`.
- [x] src/stream/stream.zig, src/network/tcp/listener.zig, src/loop/observers.zig,
  src/filesystem/fs_event.zig, and loop drivers - pin embedded `handle.Handle` fields at offset 0
  with `align(16)` and use aligned/offset-0 parent recovery (`@alignCast`, `Stream.from_handle`,
  listener parent casts) (merged in PR #75).
- [x] scripts/{verify_release,bench_authorize,bench_report}.py - developer-only Python 3
  standard-library scripts with unittest discovery; verify_release checks manifest/changelog/README/
  optional-tag alignment and static-library archive plus installed package metadata, and the
  benchmark scripts validate `/bench` authorization and result-link reporting. Scripts and tests
  are excluded from fetch and not needed for library builds or `zig build test`.
- [x] .github/workflows/{lint,test,bench}.yml - 21 compile-only cross targets including
  `arm-linux-musleabihf`, pre-commit and Python release test jobs, `verify-release` steps, and a
  main-only least-privilege manual/`/bench` benchmark workflow with trusted checkout, Python
  authorization/report scripts, permission checks, pinned revisions, 7-day artifact retention, and
  a validated artifact link comment.
- [x] PR #75 hosted CI and configured platform checks - PR #75 (`57e8f9a`) merged as `3a14e4b`;
  merged PR #72/#74/#73/#75 hosted checks and original PR #74 live `/bench` runs are recorded as
  historical in TESTING.md.
- [x] PR #77 sparse scans and pending liveness - merged `bfb7a17` adds
  `src/loop/stream_driver/liveness.zig`,
  `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
  and `tests/check-test/layout_test.zig` entries.
- [x] PR #76 hosted checks - PR #76 (head `2e70490a4387de4a754ac9851f57741808d32977`)
  merged as `f5fc026` with all 31 hosted checks green: `Check Zig Formatting`,
  `Run Python Release Tests`, `Run Pre-commit Hooks`,
  `Run Zig Tests (ubuntu-latest)`, `Run Zig Tests (ubuntu-24.04-arm)`,
  `Run Zig Tests (macos-15-intel)`, `Run Zig Tests (macos-15)`,
  `Run Zig Tests (windows-latest)`, `Locked Nix Checks`,
  `FreeBSD VM Tests (amd64)`, and all 21
  `Cross-check <target>` jobs including `arm-linux-musleabihf`; details are in
  TESTING.md.
- [x] Refactored `/bench` workflow evidence - run `53107901809` on PR #78 head
  `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
  `comment`, posting a validated link for artifact
  `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6` (id `18388529675`);
  the downloaded artifact carries 12 backend and 6 parity records with zero
  failures (workflow evidence only, not a parity pass), recorded in TESTING.md;
  the M13 Global Parity Gate remains open before M17.
- [x] Release readiness and matching tag verification - pre-refactor local package/verify-release
  and candidate tag checks (`v0.1.0` and `0.1.0` accepted; mismatch rejected) remain historical in
  TESTING.md; `0.1.0` remains unreleased, publication is not a gate, and hosted verification for
  the Python release tooling is recorded for PR #76.
- [x] PR #79 docs and `/bench` record - merged `7f44c9a` with 31/31 hosted checks green on the
  pull request; recorded in TESTING.md.
- [x] PR #80 filesystem backpressure retry/reuse tests - merged `83f0a30` with 31/31 hosted checks
  green on the pull request and local 1696/1698 tests with 2 skipped and 16 repeated suites;
  recorded in TESTING.md.

## Wakeup Path Optimization and ReleaseFast Comparison

**Status:** Landed in PR #82-#89 (`be94f67`, `e660e3f`, `9eac93c`, `c5a50eb`,
`9fe9fb0`, `a724e41`, `3b6e21b`, PR #89 `d84a213`, PR #92 `82207c0`, PR #93
`df271ba`, PR #95 `4a333f3`, PR #94 `d811174`, PR #96 `07c173b`, and PR #97
`a6145b9`). The wake gate and Linux
io_uring in-ring wake drain are implemented with WSL2 ReleaseSafe measurements
recorded in [PERFORMANCE.md](PERFORMANCE.md); the ReleaseFast comparison runner,
SVG charts, and `bench/README.md` are landed, and historical live
`.github/workflows/bench-compare.yml` run `53169994833` passed compare and
refresh before PR #89 merged the refreshed files; final run `53260651276` at
`07c173b` passed both jobs before PR #97 (`[skip ci]`) merged refreshed files
verified with `report.py --check`. `0.1.0` remains unreleased
and the Global Parity Gate remains open before M17; no competitor parity pass or
release claim is made. PR 1 changes only `TODO.md`.

**Owners:** `docs` owns this file and PR 8; PR 2 coordinates `platform`, `loop`,
and `testing`; PR 3 coordinates `platform`, `loop`, and `testing`; PR 4
coordinates `platform`, `loop`, and `testing`; PR 5-PR 7 coordinate `release`,
`testing`, and `docs`; see [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md) for path
ownership.

### Baseline and Root-Cause Audit

**Measured local baseline (2027-01-01):** Linux
`6.18.40.1-microsoft-standard-WSL2`, Zig 0.17.1, ReleaseSafe, `async_wake`
workload with 32 handles, 5,000 iterations, and seed `0x9e3779b97f4a7c15`.
This is a live local measurement on the development machine, not CI, not a
hosted run, and not a parity pass.

| Backend | ops/s | p50 | p99 | poll_syscalls | wake_syscalls | syscalls |
| --- | --- | --- | --- | --- | --- | --- |
| epoll | 11,533 | 40.8 us | 111.9 us | 5,001 | 10,000 | 15,001 |
| io_uring | 10,725 | 46.9 us | 121.4 us | 5,002 | 9,999 | 15,001 |

The `2f7ff24` baseline in [PERFORMANCE.md](PERFORMANCE.md) reports the same
15,001 internal syscalls on both Linux backends: approximately 5,001 poll
wait/submit syscalls, 5,000 eventfd wake writes, and 5,000 eventfd wake drain
reads. The local backend counters attribute the same 15,001 total as epoll
5,001 poll plus 10,000 wake (write and drain) syscalls and io_uring 5,002 poll
plus 9,999 wake syscalls. These are Tempus internal counters; do not compare
them directly with M14 whole-process diagnostic `strace` totals or external
harness numbers, which measure different scopes.

`async_wake` (`tests/perf-test/workload_core_helpers.zig`) is a synchronous
one-send/ack ping-pong round trip, not a producer backlog that per-handle
`Async.pending` coalescing can collapse. Wake-gate suppression and hit rate
must therefore be measured from recorded `wake_calls` versus `wake_syscalls`
and sleep-state transitions; do not assume adding a gate reduces the
round-trip syscall count.

**Current wake path by file:**
- `src/loop/async.zig` - `Async.send` sets per-handle `pending` and calls the
  registered `wake_fn`; repeated sends coalesce until the loop claims a turn.
- `src/loop/async_driver.zig` - `Wake.wake` stores `async_wake_hint` and calls
  `loop.wake()`; `run_phase` clears the hint, swaps each handle's `pending`, and
  restores the hint when the snapshot budget is exhausted.
- `src/loop/drive.zig` - `has_runnable_observers` reads `async_wake_hint`, and
  `poll_and_process` derives the timeout and performs one `backend.poll`.
- `src/loop/loop.zig` - `Loop.wake()` delegates directly to `backend.wake()`.
- `src/loop/ops.zig` - `cancel_submitted_request`, `publish_canceled_request`,
  and `post_completion` call `loop.backend.wake()` directly without setting
  `async_wake_hint`.
- `src/loop/signal_driver/fallback.zig` - an executor-fallback signal worker
  increments `fallback_pending` and calls `loop.wake()` through `wake_fn`, while
  `signal_driver.has_pending_work` does not inspect `fallback_pending`.
- `src/platform/io_uring.zig` and `src/platform/io_uring/{state,sys,ops}.zig` -
  `wake()` writes the nonblocking wake eventfd, `poll()` arms a `POLL_ADD` on
  that eventfd, and `.wake_rearm` drains it with a read counted as a wake
  syscall.
- `src/platform/epoll.zig` - `wake()` writes the nonblocking wake eventfd and
  `poll()` drains it with a bounded read; `metrics()` merges cross-thread write
  atomics with loop-thread drain counters.
- `src/platform/kqueue.zig` - `wake()` submits an `EVFILT_USER` `NOTE_TRIGGER`
  change; `poll()` and `flush_ready()` ignore USER events.
- `src/platform/windows.zig` and `src/platform/windows/sys.zig` - `wake()` posts
  a completion packet with `completion_key = maxInt(usize)` and a null
  overlapped pointer; `poll()` ignores those wake packets.

Every source above must be covered by one backend-level gate. Partial hints
such as `async_wake_hint` cannot be the sole authority for sleep decisions.

### Candidate Evaluation and Required Invariants

#### Candidate 1 - Two-level wakeup coalescing

Keep per-handle `Async.pending`: it bounds work per handle and preserves the
existing typed send and close-drain contract. Do not add a separate loop-level
boolean gate as the primary mechanism. A loop-level bit alone still issues an
OS wake while the poller is sleeping, adds another shared contention line, and
depends on clear/scan races through `async_wake_hint` and snapshot budgets; it
does not replace sleep-state gating.

Place the `WakeGate` inside each OS backend (`io_uring`, `epoll`, `kqueue`,
`IOCP`) so it coalesces across every wake source: `Async.send` and close-finish
wake, `ops.post_completion`, `ops.cancel_submitted_request`,
`ops.publish_canceled_request`, `signal_driver/fallback.zig`, and direct
`loop.wake()` callers. Backend `wake()` becomes "notify if needed": it is safe
from any thread and guarantees that a subsequent poll observes the
notification, but it may perform no OS syscall when the gate absorbs it.

Keep `Loop.wake()` delegating to `backend.wake()` and do not move the gate into
`Loop` or `contract.zig`. This preserves `FakeBackend` and `GatedWakeBackend`
deterministic test contracts. Wake sources outside `async_wake_hint` are why a
loop-only gate or hint-only fast path is incomplete.

#### Candidate 2 - Sleep-state gating via `WakeGate`

The gate is one atomic word with states `awake = 0`, `notified = 1`, and
`sleeping = 2`. All gate transitions are initially `.seq_cst` except
`exit_sleep`, which is `.acq_rel`; ordering may only be downgraded with a new
proof. Every producer `notify` is a `.seq_cst` read-modify-write on the gate
word (`swap(.notified, .seq_cst)` or a `.seq_cst` CAS covering
`notified -> notified`); a plain load of `notified` is never sufficient. The
transition contract is:

| Current | Operation | Next | Result |
| --- | --- | --- | --- |
| `awake` | producer `notify` | `notified` via `.seq_cst` RMW | false; loop must observe before sleep |
| `notified` | producer `notify` | `notified` via `.seq_cst` RMW | false; coalesced, still joins seq_cst order |
| `sleeping` | producer `notify` | `notified` via `.seq_cst` RMW | true; producer issues OS wake |
| `awake` | loop `enter_sleep` | `sleeping` via `.seq_cst` CAS | true; poll may block |
| `notified` | loop `enter_sleep` | `awake` via `.seq_cst` CAS | false; force timeout 0 and drain |
| `notified` | loop `consume_awake` | `awake` via `.seq_cst` RMW | only while draining sources, never before sleep |
| `awake` | loop `exit_sleep` | `awake` | no-op; no blocking sleep was entered |
| `sleeping` | loop `exit_sleep` | `awake` via `.acq_rel` CAS | normal wake; acquire orders wake publication |
| `notified` | loop `exit_sleep` | preserve `notified` or clear only after drain | never blind-store `awake` |
| `sleeping` | loop `consume_awake` | invalid | loop cannot consume while blocked; assert |

**Why a read-only `awake` or `notified` fast path loses wakes.** Even with
complete sources, a plain load of `notified` or a store-buffered release
publication followed by a plain load is insufficient: under x86_64 TSO store
buffering and weaker aarch64/riscv64 memory models, a producer's release
publication can remain buffered while the load observes stale `notified`, so
the loop can consume `notified`, miss the new work, and enter `sleeping`.
`async_wake_hint` is not a complete wake-source flag either: `ops.zig` direct
wake calls and signal fallback wake do not set it, and
`signal_driver.has_pending_work` does not check `fallback_pending`. Every
producer `notify`, including coalescing while the state is `notified`, must be
a `.seq_cst` RMW on the gate word (`swap(.notified, .seq_cst)` or a `.seq_cst`
CAS covering `awake -> notified`, `notified -> notified`, and
`sleeping -> notified`). That RMW participates in the same single-word
`.seq_cst` total order as `enter_sleep`'s
`cmpxchgStrong(.awake, .sleeping, .seq_cst, .seq_cst)`. In that total order,
either the producer's RMW precedes `enter_sleep` and leaves `notified`, so
`enter_sleep` fails and forces timeout 0 while the loop rechecks sources, or
`enter_sleep` precedes the RMW and the producer observes `sleeping` and issues
the OS wake; the producer's preceding release publication is ordered before
its `.seq_cst` RMW and becomes visible to the loop's seq_cst/acquire
observation. An RMW reads the gate word from memory and cannot hide behind a
buffered store-load pair, which makes it the linearization point between
publication and sleep. Verify LLVM lowering for x86_64, aarch64, and riscv64;
no architecture assembly is allowed.

**Why `enter_sleep`, `exit_sleep`, and `consume_awake` are constrained.**
`enter_sleep` is skipped for `timeout_ns == 0` and any nonblocking poll. It
uses a `.seq_cst` CAS `awake -> sleeping`; if the CAS fails because the state
is `notified`, it moves to `awake` (downgrades the poll to `timeout = 0`) and
returns false while the backend still drains ready events. The loop must then
recheck sources in the same turn; clearing `notified` is safe only because no
sleep follows. `exit_sleep` uses an `.acq_rel` CAS/swap `sleeping -> awake` and
never blindly stores `awake` over a concurrent `sleeping -> notified`; it
preserves an unprocessed `notified` for the next `enter_sleep` (or clears it
only through `consume_awake` after all sources were drained). Its acquire
ordering pairs with the producer's notify RMW so published wake work is
visible before the loop relies on it. `consume_awake` clears `notified` with a
`.seq_cst` RMW exchange to `awake` only when the loop will immediately drain
sources and is not about to sleep; do not clear `notified` immediately before
a possible sleep. Coalescing on `notified` must not downgrade to a read-only
load, per the proof above. Every poll error path (`wait_raw`,
`poll_entries`, submit/reap failure, deferred-cancel restore) must call
`exit_sleep` so the loop is never left `sleeping`; `deinit` asserts the gate is
not `sleeping` or `notified` with no in-flight wake.

#### Candidate 3 - In-ring `io_uring` wake drain via `IORING_OP_READ`

This is a go/no-go experiment for PR 3, not an assumed refactor. Keep
`EFD_NONBLOCK` on the wake eventfd by default and keep `POLL_ADD` plus the
nonblocking drain read as the fallback unless a live Linux test with a bounded
watchdog proves all of the following before adoption:

1. In-ring `IORING_OP_READ` on the nonblocking eventfd is poll-armed by the
   kernel and consumes a posted wake without blocking an io-wq worker and
   without making `write(eventfd)` block. If the read immediately returns an
   `-EAGAIN` CQE instead of staying armed, reject the in-ring path.
2. Cancellation and teardown cancel the in-flight wake read reliably under
   `cleanup_in_flight()` and `deinit()`. Blocking `IORING_OP_READ` on eventfd
   can be punted to an io-wq worker blocked in the kernel; `IORING_ASYNC_CANCEL`
   is not guaranteed to interrupt it, and removing `EFD_NONBLOCK` also lets the
   eventfd counter saturate or `write(eventfd)` block. A hanging cleanup or
   `deinit` assertion is a reject condition.
3. Immediate `init` then `deinit` without polling, backend value moves, and
   repeated wake/cancel cycles complete within the watchdog with no leaked
   allocation.

**Stable wake storage.** Allocate the 8-byte wake buffer once at init as a heap
`*[8]u8` (or equivalent fixed-size heap object) stored in `IoUringBackend`,
with `errdefer` cleanup on init failure. `try_init_with_config` arms wake before
returning the backend by value and `wrap_io_uring`/`init_storage_owned` move the
backend, so a pointer to an embedded `[8]u8` field would dangle. Keep the
wake buffer pointer stable across moves, free it only after
`cleanup_in_flight()` and `ring.deinit()` (and wake-fd close) with no in-flight
SQE references, and prove exactly one free and zero leaked bytes with a
counting allocator plus move tests. The in-ring path must never arm two wake
reads; if staging `ring.read(...)` fails, roll back staged wake state so no
wake is lost, and `deinit` proves `!wake_armed`.

**`RingState` wake CQE classification.** `classify_cqe` already receives
`res` (`src/platform/io_uring/state.zig:475-483`), but dispatches to
`classify_wake` without it (`:492-497`); pass `res` into `classify_wake` and
classify wake CQE results instead of ignoring them, and cancellation must
target the current wake generation. Stale generations are ignored. Results:
- `res == 8`: eventfd count drained; wake consumed; clear `wake_armed`, advance
  generation, rearm on the next poll; never treat a cancel CQE as a drain.
- `res == -EINTR`: interrupted; do not emit a ready event or drain; clear
  `wake_armed` and retry/rearm within bounds.
- `res == -EAGAIN`: only meaningful for nonblocking; not a wake; do not
  busy-spin rearm. With `EFD_NONBLOCK`, an immediate `-EAGAIN` proves the
  in-ring path is not viable and triggers the fallback.
- `res == -ECANCELED`: cleanup cancellation; clear `wake_armed`; do not rearm,
  do not drain; cleanup must complete within its bounded attempts.
- Short or zero success results, and other negative results such as `-EBADF`
  or `-EFAULT`: classify explicitly as protocol/unexpected errors, clear
  `wake_armed`, do not silently treat as success or drain, and propagate a typed
  error with raw OS code where the API reports one.

If the in-ring path is adopted, remove `drain_wake_eventfd` from the io_uring
path (epoll keeps its own nonblocking drain), and ensure cancel CQEs never call
a drain read. Update existing `.wake_rearm` tests test-first rather than
weakening them.

**Accounting.** Pending PR 3 decision: `wake_calls` counts backend wake requests
presented, including gate-suppressed requests; `wake_syscalls` counts actual OS
wake/drain syscalls (epoll writes and drain reads; io_uring write attempts and
drain reads only when the fallback is selected). With the in-ring path,
io_uring `wake_syscalls` excludes drain reads and `syscalls = submit + reap +
wake_syscalls` remains valid. Across the gate, `wake_syscalls` may be zero while
`wake_calls` is nonzero; update stale inequality assertions test-first:
`tests/platform-test/epoll_test.zig:573` uses `>`,
`tests/perf-test/linux_backend_test.zig:80-84` uses `== 0` / `> 0`, and
`tests/perf-test/perf_gate_test.zig:490-505` uses `>=` and `>`;
`tests/perf-test/perf_gate_helpers.zig:67-76` only verifies aggregate syscall
equality and has no inequality assertion. Add deterministic gate-suppressed
and sleeping-wake cases. Do not infer gate success from
`wake_syscalls > wake_calls`.

### Zero-Allocation Guarantee, Cache-Line Layout, and False Sharing

Sleep-state gating adds no per-request allocation and no queue allocation: the
gate is one embedded atomic word, metrics are fixed counters, and the only new
fixed allocation is the single init-time 8-byte heap wake buffer on `io_uring`
if the in-ring path passes its gate. Steady-state wake, sleep, and poll paths
allocate zero bytes; counting-allocator tests prove this.

Zig auto-layout reorders fields by descending alignment (`src/core/layout.zig`),
so source order does not prove cache-line separation. Pin exact layout with
comptime assertions and explicit padding:
- `WakeGate`: `align(std.atomic.cache_line)` and an explicit size rounded up to
  a multiple of `std.atomic.cache_line`, so the next field cannot share its line.
- `WakeMetrics`: a separate full-cache-line record distinct from `WakeGate` and
  from loop-thread `BackendCounters`, `LoopCounters`, and `TimerCounters`; do
  not place producer atomics beside loop-thread counters.
- `Loop` `WakeHint`: an isolated full-cache-line record wrapping the hint (the
  current bool sits beside the tail fields and loop-thread state).
- Preserve `std.atomic.cache_line` instead of hardcoding 64, prove offsets,
  sizes, alignments, and separation in `src/core/layout.zig`, and update exact
  proof counts in `tests/perf-test/perf_gate_test.zig` (currently 12 proofs and
  49 offsets) plus related assertions in
  `tests/loop-test/async_wake_hint_test.zig`.

Use target-safe word widths; do not introduce 64-bit atomics on 32-bit targets.
False sharing and true sharing are distinct and must be documented precisely:
- False sharing between producers and the loop thread is eliminated by the
  full-cache-line-padded `WakeGate`, `WakeMetrics`, and `Loop` `WakeHint`
  records, proven via `@offsetOf`/`@sizeOf` separation checks in
  `src/core/layout.zig`.
- True sharing among concurrent producers on `WakeGate` remains but is
  minimized to one cache line isolated from `WakeMetrics` and loop hot state;
  do not split the gate across producer-visible cache lines.
- Caller-owned `Async` handle boundaries remain caller-visible: `pending` and
  `state_word` share one line within a handle (true sharing), and contiguous
  handles can share cache lines at object boundaries. Keep public `Async` size
  pinned for layout and memory density; callers with per-thread `Async` arrays
  can align or pad their own slots if needed, and PR 8 documents this. Do not
  change public `Async` layout without a separate measured decision.
Multi-producer contention verification is mandatory, not optional: PR 2's
`wake_gate_test.zig` must include a multi-producer contention stress test for
shared-line and padded producer slots plus layout proofs, and PR 3 must run and
record multi-producer wake/gate contention cases in its Linux backend tests and
benchmark evidence.

### Cross-Backend Parity

All four OS backends implement the same `WakeGate` contract inside the backend,
with `wake_calls` = wake requests presented (including gate suppression) and
`wake_syscalls` = actual OS wake/drain syscalls. Gate suppression must not skip
draining ready events or change callback ordering. `FakeBackend` and
`GatedWakeBackend` expectations stay unchanged.

- **io_uring:** gate before `wake_eventfd`; `poll()` enters sleep only for a
  blocking wait, forces zero wait when notified, exits sleep on every error, and
  arms exactly one wake poll/read. With the fallback, keep `POLL_ADD` and
  nonblocking drain; with the approved in-ring path, no drain read syscall and
  wake CQE classification as above. Metrics merge producer `wake_calls` and
  `wake_syscalls` atomics on separate cache lines and keep `syscalls` totals
  honest.
- **epoll:** keep eventfd `EFD_NONBLOCK`; gate before `write`; `poll()` calls
  `enter_sleep` only for blocking timeouts, forces timeout `0` when notified,
  exits sleep on all returns and errors, keeps deferred cancel batches
  nonblocking, and bounds drain reads with `EINTR`/`EAGAIN` handling. Stale
  eventfd readiness must be harmless. Metrics distinguish gate suppression from
  actual writes and drain reads.
- **kqueue:** `EVFILT_USER` is added with `EV_ADD | EV_CLEAR`; `NOTE_TRIGGER`
  costs one `kevent`. `poll()` and `flush_ready()` ignore/consume USER events,
  so gate state must stay independent of kernel event retrieval: a
  `flush_ready()` consuming an `EV_CLEAR` event must not erase a pending gate
  notification. Gate before `kevent`, wrap `wait_raw` with
  `enter_sleep`/`exit_sleep`, and leave notified events to the next
  `enter_sleep` rather than clearing before sleep. `kqueue.zig` is 596 lines;
  extract helpers before adding logic to stay within 600 lines. Native kqueue
  tests cover `EV_CLEAR` coalescing, `flush_ready`/cancel interaction, and
  cross-thread wake.
- **IOCP:** gate before `PostQueuedCompletionStatus` (completion key
  `maxInt(usize)`, null overlapped); force zero wait when notified and exit
  sleep after `GetQueuedCompletionStatusEx`. Leftover wake packets must produce
  only bounded empty polls and never an unbounded spin. Windows native tests
  cover wake-before-poll, wake-during-poll, multiple gate notifications,
  leftover wake packets, and zero-ready-event polls. `windows.zig` is 586
  lines; extract helpers before adding logic.

**Metrics scope for kqueue and IOCP:** neither backend currently implements
`metrics()`. Implementing wake-only counters while leaving `poll_syscalls` and
`syscalls` at zero would be misleading. PR 4 must either implement consistent
poll/wake syscall accounting or expose an explicitly documented wake-only
scope; update `src/loop/metrics.zig` docs, `Loop.metrics`, tests, and
benchmark JSON, and do not claim full syscall parity for kqueue/IOCP before
those counters are defined and verified.

### ReleaseFast Head-to-Head Benchmark Plan

**Build options and harnesses.** Add `-Dbench-optimize=safe|fast` (default
`safe`) in `build.zig` and apply it consistently to `bench_tempus`,
`bench_counting`, `bench_workloads`, and the bench root so default `zig build
bench` remains ReleaseSafe while `-Dbench-optimize=fast` measures ReleaseFast.
Add a separate `bench-install` step using `addInstallArtifact`; do not alter
default `zig build`, `zig build package`, package metadata, or
`build.zig.zon` dependencies/package paths. Extend
`bench/{main,parity,harness}.zig` or add `bench/compare.zig` with a compact
comparison schema, a no-watchdog comparison mode for `async_wake` so auxiliary
watchdog handles do not skew head-to-head results, and validation of fixed
seed, spec, completion counts, bytes, failures, and timeouts. Keep existing
default bench behavior and records intact.

**External pins and workload matrix.** Follow the repository rule that
competitor harnesses stay external: do not copy, vendor, link, or check in
libuv/libxev/zio source, headers, C files, or dependencies in `build.zig.zon`.
See [COUNTERPARTS.md](COUNTERPARTS.md) for pins. Generate and build standalone
ReleaseFast harnesses in an external cache outside the worktree (for example
`TEMPUS_BENCH_CACHE` or a CI runner temp path), pinned by these revisions:
libxev `a8090ddf385af40c05c1d24c202646eaeed23ec8`, libuv
`3d2c5a560f3a20c56a88efdcac93be21fe740596`, and zio
`732606d7bba70570f9482ea481b1d83f569937aa`. Scripts and templates in the repo
may orchestrate only if they contain no competitor source and are not linked
into tempus.

Measure all six workloads on the same runner with identical seed
`0x9e3779b97f4a7c15`, matched handle/pair counts, and matched per-workload
iteration counts: `timer_churn`, `async_wake`, `tcp_echo`, `udp_exchange`,
`cancellation`, and `close_drain`. Match `tests/perf-test/workloads.zig`
quotas, completion semantics, and byte counts, and report actual handle/pair
counts: the `tcp_echo` and `udp_exchange` specs of 16 are active pairs (TCP
includes listener/client/server handles; UDP uses two sockets), not 16 total
handles. Record rows for tempus io_uring, tempus epoll, libxev io_uring, zio
io_uring, and libuv epoll with explicit backend labels. Run timing and `strace`
separately; label whole-process `strace` counts as such and never compare
Tempus internal counters directly to whole-process totals.

API differences require explicit `skipped`/`unsupported` records with reasons,
never fabricated numbers. Known caveats to encode and surface in the README and
charts: libuv has no equivalent active UDP-receive cancellation callback
(`uv_udp_recv_stop` is not an asynchronous cancel; `uv_cancel` does not cover
active stream/UDP reads), libxev epoll cancellation/close timeout history, zio
close-drain callback semantics differences, and `async_wake` watchdog
differences between tempus and external harnesses. Record host CPU, OS, Zig
version, flags, run counts, allocation counts, syscalls, throughput, p50/p99
latency, and peak RSS; do not claim parity or speedups before recorded
ReleaseFast runs.

**Runner, charts, and README.** Match `farbenbuilds/tachyon/benches`
conventions: generate `bench/README.md` summary results between
`<!-- bench-results:start -->` and `<!-- bench-results:end -->`, and emit
deterministic pure-SVG charts at
`bench/charts/{throughput,latency,rss,syscalls}-chart.svg`. Charts include
accessible `<title>`/`<desc>`, escaped labels, units, clear legends, no
scripts/foreignObject, and no external fonts; each SVG and other generated
non-documentation text stays within 600 lines and 120 columns (`.svg` is a
non-documentation text file under pre-commit). Preserve manual README prose
outside the markers and keep generated table lines within 120 columns.

Use Python 3 standard library only for the runner/report tooling, split into
modules under 600 lines under `scripts/bench_compare/`: `__init__.py`,
`setup_competitors.py`, `records.py`, `runner.py`, `charts.py`, and `report.py`,
with unittest coverage under `scripts/test_bench_compare*.py` discoverable by
`python3 -m unittest discover -s scripts` and Windows-compatible. The runner validates schema, fixed
seed/spec, completions/bytes/failures, timeouts, medians, and host metadata;
keeps timing and `strace` runs separate; handles missing/skipped rows without
fabrication; produces deterministic output with a `--check` mode; uses relative
paths and a configurable cache; and has no hardcoded branch or home paths.
Tests cover SVG XML parsing via `xml.etree.ElementTree`, deterministic
regeneration, marker replacement, escaping, median/ratio logic,
timeout/failure handling, and path safety.

**CI refresh.** Add `.github/workflows/bench-compare.yml` with workflow-level
`permissions: {}` and two trust-separated jobs:
- A read-only compare job (`contents: read`, `persist-credentials: false`)
  validates, builds, and runs tempus and external competitors in the external
  cache, runs the separate `strace` passes, and uploads validated JSON. It fails
  on validation or correctness errors but does not fail merges for open
  performance gaps unless explicitly gated and never claims parity.
- A separate refresh job (`contents: write`) checks out trusted `github.sha`,
  downloads only the validated artifact, runs the repository Python report
  generator, writes only `bench/README.md` and `bench/charts/*.svg`, and
  commits/pushes only when the diff is non-empty. This keeps external
  competitor code away from a write token.

Trigger only where writing is safe: apply the job-level guard
`github.ref_type == 'branch' && github.ref_name == github.event.repository.default_branch`
(not `branches:` filters, which cannot evaluate
`github.event.repository.default_branch`) to the `contents: write` refresh job
for `push`, `schedule`, and `workflow_dispatch`; only the read-only compare job
may run on non-default refs or manual dispatch outside that guard, and never
auto-commit from `pull_request` or untrusted forks. Use existing pinned action SHAs (`actions/checkout`,
`mlugg/setup-zig`), Zig 0.17.1, `strace` presence/installation and ptrace
verification, external cache under runner temp, concurrency/timeouts, and a
no-loop write path using `GITHUB_TOKEN` (or an explicit protected-branch
fallback). Record actual CI evidence in [TESTING.md](TESTING.md) only after it
is observed.

### Delivery Slices (PR 1-PR 8)

Each slice is test-first where behavior changes, keeps one scoped concern, and
must pass its verification commands before the next slice relies on it. Owners
follow [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md); coordinate shared files through
one writer.

#### PR 1 - Documentation plan (`docs`)

Acceptance: this section records baseline evidence, candidate decisions,
blockers, layout/ordering proofs, the io_uring go/no-go gate, benchmark
fairness rules, and delivery slices. No code, build, test, workflow, or
benchmark result is claimed. Verification: `git diff --check`, line-length
check, `graphify update .`, `git status --short`.

- [x] TODO.md - record wakeup optimization and ReleaseFast comparison plan (merged as `be94f67`, PR #82).

#### PR 2 - Wake gate core and loop layout (`platform`, `loop`, `testing`)

Acceptance: the three-state table is implemented exactly with every producer
notify a `.seq_cst` RMW and awake notify always marks notified; no gate inside
`Loop`; fake/gated backend tests unchanged; no 64-bit atomics on 32-bit
targets; layout proofs pinned; multi-producer contention stress is mandatory;
all 21 cross-target checks compile. Verification: `zig fmt --check .`, `zig build`,
`zig build check`, `zig build test --summary all`, cross-target checks,
`git diff --check`, `pre-commit run --all-files`, `graphify update .`.

- [x] src/platform/wake_gate.zig - pure `WakeGate` transitions, `WakeMetrics`, `WakeHint`, padded records.
- [x] src/platform/platform.zig - expose the internal `wake_gate` module for backends and tests.
- [x] src/loop/loop.zig - isolate `async_wake_hint` in a full cache-line record; keep `wake()` delegating.
- [x] src/loop/async_driver.zig - adapt to the isolated wake-hint record without send/run_phase changes.
- [x] src/loop/drive.zig - adapt wake-hint reads to the isolated record.
- [x] src/core/layout.zig - pin gate, wake metrics, and hint sizes, offsets, and cache-line separation.
- [x] tests/platform-test/wake_gate_test.zig - transition table, RMW linearization,
  mandatory multi-producer shared-line/padded contention stress, layout checks.
- [x] tests/loop-test/async_wake_hint_test.zig - update hint access and cache-line isolation assertions.
- [x] tests/perf-test/perf_gate_test.zig - update exact proof and offset counts for the new layout proofs.
- [x] tests/main.zig - aggregate the new wake-gate test category.
- [x] tests/check-test/layout_test.zig - register new source and test paths.

#### PR 3 - Linux wake optimization (`platform`, `loop`, `testing`)

Acceptance: gate suppresses OS wakes while awake and wakes correctly when
sleeping; cross-thread race stress passes; multi-producer wake/gate contention
verification is mandatory in Linux backend tests and results; the io_uring
in-ring read passes the live Linux cancellation/deinit watchdog gate or the
fallback stays; no blocking eventfd write/read path; the heap wake buffer
survives backend moves with zero leaks; `wake_armed` invariants hold; metrics
semantics are tested; gate hit rate is recorded. Verification requires Linux runtime: `zig fmt --check .`,
`zig build`, `zig build check`, `zig build test --summary all`,
`zig build bench`, cross-target Linux compile checks, `git diff --check`,
`pre-commit run --all-files`, `graphify update .`. Do not claim these pass
until run on Linux.

- [x] src/platform/io_uring.zig - gate wake, separated metrics, heap wake buffer ownership, WakeMode fallback.
- [x] src/platform/io_uring/state.zig - classify wake CQE results and generations.
- [x] src/platform/io_uring/sys.zig - eventfd wake helpers, init wake-mode probe, conditional in-ring read path.
- [x] src/platform/io_uring/types.zig - `WakeMode` (`read_in_ring` vs `poll_add_drain` fallback).
- [x] src/platform/epoll.zig - gate eventfd write, sleep transitions on blocking waits/errors, timeout 0.
- [x] src/loop/metrics.zig - finalize `wake_calls`/`wake_syscalls`/`syscalls` docs and separated metrics.
- [x] tests/platform-test/epoll_test.zig and epoll_wake_gate_test.zig - gate suppression, sleeping wake,
  forced timeout 0, error exits, multi-producer contention.
- [x] tests/platform-test/io_uring_wake_gate_test.zig - gate, wake CQE results, cleanup/deinit watchdog,
  value move, leaks, multi-producer contention.
- [x] tests/platform-test/io_uring_state_test.zig and io_uring_state_extra_test.zig - pure wake result
  classification and generation/cancel cases.
- [x] tests/platform-test/io_uring_ops_test.zig - staging rollback and cleanup wake generation cases.
- [x] tests/perf-test/perf_gate_test.zig - gate-aware assertions and updated syscall accounting.
- [x] tests/perf-test/perf_gate_helpers.zig - remove unconditional wake expectations and add gate cases.
- [x] tests/perf-test/linux_backend_test.zig - measured gate behavior and updated wake expectations.
- [x] tests/perf-test/perf_validator_gate_test.zig - validator gate for wake-gate measurement records.
- [x] tests/check-test/layout_test.zig - register any new helper/test files from line-budget extraction.

#### PR 4 - Cross-backend gate parity (`platform`, `loop`, `testing`)

Acceptance: kqueue `EV_CLEAR`/USER coalescing and flush behavior and IOCP
`PostQueuedCompletionStatus` leftover packets avoid lost wakes and busy spins;
native kqueue/Windows runtime tests are added and gated; metrics scope and
separation are consistent; all targets cross-compile; fake tests stay
unchanged. `kqueue.zig` (596 lines) and `windows.zig` (586 lines) must extract
helpers before adding logic. Verification: native macOS/FreeBSD/Windows
`zig build test --summary all`, Linux suite unchanged, all 21 cross-target
`zig build check -Dtarget=<target>`, formatting/pre-commit, `graphify update .`.

- [x] src/platform/kqueue.zig - gate before `kevent`, `EV_CLEAR` flush isolation, sleep transitions, metrics.
- [x] src/platform/kqueue/{events,wake}.zig - extracted user-event helper, gated wake trigger, wait transitions.
- [x] src/platform/windows.zig - IOCP gate, zero wait, leftover wake packet bounds, sleep, metrics.
- [x] src/platform/windows/{readiness,wake}.zig - extracted readiness translation and gated IOCP wake helpers.
- [x] src/loop/metrics.zig - documented kqueue/IOCP wake and poll metrics scope.
- [x] tests/platform-test/kqueue_wake_gate_test.zig - `EV_CLEAR` coalescing, flush/cancel, cross-thread wake cases.
- [x] tests/platform-test/iocp_wake_gate_test.zig - wake-before/during-poll, multiple wakes, leftover packets,
  zero-ready polls.
- [x] tests/main.zig - aggregate new backend wake-gate cases and helpers.
- [x] tests/check-test/layout_test.zig - register new backend wake-gate test paths.

#### PR 5 - ReleaseFast comparison build and external harnesses (`release`, `testing`)

Acceptance: default `zig build bench` remains ReleaseSafe;
`-Dbench-optimize=fast` builds and runs ReleaseFast; `bench-install` installs
without altering package metadata; no `build.zig.zon` dependency or package
path changes; all six workloads have harnesses/records with validation;
unsupported rows are explicit; external cache/source is never committed or
linked into the library; script tests pass. Verification: `zig build bench`,
`zig build bench -Dbench-optimize=fast`,
`zig build bench-install -Dbench-optimize=fast`, `zig build check` and cross
targets, `python3 -m unittest discover -s scripts`, `git diff --check`,
`pre-commit run --all-files`.

- [x] build.zig - `-Dbench-optimize=safe|fast` for all bench artifacts and separate `bench-install`.
- [x] bench/main.zig - ReleaseFast-compatible comparison options and default-safe behavior.
- [x] bench/parity.zig - comparison record schema and fixed-spec validation fields.
- [x] bench/harness.zig - comparison measurement harness support and Portable Peak RSS (`VmHWM`).
- [x] scripts/bench_compare/__init__.py - package initialization and shared pinned revisions/cache paths.
- [x] scripts/bench_compare/setup_competitors.py - pinned libxev/libuv/zio/zix
  revision verification and external-cache materialization without vendored
  competitor source.
- [x] scripts/bench_compare/harnesses/* - standalone ReleaseFast competitor harnesses
  (`common.zig`, `libuv_bench.c` and `libuv_{common.h,core.c,tcp.c,udp.c}`,
  `libxev_{bench,core,tcp,udp}.zig`, `zio_{bench,core,tcp,udp}.zig`, and
  `zix_{bench,common,tcp,udp}.zig`).
- [x] scripts/bench_compare/runner.py - six-workload matrix, timing vs separate `strace`, skipped reasons.
- [x] scripts/test_bench_compare_release.py - stdlib mocked subprocess/cache/pin/skip tests.

#### PR 6 - Comparison runner, charts, README (`release`, `docs`)

Acceptance: runner validates schema, fixed seed/spec, completions/bytes/
failures, timeouts, medians, and host metadata; timing and `strace` runs stay
separate; missing/skipped rows are not fabricated; deterministic output and
`--check` mode work; relative paths and configurable cache have no hardcoded
branch/home paths; README tables live between exact markers and preserve prose;
charts are deterministic pure SVG with accessible titles/descriptions, escaped
labels, units, legends, no scripts/foreignObject/external fonts, and <=600
lines and <=120 columns each; stdlib unit tests pass on Windows. Verification:
`python3 -m unittest discover -s scripts`, regenerate twice and compare,
`git diff --check`, `pre-commit run --all-files`.

- [x] scripts/bench_compare/records.py - schema validation, medians/ratios, host metadata, skipped rows.
- [x] scripts/bench_compare/charts.py - deterministic pure-SVG chart generation with escaping and bounds.
- [x] scripts/bench_compare/report.py - marker-scoped README table regeneration and `--check` mode.
- [x] scripts/test_bench_compare_report.py - stdlib XML/marker/escaping/median/ratio/timeout/path tests.
- [x] bench/README.md - generated summary markers plus fairness and API caveats.
- [x] bench/charts/throughput-chart.svg - deterministic throughput comparison chart, <=600 lines.
- [x] bench/charts/latency-chart.svg - deterministic p50/p99 latency comparison chart, <=600 lines.
- [x] bench/charts/rss-chart.svg - deterministic peak RSS comparison chart, <=600 lines.
- [x] bench/charts/syscalls-chart.svg - deterministic syscall comparison chart, <=600 lines.

#### PR 7 - Automated comparison CI refresh (`release`)

Acceptance: triggers only on safe refs, with the default-branch job guard on
the write refresh job for `push`, `schedule`, and `workflow_dispatch`; workflow
sets `permissions: {}`; compare job is read-only and uploads validated JSON;
separate refresh job has `contents: write`, uses trusted `github.sha`, downloads
only the validated artifact, writes only `bench/README.md` and
`bench/charts/*.svg`, and commits/pushes only on a non-empty diff; existing
pinned action SHAs, Zig 0.17.1, `strace` ptrace verification, external cache
under runner temp, concurrency/timeouts, and no hardcoded branch or brittle file
paths. Verification: `python3 -m unittest discover -s scripts`,
`git diff --check`, `pre-commit run --all-files`; workflow syntax/pins reviewed,
with actual CI evidence recorded only after dispatch or push.

- [x] .github/workflows/bench-compare.yml - split-permission default-branch-guarded comparison refresh workflow
  (historical live run `53169994833` passed `compare` and `refresh`; final run `53260651276` at
  `07c173b` passed both jobs before PR #97 `a6145b9` merged refreshed files verified with
  `report.py --check` on the downloaded artifact).
- [x] scripts/test_bench_compare_workflow.py - optional guard, permission, artifact, and path-safety tests.
- [x] scripts/test_bench_compare_zix.py - zix runtime fallback, traced-pass
  rejection, setup metrics, topology report caveat, and build support guards.

#### PR 8 - Repository documentation sync (`docs`)

Acceptance: include only observed implementation, benchmark, and CI evidence;
update source maps, ownership, commands (`-Dbench-optimize`, `bench-install`,
comparison runner), metric semantics, residual caveats, and open parity gaps;
keep `0.1.0` unreleased and package paths unchanged; no unverified commands or
results; no emoji; 120 columns; update TODO checkboxes only for landed slices.
Verification: `git diff --check`, `pre-commit run --all-files`,
`python3 -m unittest discover -s scripts` where scripts changed,
`graphify update .` and a `graphify query` link check.

- [x] AGENTS.md - update wake path, metrics, benchmark commands, and ownership notes.
- [x] CODEBASE.md - source map and contract notes for wake gate, metrics, comparison scripts, charts.
- [x] PERFORMANCE.md - record observed wake optimization and ReleaseFast head-to-head results.
- [x] TESTING.md - record actually observed deterministic, native, benchmark, and CI evidence.
- [x] TODO.md - tick landed slices and update open parity status without premature claims.
- [x] CONTRIBUTING.md - document `-Dbench-optimize`, `bench-install`, and comparison runner commands.
- [x] AGENT_DIRECTORY.md - update ownership for new wake and benchmark paths and evidence.
- [x] README.md - document user-facing benchmark and status only from observed results.

### Go/No-Go Rules and Verification Gates

- Retain the baseline for any change that is unmeasured, regresses throughput
  or latency beyond the recorded acceptance, adds unbounded waits or
  cancellation, or weakens existing tests. Do not downgrade `.seq_cst` or
  remove the io_uring fallback without the required proof.
- Implementation gates: `zig fmt --check .`, `zig build`, `zig build check`,
  `zig build test --summary all`, `zig build bench` (and
  `-Dbench-optimize=fast` where applicable), relevant native Linux/macOS/BSD/
  Windows suites, all 21 cross-target checks,
  `python3 -m unittest discover -s scripts`, `git diff --check`,
  `pre-commit run --all-files`, and `graphify update .`.
- Keep `0.1.0` unreleased, `build.zig.zon` dependencies/package paths unchanged,
  no emoji, <=120 columns, <=600 lines for non-documentation text, and no
  unverified command, CI run, or parity claim.

### Post-PR 8 Benchmark Improvement Backlog (Observed at d84a213 / Run 53169994833)

The `Observed` figures in each priority below are the historical `d84a213` / run
`53169994833` baseline that motivated the slices; final refreshed results are
in [PERFORMANCE.md](PERFORMANCE.md) and [bench/README.md](bench/README.md).
The heading records the historical baseline observed at `d84a213` / run
`53169994833` from the hosted `ubuntu-24.04` (`linux x86_64`, Kernel
`7.0.0-1020-azure`, CPU `Intel(R) Xeon(R) 6973P-C`, Zig `0.17.1`, ReleaseFast,
3 fresh-process medians plus one separate `strace -f -qq -c` pass per series
and workload) comparison in [bench/README.md](bench/README.md). Final refreshed
tables and charts were merged by PR #97 (`a6145b9`, `[skip ci]`) from run
`53260651276` at `07c173b`, whose compare and refresh jobs both passed; the
downloaded artifact passed `report.py --check` and contains 36 records (31
measured, 5 skipped) on an AMD EPYC 9V74 host. Merged PR #92 (`82207c0`), #93
(`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96 (`07c173b`) each recorded
31 checks passed and 2 skipped on final heads. Priorities 1-4 are implemented
with evidence in [bench/perf-wake.md](bench/perf-wake.md),
[bench/perf-epoll.md](bench/perf-epoll.md), [bench/perf-ring.md](bench/perf-ring.md),
and [bench/perf-rss.md](bench/perf-rss.md). At the final run Tempus leads
`close_drain` throughput (`8.27M` io_uring / `7.99M` epoll vs `zio` `7.09M`)
and `async_wake` io_uring whole-process syscalls (`12,108` vs `24,307-25,230`),
while open gaps remain in `async_wake` throughput/latency (`62.3k` / `63.3k`
vs `libuv` `245.8k`, `libxev` `116.6k`, `zio` `67.9k`), Peak RSS (`2.65-3.39`
MiB vs `0.88-1.03` MiB for `libxev` and `2.21-2.37` MiB for `libuv`), and
smaller `tcp_echo`/`udp_exchange`/`cancellation` gaps; `zio` leads
`timer_churn` (`15.91M` vs `15.61M` io_uring / `14.39M` epoll), and zix rows
are observed-only because topology, affinity, framing, and setup differ (four
workloads skipped; no ranking). AMD versus Intel hosts differ, so cross-run
absolute deltas are not rankings. The Global Parity Gate remains explicitly
open before M17 and `0.1.0` remains unreleased; no track is a parity pass.

#### Priority 1: `async_wake` per-iteration latency and throughput

Observed: `tempus (io_uring)` `42.7k ops/s` (p50 `10.7 us`, p99 `18.7 us`,
`14,703` syscalls, `backend_syscalls=10000`) and `tempus (epoll)` `51.5k ops/s`
(p50 `10.0 us`, p99 `14.2 us`, `24,595` syscalls) versus `libuv`
`148.7k ops/s` (p50 `1.2 us`, `23,785` syscalls), `libxev` `86.1k ops/s`
(p50 `3.0 us`, `25,776` syscalls), and `zio` `48.0k ops/s` (p50 `10.0 us`,
`24,046` syscalls).

- [x] src/loop/drive.zig - profile per-iteration userspace cost across
  `src/loop/drive.zig`, `src/loop/async_driver.zig`, `src/loop/snapshot.zig`,
  and `src/platform/wake_gate.zig` to isolate the ~10 us p50 overhead despite
  lower `io_uring` syscalls; merged as PR #96 (`07c173b`, 31 checks passed and
  2 skipped on final head). Linux-only opt-in
  `bench/diagnostics/{phase,producer,gate,variants}.zig`
  recorded blocking poll wait as ~77-81% of measured phase totals and the
  load-first `exit_sleep` path in `bench/perf-wake.md`; empty poll batches now
  skip `process_events` except signal-active/closing fallback, and producer
  hooks compile out of normal builds.
- [x] tests/perf-test/workload_core_helpers.zig - audit `async_wake` watchdog
  timer/check auxiliary overhead versus competitor harnesses while keeping
  timeout safety and fairness explicit. Controlled variants now reject
  blocking-without-watchdog and zero-timeout controls before acceptance,
  guarantee bounded timeouts including helper stalls on both Linux backends,
  and retain bounded watchdog-free profiling equivalents; diagnostics show no
  stable basis to remove production watchdog/abort check overhead.
- [x] src/loop/async_driver.zig - evaluate wake-to-callback fast paths and
  reduced producer/loop atomic traffic without weakening `.seq_cst` Store-Load
  guarantees, zero post-init allocations, or loop-thread completion-phase
  delivery. The snapshot active-bitmap word scan and load-first `exit_sleep`
  path landed with `.seq_cst` ordering preserved; `run_phase` rechecks
  `state_word == active` so exposed `begin_close`/`abort_start` mutations keep
  callback delivery safe, and producer hooks compile out of normal builds.

#### Priority 2: Linux `epoll` persistent stream registration

Observed: `tempus (epoll)` `117.6k ops/s` / `20,742` syscalls (`tcp_echo`),
`115.0k ops/s` / `50,861` syscalls (`udp_exchange`), and `575.9k ops/s` /
`6,282` syscalls (`cancellation`) versus `libuv (epoll)` `170.6k ops/s` /
`9,057` syscalls (`tcp_echo`) and `184.3k ops/s` / `27,090` syscalls
(`udp_exchange`).

- [x] src/platform/epoll.zig - persistent edge-triggered stream registration
  (`EPOLL_CTL_ADD` once per active lifecycle, interest-delta `EPOLL_CTL_MOD`,
  close-gated `EPOLL_CTL_DEL`, bounded retry, raw-error capture, idle-wait
  reclamation, and forced token clear) landed with `src/platform/epoll_fault.zig`,
  `src/loop/stream_driver/attach.zig`, `src/loop/stream_driver.zig`,
  `src/loop/stream_driver/liveness.zig`, and `src/loop/drive.zig` close gating;
  merged as PR #95. Pre-merge local evidence: deterministic MOD/DEL fault,
  callback-close, fd-reuse, independent wait-slot/epoll-registration pressure,
  and no redundant shared close MOD tests; Debug and ReleaseSafe
  `zig build test --summary all` passed `1850/1852` after rebase onto `df271ba`
  preserving the P4 compact profile, combined init allocation is `54,016 B`
  (epoll) and `54,088 B` (io_uring), full ReleaseFast bench passed all
  workloads, and `strace -f -qq -c` reproduced whole-process `epoll_ctl` counts
  `113`/`65`/`129` for `tcp_echo`/`udp_exchange`/`cancellation` versus baseline
  `8097`/`20033`/`4001` (backend metrics `112`/`64`/`128`); see
  `bench/perf-epoll.md`. Persistent registration applies only to Linux epoll
  TCP/UDP sockets and listeners; pipes, observers, kqueue, io_uring, and Windows
  keep one-shot or overlapped readiness.
- [x] tests/platform-test/epoll_test.zig - cancellation, stale-token rejection,
  close-drain ordering, shared-waiter teardown, deterministic persistent
  MOD/DEL failure retries with raw errno and fd reuse, callback-initiated close,
  idle-wait reclamation under independent limits, and preserved one-shot paths
  are covered by `tests/platform-test/epoll_persistent_test.zig`,
  `epoll_persistent_shared_test.zig`, `epoll_persistent_fault_test.zig`,
  `epoll_persistent_reclaim_test.zig`, and existing `epoll_test.zig`, TCP, UDP,
  and liveness suites in Debug and ReleaseSafe; merged as PR #95 and recorded
  in `bench/perf-epoll.md`.

#### Priority 3: Linux `io_uring` socket and cancellation throughput/latency polish

Observed: `tempus (io_uring)` trails the fastest reference by ~6.7%-14.5% on
`tcp_echo` (`203.0k` vs `libxev` `217.6k` / `zio` `217.2k`), `udp_exchange`
(`213.5k` vs `zio` `231.2k` / `libxev` `230.1k`), and `cancellation` (`1.30M`
vs `zio` `1.52M` / `libxev` `1.45M`).

- [x] src/platform/io_uring.zig - profile SQE submission batching, CQE dispatch,
  and stream/datagram driver bookkeeping across `src/platform/io_uring.zig`,
  `src/loop/stream_driver.zig`, `src/network/tcp/`, and `src/network/udp/`;
  merged as PR #94. Evidence is in `bench/perf-ring.md`: deterministic slot free
  lists, staged wrap, duplicate stale-token lookup and CQ-headroom bounds in
  `src/platform/io_uring/{state,types,cqe,ops}.zig`, actual `perf_event_open`
  IP samples from `bench/io_uring_profile.zig`, backend counters, and separate
  whole-process `strace -f -qq -c` counts. On this host the default-payload
  TCP/UDP samples showed workload payload validation dominating user-space CPU,
  while small-payload and cancellation profiles isolated request atomics,
  handle transitions, mutex locking, and CQE classification; SQE batching stayed
  32 SQEs/submit for TCP/UDP and 128 for cancellation, and no extra syscall was
  added. No default behavior or P4 memory budget was changed.
- [x] src/platform/io_uring/optional.zig - measure opt-in capability-gated
  multishot `recv` and registered buffers against the scalar/default path
  before deciding whether any opt-in or default change is justified.
  `bench/io_uring_optional_bench.zig` and its support module compare the
  default-disabled scalar path with multishot recv and default/fixed
  registered-buffer I/O under spin and bounded-block waits, with full payload
  validation, CPU p50/p99, backend syscalls, and separate `strace` totals in
  `bench/perf-ring.md`; merged as PR #94. All optional flags remain disabled by
  default, the optional multishot/registered paths remain backend-level and are
  not wired into `stream_driver`, TCP, or UDP adapters, and registered fixed I/O
  covers `READ_FIXED`/`WRITE_FIXED` pipe operations only; the measurements do
  not justify enabling any default.

#### Priority 4: Peak RSS (`VmHWM`) memory footprint reduction

Observed: `tempus` `VmHWM` Peak RSS is `2.68-3.41 MiB` versus `zio`
`2.33-3.05 MiB`, `libuv` `2.21-2.37 MiB`, and `libxev` `0.89-1.19 MiB`.

- [x] bench/parity.zig - profile init-time loop, backend slot, and driver table
  allocations in `src/loop/loop.zig`, `src/loop/stream_driver.zig`,
  `src/platform/`, and `bench/parity.zig` (`bench_loop_config()`) to attribute
  the RSS delta. Closed in merged PR #92 with scoped Linux VmHWM/VmRSS
  snapshots, exact live-byte table attribution in `bench/memory_profile.zig`,
  and the compact shared capacity profile in
  `tests/perf-test/perf_bench_config.zig`; measured tables, standalone
  52,992 B epoll / 53,064 B io_uring init allocation totals, the 1,024 B
  combined epoll+RSS qualification, and reproducible commands live in
  [bench/perf-rss.md](bench/perf-rss.md).
- [x] src/loop/loop.zig - evaluate cold-field separation, compact slot layouts,
  and tighter default/configured table capacities while keeping
  `alloc_calls == 0` post-init and `live_bytes_after_deinit == 0`. Cold-field
  separation and slot compaction were evaluated without changing library
  layout or defaults; the compact benchmark-only capacity profile in
  `tests/perf-test/perf_bench_config.zig` reduces requested init bytes by
  153,600 B (-74.3%) for epoll and 126,720 B (-70.5%) for io_uring while both
  backends keep zero post-init allocations and zero live bytes after deinit;
  see [bench/perf-rss.md](bench/perf-rss.md).

## M15: Performance and C17 API

M15 has two deliverables. Improve and measure the Zig runtime, and ship a versioned C17 facade over
the same runtime. Performance work can proceed while the C boundary is reviewed. Close M15 only after
both tracks have verification evidence. The Global Parity Gate remains open before M17.

### Where is Tempus competitive?

[Run 53260651276](https://github.com/farbenbuilds/tempus/actions/runs/53260651276) measured
`07c173b` on Linux x86_64 (AMD EPYC 9V74, Zig 0.17.1, ReleaseFast). The table uses median ops/s from
three fresh processes and selects the faster Tempus backend per workload. See the
[full comparison](bench/README.md) and [measurement limits](PERFORMANCE.md).

| Workload | Tempus | Backend | libxev | libuv | zio |
| --- | ---: | --- | ---: | ---: | ---: |
| Timer churn | 15.61M | io_uring | 262.4k | 9.00M | 15.91M |
| Async wake | 63.3k | epoll | 116.6k | 245.8k | 67.9k |
| TCP echo | 75.4k | io_uring | 77.7k | 67.3k | 74.4k |
| UDP exchange | 87.3k | io_uring | 89.4k | 71.7k | 89.7k |
| Cancellation | 895.0k | epoll | 743.4k | skipped | 777.7k |
| Close drain | 8.27M | io_uring | 568.8k | 5.49M | 7.09M |

Tempus led cancellation and close drain among measured peers. Timers, TCP and UDP were within 3% of the
fastest peer in this table. Keep regression coverage for these strengths. Zix measured 96.8k TCP and
114.8k UDP ops/s. Its shared endpoint, pinned server worker and TCP framing limit direct comparisons.
It lacks equivalent primitives for the other four workloads. Avoid inferring speedups from the older Intel run.

### What should we measure and improve next?

- [ ] **Cross-thread wakeups first.** Libuv delivered about 3.9 times the throughput of Tempus epoll,
  with p50/p99 of 1.1/2.0 us versus 8.3/11.8 us. Use the [wake diagnostics](bench/perf-wake.md) to
  isolate producer contention, sender tracking, scheduler handoff, executor completions and loop phases
  under matched blocking and timeout conditions. Test single and multiple producers, lost wakes and close races.
- [ ] **Peak memory.** Whole-process peak RSS ranged from 2.65–3.39 MiB for Tempus, 0.88–1.03 MiB for
  libxev, 2.21–2.37 MiB for libuv and 2.29–3.01 MiB for zio. Extend [init attribution](bench/perf-rss.md)
  with demand-paged storage, compact slots and cold-field experiments at equal capacities. Separate resident
  pages from allocator bytes and measure the latency cost of first use.
- [ ] **Socket batching and syscall costs.** Profile SQE submission, CQE dispatch and driver bookkeeping.
  Separate whole-process `strace` totals from backend counters. For TCP, UDP and cancellation respectively,
  io_uring used 598/845/314 calls, epoll 12,773/30,908/2,425, libxev 417/862/354 and zio 391/788.
  Compare [persistent epoll](bench/perf-epoll.md) and [ring variants](bench/perf-ring.md) at equal load.
  Multishot receive and registered buffers remain opt-in backend experiments. Require CPU, latency, RSS
  and cancellation evidence before adapter integration or default changes.
- [ ] **Scale and tail latency.** Test 10,000–100,000 connections, idle-heavy sets, contended producers,
  sustained backpressure and long-running memory pressure. Record resource limits, throughput, CPU, RSS,
  p99, p99.9 and p99.99 with sufficient samples. Repeat on native platforms before generalizing Linux results.
- [ ] **Application evidence.** Plan a same-host Tempus versus libxev comparison under
  `farbenbuilds/uWebZockets` with identical payloads, concurrency and connection churn. Keep migration
  subject to M17. Track IPv4-only TCP/UDP, process control limits, active DNS cancellation, deployment
  experience and the unreleased API as adoption gaps.

For each change, start with deterministic tests and rerun Debug and ReleaseSafe. Preserve caller ownership,
bounded backpressure, loop-thread callbacks, cancellation and close ordering, zero post-init allocations
and zero live bytes after deinit in the measured workloads.

### C API with opaque caller storage and versioned C ABI

Allow C callers to supply stable storage and detect ABI mismatches before submitting work.
Use C17 as the required source standard. Keep the header usable from C11 where practical and test C23
consumers against the same library. Version the binary ABI independently of the consumer language mode.

#### First M15 C API task: approve the boundary

- [ ] Amend AGENTS.md, CODEBASE.md, CODING_CONVENTION.md, CONTRIBUTING.md, README.md, TESTING.md,
  COUNTERPARTS.md and AGENT_DIRECTORY.md together before landing C declarations, exports or tests.
  Specify owners and limit the exception to the public header, Zig facade, C17 conformance tests and
  build/package wiring listed below. The existing C ABI prohibition applies until this change lands.
- [ ] Define the first supported surface and map each entry point to its Zig operation, capability,
  lifetime and failure behavior. Keep the Zig core independent of the facade. Use Tempus names and
  never reproduce the libuv or libxev ABI.
- [ ] Specify how C callers supply loop storage, capacities and execution resources. Reuse the same
  bounded queues, caller-supplied executor and native backends. For operations needing an executor,
  reject missing resources before acceptance. Never create another pool or replay accepted work.

#### Implementation and verification in M15

**Depends on:** M1-M14 passing, especially loop ownership, accepted-request and close callback
exactly once, cancellation and close drain, caller-owned storage, typed errors, and M14 packaging.

**Test first (red):** C17 compile/link/run tests under `tests/c-api-test/` fail because
`include/tempus.h` and `src/c_api/c_api.zig` exports are absent; they must fail for missing facade behavior,
not C17 setup.

**Failure evidence:** opaque storage size or alignment mismatch, public size, callback result,
status, or ABI version mismatch, inline callback, duplicate accepted-request or close callback,
wrong loop affinity, callback after close, or raw OS code lost.

**Acceptance:** `include/tempus.h` is strict C17 and `src/c_api/c_api.zig` exports a versioned stable C ABI
over the Zig API. Handles, requests, and loop state use caller-owned opaque storage with exported
size and alignment. Public sizes use `size_t`, callback byte results use `ptrdiff_t`, pointers use
native pointer types, and status, error, and ABI fields use fixed-width integer types (tachyon-style,
no platform `long` ABI fields). Accepted-request and close callbacks carry caller context, run
exactly once and only on the loop thread, never inline from submit, cancel, or close, and keep
caller-owned opaque storage and borrowed buffers valid through cancellation until the callback
returns. Documented observer and timer callbacks may repeat on the loop thread, never inline. Loop
affinity matches the Zig loop. Permit cross-thread calls only where the underlying Zig API explicitly
guarantees them for that operation. Close
is asynchronous and ordered after pending work settles before its callback. Typed error categories
and raw OS codes stay separate. ABI version and struct size checks reject mismatches, and facade
behavior is parity-checked against the Zig API and backend contracts on supported targets. Packaging
exports the header, static library, and versioned ABI metadata with zero third-party dependencies.

**Gate:** C17 conformance, compile/link/run and ABI layout/version tests, no inline or duplicate
accepted-request or close callbacks, repeated observer callbacks allowed, no opaque-storage leak on
close, and zero third-party dependencies; no C ABI lands before the prerequisite policy change and
CODEBASE path/ownership updates are approved.

#### C API file tasks

- [ ] include/tempus.h - C17 header, ABI version, opaque storage size/align, native sizes/pointers, fixed-width status.
- [ ] src/c_api/c_api.zig - export ABI; typed/raw errors, once-per-request/close callback, observer repeat, async close.
- [ ] tests/c-api-test/c_api_test.c - C17 tests for layout, ABI version, errors, once request/close, observer repeat.
- [ ] build.zig - package header, static library, and versioned ABI metadata with C17 test step, no third-party deps.
- [ ] Compile, link and run a C23 consumer where supported. Check C11 compatibility on a best-effort basis.
  Record compiler versions, unsupported modes and any C11 limitations alongside the required C17 results.
- [ ] Compare C17 and Zig callers on identical workloads and capacities. Check callback order, queue
  saturation, cancellation, close drain, raw errors and zero post-init Tempus allocations. Measure
  facade overhead separately from backend costs and record the supported platform matrix in TESTING.md.

## M16: Completion and executor scaling, lifetime checks and optional loop adapters

Reduce contention and callback bookkeeping without weakening ownership or admission guarantees.

**Depends on:** M1-M5 lifecycle contracts, M13 baselines and M14 stress coverage.
M16 can proceed independently of the M15 C API. The six proposals below can be evaluated separately.

**Test first (red):** reproduce the specific failure for each slice with deterministic tests.
For an optimization, measure the current path before implementing a candidate.

**Gate:** preserve admission, wake delivery, cancellation and close ordering. Record the M13
comparisons alongside the correctness results for each candidate.

**Decision for M17** - Record which candidates were adopted or retained as experiments and why.
Keep the current implementation when an alternative fails correctness or measurement gates.
An application should be able to use the basic loop without opting into staging, tasks or sharding.

See [ownership rules](CODING_CONVENTION.md#planned-m16-ownership-rules),
[deterministic scenarios](TESTING.md#planned-m16-scenarios) and
[measurement criteria](PERFORMANCE.md#m16-candidate-comparisons).

### Completion publication under contention

The current mutex protects capacity reservations, contiguous target/cancel commits and bounded
batch snapshots. Compare it with an intrusive multi-producer, single-consumer queue. A producer
can pause after exchanging the head but before linking its predecessor. In that window the loop
must return within budget and still wake when the missing link becomes visible.

Pause a producer at that boundary. Verify that no reservation leaks, no pair is split by another
producer and no callback recycles a node that a producer can still touch. Compare tail latency
and throughput with the mutex under the same load.

- [ ] tests/completion-test/completion_test.zig - force a stalled producer, paired commit, rollback and node reuse.
- [ ] src/core/completion.zig - evaluate bounded intrusive MPSC publication against the mutex and keep batch snapshots.

### Executor slot reuse

The current scan may inspect every occupied slot before finding a free one. Compare probe counts
with a free-index list as occupancy rises. Workers currently release slots, so a loop-owned list
needs a bounded, synchronized way to receive returned indices.

Force dispatch rejection and a concurrent worker return. Each slot must become available exactly
once with the correct generation. Exhaustion must still reject before acceptance without a callback.

- [ ] tests/executor-test/executor_test.zig - check bounded slot probes, exhaustion, failed dispatch and recovery.
- [ ] src/executor/executor.zig - evaluate O(1) free indices with safe worker returns and generation checks.

### Lifetime diagnostics

A caller can accidentally move a live handle or reuse a request while cancellation is pending.
Check identity and legal transitions while the original storage is valid. A guard cannot make
access to freed memory safe.

Exercise invalid moves and early teardown alongside valid resubmission after completion. Preserve
existing typed errors. Check that guard fields and checks disappear in ReleaseFast and ReleaseSmall.

- [ ] tests/loop-test/lifetime_test.zig - exercise moved storage, invalid reuse and early teardown safely.
- [ ] src/core/handle.zig - diagnose moves and premature teardown in Debug and ReleaseSafe across handle types.
- [ ] src/core/request.zig - check pinned identity through cancellation and completion, including Work.
- [ ] src/loop/loop.zig - check live handles and outstanding work before teardown.

### Bounded retry before acceptance

When the executor is saturated, a caller may want to retain a small backlog without allocating.
Stage caller-owned links up to an explicit limit. A staged item can be withdrawn. Once accepted,
normal cancellation and buffer lifetime rules apply.

Fill the executor, stage A then B and restore capacity. Admit A first even if B finishes first.
Stop retries on renewed pressure and resume on progress within a phase budget. A full staging
queue must leave ownership with the caller.

- [ ] tests/staging-test/staging_test.zig - force saturation, withdrawal, retry limits and shutdown.
- [ ] src/loop/staging.zig - opt-in bounded intrusive FIFO with budgeted retry and withdrawal before acceptance.

### Typed continuations

Keep multi-step state in one stable caller frame. Use typed adapters because Timer and Async
have handle lifetimes that can extend beyond a single notification. Reusing frame storage too
early can overwrite a handle waiting for close.

Drive Timer to Work to Async to Timer. Inject rejection, cancellation and failure at each step.
Deliver one deferred terminal task outcome after outstanding callbacks and closes settle.

- [ ] tests/task-test/task_test.zig - cover step transitions, rejection, cancellation and close.
- [ ] src/loop/task.zig - typed caller frame and comptime step dispatch with one deferred terminal outcome.

### Caller-managed loop shards

Demonstrate one loop per caller thread with a bounded single-producer, single-consumer ring per
direction. Async wakes the destination. Coalesced notifications can represent several messages,
so the ring carries the data and its ownership. Thread creation and affinity stay with the caller.

Race publication with poll entry and shutdown. Account for each accepted message through wake
failures, drain the rings and join within bounded waits. Compare ping-pong latency and wake counts
without introducing a library-owned supervisor.

- [ ] tests/concurrency-test/shards_test.zig - race publication, wake failure and shutdown under bounded load.
- [ ] examples/shards.zig - demonstrate caller-managed loops with bounded SPSC messages and Async shutdown.

## M17: Replace libxev in farbenbuilds/uWebZockets

Move a real downstream application to tempus while preserving transport behavior and a rollback path.

### Migration and rollback

The work belongs in farbenbuilds/uWebZockets. Its baseline commit
`9abc1db545adff494124b9435d9a17204cfe79bd` pins farbenbuilds/libxev
`a8090ddf385af40c05c1d24c202646eaeed23ec8` in `build.zig.zon`.

1. Branch from that baseline after the tempus gates pass. Keep the transport layer behind
   `src/core/xev.zig` while migrating consumers.
2. Run native and cross-target build and test gates for each slice. Remove libxev after all
   consumers use the new facade.
3. On failure, revert the migration slices to restore the baseline pin. After a squash merge,
   revert the squash commit. Remote changes require explicit authorization.

**Depends on:** M1-M14 passing and M16 decisions recorded, independent of the M15 C API.
Verify loop/backend close and cancellation contracts, M4 caller-supplied std.Io integration, M13 measured
parity gates, and the M14 cross-platform matrix.

**Test first (red):** updated `uWebZockets/src/core/xev.zig` facade and
`uWebZockets/tests/core-test/xev_tests.zig` contract tests import a tempus-backed module and fail on
the unchanged libxev shim; migration tests must fail for missing adapter behavior, not compile setup.

**Failure evidence:** facade names/types/errors/buffers/run modes missing, callback rearm wrong,
cancel target or cancel callback double/missing, close before settlement, epoll/kqueue ordering
mismatch, IOCP cancel record lost, or any libxev import/symbol remaining.

**Acceptance:** facade coverage includes Loop, Completion, CallbackAction, ReadBuffer, WriteBuffer,
ThreadPool, RunMode, Async, File, Timer, TCP, UDP, SocketFd, all error aliases, and cancel_callback.
All error aliases, buffer types, CallbackAction rearm/disarm, target/cancel callback ordering, epoll
abandonment predicate semantics, kqueue submit-before-cancel, IOCP overlapped/cancel behavior, and
io_uring-denied fallback behave as the contrast tests require; TCP/UDP/File/Timer/Async and
ThreadPool Task/Batch consumers compile and run; all build targets import tempus, build.zig.zon has
no libxev, caches/sources/manifests have zero libxev imports or linked symbols; full native and cross
compile/test suites, sanitizer checks where configured, and external parity measurements pass; no
speed claim before measurement.

**Gate:** uWebZockets parity is owned here: Global Measurable Performance Parity Gate on the same
uWebZockets workloads against the pinned libxev baseline and lalinsky/zio, plus full suite and
zero-libxev verification; M2 gates Linux backend correctness only. Failure blocks merge and triggers
rollback.

### Facade and core transport

- [ ] uWebZockets/src/core/xev.zig - expose facade types, buffers, RunMode, errors, cancel_callback.
- [ ] uWebZockets/src/core/xev.zig - map typed errors/raw code, rearm, target/cancel callback order.
- [ ] uWebZockets/src/core/xev.zig - backend detect/prefer/submit/cancel, fd and abandon predicates.
- [ ] uWebZockets/src/core/xev.zig - denied io_uring to epoll, BackendChanged, conditional ring retry.
- [ ] uWebZockets/src/core/loop.zig - tempus loop, RunMode once/until_done, ThreadPool to Threaded.
- [ ] uWebZockets/src/core/tcp.zig - TCP ops, buffers, errors, epoll cleanup, submit-before-cancel.
- [ ] uWebZockets/src/core/udp.zig - UDP state/read/close/cancel, ThreadPoolRequired, flush order.
- [ ] uWebZockets/src/core/timer.zig - Timer run/repeat/rearm/cancel, close order, callback actions.
- [ ] uWebZockets/src/core/signal.zig - File poll and Async wait/notify, deferred callbacks, drain.
- [ ] uWebZockets/src/core/tcp_file.zig - descriptor access and zero-copy window ownership via tempus.
- [ ] uWebZockets/src/observability/file_watch.zig - Timer/File poll watchers, rearm, stop, cancel.

### Application consumers

- [ ] uWebZockets/src/client/client.zig - client loop/timer lifecycle, run modes, close ordering.
- [ ] uWebZockets/src/client/connection.zig - connection timer and socket/fd lifecycle semantics.
- [ ] uWebZockets/src/router/app.zig - service Timer, cluster Async, TCP accept and close paths.
- [ ] uWebZockets/src/router/cluster_runtime.zig - worker `.until_done` mapped to tempus run cycle.
- [ ] uWebZockets/src/sql/connection.zig - TCP connect/read/write/close, cancel and submit ordering.
- [ ] uWebZockets/src/test_support.zig - tempus loop fixture and Task/Batch gates, no second pool.

### Downstream regression tests

- [ ] uWebZockets/tests/core-test/xev_tests.zig - detection, same backend, BackendChanged, fallback.
- [ ] uWebZockets/tests/core-test/core_tests.zig - RunMode, timer, wake, read/write, cancel, close.
- [ ] uWebZockets/tests/core-test/iocp_tests.zig - IOCP completion, CancelIoEx, wake, close, errors.
- [ ] uWebZockets/tests/core-test/signal_tests.zig - File poll and Async signal/wake via facade.
- [ ] uWebZockets/tests/quic-test/udp_wake_tests.zig - Threaded gates replace Task/Batch, wake order.
- [ ] uWebZockets/tests/quic-test/udp_close_tests.zig - RawLoop/ThreadPool fixture, cancel/close.
- [ ] uWebZockets/tests/app-test/router_tests.zig - service timer, accept, cancel, close, once mode.
- [ ] uWebZockets/tests/app-test/module_service_tests.zig - Async wake, timer, service loop paths.
- [ ] uWebZockets/tests/transport-test/client_tests.zig - loopback lifecycle, cancel, run modes.
- [ ] uWebZockets/tests/http-test/http_tests.zig - HTTP loopback suite timers, wake, read/write.
- [ ] uWebZockets/tests/http-test/file_stream_tests.zig - file streaming cancel/close via facade.
- [ ] uWebZockets/tests/http-test/static_files_tests.zig - static file ops and capacities via tempus.
- [ ] uWebZockets/tests/http2-test/http2_server_tests.zig - HTTP/2 loopback suite, close/cancel.
- [ ] uWebZockets/tests/http2-test/file_stream_http2_tests.zig - HTTP/2 file streaming close drain.
- [ ] uWebZockets/tests/quic-test/udp_tests.zig - UDP/QUIC loopback, receive/wake, cancellation.
- [ ] uWebZockets/tests/sql-test/sql_iocp_tests.zig - SQL IOCP/close/request and error paths.
- [ ] uWebZockets/tests/sql-test/sql_receive_tests.zig - SQL socket receive/cancel/close ordering.

### Build and dependency removal

- [ ] uWebZockets/builds/targets/native.zig - tempus module, xev shim adapter, all target rewiring.
- [ ] uWebZockets/builds/testing.zig - wire tempus-backed xev into support/test modules, drop libxev.
- [ ] uWebZockets/builds/sql_bench.zig - wire tempus-backed xev into SQL benchmarks, drop libxev.
- [ ] uWebZockets/builds/fuzzing.zig - wire tempus-backed xev into fuzz support, drop libxev.
- [ ] uWebZockets/build.zig - remove libxev dependency, imports, caches, docs; zero leftovers.

## Pull Request and Delivery Process for Each Slice

- Keep one scoped concern per pull request; use conventional commits with lowercase imperative subject.
- Assign each pull request to yourself or the responsible maintainer; apply accurate type and area labels
  and omit unrelated labels.
- Include changed files, tests-first failure evidence, commands actually run, and measured gate results.
- Prefer squash merge; verify the merge landed on `main`, then delete the merged topic branch locally
  with `git branch -d <branch>` and on origin with `git push origin --delete <branch>`. Do not delete
  unmerged branches. Do not commit, push, tag, or open pull requests unless explicitly requested.
