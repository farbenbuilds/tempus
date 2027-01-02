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
- CPU: AMD EPYC 9V74 80-Core Processor
- Zig: 0.17.1
- Syscalls: single separate `strace -f -qq -c` pass per series and workload (not a median)
- Pinned revisions:
  - tempus: `07c173be9888bbed8f0d130222c0edefff4a62ae`
  - libxev: `a8090ddf385af40c05c1d24c202646eaeed23ec8`
  - libuv: `3d2c5a560f3a20c56a88efdcac93be21fe740596`
  - zio: `732606d7bba70570f9482ea481b1d83f569937aa`
  - zix: `22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed`

### Charts

![Throughput comparison (ops/s, higher is better)](charts/throughput-chart.svg)

![Latency comparison (p50 solid and p99 translucent, lower is better)](charts/latency-chart.svg)

![Peak RSS comparison (MiB, lower is better)](charts/rss-chart.svg)

![Whole-process syscall comparison (lower is better)](charts/syscalls-chart.svg)

### Summary Table

| Workload | Library | Backend | Throughput | p50 | p99 | Peak RSS | Syscalls | Notes |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| timer_churn | tempus | io_uring | 15.61M ops/s | 14.9 us | 40.9 us | 2.77 MiB | 90 | backend_syscalls=0 |
| timer_churn | tempus | epoll | 14.39M ops/s | 16.2 us | 42.3 us | 2.75 MiB | 230 | backend_syscalls=157 |
| timer_churn | libxev | io_uring | 262.4k ops/s | 970.4 us | 1.50 ms | 0.95 MiB | 145 |  |
| timer_churn | libuv | epoll | 9.00M ops/s | 23.1 us | 53.4 us | 2.27 MiB | 103 |  |
| timer_churn | zio | io_uring | 15.91M ops/s | 14.0 us | 32.4 us | 2.36 MiB | 55 |  |
| timer_churn | zix | io_uring | skipped | n/a | n/a | n/a | n/a | skipped |
| async_wake | tempus | io_uring | 62.3k ops/s | 9.0 us | 14.3 us | 3.39 MiB | 12,108 | backend_syscalls=10000 |
| async_wake | tempus | epoll | 63.3k ops/s | 8.3 us | 11.8 us | 3.38 MiB | 24,986 | backend_syscalls=15001 |
| async_wake | libxev | io_uring | 116.6k ops/s | 2.9 us | 4.1 us | 1.03 MiB | 25,230 |  |
| async_wake | libuv | epoll | 245.8k ops/s | 1.1 us | 2.0 us | 2.37 MiB | 24,307 |  |
| async_wake | zio | io_uring | 67.9k ops/s | 7.5 us | 11.3 us | 3.01 MiB | 25,039 |  |
| async_wake | zix | io_uring | skipped | n/a | n/a | n/a | n/a | skipped |
| tcp_echo | tempus | io_uring | 75.4k ops/s | 198.2 us | 306.1 us | 2.71 MiB | 598 | backend_syscalls=252 |
| tcp_echo | tempus | epoll | 66.1k ops/s | 228.0 us | 302.3 us | 2.70 MiB | 12,773 | backend_syscalls=364 |
| tcp_echo | libxev | io_uring | 77.7k ops/s | 192.2 us | 286.9 us | 0.91 MiB | 417 |  |
| tcp_echo | libuv | epoll | 67.3k ops/s | 223.7 us | 316.4 us | 2.25 MiB | 9,057 |  |
| tcp_echo | zio | io_uring | 74.4k ops/s | 192.9 us | 291.9 us | 2.34 MiB | 391 |  |
| tcp_echo | zix | io_uring | 96.8k ops/s | 145.0 us | 206.7 us | 2.18 MiB | 10,004 |  |
| udp_exchange | tempus | io_uring | 87.3k ops/s | 180.2 us | 199.8 us | 2.75 MiB | 845 | backend_syscalls=627 |
| udp_exchange | tempus | epoll | 72.2k ops/s | 218.3 us | 239.8 us | 2.73 MiB | 30,908 | backend_syscalls=691 |
| udp_exchange | libxev | io_uring | 89.4k ops/s | 175.9 us | 198.9 us | 0.95 MiB | 862 |  |
| udp_exchange | libuv | epoll | 71.7k ops/s | 219.4 us | 242.9 us | 2.25 MiB | 27,090 |  |
| udp_exchange | zio | io_uring | 89.7k ops/s | 174.9 us | 203.3 us | 2.36 MiB | 788 |  |
| udp_exchange | zix | io_uring | 114.8k ops/s | 117.6 us | 249.1 us | 1.93 MiB | 23,932 |  |
| cancellation | tempus | io_uring | 702.4k ops/s | 76.8 us | 229.4 us | 2.70 MiB | 314 | backend_syscalls=32 |
| cancellation | tempus | epoll | 895.0k ops/s | 54.6 us | 279.0 us | 2.69 MiB | 2,425 | backend_syscalls=160 |
| cancellation | libxev | io_uring | 743.4k ops/s | 69.3 us | 287.3 us | 0.89 MiB | 354 |  |
| cancellation | libuv | epoll | skipped | n/a | n/a | n/a | n/a | skipped |
| cancellation | zio | io_uring | 777.7k ops/s | 45.4 us | 127.0 us | 2.30 MiB | 239 |  |
| cancellation | zix | io_uring | skipped | n/a | n/a | n/a | n/a | skipped |
| close_drain | tempus | io_uring | 8.27M ops/s | 3.8 us | 5.5 us | 2.68 MiB | 90 | backend_syscalls=0 |
| close_drain | tempus | epoll | 7.99M ops/s | 4.1 us | 5.9 us | 2.65 MiB | 89 | backend_syscalls=16 |
| close_drain | libxev | io_uring | 568.8k ops/s | 71.9 us | 97.1 us | 0.88 MiB | 1,081 |  |
| close_drain | libuv | epoll | 5.49M ops/s | 2.5 us | 11.7 us | 2.21 MiB | 78 |  |
| close_drain | zio | io_uring | 7.09M ops/s | 2.6 us | 4.1 us | 2.29 MiB | 55 |  |
| close_drain | zix | io_uring | skipped | n/a | n/a | n/a | n/a | skipped |

Skipped rows:
- zix `timer_churn`: no_timer_primitive
- zix `async_wake`: no_async_wake_primitive
- libuv `cancellation`: no_async_udp_recv_cancel_callback
- zix `cancellation`: no_request_cancellation_primitive
- zix `close_drain`: no_close_drain_primitive

Setup timing (median across trials; included in throughput elapsed to match peer harness boundaries, while the zix
capability probe runs outside the timer): zix `tcp_echo` setup=1.61 ms, probe=109.2 us; zix `udp_exchange`
setup=5.33 ms, probe=116.5 us.
Comparability caveat: zix rows are not a like-for-like topology ranking. The zix harness uses one in-process zix
.URING server worker (pinned to a CPU slot by pinned zix) serving one shared server endpoint, plus a single-thread
nonblocking client loop. The other series run one unpinned loop thread with one independent server endpoint per
pair. Treat zix rows as observed zix results, not directly rank-comparable with the other series.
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
