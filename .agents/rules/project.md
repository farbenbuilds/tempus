---
trigger: always_on
description: Follow tempus repository guidance in AGENTS.md.
---

## tempus project guidance

- Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `AGENT_DIRECTORY.md`,
  `CODING_CONVENTION.md`, `TESTING.md`, `PERFORMANCE.md`, and `CONTRIBUTING.md`
  before acting.
- Use only Zig 0.17.1 std and native OS interfaces; no third-party libraries.
  M0-M4 are implemented (build graph, error surface, loop core, Linux io_uring/
  epoll, kqueue, and Windows IOCP platforms, caller-supplied `std.Io` executor,
  work requests, and bounded concurrency): `src/work.zig`, `src/executor.zig`,
  `src/executor/state.zig`, `src/platform.zig`, `src/root.zig`,
  `src/platform/{contract,posix,epoll,kqueue,windows,io_uring,linux}.zig`,
  `src/platform/kqueue/types.zig`, `src/platform/windows/sys.zig`,
  `src/platform/io_uring/{sys,state,types,optional}.zig`,
  `src/loop/{config,handles,close,ops}.zig`,
  `tests/{work,executor,concurrency}-test/`, `tests/platform-test/`, and
  `tests/contract-test/`; M5+ runtime layers remain planned.
- Tests FIRST; caller-supplied `std.Io.Threaded`; data-oriented design;
  functional core; measured SIMD with scalar fallback; libuv, libxev, zio, and
  c-ares/c-ares (DNS) are design/API references only; never copy, vendor, or link.
- Use the architect -> developer -> reviewer -> integrator sequence in
  `AGENT_DIRECTORY.md` when the user requests coordinated work, and keep one
  writer per file. Client agent definitions live in `.agents/agents/`,
  `.claude/agents/`, `.codex/agents/`, and `.opencode/agents/`.
- Project rules override imported skill examples.
- No emojis. Lines at 120 characters or fewer; Tempus-authored files at 600
  lines or fewer, except verbatim upstream skills under `.agents/skills/`.
- No executable hooks or JS plugins. Do not launch automatic agents, subagents,
  or external uploads outside the user's explicit request. Use the canonical
  `.agents/skills/` tree and local graphify only.
- Report changed files and commands actually run. Work under the user's
  authorization, including commits, pushes, tags, pull request operations, and
  related remote mutations the request requires.
