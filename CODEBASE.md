# tempus Codebase Map

tempus is an asynchronous I/O library for Zig 0.17.1. It combines a
single loop thread, native readiness backends, and bounded concurrency on a
caller-supplied `std.Io` executor for blocking operations. This document is the
architecture baseline for that work.

## Finding a contract

| Question | Start here |
| --- | --- |
| What exists today? | [Current state](#current-state) and [implemented and planned files](#source-layout) |
| When can a callback run? | [Loop phases](#loop-model) and [cancellation](#cancellation) |
| When can a caller reuse storage? | [Ownership](#ownership-and-lifetime) and [buffers](#errors-results-and-buffers) |
| Which targets differ? | [Backends](#platform-backends) and [target matrix](#target-matrix-and-architecture-goals) |
| How is a change verified? | [Verification plan](#verification-plan) and [milestone gates](TODO.md#milestone-guide) |

## Current State

M0-M13 are implemented and verified, and the M14 hardening tree is merged
(PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark scripts,
unittest tests, and package validation); PR #76 passed all 31 hosted checks
and refactored `/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed with a 12-backend/6-parity
artifact and zero failures (workflow evidence only, not a parity pass).
Merged PR #82-#89 add cache-line-isolated `WakeGate` wake gating across Linux
epoll/io_uring, kqueue, and IOCP with io_uring in-ring wake drain, the
ReleaseFast head-to-head comparison runner and SVG charts in `bench/README.md`,
and `.github/workflows/bench-compare.yml`; historical live run `53169994833`
passed compare and refresh and PR #89 merged the refreshed files at `d84a213`
(workflow evidence only, not a parity pass). Merged PR #92 (`82207c0`), #93
(`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96 (`07c173b`) add the
benchmark RSS capacity profile and init-memory attribution, pinned zix TCP/UDP
comparison harness, persistent Linux epoll stream registration, Linux io_uring
slot/cancel polish with optional-feature benchmarks, and Priority 1 wake-path
diagnostics and scan fast paths; each recorded 31 checks passed and 2 skipped
on its final head. Run `53260651276` at `07c173b` passed both compare and
refresh jobs and PR #97 (`a6145b9`, `[skip ci]`) merged refreshed `bench/README.md`
and charts verified with `report.py --check` on the downloaded artifact.
Priority 1 diagnostics and tests live in
`bench/diagnostics/` and `bench/perf-wake.md`.
Per-run evidence, merged PR results,
and historical `/bench` runs, counts, run IDs, and baselines live in
[TESTING.md](TESTING.md); measured results and open parity gaps live in
[PERFORMANCE.md](PERFORMANCE.md); current gates live in [TODO.md](TODO.md).
`0.1.0` is unreleased. The Global Parity Gate remains open before M17; the M14
native Linux diagnostic rerun recorded separate whole-process `strace` counts
while failing at least one threshold on every Tempus-versus-reference row on
that host without replacing the M13 record, and the hosted `ubuntu-24.04`
ReleaseFast comparison shows open `async_wake` throughput/latency and Peak RSS
gaps. M15 is policy-gated; M16, examples,
and M17 downstream migration remain planned or future. The repository contains
the build graph, public error surface, loop, platform, executor, stream, TCP,
UDP, pipe/TTY, filesystem, DNS/entropy, process/signal, and M13
SIMD/layout/metrics modules, the `bench/` suite, loop drivers, tests, and
fixtures listed in the tables below. Kqueue runtime suites run only on native
kqueue targets. CI workflows cover hosted Linux (x86_64 and arm64), macOS (Intel
and arm64), Windows, a FreeBSD x86_64 VM, locked Nix checks, and 21 compile-only
cross build/check targets including `arm-linux-musleabihf`; NetBSD, OpenBSD, and
`arm-linux-musleabihf` remain compile-only and DragonFly is not compile-checked.

## Reference Model

tempus implements its own Zig library using only the Zig standard library and
native OS interfaces. It links no event-loop or third-party library, including
in tests or examples. Pinned upstream snapshots and a file-and-behavior
counterpart map for every module live in
[COUNTERPARTS.md](COUNTERPARTS.md).

| Reference | Role |
| --- | --- |
| [libuv](https://docs.libuv.org/en/v1.x/design.html) | API semantics guide only for lifecycle and loop |
| [libxev](https://github.com/mitchellh/libxev) | Comptime backend and Zig-native organization reference |
| [lalinsky/zio](https://github.com/lalinsky/zio) | Completion-oriented design reference |
| [prothegee/zix](https://github.com/prothegee/zix) | Benchmark comparison competitor only (TCP/UDP) |
| [c-ares/c-ares](https://github.com/c-ares/c-ares) | DNS design and API reference only, like libuv, libxev, and zio |

No source is copied, vendored, or linked. libuv is a semantics guide only, not
an implementation template; tempus is optimized for Zig rather than C or ABI
parity. The public surface is leaner than libuv: it is Zig-native, caller-owned,
and free of C ABI compatibility shims.

## Non-Negotiable Architecture

- The loop is single-threaded. All user callbacks and handle or request state
  transitions run on the loop thread.
- Executor tasks on the caller-supplied `std.Io` execute blocking operations and
  post results. They never invoke callbacks and never own handle state.
- Every asynchronous operation that completes once uses a caller-owned request.
  Requests and handles have stable addresses for their entire registered life.
- Buffers passed to asynchronous operations are borrowed until the completion
  callback. Cancellation does not shorten buffer lifetime.
- Close is asynchronous at the handle boundary and ordered after pending
  operations settle. The close callback releases handle memory to the caller.
- No callback runs inline from submit, cancel, or close. Completion is always
  delivered by a later loop turn.
- Every accepted request callback runs exactly once. Immediate validation
  failures return before acceptance and schedule no callback.
- No per-request allocation is a Tempus goal, scoped to Tempus; caller-supplied
  `std.Io` futures may allocate internally. Internal loop state may use the loop
  allocator, documented at initialization.
- Tempus uses only the Zig standard library and native OS interfaces, with no
  third-party libraries in the library, tests, or examples.
- No unbounded queues, no busy waiting, and no unbounded polling of one queue at
  the expense of timers or checks.
- Platform code is selected at compile time. Core modules do not use runtime
  vtables or function-pointer dispatch tables.
- Errors are typed. The raw OS error is retained separately for diagnostics, and
  cancellation and end-of-stream are distinct outcomes.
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

These performance priorities are detailed in [PERFORMANCE.md](PERFORMANCE.md).

## Loop Model

### Ownership and entry points

A `Loop` is initialized from caller memory with an allocator, a caller-supplied
`std.Io` executor (prefer `std.Io.Threaded`), and a platform backend selected at
comptime. The loop owns its platform registration, timer storage, completion
queue, and internal locks. It does not own the executor and does not create a
second thread pool. Handles and requests remain caller-owned.

The thread that calls `run` or `run_now` is the loop thread. The loop is not
bound to an internal dedicated thread. `run` blocks in the poller when work is
pending, `run_now` performs one nonblocking iteration, and `stop` ends the
current run cycle without discarding handles or requests.

Only documented thread-safe operations may be called from other threads:
cross-thread wake or async send and request cancellation. All other loop,
handle, and request access is loop-thread-only.

### Iteration phases

One loop iteration is ordered to match libuv's observable category model:

1. Update the cached monotonic time used by timers and time queries.
2. Fire due timers in deadline order. Repeating timers are rearmed for a new
   deadline.
3. Run active idle handles from a bounded fair snapshot.
4. Run active prepare handles from a bounded fair snapshot.
5. Poll the platform backend with a timeout derived from timers and pending state.
   Process observer poll readiness, stream readiness and direct completions,
   one-shot rearm or persistent update, and handle close cancellations within
   bounded batches. `run_now` uses a zero timeout. An empty event batch skips
   the per-driver event pass when no signal watcher is active or closing;
   signal fallback pending collection remains an empty-event side effect on
   that slow path.
6. Deliver async notifications from a bounded fair snapshot, then drain a bounded
   batch of executor completions and posted callbacks in FIFO order.
7. Run active check handles from a bounded fair snapshot.
8. Reap async handles whose in-flight senders drained, then run close callbacks for
   handles whose pending work has settled.

Accepted-request completion and close callbacks run exactly once; observer and
timer callbacks may repeat within configured budgets. Completions posted by
executor tasks wake the poller, so a ready completion does not wait for a timer
or an unrelated descriptor. The completion queue is spliced to a local list under
its lock; callbacks execute with the lock released. Completions posted during
callbacks remain queued for the next batch. When a loop-thread completion post
finds the completion queue full, the loop retains the completing request in
bounded loop-owned storage and drains it in FIFO order before the next poll,
without retrying transport hooks or invoking callbacks inline.

Each category runs with a bounded budget per iteration so a busy callback stream
cannot starve timers, check handles, or polling. The loop remains alive while at
least one referenced active handle or accepted request is pending. Closing
handles stay alive until their close callback runs. Unreferenced handles do not
keep the loop alive.

### Executor and completion handoff

Tempus uses a caller-supplied `std.Io` executor, typically `std.Io.Threaded`,
and does not create a second thread pool. The caller owns the executor and keeps
it alive until the loop has no outstanding work. There is no environment-variable
control and no process-global pool owned by Tempus.

`std.Io.async` may execute immediately on the caller under saturation, including
on the loop thread, so Tempus never relies on it to offload blocking loop work.
Operations that require concurrency use `std.Io.concurrent`. The limit is not a
parameter of `std.Io.concurrent`: `concurrent_limit` belongs to
`std.Io.Threaded.InitOptions`. When the caller supplies another executor,
Tempus enforces its own admission bound before submission. When the bound is
reached, submission returns `error.ConcurrencyUnavailable` before acceptance as
backpressure: no callback runs and the loop does not block; the caller may retry
after a slot completes.

```text
loop thread: submit request -> bounded work on caller-supplied std.Io
executor:    run blocking call -> store result -> post completion -> wake loop
loop thread: poll returns -> splice completion batch -> invoke callbacks
```

The request carries its completion link; posting a finished request needs no
Tempus per-request allocation. The supplied executor and `std.Io` futures may
allocate internally; no per-request allocation is a Tempus goal, not a claim
about executor internals.

Executor tasks never hold an internal Tempus lock while executing the blocking
call. The loop never holds the completion lock while invoking user code. A
callback may submit new requests, cancel other requests, or close handles
without deadlock.

On Linux with the ring backend, supported socket
accept/connect/send/recv/sendmsg/recvmsg and file read/write operations use
io_uring SQEs directly. Other descriptors use
poll readiness, unsupported file operations route to bounded `std.Io`
concurrency before submission, and DNS lookup, OS entropy, and generic user work
use the executor on every target.

### Timers and notifications

Timers use one loop-owned min-heap keyed by deadline plus an intrusive FIFO in
`src/loop/timer_fifo.zig` for zero-delay arms already in key order. FIFO links
live in caller-owned timers, so append, detach, front, and pop are O(1) with no
tombstones or per-timer allocation; heap arm, rearm, disarm, and pop are
O(log n). Both paths share one deadline/sequence comparator using age relative
to `sequence_next`, a strict total order over u64 that keeps stable FIFO order
across sequence wrap and half-range spreads. `TimerCounters.immediate_arms`
counts FIFO arms; the poll timeout is derived from the earliest deadline across
both structures, and timers do not consume descriptors.

Process exit notifications and signal watchers are implemented for M12 through
the process and signal loop drivers described under [Processes and
signals](#processes-and-signals). Linux uses pidfd readiness and signalfd with
bounded executor fallbacks, kqueue uses `EVFILT_PROC` and `EVFILT.SIGNAL`
filters, and Windows uses bounded executor process waits plus a bounded console
control handler registry. Every watcher reports events to its handle callback
on the loop thread in the completion phase, never directly from a signal
handler or executor task.

### Observers, poll, and async API

`Idle`, `Prepare`, `Check`, and `Poll` are caller-owned handles initialized with
`init_in_place` or `init_in_place_with_release`, registered with
`register_handle`, and started/stopped on the loop thread. Their callbacks run
in idle, prepare, poll, or check order under bounded fair snapshots and may
repeat on later turns. Poll callbacks see `last_event` (interest, flags, typed
result), register only while started, ignore stale generation tokens, and
automatically rearm after delivery with bounded retry/rollback in
`src/loop/poll_rearm.zig`. Descriptor poll supports Linux epoll (persistent),
Linux io_uring (one-shot rearm), and kqueue BSD/macOS (persistent); Windows IOCP
returns `error.NotSupported` from `poll_start`. Poll and `FsPoll` share one
per-loop descriptor registry: a duplicate active descriptor across either handle
kind returns `error.AlreadyExists` before backend registration side effects, and
stop or close releases it for reuse. Interest updates are transactional: failed
delivered rearm preserves the old interest, and a one-shot update that canceled
its old token publishes a fresh generation and restores or retries only the old
interest, so stale events are ignored and close drain cannot leak. `FsPoll`
provides descriptor readiness only, with no path polling or descriptor
ownership.

`loop.async_init` initializes, registers, and activates an async handle; manual
init uses `init_in_place`, `register_handle`, and `async_start`. Async phase
snapshots scan each active-bitmap word once per cyclic range (preserving cursor
wrap, partial word masks, and pending/active checks), and delivery rechecks
`state_word == active` because exposed loop-thread lifecycle helpers such as
`begin_close` and `abort_start` can change `state_word` before the hot record
transitions. `Async.send` and
`loop.async_send` are the documented cross-thread producer entry points and
return typed errors: `error.Closing` when closing or closed, `error.Busy` when
idle/stopping or no wake hook is published, and `error.QueueFull` when sender
capacity is saturated. Successful sends coalesce pending wake and never run the
callback inline. The callback runs on the loop thread in the completion phase
once per coalesced turn and may call `send` again for a later turn. `async_stop`
returns `error.Busy` while senders are in flight. Close rejects new sends, waits
for all in-flight senders to drain, then runs the close callback once. Producers
must keep the `Async` handle and loop storage alive until in-flight sends return
and must not send after close begins or after the close callback; the caller may
release handle memory only after that callback.

### TCP and socket driver

`src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig` hold bounded
generation-tagged socket operation slots and one shared readiness waiter per
socket. Direct submissions use stable operation storage until the terminal
completion; readiness submissions try nonblocking syscalls immediately, merge
read/write interest on the shared waiter, rearm after would-block, and check
`SO_ERROR` for connect. Observer, operation, and stream tokens use disjoint
bits in `contract.TokenNamespace` (observer bit 63, stream bit 62, core
operations in namespace 0), a shared 30-bit generation mask, and a stream wait
flag; decoders reject forged namespace combinations and stale generations.

On Linux epoll, stream and datagram socket waits use one persistent
edge-triggered registration per active socket lifecycle (`src/platform/epoll.zig`,
`register_stream_fd`; `EPOLLET`, no `EPOLLONESHOT`): `EPOLL_CTL_ADD` once,
`EPOLL_CTL_MOD` only for a read/write direction delta, and `EPOLL_CTL_DEL` on
teardown. Idle persistent waits keep sticky edge interest between round trips to
suppress readiness spin; when wait slots or epoll registrations are full, the
driver reclaims an idle persistent wait with `DEL` before returning `QueueFull`
while never reclaiming a wait with active slots. `attach.zig` tracks per-wait
waiters, teardown, retry dirties, and bounded retry attempts; `liveness.zig`
tracks `retry_waits`, `teardown_waits`, and the last raw `Failure` so clean loop
iterations skip wait scans instead of scanning waits times slots. On close,
`cancel_for_handle` marks bound waits for teardown, skips intermediate persistent
`MOD` before the shared wait `DEL`, gates `drive.zig` close callbacks and
descriptor release on `close_pending_count`, retries failed `MOD`/`DEL` with a
bounded eight-attempt limit before force-clearing the epoll token for reuse
safety, and never issues a late `DEL` after the driver wait is cleared.
`src/platform/epoll_fault.zig` is the deterministic fault seam for injected
raw-errno `MOD`/`DEL` failures. Pipes, observers, kqueue, io_uring, and Windows
paths retain their one-shot or overlapped behavior. Measurements and
verification live in [bench/perf-epoll.md](bench/perf-epoll.md).

`src/network/tcp/{tcp,listener,transport,requests}.zig` provide IPv4 listen,
accept, connect, read, write, shutdown, socket adoption, caller-owned stable
accept/connect requests, bounded accept and write queues, typed errors with raw
OS codes, and asynchronous close drain. Linux
ring selection requires only ring core capabilities (poll_add, timeout,
async_cancel, read/write); per-kind accept/connect/send/recv/sendmsg/recvmsg
support is queried separately. A supported kind uses direct io_uring SQEs, while
an unsupported kind selects readiness before acceptance with no replay or staged
SQE; a direct submission for a missing kind returns `NotSupported` without
staging an SQE.
Epoll stream and UDP sockets/listeners use persistent edge readiness; kqueue,
epoll pipes and observers, and other readiness paths use one-shot readiness with
nonblocking syscalls and rearm. Windows IOCP uses overlapped AcceptEx/ConnectEx and send/recv, validates accept
state and address length and probes extension functions before binding so
pre-bind rejections leave the wrapper unbound and rebindable, and keeps slots
and accepted sockets live through cancellation until the matching completion
packet. Accepted POSIX sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where
available; sends use `MSG_NOSIGNAL` where available, and setup failures preserve
typed errors and raw errno. Stream cancellations synthesized by the stream core,
queued removal, or loop-owned readiness fallback report `Canceled` with no raw
OS code (`OsDomain.none`, value 0); backend cancellation completions and explicit
`loop.cancel_operation` cancellations preserve the backend's raw code such as
`ECANCELED` or 995.

UDP lives in `src/network/udp/udp.zig` with request wrappers in
`src/network/udp/requests.zig` and platform datagram metadata in
`src/platform/datagram.zig`. It reuses the loop socket driver's slots, tokens,
budgets, shared readiness waiter, cancellation, and close drain with
distinct sendmsg/recvmsg operation kinds. Stable native msghdr/iovec or
WSABUF/source and endpoint storage is owned by the caller request and stays live
until the terminal callback. Linux probes SENDMSG and RECVMSG independently in
`src/platform/io_uring/sys.zig`, submits direct SQEs where supported, and selects
one-shot readiness before acceptance with no replay otherwise. Epoll uses
persistent edge registration for UDP sockets while kqueue uses one-shot
nonblocking recvmsg/sendmsg with EAGAIN rearm; Linux passes input `MSG_TRUNC`
so truncated datagrams report the original length, while other POSIX targets
report copied bytes with truncation because input `MSG_TRUNC` is unsupported.
Windows IOCP uses overlapped WSARecvFrom/WSASendTo with `WSAEMSGSIZE` reported as
truncation from either synchronous or deferred completion. Async send and
receive completions and cancellation preserve typed errors and raw OS codes.
Synchronous UDP setup, bind, and local-endpoint failures keep typed signatures
and expose the captured raw OS failure through the socket's last-failure accessor
on POSIX and Windows; the failure is captured before cleanup, validation
rejections leave no raw failure, and success or a later call clears it. One
active receive is allowed per socket state. Empty, exact, and oversized
datagrams expose source endpoint, message length (original only where the OS
reports it, otherwise copied bytes), and truncation without over-reading the
caller buffer.

TCP and UDP limits are IPv4 endpoints only, no IPv6/hostnames, fixed capacity
bounds returning `QueueFull`, no live backend switch or request replay, no
Windows readiness stream fallback (`NotSupported`), no 32-bit kqueue generation
user data (`NotSupported`), and opt-in multishot/registered buffers disabled by
default; optional features remain backend-level, are not wired into
`stream_driver`/TCP/UDP adapters, and registered fixed I/O covers pipe
`READ_FIXED`/`WRITE_FIXED` operations only. Kqueue runtime suites run only on native kqueue targets. Verification
evidence, historical records, and earlier local runs live in
[TESTING.md](TESTING.md#local-verification-evidence).

### Pipes and TTY

`src/stream/pipe.zig` reuses the generic stream core and loop token driver for
connected or adopted Unix socket descriptors, anonymous pipe ends, and Windows
overlapped named pipe handles. Read, bounded FIFO write with `QueueFull`, EOF,
typed failures with raw OS codes, cancellation, and asynchronous close drain
match the stream core contracts; adoption configures descriptors and closes them
once. Unix sockets support half-close shutdown; anonymous pipe ends and Windows
named pipes reject shutdown with `NotSupported`. POSIX pipe descriptors use
one-shot readiness through epoll, kqueue, or io_uring poll with EAGAIN rearm and
no direct pipe SQE or replay. Pipe writes protect SIGPIPE without process-wide
signal changes: Unix sockets use `MSG_NOSIGNAL`/`SO_NOSIGPIPE` where available,
macOS/NetBSD use per-descriptor `F_SETNOSIGPIPE`, and Linux or FreeBSD/OpenBSD
use per-thread signal masking (`pthread_sigmask`, `sigpending`, `sigwait` on
BSD; raw Linux mask/sigpending and bounded `rt_sigtimedwait` retries including
`rt_sigtimedwait_time64` where needed). Linux preserves pre-existing pending
SIGPIPE, consumes only a newly generated pending signal, checks wait retries
and mask restoration, and targets without a supported mechanism return
`NotSupported` instead of an unsafe raw write. Windows adopts only overlapped
named pipe handles through caller-owned `BoundHandle` and IOCP handle slots,
rejecting synchronous and anonymous handles with `NotSupported`; broken pipe
writes report `BrokenPipe` with the raw Windows code for immediate and deferred
completions, while reads report `EndOfStream` with the exact raw EOF code.
Limits: no pathname Unix socket listen/accept path surface, no Windows
anonymous pipe overlapped path, and no half-close emulation.

`src/stream/tty.zig` shares the stream transport for POSIX terminal descriptors
and adds TTY controls through `src/platform/tty.zig`: capability queries with
separate window query/resize flags, termios mode control for
echo/canonical/signal/output processing, window-size controls where supported,
and non-terminal `ENOTTY` controls returning `NotSupported`. On Linux, mode
query/set uses the native kernel ioctl layout (`std.os.linux.tcgetattr` and
`tcsetattr`) with bounded `EINTR` retries instead of libc userspace termios,
whose layout can differ when libc is linked for DNS and entropy; `ENOTTY`
returns `NotSupported` and other failures return `Os`.
`platform.tty.open_pty()` creates a real pseudo terminal on Linux and the POSIX
kqueue targets used for hermetic tests. Windows console handles assert native
ABI layouts, widen signed window bounds before validation, expose capability
queries plus mode and screen-buffer window query controls, and return explicit
`NotSupported` for resize and async console stream reads and writes because
console handles are not overlapped. Non-terminal descriptors are rejected with
`NotSupported` instead of being treated as terminals.

### DNS and OS entropy

DNS lives in `src/network/dns.zig` with platform wrappers and types in
`src/platform/dns.zig`, `src/platform/dns/{types,posix,windows}.zig`; OS entropy
lives in `src/random/random.zig` and `src/platform/random.zig`. The public root
re-exports the modules and aliases: `DnsType`, `DnsTypeWith`, `DnsRequest`,
`DnsCallback`, `DnsOp`, `DnsAddress`, `DnsFamily`, `DnsSocketType`,
`DnsProtocol`, `DnsAddrinfoOptions`, `DnsNameinfoOptions`, `LinuxDns`,
`KqueueDns`, `WindowsDns`, `RandomType`, `RandomTypeWith`, `RandomRequest`,
`RandomCallback`, `RandomOp`, `LinuxRandom`, `KqueueRandom`, `WindowsRandom`,
`platform.dns`, `platform.random`, and the `EntropyUnavailable` error.

`DnsType(Loop)` and `RandomType(Loop)` bind caller-owned loop and executor
storage with `init_in_place`; a mismatched executor loop returns
`InvalidArgument`, and Tempus allocates nothing per request. Deterministic
seams `DnsTypeWith(Loop, Backend)` and `RandomTypeWith(Loop, Backend)` replace
only the worker-side `getaddrinfo`/`getnameinfo` or `fill` calls; all other
lifecycle behavior is shared. Requests are caller-owned and embed a handle-less
`Work` at offset 0, admit one active submission at a time, and become reusable
only after their callback. DNS host/service names, address capacity, nameinfo
output buffers, and entropy buffers stay borrowed until the completion callback.
Callbacks run once on the loop thread in the completions phase, never inline.

`getaddrinfo(request, host, service, options, addresses)` and
`getnameinfo(request, address, host_buffer, service_buffer, options)` validate
before acceptance: host is nonempty and at most 255 bytes, service at most 64
bytes, neither may contain an interior NUL or invalid UTF-8, address capacity
and nameinfo output buffers must be nonempty, nameinfo buffers may not exceed
`maxInt(u32)`, and nameinfo rejects unspecified/unsupported address families.
Options map family (`unspecified`/`ipv4`/`ipv6`), socket type
(`unspecified`/`stream`/`dgram`), protocol (`unspecified`/`tcp`/`udp`),
addrinfo `numeric_host`, `numeric_service`, and `passive`, and nameinfo
`numeric_host`, `numeric_service`, `no_fqdn`, `name_required`, and `dgram`.
`Address` holds family, socket type, protocol, host-order port, flowinfo, scope
id, and a 16-byte address with IPv4/IPv6 constructors and byte accessors.
Success carries `progress.amount == 0` and exposes `address_count()`,
`host_len()`, or `service_len()`; nameinfo lengths exclude a trailing NUL.
POSIX getnameinfo uses bounded worker scratch (`NI_MAXHOST`/`NI_MAXSERV`) and
Windows converts wide scratch output to UTF-8; both enforce caller capacity
after the successful OS lookup and copy the text plus its trailing NUL, so
caller buffers must hold `length + 1` bytes.

Native addrinfo lists are copied into caller capacity and freed on the worker
before the completion callback, so no OS storage is retained at callback.
Insufficient address capacity or output space is `BufferTooSmall`; a local copy
overflow (including nameinfo caller capacity after a successful lookup) carries
no OS code, while OS overflow preserves the raw EAI/WSA code (`EAI_MEMORY`
remains `OutOfMemory`). POSIX uses libc `getaddrinfo`/`getnameinfo` with
`AI_*`/`NI_*` flag mapping;
`EAI_NONAME`/`EAI_NODATA` map to `NotFound`, `EAI_AGAIN` to `WouldBlock`,
`EAI_MEMORY` to `OutOfMemory`, `EAI_OVERFLOW` to `BufferTooSmall`,
`EAI_SERVICE`/`EAI_FAMILY`/`EAI_ADDRFAMILY`/`EAI_SOCKTYPE`/`EAI_PROTOCOL` to
`NotSupported`, and `EAI_BADFLAGS`/`EAI_BADHINTS` to `InvalidArgument`.
`EAI_SYSTEM` maps through the errno captured immediately after the failing call
(or `Os` with the raw errno, including 0, when no captured errno is usable);
other codes map to `Os`, preserving the signed EAI bit pattern as raw POSIX bits.
Windows uses wide `GetAddrInfoW`/`GetNameInfoW` with balanced
WSAStartup/WSACleanup per lookup, UTF-8 host/service input converted to UTF-16
(invalid conversion `InvalidArgument`), and UTF-16 outputs converted into caller
UTF-8 buffers; host-not-found/no-recovery/no-data map to `NotFound`, try-again
to `WouldBlock`, timed-out to `Timeout`, WSAEFAULT to `BufferTooSmall`,
WSAEINVAL to `InvalidArgument`, unsupported family/type/protocol to
`NotSupported`, `ERROR_NOT_ENOUGH_MEMORY` (8) and `WSAENOBUFS` (10055) to
`OutOfMemory`, and other codes to `Os`, preserving the raw unsigned WSA code in
the Windows domain. Native conversion handles IPv4/IPv6 entries only and skips
other families; zero converted entries report `NotFound`.

Entropy exposes `RandomRequest.fill(request, buffer)` and `cancel`; success
reports `progress.amount == buffer.len`, zero-length fills complete as progress
0, and `bytes_filled()` returns 0 on failure. `platform.random.fill` runs Linux
`getrandom` with bounded `EINTR` retries and partial-read accumulation,
BSD/macOS libc `getentropy` in 256-byte chunks, and Windows `BCryptGenRandom`
with the system-preferred RNG and u32-sized chunks; `fill_chunked` accumulates
partial progress, rejects zero progress or overshoot as `EntropyUnavailable`
without an OS code, and preserves native failure codes as
`EntropyUnavailable` with the POSIX errno or Windows NTSTATUS in its domain.
Unsupported targets return `NotSupported`. A mid-buffer failure returns failure,
not partial success; there is no userspace DRBG, buffering, or other RNG
surface.

All DNS and entropy work runs on the caller-supplied bounded executor. When its
slots are saturated, submission returns `ConcurrencyUnavailable` before
acceptance: the request stays idle, no callback runs, and loop pending
accounting is unchanged; retrying after a slot completes is valid. Explicit
`cancel` accepts queued cancellation as `Canceled` with `OsDomain.none` value 0
without running the worker, and reports `Busy` for active blocking work, which
completes normally. Bounded executor `shutdown` cancels undelivered accepted
work and drains worker slots; pending DNS/random requests then settle once as
`Canceled` without a raw OS code on a later loop turn, so callers run the loop
to drain those callbacks before `loop.deinit` and `executor.deinit`.
`is_canceled()` reports accepted queued cancel or a terminal `Canceled` result.
Limitations: DNS uses only the native OS resolver; it has no application DNS
protocol, canonname exposure, resolver configuration, DNS record API,
IDNA/punycode conversion, or active-lookup cancellation, supports IPv4/IPv6
only, and tests use numeric/loopback lookups plus deterministic seams with no
external DNS traffic or locale dependence. On POSIX targets `build.zig` links
libc; on Windows it links `ws2_32` and `bcrypt`. M11 verification status lives
in TESTING.md; older verification summaries do not cover it.

### Processes and signals

Process lifecycle lives in `src/process/process.zig` with handle and event types in
`src/process/handle.zig`, transitions and completion routing in
`src/process/driver.zig`, and wait/cleanup helpers in `src/process/delivery.zig`;
the loop driver is `src/loop/process_driver.zig` with token helpers in
`src/loop/process_driver/token.zig`. The platform facade is
`src/platform/process.zig` with `src/platform/process/{types,posix,linux,kqueue,windows}.zig`.
Signal watchers live in `src/process/signal.zig` with the loop driver in
`src/loop/signal_driver.zig`, token helpers in `src/loop/signal_driver/token.zig`,
bounded executor fallback in `src/loop/signal_driver/fallback.zig`, and platform
facade/backends in `src/platform/signal.zig`,
`src/platform/signal/{types,linux,linux_owner,kqueue,windows,fallback}.zig`, and
`src/platform/kqueue/signal.zig`. Root re-exports the modules and aliases
`ProcessType`, `ProcessTypeWith`, `Process`, `ProcessCallback`, `ProcessOptions`,
`ProcessEvent`, `ProcessExitStatus`, `ProcessStatus`, `ProcessNativeId`,
`ProcessCancelOutcome`, `ProcessCleanup`, `ProcessCleanupOutcome`,
`LinuxProcess`, `KqueueProcess`, `WindowsProcess`,
`SignalType`, `SignalTypeWith`, `Signal`, `SignalCallback`, `SignalEvent`,
`SignalKind`, `SignalScope`, `SignalPlan`, `SignalOptions`, `SignalCapabilities`,
`SignalStatus`, `signal_executor_fallback_supported`, `LinuxSignal`,
`KqueueSignal`, and `WindowsSignal`; `platform.process` and `platform.signal`
expose their platform types and helpers.

`ProcessType(Loop)` and `ProcessTypeWith(Loop, Seam)` bind caller-owned loop and
matching executor storage with `init_in_place` (`InvalidArgument` on mismatch)
and perform no Tempus per-process allocation. `Process` is a caller-owned handle
(`handle` at offset 0) created with `init_in_place(callback, close_callback,
userdata)` and registered on the loop. `spawn(process, Options{executable, argv},
scratch)` runs on the caller-supplied bounded executor; `adopt(process,
NativeId{pid, handle}, scratch)` accepts a caller-owned child; `kill(process,
signal: ?u32)` signals a watched child; `cancel(process)` returns a
`CancelOutcome`; `is_active()`, `result()`, `exit_status()`, and `pid()` expose
current state. `cleanup_record()` returns a retained `CleanupRecord` after
bounded cleanup exhaustion; driver `retry_cleanup(process)` returns a
`CleanupOutcome` and `take_cleanup(process)` returns the retained record to
transfer native ownership. Execution inputs, `argv`, and aligned `scratch` are
borrowed until completion or close. Validation bounds executable to 4096 bytes,
`argv` to 128 entries of at most 32768 bytes each, rejects interior NULs (and
invalid UTF-8 on Windows), requires aligned scratch of sufficient size
(`BufferTooSmall`), and rejects invalid argument layouts before acceptance. POSIX
scratch holds an aligned pointer array plus NUL-terminated argument strings
(using the executable as argv[0] when argv is empty); slash-free executables
resolve through `PATH` into a bounded path buffer outside scratch, and spawn
forks, resets the child's signal mask to empty before `execve`, and reports
child `execve` errno through a CLOEXEC pipe while leaving the parent worker mask
untouched. Windows scratch holds a
quoted UTF-16 command line and application path derived from UTF-8 input;
`SearchPathW` resolves bare executables, `CreateProcessW` runs without handle
inheritance (`CREATE_NO_WINDOW`) and closes the thread handle, and `executable`
may differ from `argv[0]`.

Process callbacks (spawn failure, exit notification, and accepted cancel) run
once on the loop thread in the completions phase and never inline. `Event`
carries `result` (progress 0 or typed failure with raw OS code), `exit`
(`ExitStatus{code, signal}`), and `spawned`; normal exit or cancellation returns
the process to idle with cleared pid and permits reuse with a new token
generation. Spawned children remain Tempus-owned while active, but cancel and
close cleanup is bounded and does not guarantee termination: cancel normally
settles once as `Canceled` with `OsDomain.none` value 0 after the child is
reaped, and close normally drains and reaps silently without invoking the exit
or cancel callback. If bounded terminate/reap retries are exhausted (for example
repeated `WouldBlock`, termination failure, or cleanup driven during executor
shutdown), Tempus retains the native child PID or Windows `HANDLE` and the
preserved typed failure instead of discarding them: before close it delivers one
failure callback with the preserved raw failure, and close drain completes
without dropping the retained cleanup record. Termination failures other than
`NotFound` are preserved in pending and cleanup failure state with
`terminate_sent` left false so bounded cleanup retries termination instead of
assuming it was sent; `NotFound` skips failure recording and continues reap
checking, and `retry_cleanup` clears `terminate_sent` on a failed termination
while still attempting nonblocking reap. `Process.cleanup_record()` returns
`?CleanupRecord{ failure, pid, handle }` (typed failure with raw OS code and
nullable native PID and Windows process `HANDLE`) while cleanup is retained,
including after the close callback. Driver `retry_cleanup(process)` provides
nonblocking recovery for an exhausted process: it retries termination when not
yet sent, polls reap, and returns `CleanupOutcome` `.pending` (`WouldBlock`,
record retained), `.reaped` with `ExitStatus` (native cleanup state discarded and
an open handle reusable), or `.failure` (typed raw failure, record retained);
it returns `InvalidArgument` when cleanup is not exhausted. Driver
`take_cleanup(process)` returns `?CleanupRecord`, clearing Tempus native cleanup
state and transferring retained PID/HANDLE ownership to the caller, which
becomes responsible for the retained OS resource. While cleanup is exhausted,
`spawn` and `adopt` reject with `Busy` on an open handle (`Closing` while
closing, and `InvalidArgument` once close completes and unregisters the handle
per `src/loop/loop.zig`) until recovery reaps the child or ownership is taken;
callers keep `Process` storage stable until the retained record is resolved or
taken, including after a close callback. POSIX spawn and adopt reject
non-default `SIGCHLD` dispositions and `SA_NOCLDWAIT` with `InvalidArgument`
because successful adoption takes exclusive normal-exit reaping; the pure
`sigchld_allows_exclusive_reap` guard is tested. Adopted children stay
caller-owned: POSIX adoption takes the pid, detects an immediate exit with
`WNOHANG` as an early completion without arming, and reaps normal exit; rejected
adoption preserves caller ownership. Windows adoption requires a valid borrowed
process `HANDLE`, checks an optional `pid` with `GetProcessId`, duplicates the
handle into a non-inheritable Tempus-owned handle with `DuplicateHandle`, and
closes only its duplicate; the caller keeps the original handle. Adopted cancel
and close only relinquish the watch and pidfd or duplicated handle without
killing or reaping the child, and adopted cancel completes as `Canceled` with no
raw OS code. `kill` is valid only while watching; POSIX accepts a signal 1..64
or defaults to `SIGKILL`, Linux prefers `pidfd_send_signal` with a guarded pid
fallback on `ENOSYS`, and `ESRCH` maps to `NotFound` with raw errno; Windows
validates the child is still active and calls `TerminateProcess` with the signal
value as exit code (or 1). Linux watches pidfd readiness through epoll
persistent registration or io_uring one-shot poll and reaps with nonblocking
`WNOHANG`, falling back to bounded executor wait slices when pidfd is
unavailable; kqueue targets register one-shot `EVFILT_PROC` `NOTE_EXIT` in
bounded slots, reject duplicate tokens or pids with `AlreadyExists`, and report
slot exhaustion as `QueueFull`. Only a raw POSIX `ESRCH` attach failure is
classified as a registration miss (`is_registration_miss`); other attach errors
such as `NotFound`/`ENOENT` propagate unchanged. Miss recovery is sleep-free:
`reap_registration_miss` performs a nonblocking `WNOHANG` check with bounded
`EINTR` retries only, preserves the real exit status when it reaps an exited
child, and otherwise sets `worker_wait` and returns progress so spawn/adopt
complete into the bounded executor wait path (adopt rolls back if the executor
is saturated) instead of sleeping on the loop thread or reporting the attach
error; Windows uses a stoppable bounded executor wait with 10 ms
`WaitForSingleObject` slices and `TerminateProcess`; other POSIX targets use
spawn plus bounded executor wait.
Executor saturation returns `ConcurrencyUnavailable` before acceptance (or
retries a pending wait without a callback), executor shutdown drives
spawned-child cleanup without requiring a wait worker and drains waits, and
stop waits are bounded to 128 slices before a terminal `Timeout`; exhausted
cleanup is retained for caller recovery rather than silently dropped. Limits: no
stdio pipes, environment, working directory, process group/session, detached
mode, shell lookup, or public fork helper; kqueue process filters require 64-bit
user data and return `NotSupported` on 32-bit targets; Windows waits use the
caller executor rather than IOCP; no process exit notification is delivered
inline.

`SignalType(Loop)` and `SignalTypeWith(Loop, Backend)` bind caller-owned loop and
matching executor storage with `init_in_place`; the seam backend must match the
loop backend type. `Signal` is a caller-owned handle (`handle` at offset 0)
created with `init_in_place(callback, close_callback, userdata)`, registered on
the loop, and armed with `start(watcher, kind)` or `start_with_options(watcher,
kind, Options{scope, plan})`; `stop(watcher)` disarms and drains. `Kind` covers
POSIX `interrupt`, `terminate`, `hangup`, `quit`, `user1`, `user2`, and `child`
and Windows `console_break`, `console_close`, `console_logoff`, and
`console_shutdown`; `Scope` is `auto` (default), `thread`, or `process`; `Plan`
is `auto`, `native`, or `executor`. Effective scope resolves `auto` to thread
scope on Linux and process scope on kqueue and Windows; non-Linux explicit
`thread` scope and every non-Linux executor plan return `NotSupported`.
`capabilities()` reports native, console, and fallback support and
`executor_fallback_supported()` is true only on Linux. Validation runs before
acceptance and returns `NotSupported` for unsupported kinds/plans/scopes,
`InvalidArgument` for missing callbacks or unblocked Linux process scope,
`Closing`/`InvalidArgument`/`Busy` for handle state, `AlreadyExists` for
duplicate active kinds or Linux per-signal ownership conflicts, and `QueueFull`
for full bounded registries. Start failures roll back state and
preserve the raw failure through `last_failure()`. Callbacks run only on the
loop thread in the completions phase, never from a signal handler or worker,
may repeat, deliver at most 16 events per turn, and expose `SignalEvent{kind,
count, result}` with typed raw failures. Rearm retries and cancel teardown
retries are bounded to eight attempts (`max_rearm_attempts = 8` and
`max_cancel_attempts = 8`); rearm exhaustion delivers a terminal `Busy` failure
with no OS code, and stop/close drain native cancellation before close callbacks.
Cancel teardown errors are retained in `last_failure`; retry attempts increment
the cancel counter, and exhaustion calls backend `finish_stop` (kqueue
`force_unregister` releases the slot and best-effort disposition guard even when
filter removal keeps failing) before settling pending failure or
clearing/deactivating the watcher; close enters cancel-retry state on stop-begin
failure instead of failing close drain. Callers must quiesce signal senders
across start and teardown. Linux uses a nonblocking CLOEXEC signalfd over epoll
persistent registration or io_uring one-shot poll, owns only the watched signal
bit on the loop thread while armed, restores only that bit on teardown, and
never changes unrelated mask bits including SIGPIPE. A pre-existing blocked bit
is not owned, and a pre-existing pending signal for it is rejected with
`AlreadyExists` instead of consumed; thread-scope senders must target the loop
thread (`tgkill`). A process-wide Linux ownership registry covers both native
signalfd and executor fallback plans and rejects any second watcher for the
same signal before acceptance regardless of loop or thread with `AlreadyExists`
(bounded claim contention returns `Busy`). Watcher-generated pending signals are
drained on setup rollback, stop, close, and executor shutdown because
pre-existing pending signals were rejected before admission. Process scope
requires the caller to block the watched signal in every thread before start;
the backend verifies the calling thread's block bit and never changes a mask.
Linux auto selection with process scope probes signalfd availability without
consuming pending signals and falls back to a bounded executor `Work` per active
watcher that waits in 2 ms `sigtimedwait` slices, increments an atomic pending
count with saturation, wakes the loop, and observes stop and executor shutdown
only at slice boundaries; `.executor` requires process scope (`NotSupported` for
thread scope), saturation returns `ConcurrencyUnavailable` before acceptance
with the watcher idle and retry allowed, worker stop/shutdown drains pending
watcher signals, and an armed executor watcher shut down by the executor
delivers one terminal `Canceled` callback without a raw code. kqueue targets
register persistent `EVFILT.SIGNAL` filters in bounded kqueue slots and coalesce
counts from filter data; explicit `thread` scope and executor plans return
`NotSupported`, while auto resolves to process scope. A refcounted process-wide
disposition guard sets terminating `SIG_DFL` signals to `SIG_IGN` while watched
and restores the saved action when the last watcher leaves, preserves custom
handlers, and rejects `SIG_IGN` for `SIGCHLD` with `NotSupported` without
enabling auto-reap. Windows uses a bounded process-global console registry of 16
atomic slots that installs one `SetConsoleCtrlHandler` on first watcher, records
pending counts and loop IOCP ports without storing caller handles, posts
`PostQueuedCompletionStatus` wakes without invoking callbacks, and atomically
withdraws slots while waiting for in-flight handler invocation before removing
the handler; explicit `thread` scope and executor plans return `NotSupported`,
auto resolves to process scope, and setup failures preserve raw Win32 codes.
Signal and process observer tokens reserve exclusive observer index markers
(fs_event bit 31, process bit 30, signal bit 29) with generation checks;
decoders reject stale or cross-category tokens. Limits: no POSIX signal handler
installation API, no arbitrary or real-time signal numbers, no POSIX signal
emulation on Windows, kqueue filters require 64-bit user data, and Linux signal
masks are per-thread except for caller-managed process scope. Verification
status is tracked in TESTING.md.

## Ownership and Lifetime

| Object | Owner | Lifetime rule |
| --- | --- | --- |
| Loop | Caller | Deinitialize after handles close and requests complete; leaves supplied executor alone |
| std.Io executor | Caller | Outlives the loop while work is outstanding; Tempus neither owns nor deinitializes it |
| Handle | Caller | Stable address from init until its close callback returns; do not reuse memory earlier |
| Request | Caller | Stable address from submission until its callback returns; one active submission per request |
| Read or write buffer | Caller | Borrowed until callback, including after cancellation; do not mutate or free earlier |
| Paths, addresses, result storage | Caller | Borrowed until callback; enough storage is validated before submission |
| Descriptor | Handle after adoption | Closed once pending work settles; duplicate first to keep a reference |
| Process handle/scratch | Caller | Stable until close and retained cleanup resolves; inputs/scratch borrowed |
| Spawned child | Tempus/caller | Bounded cleanup; exhaustion retains PID/HANDLE/failure for retry/take recovery |
| Adopted child | Caller | Watch only; cancel/close relinquish; Windows borrowed process HANDLE duplicated |
| Signal handle | Caller | Stable until close callback; armed mask/filter ownership drained on stop/close |

A handle that is closing rejects new operations with a closing error. Pending
requests either complete normally, complete with `Canceled` when the backend can
withdraw them, or drain to a safe stopping point. Descriptor close happens only
after the platform no longer references it. The close callback then runs on the
loop thread, and only after it returns may the caller release handle memory.

Requests use an explicit state progression:

```text
idle -> submitted -> queued | active -> completing -> callback -> idle
```

`submitted` validates arguments and captures ownership. `queued` covers work in
bounded concurrency or waiting for ordered execution such as a stream write
queue. `active` means the backend or an executor task owns the operation.
`completing` means the result is posted and waiting for the loop thread.
`callback` is the only transition that may run user code. A request is reusable
only after its callback returns.

## Cancellation

Cancellation is explicit and best-effort, matching platform reality without
hiding it:

- If the request is still queued and removable, cancel returns success. The
  request is moved to completion with `Canceled`, and its callback still runs on
  the loop thread. A cancellation synthesized by Tempus without a backend OS
  completion leaves the raw OS code unset (`OsDomain.none`, value 0) rather than
  inventing an `ECANCELED`-style code.
- Explicit operation cancellation through `loop.cancel_operation(io, target,
  cancel)` uses a distinct caller-owned cancel request bound to the same handle,
  or both handle-less for standalone file requests; mismatched handle ownership
  is rejected. The target callback runs first and the cancel callback runs once
  after it; both settle before bound-handle release and close. A canceled target
  reports `Canceled` with the backend's raw OS code
  (`ECANCELED` or 995) because the backend cancellation completion supplies it,
  while a target whose readiness the backend can observe
  or flush before withdrawal keeps its real result and the cancel callback
  reports `Busy`. Kqueue flushes ready target events before removing filters so
  an already ready result is preserved; epoll removes registered interest before
  polling, so it can cancel undelivered readiness like any pending target. IOCP
  keeps overlapped slots and caller buffers live until the matching completion
  packet.
- If an active readiness or overlapped operation can be withdrawn safely, the
  backend requests withdrawal and waits for its completion record. The callback
  reports `Canceled` only after the backend or executor task can no longer touch
  the request or its buffers. A backend-reported cancellation keeps its raw OS
  code; readiness fallback withdrawn locally without a backend code reports
  `Canceled` with `OsDomain.none` and value 0.
- If blocking work is already executing and cannot be interrupted safely, cancel
  returns `Busy`. The operation completes normally with its real result.
- Cancel after completion has begun returns `Busy` or an already-completed
  outcome. No path schedules a second callback.
- Accepted stream cancellation stops suffix resubmission. If late partial write
  progress arrives after cancellation was accepted, the request settles once as
  terminal `Canceled` while retaining the accepted prefix amount; it is not
  replayed or resubmitted. That stream-core terminal result carries no raw OS
  code unless the transport already reported one.
- Cancellation is allowed from any thread and is synchronized through request
  state and the loop completion path. Callback execution remains loop-thread
  only.

Cancellation never frees a request or buffer and never invokes a callback
inline. Callers must keep borrowed memory valid until the callback even when a
cancel call succeeds. When a ready-event batch cannot be posted because the
completion queue is full, the loop retains the unprocessed events in bounded
loop-owned storage, drains queued completions first, and retries the retained
events before the next poll without busy waiting. Loop-thread completion posts
use the same bound: a full queue retains the completing request in loop-owned
storage and drains it in FIFO order after queued completions. Completion capacity for a
target and optional cancel callback is reserved under the queue lock before
destructive backend work, rolled back on error, and committed as one contiguous
pair.

## Errors, Results, and Buffers

Public APIs return explicit Zig error sets. A completed request carries a result
value or an error; success carries progress such as bytes transferred. End of
stream and cancellation are distinct from I/O failures. The raw OS error code is
preserved in the result so callers can diagnose platform-specific causes without
the library formatting messages or allocating strings.

Synchronous validation failures (invalid arguments, closing handle, full
bounded queue) return immediately and do not invoke a callback. Once a request
is accepted, exactly one callback is guaranteed unless the loop is abandoned
with live work, which is a programming error.

Operations copy only where the contract requires it. Read and write paths use
caller buffers directly. OS APIs that allocate internally, such as address
resolution, release their temporary storage before the callback and copy results
into caller-provided capacity; insufficient capacity is a typed error, not a
silent truncation.

Stream write queues and accept queues are bounded by caller-configured capacity.
A full queue returns `QueueFull` and never drops queued data. A partially
completed write retains its FIFO head, resubmits only the unsent suffix, rejects
zero progress without spinning, and reports one deferred callback with cumulative
progress or the terminal failure while retaining the accepted prefix amount.
Shutdown waits for every accepted write to settle. Reads keep at most one active
read per stream unless a documented API states otherwise.

## Source Layout

`build.zig`, `build.zig.zon`, the M14 scripts and fixtures (merged PR #72-#77
pieces and Python release/benchmark scripts and tests), and the implemented paths in
the tables below exist through M13 plus M14, organized into subsystem directories
(`core/`, `loop/`, `executor/`, `platform/`, `stream/`, `network/`, `random/`,
`process/`) while `src/root.zig` stays the stable public
entry. The planned paths define ownership and dependency direction for the
remaining work under `src/c_api/`, with M16 adapters and experiments under
`src/loop/` and examples; these planned paths have no empty stub files.
Policy-gated M15 C facade paths are future only. The last column cites primary
upstream files as
read-only comparison points; [COUNTERPARTS.md](COUNTERPARTS.md) holds pinned
paths, behavioral contrasts, and deliberate differences for every row. Short
aliases: `uv` = libuv, `xev` = libxev, `zio` = zio.

### Implemented (M0-M13 and merged M14 slice)

| Path | Responsibility | Counterparts (read-only) |
| --- | --- | --- |
| `build.zig`, `build.zig.zon` | Module, checks, tests, package steps; no deps | uv CMake; xev/zio build.zig |
| `scripts/*.py` | Developer-only Python 3 release/benchmark scripts | tempus release tooling |
| `src/root.zig` | Public entry, re-exports, executor aliases | uv include/uv.h; xev main.zig; zio ev/root.zig |
| `src/core/error.zig` | Errors, raw OS code, mapping | uv uv/errno.h; xev backend; zio os/posix.zig |
| `src/loop/loop.zig` | Lifecycle, phase, time, alive, retained events | uv unix/core.c; xev loop.zig; zio ev/loop.zig |
| `src/loop/config.zig` | Phases, config, poll timeout | uv unix/core.c; xev loop.zig; zio ev/loop.zig |
| `src/loop/handles.zig` | Handle walk list | uv uv-common.c; xev watchers |
| `src/loop/close.zig` | Close queue draining | uv unix/core.c; xev loop.zig |
| `src/loop/ops.zig` | Op driver, cancel, rollback/publish, retained | xev backend/*.zig; zio ev/completion.zig |
| `src/core/handle.zig` | State, ref/unref, close order | uv uv-common.c; xev watchers; zio completions |
| `src/core/request.zig` | State machine, links, cancel | uv include/uv.h; xev backend; zio ev/completion.zig |
| `src/core/completion.zig` | FIFO splice, callback batch | uv unix/core.c; xev queue.zig; zio ev/loop.zig |
| `src/loop/timer.zig` | Heap, immediate FIFO merge, poll timeout | uv timer.c; xev watcher/timer.zig; zio ev/loop.zig |
| `src/loop/timer_fifo.zig` | Intrusive immediate FIFO, sequence order | uv timer.c; xev heap.zig; zio ev/heap.zig |
| `src/loop/observers.zig` | Idle/prepare/check/poll/FsPoll registry | uv poll.c; xev stream; zio loop.zig |
| `src/loop/async.zig` | Async send/wake merge, close drain | uv unix/async.c; xev watcher/async.zig; zio ev/loop.zig |
| `src/loop/drive.zig` | Driver, retained completions, close batching | uv unix/core.c; xev loop.zig; zio ev/loop.zig |
| `src/loop/snapshot.zig` | Bounded fair snapshots, state recheck | uv uv-common.c; xev watchers; zio ev/loop.zig |
| `src/loop/observers_driver.zig` | Poll callbacks, rearm, drain | uv unix/poll.c; xev epoll.zig; zio ev/loop.zig |
| `src/loop/poll_rearm.zig` | Poll rearm retry/rollback, capability | uv unix/poll.c; xev epoll.zig |
| `src/loop/async_driver.zig` | Async phases, wake, close drain | uv unix/async.c; xev async.zig; zio completion.zig |
| `src/loop/fs_event_driver.zig` | Watch prep/registration/delivery | uv unix/fs.c, win/fs-event.c; zio fs.zig |
| `src/loop/stream_driver.zig` | Socket ops, waiters | uv unix/stream.c; xev backend ops; zio net.zig |
| `src/loop/stream_driver/types.zig` | Socket slot/token types, ready syscalls | xev backend ops; zio net.zig |
| `src/loop/stream_driver/liveness.zig` | Pending stream/completion liveness counters | tempus loop driver |
| `src/platform/platform.zig` | Platform export/select/alias | uv unix/internal.h; xev backend.zig; zio ev/backend.zig |
| `src/platform/contract.zig` | Shared events, selection policy | uv uv.h; xev backend.zig; zio ev/backend.zig |
| `src/platform/posix.zig` | POSIX helpers and mapping | uv unix/internal.h; xev posix.zig; zio os/posix.zig |
| `src/platform/wake_gate.zig` | Cache-line `WakeGate`, `WakeMetrics`, `WakeHint` records | tempus wake contract |
| `src/platform/epoll.zig` | Epoll persistent streams, wake metrics | uv unix/linux.c; xev epoll; zio epoll |
| `src/platform/epoll_fault.zig` | Epoll MOD/DEL fault seam, raw capture | tempus epoll tests |
| `src/platform/io_uring.zig` | Ring SQ/CQ, cancel | uv unix/linux.c; xev io_uring.zig; zio linux/io_uring.zig |
| `src/platform/io_uring/sys.zig` | Ring syscalls and probes | uv unix/linux.c; xev io_uring.zig; zio linux/ |
| `src/platform/io_uring/datagram.zig` | sendmsg/recvmsg SQEs | xev io_uring.zig; zio linux/io_uring.zig |
| `src/platform/io_uring/state.zig` | Budget, IDs, slot free lists, staged order | uv unix/linux.c; xev io_uring.zig |
| `src/platform/io_uring/cqe.zig` | Pure CQE classification and ownership | uv unix/linux.c; xev io_uring.zig |
| `src/platform/io_uring/types.zig` | Shared ring types and layout | uv unix/linux.c; xev io_uring.zig |
| `src/platform/io_uring/optional.zig` | Opt-in files, buffers, multishot | xev io_uring.zig; zio linux/ |
| `src/platform/linux.zig` | Probe and epoll fallback | uv unix/linux.c; xev epoll.zig; zio backends/linux.zig |
| `src/platform/kqueue.zig` | kqueue filters, wake, update, cancel | uv unix/kqueue.c; xev kqueue.zig; zio kqueue.zig |
| `src/platform/kqueue/types.zig` | kqueue config, slots, udata, helpers | uv unix/kqueue.c; xev kqueue.zig |
| `src/platform/kqueue/{events,wake}.zig` | User events, gated wake, wait transitions | xev kqueue.zig; zio kqueue.zig |
| `src/platform/windows.zig` | IOCP overlapped, bind, wake, cancel | uv win/core.c; xev iocp.zig; zio iocp.zig |
| `src/platform/windows/{readiness,wake}.zig` | IOCP readiness and gated wake helpers | xev iocp.zig; zio iocp.zig |
| `src/platform/windows/sys.zig` | Win32 declarations, wrappers, clock | uv win/winsock.c; xev windows.zig |
| `src/platform/windows/net.zig` | Winsock socket/datagram APIs and extensions | uv win/winsock.c; xev windows.zig |
| `src/platform/windows/winsock_startup.zig` | Pure Winsock startup state machine | uv win/winsock.c; xev windows.zig |
| `src/platform/windows/datagram.zig` | Overlapped WSARecvFrom/WSASendTo slots | uv win/udp.c; xev windows.zig |
| `src/platform/socket.zig` | Cross-platform TCP/UDP socket wrapper | uv unix/tcp.c; xev watcher/tcp.zig |
| `src/platform/datagram.zig` | Native datagram metadata, endpoint encode/decode | uv unix/udp.c; xev watcher/udp.zig |
| `src/platform/posix/net.zig` | POSIX socket and datagram result helpers | uv unix/tcp.c; xev posix.zig |
| `src/executor/executor.zig` | `std.Io`, slots, posting | uv threadpool.c; xev ThreadPool.zig; zio ev/thread_pool.zig |
| `src/executor/state.zig` | Lifecycle and slot states | uv threadpool.c; xev ThreadPool.zig; zio ev/thread_pool.zig |
| `src/executor/work.zig` | Generic work, loop callback | uv threadpool.c; xev ThreadPool.Task; zio completion.zig |
| `src/stream/stream.zig` | Generic stream core, bounds, retry | uv unix/stream.c; xev stream.zig; zio net.zig |
| `src/stream/requests.zig` | Stream requests, progress | uv include/uv.h; xev stream.zig; zio completion.zig |
| `src/stream/admission.zig` | Race-aware admission, close cancel | xev stream; zio completion.zig |
| `src/network/tcp/tcp.zig` | TCP stream/listener API and endpoints | uv unix/tcp.c; xev watcher/tcp.zig; zio net.zig |
| `src/network/tcp/requests.zig` | Stable accept/connect requests | uv uv.h; xev tcp.zig; zio completion.zig |
| `src/network/tcp/transport.zig` | TCP transport hooks and connect flow | uv unix/stream.c; xev tcp.zig |
| `src/network/tcp/listener.zig` | Listener, bounded accept queue, close drain | uv unix/tcp.c; xev tcp.zig |
| `src/network/udp/udp.zig` | UDP bind/send/receive, cancel/close | uv unix/udp.c; xev watcher/udp.zig; zio net.zig |
| `src/network/udp/requests.zig` | UDP requests, source/truncation | uv uv.h; xev udp.zig; zio completion.zig |
| `src/stream/pipe.zig` | Pipe/Unix socket/named pipe streams | uv unix/pipe.c, win/pipe.c; xev stream.zig |
| `src/stream/tty.zig` | Terminal/console streams and controls | uv unix/tty.c, win/tty.c; xev stream.zig |
| `src/platform/pipe.zig` | Descriptor/handle wrapper, SIGPIPE-safe I/O | uv unix/pipe.c, win/pipe.c; xev posix.zig |
| `src/platform/tty.zig` | Terminal/console capabilities and controls | uv unix/tty.c, win/tty.c; xev stream.zig |
| `src/filesystem/{fs,admission}.zig` | FS plan, admission, FsPoll, tree/copy | uv fs.c; zio |
| `src/filesystem/sendfile.zig` | Direct ring sendfile chunk state | uv fs.c; zio fs.zig |
| `src/filesystem/worker.zig` | Worker transfers, cancel, 64-bit progress | uv fs.c; zio |
| `src/filesystem/fs_event.zig` | Native filesystem event handles | uv unix/fs.c, win/fs-event.c; zio fs.zig |
| `src/loop/fs_event_driver/token.zig` | fs_event observer token encoding | uv unix/fs.c; zio |
| `src/platform/fs.zig`, `src/platform/fs/*` | FS facade, path/tree/transfer helpers | uv unix/fs.c; zio fs.zig |
| `src/platform/fs_event.zig` | fs_event dispatch and validation | uv unix/fs.c, unix/kqueue.c, win/fs-event.c |
| `src/platform/fs_event/*.zig` | inotify/kqueue/IOCP prep and register | uv unix/fs.c, unix/kqueue.c, win/fs-event.c |
| `src/network/dns.zig` | Async DNS over bounded executor | uv unix/getaddrinfo.c; zio dns/; c-ares |
| `src/platform/dns*` | DNS facade, types, POSIX/Windows lookup | uv unix/getaddrinfo.c; win/getaddrinfo.c |
| `src/random/random.zig` | Async OS entropy fill over bounded executor | uv random.c; zio random.zig |
| `src/platform/random.zig` | Native entropy sources, chunk seam, raw errors | uv unix/random-*.c, win/util.c |
| `src/process/{process,handle,driver,delivery}.zig` | Process lifecycle/delivery | uv process.c; zio process.zig |
| `src/loop/process_driver.zig`, `process_driver/token.zig` | Process hooks, tokens | uv unix/process.c |
| `src/platform/process*` | Process facade, POSIX/Linux/kqueue/Windows backends | uv unix/process.c, win/process.c |
| `src/process/signal.zig`, `src/loop/signal_driver*` | Signal watchers/fallback | uv unix/signal.c; zio signal.zig |
| `src/platform/signal*`, `kqueue/signal.zig` | Signal backends/guard/console | uv unix/signal.c, win/signal.c |
| `src/core/simd.zig` | Comptime ISA gating, width, vector helpers | xev simd; zio |
| `src/core/layout.zig` | Comptime ABI size/align/offset/cache-line proofs | xev layout; zio |
| `src/stream/simd.zig` | Scalar/vector scan, checksum, copy kernels | xev stream; zio |
| `src/stream/stream_dispatch.zig` | Stream dispatch extracted for line budget | xev stream; zio |
| `src/network/udp/simd.zig` | Scalar/vector endpoint/address compare | xev udp; zio |
| `src/loop/metrics.zig` | Zero-allocation loop/backend/timer counters | uv metrics.rst; xev |
| `src/loop/lifecycle.zig` | Loop storage init/deinit extraction | xev loop; zio loop |
| `src/platform/io_uring/ops.zig` | Line-budget Linux op extraction | xev io_uring; zio |
| `src/platform/linux/stream_ops.zig` | Linux stream watch/rearm/finish, fault capture | xev io_uring; zio |
| `bench/*.zig` | Zero-dependency ReleaseSafe benchmark suite | xev src/bench; zio ev/test |
| `bench/diagnostics/*.zig` | Opt-in phase/producer/gate/variant diagnostic drivers | tempus perf diagnostics |
| `bench/README.md`, `bench/charts/*.svg` | Generated comparison summary and pure-SVG charts | tachyon benches |
| `scripts/bench_compare/*` | Stdlib-only ReleaseFast comparison runner, report, charts | tempus release tooling |
| `scripts/bench_compare/harnesses/*` | Pinned external competitor harnesses (not linked) | libuv; libxev; zio; zix |
| `.github/workflows/bench-compare.yml` | Split-permission comparison and refresh workflow | tempus release tooling |
| `tests/platform-test/wake_gate_test.zig` | Gate transitions, RMW, contention | tempus tests |
| `tests/platform-test/{epoll,io_uring,kqueue,iocp}_wake_gate_test.zig` | Backend wake-gate parity | tempus tests |
| `tests/perf-test/perf_validator_gate_test.zig` | Validator gate for wake records | tempus tests |
| `tests/simd-test/{differential_test,simd_cases}.zig` | Scalar-vs-vector differential cases | tempus tests |
| `tests/perf-test/{perf_gate_test,perf_fixtures}.zig` | Counter/layout/perf gate and fixtures | tempus tests |
| `tests/perf-test/perf_live_fixtures.zig` | Live backend workload fixtures | tempus tests |
| `tests/perf-test/linux_backend_test.zig` | Forced epoll/io_uring workloads | tempus tests |
| `tests/perf-test/linux_async_controls_test.zig` | Controlled async_wake variant safety | tempus tests |
| `tests/perf-test/{workloads,workload_*_helpers}.zig` | Backend workload bodies and helpers | tempus tests |
| `tests/perf-test/{validator*,perf_gate_helpers}.zig` | Validator and shared perf-gate assertions | tempus tests |
| `tests/stress-test/cancellation_close_stress_test.zig` | Fixed-seed cancel/close and boundary stress | tempus tests |
| `tests/contract-test/platform_parity_test.zig` | Native and Linux backend parity invariants | tempus tests |
| `tests/support/tcp_session.zig` | Shared connected loopback TCP session fixture | tempus tests |
| `tests/loop-test/kind_count_test.zig` | O(1) active/closing kind counts | tempus tests |
| `tests/loop-test/scan_{boundary,fastpath}_test.zig` | Bounded sparse scan tests | tempus tests |
| `tests/loop-test/{async_wake_hint,stream_liveness}_test.zig` | Pending liveness and wake tests | tempus tests |
| `tests/check-test/{m13_surface,m13_perf_surface}_test.zig` | M13 public/counter surface checks | tempus layout |
| `scripts/test_*.py` | Developer-only unittest release/workflow tests (excluded from fetch) | tempus release tooling |
| `tests/support/{counting_allocator,fake_backends}.zig` | Allocation/backend fixtures | tempus tests |
| `tests/process-test/*` | Process lifecycle/cleanup, race, and live cases | uv test/process; zio process_wait |
| `tests/signal-test/*` | Signal lifecycle/live/fallback cases | uv test/signal; zio signal |
| `tests/platform-test/signal_*_test.zig` | Signal platform mask/registry/kqueue cases | tempus signal tests |
| `tests/support/{process_backend,fake_signal_backend}.zig` | Process/signal fixtures | tempus tests |
| `src/platform/windows/pipe.zig` | Named-pipe validation, console wrappers | uv win/pipe.c; xev windows.zig |
| `src/platform/windows/stream.zig` | Stream/pipe IOCP submission helpers | uv win/stream.c, win/pipe.c; xev iocp.zig |
| `src/loop/stream_driver/pipe.zig` | Pipe submission over loop token driver | uv unix/stream.c; xev backend ops |
| `src/loop/stream_driver/attach.zig` | Waiter attach, sync, retry, reclaim, close | uv stream.c; xev backend ops |
| `tests/platform-test/epoll_persistent*_test.zig` | Epoll persistent, fault, and reclaim tests | tempus epoll tests |
| `tests/main.zig`, `tests/support.zig`, `tests/support/*` | Harness and fixtures | uv test/run-tests.c; xev/zio tests |
| `tests/support/fake_stream_backend.zig` | Deterministic direct/readiness stream backend | tempus stream driver tests |
| `tests/support/socket_pair.zig` | Connected nonblocking loopback socket pair | tempus readiness stream tests |
| `tests/support/fs_event_backend.zig` | Deterministic filesystem event/cancel backend | tempus fs_event tests |
| `tests/support/{fs_tree_fixture,fs_tree_seams}.zig` | Junction fixtures and reparse/tree seams | tempus tree tests |
| `tests/fs-test/{copy_fixture,direct_cases,live_cases,fs_event_live_cases}.zig` | Case helpers | tempus fs |
| `tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases}.zig` | Watcher cases | tempus |
| `tests/platform-test/fs_event_windows_protocol_cases.zig` | Notify protocol cases | tempus |
| `tests/loop-test/{ops_admission,ops_write,standalone_ops}_test.zig` | Loop op admission/file tests | tempus tests |
| `tests/support/ops_write_backend.zig` | Deterministic read/write/rollback/cancel op fixture | tempus op driver tests |
| `tests/fs-test/{fs,fs_admission,fs_plan,fs_poll,fs_poll_update}_test.zig` | FS baseline and poll | tests |
| `tests/fs-test/{fs_event,fs_event_hardening}_test.zig` | fs_event delivery, async prep, races | tests |
| `tests/platform-test/{iocp_fs_event,kqueue_fs_event}_test.zig` | Backend fs_event cleanup/rearm | tests |
| `tests/dns-test/*` | DNS seam, platform, cancel, drain | tempus tests |
| `tests/random-test/random_test.zig` | Entropy native/seam, chunks, cancel, drain | tempus tests |
| `tests/check-test/{layout,root_surface,style,support}_test.zig` | Layout, root, style, support | tempus layout |
| `tests/check-test/m11_surface_test.zig` | M11 root/platform surface | tempus layout |
| `tests/process-test/*`, `tests/signal-test/*` | M12 tests | tempus layout |
| `tests/check-test/style_{core,naming,rules,tree}.zig` | Syntactic style scan helpers | tempus layout |
| `tests/async-test/`, `tests/observers-test/`, `tests/stream-test/` | Test suites | uv tests; xev/zio tests |
| `tests/{tcp,udp,pipe,tty,platform}-test/` | Transport and platform tests | uv tests; xev/zio tests |

M6 TCP test files are `tests/tcp-test/accept_queue_test.zig`,
`tcp_test.zig`, `tcp_refusal_test.zig`, `stream_capability_test.zig`,
`stream_fallback_test.zig`, `stream_teardown_test.zig`, and
`token_routing_test.zig`; `socket_test.zig`, `iocp_stream_test.zig`, and
`iocp_udp_test.zig` are under `tests/platform-test/`. M7 UDP test files are
`tests/udp-test/udp_test.zig`, `udp_deterministic_test.zig`,
`udp_deterministic_lifecycle_test.zig`, and `udp_ring_capability_test.zig`. M8
pipe/TTY test files are `tests/pipe-test/pipe_test.zig`,
`tests/tty-test/tty_test.zig`, and `tests/platform-test/iocp_pipe_test.zig`,
with Windows binding coverage in `tests/platform-test/iocp_binding_test.zig`.
Winsock startup state coverage lives in
`tests/platform-test/winsock_startup_test.zig`. M10 tree, transfer, and watcher
coverage spans `tests/fs-test/{fs_tree,tree_hardening,copy,copy_hardening}_test.zig`,
`tests/fs-test/{fs_event,fs_event_hardening}_test.zig`, case helpers
`tests/fs-test/{copy_fixture,direct_cases,live_cases,fs_event_live_cases}.zig`,
support fixtures `tests/support/{fs_tree_fixture,fs_tree_seams}.zig`, and
platform cases `tests/platform-test/{fs_event_kqueue_cases,fs_event_windows_cases}.zig`
and `tests/platform-test/fs_event_windows_protocol_cases.zig`. M11 DNS and
entropy test files
are `tests/dns-test/dns_test.zig`, `tests/dns-test/dns_platform_test.zig`,
`tests/dns-test/dns_lifecycle_test.zig`, `tests/random-test/random_test.zig`,
and `tests/check-test/m11_surface_test.zig`, covering deterministic resolver
and entropy seams, gated loop-thread completions, native numeric/loopback DNS
round trips, EAI/WSA typed mapping with raw codes, native conversion capacity
and entry copying, borrowed storage, queued/active cancel, backpressure,
admission rollback, shutdown drain, entropy zero/boundary fills, raw failures,
chunked progress, and root/platform exports. M13 adds
`tests/simd-test/{differential_test,simd_cases}.zig`,
`tests/perf-test/{perf_gate_test,perf_fixtures,perf_live_fixtures,linux_backend_test,linux_async_controls_test}.zig`,
`tests/perf-test/{workloads,workload_core_helpers,workload_helpers}.zig`,
`tests/perf-test/{workload_lifecycle_helpers,workload_tcp_helpers,workload_udp_helpers}.zig`,
`tests/loop-test/kind_count_test.zig`,
`tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig`, and
`tests/support/{counting_allocator,fake_backends}.zig`. M13 contracts:
`tempus.simd` gates vector code by comptime ISA (`Isa`, `active_isa`,
`active_width`, `vector_enabled`) with scalar fallback, aligned/unaligned
`@Vector` helpers, and zero assembly; `tempus.stream.simd`/`tempus.stream_simd`
and `tempus.udp.simd`/`tempus.udp_simd` keep a scalar oracle as the correctness
definition and cover scan, framing, validation, checksum, copy/gather/scatter,
and endpoint/address compare with explicit tails and no over-read.
`tempus.layout` proves ABI-aware size, alignment, offset, and cache-line
separation for M1-M5 hot records at comptime; `tempus.metrics` provides
zero-allocation `BackendCounters` (`poll_syscalls`, `submit_syscalls`,
`reap_syscalls`, `wake_syscalls`, `syscalls`), `TimerCounters` (`arms`,
`rearms`, `disarms`, `pops`, `immediate_arms`, sift steps and maxima),
`LoopCounters` (`iterations`, `polls`, `ready_events`, batch maxima, timer sift
maxima), and `Snapshot`/`delta`. Loop phases use O(1) active/closing per-kind handle counts
and skip empty-kind scans; loop-thread completion posting does not issue
redundant wake syscalls; merged PR #77 adds bounded sparse scans and pending
stream/completion liveness tracking in `src/loop/stream_driver/liveness.zig`
and `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
listed in `tests/check-test/layout_test.zig`; Linux io_uring accounts userspace CQ reaping so
`reap_syscalls` is 0 when ready CQEs are reaped without an extra syscall.
`src/stream/stream_dispatch.zig`, `src/loop/lifecycle.zig`,
`src/platform/io_uring/{ops,cqe}.zig`, and `src/platform/linux/stream_ops.zig` are
line-budget extractions; `zig build bench` runs the ReleaseSafe
`bench/{main,harness,simd_bench,parity}.zig` suite with `-Dbench-section`,
`-Dbench-workload`, and `-Dbench-backend` options, `zig build bench-optional`
runs `bench/{io_uring_optional_bench,io_uring_optional_support}.zig` for
capability-gated multishot/registered-buffer spin and bounded-block comparison
with payload checks and CPU p99, and `zig build profile-install` builds
`bench/io_uring_profile.zig` for reproducible `perf_event_open` IP sampling plus
backend counters. `zig build check` compiles these executables on all 21 cross
targets including compile-only `arm-linux-musleabihf`. The syntactic style scanner in
`tests/check-test/style_test.zig` with helpers `style_core.zig`,
`style_naming.zig`, `style_rules.zig`, and `style_tree.zig` scans `build.zig`,
`bench/**/*.zig`, `src/**/*.zig`, and `tests/**/*.zig` (not `scripts/`) for
snake_case file
names, 120-column lines, 600-line files, naming, type-valued constants, named
test strings `<Area>: <behavior>`, markers, builtins, catch reasons, literal
`while (true)` reasons, and direct `tests/main.zig` aggregation. It is
syntactic: it does not prove types or bounds, accepts lowercase type-factory
calls only from declared or repository `type`-returning names, and requires a
reason comment only for literal `while (true)` without checking the stated bound
or other loop forms. `tests/check-test/layout_test.zig` verifies grouped source
directories, removed flat paths, and listed test/helper paths including
`tests/tcp-test/accept_queue_test.zig`, M13 SIMD/perf/check paths, M14
stress/parity/validator paths, timer paths
`src/loop/timer_fifo.zig` and
`tests/loop-test/{handle_reuse,timer_fastpath}_test.zig`, PR #77 paths
`src/loop/stream_driver/liveness.zig` and
`tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
`scripts/verify_release.py`, `scripts/test_verify_release.py`, and `bench/`
sources. Merged PR #72/`413dbf7`, PR #74/`5115013`, PR #73/`5addf75`, PR #75
(`57e8f9a` as merge `3a14e4b`), PR #76 (head
`2e70490a4387de4a754ac9851f57741808d32977`, merged as `f5fc026` with all 31
hosted checks green), and PR #77 (`bfb7a17`) are recorded in TESTING.md, along
with historical PR #74 manual and issue-comment `/bench` runs and refactored
`/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` (12 backend and 6 parity records,
zero failures; workflow evidence only). M14 contracts:
`tests/stress-test/cancellation_close_stress_test.zig` runs bounded fixed-seed
native cancellation/close variants, deterministic timer/boundary cases, and
three fixture setup regression tests;
`tests/contract-test/platform_parity_test.zig` with
`tests/support/tcp_session.zig` compares native close/cancel/EOF/handle-release
invariants and Linux forced epoll/io_uring summaries;
`tests/perf-test/validator.zig` rejects workload failures, incomplete
operations, unexpected bytes, post-init allocations, leaked bytes, and
timer/completion/ready/close batch overruns, and `bench/parity.zig` validates
every emitted measurement record. Embedded `handle.Handle` fields in `Stream`,
`Listener`, `FsEvent`, and poll handles are pinned at offset 0 with `align(16)`;
parent recovery uses `@alignCast` and offset-0 helpers (`Stream.from_handle`,
listener parent casts) instead of unchecked `@fieldParentPtr` (merged in PR
#75). `build.zig` installs `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`
and wires `zig build package` and development-only `zig build verify-release`;
`scripts/verify_release.py` (Python 3 standard library) checks manifest
dependency/path validation (rejecting `scripts`), `build.zig.zon`/`CHANGELOG.md`/
`README.md` version alignment (`0.1.0`, `Unreleased`), optional tag
`v<version>`/`<version>` matching, archive magic, and metadata byte equality;
`scripts/test_verify_release.py` (unittest) covers validation and a clean
package-subset build without scripts or Python. Other developer-only scripts
`scripts/bench_authorize.py` and `scripts/bench_report.py` with unittest tests
implement and validate the `/bench` workflow; all scripts and tests are excluded
from package fetch and not needed to build the library or run `zig build test`.
`.github/workflows/bench.yml` configures a main-only, trusted-checkout
manual/`/bench` benchmark flow with workflow-level `permissions: {}`, current
admin/write permission checks, open-PR and pinned-SHA requirements, a
`contents: read` benchmark job running `zig build bench` and uploading a 7-day
artifact, and a validated artifact link comment. Original PR #74 live `/bench`
runs remain historical in TESTING.md; refactored run `53107901809` on PR #78
head `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment` with artifact
`bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6` carrying 12
backend and 6 parity records and zero failures (workflow evidence only, not a
parity pass). Local package/verify-release/test checks are recorded in
TESTING.md; `0.1.0` is
unreleased and release readiness and matching tag verification are recorded
there without a publication gate.

### Wake gate and benchmark comparison contracts

- `WakeGate` in `src/platform/wake_gate.zig` is a three-state handshake
  (`awake = 0`, `notified = 1`, `sleeping = 2`) isolated in one full cache line
  with comptime size/alignment assertions in `src/platform/wake_gate.zig` and
  `src/core/layout.zig`. Every producer `notify` is a `.seq_cst` swap to
  `notified`; an awake notify still marks `notified` so the loop cannot sleep
  past it, while only a notify that observes `sleeping` returns true and issues
  an OS wake. The loop thread owns `enter_sleep` (`.seq_cst` CAS `awake ->
  sleeping`, downgrading to timeout `0` when `notified`), `exit_sleep`
  (loads `.seq_cst` first, preserving `.notified` without a failing CAS while a
  raced notification still goes through the `.seq_cst` failed-CAS branch with a
  deterministic test seam), and `consume_awake` (nonblocking drain only). `WakeGate`, `WakeMetrics`, and
  the loop's full-cache-line `WakeHint` in `src/loop/loop.zig` eliminate false
  sharing between producers and loop-thread state; concurrent producers still
  share one gate line (true sharing), and public `Async` layout is unchanged.
- `WakeMetrics` is a separate padded record from `WakeGate`, `WakeHint`, and
  loop-thread `BackendCounters`. `wake_calls` counts presented backend wake
  requests including gate-suppressed calls; `wake_syscalls` counts actual OS
  wake or drain attempts admitted by the gate: epoll eventfd writes and drain
  reads, io_uring gated eventfd writes plus `POLL_ADD` fallback drain reads (the
  in-ring wake read drains without a separate syscall), kqueue
  `EVFILT_USER`/`NOTE_TRIGGER` `kevent` attempts including bounded `EINTR`
  retries, and IOCP `PostQueuedCompletionStatus` calls. kqueue and IOCP expose
  `metrics()` with wake scope independent of kernel filter changes, and
  `syscalls = poll_syscalls + wake_syscalls` on those backends.
- Linux io_uring probes once at init for `WakeMode`: in-ring
  `IORING_OP_READ` wake drain when the kernel polls the nonblocking eventfd
  without blocking an io-wq worker, otherwise the `poll_add_drain` fallback on
  `-EAGAIN` with no live switch or replay. The 8-byte `wake_buf` is allocated
  once on the heap so it stays stable across backend moves, freed only after
  `cleanup_in_flight()` and `ring.deinit()`, and normal error-free returns call
  `exit_sleep()` then `consume_awake()` while errors preserve `.notified`.
- `build.zig` adds `-Dbench-optimize=safe|fast` (default `safe`) applied
  consistently to `bench_tempus`, `bench_counting`, `bench_workloads`, and the
  bench root, plus a separate `bench-install` step using `addInstallArtifact`;
  default `zig build`, package metadata, and `build.zig.zon` dependencies and
  package paths are unchanged. `scripts/bench_compare/` and its standalone
  harnesses under `scripts/bench_compare/harnesses/` use only the Python 3
  standard library for orchestration/reporting and stay external to the
  library; competitor source is materialized only in an external cache at
  pinned revisions and is never vendored or linked. `bench/README.md` keeps
  generated results between `<!-- bench-results:start -->` and
  `<!-- bench-results:end -->`, `report.py --check` verifies deterministic
  output, and `bench/charts/*.svg` are deterministic pure-SVG files.
  `.github/workflows/bench-compare.yml` sets `permissions: {}`, runs a read-only
  `ubuntu-24.04` compare job and a trusted-checkout default-branch-guarded
  refresh job, aligns Peak RSS on Linux via `/proc/self/status` `VmHWM` with a
  `getrusage` fallback, and writes only the five allowlisted files; historical
  live run `53169994833` passed both jobs and PR #89 merged the refreshed files
  at `d84a213`; run `53260651276` at `07c173b` passed both jobs and PR #97
  (`a6145b9`, `[skip ci]`) merged the refreshed files, verified with
  `report.py --check` on the downloaded artifact (workflow evidence only, not a
  parity pass).
- `bench/diagnostics/` provides the opt-in `zig build diagnostics` drivers
  (`phase`, `producer`, `gate`, `variants`) with `-Ddiagnostics-optimize=safe|fast`
  (default `fast`), and `zig build check` compiles the diagnostic drivers on
  Linux targets. Producer instrumentation requires an explicit guarded root
  opt-in: a `tempus_profile` namespace carrying `tempus_diagnostic_profile_abi`
  value 1 and the complete hook surface; absent or unrelated root declarations
  stay disabled and compile out of normal builds completely
  (`tempus.async.profiling_enabled == false`). Profiling keeps thread-local
  timing cursors and portable counters (64-bit atomics on 64-bit targets,
  spinlock-protected 64-bit totals on 32-bit targets) under a documented
  per-thread single-producer contract. Phase timing uses the existing cold
  `phase_hook`,
  and gate timing uses public `WakeGate` methods. Controlled
  `AsyncWakeControls` reject blocking-without-watchdog and zero-timeout
  combinations before acceptance, guarantee bounded timeouts including helper
  stalls on both Linux backends, and keep bounded watchdog-free variants as
  safe profiling equivalents. Observed commands and provisional results live
  in `bench/perf-wake.md`.

### Planned (remaining slices; M15 C facade is policy-gated only)

| Path | Responsibility | Counterparts (read-only) |
| --- | --- | --- |
| `src/loop/staging.zig`, `src/loop/task.zig` | M16 loop retry and continuation adapters | xev queue, zio completion |
| `examples/shards.zig` | M16 caller-managed loops and Async | uv async, zio LoopGroup |
| `include/tempus.h`, `src/c_api/c_api.zig` | M15 gated C facade; no C ABI now | uv include/uv.h; xev src/c_api.zig |

Platform modules are imported only by the shared layer through comptime
selection. Core modules do not branch on individual operating systems unless
mapping a documented platform difference.

## API Coverage

| Category | Target operations |
| --- | --- |
| Loop and wake | init, close, run, run_now, stop, update_time, now, alive, handle walk, ref, unref, async send |
| Timers and loop observers | timer start and stop, idle, prepare, check, poll |
| Streams | TCP/UDP, pipes/Unix sockets, Windows named pipes, TTY/console streams and controls |
| Filesystem I/O | open, close, read, write, stat, access, chmod, chown, utime, link, mkdir, rename, unlink, fs_poll |
| Filesystem tree and links | readlink, realpath, walk, copyfile, sendfile; native fs_event |
| Name resolution and entropy | getaddrinfo, getnameinfo, OS random (M11) |
| Process and signals | spawn/adopt/exit/kill, bounded cleanup recovery (M12); signal watchers with Linux fallback |
| Work requests | generic blocking work request over supplied `std.Io`; bounded, cancellable, completed |
| Lifecycle | request cancel, handle close callback, per-operation result with raw OS code |

Intentional non-goals for the baseline:

- no libuv C ABI, `uv_*` names, C callbacks, or ABI revisioning,
- no thread, mutex, condition, barrier, or semaphore wrappers; use Zig std,
- no buffer, queue, or allocator utility library,
- no environment-variable configuration, no process-global pool, and no
  Tempus-owned second thread pool,
- no TLS, HTTP, or protocol implementations above raw streams,
- no fork helper or dynamic library loading,
- no process stdio piping, environment/working-directory options, process groups,
  sessions, detached mode, or shell lookup; no POSIX signal handler installation
  API or arbitrary signal sets,
- no liburing, libuv, or third-party io_uring wrapper; use only Zig std directly.

Platform features that do not exist on a target return `NotSupported` rather
than silently emulating different semantics. Native `fs_event` uses Linux
inotify over epoll/io_uring readiness, kqueue vnode events on BSD/macOS, and
Windows overlapped ReadDirectoryChangesW with IOCP cancellation/drain. Path
preparation runs on the caller-supplied bounded executor touching only caller
state; backend registration runs on the loop in the completion phase, pending
starts drain on stop/close, and failures preserve raw OS codes. Flags expose
create, delete, modify, rename, attrib, revoked, and overflow with platform
differences: Linux maps only known inotify flags so terminal records carrying
unmapped bits such as `IN_ISDIR` do not emit spurious empty-flag events, kqueue
maps vnode notes, and Windows maps create/delete/modify/rename and reports
overflow for notify-enum-dir. Watcher rearm uses generation-tagged observer
tokens in `src/loop/fs_event_driver/token.zig`, terminal revocation runs through
`finish_terminal` cleanup, and Windows validates `max_transfer_len` and parses
`FILE_NOTIFY_INFORMATION` records with overflow-safe bounds. Windows supports
recursive watches and rejects file watches. M12 adds process spawn/adopt/kill and
signal watchers as described under [Processes and signals](#processes-and-signals).
The tree and transfer slice
(`readlink`, `realpath`, `walk`, `copyfile`, `sendfile`) is implemented:
`readlink`, `realpath`, `walk`, and `copyfile` always select the bounded worker
plan before submission, while `sendfile` selects sequenced positional direct
`io_uring` alternating read/write chunks when ring read/write is supported and
otherwise selects the bounded worker plan; one plan is preselected with no
replay or post-submit backend switch. Worker `copyfile`/`sendfile` supports
cooperative cancellation and coherent, monotonic 64-bit `Progress` published
through tagged 32-bit slots safe on 32-bit targets such as `x86-linux-musl`.
copyfile requires a regular source, bounds by the initial source size and
optional `max_bytes`, opens overwrite destinations without truncation to compare
file identity before truncating, and sendfile uses positional offsets without
changing descriptor cursors; walk reports symlinks without descending and
resolves unknown dirent types with stat. Windows path hardening preserves final
path prefixes, converts long paths and split UTF-16 surrogate boundaries, and
validates reparse record length and unit fields; Linux dirent records reject
misaligned, short, or oversized records; junction readlink/realpath, walk
non-descent, copyfile alias rejection, and cleanup are covered on Windows.

## Platform Backends

All backends implement one internal contract: register and update interest,
arm the wake source, poll with a timeout, translate ready events into request
or handle notifications, and cancel without touching freed memory. The contract
is satisfied by compile-time dispatch to a platform module.

### Linux

Linux compiles one platform module; the runtime backend is selected once per
loop at init between io_uring via `std.os.linux.IoUring` (no liburing) and the
epoll/eventfd fallback. Init probes ring setup and ring core opcodes
(poll_add, timeout, async_cancel, read/write). Unavailable, blocked, or
insufficient baseline rings fall back; resource exhaustion and unexpected setup
errors propagate as typed errors. Tests may force either backend; there is no
live switch, replay, or mid-loop migration. Accept, connect, send/recv, and
sendmsg/recvmsg are separate per-kind capabilities: a selected ring missing a
socket kind stays selected and reports that kind unsupported, so the stream
driver chooses readiness before acceptance without replay. Direct submission of
a missing kind returns `NotSupported` without staging an SQE.

Wake handling enters `WakeGate`: producers notify the gate before writing the
eventfd, the loop enters sleep only for blocking waits, downgrades a pending
notification to timeout `0`, and preserves `.notified` on error exits. Init probes
`WakeMode` once: the preferred in-ring `IORING_OP_READ` wake drain consumes the
eventfd without a drain syscall and stays armed through one stable heap wake
buffer, while immediate `-EAGAIN` selects the `POLL_ADD` plus nonblocking drain
fallback without replay. This keeps the eventfd protocol distinct from
registering an eventfd as the ring completion notifier, plus
timeout handling, cancellation, and direct socket
accept/connect/send/recv/sendmsg/recvmsg plus file reads and writes through
supported SQEs. Opcode probes establish operation
support, not flag support; flags are checked separately. Descriptors outside the
ring's set use poll readiness. Loop optional ops expose `submit_read` and a
compile-time optional `submit_write` for bound or handle-less file requests,
with matching standalone cancellation and handle-required `watch_fd`; read-only
backends omit the write hook and return `NotSupported` before acceptance, while
epoll rejects direct writes after rolling back its reservation. Unsupported file
operations route to bounded `std.Io` concurrency before submission, preserving
acceptance and callback contracts.

TCP uses direct accept/connect/send/recv SQEs with stable operation storage
through terminal CQEs when the selected ring supports that operation kind, and
one-shot readiness with nonblocking EAGAIN rearm otherwise (including kqueue and
a selected ring missing that kind; Linux epoll stream sockets use persistent edge
registration instead). Pipe, Unix socket, TTY, and
terminal descriptors always use one-shot readiness through epoll or poll_add
with EAGAIN rearm and no direct pipe SQE or replay. The ring submits bounded SQ
batches in submission order and drains bounded CQ
batches fairly so completions cannot starve timers or checks. Backpressure
applies when SQ space or tracked one-shot requests reach a bound. An in-flight
SQE count alone cannot bound CQ use for multishot operations; reserve CQ
headroom for control completions, drain under CQ pressure, and use one-shot
mode when multishot completions cannot be bounded or overflow handled safely.
Accepted requests keep stable storage until their terminal target CQE is
reaped. Teardown drains pending targets, releases kernel resources, and only
then frees loop state. Never invoke a callback directly on the target CQE;
queue exactly one deferred user completion per accepted one-shot even if
cancellation races the target. Cancellation CQEs are internal and distinct
from request completions; a cancellation CQE never frees or completes the
target, and the target completion still arrives and delivers the deferred user
completion.

Optional multishot accept/recv, registered files, and registered buffers are
implemented in `src/platform/io_uring/optional.zig` as opt-in, capability-gated
enhancements behind the same contract; they are disabled by default, remain
backend-level without wiring into `stream_driver`, TCP, or UDP adapters, and
registered fixed I/O covers `READ_FIXED`/`WRITE_FIXED` pipe operations only.
`unregister_buffers` returns `Busy` while a fixed-buffer operation remains
staged or in flight. `BudgetConfig.validate` requires CQ headroom for all
oneshot and multishot user slots plus the cancel/control reserve and the wake
CQE (`cq_entries >= max_oneshot + max_multishot + cq_cancel_reserve + 1`), and
stream-token cancellation skips cancel-requested or discarded stale matches to
reach a live same-token operation while repeated calls remain idempotent. M13
benchmark results cover baseline stream/backend workloads and are recorded in
PERFORMANCE.md; they make no claim that multishot or registered buffers are
enabled by default or faster, and those options remain measurement-gated.
`IORING_CQE_F_MORE` means further
completions may follow, not partial bytes. Multishot keeps an internal
subscription separate from any one-shot request; request IDs are reserved with
generations so target and cancellation completions cannot alias, and provided
buffers are not recycled until both the kernel and the consumer release them.
Capabilities are probed, not inferred from kernel release numbers; unsupported
features return `NotSupported` or use the documented fallback.

When epoll is selected, it supplies readiness for descriptors, with eventfd as
the wake source. Stream sockets and listeners use persistent edge-triggered
slots with interest-delta `MOD`, close-gated `DEL`/bounded retry, idle-wait
reclamation under capacity pressure, and raw MOD/DEL failure capture; one-shot
pipes, observers, and non-epoll targets keep their existing semantics.
Nonblocking syscalls execute ready operations directly, and
filesystem requests use bounded concurrency on the supplied `std.Io` executor.
Linux io_uring filesystem reads, writes, and sequential positioned `sendfile`
chunks select direct loop read/write ops with borrowed buffers and terminal
CQEs when ring read/write is selected; `readlink`, `realpath`, `walk`,
`copyfile`, and every other filesystem request select one bounded executor work
plan before submission with no replay or post-submit fallback. Worker
`copyfile`/`sendfile` supports cooperative cancellation and coherent, monotonic
64-bit `Progress` through tagged 32-bit slot publication. `FsPoll` descriptor readiness shares the M5 poll registry
and driver with the `.fs_poll` handle kind, supports update/stop/close drain,
and does not poll paths or own the descriptor.
Timers use the portable min-heap plus intrusive immediate FIFO and poll timeout. DNS uses POSIX libc
`getaddrinfo`/`getnameinfo` through the bounded executor, entropy uses the Linux
`getrandom` syscall with bounded `EINTR` retries, and Linux TTY termios controls
issue the native kernel ioctl layout with bounded `EINTR` retries instead of libc
userspace termios so libc linkage does not corrupt the struct. Unsupported
entropy targets return `NotSupported`.
Process exit notification uses pidfd readiness through epoll persistent
registration or io_uring one-shot poll with nonblocking `WNOHANG` reap, plus
`pidfd_send_signal` for kill; kernels or sandboxes without pidfd fall back to
bounded executor wait slices. Spawned-child cleanup retries are bounded and
loop-driven after executor shutdown; exhaustion retains the native PID and
failure in Process cleanup state for `retry_cleanup` (`WNOHANG` reap) or
`take_cleanup` ownership transfer. Signal watchers default to platform scope (`auto`:
thread on Linux, process on kqueue and Windows), use nonblocking CLOEXEC
signalfd over epoll or io_uring, own only the watched signal bit on the loop
thread in thread scope and restore it on teardown, and share a process-wide
Linux ownership registry across native and executor plans. Process scope
requires caller preblocking on every thread, verifies the calling thread's
block bit, and never changes masks; senders stay quiesced across start and
teardown, and pending watcher signals are drained on stop, close, rollback, and
shutdown. Linux auto selection with process scope probes signalfd availability
without consuming pending signals and falls back to bounded `sigtimedwait`
executor slices with stop and shutdown drain; unsupported kinds/plans/scopes
return `NotSupported`. Observer index markers isolate fs_event (bit 31), process
(bit 30), and signal (bit 29) tokens. M13 adds zero-allocation Linux backend and
loop counters in `tempus.metrics` (`poll_syscalls`, `submit_syscalls`,
`reap_syscalls`, `wake_syscalls`, `syscalls`), records userspace CQ reaping so
`reap_syscalls` is 0 for ready CQEs, skips empty handle-kind phase scans via O(1)
active/closing counts, and avoids redundant loop-thread wake syscalls; measured
forced-epoll versus forced-io_uring results are in PERFORMANCE.md. M12 and M13
verification and historical records live in TESTING.md.

### BSD and macOS

kqueue supplies readiness and EVFILT_USER wake, gated through `src/platform/kqueue/wake.zig`
(`NOTE_TRIGGER` only after the gate observes `.sleeping`, bounded `EINTR`
retries, wait sleep/consume transitions in `events.zig`) with wake metrics
merged by `metrics()`. TCP readiness operations
share one one-shot waiter per socket, try nonblocking syscalls immediately,
rearm after would-block, and check `SO_ERROR` for connect. Pipe, Unix socket,
and TTY descriptors reuse the same one-shot waiter through `watch_fd` with
nonblocking reads/writes and EAGAIN rearm. EVFILT_USER provides a
persistent wake path without an extra pipe. M12 adds one-shot `EVFILT_PROC`
`NOTE_EXIT` process registration with bounded slots, `WNOHANG` reap, and
sleep-free raw-`ESRCH` registration-miss recovery preserving an early exit
status with `worker_wait` handoff, and
persistent `EVFILT.SIGNAL` watchers in bounded kqueue slots with coalesced
counts; kqueue signal watchers use process scope (`auto` resolves to process,
explicit thread scope and executor plans return `NotSupported`), bound cancel
teardown retries to `max_cancel_attempts = 8`, release slots and the guard via
`force_unregister` on exhaustion, and use a
refcounted process-wide disposition guard that protects terminating `SIG_DFL`
signals with a temporary `SIG_IGN` restored after the last watcher, preserves
custom handlers, and rejects `SIG_IGN` for `SIGCHLD` with `NotSupported`. kqueue
is reached through the system
libc bindings available in Zig's standard library; DNS uses the same POSIX libc
lookup wrappers on the bounded executor and OS entropy uses libc `getentropy` in
256-byte chunks on macOS/BSD. Platform differences such as
descriptor limits, socket option behavior, and process notification semantics
are isolated in this backend. Filter updates are transactional: oneshot-to-level
changes replace filters, partial multi-filter failures roll back added filters
and restore removed ones, duplicate tokens are rejected including pending
cancels, and cancellation flushes ready target events before removing filters so
an already ready result is preserved. Filter bits track each successful kernel
add or delete, deletion and rollback failures propagate instead of corrupting
state, failed registration advances the slot generation before kernel changes,
and consumed ready events are retained before fallible cleanup. Slots track
whether readiness was already reported so a flush merges every filter bit for a
pending slot without duplicating a retained level-triggered event, and each
flush drains bounded kernel batches across the event batch limit until readiness
is exhausted. Kernel user data carries the full generation on 64-bit targets;
32-bit targets return `NotSupported` instead of truncating generation tags.

### Windows

IOCP is the completion core. TCP uses overlapped AcceptEx/ConnectEx with socket
context updates and binding before ConnectEx, plus overlapped send/recv;
cancellation pins slot storage and accepted sockets until the matching
completion packet. Stream submission validates accept state, connect address
length, and AcceptEx/ConnectEx extension probes before binding, so those
pre-bind rejections leave the wrapper unbound and rebindable. There is no
Windows readiness stream fallback: stream watch/rearm returns `NotSupported`, and
missing extension support fails before acceptance. Overlapped socket, pipe, and
optional file operations bind through caller-owned BoundHandle and BoundSocket
wrappers that record the port and key proven for that handle lifetime. Each
bind asks CreateIoCompletionPort again; ERROR_INVALID_PARAMETER succeeds only
when the wrapper already proved the exact raw handle, port, and key, so a
foreign port or different key fails before acceptance and a reused raw handle
value binds freshly through a new wrapper. Submission reserves an overlapped
slot and validates duplicate tokens or capacity before binding, rolling the
reservation back on error. Pre-bind rejections never associate the wrapper with
the backend, while an OS submission failure after a successful bind still
leaves the wrapper associated even though the slot reservation is rolled back. A
wrapper lifetime ends when its wrapped handle or socket closes; a
fresh wrapper is required for each lifetime and the old wrapper rejects use
after close. Winsock startup uses the pure process-global state machine in
`src/platform/windows/winsock_startup.zig`, keeping contention retries bounded
and preserving raw failure codes for retry. PostQueuedCompletionStatus provides the wake path,
gated through `src/platform/windows/wake.zig` (at most one wake packet per
sleep cycle, leftover wake packets skipped in O(1) without ready events or
spinning, `metrics()` merging wake counters, and readiness translation in
`readiness.zig`). Cancellation
uses CancelIoEx and waits for the matching completion record before invoking the
callback; overlapped slots and caller buffers stay live until that packet
arrives. Win32 handles and Winsock sockets are distinct types and are wrapped
explicitly; neither relies on POSIX cast assumptions. Overlapped named pipe
handles are adopted through `BoundHandle` and IOCP handle read/write slots;
synchronous and anonymous pipe handles are rejected with `NotSupported`. Console
capability, mode, and window-size queries live in `platform/tty.zig` and
`platform/windows/pipe.zig`, while async console streams return `NotSupported`.
Filesystem baseline operations use caller-supplied `std.Io` concurrent work and
native Win32 helpers in `src/platform/fs/windows.zig`, with typed raw Windows
failures preserved. Windows access probes read/write/execute rights through
CreateFileW with FILE_READ_DATA, FILE_WRITE_DATA, and FILE_EXECUTE; no flags
checks existence via GetFileAttributesW. Windows chmod maps owner write to
FILE_ATTRIBUTE_READONLY and chown returns `NotSupported` before admission. Mode
inputs validate POSIX permission bits through 0o7777 on every platform before
submission. Windows M10 path and tree hardening preserves final path prefixes
(`\\?\`, `\\?\UNC\`, `\??\`), handles long paths and split UTF-16 surrogate
boundaries, validates reparse record length and unit fields, and covers junction
readlink/realpath, walk non-descent, copyfile alias rejection, and cleanup. The
Windows `fs_event` backend validates `max_transfer_len` and parses
`FILE_NOTIFY_INFORMATION` records with overflow-safe bounds. DNS uses wide
Winsock `GetAddrInfoW`/`GetNameInfoW` with balanced WSAStartup/WSACleanup per
lookup and UTF-8/UTF-16 conversion, while entropy uses `BCryptGenRandom` with the
system-preferred RNG (`ws2_32` and `bcrypt` linked). M12 process support uses
`CreateProcessW` with quoted UTF-16 command lines and detached/no-inheritance
launch, duplicates an adopted caller-borrowed process `HANDLE` with
`DuplicateHandle` while closing only Tempus's duplicate, waits in bounded
executor slices using `WaitForSingleObject`/`TerminateProcess`, and supports
nonblocking wait/reap checks for `retry_cleanup` with retained spawned process
`HANDLE` ownership until reaped or transferred by `take_cleanup`. Signal support
uses a bounded process-global console control registry (16 atomic slots) that
installs one `SetConsoleCtrlHandler` on first watcher, posts
`PostQueuedCompletionStatus` wakes without invoking callbacks in the handler,
supports console control kinds only, uses process scope (`auto`/`process`;
explicit thread scope and executor plans return `NotSupported`), and withdraws
slots while waiting for in-flight handler invocation; unsupported kinds and
plans return `NotSupported`. Windows has no executor signal fallback. M12
verification and historical records live in TESTING.md.

## Target Matrix and Architecture Goals

The target support matrix covers:

- Operating systems: Linux, FreeBSD, NetBSD, OpenBSD, macOS, Windows.
- Architectures: x86_64, aarch64, 32-bit arm as a compile target, and riscv64.
- Runtime gates first: Linux x86_64 and Linux aarch64, then macOS aarch64 and
  Windows x86_64.
- Compile matrix: Linux x86_64/aarch64/riscv64, BSD x86_64/aarch64/riscv64,
  macOS x86_64/aarch64, Windows x86_64/aarch64, and 32-bit arm where the Zig
  target and libc support are stable.
- RISC-V is compile-first and gains runtime gates when CI runners are available.

CI workflows in `.github/workflows/` are configured for formatting,
Nix-backed pre-commit, and Python release tests, native build/check/test plus
`zig build verify-release` on `ubuntu-latest`, `ubuntu-24.04-arm`,
`macos-15-intel`, `macos-15`, and `windows-latest`, locked Nix checks including
`verify-release` and Python release tests, a FreeBSD x86_64 VM, and compile-only
cross build/check on 21 targets including `arm-linux-musleabihf`, macOS,
FreeBSD, NetBSD, OpenBSD, Windows, and riscv64 Linux/BSD. The manual/`/bench`
workflow is configured in `.github/workflows/bench.yml` with workflow-level
`permissions: {}`, main-only jobs with trusted checkout at `github.sha`,
current admin/write permission checks for exact `/bench` comments or manual
dispatch with a `pr` input, open-PR and pinned full-SHA checks, Python
authorization/report scripts, a `contents: read` benchmark job running read-only
`zig build bench` with artifact upload (`bench-results-<pr>-<sha>`, 7 days), and
a `contents: read`/`pull-requests: write` comment job that validates the
artifact URL and posts a link rather than escaped output. Original PR #74 live
`/bench` runs remain historical in TESTING.md with PR #72/#74/#73/#75/#76 hosted
check results (PR #76 passed all 31 hosted checks), PR #92/#93/#94/#95/#96 each
recorded 31 checks passed and 2 skipped on final heads with the refreshed charts
merged by PR #97 (`a6145b9`), merged PR #77
sparse-scan/liveness layout entries, and refactored `/bench` run `53107901809`
on PR #78 head `546c3479d9486ac552c04b01d86ec7ad39834ef6` (12 backend and 6
parity records, zero failures; workflow evidence only, not a parity pass).
Runtime test suites exist for Linux,
Windows IOCP, and kqueue; NetBSD, OpenBSD, and `arm-linux-musleabihf` remain
compile-only, and DragonFly is not compile-checked because its libc is
unavailable in the verified toolchain. Verification evidence, counts, run IDs,
and historical baselines live in
[TESTING.md](TESTING.md#local-verification-evidence).
Architecture-specific assembly is out of scope
for the baseline: portable atomics, explicit integer widths, alignment checks,
and compile-time layout assertions cover the target set. Public header-like
types avoid assumptions about word size or endianness.

## Compatibility Notes

| libuv behavior | tempus plan |
| --- | --- |
| C API, `uv_` prefixes, callback structs | Zig `snake_case` functions, `PascalCase` types; no C ABI |
| Process-global thread pool | Caller-supplied `std.Io`; explicit bound, backpressure, no second pool |
| Caller-provided requests | Caller-owned; no Tempus per-request allocation; `std.Io` futures may allocate |
| Error code return plus `uv_strerror` | Zig error set with preserved raw OS code; callers format diagnostics |
| `uv_cancel` varies by request state | Explicit success, `Busy`, or already-completed result; callback once |
| Unbounded write queues on streams | Caller-configured bounded queue; `QueueFull` without data loss |
| Handles and descriptors managed by callbacks | Caller-owned handles and buffers; explicit adoption and close |
| Platform features vary directly by OS | Same contract; unavailable platform features return `NotSupported` |
| Threadpool DNS/random work | Bounded caller executor, caller storage, seams, cancel, shutdown drain |
| Contract DNS resolver | Native OS resolver flags only; no records, canonname, config, or IDNA |
| Process lifecycle | Caller-owned; bounded cleanup; retained CleanupRecord on exhaustion |
| Signal watchers | Loop-thread callbacks; Linux signalfd/pidfd, kqueue filters, Windows console registry |

## Verification Plan

Every implementation, feature, or bug fix starts with a deterministic failing
test for the intended reason, then a minimal change, then a refactor and rerun;
see [TESTING.md](TESTING.md). Verification is split into
layers:

- Core logic tests use a deterministic clock seam and a fake backend to prove
  phase ordering, timer deadlines, alive rules, and drain budgets without
  wall-clock dependence.
- Executor and completion tests in `tests/work-test/`, `tests/executor-test/`,
  `tests/concurrency-test/`, and `tests/loop-test/` exercise caller-supplied
  `std.Io`, bounded concurrency, `ConcurrencyUnavailable` backpressure,
  cross-thread posting, cancellation races, close draining, and exactly-once
  callback delivery under Debug and ReleaseSafe.
- Backend and TCP tests use loops, pipes, and ephemeral loopback sockets only.
  They send no external network traffic and do not depend on host locale.
  `tests/tcp-test/` covers per-kind ring capability detection, pre-acceptance
  readiness fallback without replay, token namespace isolation and stale/forged
  token rejection, shared-waiter rearm/teardown rollback, late partial write
  cancellation, loopback lifecycle, bounded accept queues, typed raw errors,
  close drain, and reentrant callbacks; platform tests cover accepted-socket
  SIGPIPE safety/raw errno, UDP configure/local-endpoint raw failure capture and
  validation clearing, and Windows pre-bind validation/cancel/close drain.
  DNS and entropy tests in `tests/dns-test/` and `tests/random-test/` use
  numeric/loopback lookups and deterministic resolver/entropy seams with no
  external DNS or locale dependence, covering loop-thread completions, borrowed
  storage, capacity, raw failures, queued/active cancel, backpressure, admission
  rollback, and shutdown drain.
  Filesystem tree/transfer tests in `tests/fs-test/` use
  `tests/support/{fs_tree_fixture,fs_tree_seams}.zig` and case helpers
  `copy_fixture.zig`, `direct_cases.zig`, `live_cases.zig`, and
  `fs_event_live_cases.zig`, plus native platform watcher cases, covering
  worker/direct plan selection, cooperative transfer cancellation, coherent
  64-bit progress, prefix/reparse/dirent validation, junction handling, and
  watcher terminal revocation.
  M12 process and signal tests in `tests/process-test/process_test.zig`,
  `process_lifecycle_test.zig`, `process_race_test.zig`, `process_live_test.zig`,
  `process_live_platform_test.zig`, `process_signal_live_test.zig`,
  `process_kqueue_test.zig`, and `process_fixture.zig`,
  `tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,
  signal_fallback_test}.zig`, and
  `tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig` with
  `tests/support/{process_backend,fake_signal_backend}.zig` use only self-owned
  child processes and self-owned signals; they cover deterministic completion,
  adoption and Windows duplicate-handle ownership, spawn/adopt/kill/cancel/close
  drain, pending cleanup across shutdown, cleanup exhaustion retaining raw
  failure and PID/HANDLE for `retry_cleanup` reap or `take_cleanup` transfer,
  closed-handle retained records, PATH scratch, raw-`ESRCH` kqueue
  registration-miss recovery with `worker_wait` handoff and adopt rollback,
  termination-failure retention and bounded cleanup retry, Linux
  pidfd/epoll/io_uring and signal-mask cases, kqueue filter/guard faults,
  disposition behavior, and forced slot release on cancel exhaustion, Windows
  borrowed-handle survival and console
  registry bounds/quiescence/stress, process-wide signal ownership and
  pending-signal drain, and observer token isolation. M13 tests in
  `tests/simd-test/`, `tests/perf-test/`, `tests/loop-test/kind_count_test.zig`,
  `tests/check-test/{m13_surface,m13_perf_surface}_test.zig`, and
  `tests/support/{counting_allocator,fake_backends}.zig` cover fixed-seed
  scalar-vs-vector differential cases, no over-read on tails and unaligned
  boundaries, comptime layout and metrics surfaces, O(1) active/closing kind
  counts, zero-allocation and batch/syscall invariants, and Linux forced-epoll
  versus io_uring workloads; `bench/` is compiled on all 21 cross targets,
  including compile-only `arm-linux-musleabihf`, and `zig build bench` runs the
  ReleaseSafe suite. M13 and M12 verification and earlier historical results
  are recorded in TESTING.md. Open external parity gaps are recorded in
  PERFORMANCE.md.
  `tests/support/fake_stream_backend.zig` and `socket_pair.zig` provide the
  deterministic stream backend and loopback pair. `tests/pipe-test/pipe_test.zig`,
  `tests/pipe-test/readiness_test.zig`, and `tests/pipe-test/sigpipe_test.zig`
  cover pipe/Unix-socket EOF, bounded queues, partial-write readiness
  resumption, shutdown behind writes, active-write close drain, pipe-only hook
  rejection, Linux pending-SIGPIPE preservation/mask restoration, and
  SIGPIPE-safe raw errors. `tests/tty-test/tty_test.zig` covers split TTY
  capabilities, hermetic PTY controls, non-terminal `NotSupported` paths, and
  host-console-free Windows console mapping checks. Windows named-pipe
  adoption, immediate EOF, broken writes, active cancellation, close drain, and
  synchronous rejection live in `tests/platform-test/iocp_pipe_test.zig` and
  `iocp_binding_test.zig`.
- Contract tests compare handle close, request cancellation, buffer borrowing,
  and error mapping across Linux, BSD, macOS, and Windows backends where runners
  exist. M14 adds `tests/contract-test/platform_parity_test.zig` with
  `tests/support/tcp_session.zig` for native invariants and Linux forced
  epoll/io_uring parity, `tests/stress-test/cancellation_close_stress_test.zig`
  for fixed-seed cancellation/close, timer-order, boundary, and fixture setup
  regression coverage, and `scripts/test_verify_release.py` (unittest) for
  verification validation and clean package-subset tests. Zig style scanning
  covers `build.zig`, `bench/`, `src/`, and `tests/`, not `scripts/`.
- `tests/perf-test/validator.zig` with `validator_cases.zig` and
  `perf_gate_helpers.zig` validates benchmark records; `bench/parity.zig`
  validates every emitted measurement. `zig build package` and development-only
  `zig build verify-release` verify `0.1.0` (unreleased) package metadata and
  installed artifacts; optional tag checks use
  `python3 scripts/verify_release.py --tag <tag>` after `zig build package`.
- Cross-target compile checks cover the target matrix before runtime claims are
  made for a platform.
- Tests live under `tests/<area>-test/`, are aggregated by `tests/main.zig`, and
  share fixtures through `tests/support.zig`. Library sources contain no test
  blocks.

Verified commands are recorded in [CONTRIBUTING.md](CONTRIBUTING.md).

## Planned Implementation Order

M0-M5 (steps 1-3) are complete, and step 4 has delivered the generic stream
core, TCP, UDP, and pipes/TTY with local Linux verification and native Windows
x86_64 verification for the earlier stream/TCP/UDP slices.
Follow [TESTING.md](TESTING.md)
for each planned slice in [TODO.md](TODO.md).

1. Core loop state, iteration phases, timer heap and immediate FIFO, handle and
   request lifecycle, completion queue.
2. Linux io_uring backend with init probes and epoll/eventfd fallback, then
   kqueue and IOCP backends behind the same internal contract.
3. Caller-supplied `std.Io` integration, bounded concurrency and
   `ConcurrencyUnavailable` backpressure, generic work requests, cancellation,
   and loop-thread completion handoff.
4. M6 stream core and TCP are implemented: bounded stream queues, per-kind
   ring capability selection and pre-acceptance readiness fallback without
   replay, token namespace separation, late partial cancellation handling,
   accepted-socket SIGPIPE suppression, Windows AcceptEx/ConnectEx with pre-bind
   validation, and loopback/deterministic tests. M7 UDP adds bind/send/one active
   receive, stable native datagram metadata, source and truncation visibility,
   independent Linux SENDMSG/RECVMSG probes with direct SQEs or readiness fallback
   without replay, Windows overlapped WSARecvFrom/WSASendTo with WSAEMSGSIZE, and
   cancellation/close drain. Local Linux Debug and ReleaseSafe runs verify Linux
   and deterministic paths; historical native Windows x86_64 Zig 0.17.1
   verification on commit d7e2e76 passed 528/567 per suite with 39 skipped per
   suite in both modes, covering IOCP stream/TCP/UDP and Windows M8/M9 paths (see
   [TESTING.md](TESTING.md#local-verification-evidence) for guard limits).
   Kqueue stream and UDP suites run only on native kqueue targets; combined-tree
   evidence at `9681053` is recorded there.
   M8 adds pipe/Unix-socket streams and TTY/console capability controls over
   POSIX descriptor readiness and Windows named pipe IOCP slots. M9 filesystem
   baseline requests and `FsPoll` descriptor readiness are implemented. M10
   adds `readlink`, `realpath`, `walk`, and `copyfile` on the bounded worker
   plan, direct ring `sendfile` chunks when ring read/write is supported
   (otherwise worker), cooperative worker transfer cancellation, coherent 64-bit
   progress, native `fs_event` with Linux inotify epoll/io_uring coverage and
   async executor path preparation, and path/tree/watcher hardening. M9-M11
   correctness is verified on Linux, Windows, macOS Intel, and FreeBSD amd64
   by the combined-tree evidence at `9681053` (historical). M13 SIMD kernels,
   layout proofs, hot-path counters, Linux backend parity tests, and the
   zero-dependency benchmark suite are implemented and measured at `2f7ff24`,
   with recorded results and open external parity gaps in PERFORMANCE.md. M11
   adds DNS and OS entropy requests over the bounded
   caller executor with caller storage, deterministic seams, cancellation and
   shutdown drain, POSIX libc/Windows wide Winsock lookup, Linux
   `getrandom`/BSD `getentropy`/Windows `BCryptGenRandom`, libc and
   `ws2_32`/`bcrypt` linkage, and Linux native kernel termios controls. M12 adds
   process spawn/adopt/kill/exit/cancel/close watches and portable signal
   watchers over Linux signalfd/pidfd, kqueue filters, Windows console handlers,
   and Linux process-scope executor fallback; M12 verification and historical
   records live in TESTING.md. M13 verification, merged PR checks, and `/bench`
   runs live in TESTING.md, and its Global Parity Gate remains open. The M14
   hardening tree adds merged PR #72/#73/#74/#75/#77 plus Python
   release/benchmark scripts, unittest tests, package validation, and
   package-subset tests; `0.1.0` is unreleased. M15-M16 plus the policy-gated C facade remain planned
   or future, and M17 downstream parity remains deferred with the open external
   gaps recorded in PERFORMANCE.md.
5. Cross-target compile matrix, runtime gates, M14 stress tests for cancellation
   and close ordering, packaging/release verification, and documentation
   updates tied to verified behavior.
6. M15 remains policy-gated. M16 evaluates changes in existing completion, executor and lifecycle modules
   plus optional adapters and a sharding example. Keep the eight phases and one owner thread per loop.
7. M17 replaces libxev externally in farbenbuilds/uWebZockets after the roadmap gates pass.
