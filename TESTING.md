# Testing tempus

All code is pure Zig 0.17.1 using only the Zig standard library and native OS
interfaces. No third-party libraries, vendored reference implementations, or
linked libraries are allowed, including in tests and examples. Development
tooling stays separate from the library.

## Layout and style

- Put tests in `tests/<area>-test/*.zig` and import each file from
  `tests/main.zig`, Tachyon-style. Library sources contain no test blocks.
- Keep test and fixture code within 600 lines per file. Documentation is exempt from the file
  length limit. Keep comments focused on why a test matters. Do not use emojis.
- Test only public behavior through caller-owned state. Share test-only
  fakes through `tests/support.zig`, not the library.
- M0-M4 categories are `tests/check-test/`, `tests/error-test/`,
  `tests/handle-test/`, `tests/request-test/`, `tests/completion-test/`,
  `tests/timer-test/`, `tests/loop-test/`, `tests/work-test/`,
  `tests/executor-test/`, `tests/concurrency-test/`, `tests/platform-test/`,
  and `tests/contract-test/`, including `kqueue_test.zig`, `kqueue_ops_test.zig`,
  `iocp_test.zig`, `iocp_ops_test.zig`, `cancel_operation_test.zig`,
  `event_retention_test.zig`, `ops_rollback_test.zig`, `executor_state_test.zig`,
  `cancellation_replay_test.zig`, `live_executor_test.zig`,
  `platform_hardening_live_test.zig`, and the `DeferredIo`/`GatedIo` fixtures in
  `tests/support/deferred_io.zig` and `tests/support/gated_io.zig`. M5 adds
  `tests/observers-test/observers_test.zig`,
  `tests/observers-test/observers_oneshot_test.zig`,
  `tests/observers-test/observers_rearm_test.zig`,
  `tests/observers-test/observers_platform_test.zig`,
  `tests/async-test/async_test.zig`, `tests/async-test/async_race_test.zig`,
  and the `FakeObserverBackend`/`BlockingWakeBackend` fixtures in
  `tests/support/observer_backend.zig` and
  `tests/support/blocking_wake_backend.zig`. M6 adds
  `tests/stream-test/stream_test.zig`, `tests/stream-test/cancel_race_test.zig`,
  and `tests/stream-test/write_progress_test.zig` with the deterministic
  `FakeStreamTransportState`/`Transport` stream fixtures in
  `tests/support/stream_transport.zig` and `tests/support/stream_fixture.zig`, plus
  `tests/tcp-test/accept_queue_test.zig` and
  `tests/tcp-test/{tcp,tcp_refusal,stream_capability,stream_fallback,stream_teardown,token_routing}_test.zig`
  with `tests/support/{fake_stream_backend,stream_stubs,socket_pair}.zig`.
  TCP coverage proves
  bounded ephemeral loopback listen, accept, connect, read, write, shutdown,
  EOF, bounded accept queues, cancellation including late partial progress after
  accepted cancel, close drain, adoption, typed raw errors, reentrant callbacks,
  per-kind ring capability gaps, pre-acceptance readiness fallback without
  replay or staged SQEs, shared-waiter rearm/teardown rollback, and token
  namespace isolation with stale/forged token rejection. Deterministic POSIX
  send-backpressure fixtures use an anonymous local `AF_UNIX` stream socket pair
  with no filesystem name, so send backpressure cannot clear through TCP
  acknowledgements before submit; readiness fixtures that do not depend on
  blocked sends keep using `socket_pair.open()` loopback pairs, and actual TCP
  tests use an ephemeral loopback listener. Fixture setup closes both endpoints
  and drains loop state on failure before and after adoption, and sends suppress
  SIGPIPE on Linux and BSD/Darwin. Platform socket tests
  prove accepted-socket `SO_NOSIGPIPE`/`MSG_NOSIGNAL` safety and raw setup errno;
  Windows IOCP stream tests cover pre-bind validation leaving wrappers unbound,
  canceled accept slot/socket retention, and close drain. M7 adds
  `tests/udp-test/udp_test.zig`, `udp_deterministic_test.zig`,
  `udp_deterministic_lifecycle_test.zig`, and `udp_ring_capability_test.zig`,
  plus `tests/platform-test/iocp_udp_test.zig`, covering ephemeral loopback
  exact, empty, and oversized datagrams with sentinel bounds, source endpoint,
  OS-dependent message length, and truncation, active send/receive cancel and
  close drain, endpoint/state/duplicate bind validation, colliding loopback
  ephemeral bind with reuse off asserting the real raw OS failure before retry
  and validation clearing, platform socket tests asserting UDP
  configure/local-endpoint raw failure capture across cleanup plus validation
  and success clearing, pre-acceptance
  oversized-buffer rejection with `maxInt(i32)` representable lengths admitted
  and `maxInt(i32)+1` rejected before acceptance, simultaneous sends,
  zero-length readiness datagrams, deterministic direct and readiness capability
  selection with EAGAIN
  rearm and no replay, synthetic cancel with no OS code, raw failure mapping,
  backend cancel/finish retry, Windows IOCP truncation/source and slot retention,
  and Linux independent SENDMSG/RECVMSG SQE probes with per-kind readiness
  fallback. Local Linux Debug and ReleaseSafe runs verify the Linux and
  deterministic suites; native Windows x86_64 Zig 0.17.1 verification on commit
  d7e2e76 passed 528/567 tests per suite with 39 skipped per suite in Debug and
  ReleaseSafe (see [Local verification evidence](#local-verification-evidence)),
  including IOCP stream and loopback TCP/UDP tests. M8 adds
  `tests/pipe-test/{pipe,readiness,sigpipe}_test.zig`,
  `tests/tty-test/tty_test.zig`, and `tests/platform-test/iocp_pipe_test.zig`;
  local Linux runs verify anonymous pipe, Unix socket, partial-write
  resumption, shutdown ordering, active-write close drain,
  pending-SIGPIPE/mask restoration, PTY controls, cancellation, close drain,
  and explicit `NotSupported` paths. Named-pipe binding and registration
  expectations are covered by native Windows IOCP tests in
  `tests/platform-test/iocp_pipe_test.zig` and
  `tests/platform-test/iocp_binding_test.zig`; Windows TTY coverage uses an
  isolated named pipe and a console substitute without a physical console, and
  POSIX pipe/TTY scenarios are not Windows coverage. macOS/BSD M8 runtime suites
  run only on native kqueue targets, local cross-target compile checks pass, and
  combined-tree hosted results at `9681053` are recorded below. M9 adds
  `tests/fs-test/fs_poll_test.zig`
  covering `FsPoll` root/fs exports and `.fs_poll` kind, deterministic fake
  readiness/update/stop/stale token/bounded capacity/one-shot cancel close
  drain, live Linux epoll and io_uring pipe readiness plus borrowed-fd close
  drain, native-gated kqueue readiness/close drain, and Windows IOCP
  `NotSupported` rejection; M9 correctness work is complete, with M13 results in
  PERFORMANCE.md and M17 downstream parity deferred. Native Windows verification covers the
  temporary-file filesystem baseline, admission and worker-path planning,
  deterministic `FsPoll` registry cases, and the IOCP `NotSupported` path; it
  does not claim Linux epoll/io_uring or kqueue `FsPoll` runtime behavior.
  M10 adds `tests/fs-test/fs_event_test.zig` and
  `tests/fs-test/fs_event_hardening_test.zig` with case helper
  `tests/fs-test/fs_event_live_cases.zig` and platform cases
  `tests/platform-test/fs_event_kqueue_cases.zig`,
  `tests/platform-test/fs_event_windows_cases.zig`, and
  `tests/platform-test/fs_event_windows_protocol_cases.zig` covering root/fs
  exports and `.fs_event` kind, deterministic fake event delivery in the
  completions phase, rearm retry and hard-failure delivery, overflow/failure
  flags with raw codes, stop/restart stale-token rejection, terminal revocation
  and `finish_terminal` cleanup, executor path-preparation offload and
  backpressure, pending-start stop/close drain races, cancel completion races,
  asynchronous cancel retry and close drain ordering, unsupported start and
  validation, plus native temporary-directory live coverage for Linux
  epoll/io_uring delivery/rearm/stop/close drain and prepare failure raw errno,
  kqueue vnode delivery, and Windows directory changes. Platform cases also
  cover kqueue vnode fault config and retry cleanup, Windows IOCP rearm slot
  reopen/restore, strictly mapped inotify flags (no spurious empty-flag events
  when terminal records carry unmapped bits such as `IN_ISDIR`), observer
  tokens in `src/loop/fs_event_driver/token.zig`, Windows `max_transfer_len`
  validation, and overflow-safe `FILE_NOTIFY_INFORMATION` parsing. Local Linux
  Debug and ReleaseSafe runs verify the deterministic and
  Linux live cases; kqueue and Windows native cases run on their native hosted
  targets in the combined-tree run below.
  The M10 tree suites `tests/fs-test/fs_tree_test.zig` and
  `tests/fs-test/tree_hardening_test.zig` with support fixtures
  `tests/support/fs_tree_fixture.zig` and `tests/support/fs_tree_seams.zig`
  cover readlink and realpath capacity prefixes, raw missing-path errors, walk,
  symlink safety, Windows final path prefixes, long paths and split UTF-16
  surrogate boundaries, strict reparse record length/unit validation, Linux
  dirent validation, and Windows junction readlink/realpath, walk non-descent,
  copyfile alias rejection, and cleanup. Regular-file realpath capacity/prefix,
  raw missing-path readlink/realpath/walk errors, and non-link walk assertions
  always run on supported POSIX and Windows hosts; the isolated symlink
  readlink/realpath fixtures skip when symlink creation is denied, and
  directory-link walk assertions run only when link creation succeeds. M10
  copy/transfer suites use `tests/fs-test/copy_fixture.zig`,
  `tests/fs-test/direct_cases.zig`, and `tests/fs-test/live_cases.zig` to cover
  preselected direct ring `sendfile` chunks and worker plans, cooperative
  worker cancellation, coherent 64-bit `Progress` safe on 32-bit targets such as
  `x86-linux-musl`, copyfile/sendfile bounds and aliases, and raw failures.
  Native Windows verification of the non-symlink tree cases, live directory
  delivery/close, IOCP fs_event rearm/bind-failure checks, copy/transfer tests,
  junction coverage, and the two symlink privilege skips is recorded below.
  Kqueue stream, UDP, pipe/TTY, and fs_event tests run only on native kqueue
  targets; the combined-tree hosted run covers macOS Intel and FreeBSD amd64.
  M11 adds `tests/dns-test/dns_test.zig`, `tests/dns-test/dns_platform_test.zig`,
  `tests/dns-test/dns_lifecycle_test.zig`, `tests/random-test/random_test.zig`,
  and `tests/check-test/m11_surface_test.zig`, covering deterministic resolver
  and entropy seams, gated worker loop-thread completions, native numeric/loopback
  DNS round trips, EAI/WSA typed mapping with raw codes, native conversion
  capacity and entry copying, borrowed buffer lifetime, queued/active cancel,
  backpressure retry, admission rollback, shutdown drain, zero/boundary entropy
  lengths, chunked partial progress, and root/platform exports with
  `EntropyUnavailable`. Local standalone M11 evidence is retained below as
  historical; the combined-tree run at `9681053` records hosted and combined
  validation below.
  M12 adds `tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
  `process_race_test.zig`, `process_live_test.zig`,
  `process_live_platform_test.zig`, `process_signal_live_test.zig`,
  `process_kqueue_test.zig`, and `process_fixture.zig`,
  `tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
  `tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`, and
  `tests/support/{process_backend,fake_signal_backend}.zig`; these files exist
  with deterministic fake backends/seams and native-gated live cases.
  Combined-tree verification at `2f7ff24` is recorded under
  [Local verification evidence](#local-verification-evidence); earlier
  `2e9b0b1`, `72b3fd6`, and `eadaa93` results are retained there as historical
  evidence. M13 adds `tests/simd-test/differential_test.zig` and `simd_cases.zig`,
  `tests/perf-test/{perf_gate_test,perf_fixtures,perf_live_fixtures,linux_backend_test,linux_async_controls_test}.zig`,
  `tests/perf-test/{workloads,workload_helpers,workload_core_helpers}.zig`,
  `tests/perf-test/{workload_lifecycle_helpers,workload_tcp_helpers,workload_udp_helpers}.zig`,
  `tests/loop-test/kind_count_test.zig`,
  `tests/check-test/{m13_surface_test,m13_perf_surface_test}.zig`, and
  `tests/support/{counting_allocator,fake_backends}.zig`, covering fixed-seed
  scalar-versus-vector differential cases over empty, tail, unaligned, and
  boundary lengths without over-read, zero-allocation layout and counter
  surface checks, O(1) active/closing per-kind handle counts, performance gate
  invariants, and Linux forced epoll-versus-io_uring parity fixtures.
  M14 adds `tests/stress-test/cancellation_close_stress_test.zig`,
  `tests/contract-test/platform_parity_test.zig`,
  `tests/support/tcp_session.zig`,
  `tests/perf-test/{validator,validator_cases,perf_gate_helpers}.zig`, and
  developer-only Python 3 standard-library scripts `scripts/verify_release.py`,
  `scripts/bench_authorize.py`, and `scripts/bench_report.py` with unittest
  tests under `scripts/`; merged PR #73 includes the three TCP-session fixture
  setup regression tests. PR #72 (`413dbf7`), PR #74 (`5115013`), and PR #73
  (`5addf75`) are merged with 28/28 hosted checks each; PR #75 (`57e8f9a`,
  32-bit ARM embedded handle alignment) is merged as `3a14e4b` with 29/29 hosted
  checks; PR #76 (head `2e70490a4387de4a754ac9851f57741808d32977`) is merged as
  `f5fc026` with all 31 hosted checks green. Merged PR #77 adds bounded sparse
  loop scans and pending stream/completion liveness tracking in
  `src/loop/stream_driver/liveness.zig` and
  `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
  with entries in `tests/check-test/layout_test.zig`. Merged PR #78 adds the
  intrusive immediate timer FIFO in `src/loop/timer_fifo.zig` with handle
  reuse/timer fast-path tests in
  `tests/loop-test/{handle_reuse,timer_fastpath}_test.zig` and layout entries;
  merged PR #80 adds executor-backpressure retry/reuse coverage in
  `tests/support.zig` and
  `tests/fs-test/{copy_fixture,copy_hardening_test,fs_event_hardening_test,fs_event_live_cases}.zig`.
  Merged PR #82-#89 add wake-gate tests
  `tests/platform-test/{wake_gate,epoll_wake_gate,io_uring_wake_gate,kqueue_wake_gate,iocp_wake_gate}_test.zig`,
  `tests/perf-test/perf_validator_gate_test.zig`, and comparison unittest
  modules `scripts/test_bench_compare_{release,report,workflow,zix}.py` (116
  Python tests total), with `bench/README.md`, `bench/charts/*.svg`, and
  `.github/workflows/bench-compare.yml`. Merged PR #92 (`82207c0`), #93
  (`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96 (`07c173b`) add the
  RSS capacity/attribution profile, pinned zix harness, Linux epoll persistent
  registration, io_uring slot/cancel polish with optional benchmarks, and
  Priority 1 wake diagnostics/scan fast paths; each recorded 31 checks passed
  and 2 skipped on its final head.
  The Python scripts and
  tests cover manifest
  dependency/path and semver/README/tag/archive/library/installed-metadata
  validation, clean-source package-subset builds without scripts or Python, and
  benchmark authorization/report validation; they are excluded from
  `build.zig.zon` package fetch and not needed to build the library or run
  `zig build test`. Pre-refactor local package/verify-release, matching tag
  verification, Debug/ReleaseSafe (`836 passed, 1 skipped` per mode), and
  pre-commit checks remain historical for the earlier Zig tooling. Original PR
  #74 live `/bench` runs remain historical: manual run `53099543111` on PR #73
  head `cc15924` and issue-comment run `53100384458`; each artifact carries 18
  backend/parity records with zero `failures` (manual artifact
  `bench-results-73-cc159244d1a0b10f7de7b6183736a41c5fd235df`, id
  `18385182946`). Refactored `/bench` run `53107901809` on PR #78 head
  `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
  `comment`, posting artifact `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
  (12 backend and 6 parity records, zero `failures`; workflow evidence only, not
  a parity pass). `0.1.0` is unreleased; release readiness and matching tag
  verification are recorded below, while publication is not claimed.
  The syntactic style scanner in `tests/check-test/style_test.zig` with helpers
  `style_core.zig`, `style_naming.zig`, `style_rules.zig`, and `style_tree.zig`
  scans `build.zig`, `bench/**/*.zig`, `src/**/*.zig`, and `tests/**/*.zig`
  (not `scripts/`) for snake_case file
  names, 120-column lines, 600-line files, declaration/function/parameter/capture
  naming, type-valued PascalCase constants, `<Area>: <behavior>` named test
  strings, forbidden comment markers and builtins, and direct `tests/main.zig`
  aggregation. It requires a written reason comment for empty `catch {}`,
  `catch unreachable`, and literal `while (true)`. Anonymous `test {}` blocks
  remain allowed, and `tests/support.zig` must not contain test blocks. The
  checker is syntactic, not an AST/type or bounds analyzer: type-valued constant
  detection uses declared and repository `type`-returning function names plus
  imported-module path heuristics, so some value paths can pass, and the loop
  rule checks only literal `while (true)` for an adjacent or leading reason
  comment without validating the stated bound or other loop forms.
  `tests/check-test/layout_test.zig` keeps the grouped source layout
  (`src/core/`, `src/loop/`, `src/executor/`, `src/platform/`, `src/stream/`,
  `src/network/`, `src/random/`, `src/process/`), removed flattened paths, and
  the listed stream/TCP/UDP/pipe/TTY/platform, M11 DNS/random, M12
  process/signal, M13 SIMD/perf/check, and M14 stress/parity/validator
  test, source, benchmark (`bench/`), and support helper paths, including
  `tests/tcp-test/accept_queue_test.zig`,
  `tests/contract-test/platform_parity_test.zig`,
  `tests/stress-test/cancellation_close_stress_test.zig`,
  `src/loop/stream_driver/liveness.zig`,
  `src/loop/timer_fifo.zig`,
  `tests/loop-test/{handle_reuse,timer_fastpath}_test.zig`,
  `tests/loop-test/{async_wake_hint,scan_boundary,scan_fastpath,stream_liveness}_test.zig`,
  `scripts/verify_release.py`, `scripts/test_verify_release.py`, and
  `tests/support/tcp_session.zig`, verified. M13 verification at `2f7ff24` and
  M12 verification at `2e9b0b1` are recorded under Local verification evidence. It and
  `tests/check-test/root_surface_test.zig` read repository paths from the
  process working directory; `build.zig` pins test runs to the repository root
  with `setCwd`, so direct runs must match.
- `tests/platform-test/winsock_startup_test.zig` covers the pure Winsock
  startup state machine deterministically: bounded contention without starting,
  signed raw-code magnitude without overflow, failure preserving the raw code
  and returning to uninitialized for retry, and a one-time ready transition.
- Platform and contract tests include deterministic and live Linux cases,
  live Windows IOCP cases locally verified on native Windows x86_64, and
  kqueue cases gated to kqueue targets; io_uring cases skip when not on Linux or when ring
  setup or support is unavailable. CI workflows are configured for native build,
  check, and test on hosted Linux (x86_64 and arm64), macOS (Intel and arm64),
  Windows, and a FreeBSD x86_64 VM, locked Nix checks, and compile-only cross
  build/check on 21 targets including `arm-linux-musleabihf` and riscv64 Linux
  and BSD triples; NetBSD, OpenBSD, and `arm-linux-musleabihf` remain
  compile-only, and DragonFly is not compile-checked because its libc is
  unavailable in the verified toolchain. Combined-tree hosted results at
  `9681053` are recorded under [Local verification evidence](#local-verification-evidence);
  the `macos-15` ARM test job remained queued without a runner and is not
  claimed.

## Local verification evidence

Final merged PR and hosted refresh evidence: merged PR #92 (`82207c0`,
Priority 4 RSS capacity profile and init-memory attribution), #93 (`df271ba`,
pinned zix TCP/UDP comparison harness), #95 (`4a333f3`, persistent Linux epoll
stream registration), #94 (`d811174`, io_uring slot/cancel polish with optional
benchmarks), and #96 (`07c173b`, Priority 1 wake diagnostics and scan fast
paths) each recorded 31 checks passed and 2 skipped on final heads. Run
`53260651276` at `07c173b` passed both `Compare ReleaseFast Benchmarks` and
`Refresh Bench Charts and Summary`, and PR #97 (`a6145b9`, `[skip ci]`) merged
`bench/README.md` and the four charts. Running `python3
scripts/bench_compare/report.py --check` on the downloaded
`bench-compare-07c173be...` artifact reports `bench/README.md` and all four
charts match generated output (36 records: 31 measured, 5 skipped). The final
hosted run used an AMD EPYC 9V74 host; historical run `53169994833` used an
Intel Xeon 6973P-C host, so absolute cross-run differences are not rankings.
Final docs-only integration verification on `a6145b9` with these documentation
edits passed `nix develop --no-update-lock-file -c sh -c 'zig build && zig build
test --summary all'` (`5/5` steps, `1888/1890` tests passed with `2` skipped:
Debug and ReleaseSafe each `944 pass, 1 skip`), `nix develop
--no-update-lock-file -c python3 -m unittest discover -s scripts` (`116` tests
`OK`), `report.py --check` on the downloaded artifact, relative-link and
balanced-fence checks, a 120-column audit, `git diff --check`, and
`pre-commit run --all-files`.

Historical pre-merge local verification of the Priority 1 branch rebased onto
local main `d811174` (which includes merged PR #92-#95: benchmark RSS capacity
profile, pinned zix harness, Linux epoll persistent stream registration, and
io_uring slot/cancel polish with optional-feature benchmarks), later merged as
PR #96, Linux x86_64 Zig 0.17.1 in the pinned Nix shell, passed:
`nix develop --no-update-lock-file -c zig fmt --check .`, `nix develop
--no-update-lock-file -c zig build`, `nix develop --no-update-lock-file -c zig
build check` (library, tests, bench, optional/profile executables, and Linux
diagnostic drivers), both 32-bit Linux checks via `zig build check
-Dtarget=x86-linux-musl` and `zig build check -Dtarget=arm-linux-musleabihf`,
`zig build test --summary all` with Debug `944 pass, 1 skip` and ReleaseSafe
`944 pass, 1 skip` (`1888/1890` passed, 2 skipped), `zig build diagnostics`,
compact diagnostic trials (phase and producer `256/256` on both backends, gate
`20000` rounds, all six controlled variants over 2 rounds on both backends),
`zig build bench -Dbench-optimize=fast -Dbench-section=backends` with all 12
records (six workloads on forced epoll and io_uring) completed with zero
failures, `alloc_calls == 0` post-init, `live_bytes_after_deinit == 0`, and
compact init totals `54,016 B` epoll / `54,088 B` io_uring, and `nix develop
--no-update-lock-file -c python3 -m unittest discover -s scripts` with
`116` tests `OK`. At that pre-merge point, committed `bench/README.md` tables
and charts were still the hosted `d84a213` snapshot; the later PR #97 hosted
refresh is recorded above, and these local runs did not close the Global Parity
Gate. Earlier pre-integration local evidence stays distinct below.

Historical local Priority 1 wake-path follow-up rebased onto main `df271ba`
before the P2/P3 merge (Linux x86_64 Zig 0.17.1 in the pinned Nix shell) passed:
`nix develop --no-update-lock-file -c zig fmt --check .`, `nix develop
--no-update-lock-file -c zig build`, `nix develop
--no-update-lock-file -c zig build check`, `nix develop --no-update-lock-file -c
zig build check -Dtarget=x86-linux-musl`, `nix develop --no-update-lock-file -c
zig build check -Dtarget=arm-linux-musleabihf`, `nix develop
--no-update-lock-file -c zig build test --summary all` with Debug `923 pass, 1
skip` and ReleaseSafe `923 pass, 1 skip` (`1846/1848` tests passed, 2 skipped),
`nix develop --no-update-lock-file -c zig build diagnostics`,
`nix develop --no-update-lock-file -c zig build bench-install
-Dbench-optimize=fast`, compact phase/producer/gate/variant trials, and
separate whole-process `strace` passes recorded in
[bench/perf-wake.md](bench/perf-wake.md). Added coverage proves sparse async
rotation wrap, nonpending peers in the same active word, partial last-word
masking, async delivery state recheck after exposed `begin_close`/`abort_start`
mutation, deterministic `WakeGate.exit_sleep` failed-CAS notification
preservation, empty-poll signal fallback delivery on forced epoll and io_uring,
unsafe blocking-without-watchdog/zero-timeout control rejection, bounded
helper-stall timeouts for every safe control variant on both Linux backends,
guarded diagnostic root opt-in for absent, unrelated, and valid declarations,
and `tempus.async.profiling_enabled == false` in normal builds. Native kqueue,
Windows IOCP, and runtime cross-target suites were not rerun on this Linux host;
the Linux `x86_64`, `x86-linux-musl`, and `arm-linux-musleabihf` compile gates
ran here. Earlier M14, PR, and historical local evidence remains below.

M14 verification at merged PR #76 (head `2e70490a4387de4a754ac9851f57741808d32977`,
squash-merged as `f5fc026`) recorded all 31 hosted checks green; PR #72
`413dbf7`, PR #74 `5115013`, and PR #73 `5addf75` are merged with 28/28 hosted
checks each, and PR #75 `57e8f9a` is merged as `3a14e4b` with 29/29 hosted
checks. The PR #76 hosted checks were `Check Zig Formatting`, `Run Python
Release Tests`, `Run Pre-commit Hooks`, `Run Zig Tests (ubuntu-latest)`,
`Run Zig Tests (ubuntu-24.04-arm)`, `Run Zig Tests (macos-15-intel)`,
`Run Zig Tests (macos-15)`, `Run Zig Tests (windows-latest)`,
`Locked Nix Checks`, `FreeBSD VM Tests (amd64)`, and all 21
`Cross-check <target>` jobs (`x86_64-linux-gnu`, `x86_64-linux-musl`,
`aarch64-linux-gnu`, `aarch64-linux-musl`, `riscv64-linux-gnu`,
`riscv64-linux-musl`, `x86-linux-musl`, `arm-linux-musleabihf`, `x86_64-macos`,
`aarch64-macos`, `x86_64-freebsd`, `aarch64-freebsd`, `riscv64-freebsd`,
`x86_64-netbsd`, `aarch64-netbsd`, `riscv64-netbsd`, `x86_64-openbsd`,
`aarch64-openbsd`, `riscv64-openbsd`, `x86_64-windows`, `aarch64-windows`) in
workflow runs `53106673364` (test) and `53106673365` (lint). Merged PR #78
(`db85413`) recorded 31/31 hosted checks green on the pull request; local
verification recorded 1716/1718 tests with 2 skipped, 21 cross-target checks,
and `zig build bench` with zero failures. Merged PR #79 (`7f44c9a`) recorded
31/31 hosted checks green on the pull request. Merged PR #80 (`83f0a30`)
recorded 31/31 hosted checks green on the pull request; local verification
recorded 1696/1698 tests with 2 skipped and 16 repeated suites. The post-merge
`main` push test run `53113021143` at `83f0a3046e3e98dc36294b51098aa4277f6f1b3a`
also completed successfully.

Merged PR #82 (`be94f67`, wakeup optimization and ReleaseFast comparison plan
in `TODO.md`) recorded passing pull-request test `53121786318` and lint
`53121786255` runs and main push runs `53122007205` / `53122007158`. Merged PR
#83 (`e660e3f`, cache-line-isolated `WakeGate`/`WakeMetrics`/`WakeHint` in
`src/platform/wake_gate.zig`, layout proofs, and
`tests/platform-test/wake_gate_test.zig`) recorded 31/31 pull-request test
`53128288832` and lint `53128288827` runs and main push runs `53128997028` /
`53128997099`. Merged PR #84 (`9eac93c`, Linux epoll/io_uring wake gate,
`WakeMode` in-ring `IORING_OP_READ` wake drain with `POLL_ADD` init-probe
fallback, `src/loop/metrics.zig` wake accounting, and
`tests/platform-test/{epoll,io_uring}_wake_gate_test.zig` plus
`tests/perf-test/perf_validator_gate_test.zig`) recorded 31/31 pull-request test
`53139972824` and lint `53139972831` runs and main push runs `53140775728` /
`53140775634`; its local WSL2 ReleaseSafe `async_wake` measurement is recorded
in [PERFORMANCE.md](PERFORMANCE.md). Merged PR #85 (`c5a50eb`, kqueue/IOCP
WakeGate parity helpers in `src/platform/kqueue/{events,wake}.zig` and
`src/platform/windows/{readiness,wake}.zig`, `metrics()`, and
`tests/platform-test/{kqueue,iocp}_wake_gate_test.zig`) recorded 31/31
pull-request test `53149730858` and lint `53149730801` runs including
`macos-15`, `macos-15-intel`, `FreeBSD VM Tests (amd64)`, and
`windows-latest`, plus main push runs `53150861916` / `53150861904`. Merged PR
#86 (`9fe9fb0`, `-Dbench-optimize=safe|fast` default `safe`, separate
`bench-install`, pinned external harnesses under
`scripts/bench_compare/harnesses/`, and `scripts/test_bench_compare_release.py`)
recorded 31/31 pull-request test `53160164865` and lint `53160164892` runs and
main push runs `53160928597` / `53160928479`. Merged PR #87 (`a724e41`,
`scripts/bench_compare/{records,runner,charts,report}.py`,
`scripts/test_bench_compare_report.py`, `bench/README.md` markers, pure-SVG
`bench/charts/{throughput,latency,rss,syscalls}-chart.svg`, and Linux
`VmHWM` Peak RSS alignment) recorded 31/31 pull-request test `53165946787` and
lint `53165946811` runs and main push runs `53166718574` / `53166718525`.
Merged PR #88 (`3b6e21b`, split-permission `.github/workflows/bench-compare.yml`
and `scripts/test_bench_compare_workflow.py`, 104/104 total Python tests passing
on Windows and Linux, with `.github/workflows/bench.yml` untouched) recorded
31/31 pull-request test `53169232113` and lint `53169232469` runs; feature
branch push run `53169224697` cleanly skipped the default-branch-guarded jobs,
proving the dynamic guard. On merge of PR #88 to `main`, live
`bench-compare.yml` run `53169994833` passed both `Compare ReleaseFast
Benchmarks` (`164649680910`, 2m21s, `strace=True`, 30 validated records, 3
isolated trials) and `Refresh Bench Charts and Summary` (`164650605275`, 9s);
because `main` has review protection and Actions pull-request creation is
disabled, `refresh` fell back to pushing the five refreshed files to
`bench/refresh-charts` and PR #89 (`d84a213`) squash-merged the refreshed
hosted `ubuntu-24.04` charts and summary table onto `main`. Later final run
`53260651276` at `07c173b` passed both `Compare ReleaseFast Benchmarks` and
`Refresh Bench Charts and Summary`; PR #97 (`a6145b9`, `[skip ci]`) merged the
refreshed files, and `report.py --check` on the downloaded artifact confirmed
`bench/README.md` and all four charts match. This is workflow evidence only and
not a parity pass: the Global Parity Gate remains open before M17 and `0.1.0`
remains unreleased.

- Pre-refactor local Linux x86_64 Zig 0.17.1 runs used the earlier Zig release
  tooling and release test suite; their results remain historical. The tree
  uses developer-only Python 3 standard-library scripts under
  `scripts/` with unittest discovery (`python3 -m unittest discover -s scripts`),
  excluded from package fetch; library builds and `zig build test` do not need
  Python. Hosted results for the refactored scripts and workflows are observed
  for merged PR #76 and the refactored `/bench` run recorded below; PR
  #78/#79/#80 pull-request checks are recorded above, and the post-merge `main`
  push test run `53113021143` at `83f0a30` completed successfully.
- Local `zig build test --summary all` historically passed both Debug and
  ReleaseSafe suites (each 836 passed, 1 skipped, 0 failed of 837; 1672/1674
  passed with 2 skipped total) before release tests moved to Python unittest
  modules; those counts include the three TCP-session fixture setup regression
  tests and the earlier release tests. `pre-commit run --all-files`,
  `zig fmt --check .`, and `git diff --check` passed then. `zig build bench`
  exited 0 with validator-backed measurement checks; no new performance result
  or parity claim is made.
- The ARM32 alignment slice in PR #75 (merged as `3a14e4b` with 29/29 hosted
  checks) pins embedded `handle.Handle` fields at offset 0 with `align(16)` in
  `Stream`, `Listener`, `FsEvent`, and poll handles and replaces unchecked
  `@fieldParentPtr` recovery with `@alignCast` and offset-0 helpers
  (`Stream.from_handle`, listener parent casts).
- Original PR #74 live `/bench` workflow runs remain historical: manual run
  `53099543111` (`workflow_dispatch` on `main` `5115013`, PR #73 head
  `cc159244d1a0b10f7de7b6183736a41c5fd235df`) succeeded across all three jobs
  and uploaded artifact `bench-results-73-cc15924...` (id `18385182946`, 3393
  bytes). The artifact carries 18 backend/parity records with zero `failures`;
  its 37 SIMD records include one `regressed` flag (`address16_equal` 0.9632x).
  Issue-comment `/bench` run `53100384458` also succeeded, with its artifact
  carrying 18 backend/parity records and zero `failures`. These results used the
  pre-Python workflow and are workflow evidence for the artifacts only, not a
  parity pass.
- Refactored `/bench` workflow run `53107901809` (issue-comment `/bench` on
  PR #78 head `546c3479d9486ac552c04b01d86ec7ad39834ef6`) passed the
  `authorize`, `bench`, and `comment` jobs and posted a validated artifact link
  to `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6` (artifact id
  `18388529675`, 3377 bytes, 7-day retention). The downloaded artifact carries
  12 backend records and 6 parity records with zero `failures`, plus 37 SIMD
  records with no `regressed` flag. This is workflow evidence for that artifact
  only, not a parity pass.
- Historical Priority 4 RSS local verification (merged as PR #92) on the
  post-PR 8 backlog branch passed
  `zig fmt --check .`, `zig build check`, `zig build test --summary all`
  (1822/1824 tests passed, 2 skipped across Debug and ReleaseSafe), and
  ReleaseFast all-workload backend runs on both forced Linux backends; the
  measurement tables, scope rules, and reproducible commands live in
  [bench/perf-rss.md](bench/perf-rss.md).
- Historical Priority 2 persistent epoll pre-merge local verification (merged
  as PR #95) on the rebased tree preserving `df271ba` passed
  `zig fmt --check .`, `zig build`, `zig build check`,
  `zig build test --summary all` (`1850/1852`, `925` passed and `1` skipped in
  each of Debug and ReleaseSafe), 21 cross-target build/check pairs,
  `zig build bench -Dbench-optimize=fast` on all six workloads and both forced
  Linux backends (combined init `54,016 B` epoll / `54,088 B` io_uring), and
  ReleaseFast `strace -f -qq -c` counts `113`/`65`/`129` for
  `tcp_echo`/`udp_exchange`/`cancellation`; deterministic MOD/DEL fault,
  callback-close, fd-reuse, reclamation, and one-shot coverage live in
  [bench/perf-epoll.md](bench/perf-epoll.md).
- Priority 3 io_uring and optional-feature local verification (merged as PR
  #94) is recorded in [bench/perf-ring.md](bench/perf-ring.md); optional
  multishot/registered paths remain backend-level and disabled by default.
- The M14 gate remains open solely for the M13 Global Parity Gate; performance
  parity and release publication are not claimed, and the M13 parity gaps,
  M14 diagnostic rerun, and hosted ReleaseFast comparison gaps remain open.
  Release readiness and pre-refactor matching tag verification are recorded
  above; version `0.1.0` remains `Unreleased` in `CHANGELOG.md` and no release
  exists. Hosted checks were observed on pull requests through PR #96
  (including PR #92/#93/#94/#95/#96 with 31 checks passed and 2 skipped on final
  heads), the refactored `/bench` run on PR #78, historical live
  `bench-compare` run `53169994833`, and final live `bench-compare` run
  `53260651276` at `07c173b`, with PR #97 (`a6145b9`, `[skip ci]`) merging the
  refreshed charts verified by `report.py --check`; the post-merge `main` push
  test run `53113021143` at `83f0a30` completed successfully, and historical
  local results are not CI evidence.

Combined-tree verification at commit `2f7ff24` (PR #70) covers M13 SIMD
differential tests, comptime layout proofs, hot-path counters, Linux backend
parity tests, and the zero-dependency benchmark suite, with local Linux and
Windows runs and 28/28 hosted PR 70 checks recorded below (including
`macos-15` Apple Silicon ARM64). Combined-tree verification at `2e9b0b1` covers
M12 and earlier work, and `72b3fd6`, `eadaa93`, and `9681053` results are
retained below as historical evidence.

Combined-tree verification with Zig 0.17.1 at commit `2f7ff24` (PR #70):

- Local WSL Linux ext4 LF Zig 0.17.1 passed `zig fmt --check .`,
  `zig build -j3`, `zig build check -j3`, and `zig build test -j3 --summary all`
  with 1618/1620 tests passed and 2 skipped (Debug and ReleaseSafe each 809
  passed, 1 skipped, of 810).
- Local Windows x86_64 Zig 0.17.1 passed `zig build`, `zig build check`, and
  `zig build test --summary all` with 1538/1620 tests passed and 82 skipped
  (each mode 769 passed, 41 skipped, of 810); 2 extra skips per mode (4 total)
  versus CI are host symlink privilege skips.
- PR #70 hosted checks passed 28/28:
  - `Check Zig Formatting` lint run `53029145475` passed.
  - Test run `53029145499`: `Locked Nix Checks` passed (flake check, Zig 0.17.1
    default and musl, `pre-commit run --all-files`, build, static library,
    check, test, and musl target test); all 20 compile-only cross-checks
    including `bench/` passed; `Run Zig Tests (ubuntu-latest)` and
    `Run Zig Tests (ubuntu-24.04-arm)` each reported 1618/1620 passed with 2
    skipped (809 pass, 1 skip per mode); `Run Zig Tests (macos-15)` Apple
    Silicon ARM64 and `Run Zig Tests (macos-15-intel)` each reported 1600/1620
    passed with 20 skipped (800 pass, 10 skip per mode); `Run Zig Tests
    (windows-latest)` reported 1542/1620 passed with 78 skipped (771 pass, 39
    skip per mode); `FreeBSD VM Tests (amd64)` reported 1600/1620 passed with
    20 skipped (800 pass, 10 skip per mode).
- M13 measured benchmark evidence is recorded in
  [PERFORMANCE.md](PERFORMANCE.md): SIMD scalar-vs-AVX2 speedups, Linux forced
  epoll-vs-io_uring metrics with zero post-init Tempus allocations and
  `live_bytes_after_deinit=0`, and external libxev/zio.ev comparison rows with
  open parity gaps (external throughput/latency on `async_wake`,
  `udp_exchange`, `cancellation`, `tcp_echo` vs libxev, `timer_churn` and
  `close_drain` vs `zio.ev`, approximately 1.07-1.12x peak RSS, and unavailable
  external `strace` syscall counts).

Historical combined-tree verification with Zig 0.17.1 at commit `2e9b0b1`
(superseded by `2f7ff24`, retained for M12 evidence):

- Local WSL Linux ext4 LF checkout in the pinned Nix shell passed
  `zig fmt --check .`, `zig build -j3`, `zig build check -j3`,
  `zig build test -j3 --summary all`, and `pre-commit run --all-files`. Debug
  and ReleaseSafe each reported 772 passed and 1 skipped (773 total; 1544/1546,
  2 skipped).
- Local Windows x86_64 (Zig 0.17.1) passed `zig build`, `zig build check`, and
  `zig build test --summary all`; Debug and ReleaseSafe each reported 732 passed
  and 41 skipped (773 total).
- PR 65 hosted checks at `2e9b0b1` passed 27/28 checks at observation:
  - Lint run `52977681023`: `Check Zig Formatting` passed.
  - Test run `52977680992`: all 20 compile-only cross-checks passed and
    `Locked Nix Checks` passed; `Run Zig Tests (ubuntu-latest)` and
    `Run Zig Tests (ubuntu-24.04-arm)` each reported 772 passed and 1 skipped
    per mode (773 total); `Run Zig Tests (windows-latest)` reported 734 passed
    and 39 skipped per mode (773 total); `Run Zig Tests (macos-15-intel)` and
    `FreeBSD VM Tests (amd64)` each reported 763 passed and 10 skipped per mode
    (773 total).
  - `Run Zig Tests (macos-15)` ARM (`164028893615`) remained queued without a
    runner at observation and is not claimed.

Historical combined-tree verification with Zig 0.17.1 at commit `72b3fd6`
(superseded by `2e9b0b1`):

- Local WSL Linux ext4 LF checkout in the pinned Nix shell passed
  `zig fmt --check .`, `zig build -j3`, `zig build check -j3`, and
  `zig build test -j3 --summary all`; a fresh Linux run reported 760 passed and
  1 skipped in each mode (Debug and ReleaseSafe). `pre-commit run --all-files`
  passed.
- Local Windows x86_64 verification reported 720 passed and 41 skipped in each
  mode (Debug and ReleaseSafe).
- PR 65 hosted checks at `72b3fd6` passed 27/28 checks at observation: `lint`
  run `52971746098` succeeded; `test` run `52971746219` included 20 successful
  cross-target checks and Locked Nix Checks. Ubuntu x86_64 and Ubuntu ARM each
  reported 760 passed and 1 skipped per mode, Windows reported 722 passed and 39
  skipped per mode, and macOS Intel and FreeBSD amd64 each reported 751 passed
  and 10 skipped per mode. The `macos-15` ARM test job remained queued without a
  runner at observation and its runtime is not claimed.
- `72b3fd6` resolved the `eadaa93` hosted regressions. The earlier `eadaa93`
  local results are retained below as historical evidence.

Historical local M12 verification with Zig 0.17.1 at commit `eadaa93`
(superseded by `72b3fd6` and `2e9b0b1`):

- WSL ext4 LF checkout in the Nix shell passed `zig fmt --check .`,
  `zig build -j3`, `zig build check -j3`, and
  `zig build test -j3 --summary all`; `tempus-test-debug` and
  `tempus-test-safe` each reported 746 passed and 1 skipped.
  `pre-commit run --all-files` passed.
- Native Windows x86_64 verification reported 706 passed and 41 skipped in each
  suite (Debug and ReleaseSafe).
- Hosted GitHub Actions run `52965583350` on `eadaa93` had failures in the
  `x86-linux-musl` atomic and `macos-15-intel` immediate child exit cases;
  `72b3fd6` resolved these regressions.

Combined-tree verification with Zig 0.17.1 at commit `9681053` (the entries
below it are retained as historical evidence from earlier commits):

- Local WSL Linux Nix gate passed: `git diff --check`, `zig fmt --check .`,
  `zig build`, `zig build check`, `pre-commit run --all-files`,
  `nix flake check --no-build --no-update-lock-file`, and
  `zig build test --summary all`. The test summary reported 1326/1328 passed
  (2 skipped): `tempus-test-debug` 663 passed, 1 skipped, 0 failed (664 total)
  and `tempus-test-safe` 663 passed, 1 skipped, 0 failed (664 total).
- Hosted GitHub Actions run `52817360535` on `9681053` passed 26/27 jobs; the
  `Run Zig Tests (macos-15)` ARM job remained queued without a runner and is
  not claimed.
  - `windows-latest`: Debug reported 625 passed, 39 skipped, 0 failed (664
    total); ReleaseSafe reported 625 passed, 39 skipped, 0 failed (664 total).
    Only the 39 target-gated non-Windows tests skipped; all M10
    tree/symlink/junction/watcher/transfer and M11 DNS/random Windows tests ran
    and passed.
  - `ubuntu-latest` (x86_64) and `ubuntu-24.04-arm`: Debug and ReleaseSafe each
    reported 663 passed, 1 skipped, 0 failed (664 total).
  - `macos-15-intel` and `FreeBSD VM Tests (amd64)`: Debug and ReleaseSafe each
    reported 654 passed, 10 skipped, 0 failed (664 total).
  - `Locked Nix Checks` and all 20 compile-only cross-target checks passed,
    including `aarch64-macos`, `x86-linux-musl`, `aarch64-windows`, and
    FreeBSD/NetBSD/OpenBSD/Linux x86_64/arm64/riscv64 targets.

Native Windows x86_64 verification with Zig 0.17.1 at commit `d7e2e76`:

- `zig build test --summary all` succeeded in 5/5 steps with 1056/1134 tests
  passed (78 skipped); `tempus-test-debug` and `tempus-test-safe` each reported
  528 passed, 39 skipped, 0 failed (567 total).
- Direct reruns of the Debug and ReleaseSafe test executables matched, each
  ending in `528 passed; 39 skipped; 0 failed.`

The 39 skips per suite are target-gated cases: 25 TCP POSIX/readiness/ring
cases, 13 UDP deterministic/ring cases, and one POSIX TTY ioctl-bit case. Guarded
non-Windows scenarios (POSIX pipe/TTY paths, Linux-only `fs_plan` cases, and
Linux/kqueue live `fs_poll` cases) return without executing and still report OK
in the Zig test log; they are not Windows coverage. Windows coverage in this run includes IOCP
named-pipe adoption, EOF and broken-write raw codes, cancellation, close drain,
and synchronous-handle rejection in `iocp_pipe_test.zig` and
`iocp_binding_test.zig`; TTY named-pipe rejection plus hermetic console
substitute and bounds conversion without a physical console; filesystem
baseline requests in temporary files, admission and worker-path planning,
deterministic `FsPoll` registry behavior, and IOCP `fs_poll_start` returning
`NotSupported`. POSIX pipe, PTY, epoll, io_uring, and kqueue runtime behavior is
not claimed from this run, and no CI result is asserted.

Local Linux `fs_event` verification with Zig 0.17.1 at commit `6cfb1b6`:

- `zig build test --summary all` succeeded in 5/5 steps with 1216/1218 tests
  passed (2 skipped); `tempus-test-debug` and `tempus-test-safe` each reported
  608 passed, 1 skipped, 0 failed (609 total). Coverage includes deterministic
  `FakeFsEventBackend` delivery/rearm/overflow/failure/stale-token/cancel/close
  cases, cancel-retry readiness cleanup, async executor path-preparation offload
  and backpressure, pending-start stop/close drain races, hard rearm and
  next-event failure raw codes, cancel completion races, Linux prepare and
  registration failure raw errno preservation, and live Linux epoll and
  io_uring temporary-directory delivery, rearm, stop, cancellation, and close
  drain. The kqueue vnode fault-config/retry-cleanup and raw errno
  registration-failure tests and Windows IOCP slot-restore and raw bind-failure
  regression tests are target-gated and not claimed from this Linux run.
  `zig fmt --check .`, `zig build`, `zig build check`, and
  `pre-commit run --all-files` passed.
- Local cross-target `zig build check -Dtarget=<target>` passed in this pass for
  `x86_64-linux-gnu`, `x86_64-linux-musl`, `aarch64-linux-gnu`,
  `riscv64-linux-gnu`, `x86_64-macos`, `aarch64-macos`, `x86_64-freebsd`,
  `aarch64-freebsd`, `x86_64-netbsd`, `x86_64-openbsd`, `x86_64-windows`, and
  `aarch64-windows`. Kqueue and Windows native runtime suites remain gated to
  native targets; 32-bit `x86-linux-musl` was not rerun in this pass.

Local Windows M10 coverage verification with Zig 0.17.1 on baseline `a4b1fbd`
(Windows 11 x86_64, host without symlink creation privilege):

- Baseline evidence for `a4b1fbd` was 568 passed, 41 skipped, 0 failed (609
  total) per suite in Debug and ReleaseSafe; a direct unmodified Debug rerun
  ended in `568 passed; 41 skipped; 0 failed.`
- After splitting non-symlink assertions from the symlink fixtures,
  `zig build test --summary all` succeeded in 5/5 steps with 1140/1222 tests
  passed (82 skipped), 570/611 per suite; `tempus-test-debug` and
  `tempus-test-safe` each reported 570 passed, 41 skipped, 0 failed (611 total),
  and direct reruns matched.
- The always-running regular-file realpath capacity/prefix and raw missing-path
  readlink/realpath cases in `tests/fs-test/fs_tree_test.zig`, plus the
  regular-file realpath capacity-prefix, raw missing-path readlink/realpath/walk,
  and trailing-separator walk cases in `tests/fs-test/tree_hardening_test.zig`,
  passed on this Windows host.
- Observed Windows runtime coverage also includes live directory delivery and
  close drain in `fs_event_test.zig`, IOCP fs_event rearm slot reopen and raw
  bind-failure checks in `iocp_fs_event_test.zig`, and copyfile/sendfile
  success, bounds, cancellation/shutdown drain, raw OS errors, Windows
  file-info failure, and transfer decoding in the copy tests.
- The 41 skips per suite are 39 target-gated cases (25 TCP, 13 UDP, one POSIX
  TTY ioctl-bit) plus the two isolated symlink tests that skip because symlink
  creation returned access denied. Symlink readlink/realpath resolution and
  directory-link walk assertions were not exercised on this host and are not
  claimed here; POSIX behavior, guarded non-Windows or symlink branches, and
  Linux-only forced-ring copy cases are not claimed from this Windows run, and
  no CI result is asserted.

M11 standalone verification with Zig 0.17.1 on tree `e9dab433` (based on `a4b1fbd`):

- `zig build test --summary all` passed with zero failures. Debug and ReleaseSafe
  on Windows each reported 583 passed, 41 skipped, 0 failed (624 total). Debug
  and ReleaseSafe on Linux Nix each reported 623 passed, 1 skipped, 0 failed
  (624 total).
- The standalone tree includes the M11 deterministic seam, native DNS mapping
  and conversion, lifecycle/cancel/drain, entropy, surface, and Linux native
  termios coverage described above. Later combined-tree entries cover hosted
  runner and cross-target results; kqueue runtime and cross-target results were
  not claimed from that standalone pass.

## Red-green loop

For every implementation, feature, or bug fix, specify first a deterministic
failing test for the intended reason, then make the minimal change, then refactor
and rerun. Steps:

1. Write the smallest deterministic test that fails for the intended reason.
   Run it and confirm the failure is the missing behavior, not a setup error.
2. Make the minimal change that addresses that failure. Do not fix adjacent
   problems in the same step.
3. Refactor only with the suite green, then rerun the focused test and the full
   suite. Keep Debug and ReleaseSafe green.
4. No implementation, feature, or bug fix lands before its failing test.

## Linux io_uring scenarios

- Use Zig 0.17.1 `std.os.linux.IoUring` only, no liburing. OS selection is
  comptime and backend selection is per loop at init. Deterministic tests cover
  the denied auto-selection path (setup or opcode probe unavailable/blocked)
  falling back to epoll/eventfd, the available ring path, propagation of
  resource/unexpected errors, and forced ring or epoll overrides. An explicitly
  forced ring is a typed failure when unavailable, never a fallback. No live
  backend switch or request replay is expected.
- For every cancel-vs-target race, test both orders: cancel observed before the
  target CQE, and target CQE observed before cancel. In each order assert
  exactly one terminal callback, caller storage stable until the terminal target
  CQE, and no early release.
- Multishot tests: deliver an `IORING_CQE_F_MORE` completion followed by a
  terminal CQE (success or error) and assert `F_MORE` means "more completions
  may follow", not terminal. `F_MORE` does not defer individual user results to
  the terminal subscription CQE: drive an internal subscription feeding separate
  one-shot requests, assert each accepted request gets exactly one deferred
  callback on the loop, and deliver earlier results while the subscription stays
  armed. Track the subscription until its terminal CQE and drop stale
  generations deterministically without affecting the live operation.
- Buffer reuse tests: cancel or complete a read/write and assert the caller
  buffer stays borrowed until the terminal CQE; only after the callback may the
  caller mutate or reuse it, including across a multishot `F_MORE` sequence
  ending in error. Kernel-written read destinations may change before the
  callback; only caller mutation or reuse is forbidden until then. Re-provide
  provided buffers only after both kernel and consumer release them. Add a CQ
  pressure case with multiple CQEs per SQE and reserved room for cancel
  completions.
- Cover bounded SQ/CQ batching, fair drain, and backpressure with manual gates.
  Keep optional registered files/buffers and multishot behind opt-in,
  capability-gated switches disabled by default; no test assumes a kernel
  version. Performance comparisons belong in [PERFORMANCE.md](PERFORMANCE.md).

## BSD/macOS kqueue and Windows IOCP scenarios

- kqueue tests use real kqueue descriptors on macOS and BSD only, covering pipe
  readability and hangup, `EVFILT_USER` wake coalescing, wake-before-readiness
  ordering, cross-thread wake of a null poll, one-shot rearm and oneshot-to-level
  update, transactional multi-filter update rollback, duplicate token rejection
  including pending cancels, deferred cancellation, flush-before-cancel preserving
  an already ready target across a one-event batch with unrelated readiness kept,
  multi-filter socket merging during cancellation across bounded batches without
  stale duplicates, injected add/delete fault rollback with generation advance
  and retained ready events, stale generation rejection, bounded slots/batches,
  explicit loop cancellation delivering target then cancel callbacks before close,
  retained close draining without an extra poll or duplicate flush, and close-drain
  callback ordering. Tests drain pipe data before asserting level readiness is
  clear. Tests never read from a pipe write end. On non-kqueue targets the tests
  compile out without claims; native macOS and FreeBSD VM CI jobs are configured
  to run them, while NetBSD and OpenBSD remain compile-only and DragonFly is not
  compile-checked because its libc is unavailable in the verified toolchain.
  Kqueue user data
  keeps the full generation on 64-bit targets; 32-bit kqueue targets return
  `NotSupported`.
- IOCP tests run on Windows only, covering `PostQueuedCompletionStatus` wake,
  timeouts, distinct HANDLE and SOCKET wrappers with caller-owned BoundHandle and
  BoundSocket binding records, `NotSupported` for readiness registration,
  named-pipe overlapped read/write completion, live loopback socket overlapped
  send/receive and cancel, repeated bind through the same wrapper, real pipe and
  socket handles bound by one backend rejected by another before acceptance,
  same-port different-key rejection, deterministic raw handle value reuse with a
  fresh wrapper binding and repeated I/O, pre-bind rejected duplicate or
  capacity-full submissions leaving a wrapper unbound and rebindable by another
  backend, wrapper close success and failure reporting, invalidation after
  close with fresh wrapper binding for a new lifetime,
  `CancelIoEx` with the matching completion record, completion-before-cancel slot
  retention, raw Win32 code mapping including 995 to `Canceled` through the loop
  and direct `event_result` mapping of 10004 (`WSAEINTR`) to `Interrupted`,
  bounded slots/batches and capacity `QueueFull`, retained
  unprocessed packets across `QueueFull` retry with normal `run_now`, explicit
  loop cancellation with both callbacks before release, and loop close-drain
  order. The overlapped slot and caller buffer stay live until the matching
  packet arrives.
- Loop contract tests cover explicit operation cancellation with a distinct
  caller-owned cancel request, target-then-cancel callback ordering, ready-target
  and post-cancel races, Linux epoll canceling already ready target readiness
  while kqueue preserves it, completion-capacity bounds, atomic completion
  reservation with concurrent posting contention and `finish_token` error
  rollback, backend cancel retry, raw `ECANCELED`/995 preservation through the
  loop, and retained ready-event batches on fake and real backends drained by
  repeated normal `run_now` without manual `splice_batch` or extra poll for
  single and paired target/cancel events, including retained close, release, and
  raw OS error mapping without busy waiting.
- Loop write operation tests in `tests/loop-test/ops_write_test.zig` use the
  deterministic `tests/support/ops_write_backend.zig` fixture to prove const
  buffer, descriptor, offset, and terminal CQE progress plumbing, raw OS
  failure preservation, reservation abort and retry, explicit cancellation and
  close drain, terminal-CQE-over-cancel races, and read-only backends returning
  `NotSupported` before acceptance. `tests/platform-test/io_uring_ops_test.zig`
  adds live Linux io_uring regular-file writes at nonzero offsets plus raw
  failure codes, and `tests/contract-test/platform_hardening_live_test.zig`
  proves forced epoll rejects direct writes before acceptance.
- Handle-less file operation tests in `tests/loop-test/standalone_ops_test.zig`
  cover standalone read/write terminal CQEs, duplicate request rejection,
  rejected operation rollback with unchanged pending accounting, standalone
  target/cancel completion, rejected cancel rollback, mismatched handle
  rejection in both directions, handle-required `watch_fd` validation with
  bound watcher drain, and closing-handle validation; the loop-level live Linux
  regular-file test also exercises standalone read and write requests.
- `tests/loop-test/ops_admission_test.zig` proves standalone requests reject
  foreign-loop operations without mutating loop B, ownership survives operation
  rollback and cancellation before clearing for reuse, explicit submission
  rollback releases ownership, and pending standalone or bound cancel requests
  reject new operations and watcher admission until completion clears the slot.

## Filesystem baseline scenarios

- `tests/fs-test/fs_test.zig` covers real temporary-file open, write, read,
  stat, access, chmod, chown where supported, utime, hard link, mkdir, rename,
  unlink, and close; offset writes and reads; raw POSIX/Windows error domains;
  `BufferTooSmall`; zero-inline callbacks; and validation of paths, options,
  timestamps, files, offsets, and callback-free requests before submission.
- `tests/fs-test/fs_plan_test.zig` proves Linux forced epoll plans worker reads
  and writes while forced io_uring plans direct terminal-CQE reads and writes,
  direct op-slot rollback and retry with no fallback, deferred-worker
  cancellation and executor backpressure, gated result-storage borrowing with
  loop-thread completion callbacks, shutdown drain as `Canceled`, and direct
  ring active cancellation reporting `Busy` then explicit `Canceled`.
  `tests/fs-test/fs_admission_test.zig` proves executor/loop ownership checks,
  deterministic cancel between submit and activate without rejection plus
  pending callbacks, admitted completion, and rollback without callback. Mode
  and platform validation tests reject out-of-range permission bits before
  submission and on direct platform helpers; native Windows tests probe
  read/write/execute ACL access and read-only write denial.
  `tests/fs-test/fs_poll_update_test.zig` proves transactional update failures
  preserve old interest across delivered rearm rejection and one-shot cancel
  recovery with fresh generations, duplicate active descriptors across Poll and
  FsPoll return `AlreadyExists` before backend side effects, and stop/close
  releases descriptors for reuse on deterministic fake, live Linux epoll and
  io_uring, and native-gated kqueue paths.
  `tests/fs-test/fs_poll_test.zig` proves descriptor readiness, interest update,
  stop, stale-token rejection, no inline callback, one-shot cancel retry and
  async close drain, bounded registry/handle capacity, borrowed-fd retention,
  root exports with `.fs_poll` kind, deterministic fake behavior, live Linux
  epoll/io_uring pipe readiness, native-gated kqueue readiness, and explicit
  Windows IOCP `NotSupported`; path polling is intentionally absent.
- `tests/fs-test/fs_event_test.zig` proves native `fs_event` watch delivery,
  rearm retry, overflow and failure flags, stop/restart stale-token rejection,
  asynchronous cancel retry and close drain ordering, bounded caller buffer/path
  validation, completions-phase callback delivery, and `NotSupported`/capability
  differences with deterministic `FakeFsEventBackend` plus native-gated
  temporary-directory epoll, io_uring, kqueue, and Windows cases.
- `tests/fs-test/fs_event_hardening_test.zig` and the native-gated platform
  fs_event tests prove executor path preparation offload, loop-completion
  registration, bounded executor backpressure, stop/close drain of pending starts,
  start/rearm/next-event failure delivery with raw OS codes, retry exhaustion,
  cancel completion races, terminal revocation and `finish_terminal` cleanup,
  strictly mapped inotify flags (no spurious empty-flag events when terminal
  records carry unmapped bits such as `IN_ISDIR`), Linux prepare errno
  preservation, kqueue vnode fault configuration and retry cleanup, Windows IOCP
  rearm slot reopen/restore, `max_transfer_len` validation, and overflow-safe
  `FILE_NOTIFY_INFORMATION` parsing. M10 copy/transfer cases in
  `copy_test.zig`, `copy_hardening_test.zig`, `direct_cases.zig`, and
  `live_cases.zig` with `copy_fixture.zig` prove preselected direct ring
  `sendfile` alternating read/write chunks when ring read/write is supported,
  worker-plan fallback selected before submission with no replay, cooperative
  worker cancellation, coherent monotonic 64-bit `Progress` safe on 32-bit
  targets such as `x86-linux-musl`, copyfile/sendfile bounds and aliases, and
  raw failure codes. Tree cases with `fs_tree_fixture.zig` and
  `fs_tree_seams.zig` prove Windows final path prefix preservation, long paths
  and split UTF-16 surrogate boundary conversion, strict reparse record
  length/unit validation, Linux dirent validation, and junction
  readlink/realpath, walk non-descent, copyfile alias rejection, and cleanup.

## Work, executor, and concurrency scenarios

- `tests/work-test/work_test.zig` covers generic work requests, result and error
  delivery, cancellation outcomes, close drain, and loop-thread callbacks.
- `tests/executor-test/` covers executor lifecycle, slot-state transitions,
  configuration validation, inline deferred completion, bounded slots, posting,
  shutdown, and backpressure; `tests/loop-test/ops_rollback_test.zig` covers
  submitted-request rollback and cancel-publish helpers.
- `tests/concurrency-test/` covers pinned `std.Io.async` inline deferral,
  `.limited(1)` overload backpressure and retry, cancellation races and fixed-seed
  replay, and live OS-backend executor poller wake using the `DeferredIo` and
  `GatedIo` fixtures.

## Observer, async, and timer scenarios

- `tests/observers-test/observers_test.zig` covers idle, prepare, check, and poll
  phase order, bounded fair budgets, start/stop/close lifecycle, timer rearm order
  with callback mutation rechecks, poll registration only while started, stale
  token rejection, and peer close/stop mutation skipping. Linux epoll and io_uring
  live poll readiness and close-drain cases are present.
- `tests/observers-test/observers_oneshot_test.zig` covers one-shot poll rearm
  after readiness, stale stop-event rejection, active idle timeout zeroing, poll
  and operation token namespace separation, accepted cancel timeout behavior, and
  close waiting for cancel retry before the close callback.
- `tests/observers-test/observers_rearm_test.zig` covers one-shot rearm
  `QueueFull` recovery through `poll_start`, persistent `update_fd` retry,
  exhausted rearm rollback to recoverable idle or pending-op retained
  registration, cancel-before-new-token updates, busy `poll_stop` retention, and
  double close during one-shot cancel drain.
- `tests/observers-test/observers_platform_test.zig` covers kqueue pipe readiness
  and close drain, plus Windows IOCP `poll_start` returning `error.NotSupported`.
- `tests/async-test/async_test.zig` covers send coalescing and deferral, reentrant
  next-turn delivery, `async_batch_max` validation and fair snapshots, retained
  pending timeout zeroing, typed `Closing`/`Busy`/`QueueFull` send outcomes,
  stop/close rejecting sends without callbacks, peer mutation skipping, close
  waiting for in-flight senders, and gated live wake tests for Linux epoll/io_uring,
  kqueue, and Windows IOCP.
- `tests/async-test/async_race_test.zig` uses `BlockingWakeBackend` and manual
  gates for blocking-run backlog delivery, stop/close drain with in-flight senders,
  final-sender wake to a blocked loop, fixed-gate concurrent send linearization,
  close contention, abort state restoration, atomic close-progress snapshots, and
  async snapshot delivery state rechecks after a peer callback calls `abort_start`.
- `tests/loop-test/scan_fastpath_test.zig` covers sparse multiword async
  rotation, wrap across word boundaries with a partial budget, nonpending peers
  skipped without consuming budget, and partial last-word masking.
- `tests/platform-test/wake_gate_test.zig` covers the pure transition table,
  atomic coalescing, notification preservation, layout proofs, contention, and
  the deterministic `exit_sleep` failed-CAS race preserving a racing notification.
- `tests/perf-test/workload_core_helpers.zig` with
  `tests/perf-test/linux_async_controls_test.zig` covers controlled `async_wake`
  variant rejection for blocking-without-watchdog and zero timeouts, safe
  bounded watchdog-free profiling variants, and bounded helper-stall timeouts on
  forced epoll and io_uring.

## Stream core scenarios

- `tests/stream-test/stream_test.zig`,
  `tests/stream-test/cancel_race_test.zig`, and
  `tests/stream-test/write_progress_test.zig` drive the generic
  `src/stream/stream.zig` core and `src/stream/admission.zig` helper through
  `FakeStreamTransportState`/`Transport`, `tests/support/stream_transport.zig`,
  and `tests/support/stream_fixture.zig`, without wall-clock or OS descriptor
  dependence. `cancel_race_test.zig` also has one direct-backend adapter case
  that adopts a freshly created real socket so production socket-adoption
  validation is exercised while partial completion is injected deterministically;
  its terminal synthetic `Canceled` result asserts `OsDomain.none` value 0.
  That adapter reuses the concrete unsupported hook stubs from
  `tests/support/stream_stubs.zig` via `support.UnsupportedStreamBackend`.
  Tests run in Debug and ReleaseSafe.
- `tests/tcp-test/stream_capability_test.zig` uses deterministic probe overrides
  to prove ring core selection is separate from per-kind
  accept/connect/send/recv/sendmsg/recvmsg capabilities, missing kinds return
  `NotSupported` without staging SQEs, and a
  selected ring missing a kind uses ring readiness before acceptance.
  `tests/tcp-test/stream_fallback_test.zig` proves per-kind capability gaps and
  accept fallback through the deterministic `FakeStreamBackend` and connected
  `socket_pair.zig`, with no replay and exactly one completion even after stale
  readiness injection, the local backpressure pair stays blocked until peer
  drain, plus repeated blocked readiness attempts that stay pending and rearm
  until the peer drains before one cumulative progress completion.
  `tests/tcp-test/stream_teardown_test.zig` proves finish
  and rearm failures propagate and roll back for retry, close retries shared
  wait cleanup before ordering callbacks, synthetic readiness cancellation
  reports no raw OS code, setup failure before and after adoption closes both
  endpoints and drains loop state without leaks, and token/generation reuse
  stays isolated.
  `tests/tcp-test/token_routing_test.zig` proves observer, core
  operation, direct stream-slot, and stream-wait tokens use disjoint namespace
  bits and generation masks; forged namespace combinations and stale
  generations route to no owner. `tests/tcp-test/tcp_test.zig` proves loopback
  lifecycle and backend-dependent cancellation codes: epoll/kqueue readiness
  close drain leaves `OsDomain.none` value 0, io_uring preserves POSIX
  `ECANCELED`, and IOCP preserves 995. `tests/tcp-test/tcp_refusal_test.zig`
  proves refused connects preserve typed `ConnectionRefused` with the raw OS
  code.
  `tests/platform-test/socket_test.zig` proves accepted POSIX sockets set
  `SO_NOSIGPIPE` where available, peer-close sends become typed errors,
  `from_raw` and stream adoption configure descriptors, socket option setup
  failures preserve typed errors plus raw errno, UDP configure/local-endpoint
  failures capture raw errno across cleanup and clear on validation or success,
  and oversized listen backlogs
  reject with `InvalidArgument`; `tests/platform-test/iocp_stream_test.zig`
  proves Windows invalid connect length/accept state/extension failure leave
  wrappers unbound and rebindable, canceled accept retains slot and socket until
  the completion packet, and close during connect waits for the packet before
  invalidating the socket.
- Cases prove one active read at a time, read start-failure rollback without a
  callback, deferred loop-thread completion, partial-progress results, EOF
  distinct from typed errors with preserved raw OS codes, invalid completion
  bounds, and read reentrancy.
- Write cases prove FIFO start order, caller-configured `write_queue_max`
  backpressure returning `QueueFull` without data loss, immediate and queued
  start-failure paths, borrowed buffer stability through partial progress and
  cancellation, and reentrant submission behind existing queued writes. Late
  partial progress after an accepted cancel settles once as `Canceled` while
  retaining the accepted prefix amount and never resubmits the suffix.
- Partial-write cases prove the FIFO head stays active, only the unsent suffix
  is resubmitted without replay, one deferred callback reports cumulative
  terminal progress, zero progress is rejected without spinning, queued writes
  and shutdown wait for the full suffix to settle, failure and cancellation
  retain the accepted prefix amount and raw error, a distinct next request may
  be submitted reentrantly from a callback while the same request is reusable
  only after its callback returns, close drains active suffix retries before its
  once-only callback, and byte-at-a-time retries remain bounded.
- Admission and cancel-race cases prove a cancel winning between submit and
  activate/enqueue hands off one Canceled callback for read, write, and
  shutdown; accepted transport cancellation stops suffix resubmission while
  progress still arrives; direct-backend late partial completion settles once as
  `Canceled` over a real adopted socket while retaining the prefix and reporting
  no raw OS code; callback `is_canceled()` is true for queued and active
  cancellation across all request types; activation contention retries without
  assertions; and close cancellation contention or failure leaves the stream
  open and retryable.
- Shutdown cases prove queued shutdown waits for writes, duplicate shutdown
  returns `Busy`, writes after shutdown are rejected, queued shutdown cancel
  reopens writes, active shutdown cancellation reports `Busy`/`Canceled`, and
  shutdown start failures roll back immediately or settle accepted work once.
- Cancellation and saturation cases prove queued requests settle as `Canceled`,
  active transport cancellation preserves the borrowed buffer until its callback,
  synthetic cancellations without a backend completion report `OsDomain.none`
  value 0 while explicit `loop.cancel_operation` and backend-reported cancel
  paths preserve raw `ECANCELED`/995 codes, transport cancel errors leave active
  work untouched, completed/not-submitted
  outcomes are state-consistent, foreign requests are rejected, full completion
  queues retain stream completions without retrying already attempted transport
  starts, and draining the queue delivers each retained callback exactly once.
- Close cases prove close rejects new work, cancels queued requests with
  callbacks before the close callback, drains active work asynchronously,
  closes the transport exactly once in the close phase (including adopted
  handle release ordering), supports close from callbacks, and leaves no live
  loop state.

## Pipe and TTY scenarios

- `tests/pipe-test/pipe_test.zig` covers anonymous pipe descriptor adoption and
  nonblocking configuration, read/write progress, EOF distinct from errors,
  bounded write queue `QueueFull` without loss, active read/write cancellation
  with synthetic `Canceled`, close drain with exactly-once completion and close
  callbacks, descriptor close-once verification, Unix socket half-close shutdown
  preserving the read side, anonymous-end half-close and wrong-direction
  `NotSupported`/`InvalidArgument`, broken-write `BrokenPipe` with raw `EPIPE`
  and no process SIGPIPE termination, and forced epoll plus io_uring readiness
  rearm without replay.
  `tests/pipe-test/readiness_test.zig` covers partial-write readiness suffix
  resumption, shutdown queued behind writes, close drain of an active blocked
  write, and rejection of pipe-only hooks without socket stream hooks.
  `tests/pipe-test/sigpipe_test.zig` proves a preblocked pending Linux SIGPIPE
  is preserved, newly generated SIGPIPE is consumed, and the thread mask is
  restored to its prior state. Windows named pipe adoption, exact EOF OS code,
  a broken write whose synchronous or deferred completion is reported by Windows
  with the raw code preserved, active cancellation, close drain, shutdown
  `NotSupported`, and synchronous anonymous handle rejection live in
  `tests/platform-test/iocp_pipe_test.zig` and `iocp_binding_test.zig`.
- `tests/tty-test/tty_test.zig` uses hermetic POSIX pseudo-terminals where
  supported for real terminal read/write, raw and cooked termios mode round
  trips, native Linux kernel termios controls under libc linkage (bounded `EINTR`
  retries; the libc userspace struct layout is not used), split query/resize
  capability assertions, window-size controls where
  supported, active read cancellation, close drain, and explicit shutdown
  `NotSupported`; non-terminal descriptors report no capabilities and return
  `NotSupported` for mode and window controls and adoption. High-bit POSIX ioctl
  request bits are preserved through the libc argument conversion. Windows
  coverage uses an isolated overlapped named-pipe handle with a console
  substitute to prove positive capability queries and async stream rejection,
  named pipes for non-console rejection, and pure console mode and signed
  window-bound conversion, without requiring a host console. Native console
  struct ABI assertions live in `src/platform/windows/pipe.zig`.
- Pipe and TTY tests print no host-dependent output, bound every wait, and keep
  callback storage caller-owned through cancellation and close drain.
- M12 process and signal tests print no host-dependent output, bound every wait,
  use only self-owned children and loop-targeted self signals, restore any test
  signal mask or pending signal in cleanup, and keep callback storage
  caller-owned through cancellation and close drain. Combined-tree verification
  at `2e9b0b1` is recorded under Local verification evidence.

## DNS and OS entropy scenarios

M11 implementation tests exist and are wired into `tests/main.zig`. Combined-tree
local and hosted results at `9681053` are recorded under local verification
evidence above; the earlier standalone Windows and Linux Nix results are kept
there as historical evidence.

- `tests/dns-test/dns_platform_test.zig` proves native numeric IPv4/IPv6
  `getaddrinfo`/`getnameinfo` round trips on POSIX and Windows, synchronous
  validation rejections (`InvalidArgument`, `BufferTooSmall`) with no callback,
  raw POSIX/WSA typed and raw-code mapping for invalid numeric hosts and
  EAI/WSA error families including `EAI_SYSTEM` captured errno, signed EAI raw
  bits, and Windows 8/10055 `OutOfMemory`, small-buffer `BufferTooSmall`, and
  native conversion seam capacity failure plus IPv4/IPv6 entry copying on POSIX
  and Windows. Native numeric getnameinfo round trips cover short IPv4/IPv6
  host and service text, exact `length + 1` caller capacity with trailing NUL,
  one-byte-short capacity failure after the bounded worker scratch lookup, and
  rejected-request retry without reinit.
- `tests/dns-test/dns_test.zig` proves deterministic resolver seam hostname
  resolution and capacity reporting with OS storage released before callback,
  deterministic nameinfo copy seam exact-boundary NUL/capacity behavior for
  short host/service results, a gated worker that leaves caller address storage
  untouched, and deferred results plus callback in the loop thread completions
  phase.
- `tests/dns-test/dns_lifecycle_test.zig` proves queued cancel accepted as
  `Canceled` with `OsDomain.none` without running the worker, active cancel
  returning `Busy` and completing normally, `ConcurrencyUnavailable` backpressure
  retry with the rejected request idle and pending accounting unchanged,
  admission rollback, and executor shutdown drain to a once-only `Canceled`
  callback on the loop thread.
- `tests/random-test/random_test.zig` proves native zero/boundary/oversized
  fills (0, 1, 16, 256, 257, 1024 bytes) through the bounded executor with
  loop-thread completions, deterministic seam fills and raw
  `EntropyUnavailable` failure preservation, `fill_chunked` partial progress,
  zero-progress rejection, mid-buffer failure, and empty buffer behavior,
  gated worker buffer retention, queued/active cancel, backpressure retry,
  admission rollback, and shutdown drain.
- `tests/check-test/m11_surface_test.zig` proves root/platform M11 exports,
  `DnsType`/`RandomType` and deterministic seam aliases, request `Work` field
  offset 0, `platform.dns`/`platform.random` exports, and the
  `EntropyUnavailable` error surface.

## Process and signal scenarios

M12 test files and fixtures are wired into the tree; combined-tree verification
at `2e9b0b1` is recorded under
[Local verification evidence](#local-verification-evidence). Tests use only
self-owned child processes and self-owned signals, bounded waits, and no
external or destructive operations.

- `tests/process-test/process_test.zig` with `process_fixture.zig` and
  `tests/support/process_backend.zig` covers root/platform exports including
  `ProcessCleanup` and `ProcessCleanupOutcome` and handle kind, deterministic
  spawn exit in the completions phase, spawn and adopted arm-time early exit
  preserving status without termination, readiness delivery and stale-token
  rejection, disjoint fs_event/process/signal observer tokens, spawn validation
  bounds/NULs/scratch/`NotSupported`, spawn failure raw error preservation,
  prepare_close and deliver_ready termination-failure preservation into bounded
  cleanup with retry termination (without falsely setting `terminate_sent`), and
  executor saturation before acceptance with retry.
- `tests/process-test/process_lifecycle_test.zig` covers kill/cancel ownership
  and `Canceled` settlement, close readiness drain without exit callback, arm
  failure termination/reap before failure callback, `SIGCHLD` auto-reap guard,
  spawn validation bounds/NULs/bad scratch, callback-triggered close deferral,
  shutdown during spawn retaining cleanup until reap, close during pending
  cleanup waiting for reap, pending-failure cleanup without a wait worker,
  timeout resubmission without a worker when executor closes, cleanup
  registration failure delivery, cleanup exhaustion retaining raw failure and
  PID/HANDLE until `retry_cleanup` reaps (pending/reaped/failure outcomes and
  eight bounded attempts), open-handle `Busy` rejection while exhausted, and
  close-exhaustion records retaining PID for `take_cleanup` after close.
- `tests/process-test/process_race_test.zig` covers adopted close and cancel
  never killing or reaping implicitly, adopted early exit without arming,
  bounded stop timeout cleanup ownership, close draining queued spawn and
  spawned races, adopted cancel retry before callback, kill failure raw OS
  error preservation, executor shutdown draining queued waits, adopted
  async-stop close/cancel interactions, adopt saturation/closing rejection before
  native side effects, pid reporting, duplicate readiness delivery once,
  backend readiness failure raw codes, timeout exhaustion terminal `Timeout`,
  and arm-failure cleanup under closing executor.
- `tests/process-test/process_live_test.zig` exercises native-gated self-owned
  child spawn exit, kill, cancel, close-running-child drain, spawn failure raw
  domain/code, adopted immediate exit, Linux forced epoll/io_uring spawn cases,
  sleep-free registration-miss early-exit reap preserving status, PATH-resolved
  executable validation with minimal scratch, arm `worker_wait` progress routing
  spawn and adopt into executor wait, and adopt rollback when the executor is
  saturated.
- `tests/process-test/process_live_platform_test.zig` covers native platform
  cases: Linux POSIX child signal-mask reset with parent preservation, Linux
  adopted close/cancel preserving a running child (including io_uring), Windows
  executor shutdown wait termination, Windows executable/argv[0] mismatch,
  Windows borrowed process handle surviving adopted cancel/close/normal exit,
  Windows spawn cleanup retaining the child through shutdown, and begin
  terminate cleanup preserving termination failure for bounded retry.
- `tests/process-test/process_signal_live_test.zig` covers live process and
  signal watchers sharing one loop with disjoint observer token markers
  (fs_event bit 31, process bit 30, signal bit 29), completions-phase callbacks,
  kill and signal delivery in the completion phase, stop/close drain, and the
  native-gated shared-loop lifecycle including Linux forced epoll.
- `tests/process-test/process_kqueue_test.zig` covers kqueue process-slot PID
  and descriptor duplicate-class separation (`slot_is_process`,
  `slot_conflicts_with_pid`, and `slot_conflicts_with_fd`), non-`ESRCH` attach
  failure preserving state without `waitpid`, and registration-miss
  classification requiring raw POSIX `ESRCH` only.
- `tests/signal-test/signal_test.zig` and `signal_lifecycle_test.zig` with
  `tests/support/fake_signal_backend.zig` cover root/platform exports and handle
  kind, validation of unsupported kinds/plans and bad inputs, fake delivery/
  rearm ordering and raw failures, stale-token and forged-marker rejection,
  cancel retry and close-drain callback ordering, start-failure rollback,
  duplicate ownership, reentrant stop/close callbacks, bounded 16-event turn
  coalescing, rearm retry exhaustion and hard-failure settlement once,
  failure-teardown stop-busy/error retries, permanent cancel failure exhausting
  `max_cancel_attempts = 8` and settling or draining bounded close retries,
  repeated stop preserving bounded attempts, and signal/process/fs_event token
  isolation.
- `tests/signal-test/signal_live_test.zig` covers Linux epoll/io_uring self
  signal rearm, mask restoration, pending drain, close drain, and cross-loop
  duplicate ownership rejection, kqueue `EVFILT_SIGNAL` self signal rearm/close,
  and Windows console handler body coalescing, rearm, stop withdrawal, and close
  drain with no host console event.
- `tests/signal-test/signal_fallback_test.zig` covers Linux process-scope
  `.executor` plan rejection for incompatible options, caller-blocked process
  signal delivery with callback completion phase, saturation rejection before
  acceptance and close drain, executor shutdown delivering one terminal
  `Canceled`, stop-before-delivery draining owned pending signals, mask
  preservation, no accidental signal consumption, and empty-poll fallback
  delivery under forced epoll and io_uring with zero backend ready events.
- `tests/platform-test/signal_platform_test.zig` covers Linux capacity rejection
  restoring the mask, pre-existing pending-signal rejection preserving pending
  and mask state, unrelated mask bit and SIGPIPE ownership, duplicate ownership,
  process-scope stop-before-delivery drain and shared native/executor ownership,
  stop/close self-signal pending drain, and Windows console registry validation,
  bounded 16-slot capacity, handler publish/collect/drain, stop withdrawal, and
  concurrent handler stress drain.
- `tests/platform-test/signal_kqueue_test.zig` covers kqueue signal duplicate
  token rejection, capacity bounds and slot release, add/remove fault rollback
  preserving registration state, finish-stop forced slot and guard release after
  a permanent remove fault (`force_unregister`), and the disposition guard
  ignoring defaults, restoring saved actions, preserving custom handlers, and
  rejecting `SIG_IGN` for `SIGCHLD`.
- `tests/check-test/layout_test.zig` lists the M12 process/signal source, loop
  driver, platform backend (including `linux_owner.zig`), test, and fixture
  paths, including `tests/process-test/process_lifecycle_test.zig`,
  `tests/process-test/process_live_platform_test.zig`,
  `tests/process-test/process_signal_live_test.zig`, and
  `tests/process-test/process_kqueue_test.zig`. Signal tests document and
  preserve sender quiescence across start and teardown, platform-default scope,
  and pending-signal drain.

## M14 stress, parity, validator, and packaging scenarios

- `tests/stress-test/cancellation_close_stress_test.zig` runs 16 fixed-seed
  rounds on the native loop (skipped when no native loop is selected) across
  read-only, write-only, and read-plus-write variants with cancel-before-close
  and close-before-cancel orderings plus optional `run_now` ticks. It asserts
  `QueueFull` on a full write queue without touching the rejected request,
  accepted cancellation outcomes, no inline callbacks, exactly-once request and
  close callbacks, intact borrowed buffers, request-before-close ordering,
  socket invalidation at close, loop idle after close, and stale post-close
  cancel returning `not_submitted`. Three fixture setup regression tests prove
  config rejection drains initialized handles, connect refusal before accept
  closes the client without touching server state, and accept-start failure
  closes the adopted socket without leaking. Deterministic timer-order replay,
  timer deadline/repeat boundary cases (`maxInt(u64)`), timer-capacity
  `QueueFull`, zero-capacity validation, and stream fixture zero/invalid-progress
  rejection run without a native loop.
- `tests/contract-test/platform_parity_test.zig` with
  `tests/support/tcp_session.zig` exercises native runtime invariants for
  read cancellation, close-driven read cancellation, EOF plus shutdown, and
  request/handle release ordering; it checks exactly-once callbacks, borrowed
  buffers, request-before-close, socket invalidation at close, completion and
  close phases, and backend-specific cancellation codes (epoll/kqueue
  `OsDomain.none` value 0, io_uring POSIX 125, IOCP Windows 995). On Linux it
  runs the same cases with forced epoll and forced io_uring and compares the
  summaries, skipping when io_uring is unavailable or access is denied. The
  shared `tcp_session.zig` fixture provides bounded loopback listener/client/
  server setup, accept/connect requests, ordered event recording, and teardown.
- Priority 4 RSS coverage adds `bench/memory_profile.zig`,
  `tests/perf-test/perf_bench_config.zig`, and deterministic
  `tests/perf-test/linux_backend_test.zig` cases for the 56 KiB compact init
  budget, both-backend capacity bounds across all six full-size workloads,
  exact live-byte attribution with zero unattributed/overcount bytes and
  ReleaseFast-safe overcount rejection, RSS scope classification, zero
  post-init allocations, and zero live bytes; measurements and reproducible
  commands live in [bench/perf-rss.md](bench/perf-rss.md).
- `tests/perf-test/validator.zig` is a pure validator for benchmark records;
  `validator_cases.zig` provides a valid record at configured batch bounds.
  `perf_gate_test.zig` proves it accepts a valid record and rejects workload
  failures, incomplete operations, unexpected bytes, post-init allocations,
  leaked live bytes, and timer/completion/ready/close batch maxima over limits.
  `perf_gate_helpers.zig` shares layout, allocator-count, and Linux syscall
  accounting assertions. `bench/parity.zig` validates every measurement record
  before emitting it, deriving expected bytes only for TCP/UDP workloads and
  comparing metrics with `bench_loop_config()` limits.
- Packaging and release checks: `zig build package` installs the static library
  plus `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`;
  `build.zig.zon` package paths exclude `scripts`, `flake.nix`, and
  `flake.lock`. The development-only `zig build verify-release` step runs
  `python3 scripts/verify_release.py` (or `python` on Windows) and verifies
  semantic version alignment across `build.zig.zon`, the latest `CHANGELOG.md`
  semantic version heading (skipping `Unreleased`), and `README.md`, requires a
  nonempty static archive with the `!<arch>\n` magic, and requires installed
  package metadata to match source bytes. `python3 scripts/verify_release.py`
  also accepts an optional tag via `--tag <tag>` (`<version>` or `v<version>`
  accepted; mismatches rejected), defaults `--prefix` to `zig-out`, and accepts
  `--prefix` and `--library-name` overrides. Developer-only Python 3
  standard-library scripts under `scripts/` (`verify_release.py`,
  `bench_authorize.py`, `bench_report.py`) and their unittest modules
  (`test_verify_release.py`, `test_bench_authorize.py`,
  `test_bench_report.py`) are excluded from fetch and not needed to build the
  library or run `zig build test`; run them with
  `python3 -m unittest discover -s scripts`. The tests cover option parsing,
  manifest dependency/path validation including rejecting `scripts`, semver and
  tag/README alignment, archive prefix and library checks, installed metadata
  equality, a clean-source package subset build from `build.zig.zon` paths
  without scripts or Python, and benchmark authorization/report validation. Zig
  style scanning covers `build.zig`, `bench/`, `src/`, and `tests/`, not
  `scripts/`.
- `.github/workflows/bench.yml` configures the main-only trusted-checkout
  manual/`/bench` workflow with workflow-level `permissions: {}`: an exact
  `/bench` comment on an open pull request from a user with current `admin` or
  `write` permission, or manual `workflow_dispatch` with a `pr` input, resolves
  a full head SHA via `scripts/bench_authorize.py`. The authorization job has
  `contents: read` and `pull-requests: read`, checks out trusted workflow code
  at `github.sha`, and validates permissions/state; the benchmark job has
  `contents: read`, checks out and verifies the pinned revision, runs read-only
  `zig build bench > bench-results.txt`, requires nonempty output, and uploads
  `bench-results-<pr>-<sha>` for 7 days; the comment job has `contents: read`
  and `pull-requests: write`, checks out trusted code at `github.sha`, and uses
  `scripts/bench_report.py` to validate the PR number, revision, and artifact
  URL from the benchmark job before posting a link rather than escaped benchmark
  output. The original live PR #74 runs (manual `workflow_dispatch` run
  `53099543111` and issue-comment run `53100384458`, each with 18 backend/parity
  artifact records and zero `failures`) remain historical under Local
  verification evidence. Refactored run `53107901809` on PR #78 head
  `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed `authorize`, `bench`, and
  `comment`, posting `bench-results-78-546c3479d9486ac552c04b01d86ec7ad39834ef6`
  with 12 backend and 6 parity records and zero `failures`; it is workflow
  evidence only, not a parity pass.

## Planned M16 scenarios

Use deterministic gates before bounded stress. Exercise Debug and ReleaseSafe on available backends.
Record skips and compile-only targets separately. Stress counts depend on host resources.

- Pause a producer between exchange and link. Check bounded return, eventual wake, FIFO publication,
  reservation rollback, adjacent target/cancel completions, snapshot limits and immediate callback reuse.
  Track unique IDs across many producers and one consumer for losses, duplicates and stale accesses.
- Count slot probes independently of timing. Race worker return with submission and cover inline dispatch,
  generation rollover, cancellation and rejected dispatch. Recover every slot exactly once.
- Test guard predicates on valid storage for relocation, duplicate submit and premature loop or handle
  teardown across timers, observers, Poll, Async and Work. Never dereference freed storage to test a guard.
- Stage more Work than available slots. Check FIFO admission even when workers finish in reverse order,
  full rejection, no idle spin, withdrawal and drain. Verify borrowed buffers survive accepted cancellation.
- Drive Timer to Work to Async to Timer. Inject rejection, failure and cancellation at each boundary.
  Count one terminal task outcome after cleanup and no inline request callback.
- Force SPSC wraparound, full rings, concurrent sleep entry, coalesced sends, Busy, QueueFull and Closing.
  Check bounded ping-pong, partial startup rollback, final drain and join without lost or duplicated messages.

## Determinism

- Prefer caller-supplied `std.Io` and `std.Io.Threaded` to a second pool; do not
  create one inside the library or tests. The executor is an explicit parameter.
- Drive completion, cancellation, and overload with manual gates, fixed seeds,
  and injected clocks. Avoid sleeps, wall-clock assertions, real network I/O,
  and host state. Loopback tests use an ephemeral listener only.
- Bound every wait and retry so a regression fails instead of hanging.
- In the pinned Zig 0.17.1 `std.Io` and `std.Io.Threaded`, `std.Io.async` may
  execute immediately on the caller under saturation, including inline. On a
  fresh `std.Io.Threaded` backend with `async_limit = .nothing`, it runs inline
  for nonblocking work. Distinguish inline task completion from a Tempus user
  callback deferred to a later loop turn. Never use `std.Io.async` to offload
  blocking loop work.
- `std.Io.concurrent` must use an explicit bounded `concurrent_limit` (for the
  overload test, `.limited(1)`). When the slot is held by a gated busy task, a
  new submission is rejected before acceptance with `error.ConcurrencyUnavailable`:
  no callback runs, the call does not wait on the loop, and the caller may
  resubmit later.
- Preserve loop-thread completion and cancellation/lifetime semantics: a handle
  stays valid until its terminal state is observed, and cancellation never
  races lifetime release.

## Red-green concurrency scenarios

Each failing test below must be deterministic and prove one contract.

- **Cancellation race**: submit an operation, release it against a completion
  gate, and cancel on another gate. Assert exactly one terminal outcome and no
  use-after-free. Red: old path double-completes or frees while a waiter still
  reads. Minimal change: linearize completion and cancellation into one terminal
  transition. Rerun both orderings.
- **Inline completion**: use a fresh `std.Io.Threaded` backend with
  `async_limit = .nothing` and a nonblocking task so `std.Io.async` executes
  inline on the caller. Assert the inline task completes and that the Tempus
  user callback is deferred to a later loop turn. Red: code blocks the loop
  thread, requires deferred task completion, or conflates inline task completion
  with the deferred user callback. Minimal change: accept inline task completion
  on the same path while scheduling the user callback on a later loop turn.
- **Overload**: configure `std.Io.concurrent` with `concurrent_limit = .limited(1)`
  and hold a gated busy task, then submit another. Assert the submission is
  rejected before acceptance with `error.ConcurrencyUnavailable`, invokes no
  callback, does not wait on the loop, and may be resubmitted by the caller
  after the slot completes. Red: submission queues without bound, blocks the
  loop, or invokes a callback for rejected work. Minimal change: reject the
  limit before acceptance, propagate the error, and let the caller resubmit.
- **Shutdown**: start active and queued work, then shut down. Assert queued work
  is cancelled or drained, shutdown returns only after outstanding tasks reach
  a terminal state, and no callback or release runs afterward. Red: late
  completion touches freed state. Minimal change: track and join/cancel before
  returning.
- **Deterministic scheduling**: replay the same gate and seed sequence twice and
  assert identical outcomes and ordering. Red: timing-dependent assertion flakes
  under a forced gate order. Minimal change: remove ambient timing and make the
  ordering explicit.

## Commands

`nix develop` (default shell), `nix develop .#musl` (Linux musl shell), and
`direnv allow` (optional `.envrc` selection) are available for the pinned Zig
0.17.1 shell. The Zig check interface is:

```sh
zig fmt --check .
zig build
zig build check
zig build test --summary all  # Debug and ReleaseSafe over tests/main.zig
zig build package             # static library and package metadata
zig build verify-release      # development-only semver/artifact check (Python 3)
```

`zig build package` installs `share/tempus/{build.zig.zon,CHANGELOG.md,LICENSE,README.md}`
beside the static library, and the development-only `zig build verify-release`
step runs `python3 scripts/verify_release.py` (or `python` on Windows) to verify
version `0.1.0` (unreleased) alignment across manifest, changelog, and README
plus installed artifacts. Tag checks use
`python3 scripts/verify_release.py --tag <tag>` after `zig build package`; the
build step does not forward tag arguments. The developer-only scripts and
unittest tests under `scripts/` are excluded from fetch; run them with
`python3 -m unittest discover -s scripts`. Building the library and running
`zig build test` need no Python. `zig build bench` accepts `-Dbench-section`,
`-Dbench-workload`, `-Dbench-backend`, and `-Dbench-optimize=safe|fast`
(default `safe`); `zig build bench-install -Dbench-optimize=fast` installs bench
artifacts without altering package metadata. The ReleaseFast comparison runs
`python3 scripts/bench_compare/setup_competitors.py --cache-dir "$BENCH_CACHE_DIR"`,
`python3 scripts/bench_compare/runner.py --cache-dir "$BENCH_CACHE_DIR"
--output bench-compare.json --trials 3`, and
`python3 scripts/bench_compare/report.py --input bench-compare.json
--readme bench/README.md --charts-dir bench/charts` (repeat with `--check`);
`.github/workflows/bench-compare.yml` automates compare and refresh with
`permissions: {}`. Cross-target type checks use `zig build check
-Dtarget=<target>`, including `arm-linux-musleabihf`, `x86_64-netbsd`,
`aarch64-openbsd`, and `riscv64-linux-musl`; CI also runs `zig build
-Dtarget=<target>`. CI workflows are configured to run native build, check,
`zig build test --summary all`, `zig build verify-release`, and Python release
tests on `ubuntu-latest`, `ubuntu-24.04-arm`, `macos-15-intel`, `macos-15`, and
`windows-latest`; locked Nix checks including `zig build verify-release` and
Python release tests; a FreeBSD 15.1 x86_64 VM with `zig build verify-release`
and Python release tests; and a separate lint workflow with `zig fmt --check .`,
Python release tests, and a Nix-backed `pre-commit run --all-files` job.
`.github/workflows/bench.yml` is configured with workflow-level
`permissions: {}`, main-only jobs with trusted checkout at `github.sha`,
Python authorization/report scripts, permission-gated exact `/bench` comments
or manual dispatch with a `pr` input, 7-day artifact retention, and a validated
artifact link comment. Original PR #74 live `/bench` runs remain historical with
18 backend/parity artifact records and zero failures; refactored run
`53107901809` on PR #78 head `546c3479d9486ac552c04b01d86ec7ad39834ef6` passed
`authorize`, `bench`, and `comment` with 12 backend and 6 parity records and
zero failures (workflow evidence only, not a parity pass). Merged PR
#72/`413dbf7`, PR #74/`5115013`, and PR #73/`5addf75` each have 28/28 hosted
checks; PR #75/`57e8f9a` is merged as `3a14e4b` with 29/29 hosted checks; PR
#76 (head `2e70490a4387de4a754ac9851f57741808d32977`) is merged as `f5fc026`
with all 31 hosted checks green; merged PR #78 (`db85413`), PR #79 (`7f44c9a`),
and PR #80 (`83f0a30`) each recorded 31/31 hosted checks green on their pull
requests; merged PR #82 (`be94f67`) recorded passing test/lint runs
`53121786318` / `53121786255`, merged PR #83 (`e660e3f`), PR #84 (`9eac93c`),
PR #85 (`c5a50eb`), PR #86 (`9fe9fb0`), PR #87 (`a724e41`), and PR #88
(`3b6e21b`) each recorded 31/31 pull-request checks green; historical live
`bench-compare.yml` run `53169994833` passed compare and refresh before PR #89
(`d84a213`) merged the refreshed charts; merged PR #92 (`82207c0`), #93
(`df271ba`), #95 (`4a333f3`), #94 (`d811174`), and #96 (`07c173b`) each recorded
31 checks passed and 2 skipped on final heads; final run `53260651276` at
`07c173b` passed both jobs before PR #97 (`a6145b9`, `[skip ci]`) merged the
refreshed charts verified with `report.py --check` on the downloaded artifact;
the post-merge `main` push test run `53113021143` at `83f0a30` completed
successfully. See [CONTRIBUTING.md](CONTRIBUTING.md) for setup and the full
check list.

## CI workflow rationale

`.github/workflows/test.yml` borrows only concepts from libxev's workflow at
commit `451a2bc03644c2b70fb28a808313d12989bfa8e3`
(<https://github.com/mitchellh/libxev/blob/451a2bc03644c2b70fb28a808313d12989bfa8e3/.github/workflows/test.yml>):
a cross-target compile matrix, Nix-locked checks, and native macOS, Windows,
and FreeBSD VM jobs. It is independently authored for tempus with pinned action
SHAs, least-privilege permissions, `persist-credentials: false`, concurrency
cancellation, explicit Zig 0.17.1 assertions and locked Nix shells, a pinned
FreeBSD 15.1 `x86_64` VM with tarball SHA-256 verification, unfiltered PR/push
triggers plus `workflow_dispatch`, no Namespace runners or nscloud cache
action, no
benchmark/example targets, a 21-target cross matrix including riscv64 and
`arm-linux-musleabihf`, a locked musl explicit-target test,
`verify-release` artifact verification, and Python release tests plus
pre-commit checks in the lint workflow. No libxev code is copied.
