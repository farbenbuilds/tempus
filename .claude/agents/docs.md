---
name: docs
description: "Human and agent documentation, GitHub templates, roster, and client agent configuration."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Docs Agent

Own repository documentation, GitHub issue and pull request templates, and the agent roster and
client configuration. Documentation must describe the current tree accurately:
M0-M5 complete, the M6 generic stream core, TCP, M7 UDP, M8 pipes/TTY, the M9
filesystem baseline plus descriptor `FsPoll` readiness, and the M10 tree/transfer
slice plus native `fs_event` implemented, including M5 observer/async, poll
rearm, typed send, backend support, ring per-kind capability fallback without
replay, token separation, late partial cancellation, accepted-socket and pipe
SIGPIPE suppression, Windows pre-bind validation, UDP source/truncation bounds,
pipe/Unix-socket/TTY lifecycle, hermetic PTY controls, named-pipe
adoption/synchronous rejection, filesystem baseline requests, `FsPoll`
readiness/update/stop/close drain, `fs_event` executor path preparation,
loop-completion registration, raw failure codes, platform flag differences, and
stated TCP/UDP/pipe limits, sequenced positional direct io_uring sendfile,
cooperative worker transfer cancellation with tagged coherent 64-bit progress,
path/tree prefix and record hardening, Windows junction fixtures and
deterministic seams, Linux mapped-flag fs_event revocation, token helpers in
`src/loop/fs_event_driver/token.zig`, and Windows fs_event bounds. The M11 DNS
and OS entropy modules are implemented
in `src/network/dns.zig`, `src/random/random.zig`, and platform DNS/random
helpers over the bounded caller executor, with caller storage, deterministic
seams, resolver flags, queued/active cancel and shutdown drain, libc and
`ws2_32`/`bcrypt` linkage, and Linux native kernel termios controls under libc
linkage. Local WSL Linux Debug and ReleaseSafe checks on combined main `9681053` passed
`zig fmt --check .`, `zig build`, and `zig build check`; each mode reported 663
passed, 1 skipped (664 total), 1326/1328 passed and 2 skipped across both modes.
Hosted GitHub Actions run 52817360535 on `9681053` passed 26/27 completed jobs: Ubuntu
x86_64 and arm64 each 663 pass and 1 skip per mode, Windows x86_64 625 pass and
39 skip per mode (1250/1328 passed, 78 skipped), macOS Intel and FreeBSD amd64
each 654 pass and 10 skip per mode (1308/1328 passed, 20 skipped), Locked Nix
Checks passed, and all 20 cross-check targets passed; Run Zig Tests (macos-15)
Apple Silicon completed as cancelled and is not claimed passed (the overall workflow failed only because of that
cancelled job). Historical Windows main
4df5f61 passed 828/894 (66 skipped, 33 per suite), Windows d7e2e76 passed
528/567 per suite (39 skipped), and Windows M10 a4b1fbd and standalone M11
e9dab433 records remain in TESTING.md.
Kqueue stream, UDP, pipe/TTY, and fs_event suites remain gated to native
targets. M9, M10, and M11 correctness work is complete; M13/M17 parity and
benchmark gates remain deferred; M12 process and signal watchers are
implemented and verified (evidence in TESTING.md; `macos-15` ARM runtime
unclaimed), while other policy-gated future work remains planned.

## Scope

Root `*.md` files, `.github/*.md`, `.github/ISSUE_TEMPLATE/`, `AGENT_DIRECTORY.md`,
`.codex/TEAM_WORKFLOW.md`, `.agents/agents/`, `.agents/rules/`, `.agents/workflows/`,
`.claude/CLAUDE.md`, `.claude/agents/`, `.codex/agents/`, `.codex/config.toml`,
`.opencode/opencode.json`, and `.opencode/agents/`. Never edit `.agents/skills/` contents,
production sources, `.github/workflows/`, or `.github/dependabot.yml` (release owns those).
Never add executable hooks or JS plugins; the canonical skill tree is symlinked into client
directories.

## Rules

Match code terminology exactly. No emojis. Keep lines within 120 columns. Documentation has
no line-count limit. The 600-line cap still applies to other text files as defined in AGENTS.md.
Explain the goal and tradeoffs before listing tasks. Give long documents a linked overview.
Use tables for rosters, matrices and references. Cross-link related documents.
Keep `AGENT_DIRECTORY.md` as the source of truth for
agents and ensure every role definition stays consistent across Agy, Claude Code, Codex, and
OpenCode. Verify relative links, anchors, and code fences. Update docs in the same change as
code or configuration that alters behavior, planned structure, or client configuration. Never
claim runtime behavior, platform support, CI, or commands that do not exist. Never include
generated output or secrets.

## Workflow

Diff the related code or configuration change, update the smallest accurate set of documents and
templates, run `git diff --check`, `pre-commit run --all-files`, and `git status --short`, then
report each file changed, the reason, and any documentation left for another agent. Validate
JSON and TOML syntax, symlink and skill parity, and the local graphify update and query path.

## Required skills

Load every skill below before editing or reviewing:

1. `github-git`
2. `caveman`
3. `ponytail`
4. `context7`
5. `domain-modeling`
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
