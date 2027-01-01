# tempus - Coding Conventions

These conventions adapt Linux kernel style and TigerBeetle safety rules to Zig
0.17.1 while preserving tempus's loop-thread completion model, explicit
ownership, and bounded work. They apply to Zig source, build files, tests, and
documentation. Every pull request must satisfy them.

Performance shape is a central priority alongside correctness: data-oriented
hot/cold layout, a functional core with explicit effects, and SIMD behind a
scalar fallback with test-first differential tests. See
[PERFORMANCE.md](PERFORMANCE.md).

For architecture see [CODEBASE.md](CODEBASE.md); for the test contract and
red-green process see [TESTING.md](TESTING.md); for setup and current checks see
[CONTRIBUTING.md](CONTRIBUTING.md).

## 1. Formatting and Language Level

- Require Zig 0.17.1.
- Use only the Zig 0.17.1 standard library and native OS interfaces. No
  third-party libraries are allowed, including in tests and examples, and no
  reference library source is vendored or linked. Development tools stay
  separate from the library.
- Follow `zig fmt`: four-space indentation and standard brace placement.
- Keep lines at 120 characters or fewer in Tempus-authored files.
- Keep non-documentation text files at 600 lines or fewer. Split code along responsibility boundaries.
  Documentation (`.md`, `.markdown`, `.rst`, `.adoc`, `.txt`) has no line-count limit. Use descriptive
  headings and links to keep long guides navigable. Preserve imported upstream skills byte-for-byte.
- Use `snake_case` for files, functions, and variables.
- Use `PascalCase` for types, type-level constants, and error names.
- Do not use emojis in Tempus-authored source, docs, branches, commits, or
  reviews.
- Use `@backingInt` and `@fromBackingInt` for integer-backed enums in Zig 0.17.
  Do not use the removed `@intFromEnum` and `@enumFromInt` spellings.
- Prefer `@splat` for array initialization instead of repetition expressions.
- Keep declarations close to use. Avoid file-scope mutable state.

## 2. Control Flow (Linux Kernel Style)

- Handle invalid input first and return early. Keep the happy path unindented.
- Do not nest control flow more than three levels inside a function. Extract a
  named helper instead.
- Use `switch` for multi-way branching. Do not build long `if`/`else if`
  ladders.
- State machines and event loops must be iterative. Recursion is prohibited in
  loop, request, stream, and backend paths.
- Every loop is bounded by a count, a capacity, or a written reason why an
  external contract makes termination the caller's responsibility.
- Drain queues in bounded batches so callbacks, completions, or ready sockets
  cannot starve timers, checks, or polling.
- Use `defer` and `errdefer` for cleanup. Do not emulate `goto error_out`.
- Keep cleanup order explicit; release locks and descriptors in reverse order of
  acquisition and ownership.

## 3. TigerBeetle Safety Rules

- Assertions state internal invariants. Return typed errors for anything a
  caller, peer, or operating system can cause.
- Use entry assertions for non-trivial internal functions: pointer validity,
  state-machine preconditions, index bounds, non-empty budgets, and lock
  ownership where the contract requires it.
- Use postcondition assertions when an invariant would otherwise be implicit,
  especially after queue splicing, descriptor adoption, and completion posting.
- Use `comptime` assertions to prove struct sizes, offset relationships, handle
  and request layout assumptions, and backend constants.
- Never disable runtime safety or weaken a check to make a test or benchmark
  pass. Release builds use ReleaseSafe. Do not add `@setRuntimeSafety(false)`.
- Check every caller- and OS-supplied length before allocation, indexing, or
  arithmetic. Use checked or overflowing operators where overflow is reachable.
- Use explicit casts and explicit integer widths at OS boundaries. Do not rely
  on implicit truncation or host word size.
- No silent fallback. If a platform feature is unavailable, return a typed error
  such as `NotSupported`; do not emulate different semantics quietly. The one
  documented init-time exception is Linux auto backend selection: when no
  backend is forced, io_uring may fall back to epoll/eventfd only for
  unavailable, blocked, or missing ring core probes; resource and unexpected
  errors propagate. An explicitly forced ring fails with a typed error when
  unavailable and does not fall back. Per-kind socket capability gaps are not
  silent fallback either: the stream driver selects documented readiness before
  acceptance without replay or a staged SQE.
- No `catch unreachable` unless a written proof shows the branch cannot occur.
- Do not let an assertion or panic be the only handling for recoverable OS or
  input failure.
- Assertions and bounds stay enabled in Debug and ReleaseSafe tests.

## 4. Loop Thread and Concurrency Rules

- All user callbacks run on the loop thread. An executor task never invokes a
  callback, mutates handle state, or walks loop-owned lists.
- Only documented thread-safe entry points (cross-thread wake or async send and
  request cancellation) may be called off the loop thread. Everything else is
  loop-thread-only.
- Prefer caller-supplied `std.Io` and `std.Io.Threaded` to a second pool. Do not
  create a library-owned thread pool; the caller owns the executor lifetime.
- Never rely on `std.Io.async` to offload blocking loop work: it may execute
  immediately on the caller under saturation. For required concurrency, use
  `std.Io.concurrent` and handle `error.ConcurrencyUnavailable` as backpressure
  before acceptance: no callback runs, the loop does not block, and the caller
  may retry. The bound is not a parameter of `std.Io.concurrent`:
  `concurrent_limit` belongs to `std.Io.Threaded.InitOptions`; for another
  caller-supplied executor, Tempus enforces its own admission bound.
- An executor task executes the blocking call without holding internal locks,
  records the result in caller-owned request storage, and posts the completion
  under the completion queue lock.
- Never call user code while holding an internal lock.
- Use explicit atomics and state transitions for cross-thread visibility. Name
  the memory ordering and write a brief comment explaining why that ordering is
  sufficient when it is not the default.
- Do not block the loop thread on a mutex, condition variable, executor task, or
  blocking syscall. Internal locks on the loop thread cover only short queue
  splices with no user code inside.
- Do not spawn threads per request or background threads. Use the caller-supplied
  `std.Io` executor; Tempus does not own a pool.
- Every accepted request completes exactly once. Validate and reject
  synchronously before acceptance, or guarantee a later loop-thread callback.
- Callback execution never happens inline from submit, cancel, or close.
- Cancellation may not free requests or buffers and may not deliver a callback
  before the executor task or backend has stopped touching them.
- Handle close waits for pending operations to settle and for descriptor
  ownership to end before invoking the close callback.

## 5. Memory and Ownership

- Caller-owned handles and requests must stay at a stable address from
  registration until their callback returns. Do not copy them while registered.
  On io_uring, storage stays stable until the terminal target CQE is reaped.
- Buffers passed to asynchronous operations are borrowed. They remain valid and
  unmodified until the callback, including after cancellation is requested.
- Do not retain pointers to caller buffers beyond the operation contract.
- No per-request allocation is a Tempus goal; caller-supplied `std.Io` futures
  may allocate internally. Loop internals may use the loop allocator only where
  documented at initialization.
- Intrusive links embedded in caller-owned requests are the default queue
  mechanism. Do not allocate a node per submission.
- Bound all queues explicitly. Return `QueueFull` or another typed error instead
  of growing without limit or dropping data.
- Adopt descriptors and sockets explicitly. Close only what the handle owns, and
  close once after pending operations settle.
- Release or copy OS API internal allocations before invoking a callback.
- Zero-initialize sensitive result fields where required, but do not add broad
  hidden clearing to hot paths without a documented reason.

### Planned M16 ownership rules

- Keep intrusive links private to their queue. For an MPSC candidate, document the publication order,
  acquire/release synchronization, sentinel lifetime and final producer access before reclaiming a node.
  A producer paused between head exchange and linking can stall the consumer. Return within budget and
  arrange a wake after linking. A swap alone proves neither progress nor contiguous paired publication.
- Executor workers currently release slots. A loop-owned index list needs a synchronized bounded return path
  that preserves capacity visibility. Include dispatch rollback and inline completion. Never overlay live
  atomic state with free links or assume a fixed index width fits.
- Debug and ReleaseSafe guards may check address and lifecycle while storage is valid. Pin at the first
  stable binding, allow legal reuse and preserve typed rejections. A canary cannot validate freed memory.
  Compile guard storage and checks out of ReleaseFast and ReleaseSmall.
- Staging owns a separate caller link until withdrawal or acceptance. Retry from Prepare or Check only
  on a progress signal within budget. Stop at QueueFull or ConcurrencyUnavailable, report permanent
  rejection to the owner and detach on shutdown. No request callback is due before acceptance.
- Use a caller-owned Task(Context, StepEnum) frame with typed completion adapters and comptime dispatch.
  Timer and Async are handles. Reuse union storage only after the previous operation and close obligations
  settle. Avoid runtime vtables, coroutine stacks and protocol dependencies.
- In the sharding example each caller thread drives its own loop. Transfer messages through fixed caller
  storage, never live handles. Publish before Async.send and retain a retry or shutdown path for queued
  data on send failure. A sleep flag alone races with poll entry. Leave affinity and thread setup to callers.

## 6. Error Handling

- Use explicit Zig error sets. Public functions state their error type.
- Map OS failures in platform modules into the public error taxonomy and preserve
  the raw OS code separately. Do not collapse distinct failures into one generic
  error.
- Keep end-of-stream, cancellation, timeout, and transport failure distinct.
- Do not swallow errors with `catch {}` unless the operation is explicitly
  best-effort and the comment states why ignoring it is safe.
- Errors carry no allocation and no formatted message. Callers format
  diagnostics.
- Partial progress is reported explicitly. A short read or write is not a silent
  success and a queued write remains borrowed until its own callback.
- A full bounded queue is a synchronous rejection, not a callback with a fake
  result.

## 7. Comments and Documentation

- Comments explain why, not what. Keep them brief: point to an invariant,
  ownership rule, ordering requirement, platform quirk, or deliberate divergence.
- Do not restate code in comments.
- Use `//` comments. `///` doc comments are allowed where the public contract
  cannot be expressed by names and types. Document ownership, cancellation, and
  callback-thread rules on public entry points.
- Do not add `TODO`, `FIXME`, `XXX`, or `HACK` markers.
- Do not use `std.debug.print` outside test blocks. Use a scoped logger if
  library diagnostics are ever required, and never log buffer contents.
- Delete dead code, unused imports, and commented-out blocks in the same change.
- Do not include generated output, payload dumps, or secrets in documentation.

## 8. Public API Rules

- Treat libuv's handle and request lifecycle as the primary API semantics guide
  only. Use Zig naming, types, and safety and optimize for Zig rather than C or
  ABI parity. Record deliberate differences in
  [CODEBASE.md](CODEBASE.md#compatibility-notes).
- Do not add `uv_` prefixes, C callback structs, C ABI shims, or a C header in
  the baseline.
- Keep configuration explicit: caller-supplied `std.Io` concurrency limits and
  stream queue capacities are arguments to initialization, not environment-variable
  lookups. Do not create a second pool.
- Do not expose libuv utility wrappers already covered by Zig std: threads,
  mutexes, conditions, buffers, queues, or allocators.
- Keep one-shot operations on caller-owned requests and repeatable events on
  handle callbacks. Do not blur the two lifetime contracts.
- Public functions use explicit types at module boundaries. Avoid `anytype`
  except for genuinely polymorphic helpers with a documented contract.
- Do not use a runtime vtable or function-pointer table for platform dispatch.
  Select the OS and architecture at comptime. Within Linux, runtime per-loop
  probes at init choose io_uring or epoll/eventfd; a forced ring selection fails
  with a typed error if unavailable.
- Keep platform differences behind `src/platform/` modules. Core code must not
  accumulate per-OS conditionals beyond documented contract mapping.
- An API that cannot be supported on a target returns a typed error instead of
  silently changing semantics.

## 9. Platform and Architecture Rules

- Isolate syscalls, libc bindings, Win32 calls, and ioctl-style constants in
  platform modules.
- Use portable atomics and explicit integer widths. Do not add architecture-
  specific assembly in the baseline.
- Do not assume pointer size, page size, descriptor signedness, or handle and
  socket compatibility across platforms.
- Use compile-time assertions for layout relationships in shared structs.
- Keep wake paths and completion records identical in ownership semantics across
  io_uring, epoll, kqueue, and IOCP.
- On Linux, use `std.os.linux.IoUring` directly; do not link liburing or
  third-party wrappers. OS selection is comptime; backend selection is once per
  loop at init via setup and opcode probes, with auto-fallback to epoll/eventfd
  for unavailable, blocked, or unsupported baseline cases. Test-only forced
  ring or epoll selections fail typed if unavailable and never fall back. Never
  switch backends live or replay operations, and never assume a kernel version.
- Bound SQ and CQ batches and drain fairly. Apply backpressure before accepting
  work when SQ space or tracked in-flight requests are exhausted. Keep request
  and buffer storage stable until the terminal target CQE; distinguish
  cancellation CQEs, `IORING_CQE_F_MORE` (more completions for the same
  operation may follow, including multishot), and user callbacks, and never run
  user callbacks directly from CQE handling.
- Registered files and buffers and multishot accept or recv are opt-in,
  capability-gated enhancements disabled by default; they are never baseline
  assumptions.
- Preserve raw OS codes without leaking platform-specific numeric constants into
  shared state machines.

## 10. Testing

Follow [TESTING.md](TESTING.md) for the full test contract and deterministic
scenarios.

- For every implementation, feature, or bug fix, specify first a deterministic
  failing test for the intended reason, then make the minimal change, then
  refactor and rerun.
- For vectorized paths, add deterministic scalar-vs-vector differential tests
  first, per [PERFORMANCE.md](PERFORMANCE.md).
- Put tests in `tests/<area>-test/*.zig`, aggregated by `tests/main.zig`, named
  `<Area>: <behavior>`.
- Library sources contain no test blocks. Shared fixtures belong in
  `tests/support.zig`.
- Use caller-supplied `std.Io` and `std.Io.Threaded`; do not create a second
  pool. Never rely on `std.Io.async` to offload blocking loop work.
- For required concurrency, set `concurrent_limit` on
  `std.Io.Threaded.InitOptions`, or bound admission inside Tempus for another
  caller-supplied executor, and test `error.ConcurrencyUnavailable` as
  backpressure before acceptance.
- Use a deterministic clock seam and fake backend for loop ordering, timers, and
  drain budgets. Tests must not depend on wall-clock timing.
- Use only loops, pipes, and ephemeral loopback sockets in integration tests.
  Do not send external network traffic or depend on host locale.
- Cover success, error, cancellation, and close-drain paths for changed code.
- For TCP and stream changes, cover per-kind ring capability gaps separate from
  ring core, pre-acceptance readiness fallback without replay or staged SQEs,
  observer/operation/stream token namespace isolation and stale/forged tokens,
  late partial write progress after accepted cancel retaining the prefix,
  accepted-socket SIGPIPE suppression and raw setup errno, and Windows pre-bind
  validation leaving wrappers unbound and rebindable.
- For Linux backend changes, cover the io_uring completion, cancellation,
  multishot, buffer-reuse, probe, and forced-ring scenarios in
  [TESTING.md](TESTING.md). For kqueue cover EVFILT_USER wake, readiness,
  flush-before-cancel ordering across bounded batches, multi-filter merge during
  cancellation, injected filter fault rollback and retained events, retained-close
  deduplication, and close drain; for IOCP cover wake packets, CancelIoEx
  matching records, slot retention through cancellation, distinct HANDLE/SOCKET
  wrappers with caller-owned binding proof, foreign/key-mismatch rejection,
  pre-bind reservation rejection without association, wrapper invalidation
  after close, deterministic handle reuse, and close drain.
- Cover exactly-once callback delivery, loop-thread completion, buffer borrowing
  through cancellation, queue bounds, timer order, and handle close ordering.
- Cover boundary lengths and overflow cases at OS-facing arithmetic.
- Run both Debug and ReleaseSafe before review.
- Do not weaken or delete an assertion, bound, or test to make a change pass.

## 11. Verification

The M0-M13 tree provides the verified Zig baseline, and the M14 hardening tree
adds merged PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark
scripts, unittest tests, and package validation; PR #76 passed all 31 hosted
checks. Per-run counts, merged PR
results, and historical `/bench` runs live in
[TESTING.md](TESTING.md#local-verification-evidence). `0.1.0` is unreleased.
M13 measured results and the open Global Parity Gate (including the M14 native
Linux diagnostic rerun's separate whole-process `strace` counts, which do not
replace M13 evidence) are recorded in [PERFORMANCE.md](PERFORMANCE.md). Local Linux Debug and ReleaseSafe
coverage spans the stream core, loopback TCP and UDP, pipe/Unix-socket/TTY
lifecycle, filesystem requests, `fs_poll` readiness/update/stop/close drain,
`fs_event` delivery and hardening, DNS/entropy seams, process/signal watchers,
deterministic capability/fallback/token/teardown cases, accepted-socket and
pipe SIGPIPE handling, UDP datagram bounds/truncation, SIMD differential cases,
layout and counter surfaces, O(1) kind counts, and backend parity workloads,
plus cross-target compile checks including `bench/` for all 21 targets.
macOS/BSD runtime suites remain gated to native targets where noted. The
syntactic style scanner in `tests/check-test/style_test.zig` scans `build.zig`,
`bench/**/*.zig`, `src/**/*.zig`, and `tests/**/*.zig` (not `scripts/`);
keep Tempus-authored files within 120 columns and non-documentation files at
600 lines or fewer. Developer-only Python 3 standard-library scripts and
unittest tests under `scripts/` are excluded from package fetch and not needed
to build the library or run `zig build test`; `zig build verify-release` runs
`scripts/verify_release.py`. Merged PR #77 adds bounded sparse scans and
pending stream/completion liveness tracking in
`src/loop/stream_driver/liveness.zig` and `tests/loop-test/` with layout
entries in `tests/check-test/layout_test.zig`. The repository includes
`.pre-commit-config.yaml` with hooks for staged whitespace and conflict markers,
the 600-line limit for non-documentation text files,
`zig fmt --check` on `.zig`
files, and `nix flake check --no-build --no-update-lock-file` on flake changes.
Install them with
`direnv exec . pre-commit install` and run all hooks with
`pre-commit run --all-files`. Also review links, the 120-column limit for
Tempus-authored content, and clean scope. See [TESTING.md](TESTING.md) for
test-first rules.

The verified code gate is:

```sh
zig fmt --check .
zig build
zig build check
zig build test --summary all
zig build bench
```

`zig build bench` runs the ReleaseSafe benchmark suite (`-Dbench-section`,
`-Dbench-workload`, and `-Dbench-backend` options are supported) and is verified
at `2f7ff24`; `zig build check` compiles `bench/` on all 21 cross targets.
Reviewers verify that a change does not weaken these gates, remove coverage, or
hide a failure. Keep [CONTRIBUTING.md](CONTRIBUTING.md) in sync with the
verified commands; do not document unverified commands.

## 12. Performance Priorities

See [PERFORMANCE.md](PERFORMANCE.md). These rules are central, not optional:

- Data-oriented hot/cold layout: keep hot per-iteration state in contiguous
  loop-owned arrays with explicit alignment and generation counters, referenced
  by dense indexes rather than pointer chasing. Keep registration, error mapping,
  close draining, and diagnostics off the poll-to-callback path. Prove layout
  assumptions with comptime assertions and do not change layout without
  measurement.
- Functional core with explicit effects: write loop, request, and handle
  transitions as pure functions from current state to next state plus an
  explicit effect list such as poll registration, wake, close, post, or callback.
  Decide transitions separately from executing effects. Loop-side effects run
  only on the loop thread; worker tasks may post completions and wake the poller
  across threads.
- SIMD with scalar fallback: use Zig `@Vector` types and builtins. Gate vector
  paths with comptime ISA checks behind a portable scalar oracle, handle tails
  and alignment explicitly, and never read past caller buffer length. Add
  deterministic differential tests over fixed seeds, boundary lengths,
  alignments, and tails before benchmarks. No architecture-specific assembly in
  the baseline.

## 13. Example

```zig
const std = @import("std");

// Deadline comparison uses the loop's monotonic clock domain.
pub fn is_due(now_ns: u64, deadline_ns: u64) bool {
    return now_ns >= deadline_ns;
}

// Cap one iteration's completion batch so callbacks cannot starve polling.
pub fn completion_budget(pending_len: usize, max_len: usize) usize {
    std.debug.assert(max_len > 0);
    return @min(pending_len, max_len);
}
```

The example is illustrative; production code uses the named types and state
machines defined in `CODEBASE.md`.
