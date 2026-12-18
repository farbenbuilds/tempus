---
trigger: always_on
description: Follow tempus repository guidance in AGENTS.md.
---

## tempus project guidance

- Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `CODING_CONVENTION.md`,
  `TESTING.md`, `PERFORMANCE.md`, and `CONTRIBUTING.md` before acting.
- Use only Zig 0.17.1 std and native OS interfaces; no third-party libraries.
  The tree is setup-only with no runtime yet.
- Tests FIRST; caller-supplied `std.Io.Threaded`; data-oriented design;
  functional core; measured SIMD with scalar fallback; libuv API semantics
  reference only.
- Coordinate concurrent edits through Orca and keep one writer per file at a
  time. Project rules override imported skill examples.
- No emojis. Lines at 120 characters or fewer; files at 500 lines or fewer,
  except verbatim upstream skills under `.agents/skills/`.
- Do not configure or launch automatic agents, subagents, or external uploads.
  Use the canonical `.agents/skills/` tree and local graphify only.
- Report changed files and commands actually run. Work under the user's
  authorization, including commits, pushes, tags, pull request operations, and
  related remote mutations the request requires.
- Use the architect -> developer -> reviewer -> integrator sequence through Orca
  for multi-part work and coordinate one writer per file.
