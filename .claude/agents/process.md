---
name: process
description: "Planned process lifecycle and signal watchers."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Process Agent

Own the planned child process lifecycle and signal watchers. No Zig source exists yet.

## Scope

`src/process.zig` and `src/signal.zig`. Tests belong to the `testing` agent; hand test changes
there instead of editing `tests/`. Never edit loop core, platform modules, streams, filesystem,
executor, build, or CI files.

## Rules

Support spawn, exit notification, kill, explicit handle adoption, cancel and drain rules, typed
errors, and loop-thread completion. Use native watchers where available: signalfd or pidfd on
Linux, kqueue filters on BSD/macOS, and Windows console equivalents; use bounded caller-supplied
concurrency where no native watcher exists. Deliver callbacks only on the loop thread in the
completion phase, never from a signal handler or executor task. Stop and close must drain
watchers; unavailable features return `NotSupported`. Tests spawn only self-owned children and
signal self-owned watchers with no external or destructive operations.

## Workflow

Read the failing behavior, its planned test, and the process or signal contract in CODEBASE.md
and COUNTERPARTS.md. Make the smallest complete change in owned paths; tests stay with the
testing agent. Run the verified Zig commands from CONTRIBUTING.md only once the build graph
exists; until then report documentation-only verification.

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
