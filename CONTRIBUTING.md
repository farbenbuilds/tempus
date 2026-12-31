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

The repository has M0-M5 complete and the M6 generic stream core, TCP, M7 UDP,
M8 pipes/TTY, the M9 filesystem baseline plus `fs_poll` descriptor readiness,
the M10 tree/transfer slice plus native `fs_event`, the M11 DNS and OS entropy
modules, and the M12 process and signal watcher modules implemented; M12
verification at `2e9b0b1` remains historical in TESTING.md (`macos-15` ARM
runtime unclaimed at that run). M13 SIMD differential kernels, comptime layout
proofs, hot-path counters, Linux backend parity tests, and the zero-dependency
ReleaseSafe benchmark suite are implemented and verified on combined `main`
`2f7ff24`: PR #70 hosted checks passed 28/28 including `macos-15` Apple
Silicon ARM64 (Ubuntu x86_64/ARM each 1618/1620 passed with 2 skipped, macOS
and FreeBSD each 1600/1620 with 20 skipped, Windows 1542/1620 with 78 skipped,
all 20 compile-only cross checks including `bench/`, and Locked Nix Checks);
local PR #70 WSL Linux passed 1618/1620 and Windows 1538/1620 with 2 extra
skips per mode (4 total) versus CI from host symlink privileges. M13 measured
SIMD, forced-epoll-versus-io_uring, and external
libxev/zio.ev results in PERFORMANCE.md; the Global Parity Gate remains
partially open (external throughput/latency gaps on `async_wake`,
`udp_exchange`, `cancellation`, `tcp_echo` vs libxev, and
`timer_churn`/`close_drain` vs zio.ev, ~1.07-1.12x peak RSS, and unavailable
external `strace` syscall counts) as open targets before M17. Local Linux
Debug and ReleaseSafe checks cover the stream core, deterministic
capability/fallback/token and teardown cases, loopback TCP and UDP, pipe/TTY
lifecycle on io_uring and forced epoll, filesystem baseline requests, `fs_poll`
readiness, update, stop, and close drain on forced epoll and io_uring, native
`fs_event` deterministic plus live epoll/io_uring delivery, rearm, cancellation,
raw failure codes, async path-preparation backpressure and race handling, close
drain, rejection cases, and M13 SIMD/layout/metrics/backend-parity cases. See
[TESTING.md](TESTING.md#local-verification-evidence) for central evidence and
guard notes; historical Windows x86_64 records on earlier commits remain there.
M8/M9 Windows/macOS/BSD cross-target compile checks pass locally. Kqueue stream,
UDP, and pipe/TTY tests remain gated to native targets. It contains the license,
architecture and policy documents, Nix development shells pinned to Zig 0.17.1,
`.envrc`, repository attributes and ignores, `.pre-commit-config.yaml`,
`.github/FUNDING.yml`, `.github/workflows/lint.yml`,
`.github/workflows/test.yml`, `build.zig`, `build.zig.zon`, `src/root.zig`,
`src/core/error.zig`, the M1 modules (`src/loop/loop.zig`, `src/loop/config.zig`,
`src/loop/handles.zig`, `src/loop/close.zig`, `src/loop/ops.zig`,
`src/core/handle.zig`, `src/core/request.zig`, `src/core/completion.zig`, `src/loop/timer.zig`), the
M2 platform layer (`src/platform/platform.zig`, `src/platform/contract.zig`,
`src/platform/posix.zig`, `src/platform/epoll.zig`,
`src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`, `src/platform/linux.zig`,
`src/platform/socket.zig`, `src/platform/datagram.zig`,
`src/platform/posix/net.zig`), the M3 backends
(`src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, `src/platform/windows/sys.zig`,
`src/platform/windows/net.zig`), the M4 executor
(`src/executor/work.zig`, `src/executor/executor.zig`, `src/executor/state.zig`) with platform
executor aliases in `src/platform/platform.zig` and `src/root.zig`, and the M5
observer/async modules (`src/loop/observers.zig`, `src/loop/async.zig`) with loop phase
drivers `src/loop/drive.zig`, `src/loop/snapshot.zig`,
`src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`,
`src/loop/async_driver.zig`, and `src/loop/fs_event_driver.zig`, the M9
filesystem baseline and native `fs_event` in `src/filesystem/{fs,fs_event}.zig`
with `src/platform/fs_event.zig` and `src/platform/fs_event/*.zig`, and the M6
generic stream core
`src/stream/stream.zig` with request types in `src/stream/requests.zig` and
race-aware admission in `src/stream/admission.zig`, the loop socket driver in
`src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`, TCP in
`src/network/tcp/{tcp,listener,transport,requests}.zig`, UDP in
`src/network/udp/udp.zig` with request wrappers in `src/network/udp/requests.zig`,
and M8 pipes/TTY in `src/stream/{pipe,tty}.zig` with
`src/platform/{pipe,tty}.zig`, `src/platform/windows/{pipe,stream}.zig`, and
`src/loop/stream_driver/{pipe,attach}.zig`, the M11 DNS/OS entropy modules in
`src/network/dns.zig`, `src/random/random.zig`, and `src/platform/{dns*,random.zig}`,
and the M12 process and signal watcher modules in
`src/process/{process,handle,driver,delivery,signal}.zig`,
`src/loop/{process_driver,signal_driver}*.zig`, and
`src/platform/{process,signal}*.zig`, the M13 modules
`src/core/{simd,layout}.zig`, `src/stream/{simd,stream_dispatch}.zig`,
`src/network/udp/simd.zig`, `src/loop/{metrics,lifecycle}.zig`,
`src/platform/io_uring/ops.zig`, and `src/platform/linux/stream_ops.zig`, and the
zero-dependency benchmark suite `bench/{main,harness,simd_bench,parity}.zig`.
Tests live under `tests/`
(`tests/check-test/`, `tests/error-test/`, `tests/handle-test/`,
`tests/request-test/`, `tests/completion-test/`, `tests/timer-test/`,
`tests/loop-test/`, `tests/observers-test/`, `tests/async-test/`,
`tests/stream-test/`, `tests/tcp-test/`, `tests/udp-test/`, `tests/pipe-test/`,
`tests/tty-test/`, `tests/dns-test/`, `tests/random-test/`,
`tests/process-test/`, `tests/signal-test/`, `tests/work-test/`,
`tests/executor-test/`,
`tests/concurrency-test/`, `tests/platform-test/`, `tests/contract-test/`,
`tests/simd-test/`, and `tests/perf-test/`)
with `tests/main.zig`, `tests/support.zig`, and
`DeferredIo`/`GatedIo`/`FakeObserverBackend`/`BlockingWakeBackend`/
`FakeStreamTransportState`/`FakeStreamBackend`/`FakeProcessBackend`/
`FakeProcessSeam`/`FakeProcessState`/`FakeSignalBackend` plus `stream_stubs.zig`
(`support.UnsupportedStreamBackend`), `socket_pair.zig`, `process_backend.zig`,
`counting_allocator.zig`, `fake_backends.zig`, and `fake_signal_backend.zig`
fixtures under
`tests/support/`. TCP tests include loopback lifecycle, per-kind ring
capability and pre-acceptance fallback without replay, token namespace
isolation, readiness teardown rollback, late partial cancellation progress,
accepted-socket SIGPIPE safety, and Windows pre-bind validation. UDP tests cover
loopback exchange, empty/exact/oversized truncation bounds, active send and
receive cancellation with close drain, deterministic cancellation/finish retry,
simultaneous sends, capability/fallback selection, Windows IOCP slot retention,
and Linux direct and readiness per-kind probes. Pipe/TTY tests cover descriptor
adoption, EOF, QueueFull, cancellation, close drain, partial-write readiness
resumption, shutdown ordering, active-write close drain, Linux pending-SIGPIPE
preservation/mask restoration, pipe-only hook rejection, Unix half-close and raw
SIGPIPE-safe errors, hermetic POSIX PTY controls, split window capabilities,
Windows named-pipe broken writes/active cancellation/close drain, and
synchronous-handle rejection with host-console-free checks. M11 DNS/entropy tests
cover native numeric/loopback lookups, deterministic seams, capacity and raw
failures, borrowed storage, gated loop-thread completions, queued/active cancel,
backpressure, admission rollback, shutdown drain, chunked fill, and Linux termios
controls under libc linkage. The M9 filesystem
baseline request layer, `fs_poll` descriptor readiness, and native `fs_event`
with executor path preparation, loop-completion registration, raw failure
preservation, and pending-start stop/close drain are implemented. The M11 DNS
and OS entropy modules (`src/network/dns.zig`, `src/random/random.zig`, and
`src/platform/dns*`/`random.zig`) are implemented over the bounded caller
executor with caller storage, deterministic seams, cancel/shutdown drain, libc
and `ws2_32`/`bcrypt` linkage, and Linux native termios controls; M11 verification
status is tracked in TESTING.md. The M12 process and signal watcher modules
(`src/process/{process,handle,driver,delivery,signal}.zig`, loop process/signal
drivers, and platform process/signal backends) and their deterministic, race,
fallback, and native-gated tests are implemented and verified at `2e9b0b1`
(evidence in TESTING.md; `macos-15` ARM runtime unclaimed at that run). M13
SIMD differential kernels, comptime layout proofs, hot-path counters, Linux
backend parity tests, and the zero-dependency benchmark suite are implemented
and verified at `2f7ff24` with recorded results and open external parity gaps in
PERFORMANCE.md. M17 downstream parity, M14-M16, and examples remain planned or
future. Remaining source paths and extensions are grouped under `src/c_api/`,
with M16 loop adapters and experiments under `src/loop/`; no stub files exist
yet. CI workflows are configured for
native build/check/test on hosted Linux (x86_64 and arm64), macOS (Intel and
arm64), Windows, and a FreeBSD x86_64 VM, locked Nix checks, and compile-only
cross build/check on 20 targets including riscv64 Linux and BSD triples;
NetBSD and OpenBSD remain compile-only and DragonFly is not compile-checked
because its libc is unavailable in the verified toolchain.

## Local Setup

Zig 0.17.1 is required. The Nix flake provides reproducible default and, on
Linux, musl shells containing Zig 0.17.1, zls, pre-commit, and ripgrep. Nix with
flakes is required for the Nix path; direnv is optional but recommended. `.envrc`
selects `.#musl` on musl Linux and `.#default` elsewhere.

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
zig build check    # type-check library, tests, and bench/
zig build bench    # ReleaseSafe SIMD/backend/external benchmark suite
zig fmt --check .  # formatting gate
zig fmt .          # apply formatting
```

`zig build bench` was verified at `2f7ff24` and accepts
`-Dbench-section=all|simd|backends|parity`, `-Dbench-workload=<name>`, and
`-Dbench-backend=auto|force_epoll|force_io_uring`. `zig build check` compiles
`bench/` on all 20 cross targets.

Build rules:

- `build.zig` builds the `tempus` module and library with Zig 0.17.1.
- `bench/` holds the zero-dependency ReleaseSafe benchmark suite; harness and
  workload sources are owned by `testing` and `build.zig` wiring by `release`.
- `tests/main.zig` aggregates category tests under `tests/<area>-test/`.
- `tests/check-test/layout_test.zig` checks the grouped source layout, the
  implemented TCP/M13 test and helper paths, and `bench/` sources;
  `tests/check-test/style_test.zig` scans `build.zig`, `bench/`, `src/`, and
  `tests/` for style rules.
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
  `zig build check` for each of 20 cross targets and runs native build, check,
  and test on `ubuntu-latest`, `ubuntu-24.04-arm`, `macos-15-intel`,
  `macos-15`, and `windows-latest`, locked Nix checks, and a FreeBSD 15.1
  x86_64 VM.
  DragonFly is not compile-checked because its libc is unavailable in the
  verified toolchain. The native macOS jobs allow up to 60 minutes for runner
  queue capacity; the Linux and Windows native jobs keep 15-minute timeouts.
- No project uses a different Zig version globally for repository work.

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
- [ ] 120 columns throughout Tempus-authored files, 600 lines maximum outside documentation,
      imported tachyon skills unchanged, no emoji
- [ ] no unrelated files changed and no generated output or secrets added

Code pull requests must also:

- [ ] satisfy `zig fmt --check .`
- [ ] pass `zig build check` and `zig build test` (Debug and ReleaseSafe)
- [ ] pass `pre-commit run --all-files`
- [ ] include deterministic failing tests specified first for the intended
      reason, including failure and cancellation paths where applicable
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
  Do not claim CI results that were not observed.
- Run both Debug and ReleaseSafe suites before review.
- For SIMD and performance changes, add deterministic scalar-versus-vector
  differential tests before benchmarks and record measured results and open
  gaps in [PERFORMANCE.md](PERFORMANCE.md); run `zig build bench` where
  applicable and never weaken assertions or hidden bounds to pass a gate.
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

No release process exists yet and no package is published from this tree. Do not
create tags or releases as part of a documentation change.

When releases begin, they use semantic versioning. A release change must align
the package manifest version, release tag, documentation, and changelog entry,
and must pass the verified build and test gates before publication. Update this
section with the exact process when release tooling exists.

## License

tempus is MIT licensed. Contributions are accepted under the same license. See
[LICENSE](LICENSE).
