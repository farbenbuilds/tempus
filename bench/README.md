# tempus Benchmarks

This directory holds the release-mode head-to-head benchmark comparison of
`tempus` against pinned `libxev`, `libuv`, `zio`, and `zix` harnesses. The
generated results between the markers below are refreshed from a
machine-readable JSON artifact produced by `scripts/bench_compare/runner.py`;
everything outside the markers is manual documentation.

<!-- bench-results:start -->
## Head-to-Head Comparison

- Optimize mode: ReleaseFast
- Timing: medians of 3 fresh isolated processes per series and workload (throughput, p50, p99, peak RSS)
- Fixed seed: 0x9e3779b97f4a7c15 (11400714819323198485)
- Host: linux x86_64
- Kernel: 7.0.0-1020-azure
- CPU: Intel(R) Xeon(R) 6973P-C
- Zig: 0.17.1
- Syscalls: single separate `strace -f -qq -c` pass per series and workload (not a median)
- Pinned revisions:
  - tempus: `3b6e21bd0dde662574dd89ecbad8b69547f8e2ca`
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
| timer_churn | tempus | io_uring | 17.87M ops/s | 12.0 us | 50.8 us | 2.79 MiB | 77 | backend_syscalls=0 |
| timer_churn | tempus | epoll | 18.37M ops/s | 12.4 us | 42.0 us | 2.77 MiB | 215 | backend_syscalls=157 |
| timer_churn | libxev | io_uring | 320.9k ops/s | 792.5 us | 1.22 ms | 0.97 MiB | 145 |  |
| timer_churn | libuv | epoll | 10.95M ops/s | 20.1 us | 41.7 us | 2.27 MiB | 103 |  |
| timer_churn | zio | io_uring | 13.92M ops/s | 16.8 us | 28.7 us | 2.42 MiB | 55 |  |
| async_wake | tempus | io_uring | 42.7k ops/s | 10.7 us | 18.7 us | 3.41 MiB | 14,703 | backend_syscalls=10000 |
| async_wake | tempus | epoll | 51.5k ops/s | 10.0 us | 14.2 us | 3.41 MiB | 24,595 | backend_syscalls=14999 |
| async_wake | libxev | io_uring | 86.1k ops/s | 3.0 us | 3.7 us | 1.19 MiB | 25,776 |  |
| async_wake | libuv | epoll | 148.7k ops/s | 1.2 us | 1.6 us | 2.37 MiB | 23,785 |  |
| async_wake | zio | io_uring | 48.0k ops/s | 10.0 us | 27.6 us | 3.05 MiB | 24,046 |  |
| tcp_echo | tempus | io_uring | 203.0k ops/s | 72.4 us | 119.7 us | 2.74 MiB | 585 | backend_syscalls=252 |
| tcp_echo | tempus | epoll | 117.6k ops/s | 127.4 us | 191.8 us | 2.73 MiB | 20,742 | backend_syscalls=8348 |
| tcp_echo | libxev | io_uring | 217.6k ops/s | 66.8 us | 114.3 us | 0.94 MiB | 417 |  |
| tcp_echo | libuv | epoll | 170.6k ops/s | 87.0 us | 142.1 us | 2.24 MiB | 9,057 |  |
| tcp_echo | zio | io_uring | 217.2k ops/s | 67.4 us | 118.1 us | 2.37 MiB | 391 |  |
| udp_exchange | tempus | io_uring | 213.5k ops/s | 73.1 us | 97.6 us | 2.77 MiB | 832 | backend_syscalls=627 |
| udp_exchange | tempus | epoll | 115.0k ops/s | 135.1 us | 166.5 us | 2.76 MiB | 50,861 | backend_syscalls=20659 |
| udp_exchange | libxev | io_uring | 230.1k ops/s | 67.7 us | 96.0 us | 0.97 MiB | 862 |  |
| udp_exchange | libuv | epoll | 184.3k ops/s | 85.0 us | 103.1 us | 2.24 MiB | 27,090 |  |
| udp_exchange | zio | io_uring | 231.2k ops/s | 67.5 us | 83.0 us | 2.39 MiB | 788 |  |
| cancellation | tempus | io_uring | 1.30M ops/s | 40.6 us | 159.6 us | 2.72 MiB | 301 | backend_syscalls=32 |
| cancellation | tempus | epoll | 575.9k ops/s | 100.9 us | 199.1 us | 2.71 MiB | 6,282 | backend_syscalls=4032 |
| cancellation | libxev | io_uring | 1.45M ops/s | 31.9 us | 184.3 us | 0.91 MiB | 354 |  |
| cancellation | libuv | epoll | skipped | n/a | n/a | n/a | n/a | skipped |
| cancellation | zio | io_uring | 1.52M ops/s | 21.5 us | 84.0 us | 2.34 MiB | 239 |  |
| close_drain | tempus | io_uring | 9.38M ops/s | 3.3 us | 5.8 us | 2.69 MiB | 77 | backend_syscalls=0 |
| close_drain | tempus | epoll | 9.14M ops/s | 3.4 us | 6.2 us | 2.68 MiB | 74 | backend_syscalls=16 |
| close_drain | libxev | io_uring | 1.48M ops/s | 27.3 us | 51.3 us | 0.89 MiB | 1,080 |  |
| close_drain | libuv | epoll | 7.60M ops/s | 1.9 us | 10.6 us | 2.21 MiB | 78 |  |
| close_drain | zio | io_uring | 7.32M ops/s | 3.0 us | 5.5 us | 2.33 MiB | 55 |  |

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
  Pinned `zix` measures `tcp_echo` and `udp_exchange`; its other four workloads
  emit explicit skipped records for absent public primitives.
- `tempus` is built with `-Dbench-optimize=fast` (ReleaseFast) and measured
  through both Linux backends: `io_uring` (`--backend=force_io_uring`) and
  `epoll` (`--backend=force_epoll`). Each external competitor harness is built
  with Zig 0.17.1 in ReleaseFast from its pinned revision and stays outside the
  repository and external to the library. The pinned `zix` harness uses its
  native `.URING` single-worker dispatch (`workers = 1`) for one `Tcp.Server`
  and one `Udp.Raw` server endpoint. TCP `tcp_echo` uses zix's framed server and
  4-byte big-endian length-prefixed frames; UDP `udp_exchange` uses the raw
  `recvmmsg`/`sendmmsg` server and nonblocking Linux datagram sockets like the
  raw echo test pattern. `zix.Udp.Client(Packet)` requires a comptime-fixed
  packet size, so it cannot serve runtime `--payload-len` specs. The harness
  drives all requested pairs with one nonblocking client loop thread, preserving
  the full requested pair count and per-pair quotas without per-pair blocking
  client threads.
- Topology and affinity differ from the other series and are labeled in the
  generated results: the zix rows run one in-process zix `.URING` server worker
  (upstream zix pins it to a CPU slot) serving one shared server endpoint, while
  the other series run one unpinned loop thread with independent per-pair server
  endpoints. zix rows are observed zix results, not a like-for-like topology
  ranking. The in-process server stays live until the fresh trial exits, so
  Peak RSS includes it; no process CPU metric is collected or claimed.
- The zix capability probe runs before the timed region, and the remaining zix
  setup stays inside the timed region to match peer harness boundaries such as
  `zio_bench.zig`. `setup_ns` and `probe_ns` are recorded separately in the
  artifact and rendered in the generated report. The separate traced pass reuses
  timing-trial probe availability and skips the repeat preflight so probe
  syscalls do not bias whole-process syscall totals. Runtime fallback warnings
  are captured from zix `std.log` and also checked in successful-run stderr by
  the runner, including the traced pass; a post-probe fallback is never
  recorded as `io_uring`.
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
- `zix` skips `timer_churn` (`no_timer_primitive`), `async_wake`
  (`no_async_wake_primitive`), `cancellation`
  (`no_request_cancellation_primitive`), and `close_drain`
  (`no_close_drain_primitive`) because its public surface has server dispatch
  engines and blocking clients, not a public loop/timer/async/cancel/close
  handle API. The pinned harness probes both io_uring ring sizes before the
  timed region; if io_uring is unavailable it emits a skipped record with
  reason `io_uring_unavailable`. If a server later falls back to epoll after
  the probe passed, the captured warning or the runner stderr scan rejects it as
  skipped reason `io_uring_fallback_detected` (including in the traced pass)
  rather than reporting epoll fallback under the io_uring label. zix `run()` has
  no shutdown API, so the fresh per-trial process flushes its result and exits
  to bound teardown while the in-process server stays accounted in Peak RSS
  until exit. zix TCP framing adds its 4-byte length prefix, its single server
  endpoint serves all pairs, and the upstream server worker pins itself to a
  CPU slot while the harness client loop and peer series are unpinned.
- If a Linux kernel blocks `io_uring`, the forced `tempus (io_uring)` rows are
  recorded as skipped with reason `io_uring_unavailable`. `libxev`, `zio`, and
  `zix` use `io_uring` on Linux as well, so hosts that block `io_uring` affect
  `tempus (io_uring)`, `libxev`, `zio`, and `zix`; `tempus (epoll)` and `libuv`
  use `epoll`.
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
- Peak RSS is read from `VmHWM` in `/proc/self/status` by all harnesses on
  Linux (`tempus` in `bench/harness.zig`, competitors via
  `scripts/bench_compare/harnesses/common.zig` and `libuv_bench.c`), with
  `getrusage(RUSAGE_SELF).ru_maxrss` only as a fallback when `/proc/self/status`
  is unavailable. Peak RSS includes the in-process zix server and client
  sockets until trial exit; no cross-library process CPU metric is part of the
  schema or charts.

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
