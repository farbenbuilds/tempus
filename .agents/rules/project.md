---
trigger: always_on
description: Follow tempus repository guidance in AGENTS.md.
---

## tempus project guidance

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

- Read `AGENTS.md`, `CODEBASE.md`, `COUNTERPARTS.md`, `AGENT_DIRECTORY.md`,
  `CODING_CONVENTION.md`, `TESTING.md`, `PERFORMANCE.md`, and `CONTRIBUTING.md`
  before acting.
- Use only Zig 0.17.1 std and native OS interfaces; no third-party libraries,
  C ABI, or runtime vtables. M0-M13 are implemented and verified,
  and the M14 hardening tree is merged (PR #72/#73/#74/#75/#76/#77); PR #76
  passed all 31 hosted checks; current status, paths, and contracts
  live in `CODEBASE.md`, `TESTING.md`, `PERFORMANCE.md`, and `TODO.md`.
  Verification evidence, merged PR and `/bench` results, and historical records
  live in `TESTING.md`; `0.1.0` is unreleased. The Global Parity Gate stays open
  before M17: historical M13 gaps remain, and the M14 diagnostic native Linux
  rerun recorded separate whole-process `strace` counts while failing at least
  one threshold on every Tempus-versus-reference row on that host. M15 is
  policy-gated; M16 and examples remain planned or future.
- Keep all callbacks on the loop thread in the completion phase, never inline;
  use caller-owned stable handles/requests and borrowed buffers through
  cancellation; close asynchronously after pending work settles; bound queues and
  waits; use a caller-supplied `std.Io` executor with pre-acceptance
  `ConcurrencyUnavailable` backpressure and no second pool; preserve typed errors
  plus raw OS codes; select backends at comptime with one preset plan per request
  and no replay; gate SIMD behind a scalar oracle and measured hotspots; keep
  kqueue runtime suites on native kqueue targets and protocol limits as documented
  in `CODEBASE.md`; run `graphify update .` after edits and never claim
  unobserved CI, `/bench`, parity, platform, or release results.
- Tests FIRST; caller-supplied `std.Io.Threaded`; data-oriented design;
  functional core; measured SIMD with scalar fallback; libuv, libxev, zio, and
  c-ares/c-ares (DNS) are design/API references only; never copy, vendor, or link.
- Use the architect -> developer -> reviewer -> integrator sequence in
  `AGENT_DIRECTORY.md` when the user requests coordinated work, and keep one
  writer per file. Client agent definitions live in `.agents/agents/`,
  `.claude/agents/`, `.codex/agents/`, and `.opencode/agents/`.
- Project rules override imported skill examples.
- Keep lines within 120 columns and omit emojis. Documentation has no line-count limit.
  Other text files retain the 600-line cap. See AGENTS.md for extensions and imported skills.
- No executable hooks or JS plugins. Do not launch automatic agents, subagents,
  or external uploads outside the user's explicit request. Use the canonical
  `.agents/skills/` tree and local graphify only.
- Report changed files and commands actually run. Work under the user's
  authorization, including commits, pushes, tags, pull request operations, and
  related remote mutations the request requires.
