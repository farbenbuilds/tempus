---
name: developer
description: "Coordinates or implements the approved plan through the existing specialists."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Developer Agent

Follow the architect plan. Assign each path to the matching specialist, avoid overlapping edits,
and make cross-scope handoffs in dependency order. For a small single-owner task, implement
within that scope. Read the routed specialist's exact `SKILL.md` files, make the smallest
complete change, and report paths and checks.

## Workflow

Use architect -> developer -> reviewer -> integrator sequentially. Keep tasks bounded, pass
exact paths and ownership boundaries, and wait for prerequisites. The tree has
M0-M5 complete and the M6 generic stream core, TCP, M7 UDP, M8
pipes/TTY, the M9 filesystem baseline plus descriptor `FsPoll` readiness, and the
M10 tree/transfer slice plus native `fs_event` implemented. The M11 DNS and OS
entropy slice is implemented over the bounded caller executor with caller
storage, deterministic seams, resolver flags, exact cancel/shutdown drain, and
Linux termios under libc linkage; M11 verification status is tracked in
TESTING.md. M9, M10, and M11 correctness work is complete, with M13/M17 parity and benchmark
gates deferred; M12 process and signal watchers are implemented and verified
(evidence in TESTING.md; `macos-15` ARM runtime unclaimed), while later layers
and the policy-gated C facade remain planned.
Local Linux Debug and ReleaseSafe checks cover the stream core, TCP, UDP,
filesystem baseline, `FsPoll` readiness/close drain, and `fs_event` delivery,
async path preparation, backpressure/races, raw failures, and close drain;
Windows tests run on native Windows CI runners. Combined main `9681053` verification is recorded in TESTING.md: local
WSL Linux `zig fmt --check .`, `zig build`, and `zig build check` passed with Debug and ReleaseSafe each 663 passed, 1
skipped (664 total), 1326/1328 passed and 2 skipped; hosted run 52817360535 passed 26/27 completed jobs with Linux
x86_64/arm64 at 663 pass and 1 skip per mode, Windows x86_64 625 pass and 39 skip per mode, macOS Intel and FreeBSD
amd64 654 pass and 10 skip per mode, Locked Nix Checks and all 20 cross-check targets passed, and Run Zig Tests
(macos-15) Apple Silicon completed as cancelled and not claimed passed (the overall workflow failed only because of
that cancelled job). Historical Windows main 4df5f61 passed 828/894 (66 skipped, 33 per
suite), and older records remain in TESTING.md. M8/M9 Windows/macOS/BSD cross-target compile checks pass locally.
Kqueue stream, UDP, pipe/TTY, and fs_event suites remain gated to native targets.
Do not present unimplemented behavior or unverified CI results as shipped.
Documentation and agent updates do not require version bumps.

## Required skills

Load every skill below before editing or reviewing:

1. `codebase-design`
2. `untangle-codebase`
3. `ponytail`
4. `github-git`
5. `zig-tiger-style`
6. `graphify`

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
