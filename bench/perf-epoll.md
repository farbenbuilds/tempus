# Post-PR 8 Priority 2: Linux epoll persistent stream registration

This note records the approved Priority 2 slice from `TODO.md`: persistent
Linux epoll socket registration for TCP streams, TCP listeners, and UDP
sockets. The implementation keeps one edge-triggered registration per active
socket lifecycle (`EPOLL_CTL_ADD` once), issues `EPOLL_CTL_MOD` only for a
read/write interest delta, and deletes with `EPOLL_CTL_DEL` when the owning
handle closes. Other paths stay one-shot, including pipes, observers, and
non-epoll backends; one-shot updates still issue the required `MOD` even when
the requested interest is unchanged.

## Scope and behavior

- `src/platform/epoll.zig` and `src/platform/epoll_fault.zig` add persistent
  edge-triggered stream registration (`register_stream_fd`; `EPOLLET`, no
  `EPOLLONESHOT`) and a deterministic zero-default fault seam for raw-errno
  `MOD`/`DEL` injection. `update_fd` skips only no-delta updates on persistent
  edge slots and never skips `MOD` for one-shot or level-triggered slots;
  `finish_token_force` clears a token without a late `DEL` after bounded retry
  exhaustion.
- `src/platform/linux.zig` exposes `stream_persistent_supported`, true only for
  the epoll arm, plus failure-capturing rearm/finish and force-finish hooks.
  `src/platform/linux/stream_ops.zig` selects persistent registration for
  non-oneshot stream socket watches and preserves captured raw `Failure` values
  from epoll MOD/DEL attempts.
- `src/loop/stream_driver/attach.zig` computes wait interest from active
  waiters, records the bound handle and persistence mode, tracks per-wait waiter
  counts and dirty retry/teardown state, and synchronizes/retries waits. The
  stream driver keeps persistent waits active across round trips, narrows
  interest on direction changes, and tears waits down on handle close.
- Persistent waits retain their last armed interest while idle with no waiters;
  edge triggering suppresses idle readiness spin. A later waiter replaces the
  sticky interest with the active direction union via one `MOD` when it
  differs. Under wait-slot or epoll-registration capacity pressure the driver
  reclaims an idle persistent wait with `DEL` before returning `QueueFull`,
  while never reclaiming a wait with active slots.
- `cancel_for_handle` marks waits owned by the closing handle for teardown,
  cancels active slots while skipping intermediate persistent `MOD` before the
  shared wait `DEL`, then deletes idle waits. `src/loop/drive.zig`
  `run_closes` is gated by `stream_ops.close_pending_count()` so neither close
  callbacks nor descriptor close run while a wait remains. Idle teardown errors
  are recorded in liveness rather than swallowed; retries are bounded to eight
  attempts before force-clearing the epoll token so a reused fd cannot receive
  a late `DEL`, and the raw OS `Failure` remains available in
  `liveness.last_failure` for diagnostics.
- `retry_cancels` processes dirty waits only when `liveness.retry_waits` is
  nonzero, removing the prior waits-times-slots scan on every loop iteration.
  Wait generations reject stale driver tokens and fd reuse is covered by tests.

## Verification

The new tests live in `tests/platform-test/epoll_persistent_test.zig`,
`tests/platform-test/epoll_persistent_shared_test.zig`,
`tests/platform-test/epoll_persistent_fault_test.zig`, and
`tests/platform-test/epoll_persistent_reclaim_test.zig`, aggregated by direct
imports in `tests/main.zig` as required by the style and layout gates.

Red-first evidence before the initial implementation: the persistent TCP
round-trip test failed with `finish_calls` expected `0` and found `1` after the
first completion, the persistent UDP cancellation test failed with
`finish_calls` expected `0` and found `1`, the shared-waiter test failed with
active count expected `1` and found `0` after both waiters canceled, and the
EAGAIN test failed with `update_calls` expected `0` and found `1` on the old
one-shot rearm path.

Red-first evidence for the P2 hardening findings on the initial persistent
implementation: the callback-close DEL fault test failed with close callbacks
expected `0` and found `1` because idle teardown error was swallowed and close
was not gated; the bounded DEL fault test failed the same way before bounded
retry existed; the MOD fault test failed its raw-failure/retry assertions and
leaked wait cleanup; the wait-slot pressure test failed `QueueFull` at
`attach_wait` free-wait selection; the independent epoll-registration pressure
test failed `QueueFull` at `epoll.register_fd_mode`; and the shared-close test
failed with `update_calls` expected `1` and found `2` because of the redundant
MOD before the shared wait delete.

Final local evidence on the hardened tree:

```sh
nix develop --no-update-lock-file -c zig fmt --check .
nix develop --no-update-lock-file -c zig build
nix develop --no-update-lock-file -c zig build check
nix develop --no-update-lock-file -c zig build test --summary all
nix develop --no-update-lock-file -c zig build bench -Dbench-optimize=fast
# 21 cross targets: zig build -Dtarget=<target> and zig build check -Dtarget=<target>
```

On the rebased tree preserving main `df271ba` compact RSS profile, new test/build
wiring, and zix docs, `zig build test --summary all` passed `1850/1852` tests
(`925` passed, `1` skipped in each of Debug and ReleaseSafe, including P4 RSS
tests), the 21 cross-target build/check pairs passed, and
`zig build bench -Dbench-optimize=fast` passed all sections and all six
workloads on both forced backends with combined init allocations `54,016 B`
(epoll) and `54,088 B` (io_uring): the compact totals plus `1,024 B` wait-slot
growth, within the `56 KiB` P4 budget.

The suites cover deterministic epoll_ctl counts, deferred cancellation,
shared-waiter direction deltas and teardown, close ordering, callback-initiated
close, bounded persistent MOD/DEL retry with raw errno and forced cleanup, fd
reuse without late DEL, independent wait-slot and epoll-registration pressure,
reclamation of idle waits only, stale generation rejection, EAGAIN handling,
idle readiness without spin, required one-shot `MOD` rearm, and no leaked waits
or registrations.

## ReleaseFast measurements

Host for these provisional local measurements: Linux `7.3.11-artix1-1`
`x86_64`, AMD Ryzen AI 7 350, Zig `0.17.1`, ReleaseFast. Other Orca workers
were active in separate worktrees during the runs, so timing is provisional
and not a parity claim. Each timing cell is the median of three fresh isolated
processes. Syscall cells are one separate `strace -f -qq -c` pass and include
whole-process startup and teardown; backend syscall counters come from Tempus
metrics and exclude setup.

Commands:

```sh
nix develop --no-update-lock-file -c zig build bench-install -Dbench-optimize=fast
STRACE=/nix/store/78jn0lxqjgz4ahjzvvh4rvan7p607xph-strace-7.2/bin/strace
BIN=./zig-out/bin/tempus-bench
BASE=/tmp/tempus-d6ed6b9-baseline/bin/tempus-bench
for w in tcp_echo udp_exchange cancellation; do
  for i in 1 2 3; do
    "$BIN" --section=backends --workload=$w --backend=force_epoll
  done
  "$STRACE" -f -qq -c -o /tmp/opencode/perf-epoll/new-$w.trace \
    "$BIN" --section=backends --workload=$w --backend=force_epoll
  # Same loop with "$BASE" writes /tmp/opencode/perf-epoll/base-*.
done
```

The existing `/tmp/tempus-d6ed6b9-baseline` JSON and traces record
`epoll_ctl` counts `8097` (`tcp_echo`), `20033` (`udp_exchange`), and `4001`
(`cancellation`). A local baseline rerun reproduced those exact counts, and
fresh hardened-tree and rebased-tree ReleaseFast strace reruns reproduced the
persistent counts below unchanged.

### Whole-process `epoll_ctl` counts

| Workload | Baseline recorded | Local baseline rerun | Persistent epoll | Change vs 8097/20033/4001 |
| --- | ---: | ---: | ---: | ---: |
| `tcp_echo` | 8097 | 8097 | 113 | -98.6% |
| `udp_exchange` | 20033 | 20033 | 65 | -99.7% |
| `cancellation` | 4001 | 4001 | 129 | -96.8% |

The new counts include the single init-time eventfd `EPOLL_CTL_ADD`; Tempus
backend metrics report `112`, `64`, and `128` socket epoll_ctl calls
respectively, with `poll_syscalls` unchanged at `252`, `627`, and `32`.

### Matched local baseline versus persistent epoll

These timing cells were rerun on the rebased compact-profile tree; host
contention remained high, so only the unchanged syscall counts are treated as
stable evidence.

| Workload | Binary | Throughput ops/s | p50 us | p99 us | Peak RSS MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| `tcp_echo` | baseline | 110,855 | 113.7 | 321.7 | 2.95 |
| `tcp_echo` | persistent epoll | 126,586 | 118.8 | 166.8 | 2.82 |
| `udp_exchange` | baseline | 143,457 | 98.4 | 217.9 | 2.98 |
| `udp_exchange` | persistent epoll | 229,011 | 53.0 | 143.3 | 2.86 |
| `cancellation` | baseline | 554,548 | 85.3 | 427.9 | 2.94 |
| `cancellation` | persistent epoll | 1,547,417 | 28.3 | 208.7 | 2.82 |

Raw throughput trials in run order (three fresh processes each, baseline then
persistent): `tcp_echo` `110855, 101956, 133846` vs `224411, 124559, 126586`;
`udp_exchange` `155713, 143457, 133644` vs `299690, 221950, 229011`;
`cancellation` `554548, 668982, 420739` vs `1547417, 1502619, 1594190`.
Backend syscall totals stayed `8348`, `20659`, and `4032` for baseline versus
`364`, `691`, and `160` for persistent epoll; `ready_events` stayed `4032`,
`10000`, and `0`.

## Limitations

- This slice changes only the Linux epoll stream socket path. io_uring, kqueue,
  IOCP, pipes, observers, and generic one-shot behavior are unchanged.
- Persistent waits stay armed with sticky edge-triggered interest while idle,
  are reclaimed under wait-slot or epoll-registration pressure, and are checked
  only when dirty retry counts are nonzero; clean iterations perform no wait
  scan.
- Forced token cleanup after eight failed teardown attempts relies on descriptor
  close removing the kernel epoll registration; the cleared backend slot advances
  its generation so stale kernel events are ignored.
- Timing is provisional because other workers were active on the host and no
  competitor harness was rerun; this is not a Global Parity Gate pass.
- The measured values are single-host local diagnostics; the hosted
  `bench/README.md` tables and charts were intentionally not regenerated by
  this slice.
- `TODO.md`, `CODEBASE.md`, `TESTING.md`, and `PERFORMANCE.md` record this
  local slice, which later merged as PR #95; `bench/README.md` and generated
  charts were not edited by this slice and remain the hosted `d84a213` snapshot
  until the hosted refresh runs, and this is not a parity pass.
