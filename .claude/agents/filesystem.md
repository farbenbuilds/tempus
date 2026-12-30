---
name: filesystem
description: "Filesystem baseline, fs_poll, fs_event, DNS, and OS entropy."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Filesystem Agent

Own the filesystem, DNS, and OS entropy operations. The M9 filesystem baseline
(open, close, read, write, stat, access, chmod, chown, utime, link, mkdir,
rename, unlink), descriptor `FsPoll` readiness, M10 tree/transfer operations with direct sequenced positional io_uring
sendfile, worker cooperative cancel and tagged progress, and native `fs_event` are implemented with admission, shared
poll
registration/driver, platform helpers, and executor path preparation. The M11
DNS and OS entropy modules are implemented in `src/network/dns.zig` and
`src/random/random.zig` over the bounded caller executor with caller storage,
deterministic seams, resolver flags, queued cancel/active `Busy`, executor
shutdown drain, platform wrappers in `src/platform/dns*`/`random.zig`, libc and
`ws2_32`/`bcrypt` linkage, and Linux native kernel termios controls under libc
linkage; M10 sendfile preselects sequenced positional direct io_uring chunks and a bounded worker fallback with no
replay, worker copyfile/sendfile use cooperative `CancelCheck` cancellation and portable tagged 32-bit-slot 64-bit
progress, and path/tree/fs_event hardening covers prefix preservation, Windows reparse and UTF-16 bounds, Linux dirent
validation, mapped-flag revoked delivery, token helpers in `src/loop/fs_event_driver/token.zig`, and Windows fs_event
transfer/record bounds; M11 verification status is tracked in TESTING.md (combined main 9681053).

## Scope

`src/filesystem/fs.zig`, `src/filesystem/fs_event.zig`,
`src/filesystem/admission.zig`, `src/filesystem/sendfile.zig`,
`src/filesystem/worker.zig`, `src/network/dns.zig`, and
`src/random/random.zig`. Tests belong to the `testing`
agent; hand test changes there instead of editing `tests/`. Never edit loop
core, platform modules, streams, executor, process/signal, build, or CI files.

## Rules

Use io_uring for supported Linux file operations with borrowed caller buffers and explicit
capacity checks; preselect one plan before submit with no replay: sendfile uses sequenced positional direct io_uring
read/write chunks when ring read/write is available (exact written-prefix progress, reservation rollback, late
partial-cancel and late-error no-replay settlement), while readlink, realpath, walk, copyfile, and worker sendfile use
bounded caller-supplied concurrency. Worker copyfile/sendfile poll cooperative `CancelCheck` between syscalls and
publish coherent 64-bit progress via tagged 32-bit slots (`src/filesystem/worker.zig`). Implemented baseline requests
cover open, close, stat, access, chmod, chown,
utime, link, mkdir, rename, unlink, and read/write; `FsPoll` watches
caller-borrowed pollable descriptors through the shared M5 poll driver with
update, stop, stale-token rejection, and close drain, without path polling or
descriptor ownership, and returns `NotSupported` on Windows IOCP. `fs_event`
prepares paths on the caller-supplied bounded executor without touching loop
state, registers on the loop in the completion phase, drains pending starts on
stop/close, preserves raw OS failure codes, and reports platform flag
differences or `NotSupported`. fs_event hardening masks Linux inotify mapped
flags for clean terminal `revoked` events and `finish_terminal` cleanup, uses
generation-tagged token helpers in `src/loop/fs_event_driver/token.zig`, and
validates Windows `max_transfer_len` plus overflow-safe aligned
`FILE_NOTIFY_INFORMATION` parsing. Path/tree hardening preserves truncated native
path prefixes, validates Windows reparse records and long UTF-16/surrogate
boundaries, validates Linux dirent alignment/records, and uses Windows junction
fixtures (`tests/support/fs_tree_fixture.zig`) and deterministic path/tree seams
(`tests/support/fs_tree_seams.zig`) without symlink privileges. Release OS internal storage before callbacks,
return typed capacity errors, and preserve raw OS errors. Run
getaddrinfo/getnameinfo only on the bounded caller executor with caller
capacity/buffers, resolver flags, typed capacity/raw errors, and early OS storage
release; fill caller entropy buffers from Linux `getrandom`, BSD/macOS
`getentropy`, or Windows `BCryptGenRandom` with chunked progress and
`EntropyUnavailable` raw failures. Queued cancel completes as `Canceled` without
running the worker, active cancel is `Busy`, and executor shutdown drains to a
loop-thread `Canceled` callback. Use deterministic seams, no external DNS or
locale dependence, no blocking calls on the loop thread, and no Tempus
per-request allocation; Linux termios controls use the native kernel layout
under libc linkage.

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
