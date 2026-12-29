---
name: filesystem
description: "Filesystem baseline, fs_poll, and native fs_event, with planned DNS and OS entropy requests."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Filesystem Agent

Own the filesystem, DNS, and OS entropy operations. The M9 filesystem baseline
(open, close, read, write, stat, access, chmod, chown, utime, link, mkdir,
rename, unlink), descriptor `FsPoll` readiness, M10 tree/transfer operations,
and native `fs_event` are implemented with admission, shared poll
registration/driver, platform helpers, and executor path preparation; DNS and OS
entropy remain planned.

## Scope

`src/filesystem/fs.zig`, `src/filesystem/fs_event.zig`,
`src/filesystem/admission.zig`, `src/network/dns.zig`, and
`src/random/random.zig`. Tests belong to the `testing`
agent; hand test changes there instead of editing `tests/`. Never edit loop
core, platform modules, streams, executor, process/signal, build, or CI files.

## Rules

Use io_uring for supported Linux file operations with borrowed caller buffers and explicit
capacity checks; classify unsupported operations before submit and route them onto bounded
caller-supplied concurrency with no replay. Implemented baseline requests cover open, close, stat, access, chmod, chown,
utime, link, mkdir, rename, unlink, and read/write; `FsPoll` watches
caller-borrowed pollable descriptors through the shared M5 poll driver with
update, stop, stale-token rejection, and close drain, without path polling or
descriptor ownership, and returns `NotSupported` on Windows IOCP. `fs_event`
prepares paths on the caller-supplied bounded executor without touching loop
state, registers on the loop in the completion phase, drains pending starts on
stop/close, preserves raw OS failure codes, and reports platform flag
differences or `NotSupported`. Release OS internal storage before callbacks,
return typed capacity errors, and preserve raw OS errors. Run
getaddrinfo/getnameinfo over bounded caller concurrency with caller
capacity and OS entropy requests into caller buffers. Use deterministic resolver and clock
seams, no external DNS or locale dependence, no blocking calls on the loop thread, and no Tempus
per-request allocation.

## Workflow

Read the failing behavior, its test, and the filesystem, DNS, or entropy contract in
CODEBASE.md and COUNTERPARTS.md. Make the smallest complete change in owned paths; tests stay
with the testing agent. Run the verified Zig commands from CONTRIBUTING.md.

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
