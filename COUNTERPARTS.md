# tempus Upstream Counterparts

This map shows where to read the original counterparts of tempus components
in libuv, libxev, lalinsky/zio, prothegee/zix, and c-ares/c-ares (DNS) so
structure and behavior can be compared without copying them. The request calls
the third reference `dusty/zio`; dusty is the HTTP stack built on zio and
benchmarks label that stack `dusty/zio`. The async I/O counterpart is canonical
`lalinsky/zio`. c-ares/c-ares is the DNS design and API reference only, just
like libuv, libxev, and zio. prothegee/zix is a pinned benchmark comparison
competitor only, not a tempus architecture source; its TCP/UDP servers are
measured externally and its absent public loop primitives are explicit skipped
rows.

Reference rule: paths below point into pinned snapshots. Tempus does not copy,
vendor, translate, or link reference source. libuv is the API semantics guide
only; libxev and zio are Zig-native design references; c-ares/c-ares is the DNS
API and behavior reference only, just like libuv, libxev, and zio. Adopted
behavior is original Zig that satisfies [CODEBASE.md](CODEBASE.md),
[CODING_CONVENTION.md](CODING_CONVENTION.md), and [PERFORMANCE.md](PERFORMANCE.md).

## Navigating the comparisons

1. Identify the [milestone](TODO.md#upstream-counterparts-by-milestone) and check the
   [pinned revisions](#reference-snapshots) before comparing behavior.
2. For a specific file, use the [source map](#source-layout-counterparts). For an unfamiliar library,
   start with the [entry points](#reading-entry-points).
3. Check the [behavioral differences](#behavioral-comparisons) against the
   [tempus contracts](CODEBASE.md#finding-a-contract) before proposing a change.

## Reference Snapshots

Paths are relative to each repository root at the pinned commit. Refresh pins
deliberately in a documentation change; they are never build dependencies.

| Reference | Repository | Pinned snapshot |
| --- | --- | --- |
| libuv | https://github.com/libuv/libuv | `3d2c5a560f3a20c56a88efdcac93be21fe740596` (v1.53.1, 2026-12-16) |
| libxev | https://github.com/mitchellh/libxev | `a8090ddf385af40c05c1d24c202646eaeed23ec8` (2026-12-13) |
| zio | https://github.com/lalinsky/zio | `732606d7bba70570f9482ea481b1d83f569937aa` (2026-12-18) |
| zix | https://github.com/prothegee/zix | `22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed` (2026-11-06) |
| c-ares | https://github.com/c-ares/c-ares | `bc91829cce983a35ec01f5dbc05465858a3df469` (v1.34.9, 2026-10-20) |

The libxev pin matches the farbenbuilds/libxev revision pinned by the
uWebZockets replacement baseline in [TODO.md](TODO.md). libuv documentation is
at https://docs.libuv.org/en/v1.x/ and the zio guide is at
https://lalinsky.github.io/zio/.

## Reading Entry Points

- libuv: `docs/src/design.rst` covers handles, requests, loop phases, and the
  thread pool; per-area docs live in `docs/src/`; public declarations are in
  `include/uv.h` and platform headers; Unix code is in `src/unix/`, Windows code
  in `src/win/`, shared helpers in `src/uv-common.c`, `src/timer.c`,
  `src/random.c`, `src/threadpool.c`, and `src/fs-common.c`; tests are
  `test/test-*.c` and benchmarks are `test/benchmark-*.c`.
- libxev: `README.md` and `website/pages/getting-started/concepts.mdx` explain
  the model; `src/main.zig` and `src/api.zig` select the static API; `src/loop.zig`
  defines `RunMode`, callbacks, and completion state; `src/backend.zig` and
  `src/backend/` hold compile-time and dynamic backends; `src/watcher/` wraps
  timer, async, process, file, stream, TCP, and UDP; `src/ThreadPool.zig`,
  `src/queue*.zig`, and `src/heap.zig` hold runtime pieces; tests are `test`
  blocks aggregated by `src/main.zig`, and benchmarks are in `src/bench/`.
- zio: `README.md` separates `zio.ev` (callback loop), `zio.coro`, and
  `zio.Runtime`; `src/ev/README.md` is the event-loop overview; `src/ev/root.zig`,
  `src/ev/loop.zig`, `src/ev/completion.zig`, `src/ev/backend.zig`, and
  `src/ev/backends/` are the event-loop references; `src/ev/thread_pool.zig`,
  `src/ev/blocking.zig`, and `src/ev/tests.zig` cover work and tests; `src/os/`,
  `src/net.zig`, `src/fs.zig`, `src/dns/`, `src/process.zig`, `src/signal.zig`,
  `src/random.zig`, `src/runtime.zig`, `src/task.zig`, `src/coro/`, and
  `src/io.zig` show the higher-level runtime and `std.Io` layer tempus does not
  recreate. Compare tempus with `zio.ev` first.
- zix: `README-en.md` and `docs/` describe the TCP/UDP server dispatch models
  and clients. The measured comparison surfaces are the servers and engines in
  `src/tcp/{server,config}.zig`, `src/tcp/dispatch/uring.zig`,
  `src/udp/{raw,config,datagram}.zig`, and `src/udp/dispatch/uring.zig`, with
  `examples/tcp_server.zig` and `examples/udp_server_raw.zig` showing usage.
  `src/tcp/client.zig` documents the 4-byte big-endian length-prefixed wire
  format, but the harness drives its own single-thread nonblocking client loop
  rather than 16 blocking client threads. `src/udp/client.zig` is not used
  because `Udp.Client(Packet)` requires a comptime-fixed packet size that cannot
  serve runtime `--payload-len` specs; UDP uses harness-owned nonblocking
  datagram sockets like zix's own raw runner. zix has no public loop, timer, async-wake,
  request cancellation, or handle close-drain API, so those comparison rows are
  explicitly skipped.
- c-ares: `include/ares.h`, `include/ares_dns.h`, and `include/ares_dns_record.h`
  define the resolver API and DNS record types; `src/lib/ares_getaddrinfo.c`,
  `src/lib/ares_getnameinfo.c`, `src/lib/ares_init.c`, `src/lib/ares_process.c`,
  `src/lib/ares_query.c`, `src/lib/ares_cancel.c`, `src/lib/ares_timeout.c`, and
  `src/lib/ares_sortaddrinfo.c` cover lookup, lifecycle, query processing,
  cancellation, timeouts, and sorting; `src/lib/event/` and `src/lib/record/`
  hold the event and record helpers.

## Source Layout Counterparts

Each entry names the matching upstream files for a path in
[CODEBASE.md](CODEBASE.md#source-layout) and states the deliberate tempus
position. M0-M8 paths exist, including the generic stream core, TCP, UDP, and
pipes/TTY: `src/stream/stream.zig`, request types in `src/stream/requests.zig`,
admission helpers in `src/stream/admission.zig`, `src/stream/pipe.zig`,
`src/stream/tty.zig`, loop socket driver `src/loop/stream_driver.zig`,
`src/loop/stream_driver/types.zig`, `src/loop/stream_driver/pipe.zig`,
`src/loop/stream_driver/attach.zig`, `src/loop/stream_driver/liveness.zig`,
`src/platform/pipe.zig`,
`src/platform/tty.zig`, `src/platform/windows/pipe.zig`,
`src/platform/windows/stream.zig`, `src/platform/datagram.zig`,
`src/network/tcp/*.zig`, and `src/network/udp/udp.zig` with
`src/network/udp/requests.zig`: the build graph and error surface, loop helpers
(`src/loop/loop.zig`, `src/loop/config.zig`, `src/loop/handles.zig`,
`src/loop/close.zig`, `src/loop/ops.zig`), core lifecycle modules, the M4
executor modules (`src/executor/work.zig`, `src/executor/executor.zig`, `src/executor/state.zig`),
the platform layer (`src/platform/platform.zig`, `src/platform/contract.zig`,
`src/platform/posix.zig`, `src/platform/epoll.zig`, `src/platform/io_uring.zig`,
`src/platform/io_uring/sys.zig`, `src/platform/io_uring/state.zig`,
`src/platform/io_uring/types.zig`, `src/platform/io_uring/optional.zig`,
`src/platform/linux.zig`, `src/platform/socket.zig`, `src/platform/posix/net.zig`,
`src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, `src/platform/windows/sys.zig`, and
`src/platform/windows/net.zig`), and M5 observer/async source, loop drivers,
poll rearm, and tests (`src/loop/observers.zig`, `src/loop/async.zig`,
`src/loop/drive.zig`, `src/loop/snapshot.zig`,
`src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`,
`src/loop/async_driver.zig`, `tests/observers-test/`, `tests/async-test/`,
`tests/support/observer_backend.zig`, and
`tests/support/blocking_wake_backend.zig`), plus `tests/stream-test/stream_test.zig`,
`tests/stream-test/cancel_race_test.zig`, `tests/stream-test/write_progress_test.zig`,
`tests/support/{stream_transport,stream_fixture,fake_stream_backend,stream_stubs,socket_pair}.zig`,
`tests/tcp-test/{tcp,tcp_refusal,stream_capability,stream_fallback,stream_teardown,token_routing}_test.zig`,
and `tests/platform-test/{socket,iocp_stream}_test.zig`, plus
`tests/udp-test/{udp,udp_deterministic,udp_ring_capability}_test.zig`, plus
`tests/pipe-test/pipe_test.zig`, `tests/tty-test/tty_test.zig`, and
`tests/platform-test/iocp_pipe_test.zig`. The M9 filesystem baseline and
descriptor `fs_poll`, M10 tree/transfer modules
(`src/filesystem/{fs,admission,sendfile,worker}.zig`,
`src/loop/fs_event_driver/token.zig`), and native `fs_event` are implemented.
`readlink`, `realpath`, `walk`, and `copyfile` always select the bounded worker
plan before submission; `sendfile` selects sequenced positional direct
`io_uring` alternating read/write chunks when ring read/write is supported and
otherwise the bounded worker plan, preselected with no replay or post-submit
backend switch. Worker `copyfile`/`sendfile` supports cooperative cancellation
and coherent monotonic 64-bit `Progress` via tagged 32-bit slots safe on 32-bit
targets such as `x86-linux-musl`. M10 hardening covers Windows path prefix
preservation, long paths and split UTF-16 surrogate boundaries, strict reparse
record length/unit and Linux dirent validation, junction cleanup/handling,
watcher terminal revocation and `finish_terminal` cleanup, strictly mapped
inotify flags (no spurious empty-flag events from unmapped bits such as
`IN_ISDIR`), and Windows `max_transfer_len` validation with overflow-safe
`FILE_NOTIFY_INFORMATION` parsing. M10 tests add
`tests/support/{fs_tree_fixture,fs_tree_seams}.zig`,
`tests/fs-test/{copy_fixture,direct_cases,live_cases,fs_event_live_cases}.zig`,
and `tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases,fs_event_windows_protocol_cases}.zig`.
The M11 DNS and OS entropy slice and M12 process and signal watcher slice are
implemented and verified; M9-M13 verification evidence and historical records
live in TESTING.md. M13 SIMD differential kernels, comptime layout proofs,
hot-path counters, Linux backend parity tests, and the zero-dependency benchmark
suite are implemented and verified at combined `main` `2f7ff24`; measured SIMD,
forced epoll-versus-io_uring, and strictly external pinned libxev/zio.ev harness
results are in PERFORMANCE.md, and the Global Parity Gate remains open before
M17 (historical throughput/latency/RSS gaps and missing external syscall
counts). The M14 native Linux diagnostic rerun recorded separate whole-process
`strace` counts and failed at least one threshold on every
Tempus-versus-reference row on that host; it is diagnostic only and does not
replace the M13 record. The M14 hardening tree adds merged PR #72/#73/#74/#75/#76/#77
plus Python release/benchmark scripts, unittest tests, package
validation, and clean package-subset tests; PR #76 passed all 31 hosted checks;
merged PR #77 adds bounded sparse
loop scans and pending stream/completion liveness tracking with
`src/loop/stream_driver/liveness.zig`, `tests/loop-test/` files, and
`tests/check-test/layout_test.zig` entries; original `/bench` runs remain
historical in TESTING.md; refactored `/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment` with 12 backend and 6 parity artifact records and zero failures
(workflow evidence only, not a parity pass). Merged PR #92 (`82207c0`), #93
(`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96 (`07c173b`) add the RSS
capacity/attribution benchmark profile, pinned zix TCP/UDP comparison harness,
Linux epoll persistent stream registration, io_uring slot/cancel polish with
optional benchmarks, and Priority 1 wake diagnostics/scan fast paths; each
recorded 31 checks passed and 2 skipped on its final head. Run `53260651276`
at `07c173b` passed both compare and refresh jobs and PR #97 (`a6145b9`,
`[skip ci]`) merged refreshed `bench/README.md` and charts verified with
`report.py --check` on the downloaded artifact. Zix rows cover only `tcp_echo`
and `udp_exchange` and remain non-ranking observations because topology,
affinity, framing, and setup differ; four absent primitives emit skipped rows.
`0.1.0` is unreleased; M15 is policy-gated and M16 plus examples remain planned
or future. Policy-gated M15 C facade paths are documented below without changing
the current no-C-ABI policy. See
[TESTING.md](TESTING.md#local-verification-evidence) for counts, run IDs,
coverage, and guard notes. Kqueue runtime suites run only on native kqueue
targets.

### Build, public surface, and errors

- `build.zig`, `build.zig.zon`
  libuv: `CMakeLists.txt`, `Makefile.am`, `configure.ac`; libxev: `build.zig`,
  `build.zig.zon`; zio: `build.zig`, `build.zig.zon`, `check.sh`.
  Tempus: Zig 0.17.1 module/library with check, test, package, and target
  override steps, zero third-party dependencies, and no C header, pkg-config,
  or man-page surface; M11 links the platform C library on POSIX targets for
  DNS/entropy and `ws2_32`/`bcrypt` on Windows, without a Tempus C ABI. M14
  adds developer-only Python 3 standard-library scripts under `scripts/`
  (`verify_release.py`, `bench_authorize.py`, `bench_report.py`) with unittest
  tests, package metadata installation excluding `scripts`/Nix paths from fetch,
  and `zig build package`/development-only `zig build verify-release`.
- `include/tempus.h`, `src/c_api/c_api.zig`
  Future M15 only and policy-gated: no C ABI, header, or shim exists now or is
  authorized until an explicit policy change amends the no-C-ABI rule. Counterparts:
  libuv `include/uv.h`, `docs/src/api.rst`; libxev `src/c_api.zig`, `include/xev.h`;
  zio has no C API path listed in this map. Planning reference only; do not implement
  or expose these paths under the current policy.
- `src/root.zig`
  libuv: `include/uv.h`, `src/uv-common.c`, `docs/src/api.rst`; libxev:
  `src/main.zig`, `src/api.zig`, `src/dynamic.zig`, `src/c_api.zig`; zio:
  `src/zio.zig`, `src/io.zig`, `src/ev/root.zig`.
  Tempus: static Zig API with explicit types, including M5 observer/async and
  M11 DNS/OS entropy re-exports (`DnsType`, `DnsTypeWith`, `DnsRequest`,
  `DnsAddress`, resolver option types, `RandomType`, `RandomTypeWith`,
  `RandomRequest`, `platform.dns`/`platform.random`, and platform aliases), and
  M12 process/signal re-exports (`ProcessType`, `ProcessTypeWith`, `Process`,
  `ProcessOptions`, `ProcessEvent`, `ProcessExitStatus`, `ProcessNativeId`,
  `ProcessCancelOutcome`, `ProcessCleanup`, `ProcessCleanupOutcome`,
  `LinuxProcess`/`KqueueProcess`/`WindowsProcess`,
  `SignalType`, `SignalTypeWith`, `Signal`, `SignalEvent`, `SignalKind`,
  `SignalScope`, `SignalPlan`, `SignalOptions`, `SignalCapabilities`,
  `platform.process`/`platform.signal`, and `LinuxSignal`/`KqueueSignal`/
  `WindowsSignal`); no `uv_*` C ABI, no `xev` C API, and no runtime
  backend-vtable facade.
- `src/core/error.zig`
  libuv: `include/uv.h` (`UV_ERRNO_MAP`), `include/uv/errno.h`, `src/win/error.c`,
  `docs/src/errors.rst`; libxev: per-backend `*Error` sets in `src/backend/*.zig`,
  `src/api.zig`, `src/posix.zig`; zio: `src/os/posix.zig`,
  `src/os/windows/win32error.zig`, `src/common.zig`.
  Tempus: typed Zig error set plus a separately preserved raw OS code; no
  allocated messages or `uv_strerror` equivalent; end of stream, cancel,
  timeout, `EntropyUnavailable`, DNS `BufferTooSmall`, and transport failure
  remain distinct with raw POSIX/WSA/NTSTATUS codes preserved.

### Loop, lifecycle, timers, and observers

- `src/loop/loop.zig`
  libuv: `src/unix/core.c` (`uv_run`, `uv__loop_alive`, `uv__update_time`),
  `src/unix/loop.c`, `src/win/core.c`, `docs/src/design.rst`; libxev:
  `src/loop.zig`, `src/api.zig`, `src/backend/*.zig`; zio: `src/ev/loop.zig`
  (`Loop`, `LoopState`, `run`, `poll`, timer APIs).
  Tempus: eight-phase iteration on one loop thread, bounded batch budgets, cached
  monotonic time, pure transitions plus explicit effects, compile-time platform
  dispatch, and no callback inline from submit, cancel, or close; M5 delegates
  phases to `src/loop/drive.zig`.
- `src/loop/drive.zig`, `src/loop/snapshot.zig`, `src/loop/observers_driver.zig`,
  `src/loop/poll_rearm.zig`, `src/loop/async_driver.zig`
  libuv: `src/unix/core.c`, `src/unix/loop-watcher.c`, `src/unix/poll.c`,
  `src/unix/async.c`, `src/win/core.c`, `docs/src/design.rst`; libxev:
  `src/loop.zig`, `src/backend/epoll.zig`, `src/watcher/async.zig`; zio:
  `src/ev/loop.zig`, `src/ev/completion.zig`.
  Tempus: M5 eight-phase driver, bounded rotating snapshots with state rechecks,
  idle/prepare/check callbacks, poll register/update/rearm/cancel with bounded
  retry/rollback and generation-token filtering, and async start/stop/wake/
  completion-phase delivery plus close sender drain.
- `src/core/handle.zig`
  libuv: `include/uv.h` (`uv_handle_t`, `uv_close`, `uv_ref`, `uv_unref`),
  `src/uv-common.c`, `src/unix/core.c` (`uv__run_closing_handles`),
  `docs/src/handle.rst`, `docs/src/design.rst`; libxev: no handle base, per-watcher
  state in `src/watcher/*.zig`; zio: no handle base, completion types in
  `src/ev/completion.zig`.
  Tempus: caller-owned stable handles with ref/unref, active flags, asynchronous
  close ordering after pending work settles, and close callback only after backend
  references end.
- `src/core/request.zig`
  libuv: request structs in `include/uv.h`, lifecycle in `src/uv-common.c`,
  `docs/src/request.rst`, `docs/src/design.rst`; libxev: zeroable `Completion`
  and `CompletionState` in `src/loop.zig` and `src/backend/*.zig`; zio:
  `src/ev/completion.zig` (`Completion`, `Op`) and `src/ev/loop.zig`
  (`add`, `cancel`).
  Tempus: explicit iterative state machine, one active submission per
  caller-owned request, embedded links, generation checks, and loop-thread
  callbacks only.
- `src/core/completion.zig`
  libuv: pending queue and `uv__run_pending` in `src/unix/core.c`/`src/win/core.c`,
  `src/queue.h`, done queue in `src/threadpool.c`; libxev: `src/queue.zig`,
  `src/queue_mpsc.zig`, `src/watcher/async.zig`, completion queues in
  `src/backend/*.zig`; zio: `src/completion_queue.zig`, `src/ev/queue.zig`,
  `src/ev/backends/common.zig`, `src/ev/loop.zig` (`markCompleted`,
  `dispatchCompletion`, `processCompletions`).
  Tempus: locked bounded FIFO splice, lock released before callbacks, bounded
  batch per turn, and completions posted during callbacks left for the next batch.
- `src/loop/timer.zig`
  libuv: `src/timer.c`, `src/heap-inl.h`, `docs/src/timer.rst`; libxev:
  `src/watcher/timer.zig`, `src/heap.zig`, `src/backend/timer_deadline.zig`,
  `src/linux/timerfd.zig`; zio: `src/ev/completion.zig` (`Timer`),
  `src/ev/heap.zig`, `src/ev/loop.zig` (`setTimer`, `rearmTimer`, `clearTimer`).
  Tempus: one loop-owned deadline min-heap with stored index merged with the
  intrusive immediate FIFO in `src/loop/timer_fifo.zig`; FIFO append, detach,
  front, and pop are O(1) with no tombstones or per-timer allocation, heap
  arm/rearm/disarm/pop are O(log n), both share the strict age-relative
  deadline/sequence comparator, `TimerCounters.immediate_arms` counts FIFO
  arms, and the poll timeout is derived from the earliest deadline across both
  structures; timers consume no descriptors.
- `src/loop/timer_fifo.zig`
  libuv: `src/timer.c`; libxev: `src/heap.zig`; zio: `src/ev/heap.zig`.
  Tempus: intrusive immediate FIFO over caller-owned timer links for zero-delay
  arms already in key order, with O(1) append, detach, front, and pop, no
  tombstones or per-timer allocation, and the shared age-relative
  deadline/sequence comparator (a strict total order over u64 across sequence
  wrap and half-range spreads) used by the heap and FIFO paths.
- `src/loop/observers.zig`
  libuv: `src/unix/loop-watcher.c`, `src/unix/poll.c`, `src/win/loop-watcher.c`,
  `src/win/poll.c`; libxev: `src/watcher/stream.zig`; zio: `src/ev/completion.zig`.
  Tempus: M5 idle/prepare/check/poll handles, generation-tagged poll registry,
  phase budgets, readiness snapshots, and stop/close filtering. Descriptor poll
  supports Linux epoll/kqueue persistent registration and io_uring one-shot
  rearm; Windows IOCP returns `error.NotSupported`.
- `src/loop/async.zig`
  libuv: `src/unix/async.c`, `src/win/async.c`; libxev: `src/watcher/async.zig`;
  zio: `src/ev/completion.zig` (`Async`), `src/ev/loop.zig`.
  Tempus: M5 thread-safe typed send (`Closing`/`Busy`/`QueueFull`), atomic
  sender count, coalesced wake, deferred completion-phase callback, stop/close
  drain, and producer lifetime through close.

### Executor and blocking work

- `src/executor/executor.zig` (with `src/executor/state.zig`)
  libuv: `src/threadpool.c`, `src/thread-common.c`, `src/unix/thread.c`,
  `src/win/thread.c`, `docs/src/threadpool.rst`; libxev: `src/ThreadPool.zig`,
  loop `Options.thread_pool` in `src/loop.zig`, blocking fallback in
  `src/backend/epoll.zig`/`src/backend/kqueue.zig`; zio: `src/ev/thread_pool.zig`,
  `src/ev/blocking.zig`, `src/runtime.zig` (`ThreadRole`), `src/blocking_task.zig`.
  Tempus: implemented in `src/executor/executor.zig` with state helpers in
  `src/executor/state.zig`; rejects all three owned pools and environment sizing;
  binds caller-supplied `std.Io` (typically `std.Io.Threaded`), uses
  `std.Io.concurrent` with explicit `concurrent_limit`, treats
  `error.ConcurrencyUnavailable` as pre-acceptance backpressure, never relies on
  `std.Io.async` to offload blocking loop work, and never creates a second pool.
- `src/executor/work.zig`
  libuv: `uv_work_t`/`uv_queue_work` in `include/uv.h`, `src/threadpool.c`,
  `docs/src/threadpool.rst`; libxev: `src/ThreadPool.zig` (`Task`, `Batch`,
  `schedule`); zio: `src/ev/completion.zig` (`Work`), `src/ev/thread_pool.zig`,
  `src/ev/loop.zig` work completion.
  Tempus: implemented in `src/executor/work.zig`; generic caller-owned work request on
  the caller executor with loop-thread callback, `Busy`/`Canceled` rules,
  shutdown drain, and no worker-side user callback.

### Streams and networking

- `src/stream/stream.zig`
  libuv: `src/unix/stream.c`, `src/win/stream.c`, `src/win/stream-inl.h`,
  `src/net-common.c`, `docs/src/stream.rst`; libxev: `src/watcher/stream.zig`
  (`Closeable`, `Readable`, `Writeable`, `GenericStream`), `src/queue.zig`; zio:
  `src/net.zig`, `src/ev/completion.zig` `Net*` operations, `src/ev/loop.zig`
  streaming/sendfile paths, `src/io.zig` (`std.Io` streams).
  Tempus: implemented generic core with comptime transport hooks, one active
  read, caller-configured bounded FIFO write queues with `QueueFull`; partial
  writes retain the FIFO head, resubmit only the unsent suffix, reject zero
  progress without spinning, and deliver one deferred callback with cumulative
  progress or the terminal failure while retaining the accepted prefix amount
  and raw error; accepted cancellation suppresses suffix resubmission and late
  partial progress settles once as `Canceled` with the prefix retained;
  shutdown queues behind all accepted writes, borrowed buffers stay live through
  callback and cancellation, `Busy`/`Canceled` cancellation, and asynchronous
  close drain. Request types live in `src/stream/requests.zig` and race-aware
  admission in `src/stream/admission.zig`.
  Pipes and TTY reuse the same core and loop driver: connected or adopted Unix
  sockets and anonymous pipes support read/write/EOF/QueueFull/cancel/close drain,
  Windows adopts overlapped named pipes through BoundHandle/IOCP slots, POSIX
  descriptors use one-shot readiness with EAGAIN rearm and no replay, and TTY
  terminal/console controls expose capability checks with explicit `NotSupported`
  for unsupported async consoles and non-terminal descriptors. TCP is implemented
  in `src/network/tcp/{tcp,listener,transport,requests}.zig`, driven by
  `src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`. UDP is
  implemented in `src/network/udp/udp.zig` and `src/network/udp/requests.zig` over
  the same driver with distinct sendmsg/recvmsg operation kinds and
  `src/platform/datagram.zig` metadata.
- `src/network/tcp/tcp.zig`
  libuv: `src/unix/tcp.c`, `src/win/tcp.c`, `src/inet.c`, `docs/src/tcp.rst`;
  libxev: `src/watcher/tcp.zig` and backend accept/connect/send/recv operations;
  zio: `src/net.zig`, `src/ev/completion.zig` `NetOpen`/`Bind`/`Listen`/`Connect`/
  `Accept`/`Send`/`Recv`/`Shutdown`/`Close`, `src/ev/backends/linux/io_uring.zig`.
  Tempus: implemented in `src/network/tcp/{tcp,listener,transport,requests}.zig`:
  listener, bounded accept queue,
  stream core transport, caller-owned stable accept/connect requests, direct
  `std.os.linux.IoUring` SQEs selected per operation kind when supported, ring
  core capabilities separate from per-kind socket capabilities, pre-acceptance
  readiness fallback with no replay or staged SQE (ring readiness, epoll, kqueue)
  with EAGAIN rearm and `SO_ERROR` connect checks, Windows overlapped
  AcceptEx/ConnectEx with context update and pre-bind argument/extension
  validation, disjoint observer/operation/stream token namespaces with isolated
  generations and a stream wait flag, accepted-socket SIGPIPE suppression
  (`SO_NOSIGPIPE` where available, `MSG_NOSIGNAL` send paths), adoption and
  one-time close, typed errors with raw codes, and ephemeral loopback tests only.
  Limits: IPv4 endpoints only, fixed queue/slot bounds, no live backend switch
  or replay, no Windows readiness stream fallback (`NotSupported`), 32-bit kqueue
  `NotSupported`, and opt-in multishot/registered buffers disabled by default;
  Windows IOCP stream tests run on native Windows x86_64 and kqueue stream tests
  run only on native kqueue targets; combined-tree evidence at `9681053` is
  recorded in TESTING.md.
- `src/network/udp/udp.zig`
  libuv: `src/unix/udp.c`, `src/win/udp.c`, `docs/src/udp.rst`; libxev:
  `src/watcher/udp.zig` and backend sendto/recvfrom/sendmsg/recvmsg operations;
  zio: `src/net.zig`, `src/ev/completion.zig`
  `NetSendTo`/`RecvFrom`/`SendMsg`/`RecvMsg`/`Mmsg`.
  Tempus: implemented in `src/network/udp/udp.zig` with request wrappers in
  `src/network/udp/requests.zig` and platform metadata in
  `src/platform/datagram.zig`: bind/send and one active receive per socket state
  with caller-owned endpoint and buffer validation, source endpoint, message
  length, and truncation (Linux input `MSG_TRUNC` or Windows `WSAEMSGSIZE`,
  copied length where the OS omits original length) without over-reading the
  caller buffer; direct Linux sendmsg/recvmsg SQEs only when SENDMSG and RECVMSG
  are independently probed, otherwise one-shot readiness fallback with no replay;
  epoll/kqueue nonblocking recvmsg with EAGAIN rearm; Windows overlapped
  WSARecvFrom/WSASendTo; cancellation and close drain; synchronous setup, bind,
  and local-endpoint failures keep typed signatures while exposing the captured
  raw OS failure on the socket before cleanup with no raw failure for validation;
  ephemeral loopback tests only.
- `src/stream/pipe.zig`
  libuv: `src/unix/pipe.c`, `src/win/pipe.c`, `docs/src/pipe.rst`; libxev:
  generic stream layer `src/watcher/stream.zig` (no libuv-scale named pipe API);
  zio: `src/fs.zig` (`createPipe`, `PipePair`), `src/ev/completion.zig`
  (`PipeCreate`, `PipePoll`, `PipeClose`).
  Tempus: implemented in `src/stream/pipe.zig` over the generic stream core and
  `src/loop/stream_driver/{pipe,attach}.zig`: connected/adopted Unix sockets,
  anonymous pipe ends, and Windows overlapped named pipes with read, bounded FIFO
  write/`QueueFull`, EOF, raw errors, cancellation, and asynchronous close drain;
  descriptor adoption configures nonblocking/CLOEXEC and closes once. Unix
  sockets support half-close shutdown; anonymous pipe ends and Windows named pipes
  reject it with `NotSupported`. POSIX descriptors use one-shot readiness through
  epoll/kqueue/io_uring poll with EAGAIN rearm and no direct pipe SQE or replay.
  Pipe writes suppress SIGPIPE without global signal changes using MSG_NOSIGNAL/
  SO_NOSIGPIPE, per-descriptor options where available, and a per-call Linux
  thread signal mask; Windows uses overlapped BoundHandle/IOCP read/write slots
  and rejects synchronous/anonymous handles. Limits: connected descriptors only
  (no pathname Unix listen/accept API), no Windows anonymous overlapped path.
- `src/stream/tty.zig`
  libuv: `src/unix/tty.c`, `src/win/tty.c`, `docs/src/tty.rst`; libxev:
  `src/watcher/stream.zig` (`Pty` helper, not a full libuv TTY surface); zio: no
  dedicated TTY watcher in `zio.ev`, console/file behavior belongs to `src/io.zig`
  and `src/os/`.
  Tempus: implemented in `src/stream/tty.zig` with platform controls in
  `src/platform/tty.zig`. POSIX terminal descriptors provide termios mode and
  window-size controls with real pseudo-terminal support on Linux for hermetic
  tests; Linux mode query/set uses the native kernel ioctl layout with bounded
  `EINTR` retries rather than libc userspace termios, whose layout may differ
  under the M11 libc linkage. Windows consoles expose capability, mode, and
  screen-buffer window-size controls while async console streams return explicit
  `NotSupported`. Non-terminal descriptors are rejected instead of silently
  emulated.

### Filesystem, DNS, and entropy

- `src/filesystem/fs.zig`
  libuv: `src/unix/fs.c`, `src/fs-common.c`, `src/fs-poll.c`, `src/win/fs.c`,
  `src/unix/fsevents.c`, `src/win/fs-event.c`, `src/unix/linux.c` (optional
  io_uring file helpers), `docs/src/fs.rst`, `fs_poll.rst`, `fs_event.rst`;
  libxev: `src/watcher/file.zig` and backend read/write/pread/pwrite with
  thread-pool fallback; zio: `src/fs.zig`, `src/os/fs.zig`,
  `src/ev/completion.zig` `File*`/`Dir*`/`Pipe*` operations,
  `src/ev/backends/linux/io_uring.zig`.
  Tempus: Linux ring read/write and supported operations with borrowed caller
  buffers and capacity checks; unsupported operations are classified before
  submit and routed to bounded caller-supplied concurrency with no replay; async
  open/close/stat/access/chmod/chown/utime/link/mkdir/rename/unlink,
  `readlink`, `realpath`, `walk`, and `copyfile` always on the bounded worker
  plan, and `sendfile` on sequenced positional direct `io_uring` alternating
  read/write chunks when ring read/write is supported (otherwise the worker plan)
  with one preselected plan, no replay, and no post-submit backend switch;
  worker `src/filesystem/worker.zig` supports cooperative transfer cancellation
  and coherent monotonic 64-bit `Progress` via tagged 32-bit slots safe on 32-bit
  targets such as `x86-linux-musl`, with direct sendfile state in
  `src/filesystem/sendfile.zig`; descriptor `FsPoll` readiness over the shared M5
  poll driver with update/stop/stale-token filtering/transactional failure
  handling/duplicate-descriptor rejection/close drain and no path polling or
  descriptor ownership, native `fs_event` in `src/filesystem/fs_event.zig` with
  Linux inotify records over epoll/io_uring readiness, kqueue vnode events on
  BSD/macOS, Windows overlapped ReadDirectoryChangesW cancel/drain, bounded
  caller path/buffer/name storage, executor path preparation with
  loop-completion registration and pending-start stop/close drain, raw OS
  failure preservation, platform flag differences and overflow, strictly mapped
  inotify flags (no spurious empty-flag events from unmapped bits such as
  `IN_ISDIR`), terminal revocation and `finish_terminal` cleanup, observer
  tokens in `src/loop/fs_event_driver/token.zig`, Windows `max_transfer_len`
  validation and overflow-safe `FILE_NOTIFY_INFORMATION` parsing, completion-phase
  callbacks, stale-token rejection, stop/close drain, and `NotSupported` for
  unsupported watchers, plus OS internal storage released before callback.
  Windows path/tree hardening preserves final path prefixes, converts long paths
  and split UTF-16 surrogate boundaries, validates reparse record length and
  unit fields, and handles junction readlink/realpath, walk non-descent, copyfile
  alias rejection, and cleanup; Linux dirent validation rejects malformed
  records.
  libuv path-based `fs_poll` (`src/fs-poll.c`, `fs_poll.rst`) is a semantic
  reference only; Tempus never polls paths or owns descriptors.
- `src/network/dns.zig`
  libuv: `src/unix/getaddrinfo.c`, `src/unix/getnameinfo.c`,
  `src/win/getaddrinfo.c`, `src/win/getnameinfo.c`, `src/idna.c`,
  `docs/src/dns.rst`; libxev: no DNS watcher in `src/watcher/` (callers use
  `std.Io` or external work); zio: `src/dns/root.zig`, `src/dns/posix.zig`,
  `src/dns/darwin.zig`, `src/dns/windows.zig`, `src/dns/resolver/` (native
  resolver plus thread-pool fallback). c-ares/c-ares: `include/ares.h`,
  `include/ares_dns.h`, `include/ares_dns_record.h`,
  `src/lib/ares_getaddrinfo.c`, `src/lib/ares_getnameinfo.c`,
  `src/lib/ares_init.c`, `src/lib/ares_process.c`, `src/lib/ares_query.c`,
  `src/lib/ares_cancel.c`, `src/lib/ares_timeout.c`,
  `src/lib/ares_sortaddrinfo.c`, `src/lib/event/`, and `src/lib/record/`.
  c-ares/c-ares is a DNS reference just like libuv, libxev, and zio; never
  copied, vendored, or linked.
  Tempus: implemented in `src/network/dns.zig` with platform wrappers in
  `src/platform/dns/{types,posix,windows}.zig` behind `platform/dns.zig`.
  `DnsType`/`DnsTypeWith` bind caller-owned loop and matching executor storage
  with `init_in_place` and no per-request Tempus allocation; `DnsRequest`
  embeds a handle-less `Work` at offset 0 and admits one active submission.
  `getaddrinfo`/`getnameinfo` run only on the caller-supplied bounded executor,
  with `ConcurrencyUnavailable` before acceptance, borrowed names/address
  capacity/nameinfo buffers until the once-only loop-thread completions-phase
  callback, and deterministic resolver seams. Native POSIX EAI mapping sends
  service/family/socket type/protocol to `NotSupported`, bad flags/hints to
  `InvalidArgument`, and `EAI_SYSTEM` through captured errno while preserving
  signed EAI raw bits; Windows maps Winsock codes including 8 and 10055 to
  `OutOfMemory` with unsigned raw codes. Resolver options cover family
  (IPv4/IPv6/unspecified), socket type, protocol, numeric host/service,
  passive, no-FQDN, name-required, and dgram; `Address` carries host-order port,
  flowinfo, scope id, socket type, and protocol. Validation runs before
  acceptance (host <=255 bytes, service <=64 bytes, no interior NUL or invalid
  UTF-8, nonempty result/output capacity <= `maxInt(u32)` for nameinfo); native
  addrinfo storage is copied to caller capacity and freed on the worker before
  callback; insufficient capacity is `BufferTooSmall`; POSIX maps `EAI_*` and
  Windows maps WSA errors with raw codes. Both getnameinfo paths resolve into
  bounded worker scratch (`NI_MAXHOST`/`NI_MAXSERV` or wide equivalents), then
  enforce caller capacity including the trailing NUL after the successful OS
  lookup, so both output buffers need `length + 1` bytes, short buffers return
  raw-code-free `BufferTooSmall`, and genuine `EAI_MEMORY` remains
  `OutOfMemory`. POSIX uses libc `getaddrinfo`/`getnameinfo`; Windows uses wide
  `GetAddrInfoW`/`GetNameInfoW` with UTF-8/UTF-16 conversion and balanced
  WSAStartup/WSACleanup. Supports
  IPv4/IPv6 entries only; no canonname, resolver config, DNS records, or
  IDNA/punycode; cannot cancel active blocking lookups (returns `Busy`), while
  queued cancel completes as `Canceled` with `OsDomain.none` and executor
  shutdown drains accepted work as `Canceled`. Tests use numeric/loopback
  lookups and deterministic seams with no external DNS traffic.
- `src/random/random.zig`
  libuv: `src/random.c`, `src/unix/random-*.c`, `src/win/util.c`,
  `docs/src/misc.rst` (`uv_random`); libxev: no dedicated random watcher
  (`std.Io`/OS provides entropy); zio: `src/random.zig`, `src/os/` entropy helpers.
  Tempus: implemented in `src/random/random.zig` and `src/platform/random.zig`.
  `RandomType`/`RandomTypeWith` bind caller-owned loop and matching executor
  storage; `RandomRequest.fill` borrows the caller buffer until the once-only
  loop-thread completions-phase callback, reports `progress.amount == buffer.len`
  on success, and completes zero-length requests as progress 0. Work runs on the
  bounded executor with `ConcurrencyUnavailable` backpressure; queued cancel is
  `Canceled` with `OsDomain.none`, active cancel returns `Busy`, and executor
  shutdown drains accepted requests as `Canceled`. Linux uses the `getrandom`
  syscall with bounded `EINTR` retries, BSD/macOS use libc `getentropy` in
  256-byte chunks, and Windows uses `BCryptGenRandom` (system-preferred RNG,
  u32 chunks); unsupported targets return `NotSupported`. `fill_chunked`
  accumulates partial progress, rejects zero progress/overshoot, and native
  failures map to typed `EntropyUnavailable` with raw POSIX/Windows codes
  preserved; a mid-buffer failure returns failure, not partial success. There is
  no userspace DRBG or other RNG surface.

### Processes and signals

- `src/process/process.zig` (with `handle.zig`, `driver.zig`, `delivery.zig`,
  `src/loop/process_driver.zig`, `src/loop/process_driver/token.zig`,
  `src/platform/process.zig`, and `src/platform/process/*.zig`)
  libuv: `src/unix/process.c`, `src/win/process.c`, `src/win/process-stdio.c`,
  `docs/src/process.rst`; libxev: `src/watcher/process.zig` (wait for an existing
  pid/job where supported); zio: `src/process.zig` (`childWait`, `childKill` over
  `std.process.Child`), `src/ev/completion.zig` (`ProcessWait`),
  `src/ev/test/process_wait.zig`.
  Tempus: implemented M12. Caller-owned `Process` handles provide spawn, adopt,
  kill, cancel, close drain, typed raw errors, and loop-thread completion-phase
  callbacks. Spawn runs on the bounded caller executor and borrows executable,
  argv, and aligned scratch; POSIX resets the child signal mask and requires
  default `SIGCHLD` for exclusive adoption reaping; Windows launches
  `CreateProcessW` without handle inheritance and duplicates a borrowed adopted
  process `HANDLE` while closing only its duplicate. Spawned children are owned
  while active, but cancel/close cleanup is bounded and not guaranteed to
  terminate: exhausted cleanup retains the native PID/HANDLE and preserved raw
  failure in `CleanupRecord` through `cleanup_record()`, recoverable via
  nonblocking `retry_cleanup` (`CleanupOutcome` pending/reaped/failure) or
  `take_cleanup` (caller assumes retained OS ownership); `Process` storage must
  outlive retained cleanup including after close, and while exhausted
  `spawn`/`adopt` reject `Busy` on an open handle (`Closing` while closing, and
  `InvalidArgument` once close completes and unregisters the handle) until
  resolved or taken. Adopted children stay caller-owned and are never
  killed or reaped implicitly. Linux uses pidfd readiness with `WNOHANG` reap
  and bounded executor wait fallback, kqueue uses one-shot `EVFILT_PROC` with
  sleep-free raw-`ESRCH` registration-miss recovery and `worker_wait` handoff,
  and Windows uses bounded executor wait slices; termination failures are
  preserved into bounded cleanup without falsely setting `terminate_sent`.
  Limits include no stdio pipes, environment, working directory, process
  groups/sessions, detached mode, shell lookup, or public fork helper; verified
  at `2e9b0b1` (evidence in TESTING.md; `macos-15` ARM runtime unclaimed).
- `src/process/signal.zig` (with `src/loop/signal_driver.zig`,
  `src/loop/signal_driver/{token,fallback}.zig`, `src/platform/signal.zig`,
  `src/platform/signal/*.zig`, and `src/platform/kqueue/signal.zig`)
  libuv: `src/unix/signal.c`, `src/win/signal.c`, `docs/src/signal.rst`;
  libxev: no signal watcher in `src/watcher/`; zio: `src/signal.zig` (`Signal`,
  `SignalKind`, `ExecutorHook`), `src/io.zig` signal waits.
  Tempus: implemented M12. Caller-owned `Signal` handles arm portable kinds with
  `auto`/`thread`/`process` scope and `auto`/`native`/`executor` plan options;
  callbacks run only on the loop thread in the completion phase, may repeat,
  and stop/close drain cancellation. Default scope is thread on Linux and
  process on kqueue/Windows, where explicit thread scope and executor plans
  return `NotSupported`. Linux uses signalfd over epoll or io_uring with
  per-thread watched-bit ownership and a shared process-wide native/executor
  per-signal ownership registry, caller-preblocked process scope verified
  without mask changes, quiescent senders across start/teardown, and pending
  watcher-signal drain, falling back to bounded executor `sigtimedwait` slices
  where selected or signalfd is unavailable. kqueue uses persistent
  `EVFILT.SIGNAL` filters with a disposition guard and bounded
  `max_cancel_attempts = 8` teardown with `force_unregister` slot/guard release
  on exhaustion, and Windows uses a bounded
  console control handler registry that posts IOCP wakes without handler
  callbacks. Unsupported kinds/plans/scopes return `NotSupported`; verification
  status is in TESTING.md.

### Platform backends

- `src/platform/posix.zig`
  libuv: `src/unix/internal.h`, `src/unix/core.c`, `src/unix/posix-hrtime.c`,
  `src/unix/thread.c`, `src/unix/darwin.c`, `src/unix/freebsd.c`,
  `src/unix/linux.c`; libxev: `src/posix.zig`, `src/darwin.zig`, shared helpers
  in `src/backend/epoll.zig`/`src/backend/kqueue.zig`; zio: `src/os/posix.zig`,
  `src/os/base.zig`, `src/os/eventfd.zig`, `src/os/syscall_cancel.zig`, platform
  `src/os/*.zig`.
  Tempus: shared POSIX descriptors, sockets, paths, clock, syscall helpers, and
  error mapping behind compile-time platform modules; no C ABI surface. Socket
  setup sets nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where available and keeps
  typed failures plus raw errno on setup error.
- `src/platform/posix/net.zig`
  libuv: `src/unix/tcp.c`, `src/unix/udp.c`, `src/unix/stream.c`,
  `src/unix/internal.h`; libxev:
  `src/posix.zig`, shared helpers in `src/backend/epoll.zig`/`src/backend/kqueue.zig`;
  zio: `src/os/posix.zig`, `src/net.zig`.
  Tempus: POSIX TCP and UDP datagram result helpers (bind, shutdown, accept,
  connect, send/recv, sendmsg/recvmsg) preserving typed errors and raw errno;
  accepted sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where available
  and close on partial setup failure; sends use `MSG_NOSIGNAL` where available.
- `src/platform/socket.zig`
  libuv: `src/unix/tcp.c`, `src/unix/udp.c`, `src/win/tcp.c`, `src/win/udp.c`,
  `src/win/winsock.c`; libxev:
  `src/watcher/tcp.zig`, `src/windows.zig`; zio: `src/net.zig`,
  `src/ev/backends/iocp.zig`.
  Tempus: cross-platform TCP/UDP socket wrapper. POSIX sockets are nonblocking
  descriptors; Windows sockets carry the caller-owned BoundSocket wrapper. UDP
  datagram create, configure, bind, and local-endpoint helpers expose captured
  raw OS failures separately from typed errors, with validation clearing the
  failure and bind cleanup preserving the captured error. Windows pre-bind
  validation of accept state, connect address length, and extension probes occurs
  before binding, leaving rejected wrappers unbound and rebindable.
- `src/platform/windows/net.zig`
  libuv: `src/win/winsock.c`, `src/win/winsock.h`, `src/win/error.c`,
  `src/win/udp.c`; libxev:
  `src/windows.zig`, `src/backend/iocp.zig`; zio: `src/os/windows.zig`,
  `src/ev/backends/iocp.zig`.
  Tempus: Winsock socket APIs, extension lookup, and typed raw-error mapping for
  TCP accept/connect/send/recv/shutdown plus UDP datagram create, configure,
  bind, and local-address helpers; unavailable extensions return
  `NotSupported` before binding.
- `src/platform/pipe.zig`, `src/platform/tty.zig`, `src/platform/windows/pipe.zig`,
  `src/platform/windows/stream.zig`
  libuv: `src/unix/pipe.c`, `src/unix/tty.c`, `src/win/pipe.c`, `src/win/tty.c`,
  `src/win/stream.c`; libxev: `src/watcher/stream.zig`, `src/windows.zig`; zio:
  `src/fs.zig`, `src/ev/backends/iocp.zig`.
  Tempus: cross-platform descriptor/handle wrappers for pipes, Unix sockets,
  terminals, and Windows named pipes; POSIX readiness helpers and nonblocking
  setup; SIGPIPE-safe writes without process-global changes; Windows named-pipe
  overlapped validation through `NtQueryInformationFile` and console mode/window
  wrappers; Windows IOCP stream and pipe submission helpers. Unavailable
  capabilities return `NotSupported`.
- `src/platform/io_uring.zig`
  libuv: `src/unix/linux.c` (optional io_uring file operations; epoll remains the
  poll core), `docs/src/fs.rst`, `docs/src/loop.rst`; libxev:
  `src/backend/io_uring.zig` (default Linux static backend), `src/api.zig`; zio:
  `src/ev/backends/linux/io_uring.zig`, `src/ev/backends/linux.zig`.
  Tempus: Linux baseline ring through Zig 0.17.1 `std.os.linux.IoUring` with no
  liburing, bounded SQ/CQ batches, fair drain, backpressure, safe cancellation
  with terminal target CQE retention, deferred callbacks, and opt-in,
  capability-gated registered files/buffers and multishot accept/recv disabled
  by default.
- `src/platform/linux.zig`
  libuv: `src/unix/linux.c` (epoll, eventfd, signalfd, pidfd, optional io_uring),
  `src/unix/loop.c`; libxev: `src/backend/epoll.zig`, `src/backend.zig`
  (`default`, `candidates`), runtime fallback in `src/dynamic.zig`; zio:
  `src/ev/backends/linux.zig` (io_uring/epoll selection), `src/ev/backends/linux/epoll.zig`,
  `src/options.zig`.
  Tempus: compile-time OS selection, per-loop init setup/opcode probes and forced
  test override; auto-fallback to epoll/eventfd only for unavailable, blocked, or
  missing ring core cases; resource and unexpected errors propagate; no live
  switch or replay; no environment configuration. Ring core capabilities
  (poll_add, timeout, async_cancel, read/write) are separate from per-kind
  accept/connect/send/recv/sendmsg/recvmsg capabilities; unsupported kinds
  report `NotSupported` without staging an SQE or replay and stream drivers
  select readiness before acceptance.
  Shared observer/operation/stream tokens use disjoint namespace bits with
  isolated generations and a stream wait flag; observer markers isolate
  fs_event (bit 31), process (bit 30), and signal (bit 29). Linux process
  watchers use pidfd readiness through epoll or io_uring poll with `WNOHANG`
  reap and bounded executor wait fallback, and signal watchers use signalfd with
  per-thread mask ownership or the bounded executor `sigtimedwait` fallback for
  process scope.
- `src/platform/kqueue.zig`
  libuv: `src/unix/kqueue.c`, `src/unix/darwin.c`, `src/unix/freebsd.c`,
  `src/unix/netbsd.c`, `src/unix/openbsd.c`, `src/unix/bsd-ifaddrs.c`,
  `src/unix/bsd-proctitle.c`, `src/unix/fsevents.c`, `src/unix/no-fsevents.c`;
  libxev: `src/backend/kqueue.zig`, `src/darwin.zig`; zio:
  `src/ev/backends/kqueue.zig`, `src/os/darwin.zig`, `src/dns/darwin.zig`.
  Tempus: kqueue readiness filters and `EVFILT_USER` wake are implemented;
  M12 adds one-shot `EVFILT_PROC` `NOTE_EXIT` process filters and persistent
  `EVFILT.SIGNAL` filters with bounded slots, coalesced counts, and a
  refcounted disposition guard for terminating `SIG_DFL` signals (preserving
  custom handlers and rejecting `SIG_IGN` for `SIGCHLD`). Compile-time dispatch,
  platform differences isolated here, and `NotSupported`
  for unavailable features. Implemented in `src/platform/kqueue.zig` and
  `src/platform/kqueue/types.zig` with bounded generation-tagged slots,
  transactional filter updates with per-filter rollback and generation advance on
  failed registration, duplicate token rejection including pending cancels,
  flush-before-cancel that preserves an already ready target result across
  bounded batches while merging same-slot filters, and reported-readiness dedup
  so a retained level-triggered event is not flushed twice. Kernel user data
  keeps the full generation on 64-bit targets; 32-bit targets return
  `NotSupported` instead of truncating generation tags.
- `src/platform/windows.zig`
  libuv: `src/win/core.c`, `src/win/internal.h`, `src/win/handle.c`,
  `src/win/handle-inl.h`, `src/win/req-inl.h`, `src/win/winsock.c`,
  `src/win/winsock.h`, `src/win/stream.c`, `src/win/tcp.c`, `src/win/udp.c`,
  `src/win/pipe.c`, `src/win/fs.c`, `src/win/process.c`, `src/win/tty.c`,
  `src/win/thread.c`, `src/win/async.c`, `src/win/error.c`,
  `src/win/loop-watcher.c`, `src/win/poll.c`; libxev: `src/backend/iocp.zig`,
  `src/windows.zig`; zio: `src/ev/backends/iocp.zig`, `src/os/windows.zig`,
  `src/os/windows/win32error.zig`.
  Tempus: IOCP overlapped core with `PostQueuedCompletionStatus` wake,
  `CancelIoEx` plus matching completion record, distinct HANDLE/SOCKET wrappers,
  caller-owned bound registrations recording port and key, reservation before
  bind so pre-bind validation or capacity rejections never associate a wrapper
  while a post-bind OS submission failure still leaves it associated even when
  the slot is rolled back, OS re-proof on every
  bind so foreign bindings and key changes fail before acceptance and reused raw
  handles bind freshly, one wrapper lifetime invalidated by close, compile-time
  dispatch, and `std.Io` work fallback for portable baseline operations where
  specialized overlapped paths are not yet added. Implemented in
  `src/platform/windows.zig` and `src/platform/windows/sys.zig` with bounded
  overlapped slots and caller buffers retained until the matching completion
  packet; M12 adds `CreateProcessW` process spawn with bounded executor waits,
  duplicated adopted process handles, and the bounded console control handler
  registry for Windows console signal kinds. TCP uses
  overlapped AcceptEx/ConnectEx with context update and overlapped send/recv;
  UDP uses overlapped WSARecvFrom/WSASendTo with stable WSABUF/source storage and
  WSAEMSGSIZE reported as truncation;
  stream submission validates accept state, connect address length, and
  AcceptEx/ConnectEx probes before binding so pre-bind rejections leave wrappers
  unbound and rebindable, while post-bind OS submission failure retains wrapper
  association after slot rollback. Windows has no readiness stream fallback and
  stream watch/rearm return `NotSupported`.

### Tests

- `tests/main.zig`, `tests/support.zig`
  libuv: `test/run-tests.c`, `test/runner.c`, `test/runner-unix.c`,
  `test/runner-win.c`, `test/task.h`, `test/run-benchmarks.c`; libxev: `build.zig`
  test step plus inline `test` blocks wired in `src/main.zig`, `src/bench/`
  benchmarks; zio: `src/ev/tests.zig`, `src/dns/test.zig`, `build.zig` test step,
  `check.sh`.
  Tempus: `tests/main.zig` aggregates all categories for Debug and ReleaseSafe;
  `tests/support.zig` holds the deterministic fake backend and fake ops backend,
  injected clock, manual gates, and bounded waits; library sources contain no
  test blocks. M3 adds kqueue and IOCP platform tests with live gating by target,
  explicit cancellation callback ordering, retained event batches with atomic
  completion reservation, transactional kqueue updates with fault retention, and
  explicit IOCP binding validation including pre-bind rejected submissions and
  wrapper lifetime coverage. M4 adds `tests/work-test/`, `tests/executor-test/`,
  and `tests/concurrency-test/`, the `DeferredIo`/`GatedIo` fixtures under
  `tests/support/`, inline/overload/cancellation replay coverage, and live
  executor poller wake. M5 adds `tests/observers-test/`, `tests/async-test/`,
  `FakeObserverBackend`, and `BlockingWakeBackend` under `tests/support/`, with
  deterministic phase, poll rearm/rollback, kqueue live poll, Windows IOCP
  NotSupported, typed send, race, stop, close-drain, mutation, and gated live
  wake coverage. M6 adds `tests/stream-test/` and `tests/tcp-test/` with
  `FakeStreamTransportState`, `FakeStreamBackend`, `stream_stubs.zig`
  (`support.UnsupportedStreamBackend`), and `socket_pair.zig` fixtures;
  TCP tests cover loopback lifecycle, per-kind ring capabilities and
  pre-acceptance fallback without replay, token namespace isolation and
  stale/forged rejection, readiness teardown rollback, synthetic no-OS-code and
  late partial cancellation progress, accepted-socket adoption/SIGPIPE
  safety/raw errno, UDP configure/local-endpoint raw failure capture and
  validation clearing, and Windows pre-bind validation/cancel/close drain. Local
  Linux Debug and ReleaseSafe runs verify the Linux and deterministic suites;
  native Windows x86_64 Zig 0.17.1 verification on commit d7e2e76 passed 528/567
  tests per suite with 39 skipped per suite in both modes, covering Windows IOCP
  stream/TCP/UDP and M8/M9 paths (see
  [TESTING.md](TESTING.md#local-verification-evidence) for central evidence and
  guard notes).
  M8 adds `tests/pipe-test/pipe_test.zig`, `tests/tty-test/tty_test.zig`, and
  `tests/platform-test/iocp_pipe_test.zig`, with named-pipe adoption/rejection
  coverage extended in `tests/platform-test/iocp_binding_test.zig`; local Linux
  runs cover pipe/Unix-socket and PTY behavior, while native Windows coverage uses
  IOCP named pipes and hermetic TTY tests without a physical console, and
  macOS/BSD M8 runtime suites run only on native kqueue targets. Kqueue stream,
  UDP, and pipe/TTY tests also run only on native kqueue targets. CI workflows are
  configured for native Linux, macOS, Windows, and FreeBSD x86_64 VM tests,
  locked Nix checks, and compile-only cross build/check targets including
  `arm-linux-musleabihf`; NetBSD, OpenBSD, and `arm-linux-musleabihf` remain
  compile-only and DragonFly is not compile-checked because its libc is
  unavailable in the verified toolchain. The M9 filesystem baseline
  and descriptor `fs_poll` are implemented; M10 adds the tree/transfer cases
  listed above plus
  `tests/fs-test/{copy_test,copy_hardening_test,fs_tree_test,tree_hardening_test}.zig`
  and `tests/fs-test/{fs_event_test,fs_event_hardening_test}.zig`;
  verification evidence, per-run counts, run IDs, and historical records live in
  [TESTING.md](TESTING.md#local-verification-evidence). M11 adds
  `tests/dns-test/{dns_test,dns_platform_test,dns_lifecycle_test}.zig`,
  `tests/random-test/random_test.zig`, and `tests/check-test/m11_surface_test.zig`;
  M13 adds `tests/simd-test/{differential_test,simd_cases}.zig`,
  `tests/perf-test/{perf_gate_test,perf_fixtures,perf_live_fixtures,linux_backend_test}.zig`,
  `tests/perf-test/{workloads,workload_*_helpers}.zig`,
  `tests/loop-test/kind_count_test.zig`,
  `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
  `tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig`, and
  `tests/support/{counting_allocator,fake_backends}.zig`, with benchmark harness
  and workload counterparts in `bench/{main,harness,simd_bench,parity}.zig`
  (external libxev/zio.ev competitor harnesses stay strictly external and are
  not copied into this repository); M13 verification at `2f7ff24` is
  recorded in TESTING.md with measured results in PERFORMANCE.md, and open
  external parity gaps remain documented before M17.
- `tests/<area>-test/`
  libuv: `test/test-*.c`, `test/benchmark-*.c`; libxev: inline `test` blocks
  across `src/` and `src/bench/`; zio: `src/ev/test/*.zig`, `src/ev/tests.zig`,
  `src/dns/test.zig`, `examples/`.
  Tempus: area-named test directories under `tests/<area>-test/`, including
  `tests/work-test/`, `tests/executor-test/`, `tests/concurrency-test/`,
  `tests/observers-test/`, `tests/async-test/`, `tests/stream-test/`,
  `tests/tcp-test/`, `tests/udp-test/`, `tests/pipe-test/`, `tests/tty-test/`,
  `tests/dns-test/`, `tests/random-test/`, `tests/process-test/`,
  `tests/signal-test/`, `tests/simd-test/`, and `tests/perf-test/`;
  deterministic fake backend and clock,
  loopbacks/pipes/self-owned children and self-owned signals only,
  boundary/error/cancel/close coverage, and no wall-clock or external network
  dependence. M12 adds `tests/support/{process_backend,fake_signal_backend}.zig`,
  `tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
  `process_race_test.zig`, `process_live_test.zig`,
  `process_live_platform_test.zig`, `process_signal_live_test.zig`,
  `process_kqueue_test.zig`, and `process_fixture.zig`,
  `tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
  and `tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`;
  verification evidence and historical records live in TESTING.md.

## Behavioral Comparisons

### Loop iteration and run modes

- libuv: `uv_run` has DEFAULT, ONCE, and NOWAIT modes; `docs/src/design.rst`
  lists timers before/after poll plus pending, idle, prepare, poll, check, close.
- libxev: `src/loop.zig` runs `no_wait`, `once`, `until_done`; each backend owns
  `Loop.run`, `stop`, `now`, `update_now`, and completion add/cancel.
- zio: `src/ev/loop.zig` has `run`, `stop`, `poll`, per-clock timer heaps,
  `LoopState`, and `LoopGroup`; its runtime layers coroutines and executors above.
- tempus: eight CODEBASE phases with cached monotonic time, `run_now`, bounded
  phase budgets, loop-thread-only callbacks, and M5 observer/async phase drivers;
  no coroutines or runtime.

### Handles, requests, completions, and rearm

- libuv: long-lived handles use init/close; short-lived requests close on
  completion or cancel; `docs/src/design.rst` gives thread and lifetime rules;
  `uv_cancel` is state-dependent.
- libxev: operations use a zeroable `Completion`; callbacks return
  `CallbackAction` (`disarm`/`rearm`); `src/watcher/` wraps completion setup.
- zio: operations are typed wrappers over `Completion` plus `Op` in
  `src/ev/completion.zig`, with intrusive zero-allocation queues, repeatable
  `loop.add`, explicit `cancel`, and `Group` structured concurrency.
- tempus: keeps libuv's handle/request split: handles own descriptors and close
  lifetime, one-shot requests own validation and results; both use stable caller
  memory, embedded links, one active submission, and deferred loop-thread delivery.

### Threading, executors, and backpressure

- libuv: global `src/threadpool.c` with default 4 threads and
  `UV_THREADPOOL_SIZE` override; file I/O, DNS, and `uv_queue_work` share it;
  documented as not thread-safe.
- libxev: optional library-owned `src/ThreadPool.zig` passed via loop options;
  blocking fallback fails without a pool; C API and thread-pool surface exist.
- zio: owns `src/ev/thread_pool.zig` plus coroutine runtime and `std.Io` adapter;
  blocking policy is runtime-owned.
- tempus: rejects global/library pools and environment config; binds
  caller-supplied `std.Io`/`std.Io.Threaded`; `std.Io.concurrent` uses explicit
  `concurrent_limit`; `error.ConcurrencyUnavailable` rejects before acceptance
  with no callback or loop block; `std.Io.async` never offloads loop work; workers
  never run callbacks.

### Backend selection and wake paths

- libuv: epoll/eventfd on Linux, kqueue on BSD/macOS, IOCP on Windows, and other
  pollers; Linux has optional io_uring file operations in `src/unix/linux.c`
  enabled by `UV_LOOP_USE_IO_URING_SQPOLL`, while network polling stays epoll and
  the threadpool remains the fs default.
- libxev: `src/backend.zig` picks a compile-time backend (`io_uring` Linux,
  `epoll` Android, kqueue BSD/macOS, `wasi_poll`, `iocp`); `src/dynamic.zig` adds
  runtime selection over `candidates()`; each backend wakes natively.
- zio: `zio_options.backend` compiles backend selection with a target default in
  `src/ev/backend.zig`; `src/ev/backends/linux.zig` selects io_uring with epoll
  fallback; others use kqueue, iocp, or poll.
- tempus: compile-time OS selection only. Linux picks once per loop at init via
  setup/opcode probes, auto-falling back to epoll/eventfd only for unavailable,
  blocked, or missing ring core cases; forced test selection fails typed if
  unavailable; no live switch, replay, vtable, or kernel-version assumption. Ring
  core capabilities are separate from per-kind socket capabilities; unsupported
  kinds report `NotSupported` without staging an SQE and TCP selects readiness
  before acceptance without replay. The ring owns direct supported socket/file
  SQEs, bounded SQ/CQ, fair drain, and terminal target CQE retention. This
  strengthens libuv's epoll core plus optional fs io_uring, libxev's static
  backend, and zio's io_uring/epoll switch.

### Timers, observers, and notification

- libuv: heap in `src/timer.c`/`src/heap-inl.h`; idle/prepare/check in
  loop-watcher; poll handles separate; async uses pipe or eventfd wake.
- libxev: `Timer` over backend timers (`src/watcher/timer.zig`, `src/heap.zig`,
  `timerfd`, io_uring timeouts); no idle/prepare/check; poll in stream/backends.
- zio: per-clock timer heaps; no idle/prepare/check; poll via `NetPoll`/`PipePoll`;
  async combines backend wake and loop async processing.
- tempus: one deadline min-heap with stored index merged with an intrusive
  zero-delay immediate FIFO (`src/loop/timer_fifo.zig`) under strict
  age-relative deadline/sequence ordering, allocation-free rearm, poll timeout
  from the earliest deadline across both structures, M5 idle/prepare/check/poll
  handles with bounded snapshots, generation-tagged poll tokens, persistent or
  one-shot rearm with retry/rollback, close cancel retry, typed cross-thread
  async send/wake with deferred bounded delivery, producer lifetime through
  close drain, and repeated observer callbacks allowed; Windows IOCP poll
  returns `error.NotSupported`.

### Streams, filesystem, DNS, process, and signals

- libuv has the broadest surface: streams, TCP, UDP, Unix sockets, pipes, TTY,
  fs, fs_poll, fs_event, DNS, random, process, signals, and utility modules
  (threads, synchronization, dynamic loading, metrics). Tempus targets the lean
  CODEBASE coverage and omits those utilities, fork helpers, dynamic loading,
  TLS, HTTP, and protocols.
- libxev focuses on loop and watcher primitives: TCP, UDP, File, Process, Timer,
  Async, and generic streams; it lacks DNS, random, signal, fs_event, and TTY.
  Tempus keeps libxev's backend/watcher organization and adds libuv categories
  plus caller-supplied `std.Io` work.
- zio's `ev` layer is completion-based with zero-allocation intrusive structures,
  broad net/file operations, and `Group` structured concurrency; higher layers add
  coroutines, runtime, synchronization, channels, and DNS. Tempus borrows
  completion observations and Linux fallback ideas but remains callback-based.
- Pipes and TTY: libuv has Unix/Windows pipes, named-pipe connect/listen, and a
  broad TTY surface with global SIGPIPE handling; libxev exposes generic streams
  and a PTY helper; zio keeps pipe creation and polling in `ev` with console/file
  behavior in its higher runtime layers. Tempus reuses its generic stream core
  and loop token driver for connected/adopted Unix sockets, anonymous pipes,
  Windows overlapped named pipes, and POSIX terminal streams; TTY/console controls
  are capability-gated with explicit `NotSupported`, and SIGPIPE is suppressed
  without process-global signal changes.
- Filesystem: libuv uses threadpool plus optional io_uring fs helpers; libxev has
  a File watcher with backend/pool fallback; zio has direct Linux/Windows paths
  with thread fallback. Tempus selects one pre-submit plan: direct ring
  reads/writes and sequenced positional `sendfile` chunks when ring read/write is
  supported, otherwise bounded caller concurrency for reads/writes and
  `readlink`/`realpath`/`walk`/`copyfile` (which always use the worker plan),
  with no replay or post-submit backend switch; worker `copyfile`/`sendfile`
  supports cooperative cancellation and coherent monotonic 64-bit `Progress` on
  32-bit targets such as `x86-linux-musl`; validates borrowed paths and
  capacities, preserves raw errors and path prefixes, validates reparse/dirent
  records, covers junction handling, and returns `NotSupported` where needed.
- DNS and entropy: libuv uses threadpool; libxev expects `std.Io` or external
  work; zio has a native resolver with thread fallback and executor CSPRNG;
  c-ares/c-ares is the DNS reference just like libuv, libxev, and zio, never
  copied, vendored, or linked. Tempus implements bounded caller-concurrency
  getaddrinfo/getnameinfo with caller capacity, POSIX libc/Windows wide Winsock
  flags, raw error mapping, early OS storage release, and deterministic seams,
  plus direct OS entropy fills (Linux `getrandom`, BSD/macOS `getentropy`,
  Windows `BCryptGenRandom`) with caller buffers, chunked partial progress,
  `EntropyUnavailable` raw failures, and deterministic seams. DNS covers
  IPv4/IPv6 only and omits canonname, resolver config, DNS records, and
  IDNA/punycode; active lookups cannot be cancelled.
- Process and signals: libuv has native watchers; libxev only waits on an existing
  process/job and has no signal watcher; zio layers waits on its runtime. Tempus
  implements M12 spawn/adopt/kill/exit with portable process watches over
  Linux pidfd/epoll/io_uring, kqueue `EVFILT_PROC`, Windows bounded executor
  waits, and remaining POSIX bounded waits; signal watchers use Linux signalfd
  (with Linux process-scope executor fallback), kqueue `EVFILT.SIGNAL` with a
  disposition guard, and Windows console control handlers. Callbacks run only
  on the loop thread in the completion phase; spawned children are owned while
  active with bounded cancel/close cleanup that retains a CleanupRecord
  (PID/HANDLE/failure) when exhausted for retry_cleanup or take_cleanup
  recovery; adopted children remain caller-owned (Windows duplicates a borrowed
  handle); unsupported kinds/plans return `NotSupported`. Verified at `2e9b0b1`
  (evidence in TESTING.md; `macos-15` ARM runtime unclaimed).

### Cancellation, close, buffers, and errors

- libuv: `uv_cancel` succeeds only for removable queued work and otherwise
  reports busy; `uv_close` callback follows handle close; fs and DNS requests need
  cleanup; errors are negative codes formatted with `uv_strerror`.
- libxev: backends expose cancel and close; callbacks arm/disarm completion;
  backend error sets are unified through `src/main.zig`.
- zio: `Loop.cancel` and per-operation cancel cooperate with completion state;
  operations return `Cancelable`/`Canceled` outcomes and typed OS errors.
- tempus: cancellation is best-effort and explicit (success, `Busy`, or already
  completed); explicit operation cancellation uses a distinct caller-owned cancel
  request whose callback runs once after the target callback and before handle
  release and close; accepted request callbacks run exactly once; close rejects
  new work, drains pending operations, closes descriptors once after backend
  references end, then invokes close callbacks; buffers stay borrowed through
  callback even after cancel; accepted stream cancellation suppresses suffix
  resubmission and late partial write progress settles once as `Canceled` while
  retaining the accepted prefix; synthetic stream cancellations without a
  backend completion leave the raw OS code unset (`OsDomain.none`, value 0),
  while explicit `loop.cancel_operation` and backend cancellation completions
  preserve raw codes such as `ECANCELED` or 995; M11 DNS/entropy queued cancel
  settles as `Canceled` with `OsDomain.none` without running the worker, active
  blocking work returns `Busy` and completes normally, and executor shutdown
  drains accepted requests to a once-only `Canceled` callback; M12 process
  cancel and close use bounded terminate/reap cleanup rather than guaranteed
  termination: normal cancel settles once as `Canceled` with no raw code after
  reap and adopted cancel/close only relinquishes the watch, while exhausted
  cleanup retains the native PID/HANDLE and preserved failure for
  `cleanup_record`, `retry_cleanup`, or `take_cleanup` recovery; signal stop/close
  drains native cancellation (and executor fallback workers) before close
  callbacks without invoking callbacks from handlers or workers; errors are typed
  with raw OS codes preserved separately; capacities are validated before
  acceptance.

### Data layout, allocation, and performance

- libuv: C structs, queue macros, heap, per-request allocation helpers, internal
  threadpool queues, and `docs/src/metrics.rst`; benchmarks are `test/benchmark-*.c`.
- libxev: zeroable completions, intrusive queue/heap helpers with no per-request
  allocation, and a library-owned pool; benchmarks are `src/bench/*.zig`.
- zio: zero-allocation intrusive structures in `src/ev/queue.zig`, `heap.zig`,
  `buf.zig`, and `completion.zig`; coroutine stacks/pools live in `src/coro/`;
  tests are `src/ev/test/*.zig`.
- tempus: targets zero Tempus allocations per accepted request (caller-supplied
  `std.Io` futures may allocate internally), hot/cold contiguous arrays with
  generation counters and comptime offset assertions, pure transitions with
  explicit effects, scalar-oracle-first SIMD behind comptime `@Vector` gates with
  differential tests before benchmarks, and external isolated parity harnesses
  against pinned libxev and zio; no speed claim before measurement. M13
  implements `src/core/simd.zig`, `src/core/layout.zig`,
  `src/stream/{simd,stream_dispatch}.zig`, `src/network/udp/simd.zig`,
  `src/loop/{metrics,lifecycle}.zig`, and `bench/*.zig` (zero-dependency
  ReleaseSafe suite via `zig build bench`), and records measured results with
  zero post-init Tempus allocations plus the open Global Parity Gate in
  PERFORMANCE.md. The M14 diagnostic rerun recorded separate whole-process
  `strace` counts but failed at least one threshold on every
  Tempus-versus-reference row on that host and does not replace M13 evidence.
  Competitor harnesses (`libxev` `a8090ddf`, `lalinsky/zio` `732606d7`) are
  strictly external and never vendored or linked; pinned libxev epoll timed out
  on canceled fd completions, and `zio.ev` `close_drain` uses completion
  cancellation without handle-close callbacks.

### Public surface, utility boundary, and non-goals

- libuv: C ABI via `include/uv.h`, platform headers, thread/sync/barrier wrappers,
  dynamic loading, proctitle, metrics, and a broad utility library.
- libxev: Zig module plus `src/c_api.zig` and `include/xev.h` C API, dynamic
  backend facade, library ThreadPool, queue/heap helpers, website docs, man pages.
- zio: full async runtime and `std.Io` implementation, coroutines, sync
  primitives, channels, DNS resolver, runtime options/metrics, and examples.
- tempus: pure Zig 0.17.1 module: no C ABI or compatibility headers, no runtime
  backend dispatch, no second pool or environment config, no thread,
  synchronization, buffer, queue, or allocator wrappers, and no TLS, HTTP,
  protocols, fork helper, or dynamic loading. Unavailable platform features
  return typed `NotSupported` rather than silently emulating different semantics.

M16 revisits the completion, executor and Async entries above. Compare libuv's done queue, libxev's
queue and zio's LoopGroup for behavior only. Keep staging and task adapters specific to loop lifetimes
and sharding in a caller example. M17 owns the pinned uWebZockets migration in [TODO.md](TODO.md).

## Using This Map for a Change

1. Find the matching tempus path in the [CODEBASE.md](CODEBASE.md) layout table and
   open its entry here.
2. Read cited files at the pinned commit in each relevant reference; use the
   snapshots above, not unpinned branches.
3. Separate semantic requirements from implementation tactics; record tempus
   differences in CODEBASE or this document instead of copying upstream code.
4. Write the deterministic failing test first under the matching `tests/<area>-test/`
   path, then make the minimal original Zig change and rerun Debug and ReleaseSafe.
5. Update pins and comparison rows only in a scoped documentation change; never
   add a reference repository as a dependency.
