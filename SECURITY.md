# Security Policy

## Reporting a Vulnerability

GitHub private vulnerability reporting is disabled for this repository. Do not
open a public issue containing vulnerability details, exploit steps, crash
dumps, buffers, paths, credentials, or reproduction data.

Contact the maintainer, [@farbenbuilds](https://github.com/farbenbuilds),
through GitHub first to establish a private channel. If a public issue is the
only available contact path, state only that you need a private security contact
and wait for a reply. Do not send vulnerability details in the initial public
message.

Once a private channel is established, include:

- a description of the issue and its potential impact,
- the affected commit or release, if any,
- platform, architecture, and backend (Linux io_uring, Linux epoll, kqueue, or
  Windows IOCP),
- reproduction steps or a minimal program,
- actual or potential impact,
- any suggested mitigation.

## Current State

The repository contains documentation, the license, Nix development shells, the
M0 build graph and public error surface (`src/root.zig`, `src/core/error.zig`), the M1
loop and lifecycle layer (`src/loop/loop.zig`, `src/loop/*.zig`, `src/core/handle.zig`,
`src/core/request.zig`, `src/core/completion.zig`, and `src/loop/timer.zig`), the M2 POSIX and
Linux platform layer (`src/platform/platform.zig` and `src/platform/*.zig`), the M3
kqueue and Windows IOCP backends, the M4 executor and work layer
(`src/executor/executor.zig`, `src/executor/state.zig`, `src/executor/work.zig`), and the M5
observer/async layer (`src/loop/observers.zig`, `src/loop/async.zig`,
`src/loop/{drive,snapshot,observers_driver,poll_rearm,async_driver}.zig`) and
the M6 generic stream core (`src/stream/{stream,requests,admission}.zig`) with
deterministic and local live tests including `tests/observers-test/`, `tests/async-test/`,
`tests/stream-test/`, fixtures `FakeObserverBackend`, `BlockingWakeBackend`,
and `FakeStreamTransport`. TCP, UDP, pipes/TTY, filesystem, DNS, random,
process, and signal runtime layers, examples, packaging, and release do not
exist yet. This policy applies to the library and tooling as they are added.

## Scope

Security-relevant areas include:

- Memory safety and data races: handle and request lifetimes, caller-owned
  storage, borrowed buffers, completion queue handoff, atomics and memory
  ordering, and caller-supplied `std.Io` executor lifetime and task shutdown.
- Ownership and lifecycle: use-after-free across cancel or close, double
  completion, callbacks after handle memory release, and descriptor or socket
  double close.
- Cancellation: queued removal races, in-flight cancellation on POSIX and
  Windows, waiting for backend records before callbacks, and buffer lifetime
  through cancellation. For io_uring, cancellation CQEs,
  `IORING_CQE_F_MORE` continuations (more completions may follow), and user
  callbacks must stay distinct, and storage must remain stable until the
  terminal target CQE.
- Loop and queue bounds: integer overflow in lengths and timeouts, unbounded
  queues, starved timers or checks, panic from untrusted input, and busy waiting.
- Platform boundaries: io_uring setup/opcode probing, SQ/CQ memory, registered
  files and buffers, multishot accept/recv, epoll, kqueue, and IOCP error
  mapping, Win32 handle and Winsock socket ownership, descriptor inheritance,
  signal and process event handling, and path or address conversion. Selection
  is once per loop at init with no live switch or replay; auto selection falls
  back only on unavailable, blocked, or unsupported baseline probes, resource
  and unexpected errors propagate, and an explicitly forced ring fails typed
  when unavailable.
- Filesystem, DNS, and random requests (planned) plus work requests
  (implemented): path handling, address result capacity, temporary OS allocation
  release, entropy source correctness, and bounded work admission and
  cancellation.
- Concurrency policy: callbacks executing off the loop thread or while internal
  locks are held; misuse of `std.Io.async` to offload blocking loop work;
  unbounded `std.Io.concurrent` submissions or missing
  `error.ConcurrencyUnavailable` backpressure.
- Observer and async handles (M5): stale poll registration tokens, generation
  wrap or truncation, bounded poll rearm retry/rollback, one-shot cancel retry and
  close drain ordering, unsupported Windows IOCP descriptor poll, cross-thread
  sender accounting, typed `Closing`/`Busy`/`QueueFull` send outcomes, coalesced
  wake loss or duplication, producer lifetime across close, and close callbacks
  racing in-flight senders.

## Supported Versions

No release exists yet. Once tagged releases exist, security fixes target the
latest tagged release. `main` and pre-release branches are development branches
and receive fixes at the maintainer's discretion.

## Disclosure Policy

The maintainer will acknowledge a report through the agreed private channel,
confirm the affected range, prepare a fix, and coordinate disclosure. Please
allow reasonable time for a fix before public disclosure. Credit is given to
reporters who request it.

## Security Expectations for Contributors

- Treat caller lengths, paths, addresses, and all OS results as untrusted input.
- Keep callbacks on the loop thread and never hold internal locks during user
  code.
- Prefer caller-supplied `std.Io` and `std.Io.Threaded`; never rely on
  `std.Io.async` to offload blocking loop work. Bound `concurrent_limit` and
  treat `error.ConcurrencyUnavailable` as backpressure.
- Guarantee exactly-once completion for accepted requests and wait for executor
  task or backend quiescence before cancel or close callbacks.
- Do not log buffer contents, addresses, secrets, or payload bytes.
- Keep queues and drain budgets bounded and use checked arithmetic at OS
  boundaries.
- Do not treat io_uring opcodes, registered resources, or multishot as
  guaranteed; probe per loop at init and never assume a kernel version.
- Do not disable runtime safety or weaken assertions and bounds.
- For every security fix, specify first a deterministic failing test for the
  intended reason, then make the minimal change, then refactor and rerun; see
  [TESTING.md](TESTING.md).
- Do not publish vulnerability details before coordinated disclosure.
