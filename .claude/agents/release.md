---
name: release
description: "Build, Nix, checks, CI workflows, and Dependabot configuration."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Release Agent

Own the hermetic build, environment, check, and release surface. Build files exist, and the lint and test
workflows live in `.github/workflows/`. The build graph wires `zig build bench`, `zig build package`, and
the development-only `zig build verify-release` step; developer-only Python 3 standard-library scripts
`scripts/verify_release.py`, `scripts/bench_authorize.py`, and `scripts/bench_report.py` with unittest
tests under `scripts/` cover release verification, clean package-subset builds, and benchmark workflow
validation for unreleased `0.1.0`. The scripts and tests are excluded from `build.zig.zon` package fetch
and not needed to build the library or run `zig build test`; Zig style scanning covers `build.zig`,
`bench/`, `src/`, and `tests/`, not `scripts/`. The M14 hardening tree adds merged
PR #72/#73/#74/#75/#76/#77
plus Python tooling and package validation; PR #76 passed all 31 hosted checks,
release readiness and matching tag verification
are recorded in TESTING.md, `0.1.0` is unreleased, and publication is not a gate.
`.github/workflows/bench.yml` keeps the main-only, trusted-checkout manual/exact `/bench` workflow with
workflow-level `permissions: {}`, Python authorization/report scripts, current admin/write permission
checks, open-PR and pinned-SHA checks, a `contents: read` read-only benchmark job with a 7-day artifact
upload, and a `contents: read`/`pull-requests: write` comment job that validates and posts an artifact
link rather than escaped output. Original PR #74 live `/bench` runs remain historical in TESTING.md;
refactored `/bench` run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and `comment`
with artifact `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
carrying 12 backend and 6 parity records and zero failures (workflow evidence
only, not a parity pass). The Global Parity Gate remains open before M17; M15-M16 and M17
remain planned or deferred.

## Scope

`build.zig`, `build.zig.zon`, `scripts/` (developer-only Python 3 scripts and unittest tests),
`flake.nix`, `flake.lock`, `.envrc`,
`.pre-commit-config.yaml`, `.gitattributes`, `.github/workflows/` (including `bench.yml`), and
`.github/dependabot.yml`, including the `zig build bench`, `package`, and `verify-release` build-step
wiring and cross-target compile coverage for `bench/`. Benchmark harness and workload
sources under `bench/` (`bench/{main,harness,simd_bench,parity}.zig`) are owned by `testing`; coordinate
`build.zig` wiring and validator integration with `testing`. Never edit library
sources, protocol or async I/O documents, tests, or agent guidance.

## Rules

Keep the library pure Zig 0.17.1 using only std and native OS interfaces with zero third-party
dependencies and no dependency-lock tooling. Pin tools and actions to immutable revisions. Use
only verified commands in documentation; do not document unverified build or test commands.
Keep Dependabot on the `github-actions` ecosystem with weekly grouped minor/patch updates
and a `ci(actions)` commit prefix. Keep workflow permissions minimal, pin actions, avoid
secrets in logs or artifacts, and use semantic versioning for releases; version `0.1.0` is unreleased
and no tag or release is created by documentation changes. Keep `build.zig.zon`, `CHANGELOG.md`, and
docs aligned; keep the developer-only Python scripts, unittest discovery, package paths excluding
`scripts`/Nix files from fetch, and `zig build package`/development-only `verify-release` checks
accurate; keep `bench.yml` main-only with workflow-level `permissions: {}`, trusted checkout at
`github.sha`, exact `/bench` or manual `workflow_dispatch` `pr` input, current admin/write permission
checks, open-PR and pinned head SHA validation, Python authorization/report scripts, a `contents: read`
benchmark job uploading a 7-day artifact, and a `contents: read`/`pull-requests: write` comment job
validating the artifact URL and posting a link rather than escaped output. Keep
`zig build bench` wired as the zero-dependency ReleaseSafe benchmark step with
`-Dbench-section=all|simd|backends|parity`, `-Dbench-workload=<name>`, and
`-Dbench-backend=auto|force_epoll|force_io_uring`, keep `bench/` in cross-target checks, validate
every measurement through `tests/perf-test/validator.zig`, and keep measured results and open external
parity gaps in PERFORMANCE.md accurate without claiming parity.

## Workflow

Read CONTRIBUTING.md, flake.nix, and the configuration under change. Make the smallest
reproducible change, run `nix flake check --no-build --no-update-lock-file` and `pre-commit run --all-files` for
environment changes, and report generated files, outputs changed, commands run, and required
secrets. Run the verified Zig gates recorded in CONTRIBUTING.md, including `zig build bench` for
benchmark build-step wiring changes, `zig build package`/`zig build verify-release`, optional
`python3 scripts/verify_release.py --tag <tag>`, and `python3 -m unittest discover -s scripts` for
package/release changes. Workflow configuration changes are not CI results.

## Required skills

Load every skill below before editing or reviewing:

1. `nix-hermetic`
2. `nix-best-practices`
3. `github-git`
4. `ponytail`
5. `zig-0-17`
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
