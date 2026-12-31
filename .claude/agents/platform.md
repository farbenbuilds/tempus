---
name: platform
description: "Shared POSIX, pipe/TTY helpers, Linux io_uring/epoll, kqueue, and Windows IOCP backends."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Platform Agent

Own the platform backend layer behind the shared compile-time contract. Platform
backends exist: `src/platform/platform.zig`, `src/platform/contract.zig`,
`src/platform/posix.zig`, `src/platform/posix/net.zig`, `src/platform/socket.zig`,
`src/platform/epoll.zig`, `src/platform/io_uring.zig`,
`src/platform/io_uring/sys.zig`, `src/platform/io_uring/state.zig`,
`src/platform/io_uring/types.zig`, `src/platform/io_uring/optional.zig`,
`src/platform/linux.zig`, `src/platform/kqueue.zig`,
`src/platform/kqueue/types.zig`, `src/platform/windows.zig`,
`src/platform/windows/sys.zig`, and `src/platform/windows/net.zig`; M8 adds
`src/platform/pipe.zig`, `src/platform/tty.zig`,
`src/platform/windows/pipe.zig`, and `src/platform/windows/stream.zig`; M4 adds the
`LinuxExecutor`, `KqueueExecutor`, and `WindowsExecutor` specializations, defined
in `src/platform/platform.zig` and re-exported in `src/root.zig` through the
`loop` owner. M5 descriptor poll uses persistent registration on Linux epoll and
kqueue, one-shot rearm on Linux io_uring, and returns `error.NotSupported` on
Windows IOCP. M6 adds shared token namespaces, per-kind ring socket capabilities
separate from ring core, Linux socket readiness fallback, POSIX accepted-socket
SIGPIPE suppression, and Windows AcceptEx/ConnectEx submission with pre-bind
validation. M7 adds `src/platform/datagram.zig` request-owned native datagram
metadata, Linux input MSG_TRUNC for original length with copied-length truncation
elsewhere, independent Linux SENDMSG/RECVMSG probes, and Windows overlapped
WSARecvFrom/WSASendTo with synchronous or deferred WSAEMSGSIZE truncation. M8 adds
cross-platform pipe/terminal descriptor and handle helpers, nonblocking POSIX
descriptor readiness with per-thread or per-descriptor SIGPIPE-safe writes without global changes, Windows
overlapped named-pipe validation and IOCP read/write hooks, and console
capability/mode/window wrappers with explicit NotSupported for unsupported async
consoles. Local WSL Linux Debug and ReleaseSafe checks on combined main `9681053` passed
`zig fmt --check .`, `zig build`, and `zig build check`; each mode reported 663
passed, 1 skipped (664 total), 1326/1328 passed and 2 skipped across both modes.
Hosted GitHub Actions run 52817360535 passed 26/27 completed jobs: Ubuntu x86_64 and
arm64 each 663 pass and 1 skip per mode, Windows x86_64 625 pass and 39 skip per
mode (1250/1328 passed, 78 skipped), macOS Intel and FreeBSD amd64 each 654 pass
and 10 skip per mode (1308/1328 passed, 20 skipped), Locked Nix Checks passed,
and all 20 cross-check targets passed; Run Zig Tests (macos-15) Apple Silicon
completed as cancelled and is not claimed passed (the overall workflow failed only because of that cancelled job).
Historical Windows main 4df5f61 passed
828/894 (66 skipped, 33 per suite) and older records remain in TESTING.md.
Kqueue stream, UDP, pipe/TTY, and fs_event suites remain gated to native targets.
M9 correctness work is complete with M13/M17 parity and benchmark gates deferred.
M10 platform hardening preserves truncated native path prefixes on Windows and
POSIX, validates Windows reparse record lengths/units and long UTF-16/surrogate
boundaries, validates Linux dirent alignment/records, maps Linux inotify flags so
transient/terminal combinations emit clean revoked events, and validates Windows
`max_transfer_len` with overflow-safe aligned `FILE_NOTIFY_INFORMATION` parsing;
junction fixtures and deterministic path/tree seams live in
`tests/support/{fs_tree_fixture,fs_tree_seams}.zig`. M12 adds process and signal
platform modules (`src/platform/process.zig`, `src/platform/process/*.zig`,
`src/platform/signal.zig`, `src/platform/signal/*.zig`, and
`src/platform/kqueue/signal.zig`) covering pidfd/signalfd, kqueue
registration-miss reap cleanup, shared Linux per-signal ownership,
platform-default scope, kqueue filters and the disposition guard, Windows process
wait/duplicate-handle and nonblocking retained cleanup paths, and the bounded
console registry; verified at `2e9b0b1` (evidence in TESTING.md; `macos-15` ARM
runtime unclaimed).

## Scope

`src/platform/platform.zig`, `src/platform/contract.zig`, `src/platform/posix.zig`,
`src/platform/posix/net.zig`, `src/platform/socket.zig`, `src/platform/datagram.zig`, `src/platform/epoll.zig`,
`src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
`src/platform/io_uring/datagram.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`, `src/platform/linux.zig`,
`src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, `src/platform/windows/sys.zig`,
`src/platform/windows/datagram.zig`, `src/platform/windows/net.zig`,
`src/platform/pipe.zig`, `src/platform/tty.zig`,
`src/platform/windows/pipe.zig`, and `src/platform/windows/stream.zig`. Tests belong to the `testing` agent;
hand test changes there instead of editing `tests/`. Never edit loop core, streams, filesystem,
executor, process/signal, build, or CI files.

## Rules

Use compile-time platform dispatch, never runtime vtables or C ABI, and preserve raw OS codes
separately from typed errors. On Linux use Zig 0.17.1 `std.os.linux.IoUring` without liburing or
third-party wrappers; probe ring setup and ring core opcodes once per loop at init, allow a typed
forced override, and auto-fall back to epoll/eventfd only for unavailable, blocked, or missing
ring core cases while propagating resource and unexpected errors. Keep ring core capabilities
separate from per-kind accept/connect/send/recv/sendmsg/recvmsg capabilities, select direct or readiness mode
before acceptance, and never switch backends live, replay work, or stage an SQE for an
unsupported kind. Never assume a kernel version. Keep SQ/CQ batches bounded and fairly drained,
apply backpressure, keep storage stable until the terminal target CQE, keep cancellation CQEs
distinct, and never invoke callbacks directly from CQE handling. Keep registered files/buffers
and multishot accept/recv opt-in and capability-gated. Share observer, operation, and stream
token namespace bits with isolated generations and a stream wait flag. Accepted POSIX sockets
set nonblocking, CLOEXEC, and `SO_NOSIGPIPE` where available; sends suppress SIGPIPE with
`MSG_NOSIGNAL` where available and setup failures keep raw errno. kqueue supplies filters and
`EVFILT_USER` wake; IOCP supplies overlapped completion, `PostQueuedCompletionStatus` wake,
`CancelIoEx` matching record, and distinct HANDLE/SOCKET wrappers. Windows TCP validates
accept state/address length and probes AcceptEx/ConnectEx before binding so pre-bind rejections
leave wrappers unbound and rebindable; post-bind OS submission failure retains association
after slot rollback, and Windows has no readiness stream fallback (`NotSupported`). UDP keeps
request-owned msghdr/iovec or WSABUF/source endpoint storage until the terminal completion,
validates native endpoint family and length, reports truncation through input MSG_TRUNC on
Linux, output truncation flags elsewhere, or WSAEMSGSIZE on Windows, probes
Linux SENDMSG/RECVMSG independently, and uses one-shot readiness fallback without replay.
Pipe, Unix-socket, and TTY descriptors use one-shot readiness through epoll, kqueue, or
io_uring poll with EAGAIN rearm and no direct pipe SQE or replay; pipe writes suppress
SIGPIPE without process-global changes; Windows adopts only overlapped named pipes and
rejects synchronous or anonymous handles; terminal/console capability and control helpers
return `NotSupported` where a platform control or async console stream is unavailable.
`contract.validate_full_backend` checks the shared registration, ops, and cancellation surface
at comptime. Unavailable features return `NotSupported`.

## Workflow

Read the failing behavior, its planned test, and the relevant platform contract in CODEBASE.md
and COUNTERPARTS.md. Make the smallest complete change in owned paths; tests stay with the
testing agent. Run the verified Zig commands from CONTRIBUTING.md.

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
