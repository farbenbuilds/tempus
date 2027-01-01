# Codex Agent Team

Codex custom agents in `.codex/agents/` mirror the specialists in
`.opencode/agents/`, `.claude/agents/`, and `.agents/agents/` and add the four
workflow roles. Root project instructions remain in `AGENTS.md`; the ownership
map remains in `AGENT_DIRECTORY.md`. tempus' M0-M13 implementation and verification status lives in `TESTING.md`,
measured results and open parity gaps in `PERFORMANCE.md`, and gates in
`TODO.md`; the M14 hardening tree is merged (PR #72/#73/#74/#75/#76/#77 plus
Python release/benchmark scripts, unittest tests, and package
validation); PR #76 passed all 31 hosted checks. Historical `/bench` runs are
recorded in TESTING.md; refactored `/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
`comment` with 12 backend and 6 parity artifact records and zero failures
(workflow evidence only, not a parity pass). `0.1.0` is unreleased. The
Global Parity Gate remains open before M17; the M14 native Linux diagnostic
rerun recorded separate whole-process `strace` counts and failed at least one
threshold on every Tempus-versus-reference row on that host without replacing
the M13 record. M15 is policy-gated; M16, examples, and M17 migration remain
planned or future. CI workflows cover hosted Linux, macOS, Windows, a FreeBSD
x86_64 VM, locked Nix checks, Python release tests, a lint pre-commit job, and
21 compile-only cross targets including `arm-linux-musleabihf`; treat role scopes as ownership from
`CODEBASE.md`, mark unimplemented or policy-gated work as planned, and never
claim unverified CI, `/bench`, performance parity, release results, or
unimplemented behavior.

M16 plans completion and executor experiments, lifetime checks, optional loop adapters and a
caller-managed sharding example. M17 tracks libxev replacement in farbenbuilds/uWebZockets.
See `TODO.md` for gates and `AGENT_DIRECTORY.md` for ownership.

## Procedure

1. `architect` reads the request, relevant instructions, and specialist
   ownership boundaries. It returns assumptions, a scoped plan, dependencies,
   and acceptance criteria. It does not edit files.
2. `developer` implements the assigned slice. For subsystem work, the root agent
   selects the matching specialist as the developer or asks it for focused
   guidance. Independent slices may run in parallel only when they do not edit
   the same files.
3. `reviewer` receives the final diff and verification evidence after
   implementation. It is read-only and reports actionable findings with file and
   line references. Findings return to the developer; changed work gets another
   review.
4. `integrator` takes the architect plan, developer report, and reviewer
   findings; checks ownership boundaries, scope, required commands, and the
   final diff; then prepares the delivery summary. Integration does not override
   project gates or silently discard findings. Every opened or updated pull
   request is assigned to its owner and carries at least one existing repository
   label; an unassigned or unlabeled pull request is not ready for review.

The root agent owns orchestration and the final response. No phase is complete
until its output is returned. Apply relevant skills from `.agents/skills/` and
the project rules in `AGENTS.md`, `AGENT_DIRECTORY.md`,
`CODING_CONVENTION.md`, and `CONTRIBUTING.md`. Report commands and their actual
outcomes; never claim checks that were not run. Do not commit, push, tag, or open
a pull request unless the user explicitly asks.

## Graphify

When `graphify-out/graph.json` exists, each phase starts codebase questions with
`graphify query "<question>"` before broad grep or source reads. Use
`graphify path` and `graphify explain` for relationships and concepts, and
`graphify affected` and `graphify god-nodes` for impact and hubs. The architect
passes this rule into every worker prompt. The developer runs `graphify update .`
after code or documentation changes. The reviewer confirms graph use and
freshness before reporting ready for integration. If the graph is missing or
stale, say so and fall back to source reads. Graphify runs locally only; never
dispatch graphify extraction subagents or upload the corpus.

Architecture work may use `codebase-design`, `improve-codebase-architecture`,
`domain-modeling`, and `grilling`; the architect owns the vocabulary and the
plan. Reviewers may add `thermo-nuclear-code-quality-review` as a second lens on
structural diffs. Whole-codebase refactor requests may use `untangle-codebase`;
its decision log stays outside the repository and every behavior-preserving
slice runs the project gates. Project overrides in `AGENTS.md` win over
vendored defaults, including the no-emoji rule and the scratch-only architecture
report.

## Current Checks

Code changes use the verified Zig commands in
`CONTRIBUTING.md`. Documentation and agent changes use `git diff --check`,
`pre-commit run --all-files`, and `git status --short`.
