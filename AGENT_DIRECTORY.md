# tempus - Agent Directory

Ownership map and review workflow for coding agents. `AGENTS.md` is the
canonical rule set; this document assigns scopes and describes handoffs. M0-M5
are complete and the M6 generic stream core, TCP, M7 UDP, M8 pipes/TTY, and the
M9 filesystem baseline plus `fs_poll` descriptor readiness, and the M10 tree and
transfer slice plus native `fs_event` are implemented. The M11 DNS and OS entropy
slice (`getaddrinfo`, `getnameinfo`, and `random.fill`) is implemented over the
bounded caller executor with caller storage and deterministic seams; verification
status is tracked in TESTING.md. M9 correctness work is
complete; M13/M17 parity and benchmark gates remain deferred. Local Linux Debug
and ReleaseSafe checks cover the stream core,
deterministic capability/fallback/token and teardown cases, loopback TCP and
UDP, pipe/TTY lifecycle on io_uring and forced epoll, filesystem baseline
requests, `fs_poll` readiness, update, stop, and close drain, and `fs_event`
delivery, rearm, cancellation, close drain, capability rejection, async
path-preparation, backpressure, and race handling on Linux epoll and io_uring.
Native Windows
x86_64 Zig 0.17.1 verification on commit d7e2e76 passed 528/567 tests per suite
with 39 skipped per suite in Debug and ReleaseSafe, including IOCP
stream/TCP/UDP and M8/M9 Windows paths; see TESTING.md for central evidence and
guard notes. M8/M9 Windows/macOS/BSD cross-target compile checks pass locally,
and CI results are not asserted here. Kqueue stream, UDP, and pipe/TTY tests
remain gated to native targets. Existing paths include `build.zig`,
`build.zig.zon`, `src/root.zig`, `src/core/error.zig`, the M1 loop modules
`src/loop/loop.zig`, `src/loop/config.zig`, `src/loop/handles.zig`,
`src/loop/close.zig`, `src/loop/ops.zig`, `src/core/handle.zig`,
`src/core/request.zig`, `src/core/completion.zig`, and `src/loop/timer.zig`, the
M5 modules `src/loop/observers.zig`, `src/loop/async.zig`, and loop drivers
`src/loop/drive.zig`, `src/loop/snapshot.zig`, `src/loop/observers_driver.zig`,
`src/loop/poll_rearm.zig`, `src/loop/async_driver.zig`, and
`src/loop/fs_event_driver.zig`, the M2 platform layer
`src/platform/platform.zig`, `src/platform/contract.zig`, `src/platform/posix.zig`,
`src/platform/socket.zig`, `src/platform/posix/net.zig`, `src/platform/epoll.zig`,
`src/platform/io_uring.zig`, `src/platform/io_uring/sys.zig`,
`src/platform/io_uring/state.zig`, `src/platform/io_uring/types.zig`,
`src/platform/io_uring/optional.zig`, and `src/platform/linux.zig`, the M3 kqueue
and IOCP backends `src/platform/kqueue.zig`, `src/platform/kqueue/types.zig`,
`src/platform/windows.zig`, `src/platform/windows/sys.zig`,
`src/platform/windows/net.zig`, and `src/platform/windows/winsock_startup.zig`,
the M9 filesystem baseline `src/filesystem/fs.zig` and `admission.zig`, native
`fs_event` in `src/filesystem/fs_event.zig` with `src/platform/fs_event.zig` and
`src/platform/fs_event/{types,linux,kqueue,windows}.zig`, shared
`FsPoll` readiness in `src/loop/observers.zig` and `src/filesystem/fs.zig`, plus
`src/platform/fs.zig`, `src/platform/fs/{types,transfer,posix,windows}.zig`,
`src/platform/fs/posix/{common,path,tree,transfer}.zig`, and
`src/platform/fs/windows/{common,path,tree,transfer,nt_path}.zig`,
the M4 executor `src/executor/work.zig`,
`src/executor/executor.zig`, and `src/executor/state.zig` with platform executor
aliases, the M6 generic stream core `src/stream/stream.zig` with request types in
`src/stream/requests.zig`, admission in `src/stream/admission.zig`, loop socket
driver in `src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`, and
TCP in `src/network/tcp/{tcp,listener,transport,requests}.zig`, the M8 pipe/TTY
sources `src/stream/{pipe,tty}.zig`, `src/platform/{pipe,tty}.zig`,
`src/platform/windows/{pipe,stream}.zig`, and
`src/loop/stream_driver/{pipe,attach}.zig`, the M11 DNS/OS entropy modules
`src/network/dns.zig`, `src/platform/dns.zig`,
`src/platform/dns/{types,posix,windows}.zig`, `src/random/random.zig`, and
`src/platform/random.zig`, tests including
`tests/tcp-test/accept_queue_test.zig`, `tests/tcp-test/`, `tests/udp-test/`,
`tests/pipe-test/`, `tests/tty-test/`, `tests/fs-test/`, `tests/dns-test/`,
`tests/random-test/`, `tests/check-test/m11_surface_test.zig`,
platform socket/IOCP stream/pipe tests,
and support helpers under `tests/support/` (including `deferred_io.zig`,
`gated_io.zig`, `observer_backend.zig`, `blocking_wake_backend.zig`,
`stream_transport.zig`, `stream_fixture.zig`, `fake_stream_backend.zig`,
`stream_stubs.zig`, `socket_pair.zig`, and `fs_event_backend.zig`), and
lint/test workflows in `.github/workflows/`. The M9 filesystem baseline request
layer, `fs_poll` descriptor readiness, and native `fs_event` are implemented;
M11 DNS and OS entropy modules are implemented; see TESTING.md for current
verification status. Process and signal layers, M13/M17 deferred parity work, and
examples remain planned. Signal and process watchers are not implemented.
Remaining planned paths and extensions are grouped under `src/process/` and
`src/c_api/`, with M16 loop adapters under `src/loop/`; no stub files exist yet.
CI workflows are configured for hosted Linux (x86_64 and arm64), macOS (Intel
and arm64), Windows, a FreeBSD x86_64 VM, locked Nix checks, and 20 compile-only
cross build/check targets; NetBSD and OpenBSD remain compile-only and DragonFly
is not compile-checked because its libc is unavailable in the verified toolchain.
Role scopes below refer to paths from [CODEBASE.md](CODEBASE.md).

## Client Definitions

Every role has a matching definition in all four coding-agent clients:

| Path | Purpose |
| --- | --- |
| `.agents/agents/<name>.md` | Agy agent definitions. |
| `.claude/agents/<name>.md` | Claude Code project subagents. |
| `.codex/agents/<name>.toml` | Codex project agents. |
| `.codex/config.toml` | Codex multi-agent configuration. |
| `.codex/TEAM_WORKFLOW.md` | Codex team procedure and handoff contract. |
| `.opencode/agents/<name>.md` | OpenCode specialist definitions. |
| `.opencode/agents/team/<name>.md` | OpenCode workflow roles. |
| `.agents/skills/<name>/SKILL.md` | Canonical shared skill tree. |
| `.claude/skills`, `.codex/skills`, `.opencode/skills` | Symlinks to the canonical skill tree. |
| `.agents/rules/project.md` | Agy always-on project rule. |
| `.agents/rules/graphify.md`, `.agents/workflows/graphify.md` | Agy graphify guidance. |
| `.claude/CLAUDE.md`, `CLAUDE.md` | Claude Code project entry points. |
| `AGENTS.md`, `AGENT_DIRECTORY.md` | Canonical rules and this ownership map. |

Tempus keeps client configuration hook-free and plugin-free: no executable
hooks, settings hooks, or JS plugins are configured. Skills are never duplicated
into client directories. The shared canonical tree under `.agents/skills/` is
the only skill source.

The role names are the same in every client: `architect`, `developer`,
`reviewer`, `integrator`, `loop`, `executor`, `stream`, `filesystem`,
`process`, `platform`, `testing`, `review`, `release`, and `docs`. They never
carry a project prefix.

Claude Code reads `.claude/agents/<name>.md` automatically. The `architect`,
`review`, and `reviewer` definitions restrict `tools` to `Read`, `Grep`, `Glob`,
and `Bash`; every definition uses `model: inherit` and preloads the project
`graphify` skill through the `.claude/skills` symlink. Codex puts `architect`,
`review`, and `reviewer` in read-only sandbox mode. OpenCode denies edits for
the same read-only roles. Agy gives the read-only roles view, search, and command
tools only.

## Roster

| Agent | Area | Owned paths |
| --- | --- | --- |
| `loop` | Loop core | `src/root.zig`, `src/core/*.zig`, `src/loop/*.zig` |
| `executor` | Caller `std.Io`, work requests, concurrency | `src/executor/*.zig` |
| `stream` | Streams, TCP, UDP, pipes, TTY | `src/stream/*.zig`, `src/network/tcp/*.zig`, `src/network/udp/*.zig` |
| `filesystem` | Filesystem, DNS, OS entropy | `src/filesystem/*.zig`, `src/network/dns.zig`, `src/random/*.zig` |
| `process` | Process lifecycle and signal watchers | `src/process/*.zig` |
| `platform` | POSIX, io_uring, epoll, kqueue, IOCP | `src/platform/*.zig`, `src/platform/**/*.zig` |
| `testing` | Tests and fixtures | `tests/main.zig`, `tests/support.zig`, `tests/support/*.zig`, `tests/<area>-test/` |
| `review` | Read-only review of any change | any changed file |
| `release` | Build, Nix, checks, CI, Dependabot | see ownership detail below |
| `docs` | Docs, GitHub templates, roster and client config | see ownership detail below |
| `architect` | Read-only planning and routing | affected paths |
| `developer` | Implementation coordination | specialist-owned paths |
| `reviewer` | Read-only quality gate | any changed file |
| `integrator` | Findings, final diff, verification | affected paths through owners |

`release` owns `build.zig`, `build.zig.zon`, `flake.nix`, `flake.lock`,
`.envrc`, `.pre-commit-config.yaml`, `.gitattributes`, `.github/workflows/`, and
`.github/dependabot.yml`.

`docs` owns root `*.md` files, `.github/*.md`, `.github/ISSUE_TEMPLATE/`,
`AGENT_DIRECTORY.md`, `.codex/TEAM_WORKFLOW.md`, `.agents/agents/`,
`.agents/rules/`, `.agents/workflows/`, `.claude/CLAUDE.md`, `.claude/agents/`,
`.codex/agents/`, `.codex/config.toml`, `.opencode/opencode.json`, and
`.opencode/agents/`. Do not edit `.agents/skills/` contents under a normal
documentation change; imported upstream skills stay byte-for-byte identical.

### Planned M16 ownership

- `loop` owns completion publication, lifecycle checks, `src/loop/staging.zig`, `src/loop/task.zig` and
  `examples/shards.zig`. Coordinate worker publication with `executor`, which owns slot return and Work.
- `testing` owns deterministic adapter and lifetime cases and bounded concurrency stress under `tests/`.
  Review M13 evidence before replacing existing paths. M17 changes belong in farbenbuilds/uWebZockets.

## Specialization Notes

- `loop` owns the public root surface in `src/root.zig`, core lifecycle and
  error modules in `src/core/{error,handle,request,completion}.zig`, loop
  lifecycle, timers, observers, and async notification in `src/loop/*.zig`,
  including `src/loop/loop.zig`, `src/loop/timer.zig`, `src/loop/observers.zig`,
  `src/loop/async.zig`, `src/loop/drive.zig`, `src/loop/snapshot.zig`,
  `src/loop/observers_driver.zig`, `src/loop/poll_rearm.zig`,
  `src/loop/async_driver.zig`, `src/loop/fs_event_driver.zig`,
  `src/loop/stream_driver.zig`, and `src/loop/stream_driver/types.zig`. It
  enforces the single loop thread,
  eight-phase order, pure transitions plus explicit effects, bounded fair
  snapshots, caller-owned stable storage, borrowed buffers, async close ordering,
  typed async send outcomes, disjoint observer/operation/stream token namespaces
  with isolated generations and a stream wait flag, and no inline callbacks.
- `executor` owns the caller-supplied `std.Io` binding and generic work
  requests in `src/executor/executor.zig`, `src/executor/state.zig`, and
  `src/executor/work.zig`. The platform executor aliases `LinuxExecutor`,
  `KqueueExecutor`, and `WindowsExecutor` are defined in
  `src/platform/platform.zig` (`platform` owner) and re-exported in
  `src/root.zig` (`loop` owner). It rejects a Tempus-owned second pool, uses
  explicit bounded concurrency, treats `error.ConcurrencyUnavailable` as
  backpressure before acceptance, and never relies on `std.Io.async` to offload
  loop work.
- `stream` owns stream ordering, TCP, UDP, pipes, and TTY in
  `src/stream/{stream,requests,admission,pipe,tty}.zig` and
  `src/network/tcp/*.zig`, `src/network/udp/udp.zig`, and
  `src/network/udp/requests.zig`. The generic core in
  `src/stream/stream.zig` is implemented with comptime transport hooks, one
  active read, bounded FIFO write queues with `QueueFull`, partial writes that
  retain the FIFO head and resubmit only the unsent suffix with cumulative
  terminal progress, late partial progress after accepted cancel settling once
  as `Canceled` with the accepted prefix retained and no fabricated OS code when
  none was reported, shutdown ordering,
  `Busy`/`Canceled` cancellation, and asynchronous close drain. Explicit
  `loop.cancel_operation` preserves backend raw OS codes. Write request
  types live in `src/stream/requests.zig`. TCP listen, accept, connect, read,
  write, shutdown, adoption, bounded accept queues, caller-owned stable
  accept/connect requests, typed raw errors, and asynchronous close drain live in
  `src/network/tcp/{tcp,listener,transport,requests}.zig`, driven by loop-owned
  `src/loop/stream_driver.zig` and `src/loop/stream_driver/types.zig`.
  Direct Linux SQEs are chosen per operation kind before acceptance; readiness
  fallback uses the selected backend with no replay, and Windows IOCP uses
  overlapped AcceptEx/ConnectEx with pre-bind validation. Accepted POSIX sockets
  suppress SIGPIPE through `SO_NOSIGPIPE` where available and send paths use
  `MSG_NOSIGNAL` where available. UDP reuses the loop socket driver with distinct
  sendmsg/recvmsg kinds and request-owned native metadata in `src/platform/datagram.zig`,
  probes Linux SENDMSG/RECVMSG independently, selects direct SQEs or one-shot
  readiness fallback without replay, enforces one active receive per socket
  state, exposes source/message length/truncation, and uses Windows overlapped
  WSARecvFrom/WSASendTo with synchronous or deferred WSAEMSGSIZE truncation.
  Input `MSG_TRUNC` is used on Linux so original length is reported there; other
  POSIX targets and Windows report copied bytes with truncation. Synchronous UDP
  setup, bind, and local-endpoint failures keep typed error signatures while
  exposing the raw OS failure on the socket, captured before cleanup on POSIX and
  Windows with no stale or fabricated code for validation. Pipe and TTY
  streams are implemented in `src/stream/{pipe,tty}.zig`: POSIX descriptor
  readiness shares the loop token driver with one-shot epoll/kqueue/io_uring
  poll and EAGAIN rearm without replay; Unix sockets support half-close while
  anonymous pipes reject it explicitly; pipe/TTY SIGPIPE is suppressed per
  thread or per descriptor without global changes, rejecting unsupported
  fallbacks; Windows adopts only overlapped named pipes through BoundHandle/IOCP
  and rejects synchronous handles, distinguishing broken writes from read EOF
  with raw Windows codes; TTY/console controls are capability-gated with split
  window query/resize flags and unsupported async consoles or non-terminal
  descriptors return `NotSupported`.
- `filesystem` owns filesystem requests, `FsPoll` descriptor readiness, native
  `fs_event`, and M11 DNS/OS entropy in
  `src/filesystem/{fs,fs_event}.zig`, `src/network/dns.zig`, and
  `src/random/random.zig` (platform wrappers live under `src/platform/`). DNS
  and entropy run only on the caller-supplied bounded executor with caller
  storage, deterministic seams, typed capacity and raw OS failures, queued
  cancel as `Canceled` with no OS code, active cancel `Busy`, and executor
  shutdown drain to a once-per-request loop-thread callback; DNS uses native
  POSIX/Windows lookup flags and entropy uses Linux `getrandom`, BSD/macOS
  `getentropy`, or Windows `BCryptGenRandom` with unsupported targets returning
  `NotSupported`; Linux TTY termios controls use the native kernel layout under
  libc linkage. Unsupported file operations are classified before
  submit onto bounded caller concurrency with no replay; OS internal storage is
  released before callbacks; paths, buffers, results, and capacities are
  caller-owned; `FsPoll` borrows caller descriptors through the shared M5 poll
  driver and does not poll paths. `FsEvent` keeps caller paths, native record
  buffers, and name storage bound to the handle; path preparation runs on the
  caller-supplied bounded executor touching only caller state, backend
  registration runs on the loop in the completion phase, and pending starts drain
  on stop/close. It reports platform flag differences and overflow, preserves raw
  OS codes on failures, delivers callbacks only in the completions phase, and
  drains stop/close cancellation asynchronously through the platform layer.
- `process` owns process lifecycle and signal watchers in
  `src/process/{process,signal}.zig`. Callbacks run only on the loop thread in
  the completion phase, never from a signal handler or worker, and tests use
  only self-owned children and signals.
- `platform` owns the shared POSIX layer, socket helpers, and Linux, kqueue, and
  Windows backends in `src/platform/platform.zig`, `src/platform/**/*.zig`,
  `src/platform/socket.zig`, `src/platform/datagram.zig`,
  `src/platform/posix/net.zig`, `src/platform/windows/net.zig`, and
  `src/platform/windows/winsock_startup.zig`. It uses compile-time dispatch, per-loop Linux
  ring setup and opcode probes with typed forced selection and documented epoll
  fallback, bounded SQ/CQ batches, stable target storage until the terminal
  target CQE, and distinct cancellation CQEs and callbacks. Ring core
  capabilities (poll_add, timeout, async_cancel, read/write) are separate from
  per-kind accept/connect/send/recv/sendmsg/recvmsg support; unsupported kinds
  report `NotSupported` without staging an SQE or replay, and select readiness
  before acceptance. Linux probes SENDMSG and RECVMSG independently; Linux
  recvmsg uses input `MSG_TRUNC` for original length while other POSIX targets
  report the output flag with copied length, and Windows overlapped datagram
  receive maps synchronous or deferred WSAEMSGSIZE to truncation. Shared
  observer, operation, and stream tokens keep disjoint
  namespace bits and generation masks. Windows stream submission validates
  arguments and probes AcceptEx/ConnectEx before binding, leaving pre-bind
  rejections unbound and rebindable while retaining post-bind wrapper
  association after slot rollback. Accepted POSIX sockets set nonblocking,
  CLOEXEC, and `SO_NOSIGPIPE` where available with raw errno preserved on setup
  failures. M5 descriptor poll uses persistent epoll/kqueue registration,
  one-shot io_uring rearm, and returns `error.NotSupported` on Windows IOCP.
  M8 adds `src/platform/pipe.zig`, `src/platform/tty.zig`,
  `src/platform/windows/pipe.zig`, and `src/platform/windows/stream.zig` for
  nonblocking POSIX descriptor I/O and one-shot pipe readiness, SIGPIPE-safe
  writes without global changes, Windows overlapped named-pipe validation and
  IOCP read/write hooks, and terminal/console capability and control wrappers.
- `testing` owns `tests/`, including the deterministic fake backend, injected
  clock, manual gates, `DeferredIo`/`GatedIo`/`FakeObserverBackend`/
  `BlockingWakeBackend`/`FakeStreamTransportState`/`FakeStreamBackend` fixtures
  in `tests/support/` (`deferred_io.zig`, `gated_io.zig`,
  `observer_backend.zig`, `blocking_wake_backend.zig`, `stream_transport.zig`,
  `stream_fixture.zig`, `fake_stream_backend.zig`), `stream_stubs.zig`
  (`support.UnsupportedStreamBackend`), `socket_pair.zig`,
  bounded waits, loopback and self-owned process fixtures, the
  `tests/check-test/layout_test.zig` grouped source and test/helper layout check
  including `tests/tcp-test/accept_queue_test.zig`, the syntactic
  `tests/fs-test/fs_event_hardening_test.zig` and platform fs_event cases, the
  `tests/check-test/style_test.zig` scan with helpers
  `style_{core,naming,rules,tree}.zig` over `build.zig`, `src/`, and `tests/`
  for naming, size, `<Area>: <behavior>` test strings, anonymous aggregation,
  comments/markers/builtins, and reason comments on empty catch/unreachable and
  literal `while (true)` only (syntactic, not bounds or type analysis), and
  `tests/platform-test/winsock_startup_test.zig` deterministic Winsock startup
  state checks, and
  stream core, TCP loopback, capability/fallback/no-replay, token isolation,
  teardown/rearm rollback, synthetic no-OS-code and late partial cancellation,
  close-drain, accepted-socket adoption/SIGPIPE suppression, Windows pre-bind
  validation, pipe/Unix-socket/TTY lifecycle including QueueFull, EOF, half-close,
  partial-write readiness resumption, shutdown ordering, active-write close
  drain, Linux pending-SIGPIPE/mask restoration, pipe-only backend rejection,
  SIGPIPE-safe raw errors, hermetic POSIX PTY controls, split window
  capabilities, Windows named-pipe broken writes/active cancellation/close drain,
  and synchronous rejection, callback-once,
  observer phase/poll, poll rearm rollback, async coalescing/typed send/close,
  and boundary coverage. Tests are written first and never weakened.
- `review` is an independent read-only gate over async I/O contracts, status
  accuracy, security, tests, formatting, documentation, and ownership.
- `release` owns build, Nix, checks, CI workflows, and Dependabot. The tree has
  build scaffolding, tests, and lint/test workflows in `.github/workflows/`;
  keep commands verified and never document unverified commands.
- `docs` owns human and agent documentation, GitHub templates, the roster, and
  client agent configuration. It keeps planned behavior labeled as planned and
  never edits skill contents, production sources, workflows, or Dependabot.
- `architect`, `developer`, `reviewer`, and `integrator` are the workflow
  roles. `architect`, `reviewer`, and `review` never edit files.

Role definitions mark unimplemented paths and policy-gated future paths as
planned until the corresponding approval and files land.

## Delivery Rules

1. Follow architect -> developer -> reviewer -> integrator for multi-part work.
2. Keep one owner per pull request scope and one writer per file.
3. The architect is read-only and produces scope, owners, acceptance criteria,
   risks, and checks.
4. The developer reports changed files, behavior covered, commands actually run,
   and unresolved risks. Never claim an unrun check passed.
5. The reviewer is read-only and reports severity-ranked findings with file and
   line references.
6. The integrator routes findings to owners, re-reviews changed areas, and
   verifies the final combined diff.
7. Cross-scope changes are handed to the owning agent instead of edited in the
   same pass.
8. No agent commits, pushes, tags, or opens a pull request unless the user
   explicitly asked.
9. Pull requests explain what changed and why, identify the change type, link
   issues when applicable, list verification commands and results, and carry an
   assignee and accurate labels.

## Required Checks

The M0-M8 build graph and implementation paths exist, including the generic
stream core, TCP, UDP, and pipes/TTY, plus the completed M9 filesystem baseline
and `fs_poll` descriptor readiness. Local Linux Debug and ReleaseSafe checks
cover the stream core, deterministic capability/fallback/token and teardown
cases, loopback TCP and UDP, pipe/TTY lifecycle on io_uring and forced epoll,
filesystem baseline planning/admission/cancellation, `fs_poll` fake plus live
epoll/io_uring readiness and close drain, and `fs_event` fake plus live
epoll/io_uring delivery, async path preparation, backpressure/race drain, raw
failure codes, rearm, cancellation, and close drain. Native Windows x86_64 Zig 0.17.1
verification on commit d7e2e76 passed 528/567 tests per suite with 39 skipped
per suite in Debug and ReleaseSafe, including M8/M9 Windows paths; see
TESTING.md for central evidence and guard notes. M8/M9 Windows/macOS/BSD
cross-target compile checks pass locally, and CI results are not asserted here.
Kqueue stream, UDP, pipe/TTY, and fs_event tests remain gated to native targets.
M9 correctness work and the native `fs_event` slice with async path preparation
are complete; M11 DNS/OS entropy is implemented (see TESTING.md for verification
status); M13/M17 parity and benchmark gates remain deferred, and
process, signal, and later slices are planned. Code changes use the
verified Zig commands recorded in
[CONTRIBUTING.md](CONTRIBUTING.md), including cross-target checks through
`zig build check -Dtarget=<target>`. Do not assert CI results that were not
observed.

Documentation and agent tooling changes use:

```sh
git diff --check
pre-commit run --all-files
git status --short
```

Also review relative links, balanced code fences, the 120-column limit,
the 600-line cap for non-documentation files, no emoji, JSON and TOML syntax,
symlink and skill parity, absent hooks and plugins, clean scope, and no generated
output or secrets. Run `graphify update .` after documentation changes and verify
the local graphify query path.

## Skill Coverage

| Skill | Loaded by |
| --- | --- |
| `zig-0-17` | loop, executor, stream, filesystem, process, platform, testing, release |
| `zig-best-practices` | loop, executor, stream, filesystem, process, platform, testing, review |
| `zig-testing` | loop, executor, stream, filesystem, process, platform, testing |
| `zig-tiger-style` | all roles except release and docs |
| `dod` | loop, executor, stream, filesystem, process, platform, testing |
| `pragmatic-functional-programming` | architect, reviewer, review, and domain specialists except testing |
| `codebase-design` | all roles except release, docs, and testing |
| `improve-codebase-architecture` | architect |
| `untangle-codebase` | architect, developer, reviewer, integrator, review |
| `grilling`, `grill-me` | architect |
| `github-git` | developer, reviewer, integrator, review, release, docs |
| `thermo-nuclear-code-quality-review` | reviewer, review |
| `ponytail` | architect, developer, reviewer, integrator, review, release, docs |
| `caveman` | docs |
| `context7` | docs |
| `domain-modeling` | docs |
| `nix-hermetic` | release |
| `nix-best-practices` | release |
| `graphify` | all roles |

## graphify

When `graphify-out/graph.json` exists, start every codebase question with
`graphify query "<question>"` before broad grep or source reads. Use
`graphify path` and `graphify explain` for relationships and concepts, and
`graphify affected` and `graphify god-nodes` for impact and hubs. Every
architect, developer, reviewer, and integrator handoff carries that rule.

Graphify runs locally only. Never dispatch graphify extraction subagents or
upload the corpus. Refresh with `graphify update .` after code or documentation
changes; `graphify-out/` is generated and gitignored. The graphify skill lives
only in the canonical `.agents/skills/graphify/` tree and is reached through the
client skill symlinks.
