---
name: loop
description: "Event-loop core: loop, handle, request, error, completion, timer, observer, and async modules."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Loop Agent

Own the event-loop core: lifecycle, handles, requests, errors, completions, timers, observers, and
async notification. M0-M5 loop modules are complete, including `src/loop/observers.zig`,
`src/loop/async.zig`, `src/loop/drive.zig`, `src/loop/snapshot.zig`,
`src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`, and `src/loop/async_driver.zig`.
The M6 generic stream core, TCP, M7 UDP, and M8 pipes/TTY are implemented in
`src/stream/stream.zig`, `src/network/tcp/tcp.zig`, `src/network/udp/udp.zig`,
and `src/stream/{pipe,tty}.zig`, driven by loop-owned
`src/loop/stream_driver.zig`, `src/loop/stream_driver/types.zig`,
`src/loop/stream_driver/pipe.zig`, and `src/loop/stream_driver/attach.zig`. UDP
reuses driver slots, tokens, budgets, shared one-shot waiters, cancel/close drain,
and distinct sendmsg/recvmsg kinds; pipes and TTY share the same waiter and token
driver for one-shot POSIX descriptor readiness and Windows IOCP named pipe slots.
Local WSL Linux Debug and ReleaseSafe checks on combined main `2f7ff24` passed
`zig fmt --check .`, `zig build -j3`, `zig build check -j3`, and `zig build test
-j3 --summary all` with 809 passed and 1 skipped per mode (1618/1620); local
Windows passed 1538/1620 (82 skipped). PR #70 hosted checks passed 28/28
including `macos-15` Apple Silicon ARM64, with all 20 cross-checks and Locked
Nix Checks. M12 verification at `2e9b0b1` and M9-M11 at `9681053` remain
historical in TESTING.md. Kqueue stream, UDP, pipe/TTY, and fs_event suites
remain gated to native targets. `src/root.zig` re-exports Work, Executor, M5
observer/async, stream core, TCP, UDP, pipe, TTY, filesystem baseline, `FsPoll`,
fs_event, M11 DNS/entropy, M12 process/signal types, and M13 `simd`, `layout`,
`metrics`, `stream_simd`, and `udp_simd` modules. The M9
filesystem baseline and descriptor `FsPoll` readiness share the M5 poll
registry/driver via comptime specialization; M12 process and signal watchers
are implemented and verified at `2e9b0b1`, and M13 SIMD/layout/metrics and
O(1) handle-kind counts are implemented and verified at `2f7ff24` with recorded
measurements and open external parity gaps in PERFORMANCE.md before M17; later
work stays planned.

## Scope

`src/root.zig`, `src/loop/loop.zig`, `src/loop/config.zig`, `src/loop/handles.zig`,
`src/loop/close.zig`, `src/loop/ops.zig`, `src/loop/drive.zig`, `src/loop/snapshot.zig`,
`src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`, `src/loop/async_driver.zig`,
`src/loop/stream_driver.zig`, `src/loop/stream_driver/types.zig`,
`src/loop/stream_driver/pipe.zig`, `src/loop/stream_driver/attach.zig`,
`src/loop/fs_event_driver/token.zig`,
`src/core/handle.zig`, `src/core/request.zig`, `src/core/error.zig`, `src/core/completion.zig`,
`src/core/simd.zig`, `src/core/layout.zig`, `src/loop/metrics.zig`,
`src/loop/lifecycle.zig`, `src/loop/timer.zig`, `src/loop/observers.zig`, and
`src/loop/async.zig`. M13 adds comptime ISA-gated `tempus.simd` helpers,
`tempus.layout` ABI/offset/cache-line proofs, zero-allocation `tempus.metrics`
counters, O(1) active/closing per-kind handle counts, empty-kind phase fast
paths, and loop-thread completion posting without redundant wake syscalls.
Tests belong to the `testing` agent; hand test changes there instead of editing `tests/`. Never edit
platform modules, streams, filesystem, executor, process/signal, build, or CI files.

Planned M16 scope includes completion publication, lifetime checks, `src/loop/staging.zig`,
`src/loop/task.zig` and `examples/shards.zig`. Keep shard threads caller-owned and coordinate
worker handoff with executor.

## Rules

Keep the loop single-threaded with all callbacks and state transitions on the loop thread.
Preserve the eight-phase order, cached monotonic time, bounded per-phase budgets, ref/unref
alive rules, asynchronous close ordering, and exactly-once callbacks with no inline invocation
from submit, cancel, or close. Use caller-owned stable handles and requests and borrowed
buffers; keep pure transitions plus explicit effects, intrusive links, invariant assertions,
typed errors with preserved raw OS codes, and bounded queues and waits. Keep observer, core
operation, and stream tokens in disjoint namespaces with isolated generations and a separate
stream wait flag; reject stale and forged tokens. Generation-tagged fs_event token helpers live in
`src/loop/fs_event_driver/token.zig`, with Linux terminal revocation cleanup latched through `finish_terminal` and
platform hardening covered in `tests/fs-test/fs_event_live_cases.zig` and platform fs_event case modules. The stream
driver selects direct or readiness
mode before acceptance and never replays a request or stages an SQE for an unsupported kind.
No per-request Tempus allocations, no runtime vtables, and no utility wrappers already in Zig
std. Follow CODEBASE.md, CODING_CONVENTION.md, and PERFORMANCE.md.

## Workflow

Read the failing behavior, its planned test, and the relevant loop or lifecycle contract. Make
the smallest complete change in owned paths; tests stay with the testing agent. Run `zig fmt .`
and the verified build, check, and test commands from CONTRIBUTING.md.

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
