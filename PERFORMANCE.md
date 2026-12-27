# tempus Performance Design Guide

This is a targeted design guide for performance work in tempus. tempus has M0
build scaffolding, M1 core loop, handle, request, completion, and timer
modules, M2 shared POSIX, Linux epoll/eventfd fallback, io_uring, and selection
modules, M3 kqueue/IOCP backends, M4 work requests, caller-supplied `std.Io`
executor, and bounded concurrency, M5 observers, async, loop phase drivers,
poll rearm helpers, and tests, and the M6 generic stream core and TCP
implemented, M7 UDP is implemented in `src/network/udp/udp.zig`, and M8
pipes/TTY are implemented in `src/stream/{pipe,tty}.zig`, and the M9 filesystem
baseline request layer plus `fs_poll` descriptor readiness are implemented. Local
Linux Debug and ReleaseSafe tests cover stream core, loopback TCP and UDP,
pipe/TTY lifecycle, filesystem baseline operations/plans, and `fs_poll`
readiness/close drain; native Windows x86_64 Zig 0.17.1 verification on commit
d7e2e76 passed 528/567 tests per suite with 39 skipped per suite in Debug and
ReleaseSafe, including M8/M9 Windows paths (see TESTING.md for central evidence
and guard notes), with M8 Windows/macOS/BSD cross-target compile checks passing
locally. Kqueue stream, UDP, and pipe/TTY suites remain gated and CI results are
not asserted. M9 correctness
work is complete; M13/M17 parity and benchmark gates remain deferred, no benchmark
suite exists yet, and nothing here is a measured guarantee. CI workflows are
configured for hosted Linux, macOS, Windows, a FreeBSD x86_64 VM, locked Nix
checks, and 20 compile-only cross build/check targets; NetBSD and OpenBSD remain
compile-only and DragonFly is not compile-checked because its libc is
unavailable in the verified toolchain. libuv is an API semantics guide
only; it is not an implementation template, and design choices are optimized for
Zig rather than C or ABI parity. No source is copied, vendored, or linked.
All library code is pure Zig 0.17.1 using only the Zig standard library and
native OS interfaces. No third-party libraries are allowed, including in tests
and examples. Development tools stay separate from the library.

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
