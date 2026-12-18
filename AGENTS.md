# Repository Guidelines

## Project

tempus is a planned fast, lightweight, cross-platform asynchronous I/O library
written in Zig 0.17.1. The tree is setup-only today: documentation, Nix
development shells pinned to Zig 0.17.1, and `.pre-commit-config.yaml`. There is
no Zig source, build graph, test suite, CI workflow, or runtime yet. Do not
claim implemented behavior, platform support, or commands that do not exist.

Read the linked documents before acting:

- [CODEBASE.md](CODEBASE.md) - architecture, module boundaries, platform plan.
- [COUNTERPARTS.md](COUNTERPARTS.md) - pinned libuv, libxev, and zio counterparts.
- [CODING_CONVENTION.md](CODING_CONVENTION.md) - Zig style, safety, API rules.
- [TESTING.md](TESTING.md) - test contract, layout, and red-green loop.
- [PERFORMANCE.md](PERFORMANCE.md) - performance design and measurement rules.
- [CONTRIBUTING.md](CONTRIBUTING.md) - setup, checks, PR process, dependencies.
- [TODO.md](TODO.md) - current work tracking.

When this guide and a linked document disagree, report the conflict instead of
silently choosing one.

## Non-Negotiable Design

- Use only Zig 0.17.1 standard library and native OS interfaces. No third-party
  libraries, vendored reference code, or C ABI in the library, tests, or
  examples.
- The loop is single-threaded. All user callbacks and handle or request state
  transitions run on the loop thread. No callback runs inline from submit,
  cancel, or close.
- Handles and requests are caller-owned with stable addresses. Buffers stay
  borrowed until the completion callback, including after cancellation. Close
  is asynchronous and ordered after pending work settles. Every accepted request
  calls back exactly once.
- Prefer a caller-supplied `std.Io` executor, typically `std.Io.Threaded`; never
  create a second pool. Never rely on `std.Io.async` to offload blocking loop
  work. Required concurrency uses bounded `std.Io.concurrent` and treats
  `error.ConcurrencyUnavailable` as backpressure before acceptance.
- Use data-oriented hot/cold layout with measurement before layout changes.
  Keep a functional core: pure transitions from current state to next state plus
  explicit effects.
- Use SIMD only for measured hotspots, behind a portable scalar oracle and
  comptime ISA checks with a scalar fallback. Differential tests come before
  benchmarks; no architecture-specific assembly in the baseline.
- libuv is an API semantics reference only. Do not copy, vendor, or link it or
  reproduce its C ABI. libxev and zio are design references only.
- Tests FIRST: for every implementation, feature, bug fix, or optimization,
  write a deterministic failing test for the intended reason, make the minimal
  change, then refactor and rerun in Debug and ReleaseSafe.
- Use typed errors with the raw OS code preserved separately. Bound all queues
  and waits. Use compile-time platform dispatch, not runtime vtables.

## Repository Rules

- Do not use emojis in code, documentation, comments, branches, commits, or
  reviews.
- Keep lines at 120 characters or fewer. Keep every file at 500 lines or fewer,
  except verbatim imported upstream skills under `.agents/skills/`, which must
  stay byte-for-byte identical.
- Apply Linux kernel style and TigerBeetle safety rules from
  CODING_CONVENTION.md.
- Project rules override imported skill examples.
- Coordinate concurrent edits through Orca and keep one writer per file at a
  time.
- Report changed files and the commands actually run. Never claim an unrun check
  passed.
- Work under the user's authorization: a user request authorizes the commits,
  pushes, tags, pull request operations, or remote mutations it requires. Do
  not perform unrelated remote mutations, and ask only when the request leaves
  the intended action ambiguous.
- Do not configure or launch automatic agents, subagents, auto-delegation, or
  external uploads. Work stays local to the repository and current session.
  Multi-agent orchestration is allowed only when the user explicitly requests it
  from Orca.
- Security reports follow [SECURITY.md](SECURITY.md). Report vulnerabilities
  privately as described there and do not publish exploit details.
- Context7 may fetch public library documentation by name and topic. Never send
  repository source, secrets, or private data to an external service.
- Graphify runs locally only and never dispatches subagents or uploads the
  corpus.

## Native Project Guidance

`.agents/skills/` is the single canonical skill tree. Do not duplicate skills
into client directories. All four clients receive the same instructions through
their native surfaces, with root `AGENTS.md` canonical and never shadowed.

- OpenCode: root `AGENTS.md` via `.opencode/opencode.json`; `.opencode/skills`
  symlinks to the canonical tree. No JS plugins.
- Codex: root `AGENTS.md`; `.codex/skills` symlinks to the canonical tree. No
  hooks and no project multi-agent config.
- Claude Code: root `CLAUDE.md` imports `AGENTS.md`; `.claude/CLAUDE.md`
  registers the graphify skill; `.claude/skills` symlinks to the canonical tree.
  No settings hooks.
- Antigravity: `.agents/rules/project.md` always-on rule,
  `.agents/rules/graphify.md`, `.agents/workflows/graphify.md`, and the canonical
  `.agents/skills/` tree.

No executable hooks. Skills are plain local files; do not add automatic agent
definitions. Load the relevant `SKILL.md` from `.agents/skills/` before domain
work. If a skill is unavailable, follow the repository documents and say so.
Agent guidance and client configuration live in `AGENTS.md`, `CLAUDE.md`,
`.agents/rules/`, `.agents/workflows/`, `.opencode/`, `.claude/`, and `.codex/`;
changes there follow the same scope and coordination rules as other paths.

## Orca, command-code, and Role Roster

- Orca: orchestrates the shared tree and agent panes when the user requests it.
  Routes scoped work through the roles below, coordinates one writer per file,
  and surfaces approvals to the user. Does not launch automatic agents.
- command-code: coding CLI agent running in a pane. Reads this guide and linked
  documents, performs the requested work directly under the user's
  authorization, and reports changed files plus commands actually run. Does not
  spawn subagents or upload repository data.
- architect: read-only planning. Reads the request, inspects the tree and
  references, states assumptions, names affected paths and owners, defines
  acceptance criteria and risks, and lists verification commands. Does not edit
  files or invent ownership.
- developer: implements only the approved slice in the assigned paths, follows
  project rules and relevant skills, makes the smallest complete change, and
  reports changed files, coverage, commands actually run, and unresolved risks.
  Coordinates cross-scope changes through Orca.
- reviewer: read-only quality gate. Reads the full diff and relevant source,
  checks scope, correctness, architecture, style, security, tests,
  documentation, formatting, and evidence, then reports severity-ranked findings
  with `file:line`.
- integrator: runs after review. Routes findings to owners, re-reviews changed
  areas, verifies the final combined diff and scope, checks native guidance and
  skill parity, confirms required checks, and prepares the concise delivery
  summary. Does not override project gates or discard findings silently.

Use architect -> developer -> reviewer -> integrator for multi-part work. Small
documentation-only changes may combine architect and developer work but still
need integrator verification. Keep one scoped concern per change and never let
two agents edit the same file concurrently.

## Graphify and Context7

- Install graphify locally with `uv tool install graphifyy` if it is missing.
  Keep it local; never use LLM-backed extraction, subagents, Graphify Cloud, or
  remote graph pushes in this repository.
- When `graphify-out/graph.json` exists, use `graphify query "<question>"` as a
  first pass for project or architecture questions. Use
  `graphify path "<A>" "<B>"` for relationships,
  `graphify explain "<concept>"` for focused concepts, and
  `graphify section "<heading>"` for Markdown sections. Direct grep and file
  reads remain available when the graph is missing, stale, or lacks the detail
  needed.
- If `graphify-out/wiki/index.md` exists, use it for broad navigation instead
  of raw source browsing. Read `graphify-out/GRAPH_REPORT.md` only for broad
  architecture review or when query, path, explain, and section are not enough.
- After modifying code or documentation, run `graphify update .` to refresh the
  local AST-only graph. This handles the docs-only Markdown quick-scan and needs
  no LLM, API key, subagents, or upload.
- Dirty `graphify-out/` files are expected after incremental updates and are not
  a reason to skip graphify. Skip only for stale or incorrect graph output or
  when the user says not to use it. `graphify-out/` is generated, gitignored,
  and never edited or committed by hand.
- Use the `context7` skill for current public library or framework API
  documentation. Never send repository source, secrets, or private data.

## Build, Test, and Verification

Use the pinned Nix shell for project tools; do not install tools globally.

```sh
nix develop
direnv allow
zig version
```

The setup-only tree has no build graph, so no Zig build or test command exists
yet. Do not document or rely on unverified build commands. Current checks for
documentation and agent tooling changes:

```sh
git diff --check
pre-commit run --all-files
git status --short
```

Review relative links, balanced code fences, the 120-column and 500-line limits
(except verbatim upstream skills), no emoji, clean scope, and no generated
output or secrets. The planned Zig gate (`zig fmt --check .`,
`zig build check`, `zig build test`) applies only after the build graph lands.
For agent and skill changes, verify JSON syntax, symlink and skill parity,
absence of hooks/plugins, and the local graphify update and query path.

## Commit and Pull Request Guidelines

History follows conventional commits:
`<type>(<scope>): <imperative subject>`. Keep subjects lowercase and omit the
trailing period. Common types include `feat`, `fix`, `perf`, `build`, `ci`,
`docs`, `style`, `refactor`, and `test`.

Pull requests must explain what changed and why, identify the change type, link
issues with `Closes #123` when applicable, list verification commands and their
results, confirm formatting and checks, and keep one scoped concern per pull
request. Assign the pull request to yourself, or to the responsible maintainer
when a role hands off work. Apply accurate labels for the change type and
affected area; leave unrelated labels off. Prefer squash merge so `main` keeps
one conventional commit per change. Before deleting anything, compare the pull
request head SHA to the local and remote topic branch tips, then independently
verify the GitHub squash merge commit SHA (not the original head) is on `main`
(for example with `git merge-base --is-ancestor <merge-sha> main`). Delete only
the merged topic branch locally with `git branch -d <branch>` and on origin with
`git push origin --delete <branch>`. Do not delete an unmerged branch. Remote
operations follow the user's authorization in the request.
