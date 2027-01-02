"""Shared pinned metadata and workload contract for competitor benchmarks."""

import os
from pathlib import Path
import tempfile

DEFAULT_SEED = 0x9E3779B97F4A7C15
BENCH_CACHE_ENV = "BENCH_CACHE_DIR"
DEFAULT_CACHE_NAME = "tempus-bench-cache"
WORKLOAD_ORDER = (
    "timer_churn",
    "async_wake",
    "tcp_echo",
    "udp_exchange",
    "cancellation",
    "close_drain",
)
DEFAULT_LIBRARIES = ("tempus", "libxev", "libuv", "zio", "zix")
TEMPUS_BACKENDS = ("auto", "force_epoll", "force_io_uring")

COMPETITORS = {
    "libuv": {
        "repo": "https://github.com/libuv/libuv",
        "revision": "3d2c5a560f3a20c56a88efdcac93be21fe740596",
        "binary": "libuv-bench",
        "backend": "epoll",
        "source_env": "BENCH_LIBUV_DIR",
    },
    "libxev": {
        "repo": "https://github.com/mitchellh/libxev",
        "revision": "a8090ddf385af40c05c1d24c202646eaeed23ec8",
        "binary": "libxev-bench",
        "backend": "io_uring",
        "source_env": "BENCH_LIBXEV_DIR",
    },
    "zio": {
        "repo": "https://github.com/lalinsky/zio",
        "revision": "732606d7bba70570f9482ea481b1d83f569937aa",
        "binary": "zio-bench",
        "backend": "io_uring",
        "source_env": "BENCH_ZIO_DIR",
    },
    "zix": {
        "repo": "https://github.com/prothegee/zix",
        "revision": "22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed",
        "binary": "zix-bench",
        "backend": "io_uring",
        "source_env": "BENCH_ZIX_DIR",
    },
}

WORKLOAD_SPECS = {
    "timer_churn": {
        "handles": 256,
        "iterations": 10000,
        "payload_len": 0,
        "seed": DEFAULT_SEED,
    },
    "async_wake": {
        "handles": 32,
        "iterations": 5000,
        "payload_len": 0,
        "seed": DEFAULT_SEED,
    },
    "tcp_echo": {
        "handles": 16,
        "iterations": 2000,
        "payload_len": 1024,
        "seed": DEFAULT_SEED,
    },
    "udp_exchange": {
        "handles": 16,
        "iterations": 5000,
        "payload_len": 512,
        "seed": DEFAULT_SEED,
    },
    "cancellation": {
        "handles": 64,
        "iterations": 2000,
        "payload_len": 0,
        "seed": DEFAULT_SEED,
    },
    "close_drain": {
        "handles": 64,
        "iterations": 1000,
        "payload_len": 0,
        "seed": DEFAULT_SEED,
    },
}

SKIPPED_REASONS = {
    ("libuv", "cancellation"): "no_async_udp_recv_cancel_callback",
    ("zix", "timer_churn"): "no_timer_primitive",
    ("zix", "async_wake"): "no_async_wake_primitive",
    ("zix", "cancellation"): "no_request_cancellation_primitive",
    ("zix", "close_drain"): "no_close_drain_primitive",
}


def resolve_cache_dir(cli_cache_dir=None, environ=None):
    """Resolve the external benchmark cache without hardcoded home paths."""
    if cli_cache_dir is not None:
        text = str(cli_cache_dir)
        if not text:
            raise ValueError("empty benchmark cache directory")
        return Path(text)
    env = os.environ if environ is None else environ
    env_value = env.get(BENCH_CACHE_ENV, "")
    if env_value:
        return Path(env_value)
    return Path(tempfile.gettempdir()) / DEFAULT_CACHE_NAME


def expected_bytes(workload, spec=None):
    if workload not in WORKLOAD_SPECS:
        raise ValueError(f"unknown workload: {workload}")
    values = WORKLOAD_SPECS[workload] if spec is None else spec
    if workload in ("tcp_echo", "udp_exchange"):
        return 2 * int(values["iterations"]) * int(values["payload_len"])
    return 0


def tempus_cli_args(workload, backend="auto"):
    if workload not in WORKLOAD_SPECS:
        raise ValueError(f"unknown workload: {workload}")
    if backend not in TEMPUS_BACKENDS:
        raise ValueError(f"unknown backend: {backend}")
    return [
        "--section=backends",
        f"--workload={workload}",
        f"--backend={backend}",
    ]


def competitor_cli_args(workload, spec=None):
    if workload not in WORKLOAD_SPECS:
        raise ValueError(f"unknown workload: {workload}")
    values = dict(WORKLOAD_SPECS[workload] if spec is None else spec)
    for key in ("handles", "iterations", "payload_len", "seed"):
        if key not in values:
            raise ValueError(f"missing spec field: {key}")
    return [
        f"--workload={workload}",
        f"--handles={int(values['handles'])}",
        f"--iterations={int(values['iterations'])}",
        f"--payload-len={int(values['payload_len'])}",
        f"--seed={int(values['seed'])}",
    ]


def skip_reason_for(library, workload):
    return SKIPPED_REASONS.get((library, workload))


def skipped_record(library, workload, revision, optimize_mode="ReleaseFast"):
    reason = skip_reason_for(library, workload)
    if reason is None:
        return None
    if library not in COMPETITORS:
        raise ValueError(f"unknown competitor: {library}")
    if workload not in WORKLOAD_SPECS:
        raise ValueError(f"unknown workload: {workload}")
    return {
        "library": library,
        "backend": COMPETITORS[library]["backend"],
        "revision": revision,
        "optimize_mode": optimize_mode,
        "workload": workload,
        "spec": dict(WORKLOAD_SPECS[workload]),
        "outcome": {"completed": 0, "bytes": 0, "failures": 0},
        "stats": {
            "elapsed_ns": 0,
            "throughput_ops_per_sec": 0,
            "p50_ns": 0,
            "p99_ns": 0,
            "peak_rss_bytes": 0,
        },
        "skipped": True,
        "reason": reason,
    }
