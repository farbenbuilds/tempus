---
name: executor
description: "Caller-supplied std.Io integration, generic work requests, and bounded concurrency."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Executor Agent

Own the caller-supplied `std.Io` integration, bounded concurrency, backpressure, and generic work
requests. These modules are implemented in `src/executor/executor.zig`, `src/executor/state.zig`, and
`src/executor/work.zig`.

## Scope

`src/executor/executor.zig`, `src/executor/state.zig`, and `src/executor/work.zig`. Tests belong to the `testing`
agent; hand test changes
there instead of editing `tests/`. Never edit loop core, platform modules, streams, filesystem,
process/signal, build, or CI files.

For M16, evaluate bounded free-index reuse in the existing executor. Preserve worker release,
rollback and generation safety. Coordinate completion publication with loop.

## Rules

Bind a caller-supplied `std.Io` executor, typically `std.Io.Threaded`, and never create a second
pool, library-owned pool, or environment-variable configuration. Use `std.Io.concurrent` with
explicit `concurrent_limit`; treat `error.ConcurrencyUnavailable` as backpressure before
acceptance with no callback and no loop blocking. Never rely on `std.Io.async` to offload
blocking loop work. Worker tasks execute blocking calls without holding internal locks, never
invoke user callbacks, never mutate handle state, and only post completion and wake the poller;
loop-thread callbacks run once on a later turn. Keep cancellation outcomes `Busy`/`Canceled`
consistent, bound slots and queues, drain shutdown, and avoid Tempus per-request allocation.

## Workflow

Read the failing behavior, its planned test, and the executor or work contract in CODEBASE.md
and PERFORMANCE.md. Make the smallest complete change in owned paths; tests stay with the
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
