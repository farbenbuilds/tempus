---
name: platform
description: "Shared POSIX, Linux io_uring/epoll, kqueue, and Windows IOCP backends."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Platform Agent

Own the platform backend layer behind the shared compile-time contract. Platform
backends exist: `src/platform/platform.zig`, `src/platform/contract.zig`,
`src/platform/posix.zig`, `src/platform/epoll.zig`, `src/platform/io_uring.zig`,
`src/platform/io_uring/sys.zig`, `src/platform/io_uring/state.zig`,
`src/platform/io_uring/types.zig`, `src/platform/io_uring/optional.zig`,
`src/platform/linux.zig`, `src/platform/kqueue.zig`,
`src/platform/kqueue/types.zig`, `src/platform/windows.zig`, and
`src/platform/windows/sys.zig`; M4 adds the `LinuxExecutor`, `KqueueExecutor`, and
`WindowsExecutor` specializations, defined in `src/platform/platform.zig` and re-exported in
`src/root.zig` through the `loop` owner. M5 descriptor poll uses persistent registration
on Linux epoll and kqueue, one-shot rearm on Linux io_uring, and returns
`error.NotSupported` on Windows IOCP; kqueue and IOCP behavior have platform tests.

## Scope

`src/platform/platform.zig`, `src/platform/contract.zig`, `src/platform/posix.zig`,
`src/platform/epoll.zig`, `src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`, `src/platform/linux.zig`,
`src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, and `src/platform/windows/sys.zig`. Tests belong to the
`testing` agent;
hand test changes there instead of editing `tests/`. Never edit loop core, streams, filesystem,
executor, process/signal, build, or CI files.

## Rules

Use compile-time platform dispatch, never runtime vtables or C ABI, and preserve raw OS codes
separately from typed errors. On Linux use Zig 0.17.1 `std.os.linux.IoUring` without liburing or
third-party wrappers; probe ring setup and baseline opcodes once per loop at init, allow a typed
forced override, and auto-fall back to epoll/eventfd only for unavailable, blocked, or
unsupported baseline cases while propagating resource and unexpected errors. Never switch
backends live, replay work, or assume a kernel version. Keep SQ/CQ batches bounded and fairly
drained, apply backpressure, keep storage stable until the terminal target CQE, keep
cancellation CQEs distinct, and never invoke callbacks directly from CQE handling. Keep
registered files/buffers and multishot accept/recv opt-in and capability-gated. kqueue supplies
filters and `EVFILT_USER` wake; IOCP supplies overlapped completion,
`PostQueuedCompletionStatus` wake, `CancelIoEx` matching record, and distinct HANDLE/SOCKET
wrappers. `contract.validate_full_backend` checks the shared registration, ops, and
cancellation surface at comptime. Unavailable features return `NotSupported`.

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
