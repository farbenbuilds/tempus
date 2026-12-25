# tempus Implementation and libxev Replacement Roadmap

M0-M5 are complete. See [CODEBASE.md](CODEBASE.md) for implemented paths. M6 onward, examples and the
uWebZockets migration remain planned. No released API exists.

## Non-Negotiable Rules for Every Milestone

- Use Zig 0.17.1 std and native OS interfaces only, including tests, examples, benchmarks and fuzzers.
  Keep development tools separate. Never copy, vendor or link reference code. Keep competitor harnesses external.
- Select backends at comptime, probe once at init and prefer Linux io_uring with epoll/eventfd fallback.
  No liburing or environment configuration. A C ABI, C callbacks and C headers require the M15 policy change.
- Follow CODEBASE.md and CODING_CONVENTION.md. Use TESTING.md for deterministic red, minimal green,
  refactor and focused/full Debug and ReleaseSafe reruns. Follow PERFORMANCE.md and CONTRIBUTING.md.
- Use caller-supplied std.Io, typically Threaded, with bounded std.Io.concurrent and no second pool.
  std.Io.async may run inline. Never rely on it for blocking work. Reject error.ConcurrencyUnavailable before acceptance
  without blocking or calling back.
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

**Test first (red):** `tests/check-test/root_surface_test.zig` imports the `tempus` module and checks
the public declarations; it first failed because the module and build graph did not exist.
**Failure evidence:** unresolved module/declaration error, not a setup or compiler-version mismatch.
**Depends on:** nothing; first code change.
**Acceptance:** Debug and ReleaseSafe test steps, check step, and target override scaffolding build; no
third-party dependency appears in the manifest; library sources contain no test blocks.
**Gate:** module compiles with zero dependencies; formatting and check steps pass; parity deferred to M13.

- [x] build.zig - define Zig 0.17.1 module/library, check/test/override steps; zon has no dependencies.
- [x] src/root.zig - expose public entry point and planned re-exports with explicit types.
- [x] src/error.zig - define error taxonomy, raw OS code result storage, nonallocating map hooks.
- [x] tests/main.zig - aggregate every category test file Tachyon-style for Debug and ReleaseSafe.
- [x] tests/support.zig - deterministic fake backend, injected clock, manual gates, bounded waits.
- [x] tests/check-test/root_surface_test.zig - prove module surface, no deps, no library test blocks.

## M1: Core Loop, Handles, Requests, Timers, Completions, and Data Layout

**Test first (red):** `tests/loop-test/phase_order_test.zig` and `tests/loop-test/timer_order_test.zig`
fail because loop phases, pure transitions, and timer heap behavior are absent.
**Failure evidence:** missing loop/handle/request behavior on the deterministic fake backend, identical
failure with wall-clock removed.
**Depends on:** M0.
**Acceptance:** eight-phase iteration order, bounded batch budgets, cached monotonic time, ref/unref
alive rules, async close ordering, timer rearm/stop, handle walk, run/run_now/stop/update_time/now;
pure transitions return explicit effect lists; hot arrays have generation counters and comptime layout
assertions; callbacks never run inline.
**Gate:** O(log n) timer operations, zero Tempus per-request allocation, bounded batches and queues;
external libxev/zio parity measured in M13.

- [x] src/loop.zig - implement lifecycle, phase order, time cache, effects, alive and ref/unref rules.
- [x] src/handle.zig - implement base state, ref/active flags, adoption, close drain and ordering.
- [x] src/request.zig - iterative state machine, embedded links, one active submission, cancel state.
- [x] src/completion.zig - locked bounded FIFO splice, lock release before callbacks, next batch.
- [x] src/timer.zig - loop min-heap with stored index, one-shot/repeat rearm, disarm, timeout derive.
- [x] tests/loop-test/phase_order_test.zig - prove phase order, budgets, alive, stop, deferral.
- [x] tests/loop-test/timer_order_test.zig - prove deadline order, rearm, stop, boundary clock values.
- [x] tests/request-test/lifecycle_test.zig - prove state progression, links, reuse, generation checks.

## M2: Shared POSIX Layer and Linux io_uring Backend

**Test first (red):** `tests/platform-test/io_uring_test.zig` fails to submit, poll, cancel, and reap
through the compile-time Linux backend; `tests/platform-test/epoll_test.zig` fails registration, wake,
poll, timeout, and cancellation translation when the ring is unavailable or forced off.
**Failure evidence:** fake-backend contract passes while io_uring lacks setup/opcode probes, SQ/CQ
submission, fallback, or terminal CQE safety, and epoll lacks registration, wake, timeout, or
cancellation translation.
**Depends on:** M1.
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
by tests. Benchmarks, including forced-epoll comparison, are deferred to M13; uWebZockets parity is
deferred to M17.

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

**Test first (red):** `tests/platform-test/kqueue_test.zig` and `tests/platform-test/iocp_test.zig`
fail the shared register/update/arm-wake/poll/translate/cancel contract.
**Failure evidence:** contract scenarios fail on the selected backend; cross-target compile-only
checks report missing backend symbols before implementation.
**Depends on:** M2; backend contract and fake backend.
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

**Test first (red):** `tests/concurrency-test/inline_test.zig`, `overload_test.zig`, and
`cancellation_race_test.zig` fail because work requests, bounded concurrency, and completion handoff
are absent.
**Failure evidence:** inline `std.Io.async` task completion is conflated with user callback, overload
queues or blocks instead of rejecting before acceptance, or cancellation double-completes.
**Depends on:** M1 completion path; M2/M3 wake.
**Acceptance:** caller owns `std.Io`/`std.Io.Threaded` and outlives outstanding work; no second pool or
per-request Tempus allocation; `std.Io.async` never offloads blocking loop work; `std.Io.concurrent`
uses explicit `concurrent_limit`; `error.ConcurrencyUnavailable` rejects before acceptance with no
callback, no loop block, and caller retry; worker runs blocking call without internal locks, stores
result, posts completion, wakes poller; loop never invokes user code under lock; cancellation race
linearizes to one terminal outcome; shutdown drains queued work and never touches freed state;
deterministic gate/seed replay yields identical ordering in Debug and ReleaseSafe.
**Gate:** zero Tempus per-request allocations, bounded concurrent slots and queue depth, exactly-once
callback and no loop-thread blocking; external executor parity via M13.

- [x] src/executor.zig - caller std.Io binding, explicit limit, backpressure, posting, cross wake.
- [x] src/work.zig - generic work request, caller result storage, Busy/Canceled, loop callback.
- [x] src/executor/state.zig - lifecycle, slot state, and config validation transitions.
- [x] src/platform.zig - LinuxExecutor, KqueueExecutor, and WindowsExecutor specializations.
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

**Test first (red):** observer/async tests under `tests/observers-test/` and `tests/async-test/`
plus `tests/support/{observer_backend,blocking_wake_backend}.zig` cover phases, budgets, poll rearm/rollback,
kqueue live poll, Windows IOCP NotSupported, typed send, races, stop/close drain, and wake.
**Failure evidence:** wrong-phase/inline callback, stale token, lost/duplicate wake, rearm
double-fire, or request/close callback ordering.
**Depends on:** M1 loop phases and timer; M2/M3 readiness and wake; M4 bounded concurrency.
**Acceptance:** observers follow phase budgets and may repeat; poll registers only while started,
updates persistent or one-shot registrations with bounded retry/rollback, rejects stale tokens,
and drains close cancels; Linux epoll/kqueue are persistent, io_uring one-shot, Windows IOCP
returns NotSupported; timers rearm in deadline order; `Async.send` returns typed Closing/Busy/
QueueFull, coalesces wake, defers loop-thread completion callbacks, and close drains in-flight
producers before the once-only close callback; producers keep handle/loop alive until sends return.
**Gate:** bounded phases, no busy wait, stale/lost wake safety; local Debug/ReleaseSafe suites and
check passed; parity via M13; CI status not asserted here.

- [x] src/observers.zig - idle/prepare/check/poll state, token registry, phase budgets.
- [x] src/async.zig - async lifecycle, typed thread-safe send, coalesced wake, close drain.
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

**Test first (red):** `tests/stream-test/stream_test.zig` and `tests/tcp-test/tcp_test.zig` fail
because generic stream ordering and TCP operations are absent.
**Failure evidence:** full queue grows unbounded or drops data, second read is accepted, or close
callback precedes settlement.
**Depends on:** M1 request/handle; M2/M3 readiness; M4 cancellation semantics.
**Acceptance:** generic stream read, write queue, shutdown, and close drain; TCP listen, accept,
connect, read, write, and shutdown; one active read per stream; caller-configured bounded write and
accept queues returning QueueFull without loss; partial progress explicit; buffers borrowed through
callback and cancellation; cancellation outcomes Canceled/Busy/state-consistent; end-of-stream distinct
from error; adoption and one-time descriptor close; ephemeral loopback sockets only; direct SQEs for
accept, connect, send, and receive on sockets the ring supports, with one-shot readiness fallback
elsewhere and no replay; tests cover success, typed error, cancel, and close paths.
**Gate:** bounded queues and batches, no per-request allocation, direct SQE network operations on
supported sockets with one-shot fallback and no replay, callback on loop thread once; TCP parity via M13.

- [ ] src/stream.zig - stream state, one read, bounded queues, shutdown, drain, cancellation.
- [ ] src/tcp.zig - listen/accept/connect/read/write/shutdown, adoption, typed errors, raw code.
- [ ] src/tcp.zig - direct SQE accept/connect/send/receive on supported sockets, stable storage.
- [ ] src/tcp.zig - one-shot readiness fallback where direct SQE or socket support is absent.
- [ ] tests/stream-test/stream_test.zig - prove QueueFull, one read, shutdown, buffer lifetime.
- [ ] tests/tcp-test/tcp_test.zig - prove loopback ops, EOF, cancel, close drain, reentrant calls.

## M7: UDP

**Test first (red):** `tests/udp-test/udp_test.zig` fails bind/send/receive and lifecycle scenarios.
**Failure evidence:** address handling is wrong, receive buffer truncation/error is silent, or cancel
and close race with buffer use.
**Depends on:** M1 request/handle; M2/M3 readiness; M6 stream error conventions.
**Acceptance:** UDP bind, send, receive, and address/endpoint handling; one active receive per socket
state; caller-owned buffers and address storage validated before acceptance; direct SQE send/receive on
supported sockets with one-shot readiness fallback and no replay; cancellation and close drain; typed
errors with raw OS code; NotSupported where a platform option is unavailable; ephemeral loopback only,
no external traffic.
**Gate:** bounded receives and drain budgets, zero per-request allocation, direct SQE send/receive on
supported sockets with one-shot fallback, no replay, no over-read of caller buffer; UDP parity via M13.

- [ ] src/udp.zig - bind/send/receive, address conversion, state, cancel/close, platform options.
- [ ] src/udp.zig - direct SQE send/receive on supported sockets, caller endpoint storage.
- [ ] src/udp.zig - one-shot readiness fallback where direct SQE is unsupported, no replay.
- [ ] tests/udp-test/udp_test.zig - loopback exchange, boundary datagrams, cancel, close, errors.

## M8: Pipes and TTY

**Test first (red):** `tests/pipe-test/pipe_test.zig` and `tests/tty-test/tty_test.zig` fail because
Unix sockets, anonymous pipes, and terminal/console stream behavior are absent.
**Failure evidence:** pipe close or EOF semantics differ, TTY attempt silently emulates unsupported
behavior, or cancellation invalidates memory.
**Depends on:** M6 generic stream; M2/M3 descriptor backends.
**Acceptance:** Unix sockets and anonymous pipes with stream read/write/close drain; terminal and
console streams with platform-specific control behind platform modules; unavailable operations return
NotSupported; EOF, cancellation, and errors distinct; adoption closes once; bounded queues; tests use
pipes, loopback sockets, and in-memory/console substitutes without host state dependence.
**Gate:** bounded operations, no leaked descriptors, callback once on loop thread; pipe/TTY parity via
M13.

- [ ] src/pipe.zig - Unix/anonymous pipe adoption, read/write, shutdown, drain, named pipe hooks.
- [ ] src/tty.zig - terminal/console operations with capability checks and NotSupported results.
- [ ] tests/pipe-test/pipe_test.zig - prove EOF, QueueFull, cancel, close, descriptor adoption.
- [ ] tests/tty-test/tty_test.zig - prove available TTY behavior and NotSupported without emulation.

## M9: Filesystem Baseline, fs_poll, and Bounded Blocking Work

**Test first (red):** `tests/fs-test/fs_test.zig` and `tests/fs-test/fs_poll_test.zig` fail because
filesystem requests and fs_poll are absent.
**Failure evidence:** blocking FS call runs on loop thread, temporary OS storage outlives callback,
or insufficient caller result capacity silently truncates.
**Depends on:** M2 ring backend and descriptor/path helpers; M4 caller-supplied executor and work requests.
**Acceptance:** supported file read and write via io_uring when the ring backend is selected, with borrowed
caller buffers and capacity checks; operations the ring cannot serve are classified before submit and
planned onto bounded caller-supplied std.Io concurrency, with no replay and no post-submit backend switch;
asynchronous open, close, stat, access, chmod, chown, utime, link, mkdir, rename, and unlink with callbacks
on the loop thread; fs_poll readiness on pollable files/descriptors; paths, buffers, and result storage
borrowed until callback and validated before submission; OS internal allocations released before callback;
typed capacity errors; raw OS errors preserved; cancellation Busy/Canceled rules; shutdown drains work.
**Gate:** zero per-request allocation in Tempus, bounded concurrency and queue depth, no blocking syscall
on loop thread, one backend plan per request before submit, no replay, no temp allocation leak; FS parity
via M13/M17.

- [ ] src/fs.zig - supported file read/write via ring, borrowed buffers, capacity, terminal CQE.
- [ ] src/fs.zig - unsupported FS operations planned before submit on bounded std.Io executor, no replay.
- [ ] src/fs.zig - baseline open/close/stat/metadata requests, fs_poll, paths, typed errors.
- [ ] tests/fs-test/fs_test.zig - prove all baseline ops, errors, capacity, cancel, close, raw code.
- [ ] tests/fs-test/fs_poll_test.zig - prove readiness, update, cancel, close, no inline callback.

## M10: Filesystem Tree, Links, Copy, sendfile, and fs_event

**Test first (red):** `tests/fs-test/fs_tree_test.zig`, `copy_test.zig`, and `fs_event_test.zig` fail
because extended filesystem operations and event watchers are absent.
**Failure evidence:** realpath/copy buffers are insufficient, copy progress is hidden, or unsupported
fs_event silently emulates different semantics.
**Depends on:** M9 filesystem baseline and M4 concurrency; M2/M3 native event support.
**Acceptance:** readlink, realpath, copyfile, and sendfile via ring where supported, otherwise planned
before submit onto bounded std.Io concurrency with no replay; native fs_event where supported; walk and
sendfile progress explicit; bounded buffers and capacities; unsupported targets return NotSupported;
fs_event callbacks delivered on the loop thread in completion phase, never from a worker; close drain
cancels watchers; no external data or host-specific locale assumptions in tests.
**Gate:** zero per-request Tempus allocation, bounded watcher/queue resources, no blocking loop calls,
one backend plan per request before submit, no replay; FS extended parity via M13/M17.

- [ ] src/fs.zig - readlink, realpath, copyfile, sendfile, fs_event with capability checks and no replay.
- [ ] tests/fs-test/fs_tree_test.zig - prove readlink, realpath, copy progress, capacities, cancel.
- [ ] tests/fs-test/fs_event_test.zig - prove delivery, rearm, cancel, drain, NotSupported path.

## M11: DNS and OS Random

**Test first (red):** `tests/dns-test/dns_test.zig` and `tests/random-test/random_test.zig` fail
because resolution requests and entropy requests are absent.
**Failure evidence:** DNS resolution allocates beyond caller capacity, uses executor inline behavior,
runs blocking lookup on the loop thread, or keeps OS storage until callback.
**Depends on:** M4 bounded caller-supplied concurrency and work requests; M1 request lifecycle.
**Acceptance:** getaddrinfo and getnameinfo over bounded concurrency with caller-provided result
capacity; temporary OS storage released before callback; insufficient capacity is typed; OS random via
native entropy sources; callbacks on loop thread once; cancellation and close semantics; tests use
numeric/loopback lookups and a deterministic resolver seam, no external DNS traffic or locale
dependence.
**DNS reference:** DNS uses `c-ares/c-ares` as a reference just like libuv, libxev, and zio. Read
pinned `bc91829cce983a35ec01f5dbc05465858a3df469` (v1.34.9, 2026-10-20) as a design and API reference
only; never copy, vendor, or link it. Verified entry points are in [COUNTERPARTS.md](COUNTERPARTS.md).
**Gate:** zero Tempus per-request allocation, bounded concurrent DNS slots, no loop blocking, no OS
allocation retained at callback; DNS/random parity via M13/M17 where applicable.

- [ ] src/dns.zig - getaddrinfo/getnameinfo, bounded slots, capacity checks, early storage release.
- [ ] src/random.zig - native entropy requests, caller buffers, cancel policy, raw OS errors.
- [ ] tests/dns-test/dns_test.zig - numeric/loopback seams, capacity, cancel, close, no loop block.
- [ ] tests/random-test/random_test.zig - entropy fill, boundary/zero lengths, errors, buffer life.

## M12: Process and Signal Watchers

**Test first (red):** `tests/process-test/process_test.zig` and `tests/signal-test/signal_test.zig`
fail because process lifecycle and signal watchers are absent.
**Failure evidence:** signal callback executes from signal handler or worker, child exit notification
is lost, or unsupported platform behavior is silently emulated.
**Depends on:** M4 concurrency fallback; M5 async/observers; M2/M3 platform event mechanisms.
**Acceptance:** process spawn, exit notification, and kill; signal watchers via signalfd/kqueue
filters/Windows console equivalents and bounded caller-supplied concurrency where no native watcher
exists; callbacks only on loop thread in completion phase; close/stop drains watchers; tests spawn
only self-owned child processes and signal self-owned watchers; no external or destructive operations;
NotSupported where absent.
**Gate:** bounded child/watcher structures, zero per-request Tempus allocation, no callback from
handler/worker, no loop blocking; process/signal parity via M13/M17 where applicable.

- [ ] src/process.zig - spawn, exit notice, kill, handle adoption, cancel, drain, typed errors.
- [ ] src/signal.zig - POSIX watchers, console equivalents, fallback, stop/cancel drain, delivery.
- [ ] tests/process-test/process_test.zig - self-owned spawn, exit, kill, cancel, close, mapping.
- [ ] tests/signal-test/signal_test.zig - arm/rearm/stop/order/cancel/drain, no external signals.

## M13: SIMD Differential Tests, Layout Proof, and Measured Parity Gates

**Test first (red):** `tests/simd-test/differential_test.zig` fails because scalar oracle and gated
vector implementations diverge or are missing; `tests/perf-test/perf_gate_test.zig` fails because
allocation, batch, or queue counters are absent.
**Failure evidence:** vector path differs from scalar on empty, tail, unaligned, or boundary lengths;
a differential failure must identify the exact length, alignment, and offset.
**Depends on:** M2 and M6-M12 behavior and M1/M4/M5 layout instrumentation; all correctness suites green.
**Acceptance:** scalar oracle is the correctness definition; comptime ISA checks select `@Vector`
paths with portable scalar fallback on x86_64, aarch64, 32-bit arm where supported, and riscv64;
explicit tails and alignment; never read past caller buffer length; no architecture-specific assembly;
fixed-seed differential tests cover empty, partial vectors, unaligned boundaries, and tails before any
benchmark; data-oriented hot/cold layout changes only with measurement; external isolated harnesses
measure libxev, lalinsky/zio, and tempus under the Global Measurable Performance Parity Gate; forced
epoll is benchmarked against io_uring on identical fixed-seed workloads, recording throughput, p50/p99
latency, CPU time, syscall counts, and memory; no speed claim is made before recorded results.
**Gate:** the global thresholds above plus zero Tempus allocations per accepted request, measured
layout offsets, and recorded forced-epoll versus ring results; any regression rejects the change and
keeps the scalar path.

- [ ] src/stream.zig - scalar oracle and gated vector scan, framing, validation, copy with tails.
- [ ] src/udp.zig - scalar-oracle address/endpoint compare behind comptime ISA checks.
- [ ] tests/simd-test/differential_test.zig - fixed seeds, boundaries, alignments, no-overread.
- [ ] tests/perf-test/perf_gate_test.zig - zero per-request alloc, batch/queue/syscall invariants.
- [ ] tests/perf-test/linux_backend_test.zig - forced epoll vs ring, fixed seeds, recorded parity.

## M14: Cross-Platform Matrix, Stress, Packaging, CI, and Release Readiness

**Test first (red):** `tests/stress-test/cancellation_close_stress_test.zig` fails under repeated
fixed-seed cancellation/close races and `tests/contract-test/platform_parity_test.zig` fails missing
cross-backend contract parity on available runners.
**Failure evidence:** double callback, callback after free, termination timeout/gate hang, stale
generation use, or a target fails to compile before runtime claims.
**Depends on:** M1-M13; M3 platform backends; M9/M10 filesystem; M12 process/signal.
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
**Gate:** all suite, cross-target, stress, and M13 parity gates pass; no platform support claim beyond
actual runtime evidence; no unverified command documented.

- [ ] build.zig - cross-target check/test overrides, runtime gates, package/release build steps.
- [ ] tests/main.zig - wire all categories, stress, contract, SIMD, platform without filters.
- [ ] tests/stress-test/cancellation_close_stress_test.zig - seeded cancel/close race invariants.
- [ ] tests/contract-test/platform_parity_test.zig - cross-backend close/cancel/buffer/error parity.

## M15: Future C Facade, Opaque Caller Storage, and Versioned C11 ABI

**Prerequisite:** an explicit future policy change amending AGENTS.md, CODEBASE.md,
CODING_CONVENTION.md, CONTRIBUTING.md, README.md, TESTING.md, COUNTERPARTS.md, and
AGENT_DIRECTORY.md must approve a C facade before implementation, including the planned paths and
ownership. No C ABI, C header, C callback shim, or libuv/libxev compatibility ABI exists now or is
authorized by this roadmap entry; never reproduce `uv_*` or libxev ABI.

**Test first (red):** C11 compile/link/run tests under `tests/c-api-test/` fail because
`include/tempus.h` and `src/c_api.zig` exports are absent; they must fail for missing facade behavior,
not C11 setup.
**Failure evidence:** opaque storage size or alignment mismatch, public size, callback result,
status, or ABI version mismatch, inline callback, duplicate accepted-request or close callback,
wrong loop affinity, callback after close, or raw OS code lost.
**Depends on:** M1-M14 passing, especially loop ownership, accepted-request and close callback
exactly once, cancellation and close drain, caller-owned storage, typed errors, and M14 packaging.
**Acceptance:** `include/tempus.h` is strict C11 and `src/c_api.zig` exports a versioned stable C ABI
over the Zig API. Handles, requests, and loop state use caller-owned opaque storage with exported
size and alignment. Public sizes use `size_t`, callback byte results use `ptrdiff_t`, pointers use
native pointer types, and status, error, and ABI fields use fixed-width integer types (tachyon-style,
no platform `long` ABI fields). Accepted-request and close callbacks carry caller context, run
exactly once and only on the loop thread, never inline from submit, cancel, or close, and keep
caller-owned opaque storage and borrowed buffers valid through cancellation until the callback
returns. Documented observer and timer callbacks may repeat on the loop thread, never inline. Loop
affinity matches the Zig loop, with only documented async send and cancel crossing threads. Close
is asynchronous and ordered after pending work settles before its callback. Typed error categories
and raw OS codes stay separate. ABI version and struct size checks reject mismatches, and facade
behavior is parity-checked against the Zig API and backend contracts on supported targets. Packaging
exports the header, static library, and versioned ABI metadata with zero third-party dependencies.
**Gate:** C11 conformance, compile/link/run and ABI layout/version tests, no inline or duplicate
accepted-request or close callbacks, repeated observer callbacks allowed, no opaque-storage leak on
close, and zero third-party dependencies; no C ABI lands before the prerequisite policy change and
CODEBASE path/ownership updates are approved.

- [ ] include/tempus.h - C11 header, ABI version, opaque storage size/align, native sizes/pointers, fixed-width status.
- [ ] src/c_api.zig - export C ABI; typed/raw errors, once-per-request/close callbacks, observer repeat, async close.
- [ ] tests/c-api-test/c_api_test.c - C11 tests for layout, ABI version, errors, once request/close, observer repeat.
- [ ] build.zig - package header, static library, and versioned ABI metadata with C11 test step, no third-party deps.

## M16: Completion and executor scaling, lifetime checks and optional loop adapters

**Depends on:** M1-M5 contracts and M13-M14 measurement and stress gates. M15 remains optional.
**Test first (red):** isolate each failure below per TESTING.md before changing its implementation.
**Gate:** preserve acceptance, wake, cancellation and close ordering. Record M13 comparisons per PERFORMANCE.md.
Retain existing paths when candidates fail correctness or measurement gates. Document the decision before M17.

- [ ] tests/completion-test/completion_test.zig - force a stalled producer, paired commit, rollback and node reuse.
- [ ] src/completion.zig - evaluate bounded intrusive MPSC publication against the mutex and preserve batch snapshots.
- [ ] tests/executor-test/executor_test.zig - check bounded slot probes, exhaustion, failed dispatch and recovery.
- [ ] src/executor.zig - evaluate O(1) free indices with safe worker returns and generation checks.
- [ ] tests/loop-test/lifetime_test.zig - exercise moved storage, invalid reuse and early teardown safely.
- [ ] tests/staging-test/staging_test.zig - force saturation, withdrawal, retry limits and shutdown.
- [ ] tests/task-test/task_test.zig - cover step transitions, rejection, cancellation and close.
- [ ] tests/concurrency-test/shards_test.zig - race publication, wake failure and shutdown under bounded load.

- [ ] src/handle.zig - diagnose moves and premature teardown in Debug and ReleaseSafe across handle types.
- [ ] src/request.zig - check pinned identity through cancellation and completion, including Work.
- [ ] src/loop.zig - check live handles and outstanding work before teardown.
- [ ] src/staging.zig - opt-in bounded intrusive FIFO with budgeted retry and withdrawal before acceptance.
- [ ] src/task.zig - typed caller frame and comptime step dispatch with one deferred terminal outcome.
- [ ] examples/shards.zig - demonstrate caller-managed loops with bounded SPSC messages and Async shutdown.

## M17: Replace libxev in farbenbuilds/uWebZockets

Baseline: local uWebZockets commit `9abc1db545adff494124b9435d9a17204cfe79bd` pins farbenbuilds/libxev
`a8090ddf385af40c05c1d24c202646eaeed23ec8` in `build.zig.zon`. This milestone is the ultimate gate.
Work happens in uWebZockets only after tempus milestones pass; do not modify uWebZockets while writing
this roadmap. Stage slices behind the `src/core/xev.zig` facade so the transport layer stays
backend-neutral until every consumer is migrated. Rollout: branch from the baseline commit, pass each
slice through native and cross build/test gates, then remove libxev completely. Rollback: revert the
migration slices to the baseline commit with the pinned libxev dependency intact; after squash merge,
revert the merge commit to restore the pin. No remote mutation without explicit user request.

**Test first (red):** updated `uWebZockets/src/core/xev.zig` facade and
`uWebZockets/tests/core-test/xev_tests.zig` contract tests import a tempus-backed module and fail on
the unchanged libxev shim; migration tests must fail for missing adapter behavior, not compile setup.
**Failure evidence:** facade names/types/errors/buffers/run modes missing, callback rearm wrong,
cancel target or cancel callback double/missing, close before settlement, epoll/kqueue ordering
mismatch, IOCP cancel record lost, or any libxev import/symbol remaining.
**Depends on:** M1-M14 passing and M16 decisions recorded, independent of optional M15; especially loop/backend close
and cancellation contracts, M4 caller-supplied std.Io integration, M13 measured parity gates, and
M14 cross-platform matrix.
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
- [ ] uWebZockets/src/client/client.zig - client loop/timer lifecycle, run modes, close ordering.
- [ ] uWebZockets/src/client/connection.zig - connection timer and socket/fd lifecycle semantics.
- [ ] uWebZockets/src/router/app.zig - service Timer, cluster Async, TCP accept and close paths.
- [ ] uWebZockets/src/router/cluster_runtime.zig - worker `.until_done` mapped to tempus run cycle.
- [ ] uWebZockets/src/sql/connection.zig - TCP connect/read/write/close, cancel and submit ordering.
- [ ] uWebZockets/src/test_support.zig - tempus loop fixture and Task/Batch gates, no second pool.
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
