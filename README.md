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

M0-M13 are implemented and verified, and the M14 hardening tree is merged
(PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark scripts,
unittest tests, and package validation); PR #76 passed all 31 hosted checks.
Merged PR #82-#89 add cache-line-isolated `WakeGate` wake gating across Linux
epoll/io_uring, kqueue, and IOCP with io_uring in-ring wake drain, the
ReleaseFast head-to-head comparison runner and SVG charts in
[bench/README.md](bench/README.md), and `.github/workflows/bench-compare.yml`;
historical live run `53169994833` passed both compare and refresh jobs and PR
#89 merged the refreshed charts at `d84a213` (workflow evidence only, not a
parity pass). Merged PR #92 (`82207c0`), #93 (`df271ba`), #95 (`4a333f3`), #94
(`d811174`), and #96 (`07c173b`) add the benchmark RSS capacity profile and
init-memory attribution, pinned zix TCP/UDP comparison harness, Linux epoll
persistent stream registration, Linux io_uring slot/cancel polish with
optional-feature benchmarks, and Priority 1 wake-path diagnostics and scan fast
paths; each recorded 31 checks passed and 2 skipped on its final head. Run
`53260651276` at `07c173b` passed both compare and refresh jobs and PR #97
(`a6145b9`, `[skip ci]`) merged the refreshed comparison tables and charts,
verified with `report.py --check` on the downloaded artifact. See
[TESTING.md](TESTING.md) for
per-run verification evidence, merged PR results, and historical `/bench` runs
and records,
and [PERFORMANCE.md](PERFORMANCE.md) for measured results and open parity gaps.
`0.1.0` is unreleased. The Global Parity Gate remains open before M17: M13
throughput/latency/RSS and syscall-accounting gaps remain, the final hosted
`ubuntu-24.04` ReleaseFast comparison at `a6145b9` shows open `async_wake`
throughput/latency and Peak RSS gaps, and the M14 diagnostic native Linux rerun
failed at least one threshold on every Tempus-versus-reference row on that host
without replacing the M13 record. M15 is policy-gated; M16,
examples, and M17 downstream migration remain planned or deferred. Kqueue
runtime suites run only on native kqueue targets. The repository contains the
architecture and policy documents, the MIT license, Nix development shells pinned
to Zig 0.17.1, and `.pre-commit-config.yaml`, plus the build scaffolding, core
runtime, Linux platform layer, M3 kqueue/IOCP backends, M4 executor, M5
observer/async implementation, generic stream core, TCP, UDP, pipe/Unix-socket,
and TTY/console transports:

- `build.zig` and `build.zig.zon` with no third-party dependencies,
- the `tempus` module and static library,
- `src/root.zig` and `src/core/error.zig` with the error taxonomy, raw OS code
  storage, result outcome types, and M5 observer/async re-exports,
- M1 core modules: `src/loop/loop.zig`, `src/loop/config.zig`,
  `src/loop/handles.zig`, `src/loop/close.zig`, `src/loop/ops.zig`,
  `src/core/handle.zig`, `src/core/request.zig`, `src/core/completion.zig`, and `src/loop/timer.zig`,
- M2 platform layer: `src/platform/platform.zig`, `src/platform/contract.zig`,
  `src/platform/posix.zig`, `src/platform/posix/net.zig`,
  `src/platform/socket.zig`, `src/platform/datagram.zig`, `src/platform/epoll.zig`,
  `src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
  `src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
  `src/platform/io_uring/optional.zig`, `src/platform/fs.zig`,
  `src/platform/fs/{types,transfer,posix,windows}.zig`,
  `src/platform/fs/posix/{common,path,tree,transfer}.zig`,
  `src/platform/fs/windows/{common,path,tree,transfer,nt_path}.zig`, and
  `src/platform/linux.zig`,
- M3 backends: `src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
  `src/platform/windows.zig`, `src/platform/windows/sys.zig`, and
  `src/platform/windows/net.zig`,
- M4 executor: `src/executor/work.zig`, `src/executor/executor.zig`, and
  `src/executor/state.zig`, with `LinuxExecutor`, `KqueueExecutor`, and
  `WindowsExecutor` platform aliases and loop ops rollback and cancel-publish
  helpers,
- M5 observers and async: `src/loop/observers.zig`, `src/loop/async.zig`, and loop phase
  drivers `src/loop/drive.zig`, `src/loop/snapshot.zig`,
  `src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`, and
  `src/loop/async_driver.zig`, with poll-observer capability hooks in
  `src/platform/linux.zig` and `src/platform/windows.zig`,
- M6 stream core and TCP: `src/stream/stream.zig`, request types in
  `src/stream/requests.zig`, race-aware admission in `src/stream/admission.zig`,
  loop socket driver in `src/loop/stream_driver.zig` and
  `src/loop/stream_driver/types.zig`, and TCP in
  `src/network/tcp/{tcp,listener,transport,requests}.zig`; one active
  read, bounded FIFO write and accept queues, suffix-only partial retries,
  cumulative terminal progress, late partial progress after accepted cancel
  settling once with the accepted prefix retained, shutdown ordering,
  caller-owned borrowed buffers, cancellation, adoption, typed errors with raw
  OS codes, disjoint observer/operation/stream token namespaces, direct Linux
  io_uring SQEs selected per operation kind with pre-acceptance readiness
  fallback and no replay, persistent edge registration on Linux epoll,
  one-shot readiness on kqueue/io_uring, Windows
  overlapped AcceptEx/ConnectEx with pre-bind validation, accepted-socket
  SIGPIPE suppression, and asynchronous close drain,
- M7 UDP: `src/network/udp/udp.zig` with request wrappers in
  `src/network/udp/requests.zig` and datagram metadata in
  `src/platform/datagram.zig`; bind, send, and one active receive per socket
  state; request-owned stable native msghdr/iovec or WSABUF/source storage;
  source endpoint, message length, and truncation (`MSG_TRUNC` on Linux and
  `WSAEMSGSIZE` on Windows, copied length where the OS omits original length);
  independent Linux SENDMSG/RECVMSG probes with direct SQEs or one-shot
  readiness fallback without replay, persistent epoll UDP edge registration,
  kqueue one-shot rearm; Windows overlapped WSARecvFrom/WSASendTo;
  cancellation and close drain,
- M8 pipes and TTY: `src/stream/pipe.zig` and `src/stream/tty.zig` over the
  generic stream core, `src/loop/stream_driver/pipe.zig`, and
  `src/loop/stream_driver/attach.zig` with `src/platform/pipe.zig`,
  `src/platform/tty.zig`, `src/platform/windows/pipe.zig`, and
  `src/platform/windows/stream.zig`; connected/adopted Unix sockets, anonymous
  pipes, and Windows overlapped named pipes support read, bounded FIFO
  write/`QueueFull`, EOF, raw errors, cancellation, and asynchronous close drain;
  POSIX descriptor readiness uses one-shot epoll/kqueue/io_uring poll with EAGAIN
  rearm and no replay; Unix sockets support half-close shutdown while anonymous
  ends reject it explicitly; Unix sockets keep `MSG_NOSIGNAL`/`SO_NOSIGPIPE`,
  macOS/NetBSD use per-descriptor `F_SETNOSIGPIPE`, and Linux or
  FreeBSD/OpenBSD use per-thread signal masking without process-global changes
  (Linux preserves pre-existing pending SIGPIPE, uses bounded interrupted-wait
  retries and checked mask restoration, and selects `rt_sigtimedwait_time64`
  where required; unsupported targets return `NotSupported`); Windows rejects
  synchronous/anonymous handles and distinguishes broken writes (`BrokenPipe`)
  from read EOF (`EndOfStream`) with raw Windows codes for immediate and
  deferred completions; TTY/console controls are capability-gated with split
  window query/resize flags and explicit `NotSupported` for unsupported async
  consoles and non-terminal descriptors,
- M9 filesystem baseline, `fs_poll` descriptor readiness, and the M10 tree and
  transfer slice: `src/filesystem/{fs,admission,sendfile,worker}.zig` and
  `src/platform/fs.zig` with native helpers in
  `src/platform/fs/{types,transfer,posix,windows}.zig` and split
  path/tree/transfer helpers in `src/platform/fs/posix/` and
  `src/platform/fs/windows/`; bounded caller-supplied
  executor work for baseline and extended operations, direct Linux io_uring
  read/write plans when selected with no post-submit fallback, borrowed
  paths/buffers/output storage, raw OS error preservation, mode validation
  through 0o7777, Windows ACL access probes, and `FsPoll` descriptor readiness
  over the shared M5 poll registry/driver with `.fs_poll` handle kind, interest
  update, stop, stale-token filtering, no inline callbacks, bounded capacity,
  borrowed caller descriptor ownership, and async close drain; readlink,
  realpath, walk, and copyfile always select the bounded worker plan before
  submission, while sendfile selects sequenced positional direct io_uring
  alternating read/write chunks when ring read/write is supported and otherwise
  selects the bounded worker plan, with one plan preselected and no replay or
  post-submit backend switch; worker copyfile/sendfile supports cooperative
  cancellation and coherent monotonic 64-bit `Progress` via tagged 32-bit slots
  safe on 32-bit targets such as `x86-linux-musl`; buffer prefix progress,
  symlink-safe traversal, unknown dirent stat fallback, regular-source bounds,
  handle-identity alias rejection, and positional sendfile offsets; Windows
  path hardening covers final path prefix preservation, long paths and UTF-16
  surrogate boundary conversion, reparse record length/unit validation, and
  junction readlink/realpath, walk non-descent, copyfile alias rejection, and
  cleanup; Linux dirent validation rejects malformed records; Windows IOCP
  rejects `fs_poll_start` with `NotSupported`; path polling is not implemented,
  and native `fs_event` uses inotify, kqueue vnode, or overlapped
  ReadDirectoryChangesW with executor path preparation, loop-completion
  registration, pending-start stop/close drain, completion-phase callbacks,
  caller storage, raw failure codes, platform flag differences and overflow
  reporting, generation-tagged observer tokens in
  `src/loop/fs_event_driver/token.zig`, terminal revocation and
  `finish_terminal` cleanup, strictly mapped inotify flags (no spurious
  empty-flag events from unmapped bits such as `IN_ISDIR`), Windows
  `max_transfer_len` validation and overflow-safe `FILE_NOTIFY_INFORMATION`
  parsing, stale-event rejection, and cancel/close drain,
- M11 DNS and OS entropy: `src/network/dns.zig`, `src/random/random.zig`,
  `src/platform/dns.zig`, `src/platform/dns/{types,posix,windows}.zig`, and
  `src/platform/random.zig`, with root aliases `DnsType`/`DnsTypeWith`,
  `RandomType`/`RandomTypeWith`, `LinuxDns`/`KqueueDns`/`WindowsDns`, and
  `LinuxRandom`/`KqueueRandom`/`WindowsRandom`; getaddrinfo/getnameinfo and
  entropy fill run on the caller-supplied bounded executor with caller storage,
  deterministic seams, typed capacity and raw OS errors, queued/active cancel
  semantics, shutdown drain, POSIX libc/Windows wide Winsock lookup, Linux
  `getrandom`/BSD `getentropy`/Windows `BCryptGenRandom` entropy, libc and
  `ws2_32`/`bcrypt` linkage, and Linux native kernel termios controls under
  libc linkage,
- M12 process and signal watchers: `src/process/{process,handle,driver,delivery,signal}.zig`,
  loop drivers `src/loop/{process_driver,signal_driver}*.zig`, platform
  facades/backends `src/platform/{process,signal}*.zig` and
  `src/platform/kqueue/signal.zig`; `ProcessType`/`ProcessTypeWith` and
  `SignalType`/`SignalTypeWith`, caller-owned `Process` and `Signal` handles,
  the root `Process*`/`Signal*` aliases and `LinuxProcess`/`KqueueProcess`/
  `WindowsProcess`, `LinuxSignal`/`KqueueSignal`/`WindowsSignal` aliases, and
  the ownership, mask, callback, and platform rules summarized under Process
  and signal API below,
- M13 SIMD/layout/metrics and benchmarks: `src/core/{simd,layout}.zig`,
  `src/stream/{simd,stream_dispatch}.zig`, `src/network/udp/simd.zig`,
  `src/loop/{metrics,lifecycle}.zig`, `src/platform/io_uring/ops.zig`,
  `src/platform/linux/stream_ops.zig`, and `bench/{main,harness,simd_bench,parity}.zig`;
  scalar-oracle gated vector kernels with explicit tails and no assembly,
  comptime ABI layout proofs, zero-allocation loop/backend/timer counters, O(1)
  active/closing per-kind handle counts, loop-thread completion posting without
  redundant wake syscalls, Linux userspace CQ reap accounting, and `zig build bench`
  (options `-Dbench-section=all|simd|backends|parity`,
  `-Dbench-workload=<name>`, `-Dbench-backend=auto|force_epoll|force_io_uring`),
  with every measurement record validated through
  `tests/perf-test/validator.zig`; `-Dbench-optimize=safe|fast` defaults to
  `safe` and `bench-install` installs bench artifacts without changing package
  metadata, while `scripts/bench_compare/` runs the pinned competitor
  comparison in ReleaseFast (libxev, libuv, zio, and zix) and regenerates
  `bench/README.md` and `bench/charts/*.svg`,
- M14 hardening: merged PR #72/#73/#74/#75 add
  `tests/stress-test/cancellation_close_stress_test.zig` (including three
  fixture setup regression tests),
  `tests/contract-test/platform_parity_test.zig`,
  `tests/support/tcp_session.zig`,
  `tests/perf-test/{validator,validator_cases,perf_gate_helpers}.zig`,
  `.github/workflows/bench.yml`, and aligned embedded `handle.Handle` fields with
  offset-0 parent recovery; merged PR #76 adds developer-only Python
  3 standard-library scripts `scripts/verify_release.py`,
  `scripts/bench_authorize.py`, and `scripts/bench_report.py` with unittest
  tests under `scripts/`, package metadata installation, and
  `zig build package`/development-only `zig build verify-release`. Scripts and
  tests are excluded from `build.zig.zon` package paths; library builds and
  `zig build test` need no Python. PR #76 passed all 31 hosted checks. Original
  PR #74 live `/bench` runs and artifact results are historical in TESTING.md;
  refactored `/bench` run `53107901809` on PR #78 head
  `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
  `comment`, and its artifact carries 12 backend and 6 parity records with zero
  failures (workflow evidence only, not a parity pass). Zig style scanning
  covers `build.zig`, `bench/`, `src/`, and `tests/`. Version `0.1.0` is
  unreleased and release parity is not claimed,
- merged PR #77 adds bounded sparse loop scans and pending stream/completion
  liveness tracking in `src/loop/stream_driver/liveness.zig` and
  `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
  with layout entries in `tests/check-test/layout_test.zig`,
- merged PR #82-#89 add `src/platform/wake_gate.zig` (`WakeGate`/`WakeMetrics`/
  `WakeHint` cache-line-isolated records), kqueue and IOCP wake parity helpers
  in `src/platform/kqueue/{events,wake}.zig` and
  `src/platform/windows/{readiness,wake}.zig`, Linux `io_uring`
  `IORING_OP_READ` wake drain with `POLL_ADD` init-probe fallback, ReleaseFast
  comparison build options `-Dbench-optimize=safe|fast` and `bench-install`,
  `scripts/bench_compare/*` with pinned competitor harnesses, and
  `bench/README.md` plus `bench/charts/*.svg`; historical live run
  `53169994833` passed both jobs and PR #89 merged refreshed charts at
  `d84a213`, final run `53260651276` at `07c173b` passed both jobs and PR #97
  (`a6145b9`, `[skip ci]`) merged the refreshed charts after `report.py --check`
  on the downloaded artifact (workflow evidence only, not a parity pass),
- merged PR #92-#96 add `bench/memory_profile.zig`,
  `bench/io_uring_{optional_bench,optional_support,profile}.zig`,
  `bench/diagnostics/*.zig`, epoll persistent tests, io_uring optional/state
  tests, and Priority 1 diagnostics and tests; each recorded 31 checks passed
  and 2 skipped on its final head,
- deterministic tests under `tests/` (`tests/check-test/`, `tests/error-test/`,
  `tests/handle-test/`, `tests/request-test/`, `tests/completion-test/`,
  `tests/timer-test/`, `tests/loop-test/`, `tests/observers-test/`,
  `tests/async-test/`, `tests/stream-test/`, `tests/work-test/`,
  `tests/executor-test/`, `tests/concurrency-test/`, `tests/platform-test/`,
  `tests/tcp-test/`, `tests/udp-test/`, `tests/pipe-test/`, `tests/tty-test/`,
  `tests/fs-test/`, `tests/dns-test/`, `tests/random-test/`,
  `tests/process-test/`, `tests/signal-test/`, `tests/simd-test/`,
  `tests/perf-test/`, `tests/contract-test/`, and `tests/stress-test/`) with
  `tests/main.zig`,
  wake-gate coverage in
  `tests/platform-test/{wake_gate,epoll_wake_gate,io_uring_wake_gate,kqueue_wake_gate,iocp_wake_gate}_test.zig`
  and `tests/perf-test/perf_validator_gate_test.zig`,
  `tests/support.zig`, `counting_allocator.zig`, `fake_backends.zig`,
  `DeferredIo`/`GatedIo`, `FakeObserverBackend`, `BlockingWakeBackend`,
  `FakeStreamTransportState`, `FakeStreamBackend`, `FakeProcessBackend`,
  `FakeProcessSeam`, `FakeProcessState`, `FakeSignalBackend`, `stream_stubs.zig`
  (`support.UnsupportedStreamBackend`), `fs_tree_fixture.zig`,
  `fs_tree_seams.zig`, `process_backend.zig`, `fake_signal_backend.zig`,
  `tcp_session.zig`, and
  `socket_pair.zig` fixtures under
  `tests/support/`, plus M10 case helpers `tests/fs-test/{copy_fixture,direct_cases,live_cases,fs_event_live_cases}.zig`
  and platform watcher cases
  `tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases,fs_event_windows_protocol_cases}.zig`,
  including live kqueue and IOCP suites, explicit
  operation cancellation with distinct target and cancel callbacks, retained
  ready-event batches with atomic completion reservation, transactional kqueue
  updates, explicit IOCP binding validation, live executor poller-wake tests, M5
  deterministic and Linux live observer/async tests, kqueue live poll readiness,
  Windows IOCP poll `NotSupported` coverage, gated async wake tests by target,
  and deterministic stream core and TCP coverage of bounded queues, partial
  progress, shutdown, cancellation, close drain, adoption, reentrant callbacks,
  per-kind ring capability gaps, pre-acceptance fallback without replay, token
  isolation, readiness teardown rollback, accepted-socket SIGPIPE suppression,
  Windows pre-bind validation, and pipe/Unix-socket/TTY lifecycle, adoption,
  QueueFull, EOF, half-close, partial-write readiness resumption, shutdown
  ordering, active-write close drain, Linux pending-SIGPIPE/mask restoration,
  pipe-only backend rejection, SIGPIPE-safe raw errors, hermetic POSIX PTY
  controls, split window capabilities, Windows named-pipe broken writes, active
  cancellation, close drain, and synchronous rejection. M11 tests in
  `tests/dns-test/{dns_test,dns_platform_test,dns_lifecycle_test}.zig`,
  `tests/random-test/random_test.zig`, and
  `tests/check-test/m11_surface_test.zig` cover deterministic resolver and
  entropy seams, gated loop-thread completions, native numeric/loopback DNS
  round trips, EAI/WSA typed mapping with raw codes, native conversion capacity
  and entry copying, borrowed buffer lifetime, queued and active cancel,
  backpressure retry, admission rollback, shutdown drain, and root/platform
  exports with `EntropyUnavailable`. M12 tests in
  `tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
  `process_race_test.zig`, `process_live_test.zig`,
  `process_live_platform_test.zig`, `process_signal_live_test.zig`,
  `process_kqueue_test.zig`, and `process_fixture.zig`,
  `tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
  and `tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig` cover
  deterministic seams, child ownership/adoption, bounded cleanup and retained
  PID/HANDLE recovery, cancellation/close drain, platform lifecycle cases, Linux
  masks, shared ownership and fallback slices, kqueue filters/guard, Windows
  console registry behavior, and token isolation; combined-tree verification at
  `2e9b0b1` remains historical in TESTING.md. M13 tests in
  `tests/simd-test/{differential_test,simd_cases}.zig`, `tests/perf-test/`,
  `tests/loop-test/kind_count_test.zig`, and
  `tests/check-test/{m13_surface,m13_perf_surface}_test.zig` cover fixed-seed
  scalar/vector differential cases, layout/counter surfaces, O(1) kind counts,
  perf gate invariants, and Linux forced epoll-vs-io_uring workloads; M13
  verification at `2f7ff24` is recorded in TESTING.md.

M0-M13 are implemented and verified, and the M14 hardening tree is merged
(PR #72/#73/#74/#75/#76/#77); PR #76 passed all 31 hosted checks.
Merged PR #82-#96 add WakeGate/kqueue/IOCP parity, the ReleaseFast comparison
runner, benchmark RSS capacity profile, pinned zix harness, Linux epoll
persistent stream registration, Linux io_uring slot/cancel polish with
optional-feature benchmarks, and Priority 1 wake-path diagnostics and scan fast
paths; each PR #92-#96 recorded 31 checks passed and 2 skipped on its final
head, and PR #97 (`a6145b9`, `[skip ci]`) merged the refreshed hosted charts
after run `53260651276` at `07c173b` passed both jobs and `report.py --check`
verified the downloaded artifact. Per-run counts, merged PR results, historical
`/bench` runs, and guard notes are
in [TESTING.md](TESTING.md#local-verification-evidence); measured results and
open external parity gaps are in [PERFORMANCE.md](PERFORMANCE.md).
The policy-gated M15 C facade, M16 experiments/adapters, and M17 downstream
migration remain deferred or planned, and examples are still planned; `0.1.0`
is unreleased. Remaining planned source paths and extensions are grouped under
`src/c_api/`, with M16 loop adapters and experiments under `src/loop/` and
examples; no stub files exist yet. GitHub Actions workflows are configured for
formatting, pre-commit, and Python release tests, native build/check/test plus
`verify-release` on hosted Linux, macOS, and Windows runners (`ubuntu-latest`,
`ubuntu-24.04-arm`, `macos-15-intel`, `macos-15`, and `windows-latest`), locked
Nix checks, FreeBSD 15.1 x86_64 tests in an isolated VM, compile-only cross
build/check on 21 targets including `arm-linux-musleabihf`, the main-only
trusted-checkout manual/`/bench` benchmark workflow with Python authorization
and report scripts, 7-day artifact retention, and a validated artifact link
comment, and the split-permission `.github/workflows/bench-compare.yml`
ReleaseFast head-to-head comparison and chart-refresh workflow whose historical
run `53169994833` passed both jobs before PR #89 merged the refreshed files at
`d84a213`; final run `53260651276` at `07c173b` passed both jobs before PR #97
(`a6145b9`, `[skip ci]`) merged the refreshed files, with `report.py --check`
passing on the downloaded artifact (workflow evidence only, not a parity pass).
Original PR #74 live
`/bench` runs remain historical; refactored
`/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment` with 12 backend and 6 parity artifact records and zero failures
(workflow evidence only, not a parity pass). Runtime test suites exist for
Linux, Windows IOCP, and kqueue; NetBSD, OpenBSD, and `arm-linux-musleabihf`
remain compile-only, and DragonFly is not compile-checked because its libc is
unavailable in the verified toolchain. See [CONTRIBUTING.md](CONTRIBUTING.md)
for check, package, release, and benchmark-workflow commands.

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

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
  assembly in the baseline. M13 measured results and open external parity gaps
  are recorded in [PERFORMANCE.md](PERFORMANCE.md#m13-measured-results-main-2f7ff24).

## API Surface

tempus targets broad, lean libuv coverage: the common asynchronous I/O
categories are covered, while C compatibility helpers and redundant utilities
are omitted.

| Area | Target surface |
| --- | --- |
| Loop | init and close, run, run_now, stop, cached monotonic time, loop alive state, handle walk, ref and unref |
| Handles | timer, idle, prepare, check, poll, async, signal, process, fs_event, fs_poll |
| Streams | TCP/UDP, pipes/Unix sockets, Windows named pipes, TTY streams and controls |
| Filesystem | open, close, read, write, stat, access, chmod, chown, utime, link, mkdir, rename, unlink |
| Descriptor and event handles | fs_poll, fs_event |
| Paths and copy | readlink, realpath, walk, copyfile, sendfile |
| DNS and work | getaddrinfo, getnameinfo, random, generic work requests |
| Lifecycle | cancellation, handle close callbacks, typed errors with preserved OS codes |

The loop, lifecycle, timer, completion, observer, async, generic stream core,
TCP, UDP, pipe/TTY, filesystem baseline and tree/transfer slice, `fs_poll`
descriptor readiness, native `fs_event`, M11 DNS and OS entropy, M12 process and
signal watcher modules, M13 SIMD/layout/metrics and benchmark modules, and the
M14 stress/parity fixtures, measurement validator, Python release/benchmark
scripts and unittest tests, and package verification tooling exist today;
verification evidence, merged PR results, and historical `/bench` runs are in
TESTING.md, with measured results and open parity gaps in PERFORMANCE.md. PR
#75 and PR #76 are merged; `0.1.0` is unreleased
and M17 downstream parity remains deferred.
Filesystem requests select one
pre-submit plan: direct Linux io_uring reads/writes where ring read/write is
selected, otherwise bounded caller-supplied executor work for read/write,
baseline open/close/stat/access/chmod/chown/utime/link/mkdir/rename/unlink, and
readlink/realpath/walk/copyfile. `readlink`, `realpath`, `walk`, and `copyfile`
always select the bounded worker plan before submission. `sendfile` selects
sequenced positional direct `io_uring` alternating read/write chunks when ring
read/write is supported and otherwise selects the bounded worker plan before
submission; one plan is preselected with no replay or post-submit backend
switch. Worker `copyfile`/`sendfile` supports cooperative cancellation and
coherent monotonic 64-bit `Progress` via tagged 32-bit slots safe on 32-bit
targets such as `x86-linux-musl`. Paths, buffers, and output storage
are validated before submission and borrowed until loop-thread callbacks; raw OS
errors and `BufferTooSmall` are preserved, copyfile rejects non-regular sources
and bounds by initial source size, overwrite rejects destination aliases before
truncating, sendfile uses positional offsets without changing descriptor
cursors, walk does not descend symlinks and resolves unknown dirent kinds via
stat, mode inputs accept only POSIX permission bits through 0o7777, and Windows
access probes read/write/execute ACL rights via CreateFileW (`FILE_READ_DATA`,
`FILE_WRITE_DATA`, `FILE_EXECUTE`), with no flags checking existence and chown
returning `NotSupported` before admission. `FsPoll` watches a caller-borrowed
pollable descriptor, reuses the M5 poll registry/driver with the `.fs_poll`
handle kind, supports interest update and stop, ignores stale tokens, and drains
one-shot cancellation before close callbacks; it does not poll paths or own the
descriptor. Windows IOCP rejects `fs_poll_start` with `NotSupported`. The M11 DNS and OS
entropy modules add `DnsType`/`DnsTypeWith`, `RandomType`/`RandomTypeWith`,
caller-owned `DnsRequest` and `RandomRequest` storage, bounded executor
admission, deterministic seams, and `EntropyUnavailable`; M9-M11 verification
at commit `9681053` and M12 verification at commit `2e9b0b1` cover Linux,
Windows, macOS Intel, and FreeBSD amd64 as recorded in [TESTING.md](TESTING.md).
See below for observer, poll, async, DNS, entropy, and stream usage rules.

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

M5 adds idle, prepare, check, and poll handles with bounded rotating snapshots,
generation-tagged poll registrations, bounded rearm retry/rollback, and close
drain. Async handles provide thread-safe typed send with coalesced wake and
deferred loop-thread delivery; close waits for in-flight senders. The M6 generic
stream core adds one active read, bounded FIFO write backpressure, shutdown
ordering, cancellation, and asynchronous close drain over comptime transport
hooks; TCP drives it with direct Linux SQEs, epoll/kqueue readiness fallback,
and Windows overlapped AcceptEx/ConnectEx. M7 UDP reuses the loop socket driver
with distinct sendmsg/recvmsg kinds, request-owned datagram metadata, one active
receive per socket state, independent Linux SENDMSG/RECVMSG probes, Linux input
`MSG_TRUNC` original-length reporting with copied-length truncation elsewhere,
and Windows overlapped WSARecvFrom/WSASendTo with synchronous or deferred
`WSAEMSGSIZE`. Synchronous UDP setup, bind, and local-endpoint failures keep
typed signatures and expose the captured raw OS failure on the socket before
cleanup, with no raw failure for validation. M8 pipes and TTY reuse the same
stream core for connected/adopted Unix sockets, anonymous pipes, Windows
overlapped named pipes, and POSIX terminal streams; descriptor readiness uses
one-shot poll rearm without replay, SIGPIPE is protected per thread or per
descriptor without global signal changes, with Linux preserving pre-existing
pending SIGPIPE and checking mask restoration, and TTY/console controls are
capability-gated with split query/resize flags and explicit
`NotSupported` where unavailable.
Observer and timer callbacks may repeat, while accepted-request and close
callbacks run exactly once.

### Observer, poll, and async API

- Idle, prepare, and check: initialize with `init_in_place` (or
  `init_in_place_with_release`), register with `loop.register_handle(&w.handle, false)`,
  then call `loop.idle_start`/`idle_stop`, `prepare_start`/`prepare_stop`, or
  `check_start`/`check_stop` from the loop thread. Callbacks run in their named
  phase and may repeat on later turns within configured phase budgets.
- Poll: initialize `Poll` the same way and call
  `loop.poll_start(&poll, fd, .{ .readable = true })`; call `poll_start` again with
  the same descriptor to update interest, or `poll_stop` to disarm. A different
  descriptor returns `error.Busy`. The callback runs
  in the poll phase with `poll.last_event` holding that delivery's interest,
  flags, and typed result, then automatically rearms. Registrations exist only
  while started and reject stale generation tokens; `QueueFull`/`Busy` rearm
  retries are bounded and exhaustion rolls back to a recoverable handle state
  without corrupting the registration.
  Descriptor poll is supported on Linux epoll (persistent), Linux io_uring
  (one-shot rearm), and kqueue BSD/macOS (persistent); Windows IOCP returns
  `error.NotSupported` from `poll_start`.
- Async: `loop.async_init(&a, callback, close_callback, userdata)` initializes,
  registers, and starts a handle; `async_start`/`async_stop` control a registered
  handle. Any producer thread may call `a.send()` or `loop.async_send` while the
  handle is active. `send` returns `error.Closing` when closing or closed,
  `error.Busy` when idle/stopping or without a wake hook, and `error.QueueFull`
  when sender capacity is saturated; `QueueFull` is backpressure and may be
  retried while active. Successful sends coalesce pending wake and never invoke
  the callback inline. The callback runs once per coalesced turn on the loop
  thread in the completion phase and may send again for a later turn. `async_stop`
  returns `error.Busy` while senders are in flight. Close rejects new sends, waits
  for all in-flight senders to drain (waking a blocked loop for the final
  decrement), then runs the close callback once. Producers must keep the `Async`
  handle and loop storage alive until in-flight sends return, must not send after
  close begins or after the close callback, and may release handle memory only
  after that callback.
- All callbacks run on the loop thread. Accepted-request and close callbacks run
  exactly once; observer, poll, and timer callbacks may repeat within budgets.
- `FsPoll`: initialize like `Poll` and call
  `loop.fs_poll_start(&fs_poll, fd, .{ .readable = true })`; `fs_poll_update`
  changes interest on an active watch and `fs_poll_stop` disarms it. The fd is
  borrowed and remains caller-owned. `last_event` exposes interest, flags, and
  the typed result; stale tokens and late events are ignored, and one-shot
  close drain waits for backend cancellation before the close callback. Windows
  IOCP returns `error.NotSupported` from `fs_poll_start`.
- Poll and `FsPoll` share one per-loop descriptor registry: a duplicate active
  descriptor across either handle kind returns `error.AlreadyExists` before
  backend registration side effects, and stopping or closing the owner releases
  the descriptor for reuse. Interest updates are transactional: failed rearm
  preserves the previous interest, and a one-shot update that canceled its old
  token publishes a fresh generation and restores or retries only the previous
  interest so stale events cannot deliver and close drain cannot leak. This is
  descriptor readiness only; path polling is not part of the API.

```zig
// On the loop thread:
var poll: tempus.Poll = undefined;
poll.init_in_place(PollCtx.on_poll, PollCtx.on_close, ctx);
try loop.register_handle(&poll.handle, false);
try loop.poll_start(&poll, fd, .{ .readable = true });

var a: tempus.Async = undefined;
try loop.async_init(&a, AsyncCtx.on_async, AsyncCtx.on_close, ctx);
try a.send(); // callable from any producer thread while active
```

### Stream core API

`src/stream/stream.zig` exposes `StreamType(Loop, Transport)` with comptime
transport hooks used by the TCP driver; request types live in
`src/stream/requests.zig` and race-aware admission in
`src/stream/admission.zig`. Callers own the stream handle,
read/write/shutdown requests, and buffers; `write_queue_max` is an explicit bound
and a full write queue returns `error.QueueFull` without dropping queued data. A
stream accepts one active read. Partial writes keep the FIFO head active,
resubmit only the unsent suffix, reject zero progress without spinning, and run
one deferred callback with cumulative progress or a terminal failure while
`WriteRequest.progress()` retains the accepted prefix amount. Shutdown waits for
every accepted write suffix to settle. Completion callbacks run on the
loop thread through the normal completion path and report explicit partial
progress or typed failures with raw OS codes; end-of-stream is distinct from
transport errors. When a completion queue is full, the loop retains accepted
stream completions and drains them without replaying transport starts. Queued
cancellations complete as `Canceled` while active
cancellation reports `Busy` or is delegated to the transport, and close cancels
queued work, drains active work asynchronously, closes the transport once, and
then runs the close callback. Stream cancellations synthesized without a backend
OS completion report `Canceled` with `OsDomain.none` and value 0; backend
cancellations and explicit `loop.cancel_operation` calls preserve raw OS codes
such as `ECANCELED` or 995. `src/network/tcp/tcp.zig` exposes `StreamType(Loop)`
and `ListenerType(Loop)` with bounded accept queues, adoption, typed errors with
raw OS codes, and caller-owned accept/connect requests. TCP listen/accept,
connect, read/write/shutdown, and close drain are implemented in
`src/network/tcp/*.zig` over `src/loop/stream_driver.zig` and
`src/loop/stream_driver/types.zig`. Observer, operation, and stream tokens use
disjoint bits with isolated generations and a stream wait
flag, so stale or forged tokens route nowhere. Accepted stream cancellation
stops suffix resubmission; late partial write progress settles once as
`Canceled` while `WriteRequest.progress()` retains the accepted prefix.
Accepted POSIX sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where
available; sends use `MSG_NOSIGNAL` where available and setup failures preserve
raw errno. `tests/stream-test/` uses deterministic fixtures, with
`cancel_race_test.zig` also adopting a real socket for its direct partial-cancel
case and asserting synthetic cancellation carries no raw OS code;
`tests/tcp-test/{tcp,tcp_refusal,stream_capability,stream_fallback,stream_teardown,token_routing}_test.zig`
prove bounded ephemeral loopback lifecycle, capability/fallback without replay,
token isolation, teardown rollback, synthetic and backend cancel codes,
cancellation, close drain, and reentrant callbacks;
`tests/platform-test/{socket,iocp_stream}_test.zig` cover adopted-socket
configuration and SIGPIPE/raw-errno safety plus Windows pre-bind
validation/cancel drain.
Current TCP limits are IPv4 endpoints only, fixed queue/slot bounds returning
`QueueFull`, no live backend switch or replay, no Windows readiness stream
fallback (`NotSupported`), `NotSupported` for 32-bit kqueue generation user
data, and opt-in multishot/registered buffers disabled by default; optional
multishot/registered paths remain backend-level without `stream_driver`/TCP/UDP
adapter wiring, and registered fixed I/O covers `READ_FIXED`/`WRITE_FIXED` pipe
operations only. Windows IOCP
TCP suites run on native Windows x86_64; kqueue TCP suites run only on native
kqueue targets. `src/stream/pipe.zig` exposes `StreamType(Loop)` for
connected/adopted Unix sockets, anonymous pipes, and Windows overlapped named
pipes; callers adopt a `PipeHandle` from `create_pipe`, `create_unix_pair`, or
`Handle.from_raw`, then use the same read/write/shutdown/cancel/close lifecycle.
Unix sockets support half-close shutdown; anonymous pipe ends reject shutdown
explicitly; POSIX descriptors use one-shot epoll/kqueue/io_uring poll readiness
with EAGAIN rearm and no direct pipe SQE or replay; Windows named pipes use
BoundHandle/IOCP slots and reject synchronous or anonymous handles.
`src/stream/tty.zig` exposes `StreamType(Loop)` for real POSIX terminal streams
with termios/window-size controls, split query/resize capability flags, and
non-terminal `NotSupported` paths, plus Windows console capability/control
queries whose async stream reads/writes and resize return `NotSupported`.
Tests in `tests/pipe-test/{pipe,readiness,sigpipe}_test.zig`,
`tests/tty-test/tty_test.zig`, and
`tests/platform-test/{iocp_pipe,iocp_binding}_test.zig` cover outcome, adoption,
partial-write resumption, shutdown ordering, active-write close drain, Linux
pending-SIGPIPE/mask restoration, pipe-only hook rejection, cancellation,
close-drain, SIGPIPE-safe raw errors, hermetic POSIX PTY behavior, hermetic
Windows console mapping, and unavailable-platform paths.

Operations register only while a request is pending and use the fixed backend
selected once at loop init. On Linux, init probes io_uring setup and ring core
opcodes (poll_add, timeout, async_cancel, read/write) and falls back to
epoll/eventfd only when setup is unavailable/blocked or ring core is missing;
resource and unexpected errors propagate, and tests may force either backend
with no live switch or replay. Ring core and per-kind socket capabilities
(accept, connect, send/recv, sendmsg/recvmsg) are separate: a selected ring
missing a kind keeps running and TCP and UDP select readiness fallback before
acceptance with no replay or staged SQE. Supported socket kinds and file
reads/writes submit directly via
io_uring; other descriptors use poll readiness, and unsupported file operations
route to bounded `std.Io` before submission. DNS lookup, OS entropy, and generic
user work use bounded concurrency on the caller-supplied `std.Io` executor (prefer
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
runs once, and both settle before handle release and close. A canceled
`loop.cancel_operation` target reports `Canceled` with the backend's raw OS
code, while stream cancellations synthesized by Tempus without a backend
completion report no OS code (`OsDomain.none`, value 0); a target whose
readiness the backend can observe or flush before withdrawal keeps its real
result and the cancel callback reports `Busy`. Kqueue flushes ready target events before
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

### DNS, OS entropy, and Linux termios

- `src/network/dns.zig` exposes `DnsType(Loop)` and deterministic
  `DnsTypeWith(Loop, Backend)`. `init_in_place(loop, executor)` binds
  caller-owned loop and matching executor storage without allocation, returning
  `InvalidArgument` for a mismatched executor loop. `DnsRequest.init_in_place`
  embeds a handle-less `Work` at offset 0; one active submission per request,
  reusable only after its callback. `getaddrinfo` takes borrowed host/service
  names, `AddrinfoOptions`, and caller address capacity;
  `getnameinfo` takes an `Address`, borrowed host/service output buffers, and
  `NameinfoOptions`. Options cover family (`unspecified`/`ipv4`/`ipv6`), socket
  type (`unspecified`/`stream`/`dgram`), protocol
  (`unspecified`/`tcp`/`udp`), addrinfo numeric host/service and passive lookup,
  and nameinfo numeric host/service, no-FQDN, name-required, and dgram flags.
  `Address` stores family, socket type, protocol, host-order port, flowinfo,
  scope id, and a 16-byte address with IPv4/IPv6 constructors and byte accessors.
- DNS validation runs synchronously before acceptance: host is nonempty and at
  most 255 bytes, service at most 64 bytes, neither contains an interior NUL or
  invalid UTF-8, addresses capacity is nonempty, and nameinfo inputs are an
  IPv4/IPv6 address with nonempty host/service buffers no larger than
  `maxInt(u32)`. Native addrinfo storage is copied into caller capacity and
  freed on the worker before the completion callback; no OS storage reaches the
  callback. Success reports `progress.amount == 0` with `address_count()` or
  `host_len()`/`service_len()`; nameinfo lengths exclude a trailing NUL. Both
  POSIX and Windows resolve nameinfo into bounded worker scratch
  (`NI_MAXHOST`/`NI_MAXSERV` or wide equivalents), then enforce caller capacity
  after the successful OS lookup and copy the text plus its trailing NUL, so
  both output buffers must include space for the NUL (`length + 1` bytes).
  Insufficient capacity returns `BufferTooSmall` (local copy overflow, including
  short nameinfo caller buffers, carries no OS code; OS overflow preserves the
  raw EAI/WSA code, and genuine `EAI_MEMORY` remains `OutOfMemory`). POSIX maps `EAI_NONAME`/`EAI_NODATA` to `NotFound`,
  `EAI_AGAIN` to `WouldBlock`, `EAI_MEMORY` to `OutOfMemory`, `EAI_OVERFLOW`
  to `BufferTooSmall`, `EAI_SERVICE`/`EAI_FAMILY`/`EAI_ADDRFAMILY`/
  `EAI_SOCKTYPE`/`EAI_PROTOCOL` to `NotSupported`, and
  `EAI_BADFLAGS`/`EAI_BADHINTS` to `InvalidArgument`; `EAI_SYSTEM` maps through
  the errno captured immediately after the failing call (or `Os` with raw errno,
  including 0, when no captured errno is usable), and other codes map to `Os`,
  preserving the raw signed EAI bit pattern as POSIX raw bits. Windows maps
  host-not-found/no-recovery/no-data to `NotFound`, try-again to `WouldBlock`,
  timed-out to `Timeout`, WSAEFAULT to `BufferTooSmall`, WSAEINVAL to
  `InvalidArgument`, unsupported family/type/protocol to `NotSupported`,
  `ERROR_NOT_ENOUGH_MEMORY` (8) and `WSAENOBUFS` (10055) to `OutOfMemory`, and
  other codes to `Os`, preserving the raw unsigned WSA code. POSIX uses libc
  `getaddrinfo`/`getnameinfo` with bounded native scratch; Windows uses wide
  `GetAddrInfoW`/`GetNameInfoW` with UTF-8/UTF-16 conversion and per-lookup
  WSAStartup/WSACleanup balance.
  Native conversion supports IPv4/IPv6 entries only and skips other families.
- DNS and entropy work runs only on the caller-supplied bounded executor
  (typically `std.Io.Threaded`); the loop thread never blocks. Executor
  saturation returns `ConcurrencyUnavailable` before acceptance with the request
  still idle, no callback, and unchanged loop pending accounting; retry after a
  slot frees. Callbacks run once on the loop thread in the completions phase and
  never inline. `cancel` accepts queued work as `Canceled` with `OsDomain.none`
  value 0 and does not run the worker; active blocking work returns `Busy` and
  completes normally. Executor `shutdown` cancels undelivered accepted work and
  drains slots; pending DNS/random requests then settle once as `Canceled` on a
  later loop turn before `loop.deinit` and `executor.deinit`. `is_canceled()`
  reflects accepted queued cancel or terminal `Canceled`; `bytes_filled()`
  returns progress on success and 0 on failure. Tempus performs no per-request
  allocation (the supplied executor may allocate internally).
- `src/random/random.zig` exposes `RandomType(Loop)` and deterministic
  `RandomTypeWith(Loop, Backend)` with `RandomRequest.fill(request, buffer)` and
  `cancel`. The borrowed buffer stays live until the callback; success reports
  `progress.amount == buffer.len`, and zero-length fills complete as progress 0.
  `platform.random.fill` uses Linux `getrandom` with bounded `EINTR` retries,
  BSD/macOS libc `getentropy` in 256-byte chunks, and Windows `BCryptGenRandom`
  with the system-preferred RNG; `fill_chunked` accumulates partial progress and
  treats zero progress or overshoot as `EntropyUnavailable` with no OS code.
  Native failures map to `EntropyUnavailable` with the raw OS code/domain
  preserved (POSIX errno or Windows NTSTATUS); unsupported targets return
  `NotSupported`. A mid-buffer failure returns failure rather than partial
  success. There is no userspace DRBG, buffering, or other RNG surface.
- Limitations: DNS uses only the OS resolver through libc/Winsock (no
  application DNS protocol, c-ares is reference only), exposes no canonname,
  resolver configuration, DNS record API, or IDNA/punycode handling, supports
  IPv4/IPv6 addresses only, and cannot cancel an active blocking lookup.
  Tests use numeric/loopback lookups and deterministic resolver/entropy seams
  with no external DNS traffic or locale dependence. On Linux, TTY termios
  query/set uses the native kernel ioctl layout (`std.os.linux.tcgetattr`/
  `tcsetattr`) with bounded `EINTR` retries instead of libc userspace termios,
  because linking libc for DNS/entropy can change that layout; `ENOTTY` maps to
  `NotSupported` and other failures to `Os`.

### Process and signal API

- `src/process/process.zig` exposes `ProcessType(Loop)` and deterministic
  `ProcessTypeWith(Loop, Seam)`. `init_in_place(loop, executor)` binds
  caller-owned loop and matching executor storage without allocation. A
  caller-owned `Process` handle is initialized with `init_in_place(callback,
  close_callback, userdata)`, registered on the loop, and started with
  `spawn(&process, Options{ .executable, .argv }, scratch)` or
  `adopt(&process, NativeId{ .pid, .handle }, scratch)`. Inputs and aligned
  scratch are borrowed until completion or close. Callbacks run once on the loop
  thread in the completions phase and expose `last_event.result`, `exit`, and
  `pid()`. `kill(&process, signal)` signals a watched child; `cancel` returns a
  `CancelOutcome`; `close` drains asynchronously. Spawned children are owned
  while active, but cancel/close cleanup is bounded and termination is not
  guaranteed: on exhaustion, `cleanup_record()` returns the retained
  `CleanupRecord{ .failure, .pid, .handle }` with preserved typed raw failure
  and native POSIX PID or Windows process `HANDLE`. Driver `retry_cleanup`
  nonblockingly retries termination/reap and returns `CleanupOutcome` as
  `.pending`, `.reaped` (record cleared, open handle reusable), or `.failure`
  (record retained); `take_cleanup` transfers the retained PID/HANDLE to the
  caller and clears Tempus ownership. Keep `Process` storage alive until the
  record is resolved or taken, including after a close callback with retained
  cleanup; while exhausted `spawn`/`adopt` reject `Busy` on an open handle
  (`Closing` while closing, and `InvalidArgument` once close completes and
  unregisters the handle). Root aliases
  `ProcessCleanup` and `ProcessCleanupOutcome` expose the record and outcome.
  Adopted children stay caller-owned (POSIX requires default `SIGCHLD` without
  `SA_NOCLDWAIT` for exclusive reaping; Windows duplicates a borrowed process
  `HANDLE` and closes only its duplicate; adopted cancel/close never kill or
  reap). Linux uses pidfd readiness with bounded executor wait fallback, kqueue
  uses one-shot `EVFILT_PROC` with raw-POSIX-`ESRCH` registration-miss
  classification, sleep-free `WNOHANG` recovery, and `worker_wait` handoff;
  termination failures are preserved into bounded cleanup without falsely
  setting `terminate_sent`; Windows uses bounded executor wait slices, and other
  POSIX targets use bounded waits.
  Limits include no stdio pipes, environment, working directory, process
  groups/sessions, detached mode, shell lookup, or public fork helper.
- `src/process/signal.zig` exposes `SignalType(Loop)` and
  `SignalTypeWith(Loop, Backend)`. A caller-owned `Signal` handle is initialized
  with `init_in_place`, registered on the loop, and armed with `start(watcher,
  kind)` or `start_with_options(watcher, kind, SignalOptions{ .scope, .plan })`;
  `stop` drains. Kinds cover POSIX signals and Windows console events; `scope`
  is `auto` (default), `thread`, or `process` (`auto` resolves to thread scope
  on Linux and process scope on kqueue and Windows; non-Linux explicit `thread`
  scope and executor plans are `NotSupported`), and `plan` is `auto`,
  `native`, or `executor`, with `capabilities()` and
  `executor_fallback_supported()` reporting per-target support. Callbacks run
  only on the loop thread in the completions phase, may repeat, deliver
  boundedly, and expose `SignalEvent{ .kind, .count, .result }`; stop and close
  drain before the close callback. Unsupported kinds and plans return
  `NotSupported`. Callers must quiesce signal senders across start and teardown.
  Linux allows one process-wide watcher per signal across native and executor
  plans (duplicates return `AlreadyExists`) and uses CLOEXEC signalfd over epoll
  or io_uring: thread scope owns only the watched loop-thread mask bit, restores
  only that bit, preserves unrelated bits including SIGPIPE, and drains
  watcher-generated pending signals on stop, close, rollback, and shutdown;
  process scope requires caller preblocking on every thread, never changes
  masks, and probes signalfd availability before selecting a bounded executor
  `sigtimedwait` fallback. kqueue uses persistent `EVFILT.SIGNAL` filters with a
  disposition guard; Windows uses a bounded process-global console registry that
  posts IOCP wakes without handler callbacks. Limits include no POSIX signal
  handler installation API, no arbitrary/real-time signal numbers, and no POSIX
  signal emulation on Windows. See
  [CODEBASE.md](CODEBASE.md#processes-and-signals) for complete contracts,
  limits, token markers, and error rules.

## Platform Targets

| Platform | Backend | Wake mechanism |
| --- | --- | --- |
| Linux | io_uring preferred; epoll fallback | ring-polled eventfd; eventfd for epoll |
| BSD and macOS | kqueue | EVFILT_USER |
| Windows | IOCP for overlapped operations | PostQueuedCompletionStatus |

Toolchain targets are x86_64, ARM (aarch64, with `arm-linux-musleabihf`
compile-only), and RISC-V (riscv64). Test suites exist for Linux io_uring/epoll,
Windows IOCP, and kqueue; kqueue runtime tests run only on native kqueue
targets. Verification evidence, merged PR and `/bench` results, historical baselines,
counts, and guard notes live in
[TESTING.md](TESTING.md#local-verification-evidence).
DragonFly is recognized by the kqueue selector but is not compile-checked
because its libc is unavailable in the verified toolchain. Kqueue uses
full-generation 64-bit user data and returns `NotSupported` on 32-bit pointer
targets instead of truncating generation tags. NetBSD, OpenBSD, and
`arm-linux-musleabihf` remain compile-only; no runtime claim is made for them.

M11 target support and linkage: DNS is native POSIX libc on POSIX targets and
wide Winsock on Windows, and returns `NotSupported` where neither backend is
selected. OS entropy is native on Linux (`getrandom` syscall), macOS/BSD
(`getentropy` libc), and Windows (`BCryptGenRandom`), returning `NotSupported`
on other targets. `build.zig` links libc on POSIX targets (Linux, macOS,
FreeBSD, NetBSD, OpenBSD, DragonFly, illumos, and Haiku) and links `ws2_32` and
`bcrypt` on Windows. Platform aliases exist for Linux, kqueue targets, and
Windows (`LinuxDns`/`KqueueDns`/`WindowsDns`,
`LinuxRandom`/`KqueueRandom`/`WindowsRandom`). M11 is implemented and verified
on Linux, Windows, macOS Intel, and FreeBSD amd64; verification evidence and
historical records live in [TESTING.md](TESTING.md#local-verification-evidence).

M12 target support: Linux uses pidfd readiness (epoll or io_uring poll) with
bounded executor wait and `pidfd_send_signal` fallback, and Linux signal
watchers use signalfd with the bounded executor `sigtimedwait` fallback only for
process scope; kqueue targets use one-shot `EVFILT_PROC` and persistent
`EVFILT.SIGNAL` filters (64-bit user data required), and signal scope defaults
to thread on Linux and process on kqueue and Windows with non-Linux explicit
thread scope and executor plans rejected; Windows uses
`CreateProcessW` with duplicated borrowed process `HANDLE` adoption, bounded
executor wait slices, and the bounded console control handler registry; other
POSIX targets use spawn plus bounded executor wait with no native signal
watcher. Platform aliases exist for Linux, kqueue targets, and Windows
(`LinuxProcess`/`KqueueProcess`/`WindowsProcess`,
`LinuxSignal`/`KqueueSignal`/`WindowsSignal`). M12 verification and historical
records live in TESTING.md.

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
and no source is vendored, copied, or linked from them or from libuv. DNS uses
the native OS resolver only, exposes options for family, socket type, protocol,
numeric, passive, no-FQDN, name-required, and dgram behavior, and omits
canonname, resolver configuration, DNS record APIs, and IDNA/punycode
conversion. Entropy fills caller buffers directly from native OS sources and
reports failures as `EntropyUnavailable` with raw OS codes preserved. M12
process and signal watchers add caller-owned `Process` and `Signal` handles:
spawned children are owned while active, cancel/close cleanup is bounded and
retains a `CleanupRecord` (native PID/HANDLE and failure) when exhausted for
`retry_cleanup` or `take_cleanup` recovery, adopted children stay caller-owned
(Windows duplicates the borrowed handle only), POSIX adoption requires
exclusive reaping preconditions, Linux signal masks own only the watched bit in
thread scope with caller-blocked process scope, and unsupported kinds/plans
return `NotSupported`. Only the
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
zig build check      # type-check library, tests, bench, and Linux diagnostics
zig build test --summary all  # Debug and ReleaseSafe suites
zig build bench      # ReleaseSafe SIMD/backend/external suite
zig build package    # static library and package metadata (0.1.0 unreleased)
zig build verify-release  # development-only semver/artifact check (Python 3)
git diff --check
direnv exec . pre-commit install   # install hooks from .pre-commit-config.yaml
pre-commit run --all-files         # run every hook on the tree
```

`zig build bench` supports `-Dbench-section=all|simd|backends|parity`,
`-Dbench-workload=<name>`, and `-Dbench-backend=auto|force_epoll|force_io_uring`.
Every benchmark measurement record is validated through
`tests/perf-test/validator.zig`. Cross-target checks use `zig build check
-Dtarget=<target>`; CI also runs `zig build -Dtarget=<target>` plus the check.
Linux, Windows IOCP, and BSD/macOS kqueue backends are implemented.

`zig build package` installs `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`
beside the static library; `build.zig.zon` package paths exclude `scripts`,
`flake.nix`, and `flake.lock`. The development-only `zig build verify-release`
step runs `python3 scripts/verify_release.py` (or `python` on Windows) and checks
semantic version alignment across `build.zig.zon`, `CHANGELOG.md`, and
`README.md` plus the installed library archive and metadata; version `0.1.0` is
unreleased and no tag or release has been created. To also check a candidate
tag, run `python3 scripts/verify_release.py --tag <tag>` after `zig build
package`; `v0.1.0` and `0.1.0` match the current version and a mismatch fails.
The build step does not forward a tag argument. Developer-only Python 3
standard-library scripts under `scripts/` (`verify_release.py`,
`bench_authorize.py`, `bench_report.py`) and their unittest tests are excluded
from fetch; run them with `python3 -m unittest discover -s scripts`. Building
the library and running `zig build test` do not require Python.

The manual/`/bench` workflow in `.github/workflows/bench.yml` sets
workflow-level `permissions: {}` and runs only on `main` with trusted checkout
at `github.sha`: an exact `/bench` comment on an open pull request from a user
with current `admin` or `write` permission, or a manual `workflow_dispatch`
with a `pr` input. `scripts/bench_authorize.py` validates the request and
permissions (`contents: read`, `pull-requests: read`); the benchmark job uses
`contents: read` only, pins the full head SHA, verifies the checkout, runs
read-only `zig build bench`, and uploads `bench-results-<pr>-<sha>` with 7-day
retention. `scripts/bench_report.py` validates the PR number, revision, and
artifact URL from the same run and posts a link comment from the comment job
(`contents: read`, `pull-requests: write`) rather than escaped benchmark output.
Original live `workflow_dispatch` and `/bench` runs from PR #74 remain
historical in [TESTING.md](TESTING.md#local-verification-evidence); refactored
`/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment`, posting artifact `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
with 12 backend and 6 parity records and zero failures (workflow evidence only,
not a parity pass).

Verification evidence, merged PR results, and historical `/bench` runs live in
[TESTING.md](TESTING.md#local-verification-evidence); kqueue runtime tests
run only on native kqueue targets.
DragonFly is not
compile-checked because its libc is unavailable in the verified toolchain.

The hooks check staged whitespace and conflict markers, the 600-line cap on non-documentation
text files, `zig fmt --check` for Zig files, and
`nix flake check --no-build --no-update-lock-file` for flake changes.
Documentation has no line-count limit. Keep Tempus-authored lines within 120 columns and omit emojis.
See [hook coverage](CONTRIBUTING.md#pre-commit-hooks) for file types. The configuration requires
pre-commit 4.7.0 or newer.

If not using Nix, install Zig 0.17.1 directly. See
[CONTRIBUTING.md](CONTRIBUTING.md) for the verified commands. Test-first rules
are in [TESTING.md](TESTING.md).

## Documentation

Start with the [milestone guide](TODO.md#milestone-guide) for current scope and the next planned work.
For a change to an existing component, find its [source path](CODEBASE.md#source-layout),
[owner](AGENT_DIRECTORY.md#roster) and [test workflow](TESTING.md#red-green-loop).

- [CODEBASE.md](CODEBASE.md): architecture, ownership, loop and executor flow,
  source layout, platform backends, and compatibility notes.
- [COUNTERPARTS.md](COUNTERPARTS.md): pinned libuv, libxev, lalinsky/zio,
  prothegee/zix, and c-ares/c-ares snapshots, source counterparts (implemented
  and planned), and behavioral differences.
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

## License

MIT. See [LICENSE](LICENSE).
