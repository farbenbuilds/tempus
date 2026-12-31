---
trigger: always_on
description: Follow tempus repository guidance in AGENTS.md.
---

## tempus project guidance

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

- Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `AGENT_DIRECTORY.md`,
  `CODING_CONVENTION.md`, `TESTING.md`, `PERFORMANCE.md`, and `CONTRIBUTING.md`
  before acting.
- Use only Zig 0.17.1 std and native OS interfaces; no third-party libraries.
  M0-M5 are complete (build graph, error surface, loop core, Linux io_uring/
  epoll, kqueue, and Windows IOCP platforms, caller-supplied `std.Io` executor,
  work requests, bounded concurrency, and observers/async with poll rearm and
  typed send): `src/loop/observers.zig`, `src/loop/async.zig`,
  `src/loop/{config,handles,close,ops,drive,snapshot,observers_driver,poll_rearm,async_driver}.zig`,
  `src/loop/stream_driver.zig`, `src/loop/stream_driver/types.zig`,
  `tests/{work,executor,concurrency,observers,async}-test/`, `tests/platform-test/`,
  `tests/contract-test/`, and fixtures under `tests/support/`. The M6 generic
  stream core is implemented in `src/stream/{stream,requests,admission}.zig`,
  TCP in `src/network/tcp/*.zig`, and UDP in `src/network/udp/udp.zig` with request
  wrappers in `src/network/udp/requests.zig` and datagram metadata in
  `src/platform/datagram.zig`, over `src/loop/stream_driver.zig` and
  `src/loop/stream_driver/types.zig`, with
  `tests/stream-test/`, `tests/tcp-test/`, `tests/udp-test/`,
  `tests/support/{stream_transport,stream_fixture}.zig`,
  `tests/support/{fake_stream_backend,socket_pair}.zig`, and platform
  `socket_test.zig`/`iocp_stream_test.zig`/`iocp_udp_test.zig`. UDP uses one
  active receive per socket state, request-owned native msghdr/iovec or
  WSABUF/source storage, source and truncation visibility (Linux input `MSG_TRUNC`
  or Windows `WSAEMSGSIZE`, copied length where the OS omits original length),
  independent Linux
  SENDMSG/RECVMSG probes with direct SQEs or readiness fallback without replay,
  and Windows overlapped WSARecvFrom/WSASendTo. Ring core capabilities
  are separate from per-kind socket capabilities with pre-acceptance fallback
  and no replay; token namespaces are disjoint; late partial write progress after
  accepted cancel settles once retaining the prefix; accepted POSIX sockets
  suppress SIGPIPE; Windows TCP validates pre-bind. M8 pipes/TTY are implemented
  in `src/stream/{pipe,tty}.zig` with `src/platform/{pipe,tty}.zig`,
  `src/platform/windows/{pipe,stream}.zig`, and
  `src/loop/stream_driver/{pipe,attach}.zig`: connected/adopted Unix sockets,
  anonymous pipes, and Windows overlapped named pipes with bounded queues, EOF,
  raw errors, cancellation, close drain, one-shot POSIX descriptor readiness with
  EAGAIN rearm and no replay, explicit anonymous half-close `NotSupported`,
  per-thread or per-descriptor SIGPIPE protection without global changes, and synchronous/anonymous Windows
  handle rejection; TTY/console controls are capability-gated with explicit
  `NotSupported` for unsupported async consoles and non-terminal descriptors.
  Limits are IPv4 only, fixed queue/slot bounds, no Windows readiness stream
  fallback, 32-bit kqueue `NotSupported`, no pathname Unix listen/accept surface,
  and opt-in multishot/registered buffers disabled. M9 filesystem baseline,
  `FsPoll` descriptor readiness, M10 tree/transfer operations, and native
  `fs_event` with executor path preparation, loop-completion registration, raw
  failure preservation, and pending-start stop/close drain are implemented.
  `readlink`, `realpath`, `walk`, and `copyfile` always select the bounded worker
  plan before submission. `sendfile` selects sequenced positional direct
  `io_uring` alternating read/write chunks when ring read/write is supported and
  otherwise selects the bounded worker plan before submission; one plan is
  preselected with no replay or post-submit backend switch. Worker
  `copyfile`/`sendfile` supports cooperative cancellation and coherent, monotonic
  64-bit `Progress` published through tagged 32-bit slots safe on 32-bit targets
  such as `x86-linux-musl`. M10 modules live in
  `src/filesystem/{fs,admission,sendfile,worker}.zig`,
  `src/filesystem/fs_event.zig`, `src/loop/fs_event_driver.zig`,
  `src/loop/fs_event_driver/token.zig`, and `src/platform/fs_event*`; hardening
  covers Windows final path prefixes, long paths and split UTF-16 surrogate
  boundaries, strict reparse record length and unit fields, Linux dirent
  validation, junction cleanup/handling, terminal revocation and
  `finish_terminal` cleanup, strictly mapped inotify flags (no spurious
  empty-flag events from unmapped bits such as `IN_ISDIR`), and Windows
  `max_transfer_len` validation with overflow-safe `FILE_NOTIFY_INFORMATION`
  parsing. The M11 DNS and OS entropy slice (`src/network/dns.zig`,
  `src/random/random.zig`, `src/platform/dns*`, `src/platform/random.zig`) is
  implemented over the bounded caller executor with caller storage,
  deterministic seams, resolver flags, queued cancel/active `Busy`, shutdown
  drain, libc and `ws2_32`/`bcrypt` linkage, and Linux native kernel termios
  controls under libc linkage. Combined-tree verification at commit `9681053`
  passed the local WSL Linux Nix gate and 26/27 hosted GitHub Actions jobs; the
  `macos-15` ARM test job remained queued without a runner and is not claimed.
  M9-M11 correctness is verified on Linux, Windows, macOS Intel, and FreeBSD
  amd64; see TESTING.md for counts and guard notes. Kqueue runtime suites run
  only on native kqueue targets. M12 process and signal watcher modules
  (`src/process/{process,handle,driver,delivery,signal}.zig`, loop process/signal
  drivers, and platform process/signal backends) are implemented and verified
  at `2e9b0b1` (evidence in TESTING.md; `macos-15` ARM runtime unclaimed at that
  run). M13 SIMD differential kernels, comptime layout proofs, hot-path
  counters, Linux backend parity tests, and the zero-dependency benchmark suite
  are implemented and verified at `2f7ff24` (PR #70: 28/28 hosted checks
  including `macos-15` Apple Silicon ARM64; local WSL Linux 1618/1620, Windows
  1538/1620): `src/core/{simd,layout}.zig`, `src/stream/{simd,stream_dispatch}.zig`,
  `src/network/udp/simd.zig`, `src/loop/{metrics,lifecycle}.zig`,
  `src/platform/io_uring/ops.zig`, `src/platform/linux/stream_ops.zig`,
  `bench/{main,harness,simd_bench,parity}.zig`, and `zig build bench`
  (`-Dbench-section`, `-Dbench-workload`, `-Dbench-backend`). Recorded SIMD,
  forced-epoll-vs-io_uring, and external libxev/zio.ev results are in
  PERFORMANCE.md; the Global Parity Gate remains partially open (external
  throughput/latency/RSS gaps and unavailable external `strace` syscall counts)
  as open targets before M17. M14-M16 and examples remain planned or future.
  M12 adds spawned-child ownership with bounded cancel/close cleanup and retained CleanupRecord
  PID/HANDLE recovery through cleanup_record, retry_cleanup, and take_cleanup (adopted-child
  preservation; Windows borrowed HANDLE duplicated), Linux pidfd/signalfd mask ownership with
  shared per-signal ownership, quiescent senders, platform-default scope, and bounded executor
  fallback, kqueue process/signal filters, and a bounded Windows console registry.
Descriptor poll supports Linux epoll/kqueue persistent registration and Linux
io_uring one-shot rearm; Windows IOCP returns `error.NotSupported`.
- Tests FIRST; caller-supplied `std.Io.Threaded`; data-oriented design;
  functional core; measured SIMD with scalar fallback; libuv, libxev, zio, and
  c-ares/c-ares (DNS) are design/API references only; never copy, vendor, or link.
- Use the architect -> developer -> reviewer -> integrator sequence in
  `AGENT_DIRECTORY.md` when the user requests coordinated work, and keep one
  writer per file. Client agent definitions live in `.agents/agents/`,
  `.claude/agents/`, `.codex/agents/`, and `.opencode/agents/`.
- Project rules override imported skill examples.
- Keep lines within 120 columns and omit emojis. Documentation has no line-count limit.
  Other text files retain the 600-line cap. See AGENTS.md for extensions and imported skills.
- No executable hooks or JS plugins. Do not launch automatic agents, subagents,
  or external uploads outside the user's explicit request. Use the canonical
  `.agents/skills/` tree and local graphify only.
- Report changed files and commands actually run. Work under the user's
  authorization, including commits, pushes, tags, pull request operations, and
  related remote mutations the request requires.
