# io_uring P3 performance and optional-feature report

Scope: Post-PR 8 Priority 3 items (Linux `io_uring` socket/cancellation polish
and opt-in capability-gated multishot recv / registered-buffer evaluation),
including the integrator P3 findings, integrated onto `df271ba` with the merged
P4 compact profile and zix docs preserved; the slice later merged as PR #94.
The P3 comparison baseline is
`df271ba` built in a separate worktree with the same compact benchmark profile;
an older `d6ed6b9` binary was only used for standalone earlier baselines. The
host is a 16-vCPU AMD Ryzen AI 7 350 running Linux 7.3.11 with Zig 0.17.1;
trials were pinned to CPU 8 with `taskset -c 8` while other desktop/agent
processes were active, so wall timings are provisional. No push or PR was made
for the reported measurement; committed hosted charts remain at `d84a213`
until the hosted refresh runs.

## What changed

- `src/platform/io_uring/state.zig`: O(1) intrusive free lists for oneshot and
  multishot slots (generation advancement preserved), staged-order index
  arithmetic without modulo, a last-staged oneshot hint, and
  `find_oneshot_by_token` skipping `cancel_requested` and
  `discard_completion` stale matches. `begin_cancel_oneshot_detail` resolves a
  slot once and returns the prior state for rollback.
- `src/platform/io_uring/cqe.zig` (new): pure CQE classification extracted
  from `state.zig` to keep that file under the 600-line limit.
- `src/platform/io_uring.zig` and `src/platform/io_uring/ops.zig`:
  `cancel_oneshot` uses the detail path; `cancel_stream_token` skips stale
  matches through `find_oneshot_by_token` and stays a no-op on repeated calls.
- `src/platform/io_uring/types.zig`: `BudgetConfig.validate` requires CQ
  headroom `cq_entries >= max_oneshot + max_multishot + cq_cancel_reserve + 1`
  in 64-bit arithmetic; `OneshotFlags.registered_buffer` records fixed-buffer
  work.
- `src/platform/io_uring/optional.zig`: registered fixed read/write marks the
  oneshot flag; `unregister_buffers` returns `error.Busy` while any fixed
  operation remains pinned or staged.
- `src/platform/linux.zig`: `cancel_token` dispatches to
  `IoUringBackend.cancel_stream_token`.
- `tests/platform-test/io_uring_state_extra_test.zig`: duplicate stale-token
  lookup, staged-order head/tail wrap, free-list exhaustion/recycle, multishot
  exhaustion/cancel teardown, and duplicate cancel CQE tests.
- `tests/platform-test/io_uring_ops_test.zig`: live duplicate-token
  `cancel_stream_token` idempotence test.
- `tests/platform-test/io_uring_state_test.zig`, `io_uring_test.zig`: exact
  CQ-headroom boundaries including 64-bit overflow rejection; updated custom
  ring budgets to the new invariant.
- `tests/platform-test/io_uring_optional_test.zig`: multishot recv exhaustion
  release/resubmit and registered-buffer unregister-waits-for-reap lifecycle
  tests.
- `bench/io_uring_optional_bench.zig` + `bench/io_uring_optional_support.zig`
  (new): scalar/default-disabled versus multishot/fixed comparison with spin
  and bounded-block wait modes, explicit payload checks, per-op CPU p50/p99,
  backend counters, and strace-compatible runs.
- `bench/io_uring_profile.zig` (new): reproducible `perf_event_open` user-space
  IP sampler (100,000-cycle period, kernel/hv excluded) plus backend counters
  for fixed-seed workloads, using the shared compact
  `workloads.bench_config.capacity` profile merged by P4.
- `build.zig`, `tests/check-test/layout_test.zig`, `CODEBASE.md`,
  `AGENT_DIRECTORY.md`, `TODO.md`: registered `cqe.zig`, the new bench modules,
  `bench-optional`, `bench-optional-install`, and `profile-install`; P3 items
  updated; P4 untouched.

## Red/green and deterministic bounds

- Red (reverting only `BudgetConfig.validate`): `zig build test-debug
  --summary all` failed 2 tests with `expected error.InvalidArgument, found
  void` in `io_uring_state_test.zig:84` and `io_uring_test.zig:157`. Green after
  the fix: both pass, including exact boundary acceptance (`cq_entries = 11`
  with `max_oneshot = 4`, `max_multishot = 4`, `cq_cancel_reserve = 2`), one
  below rejection (`10`), default boundary (`97` accepted, `96` rejected), and
  `u32` overflow rejection.
- Red (reverting only the stale-token skip and `cancel_stream_token` guard):
  `zig build test-debug --summary all` failed
  `Platform io_uring: stream token cancel skips stale matches and stays
  idempotent` with `expected 2, found 1`, and failed the state duplicate-token
  case after the hinted stale slot masked the live same-token slot. Green after
  the fix: the second cancellation reaches the live slot and the third call is
  a no-op.
- Staged wrap and free-list exhaustion tests pass in Debug and ReleaseSafe:
  staged head/tail arithmetic crosses capacity wrap, exhausted oneshot and
  multishot free lists return `QueueFull`, released/rolled-back slots recycle
  with fresh generations, and rolled-back slots are reused only after release.
- Optional default test `disabled by default returns NotSupported` remains
  green; benchmark scalar/default scenarios assert `Config{}` has all optional
  flags disabled. Optional benchmark payload checks compare every payload byte
  for scalar recv, multishot buffers, and fixed/default pipe read/write.

## Actual profiling evidence

Build and run:

```sh
nix develop --no-update-lock-file -c sh -c \
  'zig build profile-install -Dbench-optimize=fast'
taskset -c 8 ./zig-out/bin/tempus-io-uring-profile \
  --workload=tcp_echo --iterations=20000 > /tmp/profile-tcp-1024.json
taskset -c 8 ./zig-out/bin/tempus-io-uring-profile \
  --workload=tcp_echo --iterations=50000 --payload-len=16 > /tmp/profile-tcp-16.json
taskset -c 8 ./zig-out/bin/tempus-io-uring-profile \
  --workload=udp_exchange --iterations=20000 > /tmp/profile-udp-512.json
taskset -c 8 ./zig-out/bin/tempus-io-uring-profile \
  --workload=udp_exchange --iterations=50000 --payload-len=16 > /tmp/profile-udp-16.json
taskset -c 8 ./zig-out/bin/tempus-io-uring-profile \
  --workload=cancellation --iterations=100000 > /tmp/profile-cancel.json
```

The profile executable is ET_EXEC, so emitted IPs can be symbolized directly
with `addr2line -f -C -e ./zig-out/bin/tempus-io-uring-profile <ip...>`.
Aggregate function counts from the five runs:

| Profile run | CPU ms | Samples | Lost | Submit syscalls | SQEs submitted | Ready events | SQEs/submit |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `tcp_echo` 1024 B, 20k | 83.19 | 1,710 | 0 | 2,502 | 80,064 | 80,048 | 32.0 |
| `tcp_echo` 16 B, 50k | 103.54 | 776 | 0 | 6,252 | 200,064 | 200,048 | 32.0 |
| `udp_exchange` 512 B, 20k | 63.98 | 1,017 | 0 | 2,501 | 80,032 | 80,016 | 32.0 |
| `udp_exchange` 16 B, 50k | 104.05 | 831 | 0 | 6,251 | 200,032 | 200,016 | 32.0 |
| `cancellation`, 100k | 42.80 | 461 | 0 | 1,563 | 200,000 | 100,000 | 128.0 |

Observed IP samples (top function groups by count, total samples in run):

| Function group | tcp 1024 B | tcp 16 B | udp 512 B | udp 16 B | cancellation |
| --- | ---: | ---: | ---: | ---: | ---: |
| `mem.eqlBytes` + generated `isNotEqual` | 1,399 (81.8%) | 1 (0.1%) | 700 (68.8%) | 1 (0.1%) | 0 (0.0%) |
| `Request.cmpxchg_control_atomic` | 51 (3.0%) | 142 (18.3%) | 63 (6.2%) | 156 (18.8%) | 84 (18.2%) |
| `loop.handles` transitions/alive deltas | 20 (1.2%) | 49 (6.3%) | 30 (2.9%) | 55 (6.6%) | 28 (6.1%) |
| `cqe` + `RingState.classify_cqe_mode` | 30 (1.8%) | 76 (9.8%) | 31 (3.0%) | 97 (11.7%) | 50 (10.8%) |
| `Io.Mutex` lock/state/unlock | 41 (2.4%) | 82 (10.6%) | 31 (3.0%) | 92 (11.1%) | 38 (8.2%) |
| `IoUringBackend.poll` | 5 (0.3%) | 30 (3.9%) | 8 (0.8%) | 42 (5.1%) | 20 (4.3%) |
| `stream_driver` submit/find/cancel helpers | 30 (1.8%) | 61 (7.9%) | 26 (2.6%) | 77 (9.3%) | 68 (14.8%) |
| `drive.deliver_completion` | 4 (0.2%) | 5 (0.6%) | 1 (0.1%) | 10 (1.2%) | 0 (0.0%) |

This actual profile replaces the earlier speculation: on the default 1024 B
TCP and 512 B UDP benchmark specs, Tempus workload payload validation
(`std.mem.eql` over 1024/512 bytes) dominated user-space CPU at about 69-82%;
`stream_driver.process_events` did not appear in the top functions, and driver
submit/find helpers were only around 1.8-2.6% of samples. With a 16-byte payload
to reduce validation cost, the exposed TCP/UDP user-space costs were spread
across request atomic transitions (18-19%), handle and liveness transitions
(6-7%), mutex traffic (11%), CQE classification/dispatch (10-12%), and
stream-driver submit/find helpers (8-9%). Cancellation showed request atomics
at 18%, CQE classification around 11%, mutex around 8%, and stream-driver
cancel/lookup/submit around 15%. The kernel syscall path still batched 32 SQEs
per submit for TCP/UDP and 128 for cancellation with zero reap syscalls in
these runs; cancellation polls were 3,125 over 100k operations while submit
syscalls stayed 1,563.

## Full compact backend workload comparison

ReleaseFast `force_io_uring` on the merged P4 compact benchmark profile,
7 fresh-process trials per series/workload, `taskset -c 8`, P3 baseline
(`df271ba`) and integrated changed tree interleaved with alternating order;
medians shown. Backend syscalls are Tempus counters; the separate whole-process
`strace -f -qq -c` pass is a single pass per series/workload.

| Workload | Revision | Ops/s | p50 us | p99 us | CPU ns/op | Peak RSS KiB | Backend syscalls |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| timer_churn | baseline | 20,662,736 | 9.87 | 37.36 | 48.0 | 2952 | 0 |
| timer_churn | changed | 23,543,205 | 9.84 | 30.98 | 42.0 | 2952 | 0 |
| async_wake | baseline | 409,426 | 1.25 | 1.59 | 2429.0 | 3588 | 9998 |
| async_wake | changed | 408,289 | 1.24 | 1.59 | 2443.0 | 3592 | 9996 |
| tcp_echo | baseline | 238,002 | 61.03 | 105.93 | 3440.0 | 2900 | 252 |
| tcp_echo | changed | 240,695 | 61.28 | 94.25 | 3404.0 | 2900 | 252 |
| udp_exchange | baseline | 342,112 | 45.44 | 62.55 | 2496.0 | 2928 | 627 |
| udp_exchange | changed | 342,981 | 45.34 | 63.47 | 2484.0 | 2932 | 627 |
| cancellation | baseline | 1,847,675 | 25.54 | 165.59 | 539.0 | 2888 | 32 |
| cancellation | changed | 2,044,435 | 24.75 | 133.60 | 487.0 | 2880 | 32 |
| close_drain | baseline | 11,014,307 | 2.94 | 4.71 | 90.0 | 2856 | 0 |
| close_drain | changed | 10,685,358 | 2.96 | 6.43 | 93.0 | 2848 | 0 |

`timer_churn`, `async_wake`, `tcp_echo`, `udp_exchange`, and `close_drain` do
not exercise the changed stale-token/budget hot paths beyond shared state; their
spread is host contention/frequency variance. `cancellation` improved about
10.6% throughput, about 9.6% CPU/op, and reduced p99 latency under the same
syscall counts. Peak RSS stayed on the compact P4 profile (about 2.85-3.59 MiB
across these io_uring workloads), preserving the merged P4 budget.

Separate whole-process strace totals from the current compact tree:

| Workload | Revision | Strace total | `io_uring_enter` |
| --- | --- | ---: | ---: |
| tcp_echo | baseline / changed | 599 / 599 | 256 / 256 |
| udp_exchange | baseline / changed | 846 / 846 | 631 / 631 |
| cancellation | baseline / changed | 315 / 315 | 36 / 36 |

## Optional benchmark measurements

ReleaseFast `bench-optional-install`, 50,000 iterations per fresh process, 7
trials per scenario/variant/wait, CPU 8 pinned; medians shown. `spin` polls
with `poll(0)` up to 4,096 bounded attempts; `block` polls with a 1 ms finite
timeout up to 64 bounded attempts. Payload is 64 bytes; multishot uses a
4-buffer provided ring; registered I/O uses a pipe with two registered iovecs.
CPU p99 is the p99 of per-op process CPU deltas; `strace` is one separate
whole-process `strace -f -qq -c` pass.

| Scenario | Variant | Wait | Ops/s | p50 us | p99 us | CPU ns/op | CPU p99 | RSS KiB | Backend sys | Strace (enter) |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| multishot_recv | scalar (default) | spin | 564780 | 1.61 | 2.35 | 1198 | 1512 | 3292 | 50000 | 200089 (50005) |
| multishot_recv | scalar (default) | block | 510779 | 1.81 | 1.88 | 1397 | 1312 | 3292 | 50000 | 200089 (50005) |
| multishot_recv | multishot | spin | 560679 | 1.62 | 1.70 | 1172 | 1072 | 3296 | 1 | 150095 (7) |
| multishot_recv | multishot | block | 550714 | 1.62 | 2.44 | 1192 | 1523 | 3296 | 1 | 150095 (7) |
| registered | default | spin | 1683422 | 0.47 | 0.51 | 592 | 511 | 3296 | 100000 | 200082 (100004) |
| registered | default | block | 872228 | 1.01 | 1.07 | 1144 | 1072 | 3296 | 100000 | 200082 (100004) |
| registered | fixed | spin | 1584356 | 0.50 | 0.56 | 629 | 561 | 3296 | 100000 | 200084 (100004) |
| registered | fixed | block | 864382 | 1.01 | 1.07 | 1154 | 1072 | 3296 | 100000 | 200084 (100004) |

Both optional capabilities probed true on this host. Multishot recv cut backend
syscalls from 50,000 to 1 and whole-process `io_uring_enter` from 50,005 to 7
(remaining syscalls are setup, `sendto`, and clock reads), but throughput/CPU
were effectively at parity (about -0.7% throughput, -2.2% CPU/op). Registered
fixed I/O measured slightly slower than the default pipe path (about -5.9%
throughput, +6.3% CPU/op) with identical syscall counts. Bounded-block waiting
halved registered-path throughput in this benchmark because each finite wait
stages a timeout SQE and enters the kernel differently (SQEs submitted double,
p50 rises to 1.01 us); spin is retained for latency-sensitive comparisons.
Defaults remain off: `enable_multishot`, `enable_registered_buffers`, and
`enable_registered_files` are false, and scalar/default scenarios assert the
default config. No optional feature is enabled by default.

## Commands run

```sh
nix develop --no-update-lock-file -c sh -c 'zig fmt --check .'
nix develop --no-update-lock-file -c sh -c 'zig build'
nix develop --no-update-lock-file -c sh -c 'zig build check'
nix develop --no-update-lock-file -c sh -c 'zig build test --summary all'
git worktree add --detach /tmp/tempus-p3-baseline df271ba
(cd /tmp/tempus-p3-baseline && \
  nix develop --no-update-lock-file -c zig build bench-install -Dbench-optimize=fast)
nix develop --no-update-lock-file -c sh -c 'zig build bench -Dbench-optimize=fast'
nix develop --no-update-lock-file -c sh -c \
  'zig build bench-install bench-optional-install profile-install -Dbench-optimize=fast'
nix develop --no-update-lock-file -c sh -c 'zig build -Doptimize=ReleaseFast'
./zig-out/bin/tempus-io-uring-optional-bench \
  --scenario=multishot_recv --variant=multishot --wait=spin --iterations=50000
./zig-out/bin/tempus-io-uring-profile \
  --workload=cancellation --iterations=100000
/nix/store/78jn0lxqjgz4ahjzvvh4rvan7p607xph-strace-7.2/bin/strace \
  -f -qq -c -- taskset -c 8 ./zig-out/bin/tempus-bench \
  --section=backends --backend=force_io_uring --workload=cancellation
git diff --check
```

## Deferred integration and limitations

- Optional multishot/registered paths remain backend-level; they are not wired
  into `stream_driver`, TCP, or UDP adapters, and registered fixed I/O covers
  `READ_FIXED`/`WRITE_FIXED` pipe operations only.
- The TCP/UDP default-payload profile is dominated by the fixed-seed workload's
  payload comparison; small-payload and cancellation profiles expose the
  driver/CQE costs, but host contention/frequency variation still makes wall
  timings provisional. Rerun the same commands on an idle host before claiming
  stable parity.
- No changes were made to `src/loop/stream_driver.zig`, `src/network/tcp/`,
  `src/network/udp/`, `src/loop/loop.zig`, or P4 memory-budget paths; the P4
  compact benchmark profile remains unchanged (the P4 slice merged separately
  as PR #92, while the Global Parity Gate remains open).
