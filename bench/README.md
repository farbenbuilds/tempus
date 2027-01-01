# tempus Benchmarks

This directory holds the release-mode head-to-head benchmark comparison of
`tempus` against pinned `libxev`, `libuv`, and `zio` harnesses. The generated
results between the markers below are refreshed from a machine-readable JSON
artifact produced by `scripts/bench_compare/runner.py`; everything outside the
markers is manual documentation.

<!-- bench-results:start -->
## Head-to-Head Comparison

- Optimize mode: ReleaseFast
- Timing: medians of 3 fresh isolated processes per series and workload (throughput, p50, p99, peak RSS)
- Fixed seed: 0x9e3779b97f4a7c15 (11400714819323198485)
- Host: linux x86_64
- Kernel: 6.18.40.1-microsoft-standard-WSL2
- CPU: AMD Ryzen AI 7 350 w/ Radeon 860M
- Zig: 0.17.1
- Syscalls: single separate `strace -f -qq -c` pass per series and workload (not a median)
- Pinned revisions:
  - tempus: `9fe9fb00bf47829bf88d5e15d3f7397d523906c3`
  - libxev: `a8090ddf385af40c05c1d24c202646eaeed23ec8`
  - libuv: `3d2c5a560f3a20c56a88efdcac93be21fe740596`
  - zio: `732606d7bba70570f9482ea481b1d83f569937aa`

### Charts

![Throughput comparison (ops/s, higher is better)](charts/throughput-chart.svg)

![Latency comparison (p50 solid and p99 translucent, lower is better)](charts/latency-chart.svg)

![Peak RSS comparison (MiB, lower is better)](charts/rss-chart.svg)

![Whole-process syscall comparison (lower is better)](charts/syscalls-chart.svg)

### Summary Table

| Workload | Library | Backend | Throughput | p50 | p99 | Peak RSS | Syscalls | Notes |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| timer_churn | tempus | io_uring | 18.87M ops/s | 11.2 us | 40.0 us | 2.80 MiB | 78 | backend_syscalls=0 |
| timer_churn | tempus | epoll | 18.28M ops/s | 11.7 us | 37.6 us | 2.79 MiB | 217 | backend_syscalls=157 |
| timer_churn | libxev | io_uring | 538.4k ops/s | 459.7 us | 761.4 us | 0.96 MiB | 162 |  |
| timer_churn | libuv | epoll | 12.34M ops/s | 15.2 us | 47.0 us | 2.26 MiB | 102 |  |
| timer_churn | zio | io_uring | 13.90M ops/s | 14.8 us | 24.9 us | 2.29 MiB | 56 |  |
| async_wake | tempus | io_uring | 13.9k ops/s | 35.8 us | 81.6 us | 3.43 MiB | 10,340 | backend_syscalls=9707 |
| async_wake | tempus | epoll | 14.6k ops/s | 34.7 us | 74.6 us | 3.42 MiB | 24,605 | backend_syscalls=14695 |
| async_wake | libxev | io_uring | 111.0k ops/s | 2.2 us | 5.9 us | 1.09 MiB | 25,603 |  |
| async_wake | libuv | epoll | 204.8k ops/s | 841 ns | 2.0 us | 2.36 MiB | 22,226 |  |
| async_wake | zio | io_uring | 14.4k ops/s | 34.5 us | 70.7 us | 2.98 MiB | 24,460 |  |
| tcp_echo | tempus | io_uring | 78.2k ops/s | 185.8 us | 283.7 us | 2.75 MiB | 586 | backend_syscalls=252 |
| tcp_echo | tempus | epoll | 57.4k ops/s | 258.5 us | 354.4 us | 2.74 MiB | 20,744 | backend_syscalls=8348 |
| tcp_echo | libxev | io_uring | 80.4k ops/s | 181.0 us | 273.4 us | 0.92 MiB | 432 |  |
| tcp_echo | libuv | epoll | 81.4k ops/s | 180.4 us | 273.6 us | 2.24 MiB | 9,056 |  |
| tcp_echo | zio | io_uring | 79.7k ops/s | 183.5 us | 280.3 us | 2.30 MiB | 392 |  |
| udp_exchange | tempus | io_uring | 95.4k ops/s | 160.1 us | 237.0 us | 2.78 MiB | 833 | backend_syscalls=627 |
| udp_exchange | tempus | epoll | 60.3k ops/s | 253.1 us | 362.5 us | 2.77 MiB | 50,863 | backend_syscalls=20659 |
| udp_exchange | libxev | io_uring | 97.9k ops/s | 160.1 us | 224.2 us | 0.96 MiB | 877 |  |
| udp_exchange | libuv | epoll | 92.9k ops/s | 164.5 us | 239.7 us | 2.24 MiB | 27,089 |  |
| udp_exchange | zio | io_uring | 95.4k ops/s | 158.8 us | 231.9 us | 2.33 MiB | 789 |  |
| cancellation | tempus | io_uring | 729.1k ops/s | 73.4 us | 272.4 us | 2.73 MiB | 302 | backend_syscalls=32 |
| cancellation | tempus | epoll | 373.5k ops/s | 151.1 us | 351.1 us | 2.72 MiB | 6,284 | backend_syscalls=4032 |
| cancellation | libxev | io_uring | 719.1k ops/s | 66.0 us | 396.6 us | 0.89 MiB | 371 |  |
| cancellation | libuv | epoll | skipped | n/a | n/a | n/a | n/a | skipped |
| cancellation | zio | io_uring | 747.7k ops/s | 47.0 us | 160.5 us | 2.27 MiB | 240 |  |
| close_drain | tempus | io_uring | 10.04M ops/s | 3.0 us | 6.6 us | 2.70 MiB | 78 | backend_syscalls=0 |
| close_drain | tempus | epoll | 9.51M ops/s | 3.1 us | 5.1 us | 2.70 MiB | 76 | backend_syscalls=16 |
| close_drain | libxev | io_uring | 649.8k ops/s | 61.3 us | 101.9 us | 0.88 MiB | 1,098 |  |
| close_drain | libuv | epoll | 5.26M ops/s | 1.8 us | 14.0 us | 2.21 MiB | 77 |  |
| close_drain | zio | io_uring | 6.20M ops/s | 2.7 us | 4.5 us | 2.27 MiB | 56 |  |

Skipped rows:
- libuv `cancellation`: no_async_udp_recv_cancel_callback

Syscalls are whole-process `strace -f -qq -c` totals collected in a separate pass from timing and include process
startup and teardown; `n/a` means the count was not collected.
Notes of the form `backend_syscalls=N` are Tempus internal loop backend counters and are never merged with
whole-process strace totals.
<!-- bench-results:end -->

Status: version `0.1.0` is unreleased. The generated table records observed
measurements for the host, kernel, and pinned revisions listed in its metadata
block (local WSL2 or hosted CI as shown there) and does not by itself declare a
Global Parity Gate pass.

## Methodology and Fairness

- All six workloads (`timer_churn`, `async_wake`, `tcp_echo`, `udp_exchange`,
  `cancellation`, `close_drain`) run with the same fixed specs and seed
  `0x9e3779b97f4a7c15` (11400714819323198485) as the in-tree `bench/` suite.
- `tempus` is built with `-Dbench-optimize=fast` (ReleaseFast) and measured
  through both Linux backends: `io_uring` (`--backend=force_io_uring`) and
  `epoll` (`--backend=force_epoll`). Each external competitor harness is built
  with Zig 0.17.1 in ReleaseFast from its pinned revision and stays outside the
  repository and external to the library.
- Every timing trial is a fresh isolated process. Throughput, p50, p99, and
  peak RSS are medians of three fresh-process trials per series and workload,
  while syscall counts come from one separate `strace -f -qq -c` pass per series
  and workload. The series order is rotated across trials so cache or thermal
  drift cannot favor one library.
- Every record is validated before aggregation: fixed spec and seed,
  `completed == iterations`, exact expected byte counts, zero failures, and
  non-negative metrics. Skipped rows and failed validations are never replaced
  with fabricated numbers.
- Whole-process syscall counts come from a separate `strace -f -qq -c` pass per
  series and workload and are never mixed into timing trials. Totals include
  process startup and teardown. If `strace` or ptrace is unavailable on a host,
  syscall cells render as `n/a` and the JSON stores `null`, never a guess.
  Tempus internal `backend_syscalls` counters are tracked separately and are
  not comparable to whole-process `strace` totals.
- Charts under `bench/charts/` are deterministic pure-SVG files generated by
  `scripts/bench_compare/charts.py` using only the Python 3 standard library.
  They contain no scripts, `foreignObject`, or external fonts.

## Known Caveats

- `libuv` `cancellation` is skipped with the explicit reason
  `no_async_udp_recv_cancel_callback`: libuv has no asynchronous UDP receive
  cancellation callback, so the harness emits a skipped record instead of a
  number.
- If a Linux kernel blocks `io_uring`, the forced `tempus (io_uring)` rows are
  recorded as skipped with reason `io_uring_unavailable`. `libxev` and `zio`
  default to `io_uring` on Linux as well, so hosts that block `io_uring` affect
  `tempus (io_uring)`, `libxev`, and `zio`; `tempus (epoll)` and `libuv` use
  `epoll`.
- `async_wake` uses a helper thread in the external harness and is bounded by
  the runner timeout without a watchdog; Tempus additionally registers
  watchdog timer and check auxiliaries for its own timeout handling.
- `close_drain` covers different lifecycle operations: Tempus includes handle
  close-drain, while `libxev` and `zio` measure cancellation completion without
  a separate handle-close callback.
- Allocation counts are tracked only by Tempus's in-tree `bench/parity.zig`
  validator and are not part of the cross-library comparison table. The pinned
  `libxev` UDP cancellation path pre-initializes destination address storage
  before cancellation.
- `backend_syscalls` values in the generated table come from Tempus internal
  loop counters and describe only Tempus rows.
- Peak RSS is read from `VmHWM` in `/proc/self/status` by all four harnesses on
  Linux (`tempus` in `bench/harness.zig`, competitors via
  `scripts/bench_compare/harnesses/common.zig` and `libuv_bench.c`), with
  `getrusage(RUSAGE_SELF).ru_maxrss` only as a fallback when `/proc/self/status`
  is unavailable. This keeps peak RSS apples-to-apples across every library
  without inheriting the Python runner's RSS.

## Regeneration

Use a writable external cache directory (or set `BENCH_CACHE_DIR`). Competitor
source, built binaries, and external caches are never committed. The refreshed
summary block in `bench/README.md` and the generated `bench/charts/*.svg` charts
are committed under `bench/`.

```sh
python3 scripts/bench_compare/setup_competitors.py --cache-dir "$BENCH_CACHE_DIR"
python3 scripts/bench_compare/runner.py --cache-dir "$BENCH_CACHE_DIR" \
  --output bench-compare.json --trials 3
python3 scripts/bench_compare/report.py --input bench-compare.json \
  --readme bench/README.md --charts-dir bench/charts
python3 scripts/bench_compare/report.py --input bench-compare.json \
  --readme bench/README.md --charts-dir bench/charts --check
python3 -m unittest discover -s scripts
```
