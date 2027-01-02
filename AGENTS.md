# Repository Guidelines

## Project

tempus is a lightweight, cross-platform asynchronous I/O library written in Zig
0.17.1. M0-M13 are implemented and verified, and the M14 hardening tree is
merged (PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark
scripts and package validation); PR #76 passed all 31 hosted checks. Merged
PR #82-#89 add cache-line-isolated `WakeGate` wake gating, Linux io_uring
in-ring wake drain, kqueue/IOCP parity, the ReleaseFast comparison runner and
charts, and `.github/workflows/bench-compare.yml`; historical live run
`53169994833` passed both compare and refresh jobs and PR #89 merged the
refreshed files at `d84a213` (workflow evidence only, not a parity pass).
Merged PR #92 (`82207c0`), #93 (`df271ba`), #95 (`4a333f3`), #94 (`d811174`),
and #96 (`07c173b`) add the benchmark RSS capacity profile and init-memory
attribution, pinned zix TCP/UDP comparison harness, persistent Linux epoll
stream registration, Linux io_uring slot/cancel polish with optional-feature
benchmarks, and Priority 1 wake-path diagnostics and scan fast paths; each
recorded 31 checks passed and 2 skipped on its final head. Run `53260651276`
at `07c173b` passed both compare and refresh jobs, and PR #97 (`a6145b9`,
`[skip ci]`) merged the refreshed `bench/README.md` and charts, verified with
`report.py --check` on the downloaded artifact. Per-run verification evidence,
merged PR results, and historical `/bench` runs live in
[TESTING.md](TESTING.md); measured results and open parity gaps live in
[PERFORMANCE.md](PERFORMANCE.md); gates live in [TODO.md](TODO.md). `0.1.0` is
unreleased. The Global Parity Gate remains open before M17; the M14 native Linux
diagnostic rerun recorded separate whole-process `strace` counts and failed at
least one threshold on every Tempus-versus-reference row on that host, but is
diagnostic only and does not replace the M13 record, and the final hosted
`ubuntu-24.04` ReleaseFast comparison (`a6145b9`, AMD EPYC 9V74 host) still
shows open `async_wake` throughput/latency and Peak RSS gaps. M15 is policy-gated; M16,
examples, and M17 downstream migration remain planned or deferred.
Linux Debug and
ReleaseSafe runs cover the stream core, deterministic capability/fallback/token
and teardown cases, loopback TCP and UDP, pipe/TTY lifecycle, filesystem
baseline operations and plans, tree/transfer plans and hardening, `FsPoll`
readiness/update/stop/close drain, native `fs_event`
delivery/rearm/stop/cancellation/revocation/close drain, M11 DNS/entropy seams
and native paths, M13 SIMD/layout/metrics/backend-parity cases, and the
wake-gate and comparison-validator cases. Kqueue
stream, UDP, and pipe/TTY tests run only on native kqueue targets. CI workflows
are configured for hosted Linux (x86_64 and arm64), macOS (Intel and arm64),
Windows, a FreeBSD x86_64 VM, locked Nix checks, and 21 compile-only cross
build/check targets including `arm-linux-musleabihf`; PR #76 passed all 31
hosted checks.
Implemented paths include `build.zig`, `build.zig.zon`, the `tempus` module and
static library, the public error surface in `src/root.zig` and `src/core/error.zig`, the M1
loop and lifecycle modules in `src/loop/loop.zig`, `src/loop/config.zig`,
`src/loop/handles.zig`, `src/loop/close.zig`, `src/loop/ops.zig`,
`src/core/handle.zig`, `src/core/request.zig`, `src/core/completion.zig`,
`src/loop/timer.zig`, and `src/loop/timer_fifo.zig`, the M5 observer/async
modules in
`src/loop/observers.zig` and `src/loop/async.zig` with loop phase drivers
`src/loop/drive.zig`, `src/loop/snapshot.zig`, `src/loop/observers_driver.zig`,
`src/loop/poll_rearm.zig`, `src/loop/async_driver.zig`,
`src/loop/fs_event_driver.zig`, and `src/loop/fs_event_driver/token.zig`, the M2 platform layer
in `src/platform/platform.zig`, `src/platform/contract.zig`,
`src/platform/posix.zig`, `src/platform/posix/net.zig`, `src/platform/socket.zig`,
`src/platform/datagram.zig`, `src/platform/epoll.zig`, `src/platform/io_uring.zig`,
`src/platform/io_uring/sys.zig`, `src/platform/io_uring/datagram.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`,
`src/platform/fs.zig`, `src/platform/fs/{types,transfer,posix,windows}.zig`,
`src/platform/fs/posix/{common,path,tree,transfer}.zig`,
`src/platform/fs_event.zig` and `src/platform/fs_event/{types,linux,kqueue,windows}.zig`,
`src/filesystem/fs_event.zig`,
`src/platform/fs/windows/{common,path,tree,transfer,nt_path}.zig`, the M11 DNS and OS entropy
modules in `src/network/dns.zig`, `src/platform/dns.zig`,
`src/platform/dns/{types,posix,windows}.zig`, `src/random/random.zig`, and
`src/platform/random.zig`, the shared `FsPoll` readiness handle in
`src/loop/observers.zig` and `src/filesystem/fs.zig`,
and `src/platform/linux.zig`, the M3 backends in `src/platform/kqueue.zig`,
`src/platform/kqueue/types.zig`, `src/platform/windows.zig`,
`src/platform/windows/sys.zig`, `src/platform/windows/net.zig`,
`src/platform/windows/winsock_startup.zig`, and
`src/platform/windows/datagram.zig`, the M6 loop
socket driver in `src/loop/stream_driver.zig`,
`src/loop/stream_driver/types.zig`, and `src/loop/stream_driver/liveness.zig`,
the M4 executor in `src/executor/work.zig`,
`src/executor/executor.zig`, and `src/executor/state.zig` with loop ops
rollback/cancel helpers and `LinuxExecutor`/`KqueueExecutor`/`WindowsExecutor`
aliases, the M9 filesystem baseline and M10 transfer modules in
`src/filesystem/{fs,admission,sendfile,worker}.zig`, and
the M6 generic stream core in `src/stream/stream.zig` with request
types in `src/stream/requests.zig`, race-aware admission in
`src/stream/admission.zig`, comptime transport hooks, one active read, bounded
FIFO write queues that retain the head and resubmit only unsent suffix bytes
across partial progress until one cumulative terminal callback, shutdown
ordering, cancellation, and asynchronous close drain; M13 adds `src/core/simd.zig`,
`src/core/layout.zig`, `src/stream/simd.zig`, `src/stream/stream_dispatch.zig`,
`src/network/udp/simd.zig`, `src/loop/metrics.zig`, `src/loop/lifecycle.zig`,
`src/platform/io_uring/ops.zig`, `src/platform/linux/stream_ops.zig`, and the
zero-dependency `bench/{main,harness,simd_bench,parity}.zig` suite wired via
`zig build bench`. Timers merge the deadline min-heap with an intrusive
immediate FIFO in `src/loop/timer_fifo.zig`: FIFO append, detach, front, and
pop are O(1), heap operations are O(log n), and both share a strict
age-relative deadline/sequence order. Merged PR #82-#89 add
`src/platform/wake_gate.zig` (`WakeGate`, `WakeMetrics`, `WakeHint`,
cache-line-isolated records with `.seq_cst` RMW transitions, exposed through
`src/platform/platform.zig`), isolated `async_wake_hint` in `src/loop/loop.zig`,
and wake-gate integration in Linux epoll and io_uring (init-probe `WakeMode`
choosing in-ring `IORING_OP_READ` wake drain or `POLL_ADD` fallback on
`-EAGAIN`, heap-stable `wake_buf` freed after `cleanup_in_flight()` and
`ring.deinit()`), kqueue via `src/platform/kqueue/{events,wake}.zig`, and IOCP
via `src/platform/windows/{readiness,wake}.zig`. `build.zig` adds
`-Dbench-optimize=safe|fast` (default `safe`) and a separate `bench-install`
step without changing `build.zig.zon`; `bench/diagnostics/{phase,producer,gate,variants}.zig`
behind `zig build diagnostics` (`-Ddiagnostics-optimize`, default `fast`) hold
opt-in phase/producer/gate attribution and controlled-variant drivers, compiled
by `zig build check` on Linux targets, with guarded producer hooks compiled out
of normal builds; ReleaseFast comparison tooling lives in
`scripts/bench_compare/*` with pinned external harnesses under
`scripts/bench_compare/harnesses/` (including pinned zix TCP/UDP harnesses),
unittest modules `scripts/test_bench_compare_{release,report,workflow,zix}.py`,
generated `bench/README.md` with charts in `bench/charts/*.svg`, and
`.github/workflows/bench-compare.yml`.

TCP lives in `src/network/tcp/{tcp,listener,transport,requests}.zig`: listen,
accept, connect, read, write, shutdown,
caller-owned stable accept/connect requests, bounded accept queues, socket
adoption, typed errors with raw OS codes, and asynchronous close drain. UDP
lives in `src/network/udp/udp.zig` with request wrappers in
`src/network/udp/requests.zig`: bind, send, and one active receive per socket
state, caller-owned endpoint and buffer validation, source endpoint, message
length, and truncation visibility, stable native msghdr/iovec or WSABUF/source
storage owned by the caller request until the terminal callback, direct Linux
sendmsg/recvmsg SQEs where independently probed, one-shot readiness fallback
without replay, and cancellation/close drain. Windows uses overlapped
WSARecvFrom/WSASendTo and reports `WSAEMSGSIZE` as truncation from synchronous or
deferred completion; epoll uses persistent edge registration for stream/UDP
sockets and kqueue uses one-shot nonblocking recvmsg with EAGAIN rearm, passing
input `MSG_TRUNC` on Linux only so other POSIX targets report copied length
with truncation. Async send/receive completions and cancellation preserve
typed errors and raw OS codes. Synchronous UDP setup, bind, and local-endpoint
failures preserve typed signatures and expose the captured raw OS failure through
the UDP socket, captured before cleanup with no raw failure for validation. The
driver exposes disjoint observer/operation/stream token namespaces with isolated
generations and a separate stream wait flag. Linux exposes ring core
capabilities (poll_add, timeout, async_cancel, read/write) separately from
per-kind socket capabilities (accept, connect, send/recv, sendmsg/recvmsg): supported kinds use
direct io_uring SQEs, and an unsupported kind selects readiness before
acceptance with no replay or staged SQE; Linux epoll uses persistent edge
registration for stream sockets and listeners, while kqueue uses one-shot
readiness with nonblocking syscalls, EAGAIN rearm, and `SO_ERROR` connect
checks. Windows
uses overlapped AcceptEx/ConnectEx and send/recv, validates accept state,
address length, and extension probes before binding so pre-bind rejections leave
the BoundSocket wrapper unbound and rebindable, and keeps slots and accepted
sockets live until the matching completion packet. Accepted cancellation stops
suffix resubmission, and late partial write progress after an accepted cancel
settles once as `Canceled` while retaining the accepted prefix. Stream
cancellations synthesized without a backend OS completion report `Canceled` with
no OS code (`OsDomain.none`, value 0); backend cancellations and explicit
`loop.cancel_operation` preserve raw OS codes such as `ECANCELED` or 995. POSIX accepted
sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where available; send paths
suppress SIGPIPE with `MSG_NOSIGNAL` where available, and setup failures keep
typed errors plus raw errno. Current limits are IPv4 endpoints only, fixed queue
and slot bounds returning `QueueFull`, no live backend switch or replay, no
Windows readiness stream fallback (`NotSupported`), `NotSupported` on 32-bit
kqueue generation user data, and opt-in multishot/registered buffers disabled by
default. Optional multishot/registered paths remain backend-level, are not wired
into `stream_driver`, TCP, or UDP adapters, and registered fixed I/O covers
`READ_FIXED`/`WRITE_FIXED` pipe operations only; pipe/observer/non-epoll paths
keep one-shot or overlapped readiness. M5 supports persistent descriptor poll on Linux epoll and kqueue,
one-shot rearm on Linux io_uring, and returns `error.NotSupported` for Windows
IOCP poll; `Async.send` is thread-safe and returns typed
`Closing`/`Busy`/`QueueFull` outcomes, with close waiting for in-flight senders
before its once-only callback. Loop optional ops expose `submit_read` plus
compile-time optional `submit_write` for bound or handle-less file requests,
with matching standalone cancellation and unchanged handle-required `watch_fd`
validation; standalone ownership is loop-bound through rollback, cancellation,
and callback, and duplicate admission rejects pending cancel requests. Linux
io_uring routes direct read/write SQEs with borrowed buffers and terminal CQEs,
read-only backends compile and return `NotSupported` before acceptance, and
forced epoll rejects direct writes after rolling back its reservation.

Pipes and TTY live in `src/stream/pipe.zig` and `src/stream/tty.zig` over the
generic stream core and loop token driver. Connected or adopted Unix socket
descriptors and anonymous pipe ends support read, bounded FIFO write with
`QueueFull`, EOF, raw errors, cancellation, asynchronous close drain, and
descriptor adoption; Unix sockets support half-close shutdown, while anonymous
pipe ends reject shutdown with `NotSupported`. POSIX descriptors use one-shot
readiness through epoll, kqueue, or io_uring poll EAGAIN rearm with no direct
pipe SQE or replay; Unix sockets keep `MSG_NOSIGNAL`/`SO_NOSIGPIPE` where
available, macOS/NetBSD use per-descriptor `F_SETNOSIGPIPE`, and Linux or
FreeBSD/OpenBSD use per-thread signal masking without process-global changes.
Linux preserves pre-existing pending SIGPIPE, consumes only a newly generated
pending signal with bounded interrupted-wait retries, selects the time64
`rt_sigtimedwait_time64` syscall where the legacy call is unavailable, and
checks mask restoration; FreeBSD/OpenBSD use `pthread_sigmask`, `sigpending`,
and `sigwait`, and targets with no supported mechanism reject writes with
`NotSupported` instead of falling back to an unsafe raw write. Windows adopts
only overlapped named pipe handles through `BoundHandle` and IOCP handle slots
and rejects synchronous anonymous handles with `NotSupported`; pipe writes map
immediate and deferred broken-write completions to `BrokenPipe` with the raw
Windows code, while reads map EOF to `EndOfStream` with the exact raw code.
`src/platform/pipe.zig`, `src/platform/tty.zig`,
`src/platform/windows/pipe.zig`, and `src/platform/windows/stream.zig` hold the
descriptor, handle, console, and capability helpers. TTY terminal streams
provide POSIX termios and split window-size query/resize capability flags with
non-terminal `ENOTTY` controls returning `NotSupported`; on Linux, termios
query/set issues the native kernel ioctl with the kernel layout and bounded
`EINTR` retries instead of the libc userspace layout that can differ once libc
is linked for DNS/entropy. Native pseudo-terminal
creation covers Linux and the POSIX kqueue targets used by hermetic tests.
Windows console wrappers assert their native ABI, widen signed window bounds
before u16 validation, expose mode and window query capability checks, and
return explicit `NotSupported` for resize and async console stream reads and
writes. Non-terminal descriptors are rejected instead of emulated.

Filesystem requests in `src/filesystem/fs.zig` select one plan before submission:
Linux io_uring direct loop reads and writes when ring read/write is selected,
otherwise bounded caller-supplied executor work for reads, writes, open, close,
stat, access, chmod, chown, utime, link, mkdir, rename, and unlink.
`readlink`, `realpath`, `walk`, and `copyfile` always select the bounded worker
plan before submission. `sendfile` selects sequenced positional direct
`io_uring` alternating read/write chunks when ring read/write is supported and
otherwise selects the bounded worker plan; one plan is preselected before
submission with no replay or post-submit backend switch. Worker
`copyfile`/`sendfile` supports cooperative cancellation and coherent, monotonic
64-bit `Progress` published through tagged 32-bit slots safe on 32-bit targets
such as `x86-linux-musl`.
Platform helpers in `src/platform/fs.zig` and `src/platform/fs/`
preserve raw OS errors, borrow paths, buffers, and output storage until loop
callbacks, validate permission modes to 0o7777 before submission, report
`BufferTooSmall` for zero-capacity reads, and return `NotSupported` only where
unavailable such as Windows chown. Windows access probes requested
read/write/execute ACL rights through CreateFileW and maps the owner-write bit
to FILE_ATTRIBUTE_READONLY for chmod. Windows path hardening preserves final
path prefixes, converts long paths and split UTF-16 surrogate boundaries, and
validates reparse record length and unit fields; Linux dirent records reject
misaligned, short, or oversized records. Tree tests cover Windows junction
readlink/realpath, walk non-descent, copyfile alias rejection, and cleanup.
Shutdown drains accepted worker work, and direct admission handles concurrent
cancellation without rejecting a pending callback. `FsPoll` reuses the M5 poll registry and driver with the `.fs_poll`
handle kind for caller-borrowed pollable descriptors, supports interest update,
stop, stale-token rejection, no inline callbacks, one-shot cancel/close drain,
bounded registration and handle capacity, and zero per-request Tempus allocation;
it does not poll paths or own descriptors. Poll and `FsPoll` share one per-loop
descriptor registry: duplicate active descriptors across either kind return
`AlreadyExists` before backend side effects, and stop or close releases the
descriptor for reuse. Failed interest updates preserve the old interest;
one-shot updates that canceled their old token publish a fresh generation and
restore or retry only the old interest, preventing stale delivery or drain
leaks. Windows IOCP returns `NotSupported` from `fs_poll_start`; path polling is not
included. Native `fs_event` uses Linux inotify through epoll or io_uring
readiness, kqueue vnode events on BSD/macOS, and Windows overlapped
ReadDirectoryChangesW with IOCP cancel/drain. Path preparation runs on the
caller-supplied bounded executor and touches only caller state; backend
registration runs on the loop in the completion phase, and pending starts drain
on stop/close. Caller paths, event buffers, and the per-watcher name scratch stay
in caller storage. Events expose create, delete, modify, rename, attrib, revoked,
and overflow flags with platform differences: Linux maps inotify masks and
suppresses `IN_IGNORED`-only records, kqueue maps vnode notes, and Windows maps
create/delete/modify/rename and reports overflow for notify-enum-dir.
`recursive` is supported only on Windows, and Windows rejects file watches.
Callbacks run only on the loop thread in the completion phase, never from poll or
a worker. Rearm uses generation-tagged observer tokens in
`src/loop/fs_event_driver/token.zig`, terminal revocation runs through
`finish_terminal` cleanup, and Linux maps only known inotify flags so terminal
records carrying unmapped bits such as `IN_ISDIR` do not emit spurious
empty-flag events. Windows validates `max_transfer_len` and parses
`FILE_NOTIFY_INFORMATION` records with overflow-safe bounds. Stale events are
ignored, failures preserve raw OS codes, stop/close drain asynchronous backend
cancel, and unsupported watchers return `NotSupported` before acceptance.

DNS and OS entropy live in `src/network/dns.zig`, `src/random/random.zig`,
`src/platform/dns.zig`, `src/platform/dns/{types,posix,windows}.zig`, and
`src/platform/random.zig`. `DnsType(Loop)` and `RandomType(Loop)` bind
caller-owned loop and matching executor storage with `init_in_place`; no
allocation occurs, and deterministic seams `DnsTypeWith`/`RandomTypeWith`
replace only the worker-side native calls. Requests are caller-owned with an
embedded handle-less `Work` first, one active submission, and reusable storage
only after the callback. Host/service names, result address capacity, nameinfo
output buffers, and entropy buffers stay borrowed until the loop-thread
completion callback; callbacks run once in the completions phase, never inline.
All lookups and entropy fills run on the caller-supplied bounded executor;
saturation returns `ConcurrencyUnavailable` before acceptance with the request
idle and no callback. `getaddrinfo` validates nonempty host (up to 255 bytes),
service (up to 64 bytes), no interior NUL, and UTF-8, and requires nonempty
address capacity; `getnameinfo` validates an IPv4/IPv6 address and nonempty
output buffers no larger than `maxInt(u32)`. Options map family, socket type,
protocol, numeric host/service, passive lookup, and the nameinfo no-FQDN,
name-required, and dgram flags. Native addrinfo storage is copied into caller
capacity and freed on the worker before completion; insufficient capacity is
`BufferTooSmall` (with no OS code for local copy overflow, raw EAI/WSA code for
OS overflow), POSIX maps EAI families to typed errors (including
`EAI_SERVICE`/family/type/protocol to `NotSupported`, `BADFLAGS`/`BADHINTS` to
`InvalidArgument`, and `EAI_SYSTEM` through captured errno) while preserving the
signed EAI bit pattern, and Windows maps WSA codes (including 8 and 10055 to
`OutOfMemory`) with WSAStartup/WSACleanup per lookup. POSIX libc provides
`getaddrinfo`/`getnameinfo`; Windows uses wide `GetAddrInfoW`/`GetNameInfoW`
with UTF-8/UTF-16 conversion. Both nameinfo paths resolve into bounded worker
scratch (`NI_MAXHOST`/`NI_MAXSERV` or wide equivalents), then enforce caller
capacity including the trailing NUL after the successful OS lookup, so a short
caller buffer is a raw-code-free `BufferTooSmall` and genuine `EAI_MEMORY` stays
`OutOfMemory`. Supported families are IPv4/IPv6 only; there is
no canonname, resolver configuration, DNS record API, IDNA/punycode handling,
or active-lookup cancellation. Entropy uses Linux `getrandom`, BSD/macOS
`getentropy` in 256-byte chunks, and Windows `BCryptGenRandom`; failures map to
`EntropyUnavailable` with the raw OS code preserved, unsupported targets return
`NotSupported`, and zero-length fills complete as progress 0. Explicit
`cancel` accepts queued cancellation as `Canceled` with `OsDomain.none` value 0
without running the worker, reports `Busy` for active blocking work, and
executor shutdown drains accepted requests to a once-only `Canceled` callback
without raw OS code. `build.zig` links libc on POSIX targets for DNS/entropy and
links `ws2_32` and `bcrypt` on Windows. Verification evidence and historical records
live in TESTING.md.

Process and signal watchers are implemented in `src/process/{process,handle,driver,delivery,signal}.zig`,
loop drivers `src/loop/process_driver.zig`, `src/loop/process_driver/token.zig`,
`src/loop/signal_driver.zig`, `src/loop/signal_driver/{token,fallback}.zig`,
platform facades and backends `src/platform/process.zig`,
`src/platform/process/{types,posix,linux,kqueue,windows}.zig`,
`src/platform/signal.zig`,
`src/platform/signal/{types,linux,linux_owner,kqueue,windows,fallback}.zig`, and
`src/platform/kqueue/signal.zig`. `ProcessType`/`ProcessTypeWith` and
`SignalType`/`SignalTypeWith` bind caller-owned loop and matching executor
storage; `Process` and `Signal` are caller-owned handles whose callbacks run
only on the loop thread in the completion phase. Spawned children are Tempus-owned
while active, but cancel/close cleanup is bounded and termination is not
guaranteed: on exhaustion (including executor shutdown), Tempus retains the
native PID or Windows `HANDLE` plus preserved typed failure for caller recovery
through `cleanup_record()`, driver `retry_cleanup` (`CleanupOutcome` pending,
reaped, or failure), or driver `take_cleanup` (transfers retained OS ownership
to the caller), with root aliases `ProcessCleanup` and `ProcessCleanupOutcome`;
keep `Process` storage alive until resolved or taken, including after a retained
close; while exhausted `spawn`/`adopt` reject `Busy` on an open handle
(`Closing` while closing, and `InvalidArgument` once close completes and
unregisters the handle). Adopted children
remain caller-owned (POSIX requires default `SIGCHLD` without `SA_NOCLDWAIT`
for exclusive reaping; Windows duplicates a borrowed process `HANDLE` and closes
only its duplicate). Linux uses pidfd readiness and signalfd with bounded
executor fallback for waits and process-scope signals, kqueue uses
`EVFILT_PROC`/`EVFILT.SIGNAL` filters with a disposition guard, sleep-free
raw-`ESRCH` registration-miss recovery with `worker_wait` handoff, and bounded
`max_cancel_attempts = 8` teardown with `force_unregister` slot release, and
Windows uses bounded executor process waits
and a bounded console control handler registry. Signal scope defaults to the platform
default (`auto`: thread on Linux, process on kqueue and Windows; non-Linux
explicit `thread` scope and executor plans return `NotSupported`). Linux
thread-scope masks own only the watched bit, one process-wide Linux ownership
registry rejects duplicate native or executor watchers for a signal before
acceptance, and callers quiesce senders across start and teardown while process
scope requires caller preblocking on every thread. Observer tokens reserve
exclusive markers for fs_event (bit 31), process
(bit 30), and signal (bit 29). Limits include no stdio pipes, environment,
working directory, process groups/sessions, detached mode, shell lookup, or
public fork helper, no POSIX signal handler installation API or arbitrary
signal numbers, 32-bit kqueue `NotSupported`, and no Windows executor signal
fallback. See CODEBASE.md for contracts and TESTING.md for verification status.

Tests under `tests/` include `tests/check-test/layout_test.zig`,
`tests/check-test/style_test.zig`, `tests/observers-test/`, `tests/async-test/`,
`tests/stream-test/{stream,cancel_race,write_progress}_test.zig`,
`tests/tcp-test/{tcp,tcp_refusal,stream_capability,stream_fallback,stream_teardown,token_routing}_test.zig`,
`tests/udp-test/{udp,udp_deterministic,udp_deterministic_lifecycle,udp_ring_capability}_test.zig`,
`tests/pipe-test/{pipe,readiness,sigpipe}_test.zig`, `tests/tty-test/tty_test.zig`,
`tests/fs-test/{fs,fs_admission,fs_plan,fs_poll,fs_poll_update}_test.zig`,
`tests/fs-test/{fs_tree,tree_hardening,copy,copy_hardening,fs_event,fs_event_hardening}_test.zig`,
`tests/fs-test/{copy_fixture,direct_cases,live_cases,fs_event_live_cases}.zig`,
`tests/platform-test/{iocp_stream,iocp_udp,iocp_pipe,iocp_binding,iocp_fs_event,socket}_test.zig`,
`tests/platform-test/{winsock_startup,kqueue_fs_event}_test.zig`,
`tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases}.zig`,
`tests/platform-test/fs_event_windows_protocol_cases.zig`,
`tests/dns-test/{dns_test,dns_platform_test,dns_lifecycle_test}.zig`,
`tests/random-test/random_test.zig`,
`tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
`process_race_test.zig`, `process_live_test.zig`, `process_live_platform_test.zig`,
`process_signal_live_test.zig`, `process_kqueue_test.zig`, and
`process_fixture.zig`,
`tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
`tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`,
`tests/support/{process_backend,fake_signal_backend}.zig`,
`tests/check-test/m11_surface_test.zig`, `tests/work-test/`,
`tests/executor-test/`, `tests/concurrency-test/`,
`tests/loop-test/{ops_admission,ops_write,standalone_ops,kind_count}_test.zig`,
`tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
`tests/simd-test/{differential_test,simd_cases}.zig`,
`tests/perf-test/{perf_gate_test,perf_fixtures,perf_live_fixtures,linux_backend_test,linux_async_controls_test}.zig`,
`tests/perf-test/{workloads,workload_core_helpers,workload_helpers}.zig`,
`tests/perf-test/{workload_lifecycle_helpers,workload_tcp_helpers,workload_udp_helpers}.zig`,
`tests/platform-test/{wake_gate,epoll_wake_gate,io_uring_wake_gate,kqueue_wake_gate,iocp_wake_gate}_test.zig`,
`tests/perf-test/perf_validator_gate_test.zig`,
`tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig`, and fixtures
`tests/support/{deferred_io,gated_io,observer_backend,blocking_wake_backend}.zig`,
`tests/support/{ops_write_backend,stream_transport,stream_fixture}.zig`,
`tests/support/{fs_event_backend,fs_tree_fixture,fs_tree_seams}.zig`,
`tests/support/{counting_allocator,fake_backends}.zig`, and platform,
contract, and live OS-backend
wake suites. Fixtures also include `fake_stream_backend.zig`, `stream_stubs.zig`
(`support.UnsupportedStreamBackend`), and `socket_pair.zig` for TCP and UDP driver
and readiness tests. Remaining planned paths
are grouped under `src/c_api/`, with M16 adapters and experiments under
`src/loop/` and examples; no empty stub files exist. M14 adds
`tests/stress-test/cancellation_close_stress_test.zig`,
`tests/contract-test/platform_parity_test.zig`, `tests/support/tcp_session.zig`,
`tests/perf-test/{validator,validator_cases,perf_gate_helpers}.zig`, and
developer-only Python 3 standard-library scripts `scripts/verify_release.py`,
`scripts/bench_authorize.py`, and `scripts/bench_report.py` with unittest tests
under `scripts/`; those scripts and tests are excluded from package fetch and
not needed to build the library or run `zig build test`. Merged PR #77 adds
bounded sparse scans and pending stream/completion liveness tracking in
`src/loop/stream_driver/liveness.zig` and
`tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
with `tests/check-test/layout_test.zig` entries. Merged PR #82-#89 add
wake-gate tests under `tests/platform-test/`, `tests/perf-test/perf_validator_gate_test.zig`,
comparison scripts `scripts/bench_compare/*` and harnesses
`scripts/bench_compare/harnesses/*`, unittest modules
`scripts/test_bench_compare_{release,report,workflow,zix}.py`, `bench/README.md`,
`bench/charts/*.svg`, and `.github/workflows/bench-compare.yml`; historical
live run `53169994833` passed compare and refresh and PR #89 merged the
refreshed charts at `d84a213`; final run `53260651276` at `07c173b` passed both
jobs and PR #97 (`a6145b9`, `[skip ci]`) merged the refreshed files after
`report.py --check` on the downloaded artifact. Merged PR #92-#96 also add
`bench/memory_profile.zig`,
`bench/io_uring_{optional_bench,optional_support,profile}.zig`,
`bench/diagnostics/`, epoll persistent tests, io_uring optional/state tests, and
Priority 1 diagnostics/tests; each merged PR #92-#96 recorded 31 checks passed
and 2 skipped on its final head. Zig style scanning
covers `build.zig`, `bench/`, `src/`, and `tests/`, not `scripts/`. Verification
evidence, merged PR results, and historical `/bench` runs live in TESTING.md;
measured results and open parity gaps live in PERFORMANCE.md. `0.1.0` is
unreleased. M15 remains policy-gated, and M16, examples, and M17 downstream
migration remain planned or
deferred. Do not claim unimplemented behavior, unverified results or CI counts,
release status, platform support, or commands that do not exist.

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

Read the linked documents before acting:

- [CODEBASE.md](CODEBASE.md) - architecture, module boundaries, platform plan.
- [COUNTERPARTS.md](COUNTERPARTS.md) - pinned libuv, libxev, zio, and c-ares/c-ares counterparts.
- [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md) - agent roster, ownership, and workflow.
- [CODING_CONVENTION.md](CODING_CONVENTION.md) - Zig style, safety, API rules.
- [TESTING.md](TESTING.md) - test contract, layout, and red-green loop.
- [PERFORMANCE.md](PERFORMANCE.md) - performance design and measurement rules.
- [CONTRIBUTING.md](CONTRIBUTING.md) - setup, checks, PR process, dependencies.
- [TODO.md](TODO.md) - current work tracking.

When this guide and a linked document disagree, report the conflict instead of
silently choosing one.

## Non-Negotiable Design

- Use only Zig 0.17.1 standard library and native OS interfaces. No third-party
  libraries, vendored reference code, or C ABI in the library, tests, or
  examples.
- The loop is single-threaded. All user callbacks and handle or request state
  transitions run on the loop thread. No callback runs inline from submit,
  cancel, or close.
- Handles and requests are caller-owned with stable addresses. Buffers stay
  borrowed until the completion callback, including after cancellation. Close
  is asynchronous and ordered after pending work settles. Accepted-request and
  close callbacks run exactly once; observer and timer callbacks may repeat within
  configured budgets.
- Prefer a caller-supplied `std.Io` executor, typically `std.Io.Threaded`; never
  create a second pool. Never rely on `std.Io.async` to offload blocking loop
  work. Required concurrency uses bounded `std.Io.concurrent` and treats
  `error.ConcurrencyUnavailable` as backpressure before acceptance.
- Use data-oriented hot/cold layout with measurement before layout changes.
  Keep a functional core: pure transitions from current state to next state plus
  explicit effects.
- Use SIMD only for measured hotspots, behind a portable scalar oracle and
  comptime ISA checks with a scalar fallback. Differential tests come before
  benchmarks; no architecture-specific assembly in the baseline.
- libuv, libxev, zio, and c-ares/c-ares for DNS are design/API references only.
  Never copy, vendor, or link them or reproduce libuv's C ABI.
- Tests FIRST: for every implementation, feature, bug fix, or optimization,
  write a deterministic failing test for the intended reason, make the minimal
  change, then refactor and rerun in Debug and ReleaseSafe.
- Use typed errors with the raw OS code preserved separately. Bound all queues
  and waits. Use compile-time platform dispatch, not runtime vtables.

## Repository Rules

- Do not use emojis in code, documentation, comments, branches, commits, or
  reviews.
- Keep Tempus-authored lines within 120 columns. Documentation files (`.md`, `.markdown`, `.rst`,
  `.adoc`, `.txt`) have no line-count limit. Other text files, including source, tests and configuration,
  stay at 600 lines or fewer. Preserve imported upstream skills byte-for-byte.
- Organize long documents by the questions readers need answered. Explain intent, constraints and
  evidence before file checklists. Link to the authoritative details instead of duplicating them.
- Apply Linux kernel style and TigerBeetle safety rules from
  CODING_CONVENTION.md.
- Project rules override imported skill examples.
- Coordinate concurrent edits through Orca and keep one writer per file at a
  time.
- Report changed files and the commands actually run. Never claim an unrun check
  passed.
- Work under the user's authorization: a user request authorizes the commits,
  pushes, tags, pull request operations, or remote mutations it requires. Do
  not perform unrelated remote mutations, and ask only when the request leaves
  the intended action ambiguous.
- Do not configure or launch automatic agents, subagents, auto-delegation, or
  external uploads. Work stays local to the repository and current session.
  Multi-agent orchestration is allowed only when the user explicitly requests it
  from Orca.
- Security reports follow [SECURITY.md](SECURITY.md). Report vulnerabilities
  privately as described there and do not publish exploit details.
- Context7 may fetch public library documentation by name and topic. Never send
  repository source, secrets, or private data to an external service.
- Graphify runs locally only and never dispatches subagents or uploads the
  corpus.

## Native Project Guidance

`.agents/skills/` is the single canonical skill tree. Do not duplicate skills
into client directories. All four clients receive the same instructions through
their native surfaces, with root `AGENTS.md` canonical and never shadowed.

- Agy: `.agents/agents/<name>.md` role definitions, `.agents/rules/project.md`
  always-on rule, `.agents/rules/graphify.md`, `.agents/workflows/graphify.md`,
  and the canonical `.agents/skills/` tree.
- Claude Code: root `CLAUDE.md` imports `AGENTS.md`; `.claude/agents/<name>.md`
  project subagents; `.claude/CLAUDE.md` registers the graphify skill;
  `.claude/skills` symlinks to the canonical tree. No settings hooks.
- Codex: root `AGENTS.md`; `.codex/agents/<name>.toml` project agents;
  `.codex/config.toml` enables project multi-agent configuration;
  `.codex/TEAM_WORKFLOW.md` is the team handoff contract; `.codex/skills`
  symlinks to the canonical tree. No hooks.
- OpenCode: root `AGENTS.md` via `.opencode/opencode.json`; `.opencode/agents/`
  specialist definitions and `.opencode/agents/team/` workflow roles;
  `.opencode/skills` symlinks to the canonical tree. No JS plugins.

No executable hooks or plugins are configured. Agent definitions are opt-in
project configuration; do not launch automatic agents, subagents, or external
uploads outside the user's explicit request. Load the relevant `SKILL.md` from
`.agents/skills/` before domain work. If a skill is unavailable, follow the
repository documents and say so. Agent guidance and client configuration live in
`AGENTS.md`, `CLAUDE.md`, `AGENT_DIRECTORY.md`, `.agents/rules/`,
`.agents/workflows/`, `.agents/agents/`, `.opencode/`, `.claude/`, and `.codex/`;
changes there follow the same scope and coordination rules as other paths.

## Sub-Agent Directory and Workflow

The shared ownership map and review workflow live in
[AGENT_DIRECTORY.md](AGENT_DIRECTORY.md). Matching definitions exist for every
role under `.agents/agents/` (Agy), `.claude/agents/` (Claude Code),
`.codex/agents/` (Codex), and `.opencode/agents/` (OpenCode), with OpenCode
workflow roles under `.opencode/agents/team/`. Codex also reads
`.codex/TEAM_WORKFLOW.md`. Role names stay identical across clients and never
carry a project prefix: `architect`, `developer`, `reviewer`, `integrator`,
`loop`, `executor`, `stream`, `filesystem`, `process`, `platform`, `testing`,
`review`, `release`, and `docs`.

- architect: read-only planning. Reads the request, inspects the tree and
  references, states assumptions, names affected paths and owners, defines
  acceptance criteria and risks, and lists verification commands. Does not edit
  files or invent ownership.
- developer: implements only the approved slice in the assigned paths, follows
  project rules and relevant skills, makes the smallest complete change, and
  reports changed files, coverage, commands actually run, and unresolved risks.
  Coordinates cross-scope changes through owners.
- reviewer: read-only quality gate. Reads the full diff and relevant source,
  checks scope, correctness, architecture, style, security, tests,
  documentation, formatting, and evidence, then reports severity-ranked findings
  with `file:line`.
- integrator: runs after review. Routes findings to owners, re-reviews changed
  areas, verifies the final combined diff and scope, checks native guidance and
  skill parity, confirms required checks, and prepares the concise delivery
  summary. Does not override project gates or discard findings silently.
- Specialist roles (`loop`, `executor`, `stream`, `filesystem`, `process`,
  `platform`, `testing`, `review`, `release`, `docs`) own the paths listed in
  `AGENT_DIRECTORY.md`. Cross-scope changes go to the owning specialist.

Use architect -> developer -> reviewer -> integrator for multi-part work. Small
documentation-only changes may combine architect and developer work but still
need integrator verification. Keep one scoped concern per change and never let
two agents edit the same file concurrently. Do not commit, push, tag, or open a
pull request unless the user explicitly asks.

Orca is optional orchestration only when the user explicitly requests it; when
requested it coordinates panes and enforces the same ownership and one-writer
rules. `command-code` reads this guide and linked documents, performs the
requested work directly under the user's authorization, and reports changed
files plus commands actually run; it does not launch automatic agents or upload
repository data.

## Graphify and Context7

- Install graphify locally with `uv tool install graphifyy` if it is missing.
  Keep it local; never use LLM-backed extraction, subagents, Graphify Cloud, or
  remote graph pushes in this repository.
- When `graphify-out/graph.json` exists, use `graphify query "<question>"` as a
  first pass for project or architecture questions. Use
  `graphify path "<A>" "<B>"` for relationships,
  `graphify explain "<concept>"` for focused concepts, and
  `graphify section "<heading>"` for Markdown sections. Direct grep and file
  reads remain available when the graph is missing, stale, or lacks the detail
  needed.
- If `graphify-out/wiki/index.md` exists, use it for broad navigation instead
  of raw source browsing. Read `graphify-out/GRAPH_REPORT.md` only for broad
  architecture review or when query, path, explain, and section are not enough.
- After modifying code or documentation, run `graphify update .` to refresh the
  local AST-only graph. This handles the docs-only Markdown quick-scan and needs
  no LLM, API key, subagents, or upload.
- Dirty `graphify-out/` files are expected after incremental updates and are not
  a reason to skip graphify. Skip only for stale or incorrect graph output or
  when the user says not to use it. `graphify-out/` is generated, gitignored,
  and never edited or committed by hand.
- Use the `context7` skill for current public library or framework API
  documentation. Never send repository source, secrets, or private data.

## Build, Test, and Verification

Use the pinned Nix shell for project tools; do not install tools globally.

```sh
nix develop
direnv allow
zig version
```

Code changes use the verified Zig gate:

```sh
zig fmt --check .               # formatting
zig build                       # module and static library
zig build check                 # type-check library, tests, bench, and Linux diagnostics
zig build test --summary all    # Debug and ReleaseSafe suites
zig build bench                 # ReleaseSafe SIMD/backend/external suite
zig build package               # static library and package metadata
zig build verify-release        # development-only semver/artifact check (Python 3)
```

`zig build bench` accepts `-Dbench-section=all|simd|backends|parity`,
`-Dbench-workload=<name>`, and `-Dbench-backend=auto|force_epoll|force_io_uring`;
`-Dbench-optimize=safe|fast` defaults to `safe` (ReleaseSafe), and
`zig build bench-install -Dbench-optimize=fast` installs bench artifacts without
altering package metadata or `build.zig.zon`. Each benchmark measurement is
validated through `tests/perf-test/validator.zig`. The ReleaseFast head-to-head
comparison uses `python3 scripts/bench_compare/setup_competitors.py`,
`runner.py`, and `report.py` (`--check` verifies deterministic output) with
pinned external harnesses under an external cache; `bench/README.md` and
`bench/charts/*.svg` hold the generated results and charts. The split-permission
`.github/workflows/bench-compare.yml` runs compare and refresh with
`permissions: {}`; final run `53260651276` at `07c173b` passed both jobs and PR
#97 (`a6145b9`, `[skip ci]`) merged the refreshed files, with `report.py
--check` passing on the downloaded artifact; historical run `53169994833`
passed both jobs and PR #89 merged its files at `d84a213` (workflow evidence
only, not a parity pass). Cross-target checks use `zig build check
-Dtarget=<target>`.

`zig build package` installs `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`
beside the static library; package paths exclude `scripts`, `flake.nix`, and
`flake.lock`. The development-only `zig build verify-release` step runs
`python3 scripts/verify_release.py` (or `python` on Windows) to check semantic
version alignment across `build.zig.zon`, `CHANGELOG.md`, and `README.md` plus
the installed library archive and metadata; use
`python3 scripts/verify_release.py --tag <tag>` after `zig build package` to
check a candidate tag because the build step does not forward tags. The Python
3 standard-library scripts and unittest tests under `scripts/` are
developer-only and excluded from fetch; run them with
`python3 -m unittest discover -s scripts`. Building the library and running
`zig build test` do not need Python. Version `0.1.0` is unreleased and no tag
or release has been created. The manual/`/bench` workflow in
`.github/workflows/bench.yml` sets workflow-level `permissions: {}`, runs only
on `main`, checks out trusted code at `github.sha`, and uses
`scripts/bench_authorize.py` and `scripts/bench_report.py` for exact `/bench`
pull request comments or manual `workflow_dispatch` with a `pr` input. It
checks current admin/write permission, open pull request, full head SHA, runs
read-only `zig build bench` with `contents: read`, uploads
`bench-results-<pr>-<sha>` with 7-day retention, and posts a validated artifact
link from a `pull-requests: write` comment job rather than escaped benchmark
output. Original PR #74 live `/bench` runs remain historical; refactored `/bench`
run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment`, with artifact `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
carrying 12 backend and 6 parity records and zero failures (workflow evidence
only, not a parity pass). Do not claim CI, performance parity, or release
results that were not observed. Documentation and agent tooling changes use:

```sh
git diff --check
pre-commit run --all-files
git status --short
```

Review relative links, balanced code fences, the 120-column limit,
the 600-line limit for non-documentation files, no emoji, clean scope, and no generated
output or secrets. For agent and skill changes, verify JSON syntax, symlink and
skill parity, absence of hooks/plugins, and the local graphify update and query
path.

## Commit and Pull Request Guidelines

History follows conventional commits:
`<type>(<scope>): <imperative subject>`. Keep subjects lowercase and omit the
trailing period. Common types include `feat`, `fix`, `perf`, `build`, `ci`,
`docs`, `style`, `refactor`, and `test`.

Pull requests must explain what changed and why, identify the change type, link
issues with `Closes #123` when applicable, list verification commands and their
results, confirm formatting and checks, and keep one scoped concern per pull
request. Assign the pull request to yourself, or to the responsible maintainer
when a role hands off work. Apply accurate labels for the change type and
affected area; leave unrelated labels off. Prefer squash merge so `main` keeps
one conventional commit per change. Before deleting anything, compare the pull
request head SHA to the local and remote topic branch tips, then independently
verify the GitHub squash merge commit SHA (not the original head) is on `main`
(for example with `git merge-base --is-ancestor <merge-sha> main`). Delete only
the merged topic branch locally with `git branch -d <branch>` and on origin with
`git push origin --delete <branch>`. Do not delete an unmerged branch. Remote
operations follow the user's authorization in the request.
