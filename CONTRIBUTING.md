# tempus - Contributing Guide

Start with [README.md](README.md) for the design summary and status. This guide
records setup that is accurate for the current tree, the verified checks, and
the rules for ongoing implementation. For architecture see
[CODEBASE.md](CODEBASE.md); for performance see
[PERFORMANCE.md](PERFORMANCE.md); for style see
[CODING_CONVENTION.md](CODING_CONVENTION.md); for testing see
[TESTING.md](TESTING.md); for the roadmap see [TODO.md](TODO.md);
for upstream comparisons see [COUNTERPARTS.md](COUNTERPARTS.md); for the agent
roster and ownership map see [AGENT_DIRECTORY.md](AGENT_DIRECTORY.md).

## Repository Scope

tempus is a pure Zig 0.17.1 library using only the standard library and native
OS interfaces. M0-M13 are implemented and verified, and the M14 hardening tree
is merged (PR #72/#73/#74/#75/#76/#77 plus Python release/benchmark
scripts, unittest tests, and package validation); PR #76 passed all 31 hosted
checks. Merged PR #82-#89 add cache-line-isolated `WakeGate` wake gating,
Linux io_uring in-ring wake drain, kqueue/IOCP parity, the ReleaseFast
head-to-head comparison runner and charts in [bench/README.md](bench/README.md),
and `.github/workflows/bench-compare.yml`; historical live run `53169994833`
passed both compare and refresh jobs and PR #89 merged the refreshed files at
`d84a213` (workflow evidence only, not a parity pass). Merged PR #92
(`82207c0`), #93 (`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96
(`07c173b`) add the benchmark RSS capacity profile and init-memory attribution,
pinned zix TCP/UDP comparison harness, persistent Linux epoll stream
registration, Linux io_uring slot/cancel polish with optional-feature
benchmarks, and Priority 1 wake-path diagnostics and scan fast paths; each
recorded 31 checks passed and 2 skipped on its final head. Run `53260651276`
at `07c173b` passed both compare and refresh jobs and PR #97 (`a6145b9`,
`[skip ci]`) merged refreshed `bench/README.md` and charts verified with
`report.py --check` on the downloaded artifact. See
[CODEBASE.md](CODEBASE.md#source-layout) for module boundaries and paths,
[TESTING.md](TESTING.md#local-verification-evidence) for central verification
evidence including merged PR results and historical `/bench` runs, and
[PERFORMANCE.md](PERFORMANCE.md) for measured results and open parity gaps.
`0.1.0` is unreleased. The Global Parity Gate remains open before M17; M15 is
policy-gated and M16, examples, and M17 downstream migration remain planned or
future.

Implemented source groups include the loop and core modules (`src/root.zig`,
`src/core/`, `src/loop/`), caller-supplied executor (`src/executor/`), platform
backends (`src/platform/`), stream core, TCP, UDP, pipes, and TTY
(`src/stream/`, `src/network/`), filesystem, DNS, and entropy (`src/filesystem/`,
`src/network/dns.zig`, `src/random/`, platform wrappers), process/signal
(`src/process/`, loop drivers, platform wrappers), M13 SIMD/layout/metrics and
`bench/`, and M14 stress/parity/validator tests plus developer-only Python 3
standard-library scripts under `scripts/` (`verify_release.py`,
`bench_authorize.py`, `bench_report.py`) with unittest tests (`test_*.py`).
Merged PR #82-#89 add `src/platform/wake_gate.zig`,
`src/platform/kqueue/{events,wake}.zig`, `src/platform/windows/{readiness,wake}.zig`,
comparison tooling in `scripts/bench_compare/*` with pinned external harnesses
under `scripts/bench_compare/harnesses/`, unittest modules
`scripts/test_bench_compare_{release,report,workflow,zix}.py` (116 Python
tests total), `bench/README.md`, `bench/charts/*.svg`, and
`.github/workflows/bench-compare.yml`. Merged PR #77 adds bounded sparse loop
scans and pending stream/completion
liveness tracking in `src/loop/stream_driver/liveness.zig` and
`tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
with layout entries in `tests/check-test/layout_test.zig`.
Tests live under `tests/` with `tests/main.zig`, `tests/support.zig`,
deterministic fixtures under `tests/support/`, and M14 stress, contract, and
performance suites. CI workflows are configured for native build/check/test,
`verify-release`, and Python release tests on hosted Linux (x86_64 and arm64),
macOS (Intel and arm64), Windows, a FreeBSD x86_64 VM, locked Nix checks, a lint
workflow with pre-commit and Python release tests, 21
compile-only cross build/check targets including `arm-linux-musleabihf`, and
`.github/workflows/bench-compare.yml`; PR #76 passed all 31 hosted checks, PR
#83-#88 each recorded 31/31 pull-request checks green, PR #92/#93/#94/#95/#96
each recorded 31 checks passed and 2 skipped on final heads, historical
`bench-compare` run `53169994833` passed compare and refresh, and final run
`53260651276` at `07c173b` passed both jobs before PR #97 (`a6145b9`,
`[skip ci]`) merged the refreshed charts. NetBSD, OpenBSD,
and `arm-linux-musleabihf` remain
compile-only and DragonFly is
not compile-checked because its libc is unavailable in the verified toolchain.

## Local Setup

Zig 0.17.1 is required. The Nix flake provides reproducible default and, on
Linux, musl shells containing Zig 0.17.1, zls, pre-commit, ripgrep, and Python
3. Nix with flakes is required for the Nix path; direnv is optional but
recommended. `.envrc` selects `.#musl` on musl Linux and `.#default` elsewhere.
Python 3 is only needed for developer-only scripts under `scripts/` and
`zig build verify-release`; building the library and running `zig build test`
do not require Python.

```sh
git clone https://github.com/farbenbuilds/tempus.git
cd tempus
nix develop          # default shell on any supported host
nix develop .#musl   # Linux musl shell
direnv allow         # optional: selects .#musl on musl Linux, .#default elsewhere
zig version          # must print 0.17.1
```

Choose one shell command, then verify `zig version`. Install the git hooks with
`direnv exec . pre-commit install`; see
[Pre-commit Hooks](#pre-commit-hooks).

If not using Nix, install Zig 0.17.1 from the official Zig distribution or your
package manager. Do not install a different Zig version for repository work.

Use the verified commands in [Build and Check Interface](#build-and-check-interface).
Update this guide in the same change when a verified command changes.

## Current Checks

Documentation-only changes can be checked with the tools present in a normal
checkout:

```sh
git diff --check
pre-commit run --all-files
git status --short
```

Also review the change for:

- relative documentation links that resolve inside the repository,
- Tempus-authored lines within 120 columns and non-documentation text files within 600 lines,
- no emojis in source, docs, branches, commits, or reviews,
- faithfully imported tachyon content under `.agents/skills/` kept unchanged,
- no claims of implemented behavior, platform support, CI, or commands that do
  not exist in the tree,
- no fabricated setup steps or hooks not present in `.pre-commit-config.yaml`.

## Build and Check Interface

The following commands are the repository check interface:

```sh
zig build          # module and static library build
zig build test     # Debug and ReleaseSafe suites over tests/main.zig
zig build check    # type-check library, tests, bench, and Linux diagnostics
zig build bench    # ReleaseSafe SIMD/backend/external benchmark suite
zig build package  # static library and package metadata
zig build verify-release  # development-only semver and artifact check (Python 3)
zig fmt --check .  # formatting gate
zig fmt .          # apply formatting
```

`zig build bench` was verified at `2f7ff24` and accepts
`-Dbench-section=all|simd|backends|parity`, `-Dbench-workload=<name>`, and
`-Dbench-backend=auto|force_epoll|force_io_uring`; each measurement record is
now validated through `tests/perf-test/validator.zig` before output.
`-Dbench-optimize=safe|fast` (default `safe`) selects ReleaseSafe or ReleaseFast
consistently for all bench artifacts, and `zig build bench-install
-Dbench-optimize=fast` installs the bench executable without changing package
metadata or `build.zig.zon` dependencies/package paths. `zig build diagnostics`
builds the opt-in `bench/diagnostics/` phase, producer, gate, and controlled
variant drivers into `zig-out/bin/` (ReleaseFast by default, or
`-Ddiagnostics-optimize=safe`); exact profiling commands and provisional
results are in [bench/perf-wake.md](bench/perf-wake.md). Producer hooks require
an explicit guarded root opt-in and compile out of normal builds. `zig build
check` compiles `bench/` on all 21 cross targets, including compile-only
`arm-linux-musleabihf`, and compiles the `bench/diagnostics/` drivers on Linux
targets. `zig build package` installs
the static library plus `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`.
The development-only `zig build verify-release` step runs
`python3 scripts/verify_release.py` (or `python` on Windows) and checks semantic
version alignment across `build.zig.zon`, `CHANGELOG.md`, and `README.md` plus
the installed library archive and metadata; version `0.1.0` is unreleased.
`build.zig.zon` package paths are `build.zig`, `build.zig.zon`, `src`,
`CHANGELOG.md`, `LICENSE`, and `README.md`; `scripts`, `flake.nix`, and
`flake.lock` are excluded from fetched packages. To check a candidate tag, run
`python3 scripts/verify_release.py --tag <tag>` after `zig build package`;
`--tag v0.1.0` and `--tag 0.1.0` match the current version and a mismatched tag
fails. The build step does not forward a tag argument; use the direct script
invocation for tag checking. The script defaults `--prefix` to `zig-out` and
accepts `--prefix` and `--library-name` overrides. The Python scripts and their
unittest tests under `scripts/` are developer-only, use only the Python 3
standard library, and are excluded from package fetch; run them with
`python3 -m unittest discover -s scripts`. Building the library and running
`zig build test` do not require Python.

Build rules:

- `build.zig` builds the `tempus` module and library with Zig 0.17.1, installs
  package metadata, and wires `package` and development-only `verify-release`
  steps; `scripts/` Python scripts and unittest tests are owned by `release`.
- `bench/` holds the zero-dependency ReleaseSafe benchmark suite (ReleaseFast
  via `-Dbench-optimize=fast`); harness and workload sources are owned by
  `testing`, including `bench/diagnostics/`, and `build.zig` wiring by
  `release`. `bench/parity.zig` validates measurement records through
  `tests/perf-test/validator.zig`.
  `scripts/bench_compare/` and `scripts/bench_compare/harnesses/` hold the
  stdlib-only ReleaseFast head-to-head comparison tooling and external
  competitor harnesses; generated results live in `bench/README.md` markers and
  `bench/charts/*.svg`.
- `tests/main.zig` aggregates category tests under `tests/<area>-test/`,
  including `tests/stress-test/` and `tests/contract-test/`.
- `tests/check-test/layout_test.zig` checks the grouped source layout, the
  implemented TCP/M13/M14 test and helper paths, and `bench/` sources;
  `tests/check-test/style_test.zig` scans `build.zig`, `bench/`, `src/`, and
  `tests/` for style rules (not `scripts/`). Python script
  `scripts/test_verify_release.py` (unittest) covers release verification
  validation and clean package-subset builds without scripts or Python.
- Library sources contain no test blocks; tests and fixtures live under
  `tests/`.
- Every implementation, feature, or bug fix specifies a deterministic failing
  test for the intended reason before the minimal implementation; see
  [TESTING.md](TESTING.md).
- Sources, tests, and examples use only Zig 0.17.1 standard library and native
  OS interfaces, with no third-party dependencies.
- `build.zig.zon` has no third-party Zig dependencies; do not add `zon2nix` or
  other dependency-lock tooling for them.
- Cross-target compile checks use the same `check` step with target overrides,
  for example `zig build check -Dtarget=x86_64-windows`,
  `zig build check -Dtarget=x86_64-macos`,
  `zig build check -Dtarget=x86_64-freebsd`,
  `zig build check -Dtarget=x86_64-netbsd`, or
  `zig build check -Dtarget=x86_64-openbsd`. CI runs `zig build` and
  `zig build check` for each of 21 cross targets including compile-only
  `arm-linux-musleabihf`, and runs native build, check,
  and test on `ubuntu-latest`, `ubuntu-24.04-arm`, `macos-15-intel`,
  `macos-15`, and `windows-latest`, locked Nix checks, and a FreeBSD 15.1
  x86_64 VM.
  DragonFly is not compile-checked because its libc is unavailable in the
  verified toolchain. The native macOS jobs allow up to 60 minutes for runner
  queue capacity; the Linux and Windows native jobs keep 15-minute timeouts.
- No project uses a different Zig version globally for repository work.

## Benchmark Workflow

The manual benchmark workflow lives in `.github/workflows/bench.yml` and sets
workflow-level `permissions: {}`; only jobs on `refs/heads/main` run:

- Comment exactly `/bench` on an open pull request as a user with current
  `admin` or `write` repository permission, or dispatch manually on `main` with
  the required `pr` input. The authorization job uses `contents: read` and
  `pull-requests: read`, checks out trusted workflow code at `github.sha`, and
  runs `python3 scripts/bench_authorize.py` to validate the command, current
  permission, open pull request, and full 40-character head SHA.
- The benchmark job has `contents: read` only, checks out the pinned pull
  request revision, verifies the checked-out SHA matches the authorized SHA,
  sets up Zig 0.17.1, runs read-only `zig build bench > bench-results.txt`,
  requires nonempty output, and uploads the `bench-results-<pr>-<sha>` artifact
  with 7-day retention.
- The comment job has `contents: read` and `pull-requests: write`, checks out
  trusted workflow code at `github.sha`, and runs
  `python3 scripts/bench_report.py` to validate the PR number, revision, and
  artifact URL from the same run and post one link comment from a temporary
  body file; it does not download or post escaped benchmark output.

The workflow scripts use only the Python 3 standard library. The original live
`workflow_dispatch` and issue-comment `/bench` runs from PR #74 remain
historical in [TESTING.md](TESTING.md#local-verification-evidence); the
refactored workflow was observed in run `53107901809` on PR #78 head
`546c3479d9486ac552c04b01d86ec7ad39834ef6`, where `authorize`, `bench`, and
`comment` passed and posted a link to artifact
`bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6` carrying 12 backend
and 6 parity records with zero failures. That is workflow evidence only and a
passing workflow run is not a parity pass. Do not claim benchmark or
permission-check results that were not observed. The benchmark
command itself is `zig build bench`, and every measurement record is validated
through `tests/perf-test/validator.zig`.

### ReleaseFast comparison and chart refresh

Use a writable external cache directory (or set `BENCH_CACHE_DIR`) for the
pinned competitor sources and built binaries; they are never committed or
linked into the library. Regenerate the committed summary and charts with:

```sh
export BENCH_CACHE_DIR=/path/to/external/tempus-bench-cache
python3 scripts/bench_compare/setup_competitors.py --cache-dir "$BENCH_CACHE_DIR"
python3 scripts/bench_compare/runner.py --cache-dir "$BENCH_CACHE_DIR" \
  --output bench-compare.json --trials 3
python3 scripts/bench_compare/report.py --input bench-compare.json \
  --readme bench/README.md --charts-dir bench/charts
python3 scripts/bench_compare/report.py --input bench-compare.json \
  --readme bench/README.md --charts-dir bench/charts --check
python3 -m unittest discover -s scripts
```

`setup_competitors.py` verifies and materializes the pinned libxev, libuv,
zio, and zix revisions outside the worktree; the zix build generates the
upstream `zon_options` module and `brotli_dictionary.bin` from the pinned
source's own generator and supplies both to the zix module; `runner.py` runs
the six-workload matrix with timing medians and separate whole-process `strace`
passes, recording skipped rows only with explicit reasons; `report.py` rewrites only the region
between `<!-- bench-results:start -->` and `<!-- bench-results:end -->` in
`bench/README.md` and regenerates deterministic pure-SVG
`bench/charts/{throughput,latency,rss,syscalls}-chart.svg`, while `--check`
verifies the generated output matches without writing. All tooling uses only
the Python 3 standard library and the unittest modules
`scripts/test_bench_compare_{release,report,workflow,zix}.py` (116 Python
tests total) run on Windows and Linux.

`.github/workflows/bench-compare.yml` sets workflow-level `permissions: {}` and
splits two trust-separated jobs. The read-only `compare` job (`ubuntu-24.04`,
Zig 0.17.1, pinned action SHAs, `contents: read`, non-fatal `strace` ptrace
probe, external cache under `runner.temp`) runs the comparison, previews and
`--check`s report rendering, appends the summary to `$GITHUB_STEP_SUMMARY`, and
uploads the validated `bench-compare-<sha>` JSON artifact. The refresh job has
`contents: write` and `pull-requests: write`, checks out trusted `github.sha`,
runs only under the default-branch job guard
`github.ref_type == 'branch' && github.ref_name == github.event.repository.default_branch`,
downloads only that artifact, rewrites only the five allowlisted files
(`bench/README.md` plus the four charts), checks staged SVG files stay within
600 lines and `git diff --cached --check`, commits with `[skip ci]`, and always
uploads the `bench-refresh-<sha>` artifact before attempting a direct push. When
the default branch rejects direct pushes it falls back to `bench/refresh-charts`,
first attempts `gh pr create`, and logs the compare URL when repository settings
block Actions pull-request creation. Historical run `53169994833` on merge of PR
#88 (`3b6e21b`) passed both `Compare ReleaseFast Benchmarks` (`164649680910`)
and `Refresh Bench Charts and Summary` (`164650605275`); `refresh` fell back to
`bench/refresh-charts` and PR #89 (`d84a213`) squash-merged the refreshed hosted
`ubuntu-24.04` charts and summary table. Later run `53260651276` at `07c173b`
passed both jobs and PR #97 (`a6145b9`, `[skip ci]`) merged the refreshed files;
the downloaded compare artifact passes `report.py --check`. The report records
pinned zix TCP/UDP rows with explicit skipped reasons for four absent public
primitives. Zix uses one in-process pinned `.URING` server worker, one shared
endpoint, one nonblocking client loop, and 4-byte TCP framing, so its rows are
observed results rather than a like-for-like ranking; no cross-library ranking
or parity claim is made. This is workflow evidence only and does not declare the
Global Parity Gate passed; version `0.1.0` remains unreleased.

## Pre-commit Hooks

The repository uses `.pre-commit-config.yaml`, which sets
`minimum_pre_commit_version: "4.7.0"`. Install the hooks into the local clone
and run them:

```sh
direnv exec . pre-commit install   # install hooks from .pre-commit-config.yaml
pre-commit run --all-files         # run every hook on the tree
```

The configured local hooks are:

- `staged-whitespace`: `git diff --cached --check`, always run.
- `max-file-lines` rejects text files over 600 lines except documentation. It recognizes
  `.md`, `.markdown`, `.rst`, `.adoc` and `.txt` by extension, ignoring case. Source code, tests,
  scripts and client configuration remain subject to the cap, including files in documentation directories.
- `zig-fmt`: `nix develop --no-update-lock-file -c zig fmt --check` on `.zig`
  files.
- `nix-flake-check`: `nix flake check --no-build --no-update-lock-file` when
  `flake.nix` or `flake.lock` changes.

The Nix-backed hooks use `--no-update-lock-file`, so Nix is required for them.
Installed hooks run automatically on commit; `pre-commit run --all-files`
checks the whole tree.

## Branch and Commit Convention

Use conventional commits:

```text
<type>(<scope>): <imperative subject>
```

Types: `feat`, `fix`, `perf`, `build`, `ci`, `docs`, `style`, `refactor`, `test`.
Use an imperative, lowercase subject with no trailing period. Keep one scoped
concern per pull request. Example: `docs(repo): define loop and ownership model`.

## Pull Request Checklist

For the current documentation tree:

- [ ] `git diff --check`
- [ ] `pre-commit run --all-files` passes
- [ ] relative links resolve and code fences are balanced
- [ ] documentation describes only behavior and commands present today, or
      clearly labels planned behavior as planned
- [ ] release, package, or benchmark-workflow changes document unreleased
      status, incomplete gates, and unobserved CI or `/bench` runs accurately
- [ ] 120 columns throughout Tempus-authored files, 600 lines maximum outside documentation,
      imported tachyon skills unchanged, no emoji
- [ ] no unrelated files changed and no generated output or secrets added

Code pull requests must also:

- [ ] satisfy `zig fmt --check .`
- [ ] pass `zig build check` and `zig build test` (Debug and ReleaseSafe)
- [ ] pass `pre-commit run --all-files`
- [ ] include deterministic failing tests specified first for the intended
      reason, including failure and cancellation paths where applicable
- [ ] for package or release changes, pass `zig build package` and
      `zig build verify-release` and document any tag verification
- [ ] update user-visible documentation for API or contract changes
- [ ] record verification commands and results in the pull request

Describe what changed, why, the change type, linked issues, and verification
evidence. Screenshots are only for visual documentation or branding changes.

## Pull Request Process

Use `.github/PULL_REQUEST_TEMPLATE.md`, `.github/ISSUE_TEMPLATE/`, and
`.github/COMMIT_CONVENTION.md` when opening issues or pull requests. Dependabot
tracks `github-actions` updates in `.github/dependabot.yml`.

- Assign the pull request to yourself, or to the responsible maintainer when a
  role hands off work.
- Apply the correct labels for the change type and affected area; leave
  unrelated labels off.
- Prefer squash merge so `main` keeps one conventional commit per change.
- Squash merge creates a new commit and does not preserve branch ancestry, so
  `git branch -d` or `--merged` cannot prove the topic branch landed. Before
  deleting anything, compare the pull request head SHA to the local branch tip
  (`git rev-parse <branch>`) and the remote tip
  (`git ls-remote origin refs/heads/<branch>`). Then independently verify the
  GitHub squash merge commit SHA (not the original head) is on `main` (for
  example with `git merge-base --is-ancestor <merge-sha> main`). Delete only the
  merged topic branch locally with `git branch -d <branch>` and on origin with
  `git push origin --delete <branch>`. Do not delete an unmerged branch.

## Testing Rules

See [TESTING.md](TESTING.md) for the full test contract and deterministic
scenarios. These rules apply as tests and implementation are added:

- For every implementation, feature, or bug fix, specify first a deterministic
  failing test for the intended reason, then make the minimal change, then
  refactor and rerun.
- Put tests under `tests/<area>-test/`, named `<Area>: <behavior>`.
- Share fixtures and deterministic test doubles through `tests/support.zig`.
- Do not depend on wall-clock timing, external network access, or host locale.
  Use an injected clock seam for timers and ephemeral loopback sockets for
  stream tests.
- Prefer caller-supplied `std.Io` and `std.Io.Threaded`; do not create a second
  pool. Never rely on `std.Io.async` to offload blocking loop work.
- For required concurrency, set `concurrent_limit` on
  `std.Io.Threaded.InitOptions`, or enforce Tempus's own admission bound for
  another caller-supplied executor, and handle `error.ConcurrencyUnavailable`
  as backpressure before acceptance.
- Preserve loop-thread completion and cancellation/lifetime semantics: a handle
  stays valid until its terminal state is observed.
- Exercise success, typed error, cancellation, close-drain, and callback
  exactly-once paths for changed code; repeatable observer callbacks are allowed.
  Local Linux Debug and ReleaseSafe suites and checks cover M0-M8 and the M9
  filesystem baseline including the stream core, TCP, UDP, pipe/TTY lifecycle,
  filesystem requests, and `fs_poll` fake plus live epoll/io_uring readiness and
  close drain; native Windows x86_64 Zig 0.17.1 verification on commit d7e2e76
  passed 528/567 per suite with 39 skipped per suite in both modes, including
  M8/M9 Windows paths (see
  [TESTING.md](TESTING.md#local-verification-evidence) for guard limits), and M8
  Windows/macOS/BSD cross-target compile checks pass locally. Kqueue stream, UDP,
  and pipe/TTY tests remain gated to native targets. M17 downstream parity
  remains deferred; M13 results and open external gaps are in PERFORMANCE.md.
  M14 tests include `tests/stress-test/cancellation_close_stress_test.zig`
  (fixed-seed cancellation/close, deterministic timer/boundary cases, and
  fixture setup regressions), `tests/contract-test/platform_parity_test.zig`
  with `tests/support/tcp_session.zig`, and `tests/perf-test/validator.zig`
  with `validator_cases.zig` and `perf_gate_helpers.zig`; `bench/parity.zig`
  validates every emitted measurement record. Developer-only Python unittest
  tests under `scripts/` (`test_verify_release.py`, `test_bench_authorize.py`,
  `test_bench_report.py`, `test_bench_compare_release.py`,
  `test_bench_compare_report.py`, `test_bench_compare_workflow.py`, and
  `test_bench_compare_zix.py`) cover
  release verification, clean package-subset builds without scripts or Python,
  benchmark authorization/report validation, comparison harness/cache checks,
  report markers/escaping/median/ratio/path cases, and workflow permissions and
  guards. Package changes also use `zig build package` and
  `zig build verify-release`. Do not claim CI, `/bench`, performance parity, or
  release results that were not observed.
- Run both Debug and ReleaseSafe suites before review.
- For SIMD and performance changes, add deterministic scalar-versus-vector
  differential tests before benchmarks and record measured results and open
  gaps in [PERFORMANCE.md](PERFORMANCE.md); run `zig build bench` where
  applicable and never weaken assertions or hidden bounds to pass a gate.
- For package or release changes, keep the manifest version, `CHANGELOG.md`
  heading, documentation, and optional tag aligned; verify locally with
  `zig build package`, `zig build verify-release`,
  `python3 scripts/verify_release.py --tag <tag>` when checking a tag, and
  `python3 -m unittest discover -s scripts`.
- Never weaken an assertion, bound, or test to make a change pass.

For M16 slices, link the relevant [roadmap task](TODO.md), identify the owner in
[AGENT_DIRECTORY.md](AGENT_DIRECTORY.md) and report deterministic failures and applicable
[baseline comparisons](PERFORMANCE.md). Record retained baselines too. Keep M17 migration changes
in farbenbuilds/uWebZockets.

## Dependency Policy

- tempus is pure Zig 0.17.1 using only the Zig standard library and native OS
  interfaces. Absolutely no third-party libraries are allowed, including in
  tests and examples. There are no third-party Zig dependencies, so do not add
  `zon2nix` or dependency-lock tooling for them.
- [libuv](https://docs.libuv.org/en/v1.x/design.html),
  [libxev](https://github.com/mitchellh/libxev),
  [lalinsky/zio](https://github.com/lalinsky/zio), and
  [c-ares/c-ares](https://github.com/c-ares/c-ares) (DNS) are design and API
  references only. Do not vendor, link, or copy their source. Pinned snapshots
  and file-level comparisons live in [COUNTERPARTS.md](COUNTERPARTS.md).
- Development tools stay separate from the library.
- Do not add C sources, C headers, or a C ABI in the baseline.
- Do not duplicate Zig std threading, synchronization, buffer, queue, or
  allocator utilities inside tempus.
- If the standard library and native OS interfaces appear insufficient, report
  the gap instead of adding a dependency.
- Never edit a package cache or toolchain directory directly.

## Release Process

No release has been published and version `0.1.0` is unreleased in
`build.zig.zon` and under `## [0.1.0] - Unreleased` in `CHANGELOG.md`. Do not
create tags or releases as part of a documentation change, and do not present
the current tree as a published release.

Release verification tooling exists:

- `zig build package` installs the static library plus
  `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`.
- `zig build verify-release` is a development-only step that runs
  `python3 scripts/verify_release.py` (or `python` on Windows). It verifies
  that `build.zig.zon` has a semantic version, that `CHANGELOG.md` has a
  matching latest semantic version heading (skipping `## [Unreleased]`
  headings), that `README.md` mentions the manifest version, that the installed
  static library is a nonempty archive with a valid header, and that installed
  package metadata matches the source files.
- `python3 scripts/verify_release.py --tag <tag>` additionally checks an
  optional candidate tag accepts either `<version>` or `v<version>` and rejects
  mismatches. Use this direct invocation for tag checks; `zig build
  verify-release` does not forward tag arguments. The script defaults
  `--prefix` to `zig-out` and accepts `--prefix` and `--library-name`
  overrides; unknown arguments fail.
- Python 3 standard-library scripts under `scripts/` (`verify_release.py`,
  `bench_authorize.py`, `bench_report.py`, and `bench_compare/*`) and their
  unittest modules (`test_verify_release.py`, `test_bench_authorize.py`,
  `test_bench_report.py`, `test_bench_compare_release.py`,
  `test_bench_compare_report.py`, `test_bench_compare_workflow.py`,
  `test_bench_compare_zix.py`) are
  developer-only, excluded from `build.zig.zon` package paths/fetch, and not
  needed to build the library or run `zig build test`. Run the tests with
  `python3 -m unittest discover -s scripts`.

Release changes use semantic versioning and must align the package manifest
version, `CHANGELOG.md` heading, documentation, optional release tag, and any
`CHANGELOG.md` `Unreleased` status before publication. `scripts/test_verify_release.py`
(unittest) covers option/manifest/semver/README/tag/archive/library/package-metadata
validation and clean-source package-subset builds without `scripts/` or Python;
`scripts/test_bench_authorize.py` and `scripts/test_bench_report.py` cover
benchmark workflow authorization and report validation, and
`scripts/test_bench_compare_release.py`, `scripts/test_bench_compare_report.py`,
`scripts/test_bench_compare_workflow.py`, and `scripts/test_bench_compare_zix.py`
cover the ReleaseFast comparison tooling, chart/report generation, zix fallback
guards, and split-permission workflow guards. Before
any publication,
run the complete local gates (`zig fmt --check .`, `zig build`, `zig build
check`, `zig build test --summary all`, `zig build package`, `zig build
verify-release`, and `python3 -m unittest discover -s scripts`) and record
actual results. Native, locked Nix, and FreeBSD VM test jobs are configured to
run `zig build verify-release` and the Python release tests, and the lint
workflow runs Python release tests and pre-commit hooks; PR #76 observed all 31
hosted checks green, and hosted results are not claimed unless observed.
Publication automation and any tag creation remain
outside this documentation change.

## License

tempus is MIT licensed. Contributions are accepted under the same license. See
[LICENSE](LICENSE).
