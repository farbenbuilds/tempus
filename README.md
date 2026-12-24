<p align="center">
  <img src="https://raw.githubusercontent.com/farbenbuilds/tempus/main/misc/tempus-banner.png" alt="tempus banner">
</p>

<p align="center">
  <a href="https://github.com/farbenbuilds/tempus/actions/workflows/lint.yml"><img
    src="https://github.com/farbenbuilds/tempus/actions/workflows/lint.yml/badge.svg"
    alt="Lint"></a>
  <a href="https://github.com/farbenbuilds/tempus/actions/workflows/test.yml"><img
    src="https://github.com/farbenbuilds/tempus/actions/workflows/test.yml/badge.svg"
    alt="Test"></a>
  <a href="LICENSE"><img
    src="https://img.shields.io/badge/license-MIT-blue.svg"
    alt="License: MIT"></a>
  <a href="https://ziglang.org/download/"><img
    src="https://img.shields.io/badge/zig-0.17.1-orange.svg"
    alt="Zig 0.17.1"></a>
</p>

# tempus

tempus is a fast, light-weight, cross-platform asynchronous I/O library for Zig
0.17.1. The architecture is built around one loop thread, a caller-supplied
`std.Io` executor (typically `std.Io.Threaded`) with explicit bounded
concurrency for operations the operating system cannot complete
asynchronously, explicit ownership, typed errors, and best-effort cancellation.

libuv's [handle and request lifecycle](https://docs.libuv.org/en/v1.x/design.html)
is the primary API semantics guide only; tempus is optimized for Zig, not C or
ABI parity. [libxev](https://github.com/mitchellh/libxev) and
[lalinsky/zio](https://github.com/lalinsky/zio) are secondary Zig-native
references for backend organization and completion-oriented design.

## Status

M0, M1, M2, M3, and M4 are complete. The repository contains the architecture and
policy documents, the MIT license, Nix development shells pinned to Zig 0.17.1, and
`.pre-commit-config.yaml`, plus the build scaffolding, core runtime, Linux platform
layer, M3 kqueue/IOCP backends, and M4 executor:

- `build.zig` and `build.zig.zon` with no third-party dependencies,
- the `tempus` module and static library,
- `src/root.zig` and `src/error.zig` with the error taxonomy, raw OS code
  storage, and result outcome types,
- M1 core modules: `src/loop.zig`, `src/loop/config.zig`,
  `src/loop/handles.zig`, `src/loop/close.zig`, `src/loop/ops.zig`,
  `src/handle.zig`, `src/request.zig`, `src/completion.zig`, and `src/timer.zig`,
- M2 platform layer: `src/platform.zig`, `src/platform/contract.zig`,
  `src/platform/posix.zig`, `src/platform/epoll.zig`,
  `src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
  `src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
  `src/platform/io_uring/optional.zig`, and `src/platform/linux.zig`,
- M3 backends: `src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
  `src/platform/windows.zig`, and `src/platform/windows/sys.zig`,
- M4 executor: `src/work.zig`, `src/executor.zig`, and
  `src/executor/state.zig`, with `LinuxExecutor`, `KqueueExecutor`, and
  `WindowsExecutor` platform aliases and loop ops rollback and cancel-publish
  helpers,
- deterministic tests under `tests/` (`tests/check-test/`, `tests/error-test/`,
  `tests/handle-test/`, `tests/request-test/`, `tests/completion-test/`,
  `tests/timer-test/`, `tests/loop-test/`, `tests/work-test/`,
  `tests/executor-test/`, `tests/concurrency-test/`, `tests/platform-test/`,
  and `tests/contract-test/`) with `tests/main.zig`, `tests/support.zig`, and
  `DeferredIo`/`GatedIo` fixtures under `tests/support/`, including live kqueue
  and IOCP suites, explicit operation cancellation with distinct target and
  cancel callbacks, retained ready-event batches with atomic completion
  reservation, transactional kqueue updates, explicit IOCP binding validation,
  and live executor poller-wake tests on OS backends.

M5+ runtime layers (observers, async, streams such as TCP, UDP, pipes, and TTY,
filesystem, DNS, random, process, signal), benchmarks, and examples are still
planned; there are no examples or released API yet. Signal
and process watchers are not implemented. GitHub Actions workflows in
`.github/workflows/` run formatting, native tests on `ubuntu-latest`,
`macos-15-intel`, and `windows-latest`, and cross-target type checks including
macOS, FreeBSD, NetBSD, OpenBSD, and Windows. Linux and Windows IOCP runtime
coverage exists; macOS kqueue tests are configured for the native macOS runner,
while FreeBSD/NetBSD/OpenBSD remain compile-only and DragonFly is not compile-checked
because its libc is unavailable in the verified toolchain. See
[CONTRIBUTING.md](CONTRIBUTING.md) for verified commands.

## Design Goals

- Minimal: one loop model, one request lifecycle, and one completion path.
  Every asynchronous one-shot operation uses caller-owned request storage.
- Fast: callbacks and state transitions stay on the loop thread; operations use
  the native poll backend directly, with bounded concurrency on the
  caller-supplied `std.Io` executor for blocking gaps. No per-request allocation
  is a Tempus goal; std.Io futures may allocate internally.
- Portable: Linux, BSD, macOS, and Windows share one contract while using
  io_uring or epoll, kqueue, and IOCP respectively.
- Safe by construction: ownership, close ordering, cancellation, and buffer
  lifetimes are part of the API contract rather than caller folklore.
- Bounded: queues, drain budgets, and peer- or caller-controlled lengths have
  explicit limits. No unbounded buffering and no busy waiting.

## Performance Priorities

These are central design priorities, detailed in
[PERFORMANCE.md](PERFORMANCE.md):

- Data-oriented hot/cold layout: hot per-iteration paths process contiguous
  arrays of records with explicit alignment and generation counters; cold setup,
  registration, error mapping, close draining, and diagnostics stay off the
  poll-to-callback path. Layout changes require measurement.
- Functional core with explicit effects: loop, handle, and request transitions
  are pure functions from current state to next state plus an explicit effect
  list. Loop-side effects run only on the loop thread; executor tasks may post
  completions and wake the poller across threads.
- SIMD with scalar fallback: vectorized hotspots use Zig `@Vector` types gated
  by comptime ISA checks behind a portable scalar oracle. Test-first differential
  tests compare both paths before any benchmark; no architecture-specific
  assembly in the baseline.

## API Surface

tempus targets broad, lean libuv coverage: the common asynchronous I/O
categories are covered, while C compatibility helpers and redundant utilities
are omitted.

| Area | Target surface |
| --- | --- |
| Loop | init and close, run, run_now, stop, cached monotonic time, loop alive state, handle walk, ref and unref |
| Handles | timer, idle, prepare, check, poll, async, signal, process, fs_event, fs_poll |
| Streams | TCP, UDP, pipe (Unix and anonymous), TTY; listen, accept, connect, read, write, shutdown |
| Filesystem | open, close, read, write, stat, access, chmod, chown, utime, link, mkdir, rename, unlink |
| Paths and copy | readlink, realpath, copyfile, sendfile, fs_poll, fs_event |
| DNS and work | getaddrinfo, getnameinfo, random, generic work requests |
| Lifecycle | cancellation, handle close callbacks, typed errors with preserved OS codes |

The loop, lifecycle, timer, completion, work request, executor, and platform
modules exist today; observers, async, streams, filesystem, DNS, random, process,
and signal remain planned.

Lean means no C ABI, no C callbacks, no libuv thread or synchronization
wrappers, no buffer or queue containers, and no allocator helpers. Those
utility layers belong to Zig's standard library. tempus uses only Zig 0.17.1's
standard library and native OS interfaces; no third-party library is allowed,
including in tests or examples, and no `zon2nix` or dependency lock tooling is
needed because there are no third-party Zig dependencies. Configuration is
explicit at loop and handle initialization; the library does not read
environment variables.

## Execution Model

The loop thread is the thread that calls `run` or `run_now`. It owns polling,
timer ordering, handle state, and all user callbacks. All callbacks run on that
thread, including completions produced by the supplied executor.

Operations register only while a request is pending and use the fixed backend
selected once at loop init. On Linux, init probes io_uring setup and baseline
opcodes and falls back to epoll/eventfd when unavailable, blocked, or
insufficient; resource and unexpected errors propagate, and tests may force
either backend with no live switch or replay. Supported socket
accept/connect/send/recv and file reads/writes submit directly via io_uring;
other descriptors use poll readiness, and unsupported file operations route to
bounded `std.Io` before submission. DNS lookup and generic user work use bounded
concurrency on the caller-supplied `std.Io` executor (prefer
`std.Io.Threaded`); Tempus does not create a second pool. `std.Io.async` may
execute immediately on the caller under saturation, so it is never used to
offload blocking loop work. Operations that require concurrency use
`std.Io.concurrent`; the limit is a `concurrent_limit` field in
`std.Io.Threaded.InitOptions`. For another caller-supplied executor, Tempus
enforces its own admission bound before submission and handles
`error.ConcurrencyUnavailable` as backpressure before acceptance. The executor
posts the completed request to the loop's completion queue and wakes the poller.
The loop drains a bounded batch and invokes callbacks without holding internal
locks.

Ownership is caller-side and explicit:

- Handles, requests, result storage, and ordinary buffers are caller-owned and
  must remain at a stable address while registered.
- A read or write buffer is borrowed until its completion callback, even when
  cancellation was requested.
- A handle owns its descriptor or socket once adopted and closes it after
  pending operations settle. Its close callback is the last event for that
  handle.
- A request callback runs exactly once for every accepted submission and is the
  last event for that request. Memory must not be reused before it runs.

Cancellation is best-effort. Work that is still queued and removable completes
with `Canceled`. An event-loop operation completes with `Canceled` when the
backend can withdraw it without invalidating memory. Explicit operation
cancellation through `loop.cancel_operation(io, target, cancel)` uses a distinct
caller-owned cancel request bound to the same handle: the target callback runs
first, then the cancel callback
runs once, and both settle before handle release and close. A canceled target
reports `Canceled` with the backend's raw OS code; a target whose readiness the
backend can observe or flush before withdrawal keeps its real result and the
cancel callback reports `Busy`. Kqueue flushes ready target events before
removing filters and merges all ready filter bits for a slot without stale
duplicates; epoll removes registered interest before polling, so it can cancel
undelivered readiness like any pending target. IOCP keeps overlapped slots and
caller buffers live until the matching completion packet. In-flight blocking
work that
cannot be stopped safely returns `Busy` from the cancel call and completes
normally. Callbacks always run on the loop thread. When a ready-event batch
cannot be posted because the completion queue is full, the loop retains the
unprocessed events in bounded storage, drains queued completions first, and
retries them before the next poll without busy waiting. Target and optional
cancel completion capacity is reserved under the queue lock before destructive
backend work, rolled back on error, and committed as a contiguous pair. Windows
IOCP binds through caller-owned wrappers recording the proven port and key,
reserves capacity and validates duplicate tokens before binding, rejects foreign
bindings and key changes before acceptance, and leaves the wrapper unassociated
on those pre-bind rejections; a post-bind OS submission failure still keeps the
wrapper associated even when the slot reservation is rolled back. It invalidates
a wrapper when its handle or socket closes and binds reused raw handle values
freshly through a new wrapper.

## Platform Targets

| Platform | Backend | Wake mechanism |
| --- | --- | --- |
| Linux | io_uring preferred; epoll fallback | ring-polled eventfd; eventfd for epoll |
| BSD and macOS | kqueue | EVFILT_USER |
| Windows | IOCP for overlapped operations | PostQueuedCompletionStatus |

Toolchain targets are x86_64, ARM (aarch64, with 32-bit arm as a compile goal),
and RISC-V (riscv64). The Linux io_uring/epoll backends and Windows IOCP backend
have live tests; the BSD/macOS kqueue backend is implemented with live tests gated
to kqueue targets, configured for the native macOS CI runner, and compile-checked
on macOS, FreeBSD, NetBSD, and OpenBSD. DragonFly is recognized by the kqueue
selector but is not compile-checked because its libc is unavailable in the
verified toolchain. Kqueue uses full-generation 64-bit user data and returns
`NotSupported` on 32-bit pointer targets instead of truncating generation tags.
No FreeBSD/NetBSD/OpenBSD runtime claim is made without a kqueue runner.

## Compatibility and Limits

libuv is a semantics guide only for handle and request lifecycle, loop iteration,
close callbacks, and broad platform coverage. tempus is not a drop-in
replacement and is optimized for Zig rather than C parity: it has a Zig API, no
`uv_*` C ABI, caller-owned request storage, typed errors with a preserved raw OS
code, a caller-supplied `std.Io` executor with explicit bounded concurrency and
`ConcurrencyUnavailable` backpressure, and explicit cancellation outcomes. No
per-request allocation is a Tempus goal; std.Io futures may allocate internally.
Deliberate differences are recorded in
[CODEBASE.md](CODEBASE.md#compatibility-notes).

libxev informs the static backend boundary and Zig-native ergonomics.
lalinsky/zio informs completion-oriented I/O observations. c-ares/c-ares is the
DNS design and API reference only for M11, just like libuv, libxev, and zio.
None is a dependency,
and no source is vendored, copied, or linked from them or from libuv. Only the
Zig standard library and native OS interfaces are used, including in tests and
examples.

## Setup and Checks

The Nix flake provides a default development shell and, on Linux, a musl shell,
both pinned to Zig 0.17.1. `.envrc` selects `.#musl` on musl Linux and `.#default`
elsewhere. Choose one shell command, then verify the toolchain and run the
checks:

```sh
nix develop          # default shell
nix develop .#musl   # Linux musl shell
direnv allow         # optional: selects .#musl on musl Linux, .#default elsewhere
zig version          # must print 0.17.1
zig fmt --check .    # formatting gate
zig build            # module and static library build
zig build check      # type-check library and tests
zig build test --summary all  # Debug and ReleaseSafe suites
git diff --check
direnv exec . pre-commit install   # install hooks from .pre-commit-config.yaml
pre-commit run --all-files         # run every hook on the tree
```

Cross-target checks use `zig build check -Dtarget=<target>`; Linux and Windows
IOCP backends are implemented and live-tested, while BSD/macOS kqueue backends
are implemented, compile-checked on macOS, FreeBSD, NetBSD, and OpenBSD, and
gated to kqueue runners for runtime execution. Native CI runs `zig build test`
on Linux, macOS, and Windows; DragonFly is not compile-checked because its libc
is unavailable in the verified toolchain.

The hooks check staged whitespace and conflict markers, the 600-line limit for
Tempus-authored files, `zig fmt --check` for `.zig` files, and
`nix flake check --no-build` when `flake.nix` or `flake.lock` changes. Every
Tempus-authored file stays at 600 lines or fewer and 120 columns or fewer, with
no emoji. Faithfully imported tachyon content under `.agents/skills/` is kept
unchanged; the `max-file-lines` hook exempts only the three named upstream
`SKILL.md` files in `.pre-commit-config.yaml`. The configuration requires
pre-commit 4.7.0 or newer.

If not using Nix, install Zig 0.17.1 directly. See
[CONTRIBUTING.md](CONTRIBUTING.md) for the verified commands. Test-first rules
are in [TESTING.md](TESTING.md).

## Documentation

- [CODEBASE.md](CODEBASE.md): architecture, ownership, loop and executor flow,
  source layout, platform backends, and compatibility notes.
- [COUNTERPARTS.md](COUNTERPARTS.md): pinned libuv, libxev, lalinsky/zio, and
  c-ares/c-ares snapshots, source counterparts (implemented and planned), and behavioral differences.
- [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md): agent roster, ownership map,
  handoff workflow, and per-client subagent definitions.
- [CODING_CONVENTION.md](CODING_CONVENTION.md): Linux kernel and TigerBeetle
  style rules adapted to Zig 0.17.1 and loop-thread concurrency.
- [PERFORMANCE.md](PERFORMANCE.md): data-oriented hot/cold layout, functional
  core with explicit effects, SIMD with scalar fallback, and differential tests.
- [CONTRIBUTING.md](CONTRIBUTING.md): current setup, pre-commit hooks, verified
  checks, pull request process, dependency policy, and release policy.
- [TESTING.md](TESTING.md): pure-Zig test constraints, test-first red-green
  loop, deterministic scenarios, and test commands.
- [SECURITY.md](SECURITY.md): reporting channel, scope, and contributor rules.
- [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md): community standards and enforcement.
- [TODO.md](TODO.md): implementation roadmap and milestone status.

## License

MIT. See [LICENSE](LICENSE).
