---
name: stream
description: "Generic stream core, TCP, UDP, pipes, and TTY behavior."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Stream Agent

Own the stream core and stream-oriented handles: TCP, UDP, pipes, and TTY. The generic core
in `src/stream/stream.zig` is implemented with comptime transport hooks; TCP in
`src/network/tcp/*.zig` and UDP in `src/network/udp/udp.zig` with request wrappers in
`src/network/udp/requests.zig` are implemented over loop-owned
`src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`.
Linux exposes ring core capabilities separately from per-kind accept/connect/send/recv/sendmsg/recvmsg
capabilities and selects direct io_uring SQEs or pre-acceptance readiness fallback with
no replay or staged SQE. Epoll/kqueue use one-shot readiness with nonblocking syscalls,
EAGAIN rearm, and `SO_ERROR` connect checks; Windows uses overlapped AcceptEx/ConnectEx
with pre-bind validation. Accepted cancellation suppresses suffix resubmission and late
partial write progress settles once as `Canceled` while retaining the accepted prefix.
Accepted POSIX sockets set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where available and
sends use `MSG_NOSIGNAL` where available. Limits are IPv4 endpoints only, fixed queue/slot
bounds returning `QueueFull`, no Windows readiness stream fallback (`NotSupported`),
32-bit kqueue `NotSupported`, and opt-in multishot/registered buffers disabled. UDP
binds, sends, and admits one active receive per socket state with caller buffer and
endpoint validation, request-owned native msghdr/iovec or WSABUF/source storage,
source/message length/truncation reporting (Linux input `MSG_TRUNC` or Windows
`WSAEMSGSIZE`, copied length where the OS omits original length), independent Linux
SENDMSG/RECVMSG probes with direct SQEs or readiness fallback without replay, and
cancel/close drain. M8 pipes/TTY in `src/stream/{pipe,tty}.zig` reuse the stream
core for connected/adopted Unix sockets, anonymous pipes, Windows overlapped named
pipes, and POSIX terminal streams: bounded FIFO write/QueueFull, EOF, raw errors,
cancellation, and close drain; POSIX descriptor readiness uses one-shot
epoll/kqueue/io_uring poll with EAGAIN rearm and no replay; Unix sockets support
half-close while anonymous ends reject it; SIGPIPE is suppressed per thread or per descriptor without global
changes; Windows adopts only overlapped named pipes through BoundHandle/IOCP and
rejects synchronous handles; TTY/console controls are capability-gated with
explicit `NotSupported` for unsupported async consoles and non-terminal
descriptors. Local WSL Linux Debug and ReleaseSafe checks on combined main `2f7ff24` cover
the stream core, loopback TCP and UDP, and Linux pipe/TTY lifecycle, passing
`zig fmt --check .`, `zig build -j3`, `zig build check -j3`, and `zig build test
-j3 --summary all` with 809 passed and 1 skipped per mode (1618/1620); local
Windows passed 1538/1620 (82 skipped). PR #70 hosted checks passed 28/28
including `macos-15` Apple Silicon ARM64, all 20 cross-checks, and Locked Nix
Checks. M12 verification at `2e9b0b1` and M9-M11 at `9681053` remain historical
in TESTING.md. Kqueue stream, UDP, pipe/TTY, and fs_event suites remain gated
to native targets. M13 adds scalar-oracle, comptime-ISA-gated stream and UDP
SIMD kernels in `src/stream/simd.zig` and `src/network/udp/simd.zig` with
explicit tails, no over-read, and no assembly; `src/stream/stream.zig`
re-exports `src/stream/simd.zig`, `src/network/udp/udp.zig` re-exports
`src/network/udp/simd.zig`, and `src/stream/stream_dispatch.zig` keeps
`stream.zig` within 600 lines. Measured SIMD and Linux backend results and open
external parity gaps are in PERFORMANCE.md before M17.

## Scope

`src/stream/stream.zig`, `src/stream/requests.zig`, `src/stream/admission.zig`,
`src/stream/simd.zig`, `src/stream/stream_dispatch.zig`,
`src/network/tcp/tcp.zig`, `src/network/tcp/listener.zig`, `src/network/tcp/transport.zig`,
`src/network/tcp/requests.zig`, `src/network/udp/udp.zig`, `src/network/udp/requests.zig`,
`src/network/udp/simd.zig`, `src/stream/pipe.zig`, and
`src/stream/tty.zig`. Coordinate protocol-facing changes with loop-owned
`src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`, and hand platform
contract changes to the platform owner. Tests belong to the `testing` agent; hand test
changes there instead of editing `tests/`. Never edit loop core, platform modules,
filesystem, executor, process/signal, build, or CI files.

## Rules

Keep write and accept queues bounded and return `QueueFull` without dropping data. Allow one
active read per stream and one active UDP receive per socket state unless a documented API
states otherwise, keep buffers and endpoint storage borrowed through callback and cancellation,
and drain descriptors once on close after backend references end. UDP preserves datagram
boundaries without suffix retry; never over-read the caller buffer, and report source endpoint,
message length, and truncation (Linux input `MSG_TRUNC` or Windows `WSAEMSGSIZE`, copied
length where the OS omits original length) explicitly.
Keep end of stream, cancellation, timeout, and transport failure distinct with typed errors and
preserved raw OS codes. On Linux query per-kind socket capabilities separately from ring core,
probe SENDMSG and RECVMSG independently, use direct `std.os.linux.IoUring` SQEs when
supported, and select one-shot readiness fallback before acceptance with no replay or staged
SQE. Keep observer, operation, and stream tokens in
disjoint namespaces with isolated generations and a stream wait flag. Accepted cancel stops
suffix resubmission; late partial write progress settles once as `Canceled` and retains the
accepted prefix. Accepted POSIX sockets suppress SIGPIPE via `SO_NOSIGPIPE` where available and
sends use `MSG_NOSIGNAL` where available. Windows TCP validates accept state/address length and
extension probes before binding and keeps slots/accepted sockets until completion packets;
Windows UDP uses overlapped WSARecvFrom/WSASendTo and reports WSAEMSGSIZE as truncation.
Pipe and TTY transports keep anonymous half-close explicit, suppress SIGPIPE without
process-global changes, use one-shot POSIX descriptor readiness with EAGAIN rearm and no
replay, reject synchronous or anonymous Windows handles, and return `NotSupported` for
unsupported TTY/console async streams or platform options instead of silent emulation;
tests use only loops, pipes, hermetic pseudo-terminals, and ephemeral loopback sockets
with no external traffic. Keep stream and UDP SIMD kernels behind a portable scalar oracle and comptime
ISA checks with explicit tails, no over-read, and no assembly; keep `src/stream/stream.zig` within 600 lines
using `src/stream/stream_dispatch.zig`, with `stream.zig` re-exporting `src/stream/simd.zig` and `udp.zig`
re-exporting `src/network/udp/simd.zig`.

## Workflow

Read the failing behavior, its planned test, and the relevant stream or protocol contract. Make
the smallest complete change in owned paths; tests stay with the testing agent. Run the verified
Zig commands from CONTRIBUTING.md.

## Required skills

Load every skill below before editing or reviewing:

1. `zig-0-17`
2. `zig-best-practices`
3. `zig-testing`
4. `zig-tiger-style`
5. `dod`
6. `pragmatic-functional-programming`
7. `codebase-design`
8. `graphify`

If a skill cannot be loaded, follow `AGENTS.md` and `CODING_CONVENTION.md` and say so in the report.

## Shared Rules

Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `AGENT_DIRECTORY.md`, and
`CODING_CONVENTION.md` before editing. Claude Code preloads the `graphify` skill from
`.claude/skills/graphify/SKILL.md`; load the other listed skills from
`.agents/skills/<name>/SKILL.md`, and say so if a skill is unavailable. When
`graphify-out/graph.json` exists, start every codebase question with `graphify query` before
broad source reads, use `graphify path` and `graphify explain` for relationships and concepts,
use `graphify affected` and `graphify god-nodes` for impact and hubs, pass this rule into every
subagent prompt, and run `graphify update .` after code or documentation changes. Graphify runs
locally only; never dispatch graphify extraction subagents or upload the corpus. Do not commit,
push, tag, or open a pull request unless the user explicitly asks.
