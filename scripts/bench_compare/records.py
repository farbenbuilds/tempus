"""Comparison schema validation, trial aggregation, and host metadata."""

import json
import platform
import re
import subprocess
import sys
import unicodedata
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from bench_compare import (
        COMPETITORS,
        DEFAULT_SEED,
        WORKLOAD_SPECS,
        expected_bytes,
    )
else:
    from . import (
        COMPETITORS,
        DEFAULT_SEED,
        WORKLOAD_SPECS,
        expected_bytes,
    )

SCHEMA_VERSION = 1
DEFAULT_OPTIMIZE_MODE = "ReleaseFast"
REVISION_PATTERN = re.compile(r"^[0-9a-f]{40}$")
SYSCALLS_SOURCES = ("strace_total", "unavailable", "skipped")

SERIES = (
    {
        "name": "tempus (io_uring)",
        "library": "tempus",
        "backend": "io_uring",
        "backend_arg": "force_io_uring",
        "color": "#4e79a7",
    },
    {
        "name": "tempus (epoll)",
        "library": "tempus",
        "backend": "epoll",
        "backend_arg": "force_epoll",
        "color": "#76b7b2",
    },
    {
        "name": "libxev",
        "library": "libxev",
        "backend": "io_uring",
        "color": "#f28e2b",
    },
    {
        "name": "libuv",
        "library": "libuv",
        "backend": "epoll",
        "color": "#59a14f",
    },
    {
        "name": "zio",
        "library": "zio",
        "backend": "io_uring",
        "color": "#e15759",
    },
    {
        "name": "zix",
        "library": "zix",
        "backend": "io_uring",
        "color": "#b07aa1",
    },
)
SERIES_ORDER = tuple(entry["name"] for entry in SERIES)
SERIES_BY_NAME = {entry["name"]: entry for entry in SERIES}
SERIES_COLORS = {entry["name"]: entry["color"] for entry in SERIES}


class ValidationError(ValueError):
    """Raised when a comparison record or artifact violates the schema."""


def ascii_text(value, fallback="unknown"):
    normalized = unicodedata.normalize("NFKD", str(value))
    ascii_only = normalized.encode("ascii", "ignore").decode("ascii")
    collapsed = " ".join(ascii_only.split())
    return collapsed if collapsed else fallback


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _require_dict(value, label):
    if not isinstance(value, dict):
        raise ValidationError(f"{label} must be an object")
    return value


def _require_str(value, label, allow_empty=False):
    if not isinstance(value, str):
        raise ValidationError(f"{label} must be a string")
    if not allow_empty and not value.strip():
        raise ValidationError(f"{label} must be non-empty")
    return value


def _require_bool(value, label):
    if not isinstance(value, bool):
        raise ValidationError(f"{label} must be a boolean")
    return value


def _require_int(value, label, allow_none=False, minimum=0):
    if value is None and allow_none:
        return None
    if not _is_int(value):
        raise ValidationError(f"{label} must be an integer")
    if value < minimum:
        raise ValidationError(f"{label} must be >= {minimum}")
    return value


def series_entry(series_name):
    entry = SERIES_BY_NAME.get(series_name)
    if entry is None:
        raise ValidationError(f"unknown series: {series_name!r}")
    return entry


def validate_spec(workload, spec):
    if workload not in WORKLOAD_SPECS:
        raise ValidationError(f"unknown workload: {workload!r}")
    _require_dict(spec, "spec")
    expected = WORKLOAD_SPECS[workload]
    if set(spec) != set(expected):
        raise ValidationError(f"spec fields for {workload} must be {sorted(expected)}")
    for key, value in expected.items():
        _require_int(spec.get(key), f"spec.{key}")
        if spec[key] != value:
            raise ValidationError(f"spec.{key} for {workload} must be {value}")
    if spec["seed"] != DEFAULT_SEED:
        raise ValidationError(f"spec.seed must be {DEFAULT_SEED}")
    return spec


def validate_trial(trial, series_name, workload, optimize_mode=DEFAULT_OPTIMIZE_MODE):
    entry = series_entry(series_name)
    if workload not in WORKLOAD_SPECS:
        raise ValidationError(f"unknown workload: {workload!r}")
    _require_dict(trial, "trial")
    if trial.get("library") != entry["library"]:
        raise ValidationError(f"library must be {entry['library']!r} for {series_name}")
    if trial.get("backend") != entry["backend"]:
        raise ValidationError(f"backend must be {entry['backend']!r} for {series_name}")
    if trial.get("workload") != workload:
        raise ValidationError(f"workload must be {workload!r}")
    validate_spec(workload, trial.get("spec"))
    if trial.get("optimize_mode") != optimize_mode:
        raise ValidationError(f"optimize_mode must be {optimize_mode!r}")
    skipped = _require_bool(trial.get("skipped"), "skipped")
    reason = _require_str(trial.get("reason"), "reason", allow_empty=True)
    outcome = _require_dict(trial.get("outcome"), "outcome")
    completed = _require_int(outcome.get("completed"), "outcome.completed")
    bytes_done = _require_int(outcome.get("bytes"), "outcome.bytes")
    failures = _require_int(outcome.get("failures"), "outcome.failures")
    stats = _require_dict(trial.get("stats"), "stats")
    for key in (
        "elapsed_ns",
        "throughput_ops_per_sec",
        "p50_ns",
        "p99_ns",
        "peak_rss_bytes",
    ):
        _require_int(stats.get(key), f"stats.{key}")
    for key in ("setup_ns", "probe_ns"):
        if key in stats:
            _require_int(stats.get(key), f"stats.{key}")
    backend_syscalls = _require_int(
        trial.get("backend_syscalls"), "backend_syscalls", allow_none=True
    )
    if entry["library"] != "tempus" and backend_syscalls is not None:
        raise ValidationError("non-tempus trial must not report backend_syscalls")
    if skipped:
        if not reason.strip():
            raise ValidationError("skipped trial requires a non-empty reason")
        return trial
    if reason != "":
        raise ValidationError("non-skipped trial must have an empty reason")
    if stats["p50_ns"] > stats["p99_ns"]:
        raise ValidationError("p50_ns must not exceed p99_ns")
    if completed != WORKLOAD_SPECS[workload]["iterations"]:
        raise ValidationError("completed must equal spec.iterations")
    if bytes_done != expected_bytes(workload, trial["spec"]):
        raise ValidationError("bytes must equal expected_bytes")
    if failures != 0:
        raise ValidationError("failures must be 0")
    return trial


def validate_record(record):
    _require_dict(record, "record")
    entry = series_entry(record.get("series"))
    if record.get("library") != entry["library"]:
        raise ValidationError("record library does not match series")
    if record.get("backend") != entry["backend"]:
        raise ValidationError("record backend does not match series")
    workload = record.get("workload")
    if workload not in WORKLOAD_SPECS:
        raise ValidationError(f"unknown workload: {workload!r}")
    validate_spec(workload, record.get("spec"))
    skipped = _require_bool(record.get("skipped"), "skipped")
    reason = _require_str(record.get("reason"), "reason", allow_empty=True)
    _require_int(record.get("trials"), "trials", minimum=1)
    source = record.get("syscalls_source")
    if source not in SYSCALLS_SOURCES:
        raise ValidationError(f"syscalls_source must be one of {SYSCALLS_SOURCES}")
    if skipped:
        if not reason.strip():
            raise ValidationError("skipped record requires a non-empty reason")
        for key in (
            "throughput_ops_per_sec",
            "p50_ns",
            "p99_ns",
            "peak_rss_bytes",
            "syscalls",
            "backend_syscalls",
            "setup_ns",
            "probe_ns",
        ):
            if record.get(key) is not None:
                raise ValidationError(f"skipped record must not report {key}")
        if source != "skipped":
            raise ValidationError("skipped record requires syscalls_source 'skipped'")
        return record
    if reason != "":
        raise ValidationError("non-skipped record must have an empty reason")
    for key in ("throughput_ops_per_sec", "p50_ns", "p99_ns", "peak_rss_bytes"):
        _require_int(record.get(key), key)
    for key in ("setup_ns", "probe_ns"):
        if key in record:
            _require_int(record.get(key), key)
    if record["p50_ns"] > record["p99_ns"]:
        raise ValidationError("p50_ns must not exceed p99_ns")
    syscalls = _require_int(record.get("syscalls"), "syscalls", allow_none=True)
    if syscalls is None and source != "unavailable":
        raise ValidationError("missing syscalls requires source 'unavailable'")
    if syscalls is not None and source != "strace_total":
        raise ValidationError("present syscalls requires source 'strace_total'")
    backend_syscalls = _require_int(
        record.get("backend_syscalls"), "backend_syscalls", allow_none=True
    )
    if record["library"] != "tempus" and backend_syscalls is not None:
        raise ValidationError("non-tempus record must not report backend_syscalls")
    return record


def validate_artifact(artifact, expected_optimize_mode=None):
    _require_dict(artifact, "artifact")
    if not _is_int(artifact.get("schema_version")) or artifact["schema_version"] != SCHEMA_VERSION:
        raise ValidationError(f"schema_version must be {SCHEMA_VERSION}")
    mode = _require_str(artifact.get("optimize_mode"), "optimize_mode")
    if expected_optimize_mode is not None and mode != expected_optimize_mode:
        raise ValidationError(f"optimize_mode must be {expected_optimize_mode!r}")
    trials = _require_int(artifact.get("trials"), "trials", minimum=1)
    seed = _require_int(artifact.get("seed"), "seed")
    if seed != DEFAULT_SEED:
        raise ValidationError(f"seed must be {DEFAULT_SEED}")
    host = _require_dict(artifact.get("host"), "host")
    for key in ("os", "arch", "kernel", "cpu", "zig_version"):
        _require_str(host.get(key), f"host.{key}")
        host[key] = ascii_text(host[key])
    strace_available = _require_bool(host.get("strace_available"), "host.strace_available")
    revisions = _require_dict(artifact.get("revisions"), "revisions")
    if not revisions:
        raise ValidationError("revisions must not be empty")
    for library, revision in revisions.items():
        if not isinstance(library, str) or not library.strip():
            raise ValidationError("revision library names must be non-empty strings")
        _require_str(revision, f"revisions.{library}")
        if library in COMPETITORS and revision != COMPETITORS[library]["revision"]:
            raise ValidationError(f"revision for {library} does not match pinned revision")
        if library == "tempus" and REVISION_PATTERN.fullmatch(revision) is None:
            raise ValidationError("tempus revision must be a 40-character lowercase sha")
    records = artifact.get("records")
    if not isinstance(records, list) or not records:
        raise ValidationError("records must be a non-empty list")
    seen = set()
    for record in records:
        validate_record(record)
        if not strace_available and record["syscalls"] is not None:
            raise ValidationError("syscalls must be null when strace is unavailable")
        if record["trials"] != trials:
            raise ValidationError("record trials must match artifact trials")
        if record["library"] not in revisions:
            raise ValidationError(f"missing revision for library {record['library']}")
        key = (record["series"], record["workload"])
        if key in seen:
            raise ValidationError(f"duplicate record for {key}")
        seen.add(key)
    return artifact


def median_int(values):
    items = list(values)
    if not items:
        raise ValueError("median requires at least one value")
    for value in items:
        if not _is_int(value) or value < 0:
            raise ValueError("median values must be non-negative integers")
    ordered = sorted(items)
    middle = len(ordered) // 2
    if len(ordered) % 2 == 1:
        return ordered[middle]
    return (ordered[middle - 1] + ordered[middle] + 1) // 2


def ratio(numerator, denominator):
    if numerator is None or denominator is None:
        return None
    if denominator == 0:
        return None
    return float(numerator) / float(denominator)


def aggregate_record(
    series_name,
    workload,
    trials_data,
    syscalls=None,
    syscalls_source="unavailable",
):
    entry = series_entry(series_name)
    if not trials_data:
        raise ValidationError("aggregate requires at least one trial")
    if workload not in WORKLOAD_SPECS:
        raise ValidationError(f"unknown workload: {workload!r}")
    for trial in trials_data:
        if trial.get("workload") != workload:
            raise ValidationError("trial workload mismatch")
    skipped_flags = [bool(trial.get("skipped")) for trial in trials_data]
    if all(skipped_flags):
        reasons = {trial.get("reason", "") for trial in trials_data}
        if len(reasons) != 1:
            raise ValidationError("skipped trials must agree on a reason")
        reason = reasons.pop()
        if not isinstance(reason, str) or not reason.strip():
            raise ValidationError("skipped trial requires a non-empty reason")
        record = {
            "series": series_name,
            "library": entry["library"],
            "backend": entry["backend"],
            "workload": workload,
            "spec": dict(WORKLOAD_SPECS[workload]),
            "skipped": True,
            "reason": reason,
            "trials": len(trials_data),
            "throughput_ops_per_sec": None,
            "p50_ns": None,
            "p99_ns": None,
            "peak_rss_bytes": None,
            "syscalls": None,
            "syscalls_source": "skipped",
            "backend_syscalls": None,
        }
        return validate_record(record)
    if any(skipped_flags):
        raise ValidationError("trials mix skipped and measured results")
    stats = [trial["stats"] for trial in trials_data]
    backend_values = [trial.get("backend_syscalls") for trial in trials_data]
    if any(value is None for value in backend_values):
        if not all(value is None for value in backend_values):
            raise ValidationError("trials mix backend syscall counters")
        backend_syscalls = None
    else:
        backend_syscalls = median_int(backend_values)
    record = {
        "series": series_name,
        "library": entry["library"],
        "backend": entry["backend"],
        "workload": workload,
        "spec": dict(WORKLOAD_SPECS[workload]),
        "skipped": False,
        "reason": "",
        "trials": len(trials_data),
        "throughput_ops_per_sec": median_int(
            [item["throughput_ops_per_sec"] for item in stats]
        ),
        "p50_ns": median_int([item["p50_ns"] for item in stats]),
        "p99_ns": median_int([item["p99_ns"] for item in stats]),
        "peak_rss_bytes": median_int([item["peak_rss_bytes"] for item in stats]),
        "syscalls": syscalls,
        "syscalls_source": syscalls_source,
        "backend_syscalls": backend_syscalls,
    }
    for key in ("setup_ns", "probe_ns"):
        values = [item.get(key) for item in stats]
        if all(_is_int(value) for value in values):
            record[key] = median_int(values)
    return validate_record(record)


def _linux_cpu_model():
    try:
        with open("/proc/cpuinfo", "r", encoding="ascii", errors="replace") as handle:
            for line in handle:
                if line.lower().startswith("model name"):
                    _, _, value = line.partition(":")
                    model = value.strip()
                    if model:
                        return model
    except OSError:
        pass
    return ""


def collect_host_metadata(zig="zig", strace_available=False, run=None):
    if run is None:
        run = subprocess.run
    cpu = _linux_cpu_model() or platform.processor() or platform.machine() or "unknown"
    zig_version = "unknown"
    try:
        result = run(
            [zig, "version"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if getattr(result, "returncode", 1) == 0:
            value = (getattr(result, "stdout", "") or "").strip()
            if value:
                zig_version = value
    except (OSError, subprocess.TimeoutExpired):
        pass
    return {
        "os": ascii_text(platform.system().lower() or "unknown"),
        "arch": ascii_text(platform.machine() or "unknown"),
        "kernel": ascii_text(platform.release() or "unknown"),
        "cpu": ascii_text(cpu),
        "zig_version": ascii_text(zig_version),
        "strace_available": bool(strace_available),
    }



ZIX_FALLBACK_MARKERS = (
    "falling back to epoll",
    "falls back to epoll",
    "io_uring unavailable",
)


def competitor_fallback_reason(series_name, stderr):
    entry = SERIES_BY_NAME.get(series_name)
    if entry is None or entry["library"] != "zix":
        return None
    text = (stderr or "").lower()
    for marker in ZIX_FALLBACK_MARKERS:
        if marker in text:
            return "io_uring_fallback_detected"
    return None


def last_json_object(stdout):
    lines = [line for line in (stdout or "").splitlines() if line.strip()]
    if not lines:
        return None
    try:
        payload = json.loads(lines[-1])
    except json.JSONDecodeError:
        return None
    return payload if isinstance(payload, dict) else None


def normalized_stats(stats):
    if not isinstance(stats, dict):
        return stats
    keys = ("elapsed_ns", "throughput_ops_per_sec", "p50_ns", "p99_ns",
            "peak_rss_bytes")
    result = {key: stats.get(key) for key in keys}
    for key in ("setup_ns", "probe_ns"):
        if key in stats:
            result[key] = stats.get(key)
    return result

def write_json(path, payload):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    text = json.dumps(payload, indent=2, ensure_ascii=True) + "\n"
    with open(path, "w", encoding="ascii", newline="\n") as handle:
        handle.write(text)
