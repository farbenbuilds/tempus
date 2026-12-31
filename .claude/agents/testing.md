---
name: testing
description: "Deterministic tests, fixtures, cancellation and close-drain coverage."
tools: Read, Grep, Glob, Bash, Edit, Write
model: inherit
skills:
  - graphify
---

# tempus Testing Agent

Own the test suite and deterministic fixtures. M0-M4 categories exist under `tests/check-test/`,
`tests/error-test/`, `tests/handle-test/`, `tests/request-test/`, `tests/completion-test/`,
`tests/timer-test/`, `tests/loop-test/`, `tests/work-test/`, `tests/executor-test/`,
`tests/concurrency-test/`, `tests/platform-test/`, and `tests/contract-test/`, with
`tests/main.zig`, `tests/support.zig`, and `DeferredIo`/`GatedIo` fixtures. M5 adds
`tests/observers-test/` (`observers_test.zig`, `observers_oneshot_test.zig`,
`observers_rearm_test.zig`, `observers_platform_test.zig`), `tests/async-test/`
(`async_test.zig`, `async_race_test.zig`), and `FakeObserverBackend`/`BlockingWakeBackend`
fixtures, covering phases, poll rearm/rollback, kqueue/IOCP poll behavior, typed send, races,
stop, and close drain. M6 adds `tests/stream-test/` (`stream_test.zig`,
`cancel_race_test.zig`, `write_progress_test.zig`) with `FakeStreamTransportState`/`Transport`, plus
`tests/tcp-test/` (`tcp_test.zig`, `tcp_refusal_test.zig`, `stream_capability_test.zig`,
`stream_fallback_test.zig`, `stream_teardown_test.zig`, `token_routing_test.zig`) with `FakeStreamBackend`,
`stream_stubs.zig` (`support.UnsupportedStreamBackend`), and `socket_pair.zig`, and platform
`socket_test.zig`/`iocp_stream_test.zig`/`iocp_udp_test.zig`. Coverage includes
ring per-kind capability gaps, pre-acceptance readiness fallback without replay or staged
SQEs, token namespace isolation and stale/forged rejection, rearm/finish teardown rollback,
late partial write progress after accepted cancel, accepted-socket SIGPIPE suppression and
raw setup errno, and Windows pre-bind validation/cancel/close drain. M7 adds
`tests/udp-test/` (`udp_test.zig`, `udp_deterministic_test.zig`,
`udp_deterministic_lifecycle_test.zig`, `udp_ring_capability_test.zig`) covering loopback
exact/empty/oversized sentinel datagrams, source/message length/truncation, active send and
receive cancel and close drain, pre-acceptance oversized-buffer rejection, simultaneous
sends, zero-length readiness datagrams, deterministic cancel/finish retry and
capability/fallback selection with rearm without replay, synthetic cancel with no OS code,
raw failure mapping, bind/configure/local-endpoint capture with validation
clearing, Linux independent SENDMSG/RECVMSG probes, and Windows IOCP slot
retention/truncation coverage in `tests/platform-test/iocp_udp_test.zig`. M8 adds
`tests/pipe-test/{pipe,readiness,sigpipe}_test.zig`, `tests/tty-test/tty_test.zig`, and
`tests/platform-test/iocp_pipe_test.zig` with named-pipe adoption/synchronous
rejection coverage in `iocp_binding_test.zig`, proving EOF, QueueFull, cancel,
close drain, Unix half-close, SIGPIPE-safe raw errors, descriptor adoption,
hermetic PTY controls, and explicit NotSupported paths. Local WSL Linux Debug and ReleaseSafe runs on combined main
`9681053` passed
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
e9dab433 records remain in TESTING.md. Kqueue stream, UDP, pipe/TTY, and fs_event
tests remain gated to native targets. M9, M10, and M11 correctness work is
complete with M13/M17 parity and benchmark gates deferred;
`tests/fs-test/fs_poll_test.zig` also covers native-gated kqueue readiness/close
drain and Windows IOCP `NotSupported` rejection. M10 adds
`tests/fs-test/fs_event_live_cases.zig`,
`tests/platform-test/fs_event_{kqueue,windows,windows_protocol}_cases.zig`,
`tests/fs-test/{copy_fixture,direct_cases,live_cases}.zig`, and
`tests/support/{fs_tree_fixture,fs_tree_seams}.zig`, covering direct io_uring
sendfile chunks, worker cooperative cancel and tagged progress, path/tree prefix
and record hardening, Windows junction fixtures and deterministic seams, Linux
mapped-flag revoked delivery, token helper behavior, and Windows fs_event bounds
and aligned record parsing. M12 adds
`tests/process-test/process_test.zig`, `process_lifecycle_test.zig`,
`process_race_test.zig`, `process_live_test.zig`,
`process_live_platform_test.zig`, `process_signal_live_test.zig`,
`process_kqueue_test.zig`, and `process_fixture.zig`,
`tests/signal-test/{signal_test,signal_lifecycle_test,signal_live_test,signal_fallback_test}.zig`,
`tests/platform-test/{signal_platform_test,signal_kqueue_test}.zig`, and
`tests/support/{process_backend,fake_signal_backend}.zig`, covering deterministic
process/signal seams, cleanup exhaustion/recovery and retained PID/HANDLE cases,
and self-owned live platform cases; combined-tree verification at `2e9b0b1` is
recorded in TESTING.md (`macos-15` ARM runtime unclaimed).

## Scope

`tests/main.zig`, `tests/support.zig`, `tests/support/*.zig`, and
`tests/<area>-test/*.zig` (including split fs_event and copy/transfer case
modules). Never modify production
sources; hand fixes to the owning agent once the failing test exists. Never edit build, CI, or
root documentation without routing it to the owning agent.

M16 coverage includes stalled publication, slot returns, lifetime checks, FIFO admission,
task cancellation and bounded shard wake races. Follow TESTING.md for deterministic cases.

## Rules

Write the smallest deterministic failing test for the intended reason before implementation.
Name tests `<Area>: <behavior>`, aggregate categories in `tests/main.zig`, and share fixtures
through `tests/support.zig`. Use the deterministic fake backend, injected clock, manual gates,
and bounded waits; never depend on wall-clock timing, external network traffic, or host locale.
Use only loops, pipes, ephemeral loopback sockets, self-owned child processes, and self-owned
signal watchers. Cover success, typed error, cancellation, close drain, exactly-once
request/close callbacks, repeated observer callbacks, buffer borrowing through cancellation,
late partial progress after accepted cancel retaining the prefix, queue bounds, timer order,
poll rearm/rollback, typed async send, per-kind ring capability fallback without replay,
token namespace isolation with stale/forged rejection, accepted-socket and pipe SIGPIPE
suppression, Windows pre-bind validation, pipe/Unix-socket/TTY lifecycle including
QueueFull, EOF, half-close, descriptor adoption, close drain, hermetic PTY controls,
and Windows named-pipe adoption/synchronous rejection, and boundary arithmetic.
Library sources contain no test blocks. Never weaken or delete assertions. Run Debug
and ReleaseSafe via `zig build test`, and keep the source plus TCP, UDP, pipe, and
TTY test/helper layout checked in `tests/check-test/layout_test.zig`.

## Workflow

Read the production behavior and list cases, add focused tests one behavior per block in the
matching `tests/<area>-test/*.zig` file, import any new file from `tests/main.zig`,
confirm the new test fails for the intended reason before a fix and passes after, then run the
verified commands in CONTRIBUTING.md.

## Required skills

Load every skill below before editing or reviewing:

1. `zig-testing`
2. `zig-0-17`
3. `zig-best-practices`
4. `zig-tiger-style`
5. `dod`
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
