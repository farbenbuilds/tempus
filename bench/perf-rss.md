# Benchmark Peak RSS Attribution and Compact Capacity Profile

This note records the Priority 4 RSS investigation from the post-PR 8 backlog;
the slice merged as PR #92, and later P2/P3 slices preserve this compact
benchmark profile. It covers benchmark
init-time allocation attribution, explicitly scoped VmHWM and VmRSS snapshots before and after loop
init, and the measured compact capacity profile. Library defaults, workload sizes, platform code,
`src/loop/stream_driver.*`, and `scripts/*` are unchanged. These measurements are diagnostic only; the
Global Parity Gate remains open.

## Changed Files

- `bench/memory_profile.zig`: snapshots Linux `VmHWM`/`VmRSS` only for isolated Linux runs, attributes
  every loop, driver, and backend allocation by table against live bytes, rejects overcounts in every
  build mode, and emits `init_memory` in benchmark JSON records.
- `bench/parity.zig`: captures before/after-init RSS with an explicit `rss_scope` and table attribution
  around loop init, and sizes both Linux backends and loop storage from the shared capacity profile.
- `tests/perf-test/perf_bench_config.zig`: shared benchmark capacity profile and backend limits.
- `tests/perf-test/workloads.zig`: re-exports the shared capacity profile.
- `tests/perf-test/linux_backend_test.zig`: adds deterministic RSS budget, both-backend capacity-bound
  coverage for all six workloads, exact live-byte attribution and overcount rejection checks, zero
  post-init allocation and zero live-byte checks, and pins the full workload sizes.
- `bench/perf-rss.md`: this measurement and evaluation record.

No changes were made to `src/loop/loop.zig` or `src/loop/config.zig`; see the layout evaluation below.

## Capacity Profile

The previous benchmark profile requested 512-entry loop tables, default epoll registration storage
(1024 slots), and a 256/1024/512/128/256 io_uring ring budget. The compact profile keeps full workload
sizes and exercises the true maximums:

| Setting | Before | After | Reason |
| --- | ---: | ---: | --- |
| `handle_capacity_max` | 512 | 256 | `timer_churn` uses 256 handles |
| `timer_capacity_max` | 512 | 256 | `timer_churn` arms 256 timers |
| `completion_capacity_max` | 512 | 128 | 64 cancellation callbacks can resubmit before decrement |
| `op_capacity_max` | 512 | 64 | Library default; file ops do not run in the six workloads |
| `stream_op_capacity_max` | 512 | 64 | 64 concurrent cancellation sockets; TCP/UDP peak is lower |
| `timer_batch_max` | 64 | 64 | Unchanged fairness bound |
| `poll_event_batch_max` | 128 | 64 | Matches epoll event and io_uring CQE batch bounds |
| `completion_batch_max` | 64 | 64 | Unchanged fairness bound |
| `close_batch_max` | 128 | 64 | `close_drain` closes 64 handles in one batch |
| `async_batch_max` | 64 | 32 | `async_wake` and `close_drain` use at most 32 async handles |
| `epoll_max_registrations` | 1024 | 96 | 64 cancellation sockets plus bounded headroom |
| `io_uring_sq_entries` | 256 | 128 | 64 receive plus 64 cancel SQEs staged before first submit |
| `io_uring_cq_entries` | 1024 | 256 | Covers user completions plus 96 control cancel reserves |
| `io_uring_cq_cancel_reserve` | 512 | 96 | 64 simultaneous cancellation control SQEs plus headroom |
| `io_uring_max_oneshot` | 256 | 64 | 64 active sockets at the cancellation peak |

## Init Allocation Attribution

Attribution reconciles the catalogued loop, driver, and backend slices against CountingAllocator
`live_bytes`. Any shortfall is recorded as `other.unattributed`; any excess returns
`error.ProfileOvercount` instead of relying on an assertion that ReleaseFast removes. Tests assert
exact equality with zero unattributed/overcount bytes on both Linux backends, including the rejection
path. Before numbers are from the d6ed6b9 tree with the old profile, captured with the same attribution
helper. After numbers come from isolated `--section=backends --backend=<backend> --workload=<workload>`
runs on the ReleaseFast binary; every table sums exactly to CountingAllocator `live_bytes` and
`bytes_allocated` (52,992 B epoll, 53,064 B io_uring) with zero unattributed bytes.

### Epoll

| Table | Before (B) | After (B) | Delta (B) |
| --- | ---: | ---: | ---: |
| `loop.poll_registry` | 32768 | 16384 | -16384 |
| `driver.stream_slots` | 57344 | 7168 | -50176 |
| `loop.timer_entries` | 12288 | 6144 | -6144 |
| `loop.handle_hot` | 8192 | 4096 | -4096 |
| `backend.epoll.slots` | 24576 | 2304 | -22272 |
| `driver.ops_slots` | 16384 | 2048 | -14336 |
| `driver.stream_waits` | 16384 | 2048 | -14336 |
| `loop.handle_ptrs` | 4096 | 2048 | -2048 |
| `loop.timer_pointers` | 4096 | 2048 | -2048 |
| `backend.epoll.cancel_queue` | 16384 | 1536 | -14848 |
| `backend.epoll.ready_events` | 1024 | 1024 | +0 |
| `loop.deferred_events` | 2048 | 1024 | -1024 |
| `loop.handle_free` | 2048 | 1024 | -1024 |
| `loop.retained_completions` | 4096 | 1024 | -3072 |
| `backend.epoll.raw_events` | 768 | 768 | +0 |
| `loop.close_batch` | 1024 | 512 | -512 |
| `loop.observer_batch` | 1024 | 512 | -512 |
| `loop.timer_batch` | 512 | 512 | +0 |
| `loop.active_bits` | 768 | 384 | -384 |
| `loop.closing_bits` | 768 | 384 | -384 |
| `backend.stream_waits` | 0 | 0 | +0 |
| **Total** | **206592** | **52992** | **-153600** |

Category totals after init: loop 36,096 B, driver 11,264 B, backend 5,632 B, other 0 B.
Total allocation calls: 20 before and 20 after (same table count, smaller capacities).

These totals are for the standalone Priority 4 tree and therefore qualify the standalone measurement.
A separate combined epoll+RSS snapshot (persistent epoll adds fields to the shared wait record, growing
each of the 64 wait slots by 16 B) grows init bytes by 1,024 B on both backends: driver bytes become
12,288 B and totals become 54,016 B (epoll) and 54,088 B (io_uring).

### io_uring

| Table | Before (B) | After (B) | Delta (B) |
| --- | ---: | ---: | ---: |
| `loop.poll_registry` | 32768 | 16384 | -16384 |
| `driver.stream_slots` | 57344 | 7168 | -50176 |
| `loop.timer_entries` | 12288 | 6144 | -6144 |
| `loop.handle_hot` | 8192 | 4096 | -4096 |
| `driver.ops_slots` | 16384 | 2048 | -14336 |
| `driver.stream_waits` | 16384 | 2048 | -14336 |
| `loop.handle_ptrs` | 4096 | 2048 | -2048 |
| `loop.timer_pointers` | 4096 | 2048 | -2048 |
| `backend.io_uring.oneshot_slots` | 6144 | 1536 | -4608 |
| `backend.io_uring.raw_cqes` | 2048 | 1024 | -1024 |
| `backend.io_uring.ready_events` | 2048 | 1024 | -1024 |
| `backend.stream_waits` | 4096 | 1024 | -3072 |
| `loop.deferred_events` | 2048 | 1024 | -1024 |
| `loop.handle_free` | 2048 | 1024 | -1024 |
| `loop.retained_completions` | 4096 | 1024 | -3072 |
| `backend.io_uring.staged_order` | 1024 | 512 | -512 |
| `loop.close_batch` | 1024 | 512 | -512 |
| `loop.observer_batch` | 1024 | 512 | -512 |
| `loop.timer_batch` | 512 | 512 | +0 |
| `backend.io_uring.multishot_slots` | 384 | 384 | +0 |
| `loop.active_bits` | 768 | 384 | -384 |
| `loop.closing_bits` | 768 | 384 | -384 |
| `backend.io_uring.provided_buffers` | 192 | 192 | +0 |
| `backend.io_uring.wake_buf` | 8 | 8 | +0 |
| **Total** | **179784** | **53064** | **-126720** |

Category totals after init: loop 36,096 B, driver 11,264 B, backend 5,704 B, other 0 B.
Total allocation calls: 24 before and 24 after (same table count, smaller capacities and ring mapping).
In the combined epoll+RSS snapshot described above, the same 1,024 B wait-slot growth applies.

Init allocation reduction is 153,600 B (-74.3%) for epoll and 126,720 B (-70.5%) for io_uring.

## VmHWM and VmRSS Measurements

`VmHWM` is a process-lifetime high-water mark and the allocator can reuse pages freed by earlier loops.
Per-init RSS is therefore captured only for an isolated Linux run: one selected workload, one forced
backend, and a `backends` or `parity` section in a fresh process. The JSON `init_memory.rss_scope`
field reports `isolated_linux_process` for those runs, `non_isolated_run` for multi-workload or
multi-backend invocations, and `unsupported_platform` on non-Linux targets; non-isolated and non-Linux
scopes emit zero before/after RSS and never attribute process RSS to loop init.

Local host: Linux `7.3.11-artix1-1` `x86_64`, AMD Ryzen AI 7 350 w/ Radeon 860M, Zig `0.17.1`,
ReleaseFast. Reproducible commands from a clean worktree with the baseline checked out separately:

```sh
git worktree add --detach /tmp/tempus-p4-baseline d6ed6b9
nix develop --no-update-lock-file -c zig build bench-install -Dbench-optimize=fast
(cd /tmp/tempus-p4-baseline && \
  nix develop --no-update-lock-file -c zig build bench-install -Dbench-optimize=fast)
for backend in force_epoll force_io_uring; do
  for workload in timer_churn async_wake tcp_echo udp_exchange cancellation close_drain; do
    for trial in 1 2 3; do
      zig-out/bin/tempus-bench --section=backends --backend=$backend --workload=$workload
      /tmp/tempus-p4-baseline/bin/tempus-bench --section=backends \
        --backend=$backend --workload=$workload
    done
  done
done
```

Each cell is the median of three fresh-process ReleaseFast runs. Timing samples are local diagnostics
only; allocation and RSS values are the evidence, and no parity claim is made.

| Backend | Workload | Baseline VmHWM (B) | After VmHWM (B) | Delta (B) | Delta |
| --- | --- | ---: | ---: | ---: | ---: |
| epoll | timer_churn | 3145728 | 3002368 | -143360 | -4.6% |
| epoll | async_wake | 3801088 | 3661824 | -139264 | -3.7% |
| epoll | tcp_echo | 3096576 | 2957312 | -139264 | -4.5% |
| epoll | udp_exchange | 3125248 | 2981888 | -143360 | -4.6% |
| epoll | cancellation | 3076096 | 2940928 | -135168 | -4.4% |
| epoll | close_drain | 3043328 | 2904064 | -139264 | -4.6% |
| io_uring | timer_churn | 3153920 | 3014656 | -139264 | -4.4% |
| io_uring | async_wake | 3817472 | 3682304 | -135168 | -3.5% |
| io_uring | tcp_echo | 3112960 | 2969600 | -143360 | -4.6% |
| io_uring | udp_exchange | 3141632 | 3002368 | -139264 | -4.4% |
| io_uring | cancellation | 3088384 | 2957312 | -131072 | -4.2% |
| io_uring | close_drain | 3055616 | 2920448 | -135168 | -4.4% |

Representative init-time RSS transitions in a fresh isolated process (one run each; page faults
vary by a few KiB):

| Backend | VmHWM before init | VmRSS before init | VmHWM after init | VmRSS after init | Delta (B) | Delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| epoll | 2494464 | 2494464 | 2678784 | 2678784 | 184320 | 180 KiB |
| io_uring | 2490368 | 2490368 | 2764800 | 2764800 | 274432 | 268 KiB |

The compact profile raises init RSS by 184,320 B (180 KiB) for epoll and 274,432 B (268 KiB) for
io_uring. The old profile's init RSS transition was not captured by its baseline binary (which predates
`init_memory`), so no old-profile RSS delta is claimed; its requested loop storage was 206,592 B
(epoll) and 179,784 B (io_uring). The remaining process-lifetime delta includes allocator metadata,
stack/thread pages, and backend ring mappings rather than requested loop storage.

## Verification Contract

The deterministic tests under `tests/perf-test/linux_backend_test.zig` cover:

- the 56 KiB init-bytes budget and compact capacity pins on both Linux backends;
- all six full-size workloads on both forced backends with `alloc_calls == 0` after init,
  `live_bytes_after_deinit == 0`, complete iteration counts, zero failures, expected byte totals, and
  zero post-init allocator activity;
- exact attribution equality against `live_bytes`, zero `other.unattributed`/overcount bytes, and
  `error.ProfileOvercount` rejection on both backends;
- RSS scope classification and zeroed RSS fields for non-isolated and unsupported scopes.

Reproducible checks:

```sh
nix develop --no-update-lock-file -c zig fmt --check .
nix develop --no-update-lock-file -c zig build check
nix develop --no-update-lock-file -c zig build test --summary all
nix develop --no-update-lock-file -c zig build bench -Dbench-optimize=fast
```

Debug and ReleaseSafe runs pass 1822/1824 tests with 2 skipped. ReleaseFast backend runs pass all six
workloads on both forced Linux backends.

## Evaluated Alternatives

- Cold-field separation in `LoopType`: measured loop object size is 2,432 B with the backend at 1,152 B,
  `Config` at 72 B, and the completion queue at offset 0. Moving cold fields changes inline caller stack
  layout and cache locality only; it does not reduce any heap allocation or RSS delta, so no loop layout
  change was made.
- Compact slots: current slot sizes are `stream_driver.Slot` 112 B, `WaitSlot` 32 B, `ops.Slot` 32 B,
  and `PollRegistry.Slot` 64 B. At the compact capacity the remaining stream slot cost is 7,168 B and
  poll slots 16,384 B. Shrinking pinned records would require layout-proof, observer/stream-driver, and
  index-coupling changes outside this bounded RSS slice; the measured win comes from capacity sizing
  instead. Any followed-up slot compaction should keep layout proofs and both backend capacity tests.
- Tighter library defaults: not changed. The measured reduction comes from the benchmark's explicit
  capacity profile; library `LoopConfig` defaults remain untouched so callers do not silently lose
  capacity or behavior.

## Limits and Notes

- `bench/memory_profile.zig` and `tests/perf-test/perf_bench_config.zig` are registered in
  `tests/check-test/layout_test.zig`.
- The `init_memory` JSON field and its `rss_scope`/`live_bytes` subfields are additive; existing
  comparison scripts read named fields and ignore them.
- Timing was not gated; rerun the hosted comparison after integration before making any parity claim.
- The shared library defaults, workload sizes, platform code, `src/loop/stream_driver.*`, and
  `scripts/*` are unchanged.
