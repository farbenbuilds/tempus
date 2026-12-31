# Codex Agent Team

Codex custom agents in `.codex/agents/` mirror the specialists in
`.opencode/agents/`, `.claude/agents/`, and `.agents/agents/` and add the four
workflow roles. Root project instructions remain in `AGENTS.md`; the ownership
map remains in `AGENT_DIRECTORY.md`. tempus has M0-M5 complete and the M6 generic stream core, TCP, M7 UDP, M8
pipes/TTY, and the M9 filesystem baseline plus `FsPoll` readiness implemented,
including
`src/stream/stream.zig`, `src/stream/{pipe,tty}.zig`, `src/network/tcp/*.zig`,
`src/network/udp/udp.zig`, `src/platform/datagram.zig`,
`src/platform/{pipe,tty}.zig`, `src/platform/windows/{pipe,stream}.zig`,
`src/loop/stream_driver.zig`, `src/loop/stream_driver/types.zig`,
`src/loop/stream_driver/{pipe,attach}.zig`, `src/loop/observers.zig`,
`src/loop/async.zig`,
`src/loop/{drive,snapshot,observers_driver,poll_rearm,async_driver}.zig`,
`tests/observers-test/`, `tests/stream-test/`, `tests/tcp-test/`,
`tests/udp-test/`, `tests/pipe-test/`, `tests/tty-test/`, `tests/async-test/`,
`tests/fs-test/`,
`FakeObserverBackend`, `BlockingWakeBackend`, `FakeStreamTransportState`,
`FakeStreamBackend`, `stream_stubs.zig` (`support.UnsupportedStreamBackend`), and
`socket_pair.zig`. M5 descriptor poll uses persistent Linux epoll/kqueue,
one-shot Linux io_uring rearm, and returns `error.NotSupported` on Windows IOCP;
`Async.send` returns typed `Closing`/`Busy`/`QueueFull` outcomes. M6 TCP uses
per-kind ring capabilities separate from ring core with pre-acceptance fallback
and no replay, disjoint observer/operation/stream token namespaces, late partial
cancel progress settling once with the accepted prefix retained, accepted-socket
SIGPIPE suppression, and Windows pre-bind validation. Limits are IPv4 only, fixed
queue/slot bounds, no Windows readiness stream fallback, 32-bit kqueue
`NotSupported`, and opt-in multishot/registered buffers disabled. M7 UDP
implements bind/send/one active receive with source/truncation, stable datagram
metadata, independent Linux SENDMSG/RECVMSG probes with direct SQEs or readiness
fallback without replay, and Windows WSARecvFrom/WSASendTo with WSAEMSGSIZE. M8
pipes/TTY reuse the stream core and token driver for connected/adopted Unix
sockets, anonymous pipes, Windows overlapped named pipes, and POSIX terminal
streams with one-shot readiness and no replay, explicit half-close `NotSupported`,
per-thread or per-descriptor SIGPIPE protection without global changes, and capability-gated TTY/console
controls with explicit async console `NotSupported`. Local WSL Linux Debug and
ReleaseSafe checks on combined main `2f7ff24` passed `zig fmt --check .`,
`zig build -j3`, `zig build check -j3`, and `zig build test -j3 --summary all`
with 809 passed and 1 skipped per mode (1618/1620); local Windows passed
1538/1620 (82 skipped). PR #70 hosted checks passed 28/28 including `macos-15`
Apple Silicon ARM64, with Ubuntu x86_64/ARM each 1618/1620, macOS/FreeBSD each
1600/1620, Windows 1542/1620, all 20 cross-checks including `bench/`, and
Locked Nix Checks. M12 verification at `2e9b0b1` and M9-M11 at `9681053` remain
historical in TESTING.md.
M9 filesystem baseline, `FsPoll` descriptor readiness, M10 tree/transfer
operations (`src/filesystem/{fs,admission,sendfile,worker}.zig`) with direct
sequenced positional io_uring sendfile, worker cooperative cancellation and
tagged coherent 64-bit progress, path/tree prefix and record hardening, Windows
junction fixtures (`tests/support/fs_tree_fixture.zig`) and deterministic seams
(`tests/support/fs_tree_seams.zig`), and native `fs_event` with executor path
preparation, loop-completion registration, raw failure preservation,
pending-start stop/close drain, token helpers in
`src/loop/fs_event_driver/token.zig`, Linux mapped-flag revoked delivery, and
Windows bounds/record parsing are implemented. The M11 DNS and OS entropy slice
(`src/network/dns.zig`, `src/random/random.zig`, `src/platform/dns*`,
`src/platform/random.zig`) is implemented over the bounded caller executor with
caller storage, deterministic seams, resolver flags, queued cancel/active
`Busy`, shutdown drain, libc and `ws2_32`/`bcrypt` linkage, and Linux native
kernel termios controls under libc linkage. M12 process and signal watcher
modules (`src/process/{process,handle,driver,delivery,signal}.zig`, loop
drivers, and platform process/signal backends) are implemented, including
bounded process cleanup with retained CleanupRecord PID/HANDLE recovery through
cleanup_record, retry_cleanup, and take_cleanup; verified at `2e9b0b1`
(evidence in TESTING.md; `macos-15` ARM runtime unclaimed at that run). M13
SIMD differential kernels, comptime layout proofs, hot-path counters, Linux
backend parity tests, and the zero-dependency benchmark suite are implemented
and verified at `2f7ff24` (PR #70: 28/28 hosted checks including `macos-15`
Apple Silicon ARM64): `src/core/{simd,layout}.zig`,
`src/stream/{simd,stream_dispatch}.zig`, `src/network/udp/simd.zig`,
`src/loop/{metrics,lifecycle}.zig`, `src/platform/io_uring/ops.zig`,
`src/platform/linux/stream_ops.zig`, and
`bench/{main,harness,simd_bench,parity}.zig` (`zig build bench` with
`-Dbench-section`, `-Dbench-workload`, `-Dbench-backend`; harness/workloads
owned by `testing`, build wiring by `release`). Recorded SIMD,
forced-epoll-vs-io_uring, and external libxev/zio.ev results and open external
parity gaps (throughput/latency/RSS and unavailable external `strace` syscall
counts) are in PERFORMANCE.md before M17. M17 downstream parity remains
deferred, and other remaining runtime layers stay planned. CI workflows
are configured for native Linux, macOS, Windows, and FreeBSD x86_64 VM tests,
locked Nix checks, and compile-only cross build/check targets; NetBSD and OpenBSD
remain compile-only and DragonFly is not compile-checked because its libc is
unavailable in the verified toolchain. Treat role scopes as ownership from
`CODEBASE.md`, mark unimplemented or policy-gated work as planned, and never
claim unverified CI results or unimplemented behavior.

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

## Procedure

1. `architect` reads the request, relevant instructions, and specialist
   ownership boundaries. It returns assumptions, a scoped plan, dependencies,
   and acceptance criteria. It does not edit files.
2. `developer` implements the assigned slice. For subsystem work, the root agent
   selects the matching specialist as the developer or asks it for focused
   guidance. Independent slices may run in parallel only when they do not edit
   the same files.
3. `reviewer` receives the final diff and verification evidence after
   implementation. It is read-only and reports actionable findings with file and
   line references. Findings return to the developer; changed work gets another
   review.
4. `integrator` takes the architect plan, developer report, and reviewer
   findings; checks ownership boundaries, scope, required commands, and the
   final diff; then prepares the delivery summary. Integration does not override
   project gates or silently discard findings. Every opened or updated pull
   request is assigned to its owner and carries at least one existing repository
   label; an unassigned or unlabeled pull request is not ready for review.

The root agent owns orchestration and the final response. No phase is complete
until its output is returned. Apply relevant skills from `.agents/skills/` and
the project rules in `AGENTS.md`, `AGENT_DIRECTORY.md`,
`CODING_CONVENTION.md`, and `CONTRIBUTING.md`. Report commands and their actual
outcomes; never claim checks that were not run. Do not commit, push, tag, or open
a pull request unless the user explicitly asks.

## Graphify

When `graphify-out/graph.json` exists, each phase starts codebase questions with
`graphify query "<question>"` before broad grep or source reads. Use
`graphify path` and `graphify explain` for relationships and concepts, and
`graphify affected` and `graphify god-nodes` for impact and hubs. The architect
passes this rule into every worker prompt. The developer runs `graphify update .`
after code or documentation changes. The reviewer confirms graph use and
freshness before reporting ready for integration. If the graph is missing or
stale, say so and fall back to source reads. Graphify runs locally only; never
dispatch graphify extraction subagents or upload the corpus.

Architecture work may use `codebase-design`, `improve-codebase-architecture`,
`domain-modeling`, and `grilling`; the architect owns the vocabulary and the
plan. Reviewers may add `thermo-nuclear-code-quality-review` as a second lens on
structural diffs. Whole-codebase refactor requests may use `untangle-codebase`;
its decision log stays outside the repository and every behavior-preserving
slice runs the project gates. Project overrides in `AGENTS.md` win over
vendored defaults, including the no-emoji rule and the scratch-only architecture
report.

## Current Checks

Code changes use the verified Zig commands in
`CONTRIBUTING.md`. Documentation and agent changes use `git diff --check`,
`pre-commit run --all-files`, and `git status --short`.
