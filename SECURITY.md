# Security Policy

## Reporting a Vulnerability

GitHub private vulnerability reporting is disabled for this repository. Do not
open a public issue containing vulnerability details, exploit steps, crash
dumps, buffers, paths, credentials, or reproduction data.

Contact the maintainer, [@farbenbuilds](https://github.com/farbenbuilds),
through GitHub first to establish a private channel. If a public issue is the
only available contact path, state only that you need a private security contact
and wait for a reply. Do not send vulnerability details in the initial public
message.

Once a private channel is established, include:

- a description of the issue and its potential impact,
- the affected commit or release, if any,
- platform, architecture, and backend (Linux io_uring, Linux epoll, kqueue, or
  Windows IOCP),
- reproduction steps or a minimal program,
- actual or potential impact,
- any suggested mitigation.

## Current State

The repository contains documentation, the license, Nix development shells, the
M0 build graph and public error surface (`src/root.zig`, `src/core/error.zig`), the M1
loop and lifecycle layer (`src/loop/loop.zig`, `src/loop/*.zig`, `src/core/handle.zig`,
`src/core/request.zig`, `src/core/completion.zig`, and `src/loop/timer.zig`), the M2 POSIX and
Linux platform layer (`src/platform/platform.zig` and `src/platform/*.zig`), the M3
kqueue and Windows IOCP backends, the M4 executor and work layer
(`src/executor/executor.zig`, `src/executor/state.zig`, `src/executor/work.zig`), and the M5
observer/async layer (`src/loop/observers.zig`, `src/loop/async.zig`,
`src/loop/{drive,snapshot,observers_driver,poll_rearm,async_driver}.zig`) and
the M6 generic stream core (`src/stream/{stream,requests,admission}.zig`), loop
socket driver (`src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`),
platform socket helpers (`src/platform/{socket,posix/net,windows/net}.zig`), TCP
(`src/network/tcp/*.zig`), M7 UDP (`src/network/udp/udp.zig`,
`src/network/udp/requests.zig`, with datagram metadata in
`src/platform/datagram.zig`), and M8 pipes/TTY (`src/stream/{pipe,tty}.zig`,
`src/platform/{pipe,tty}.zig`, `src/platform/windows/{pipe,stream}.zig`, and
`src/loop/stream_driver/{pipe,attach}.zig`) with deterministic and local live
tests including `tests/observers-test/`, `tests/async-test/`,
`tests/stream-test/`, `tests/tcp-test/`, `tests/udp-test/`, `tests/pipe-test/`,
`tests/tty-test/`, fixtures `FakeObserverBackend`, `BlockingWakeBackend`,
`FakeStreamTransportState`, `FakeStreamBackend`, `stream_stubs.zig`
(`support.UnsupportedStreamBackend`), and `socket_pair.zig`.
Local Linux Debug and ReleaseSafe runs verify these paths including the M9
filesystem baseline request layer, `fs_poll` descriptor readiness, and native
`fs_event` with async path preparation, loop-completion registration, raw
failure preservation, and pending-start stop/close drain. Native
Windows x86_64 Zig 0.17.1 verification on commit d7e2e76 passed 528/567 tests per
suite with 39 skipped per suite in Debug and ReleaseSafe, covering IOCP
stream/TCP/UDP and M8/M9 Windows paths (see
[TESTING.md](TESTING.md#local-verification-evidence) for central evidence and
guard limits); M8/M9 Windows/macOS/BSD cross-target compile checks pass locally,
while macOS/BSD runtime suites remain gated. M11 DNS and OS entropy modules are
implemented (see TESTING.md for verification status). M12 process and signal
watcher modules are implemented and verified at `2e9b0b1` (evidence in
TESTING.md; `macos-15` ARM runtime unclaimed at that run). M13 SIMD kernels,
comptime layout proofs, hot-path metrics, Linux backend parity tests, and the
zero-dependency benchmark suite are implemented and verified at `2f7ff24`
(28/28 hosted PR #70 checks including `macos-15` Apple Silicon ARM64); M13
measured results and open external parity gaps are in PERFORMANCE.md. M17
downstream parity remains deferred. Code `2e9b0b1` hardens kqueue
registration-miss recovery, termination-failure preservation, and bounded
signal cancel teardown. Examples, packaging, and release do not exist yet. This
policy applies to the library and tooling as they are added.

## Scope

Security-relevant areas include:

- Memory safety and data races: handle and request lifetimes, caller-owned
  storage, borrowed buffers, completion queue handoff, atomics and memory
  ordering, and caller-supplied `std.Io` executor lifetime and task shutdown.
- Ownership and lifecycle: use-after-free across cancel or close, double
  completion, callbacks after handle memory release, and descriptor or socket
  double close.
- Cancellation: queued removal races, in-flight cancellation on POSIX and
  Windows, waiting for backend records before callbacks, buffer lifetime
  through cancellation, and DNS/entropy queued cancel versus active `Busy` and
  executor shutdown drain. For io_uring, cancellation CQEs,
  `IORING_CQE_F_MORE` continuations (more completions may follow), and user
  callbacks must stay distinct, and storage must remain stable until the
  terminal target CQE.
- Loop and queue bounds: integer overflow in lengths and timeouts, unbounded
  queues, starved timers or checks, panic from untrusted input, and busy waiting.
- Platform boundaries: io_uring setup/opcode probing, separate ring core and
  per-kind socket capabilities with pre-acceptance readiness fallback and no
  replay or staged SQE, SQ/CQ memory, registered files and buffers, multishot
  accept/recv, epoll, kqueue, and IOCP error mapping, Win32 handle and Winsock
  socket ownership, descriptor inheritance, signal and process event handling,
  and path or address conversion. Selection is once per loop at init with no
  live switch or replay; auto selection falls back only on unavailable, blocked,
  or missing ring core probes, resource and unexpected errors propagate, and an
  explicitly forced ring fails typed when unavailable.
- TCP and stream driver: disjoint observer/operation/stream token namespaces and
  generation isolation, stale or forged token rejection, bounded stream slots and
  shared waiters, accepted-socket SIGPIPE suppression (`SO_NOSIGPIPE` where
  available and `MSG_NOSIGNAL` send paths), optional raw setup errno, Windows
  pre-bind validation and extension probing leaving rejected wrappers unbound and
  rebindable, slot/accepted-socket retention through cancellation until the
  matching IOCP packet, late partial write progress after accepted cancel
  settling once with the accepted prefix retained, and known limits: IPv4 only,
  no Windows readiness stream fallback, 32-bit kqueue `NotSupported`, and opt-in
  multishot/registered buffers disabled by default.
- UDP datagrams: one active receive per socket state, caller buffer bounds and
  truncation reporting (`MSG_TRUNC`, `WSAEMSGSIZE`) without over-read, stable
  msghdr/iovec/WSABUF and endpoint storage through cancellation/close, source
  endpoint validation, independent Linux SENDMSG/RECVMSG probes with
  pre-acceptance readiness fallback and no replay, and ephemeral loopback tests.
- Filesystem baseline requests, descriptor `fs_poll` readiness, native
  `fs_event`, work requests, and M11 DNS/OS entropy (implemented): path handling,
  mode and result-capacity validation, borrowed
  descriptor/path/buffer validation, bounded caller watcher scratch, executor
  path preparation that touches no loop state, loop-completion registration and
  pending-start stop/close drain, raw OS failure preservation, platform flag and
  overflow reporting, completion-phase callback delivery, stale-token rejection,
  asynchronous cancel/close drain, temporary OS allocation release, entropy
  source correctness, and bounded work admission and cancellation.
- Process lifecycle and signal watchers (M12):
  spawn/adopt scratch bounds and alignment, NUL/UTF-8 validation, POSIX child
  signal-mask reset with untouched parent mask, SIGCHLD default/no-`SA_NOCLDWAIT`
  adoption precondition, bounded spawned-child terminate/reap cleanup on
  cancel/close without guaranteed termination, cleanup-exhaustion retention of
  native PID/HANDLE and preserved raw failure (`CleanupRecord`), nonblocking
  `retry_cleanup` poll/reap behavior, explicit `take_cleanup` ownership transfer
  (caller responsible for retained OS resource), `Process` storage lifetime
  through close/retained recovery, spawn/adopt rejection while exhausted,
  adopted child never killed or reaped implicitly, Windows borrowed process
  `HANDLE` duplication with only the duplicate closed, pidfd/epoll/io_uring and
  kqueue filter token isolation and stale-token rejection (including kqueue
  registration-miss reap), Linux signalfd mask ownership/restoration of only the
  watched bit with pending-signal preservation, caller-preblocked process scope
  verification without mask changes, shared Linux per-signal ownership across
  native and executor plans with quiescent senders and pending drain, Linux
  executor fallback saturation/stop/shutdown drain, platform-default signal
  scope, kqueue disposition guard restoration preserving custom handlers and
  SIGCHLD default, Windows console registry bounds/quiescence and handler
  wake-only publication, and no callbacks from signal handlers or executor
  workers.
- DNS and entropy: bounded executor admission and `ConcurrencyUnavailable`
  backpressure before acceptance, caller-owned request/buffer lifetime through
  queued cancel and shutdown drain, typed capacity validation and no retained OS
  addrinfo storage at callback, host/service NUL and UTF-8 validation, IPv4/IPv6
  address conversion and bounds, POSIX EAI and Windows WSA/NTSTATUS raw code
  preservation, balanced WSAStartup/WSACleanup, UTF-8/UTF-16 conversion and
  nameinfo output capacity, unsupported-target `NotSupported`, Linux `getrandom`
  bounded `EINTR` retries, BSD/macOS `getentropy` 256-byte chunk bounds, Windows
  `BCryptGenRandom` u32 chunk bounds, zero-progress/overshoot rejection, and
  Linux native termios layout/`EINTR` retry safety under libc linkage.
- SIMD, layout, metrics, and benchmarks (M13): scalar-oracle equivalence on
  empty, tail, unaligned, and boundary lengths, explicit vector tails and
  bounds checking with no reads past caller buffers, comptime ISA gating with a
  scalar fallback and no architecture-specific assembly, comptime layout proofs
  for hot records, zero-allocation counters, bounded batch and timer-sift
  caps, no C ABI or third-party dependency in the benchmark suite, and never
  vendoring or linking external libxev/zio.ev competitor harnesses.
- Concurrency policy: callbacks executing off the loop thread or while internal
  locks are held; misuse of `std.Io.async` to offload blocking loop work;
  unbounded `std.Io.concurrent` submissions or missing
  `error.ConcurrencyUnavailable` backpressure.
- Observer and async handles (M5): stale poll registration tokens, generation
  wrap or truncation, bounded poll rearm retry/rollback, one-shot cancel retry and
  close drain ordering, unsupported Windows IOCP descriptor poll, cross-thread
  sender accounting, typed `Closing`/`Busy`/`QueueFull` send outcomes, coalesced
  wake loss or duplication, producer lifetime across close, and close callbacks
  racing in-flight senders.

## Supported Versions

No release exists yet. Once tagged releases exist, security fixes target the
latest tagged release. `main` and pre-release branches are development branches
and receive fixes at the maintainer's discretion.

## Disclosure Policy

The maintainer will acknowledge a report through the agreed private channel,
confirm the affected range, prepare a fix, and coordinate disclosure. Please
allow reasonable time for a fix before public disclosure. Credit is given to
reporters who request it.

## Security Expectations for Contributors

- Treat caller lengths, paths, addresses, and all OS results as untrusted input.
- Keep callbacks on the loop thread and never hold internal locks during user
  code.
- Prefer caller-supplied `std.Io` and `std.Io.Threaded`; never rely on
  `std.Io.async` to offload blocking loop work. Bound `concurrent_limit` and
  treat `error.ConcurrencyUnavailable` as backpressure.
- Guarantee exactly-once completion for accepted requests and wait for executor
  task or backend quiescence before cancel or close callbacks.
- Do not log buffer contents, addresses, secrets, or payload bytes.
- Keep queues and drain budgets bounded and use checked arithmetic at OS
  boundaries.
- Do not treat io_uring opcodes, registered resources, or multishot as
  guaranteed; probe per loop at init and never assume a kernel version.
- Do not disable runtime safety or weaken assertions and bounds.
- For every security fix, specify first a deterministic failing test for the
  intended reason, then make the minimal change, then refactor and rerun; see
  [TESTING.md](TESTING.md).
- Do not publish vulnerability details before coordinated disclosure.
