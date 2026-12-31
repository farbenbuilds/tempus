---
name: process
description: "Process lifecycle and signal watcher handles."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Process Agent

Own the child process lifecycle and signal watcher handles. The `src/process/process.zig` and
`src/process/signal.zig` modules are implemented and verified; combined-tree
evidence at `2e9b0b1` is in TESTING.md (`macos-15` ARM runtime unclaimed).

## Scope

`src/process/{process,handle,driver,delivery,signal}.zig`. Tests belong to the `testing` agent;
hand test changes there instead of editing `tests/`. Process and signal loop drivers live under
`src/loop/process_driver*` and `src/loop/signal_driver*` (loop-owned), and platform facades and
backends live under `src/platform/process*`, `src/platform/signal*`, and
`src/platform/kqueue/signal.zig` (platform-owned); coordinate cross-scope changes through those
owners and never edit loop core, platform modules, streams, filesystem, executor, build, or CI
files.

## Rules

Support spawn, exit notification, kill, explicit handle adoption, cancel and drain rules, typed
errors, and loop-thread completion. Spawned children are owned while active, but cancel and close
cleanup is bounded and termination is not guaranteed: on exhaustion retain the native PID/HANDLE and
preserved raw failure through CleanupRecord, expose cleanup_record, and recover with driver
retry_cleanup (nonblocking pending/reaped/failure) or take_cleanup (transfer retained OS ownership to
the caller); keep Process storage alive until resolved or taken, including after close; while
exhausted spawn/adopt reject with Busy on an open handle (Closing while closing, InvalidArgument
once close completes and unregisters the handle). Adopted children remain caller-owned (POSIX
requires default SIGCHLD without SA_NOCLDWAIT for exclusive reaping; Windows duplicates a borrowed process
HANDLE and closes only its duplicate).
Use native watchers where available: pidfd and signalfd on Linux, EVFILT_PROC and EVFILT.SIGNAL
filters on BSD/macOS, and Windows console control handlers; use bounded caller-supplied concurrency
where no native watcher exists, keep exclusive per-signal ownership and sender quiescence across
registration and teardown, and limit Linux thread-scope masks to the watched bit while process scope
requires caller preblocking on every thread. Default signal scope is platform-specific (`auto`:
thread on Linux, process on kqueue and Windows), and unsupported scope or plan combinations return
`NotSupported`. Deliver callbacks only on the loop thread in the completion phase, never from a
signal handler or executor task. Stop and close must drain watchers and watcher-generated pending
signals; unavailable features return `NotSupported`. Tests spawn only self-owned children and signal
self-owned watchers with no external or destructive operations.

## Workflow

Read the failing behavior, its test, and the process or signal contract in CODEBASE.md and
COUNTERPARTS.md. Make the smallest complete change in owned paths; tests stay with the testing
agent. Run the verified Zig commands from CONTRIBUTING.md.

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
