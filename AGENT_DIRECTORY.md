# tempus - Agent Directory

Ownership map and review workflow for coding agents. `AGENTS.md` is the
canonical rule set; this document assigns scopes and describes handoffs. M0-M5
are complete and the M6 generic stream core, TCP, M7 UDP, M8 pipes/TTY, and the
M9 filesystem baseline plus `fs_poll` descriptor readiness, and the M10 tree and
transfer slice plus native `fs_event` are implemented. The M11 DNS and OS entropy
slice (`getaddrinfo`, `getnameinfo`, and `random.fill`) is implemented over the
bounded caller executor with caller storage and deterministic seams; verification
status is tracked in TESTING.md. The M12 process and signal watcher slice is
implemented and verified at commit `2e9b0b1` on Linux, Windows, macOS Intel, and
FreeBSD amd64; the `macos-15` ARM test job remained queued without a runner at
that observation and is not claimed. M13 SIMD differential kernels, comptime
layout proofs, hot-path counters, Linux backend parity tests, and the
zero-dependency benchmark suite are implemented and verified on combined `main`
`2f7ff24` (PRs #66-#70): PR #70 hosted checks passed 28/28 including
`macos-15` Apple Silicon ARM64, with Ubuntu x86_64/ARM each 1618/1620 passed (2
skipped), macOS Intel/ARM and FreeBSD amd64 each 1600/1620 passed (20 skipped),
Windows 1542/1620 passed (78 skipped), all 20 compile-only cross checks
including `bench/`, and Locked Nix Checks; local PR #70 verification passed WSL
Linux 1618/1620 and Windows 1538/1620 with 2 extra skips per mode (4 total)
versus CI from host symlink privileges. M13
recorded SIMD scalar-vs-AVX2, Linux forced epoll-vs-io_uring, and external
libxev/zio.ev measurements in PERFORMANCE.md; the Global Parity Gate remains
partially open (external throughput/latency gaps on `async_wake`,
`udp_exchange`, `cancellation`, `tcp_echo` vs libxev, and
`timer_churn`/`close_drain` vs zio.ev, ~1.07-1.12x peak RSS, and unavailable
external `strace` syscall counts) and those gaps are open targets before M17.
M9, M10, and M11 correctness work is complete and verified on combined main
`9681053`: local WSL Linux Zig 0.17.1 `zig fmt --check .`, `zig build`, and
`zig build check` passed, and Debug and ReleaseSafe each reported 663 passed, 1
skipped (664 total), 1326/1328 passed and 2 skipped across both modes. Hosted
GitHub Actions run 52817360535 on `9681053` passed 26/27 completed jobs: Ubuntu
x86_64 and arm64 each 663 pass and 1 skip per mode, Windows x86_64 625 pass and
39 skip per mode (1250/1328 passed, 78 skipped), macOS Intel and FreeBSD amd64
each 654 pass and 10 skip per mode (1308/1328 passed, 20 skipped), Locked Nix
Checks passed, and all 20 cross-check targets passed; Run Zig Tests (macos-15)
Apple Silicon completed as cancelled and is not claimed passed (the overall
workflow failed only because of that cancelled job). Historical baselines remain
in TESTING.md: native Windows x86_64 Zig 0.17.1 on `d7e2e76` passed 528/567 per
suite with 39 skipped, Windows M10 on `a4b1fbd` reported 568/609 and 570/611 per
suite (41 skipped), standalone M11 on `e9dab433` reported 583/624 on Windows and
623/624 on Linux Nix, and M12 on `2e9b0b1` remains historical. M8/M9
Windows/macOS/BSD cross-target compile checks pass locally. Kqueue stream, UDP,
pipe/TTY, fs_event, process, and signal runtime tests remain gated to native
targets. M10 now includes sequenced
positional direct io_uring sendfile with exact written-prefix progress and no
replay, cooperative worker `CancelCheck` cancellation with portable tagged
32-bit-slot 64-bit progress, path/tree prefix and record hardening with Windows
junction fixtures and deterministic seams, Linux mapped-flag `fs_event`
revocation with generation-tagged token helpers, and Windows `fs_event`
transfer-length and record-parsing bounds. Existing paths include `build.zig`,
`build.zig.zon`, `src/root.zig`, `src/core/error.zig`, the M1 loop modules
`src/loop/loop.zig`, `src/loop/config.zig`, `src/loop/handles.zig`,
`src/loop/close.zig`, `src/loop/ops.zig`, `src/core/handle.zig`,
`src/core/request.zig`, `src/core/completion.zig`, and `src/loop/timer.zig`, the
M5 modules `src/loop/observers.zig`, `src/loop/async.zig`, and loop drivers
`src/loop/drive.zig`, `src/loop/snapshot.zig`, `src/loop/observers_driver.zig`,
`src/loop/poll_rearm.zig`, `src/loop/async_driver.zig`, and
`src/loop/fs_event_driver.zig`, the M2 platform layer
`src/platform/platform.zig`, `src/platform/contract.zig`, `src/platform/posix.zig`,
`src/platform/socket.zig`, `src/platform/posix/net.zig`, `src/platform/epoll.zig`,
`src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`, and `src/platform/linux.zig`, the M3 kqueue
and IOCP backends `src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, `src/platform/windows/sys.zig`,
`src/platform/windows/net.zig`, and `src/platform/windows/winsock_startup.zig`,
the M12 process and signal modules `src/process/{process,handle,driver,delivery,signal}.zig`,
loop drivers `src/loop/process_driver.zig`, `src/loop/process_driver/token.zig`,
`src/loop/signal_driver.zig`, `src/loop/signal_driver/{token,fallback}.zig`,
platform facades/backends `src/platform/process.zig`,
`src/platform/process/{types,posix,linux,kqueue,windows}.zig`,
`src/platform/signal.zig`,
`src/platform/signal/{types,linux,linux_owner,kqueue,windows,fallback}.zig`, and
`src/platform/kqueue/signal.zig`, the M9 filesystem baseline
`src/filesystem/fs.zig`, `admission.zig`, and M10
`src/filesystem/sendfile.zig` and `src/filesystem/worker.zig`, native
`fs_event` in `src/filesystem/fs_event.zig` with `src/platform/fs_event.zig` and
`src/platform/fs_event/{types,linux,kqueue,windows}.zig`, loop token helpers in
`src/loop/fs_event_driver/token.zig`, shared
`FsPoll` readiness in `src/loop/observers.zig` and `src/filesystem/fs.zig`, plus
`src/platform/fs.zig`, `src/platform/fs/{types,transfer,posix,windows}.zig`,
`src/platform/fs/posix/{common,path,tree,transfer}.zig`, and
`src/platform/fs/windows/{common,path,tree,transfer,nt_path}.zig`,
the M4 executor `src/executor/work.zig`,
`src/executor/executor.zig`, and `src/executor/state.zig` with platform executor
aliases, the M6 generic stream core `src/stream/stream.zig` with request types in
`src/stream/requests.zig`, admission in `src/stream/admission.zig`, loop socket
driver in `src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`, and
TCP in `src/network/tcp/{tcp,listener,transport,requests}.zig`, the M8 pipe/TTY
sources `src/stream/{pipe,tty}.zig`, `src/platform/{pipe,tty}.zig`,
`src/platform/windows/{pipe,stream}.zig`, and
`src/loop/stream_driver/{pipe,attach}.zig`, the M11 DNS/OS entropy modules
`src/network/dns.zig`, `src/platform/dns.zig`,
`src/platform/dns/{types,posix,windows}.zig`, `src/random/random.zig`, and
`src/platform/random.zig`, M13 `src/core/{simd,layout}.zig`,
`src/stream/{simd,stream_dispatch}.zig`, `src/network/udp/simd.zig`,
`src/loop/{metrics,lifecycle}.zig`, `src/platform/io_uring/ops.zig`,
`src/platform/linux/stream_ops.zig`, and `bench/{main,harness,simd_bench,parity}.zig`,
tests including
`tests/tcp-test/accept_queue_test.zig`, `tests/tcp-test/`, `tests/udp-test/`,
`tests/pipe-test/`, `tests/tty-test/`, `tests/fs-test/`, `tests/dns-test/`,
`tests/random-test/`, `tests/process-test/`, `tests/signal-test/`,
`tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`,
`tests/check-test/m11_surface_test.zig`,
`tests/simd-test/{differential_test,simd_cases}.zig`, `tests/perf-test/`,
`tests/loop-test/kind_count_test.zig`,
`tests/check-test/{m13_surface,m13_perf_surface}_test.zig`,
platform socket/IOCP stream/pipe tests,
and support helpers under `tests/support/` (including `deferred_io.zig`,
`gated_io.zig`, `observer_backend.zig`, `blocking_wake_backend.zig`,
`stream_transport.zig`, `stream_fixture.zig`, `fake_stream_backend.zig`,
`stream_stubs.zig`, `socket_pair.zig`, `fs_event_backend.zig`,
`fs_tree_fixture.zig`, `fs_tree_seams.zig`, `process_backend.zig`,
`fake_signal_backend.zig`, `counting_allocator.zig`, and `fake_backends.zig`),
split M10 cases in
`tests/fs-test/{fs_event_live_cases,copy_fixture,direct_cases,live_cases}.zig`
and `tests/platform-test/fs_event_{kqueue,windows,windows_protocol}_cases.zig`,
and lint/test workflows in `.github/workflows/`. The M9 filesystem baseline request
layer, `fs_poll` descriptor readiness, and native `fs_event` are implemented;
M11 DNS and OS entropy modules and M12 process and signal watchers are
implemented and verified (M12 at `2e9b0b1`); M13 SIMD/layout/metrics modules,
Linux backend parity tests, and the zero-dependency benchmark suite are
implemented and verified at `2f7ff24` (28/28 hosted PR 70 checks including
`macos-15` Apple Silicon ARM64); see TESTING.md for evidence and PERFORMANCE.md
for recorded results and open external parity gaps. M17 downstream parity
remains deferred, and M14 hardening, M15 policy-gated C facade, M16
experiments/adapters, and examples remain planned or future. Remaining planned
paths and extensions are grouped under `src/c_api/`, with M16 loop adapters and
experiments under `src/loop/` and examples; no stub files exist yet.
CI workflows are configured for hosted Linux (x86_64 and arm64), macOS (Intel
and arm64), Windows, a FreeBSD x86_64 VM, locked Nix checks, and 20 compile-only
cross build/check targets; NetBSD and OpenBSD remain compile-only and DragonFly
is not compile-checked because its libc is unavailable in the verified toolchain.
Role scopes below refer to paths from [CODEBASE.md](CODEBASE.md).

## Client Definitions

Every role has a matching definition in all four coding-agent clients:

| Path | Purpose |
| --- | --- |
| `.agents/agents/<name>.md` | Agy agent definitions. |
| `.claude/agents/<name>.md` | Claude Code project subagents. |
| `.codex/agents/<name>.toml` | Codex project agents. |
| `.codex/config.toml` | Codex multi-agent configuration. |
| `.codex/TEAM_WORKFLOW.md` | Codex team procedure and handoff contract. |
| `.opencode/agents/<name>.md` | OpenCode specialist definitions. |
| `.opencode/agents/team/<name>.md` | OpenCode workflow roles. |
| `.agents/skills/<name>/SKILL.md` | Canonical shared skill tree. |
| `.claude/skills`, `.codex/skills`, `.opencode/skills` | Symlinks to the canonical skill tree. |
| `.agents/rules/project.md` | Agy always-on project rule. |
| `.agents/rules/graphify.md`, `.agents/workflows/graphify.md` | Agy graphify guidance. |
| `.claude/CLAUDE.md`, `CLAUDE.md` | Claude Code project entry points. |
| `AGENTS.md`, `AGENT_DIRECTORY.md` | Canonical rules and this ownership map. |

Tempus keeps client configuration hook-free and plugin-free: no executable
hooks, settings hooks, or JS plugins are configured. Skills are never duplicated
into client directories. The shared canonical tree under `.agents/skills/` is
the only skill source.

The role names are the same in every client: `architect`, `developer`,
`reviewer`, `integrator`, `loop`, `executor`, `stream`, `filesystem`,
`process`, `platform`, `testing`, `review`, `release`, and `docs`. They never
carry a project prefix.

Claude Code reads `.claude/agents/<name>.md` automatically. The `architect`,
`review`, and `reviewer` definitions restrict `tools` to `Read`, `Grep`, `Glob`,
and `Bash`; every definition uses `model: inherit` and preloads the project
`graphify` skill through the `.claude/skills` symlink. Codex puts `architect`,
`review`, and `reviewer` in read-only sandbox mode. OpenCode denies edits for
the same read-only roles. Agy gives the read-only roles view, search, and command
tools only.

## Roster

| Agent | Area | Owned paths |
| --- | --- | --- |
| `loop` | Loop core | `src/root.zig`, `src/core/*.zig`, `src/loop/*.zig` |
| `executor` | Caller `std.Io`, work requests, concurrency | `src/executor/*.zig` |
| `stream` | Streams, TCP, UDP, pipes, TTY | `src/stream/*.zig`, `src/network/tcp/*.zig`, `src/network/udp/*.zig` |
| `filesystem` | Filesystem, DNS, OS entropy | `src/filesystem/*.zig`, `src/network/dns.zig`, `src/random/*.zig` |
| `process` | Process/signal | `src/process/`, `src/loop/{process,signal}_driver*`, `src/platform/{process,signal}*` |
| `platform` | POSIX, io_uring, epoll, kqueue, IOCP | `src/platform/*.zig`, `src/platform/**/*.zig` |
| `testing` | Tests, fixtures, benchmark harness/workloads | `tests/*`, `tests/support/*.zig`, `bench/*.zig` |
| `review` | Read-only review of any change | any changed file |
| `release` | Build, Nix, checks, CI, Dependabot, `bench/` build wiring | see ownership detail below |
| `docs` | Docs, GitHub templates, roster and client config | see ownership detail below |
| `architect` | Read-only planning and routing | affected paths |
| `developer` | Implementation coordination | specialist-owned paths |
| `reviewer` | Read-only quality gate | any changed file |
| `integrator` | Findings, final diff, verification | affected paths through owners |

`release` owns `build.zig`, `build.zig.zon`, `flake.nix`, `flake.lock`,
`.envrc`, `.pre-commit-config.yaml`, `.gitattributes`, `.github/workflows/`, and
`.github/dependabot.yml`, including the `zig build bench` build-step wiring and
cross-target compile coverage. Benchmark harness and workload sources under
`bench/` are owned by `testing` (`bench/main.zig`, `bench/harness.zig`,
`bench/simd_bench.zig`, and `bench/parity.zig`); coordinate `build.zig` wiring
with `release`.

`docs` owns root `*.md` files, `.github/*.md`, `.github/ISSUE_TEMPLATE/`,
`AGENT_DIRECTORY.md`, `.codex/TEAM_WORKFLOW.md`, `.agents/agents/`,
`.agents/rules/`, `.agents/workflows/`, `.claude/CLAUDE.md`, `.claude/agents/`,
`.codex/agents/`, `.codex/config.toml`, `.opencode/opencode.json`, and
`.opencode/agents/`. Do not edit `.agents/skills/` contents under a normal
documentation change; imported upstream skills stay byte-for-byte identical.

### Planned M16 ownership

- `loop` owns completion publication, lifecycle checks, `src/loop/staging.zig`, `src/loop/task.zig` and
  `examples/shards.zig`. Coordinate worker publication with `executor`, which owns slot return and Work.
- `testing` owns deterministic adapter and lifetime cases and bounded concurrency stress under `tests/`.
  Review M13 evidence before replacing existing paths. M17 changes belong in farbenbuilds/uWebZockets.

## Specialization Notes

- `loop` owns the public root surface in `src/root.zig`, core lifecycle and
  error modules in `src/core/{error,handle,request,completion,simd,layout}.zig`,
  loop lifecycle, timers, observers, and async notification in `src/loop/*.zig`,
  including `src/loop/loop.zig`, `src/loop/lifecycle.zig`, `src/loop/metrics.zig`,
  `src/loop/timer.zig`, `src/loop/observers.zig`,
  `src/loop/async.zig`, `src/loop/drive.zig`, `src/loop/snapshot.zig`,
  `src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`,
  `src/loop/async_driver.zig`, `src/loop/fs_event_driver.zig`,
  `src/loop/fs_event_driver/token.zig`,
  `src/loop/process_driver.zig`, `src/loop/process_driver/token.zig`,
  `src/loop/signal_driver.zig`, `src/loop/signal_driver/{token,fallback}.zig`,
  `src/loop/stream_driver.zig`, and `src/loop/stream_driver/types.zig`. It
  enforces the single loop thread,
  eight-phase order, pure transitions plus explicit effects, bounded fair
  snapshots, caller-owned stable storage, borrowed buffers, async close ordering,
  typed async send outcomes, disjoint observer/operation/stream token namespaces
  with isolated generations and a stream wait flag, and no inline callbacks.
  M13 adds comptime ISA-gated SIMD helpers (`src/core/simd.zig`), comptime
  layout proofs (`src/core/layout.zig`), zero-allocation loop/backend/timer
  counters (`src/loop/metrics.zig`), loop storage extraction
  (`src/loop/lifecycle.zig`), O(1) active/closing per-kind handle counts,
  empty-kind phase fast paths, and loop-thread completion posting without
  redundant wake syscalls.
- `executor` owns the caller-supplied `std.Io` binding and generic work
  requests in `src/executor/executor.zig`, `src/executor/state.zig`, and
  `src/executor/work.zig`. The platform executor aliases `LinuxExecutor`,
  `KqueueExecutor`, and `WindowsExecutor` are defined in
  `src/platform/platform.zig` (`platform` owner) and re-exported in
  `src/root.zig` (`loop` owner). It rejects a Tempus-owned second pool, uses
  explicit bounded concurrency, treats `error.ConcurrencyUnavailable` as
  backpressure before acceptance, and never relies on `std.Io.async` to offload
  loop work.
- `stream` owns stream ordering, TCP, UDP, pipes, and TTY in
  `src/stream/{stream,requests,admission,pipe,tty,simd,stream_dispatch}.zig`,
  `src/network/tcp/*.zig`, `src/network/udp/udp.zig`, and
  `src/network/udp/{requests,simd}.zig`. The M13 stream and UDP SIMD modules
  keep a scalar oracle as the correctness definition and gate vector paths by
  comptime ISA with explicit tails, no over-read, and no assembly; stream
  dispatch is extracted into `src/stream/stream_dispatch.zig` to keep
  `src/stream/stream.zig` within 600 lines. The generic core in
  `src/stream/stream.zig` is implemented with comptime transport hooks, one
  active read, bounded FIFO write queues with `QueueFull`, partial writes that
  retain the FIFO head and resubmit only the unsent suffix with cumulative
  terminal progress, late partial progress after accepted cancel settling once
  as `Canceled` with the accepted prefix retained and no fabricated OS code when
  none was reported, shutdown ordering,
  `Busy`/`Canceled` cancellation, and asynchronous close drain. Explicit
  `loop.cancel_operation` preserves backend raw OS codes. Write request
  types live in `src/stream/requests.zig`. TCP listen, accept, connect, read,
  write, shutdown, adoption, bounded accept queues, caller-owned stable
  accept/connect requests, typed raw errors, and asynchronous close drain live in
  `src/network/tcp/{tcp,listener,transport,requests}.zig`, driven by loop-owned
  `src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`.
  Direct Linux SQEs are chosen per operation kind before acceptance; readiness
  fallback uses the selected backend with no replay, and Windows IOCP uses
  overlapped AcceptEx/ConnectEx with pre-bind validation. Accepted POSIX sockets
  suppress SIGPIPE through `SO_NOSIGPIPE` where available and send paths use
  `MSG_NOSIGNAL` where available. UDP reuses the loop socket driver with distinct
  sendmsg/recvmsg kinds and request-owned native metadata in `src/platform/datagram.zig`,
  probes Linux SENDMSG/RECVMSG independently, selects direct SQEs or one-shot
  readiness fallback without replay, enforces one active receive per socket
  state, exposes source/message length/truncation, and uses Windows overlapped
  WSARecvFrom/WSASendTo with synchronous or deferred WSAEMSGSIZE truncation.
  Input `MSG_TRUNC` is used on Linux so original length is reported there; other
  POSIX targets and Windows report copied bytes with truncation. Synchronous UDP
  setup, bind, and local-endpoint failures keep typed error signatures while
  exposing the raw OS failure on the socket, captured before cleanup on POSIX and
  Windows with no stale or fabricated code for validation. Pipe and TTY
  streams are implemented in `src/stream/{pipe,tty}.zig`: POSIX descriptor
  readiness shares the loop token driver with one-shot epoll/kqueue/io_uring
  poll and EAGAIN rearm without replay; Unix sockets support half-close while
  anonymous pipes reject it explicitly; pipe/TTY SIGPIPE is suppressed per
  thread or per descriptor without global changes, rejecting unsupported
  fallbacks; Windows adopts only overlapped named pipes through BoundHandle/IOCP
  and rejects synchronous handles, distinguishing broken writes from read EOF
  with raw Windows codes; TTY/console controls are capability-gated with split
  window query/resize flags and unsupported async consoles or non-terminal
  descriptors return `NotSupported`.
- `filesystem` owns filesystem requests, `FsPoll` descriptor readiness, native
  `fs_event`, and M11 DNS/OS entropy in
  `src/filesystem/{fs,fs_event,admission,sendfile,worker}.zig`,
  `src/network/dns.zig`, and `src/random/random.zig` (platform wrappers live
  under `src/platform/`). M10 sendfile preselects sequenced positional direct
  io_uring read/write chunks when ring read/write is available (exact
  written-prefix progress, reservation rollback, late partial-cancel and
  late-error no-replay settlement) and otherwise uses the bounded worker plan
  with no replay; `readlink`, `realpath`, `walk`, and `copyfile` always use the
  bounded worker plan. Worker `copyfile` and `sendfile` support cooperative
  `CancelCheck` cancellation and portable coherent 64-bit progress through
  tagged 32-bit slots (`worker.zig`, safe on `x86-linux-musl`). Path/tree
  hardening preserves truncated native path prefixes, validates Windows reparse
  records and long UTF-16/surrogate boundaries, validates Linux dirent
  alignment/records, and tests with Windows junction fixtures
  (`tests/support/fs_tree_fixture.zig`) and deterministic seams
  (`tests/support/fs_tree_seams.zig`) without symlink privileges. `fs_event`
  masks Linux mapped inotify flags for clean terminal `revoked` delivery with
  `finish_terminal` cleanup, uses generation-tagged token helpers in
  `src/loop/fs_event_driver/token.zig`, and validates Windows `max_transfer_len`
  plus overflow-safe aligned `FILE_NOTIFY_INFORMATION` parsing. DNS
  and entropy run only on the caller-supplied bounded executor with caller
  storage, deterministic seams, typed capacity and raw OS failures, queued
  cancel as `Canceled` with no OS code, active cancel `Busy`, and executor
  shutdown drain to a once-per-request loop-thread callback; DNS uses native
  POSIX/Windows lookup flags and entropy uses Linux `getrandom`, BSD/macOS
  `getentropy`, or Windows `BCryptGenRandom` with unsupported targets returning
  `NotSupported`; Linux TTY termios controls use the native kernel layout under
  libc linkage. Unsupported file operations are classified before
  submit onto bounded caller concurrency with no replay; OS internal storage is
  released before callbacks; paths, buffers, results, and capacities are
  caller-owned; `FsPoll` borrows caller descriptors through the shared M5 poll
  driver and does not poll paths. `FsEvent` keeps caller paths, native record
  buffers, and name storage bound to the handle; path preparation runs on the
  caller-supplied bounded executor touching only caller state, backend
  registration runs on the loop in the completion phase, and pending starts drain
  on stop/close. It reports platform flag differences and overflow, preserves raw
  OS codes on failures, delivers callbacks only in the completions phase, and
  drains stop/close cancellation asynchronously through the platform layer.
- `process` owns process lifecycle and signal watchers in
  `src/process/{process,handle,driver,delivery,signal}.zig`, with process/signal
  loop drivers under `src/loop/process_driver*` and `src/loop/signal_driver*`
  coordinated with the `loop` owner and platform facades/backends under
  `src/platform/{process,signal}*` and `src/platform/kqueue/signal.zig`
  coordinated with the `platform` owner. Callbacks run only on the loop thread
  in the completion phase, never from a signal handler or worker. Spawned
  children are Tempus-owned while active; cancel/close cleanup is bounded and
  termination is not guaranteed, so exhausted cleanup retains the native
  PID/HANDLE and preserved failure for `cleanup_record()`, `retry_cleanup`, or
  `take_cleanup` recovery (keeping `Process` storage alive until resolved or
  taken, including after close; while exhausted `spawn`/`adopt` reject `Busy` on
  an open handle, `Closing` while closing, and `InvalidArgument` once close
  completes and unregisters the handle). Adopted
  children stay caller-owned (POSIX requires exclusive reaping preconditions;
  Windows duplicates a borrowed process `HANDLE` and closes only its duplicate);
  Linux thread-scope signal masks own only the watched bit, a process-wide Linux
  ownership registry covers native and executor signal plans, callers quiesce
  senders across start and teardown, process scope requires caller preblocking
  on every thread, and kqueue/Windows native watchers default to process scope
  with `NotSupported` for unsupported kinds/plans/scopes; kqueue
  registration-miss recovery is sleep-free and accepts only raw POSIX `ESRCH`
  with `worker_wait` handoff, and signal cancel teardown is bounded to
  `max_cancel_attempts = 8` with `force_unregister` slot release. Tests use
  only self-owned children and self-owned signals. M12 verification at `2e9b0b1`
  is recorded in TESTING.md (`macos-15` ARM runtime unclaimed).
- `platform` owns the shared POSIX layer, socket helpers, and Linux, kqueue, and
  Windows backends in `src/platform/platform.zig`, `src/platform/**/*.zig`,
  `src/platform/socket.zig`, `src/platform/datagram.zig`,
  `src/platform/posix/net.zig`, `src/platform/windows/net.zig`, and
  `src/platform/windows/winsock_startup.zig`. M13 adds Linux syscall and
  ready-event metrics, userspace CQ reap accounting with `reap_syscalls` = 0 for
  ready CQEs, and line-budget extractions in `src/platform/io_uring/ops.zig` and
  `src/platform/linux/stream_ops.zig`. It uses compile-time dispatch, per-loop Linux
  ring setup and opcode probes with typed forced selection and documented epoll
  fallback, bounded SQ/CQ batches, stable target storage until the terminal
  target CQE, and distinct cancellation CQEs and callbacks. Ring core
  capabilities (poll_add, timeout, async_cancel, read/write) are separate from
  per-kind accept/connect/send/recv/sendmsg/recvmsg support; unsupported kinds
  report `NotSupported` without staging an SQE or replay, and select readiness
  before acceptance. Linux probes SENDMSG and RECVMSG independently; Linux
  recvmsg uses input `MSG_TRUNC` for original length while other POSIX targets
  report the output flag with copied length, and Windows overlapped datagram
  receive maps synchronous or deferred WSAEMSGSIZE to truncation. Shared
  observer, operation, and stream tokens keep disjoint
  namespace bits and generation masks; observer markers isolate fs_event
  (bit 31), process (bit 30), and signal (bit 29). M12 platform modules include
  `src/platform/process.zig`, `src/platform/process/{types,posix,linux,kqueue,windows}.zig`,
  `src/platform/signal.zig`, `src/platform/signal/{types,linux,linux_owner,kqueue,windows,fallback}.zig`,
  and `src/platform/kqueue/signal.zig`, covering pidfd readiness, signalfd mask
  ownership, shared Linux per-signal ownership and pending drain, kqueue
  process/signal filters and disposition guard, Windows process
  waits/duplicate-handle adoption, and console control handler registry; M12
  verification at `2e9b0b1` is recorded in TESTING.md (`macos-15` ARM runtime
  unclaimed). Windows stream submission validates
  arguments and probes AcceptEx/ConnectEx before binding, leaving pre-bind
  rejections unbound and rebindable while retaining post-bind wrapper
  association after slot rollback. Accepted POSIX sockets set nonblocking,
  CLOEXEC, and `SO_NOSIGPIPE` where available with raw errno preserved on setup
  failures. M5 descriptor poll uses persistent epoll/kqueue registration,
  one-shot io_uring rearm, and returns `error.NotSupported` on Windows IOCP.
  M8 adds `src/platform/pipe.zig`, `src/platform/tty.zig`,
  `src/platform/windows/pipe.zig`, and `src/platform/windows/stream.zig` for
  nonblocking POSIX descriptor I/O and one-shot pipe readiness, SIGPIPE-safe
  writes without global changes, Windows overlapped named-pipe validation and
  IOCP read/write hooks, and terminal/console capability and control wrappers.
- `testing` owns `tests/`, including the deterministic fake backend, injected
  clock, manual gates, `DeferredIo`/`GatedIo`/`FakeObserverBackend`/
  `BlockingWakeBackend`/`FakeStreamTransportState`/`FakeStreamBackend` fixtures
  in `tests/support/` (`deferred_io.zig`, `gated_io.zig`,
  `observer_backend.zig`, `blocking_wake_backend.zig`, `stream_transport.zig`,
  `stream_fixture.zig`, `fake_stream_backend.zig`), `stream_stubs.zig`
  (`support.UnsupportedStreamBackend`), `socket_pair.zig`,
  bounded waits, loopback and self-owned process fixtures, the
  `tests/check-test/layout_test.zig` grouped source and test/helper layout check
  including `tests/tcp-test/accept_queue_test.zig`, the syntactic
  `tests/fs-test/fs_event_hardening_test.zig` and platform fs_event cases,
  Windows junction fixtures and deterministic seams in
  `tests/support/{fs_tree_fixture,fs_tree_seams}.zig`, split fs_event cases in
  `tests/fs-test/fs_event_live_cases.zig` and
  `tests/platform-test/fs_event_{kqueue,windows,windows_protocol}_cases.zig`,
  split transfer fixtures/cases in
  `tests/fs-test/{copy_fixture,direct_cases,live_cases}.zig`, the
  `tests/support/{process_backend,fake_signal_backend}.zig` fixtures,
  `tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
  `process_race_test.zig`, `process_live_test.zig`,
  `process_live_platform_test.zig`, `process_signal_live_test.zig`,
  `process_kqueue_test.zig`, and `process_fixture.zig`,
  `tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
  and `tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig` covering self-owned child
  and signal ownership, bounded cleanup/retained PID/HANDLE recovery, masks, fallback, live platform
  paths, and M12 token isolation,
  the `tests/check-test/style_test.zig` scan with helpers
  `style_{core,naming,rules,tree}.zig` over `build.zig`, `bench/`, `src/`, and
  `tests/` for naming, size, `<Area>: <behavior>` test strings, anonymous
  aggregation, comments/markers/builtins, and reason comments on empty
  catch/unreachable and literal `while (true)` only (syntactic, not bounds or
  type analysis), M13 SIMD/perf tests in `tests/simd-test/` and `tests/perf-test/`,
  `tests/loop-test/kind_count_test.zig`,
  `tests/check-test/{m13_surface,m13_perf_surface}_test.zig`,
  `tests/support/{counting_allocator,fake_backends}.zig`, and benchmark
  harness/workload sources in `bench/{main,harness,simd_bench,parity}.zig`, and
  `tests/platform-test/winsock_startup_test.zig` deterministic Winsock startup
  state checks, and
  stream core, TCP loopback, capability/fallback/no-replay, token isolation,
  teardown/rearm rollback, synthetic no-OS-code and late partial cancellation,
  close-drain, accepted-socket adoption/SIGPIPE suppression, Windows pre-bind
  validation, pipe/Unix-socket/TTY lifecycle including QueueFull, EOF, half-close,
  partial-write readiness resumption, shutdown ordering, active-write close
  drain, Linux pending-SIGPIPE/mask restoration, pipe-only backend rejection,
  SIGPIPE-safe raw errors, hermetic POSIX PTY controls, split window
  capabilities, Windows named-pipe broken writes/active cancellation/close drain,
  and synchronous rejection, callback-once,
  observer phase/poll, poll rearm rollback, async coalescing/typed send/close,
  and boundary coverage. Tests are written first and never weakened.
- `review` is an independent read-only gate over async I/O contracts, status
  accuracy, security, tests, formatting, documentation, and ownership.
- `release` owns build, Nix, checks, CI workflows, and Dependabot. The tree has
  build scaffolding, tests, and lint/test workflows in `.github/workflows/`;
  keep commands verified and never document unverified commands.
- `docs` owns human and agent documentation, GitHub templates, the roster, and
  client agent configuration. It keeps planned behavior labeled as planned and
  never edits skill contents, production sources, workflows, or Dependabot.
- `architect`, `developer`, `reviewer`, and `integrator` are the workflow
  roles. `architect`, `reviewer`, and `review` never edit files.

Role definitions mark unimplemented paths and policy-gated future paths as
planned until the corresponding approval and files land.

## Delivery Rules

1. Follow architect -> developer -> reviewer -> integrator for multi-part work.
2. Keep one owner per pull request scope and one writer per file.
3. The architect is read-only and produces scope, owners, acceptance criteria,
   risks, and checks.
4. The developer reports changed files, behavior covered, commands actually run,
   and unresolved risks. Never claim an unrun check passed.
5. The reviewer is read-only and reports severity-ranked findings with file and
   line references.
6. The integrator routes findings to owners, re-reviews changed areas, and
   verifies the final combined diff.
7. Cross-scope changes are handed to the owning agent instead of edited in the
   same pass.
8. No agent commits, pushes, tags, or opens a pull request unless the user
   explicitly asked.
9. Pull requests explain what changed and why, identify the change type, link
   issues when applicable, list verification commands and results, and carry an
   assignee and accurate labels.

## Required Checks

The M0-M13 build graph and implementation paths exist, including the generic
stream core, TCP, UDP, pipes/TTY, M9 filesystem baseline and `fs_poll`
descriptor readiness, M10 tree/transfer and native `fs_event`, M11 DNS/OS
entropy, M12 process/signal watchers, and M13 SIMD/layout/metrics modules,
benchmark suite, and parity tests. M13 combined-tree verification at `2f7ff24`
is recorded in TESTING.md: PR #70 hosted checks passed 28/28 including
`macos-15` Apple Silicon ARM64, with local WSL Linux 1618/1620 (2 skipped) and
Windows 1538/1620 (82 skipped); recorded measurements and open external parity
gaps are in PERFORMANCE.md. M12 combined-tree verification at `2e9b0b1` remains
historical in TESTING.md: local WSL Linux and Windows gates passed, and PR 65
hosted checks passed 27/28 at observation with `macos-15` ARM queued and
unclaimed. Combined main `9681053` verification is recorded in TESTING.md:
local WSL Linux Zig 0.17.1 `zig fmt --check .`, `zig build`, and `zig build check`
passed with Debug and ReleaseSafe each 663 passed, 1 skipped (664 total),
1326/1328 passed and 2 skipped across both modes; hosted GitHub Actions run
52817360535 passed 26/27 completed jobs with Linux x86_64/arm64 at 663 pass and 1 skip
per mode, Windows x86_64 625 pass and 39 skip per mode (1250/1328 passed, 78
skipped), macOS Intel and FreeBSD amd64 654 pass and 10 skip per mode
(1308/1328 passed, 20 skipped), Locked Nix Checks passed, and all 20 cross-check
targets passed; Run Zig Tests (macos-15) Apple Silicon completed as cancelled and is not claimed passed (the overall
workflow failed only because of that cancelled job). Historical Windows x86_64 on `d7e2e76` (528/567 per suite, 39
skipped), Windows M10 on `a4b1fbd`, and standalone M11 on `e9dab433` records
remain in TESTING.md. Kqueue stream, UDP, pipe/TTY, and fs_event tests remain
gated to native targets. M9, M10, and M11 correctness work and the native
`fs_event` slice with async path preparation are complete; M12 process and
signal watchers are implemented and verified at `2e9b0b1` (evidence in
TESTING.md; `macos-15` ARM runtime unclaimed at that run); M13 is implemented
and verified at `2f7ff24` (28/28 hosted PR #70 checks including `macos-15`
Apple Silicon ARM64) with recorded measurements and open external parity gaps
in PERFORMANCE.md; M17 downstream parity remains deferred, and M14-M16 plus
examples remain planned or future. Code changes use the
verified Zig commands recorded in
[CONTRIBUTING.md](CONTRIBUTING.md), including cross-target checks through
`zig build check -Dtarget=<target>`. Do not assert CI results that were not
observed.

Documentation and agent tooling changes use:

```sh
git diff --check
pre-commit run --all-files
git status --short
```

Also review relative links, balanced code fences, the 120-column limit,
the 600-line cap for non-documentation files, no emoji, JSON and TOML syntax,
symlink and skill parity, absent hooks and plugins, clean scope, and no generated
output or secrets. Run `graphify update .` after documentation changes and verify
the local graphify query path.

## Skill Coverage

| Skill | Loaded by |
| --- | --- |
| `zig-0-17` | loop, executor, stream, filesystem, process, platform, testing, release |
| `zig-best-practices` | loop, executor, stream, filesystem, process, platform, testing, review |
| `zig-testing` | loop, executor, stream, filesystem, process, platform, testing |
| `zig-tiger-style` | all roles except release and docs |
| `dod` | loop, executor, stream, filesystem, process, platform, testing |
| `pragmatic-functional-programming` | architect, reviewer, review, and domain specialists except testing |
| `codebase-design` | all roles except release, docs, and testing |
| `improve-codebase-architecture` | architect |
| `untangle-codebase` | architect, developer, reviewer, integrator, review |
| `grilling`, `grill-me` | architect |
| `github-git` | developer, reviewer, integrator, review, release, docs |
| `thermo-nuclear-code-quality-review` | reviewer, review |
| `ponytail` | architect, developer, reviewer, integrator, review, release, docs |
| `caveman` | docs |
| `context7` | docs |
| `domain-modeling` | docs |
| `nix-hermetic` | release |
| `nix-best-practices` | release |
| `graphify` | all roles |

## graphify

When `graphify-out/graph.json` exists, start every codebase question with
`graphify query "<question>"` before broad grep or source reads. Use
`graphify path` and `graphify explain` for relationships and concepts, and
`graphify affected` and `graphify god-nodes` for impact and hubs. Every
architect, developer, reviewer, and integrator handoff carries that rule.

Graphify runs locally only. Never dispatch graphify extraction subagents or
upload the corpus. Refresh with `graphify update .` after code or documentation
changes; `graphify-out/` is generated and gitignored. The graphify skill lives
only in the canonical `.agents/skills/graphify/` tree and is reached through the
client skill symlinks.
