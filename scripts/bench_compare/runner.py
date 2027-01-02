"""Head-to-head ReleaseFast comparison runner with separate strace passes."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from bench_compare import (
        COMPETITORS,
        DEFAULT_LIBRARIES,
        DEFAULT_SEED,
        WORKLOAD_ORDER,
        WORKLOAD_SPECS,
        competitor_cli_args,
        resolve_cache_dir,
        tempus_cli_args,
    )
    from bench_compare import records
else:
    from . import (
        COMPETITORS,
        DEFAULT_LIBRARIES,
        DEFAULT_SEED,
        WORKLOAD_ORDER,
        WORKLOAD_SPECS,
        competitor_cli_args,
        resolve_cache_dir,
        tempus_cli_args,
    )
    from . import records

STRACE_PROBE_TIMEOUT = 15


class RunnerError(RuntimeError):
    """Raised when a benchmark invocation or validation fails."""


def parse_workloads(text):
    if not isinstance(text, str) or not text.strip():
        raise RunnerError("no workloads selected")
    if text.strip().lower() == "all":
        return list(WORKLOAD_ORDER)
    names = [item.strip() for item in text.split(",") if item.strip()]
    if not names:
        raise RunnerError("no workloads selected")
    selected = set()
    for name in names:
        if name not in WORKLOAD_SPECS:
            raise RunnerError(f"unknown workload: {name}")
        selected.add(name)
    return [name for name in WORKLOAD_ORDER if name in selected]


def parse_libraries(text):
    if not isinstance(text, str) or not text.strip():
        raise RunnerError("no libraries selected")
    result = []
    seen = set()
    for item in text.split(","):
        name = item.strip()
        if not name or name in seen:
            continue
        if name != "tempus" and name not in COMPETITORS:
            raise RunnerError(f"unknown library: {name}")
        seen.add(name)
        result.append(name)
    if not result:
        raise RunnerError("no libraries selected")
    return result


def selected_series(libraries):
    wanted = set(libraries)
    return [
        entry["name"] for entry in records.SERIES if entry["library"] in wanted
    ]


def rotate_series(series, trial_index):
    ordered = list(series)
    if not ordered:
        return []
    shift = trial_index % len(ordered)
    return ordered[shift:] + ordered[:shift]


def tempus_binary_name():
    return "tempus-bench.exe" if os.name == "nt" else "tempus-bench"


def binary_path(cache_dir, library):
    bin_dir = Path(cache_dir) / "bin"
    if library == "tempus":
        return bin_dir / tempus_binary_name()
    return bin_dir / COMPETITORS[library]["binary"]


def command_for(series_name, workload, binary):
    entry = records.SERIES_BY_NAME.get(series_name)
    if entry is None:
        raise RunnerError(f"unknown series: {series_name}")
    if entry["library"] == "tempus":
        args = tempus_cli_args(workload, entry["backend_arg"])
    else:
        args = competitor_cli_args(workload)
    return [str(binary)] + list(args)


def run_process(command, timeout, run=None, env=None):
    if run is None:
        run = subprocess.run
    kwargs = {
        "capture_output": True,
        "text": True,
        "timeout": timeout,
        "check": False,
    }
    if env is not None:
        kwargs["env"] = env
    try:
        result = run(list(command), **kwargs)
    except subprocess.TimeoutExpired as exc:
        raise RunnerError(
            f"timed out after {timeout}s: {' '.join(command)}"
        ) from exc
    except OSError as exc:
        raise RunnerError(f"failed to run {command[0]}: {exc}") from exc
    if getattr(result, "returncode", 1) != 0:
        detail = (getattr(result, "stderr", "") or "").strip()
        if len(detail) > 400:
            detail = detail[-400:]
        suffix = f": {detail}" if detail else ""
        raise RunnerError(
            f"command failed (exit {result.returncode}): "
            f"{' '.join(command)}{suffix}"
        )
    return result


def _normalized(
    entry,
    workload,
    optimize_mode,
    skipped,
    reason,
    outcome,
    stats,
    backend_syscalls,
    spec,
):
    return {
        "library": entry["library"],
        "backend": entry["backend"],
        "workload": workload,
        "spec": spec,
        "optimize_mode": optimize_mode,
        "skipped": skipped,
        "reason": "" if reason is None else reason,
        "outcome": outcome,
        "stats": stats,
        "backend_syscalls": backend_syscalls,
    }


def parse_tempus_output(series_name, workload, stdout):
    entry = records.SERIES_BY_NAME[series_name]
    try:
        payload = json.loads(stdout)
    except json.JSONDecodeError as exc:
        raise RunnerError(f"malformed JSON from tempus for {workload}: {exc}") from exc
    if not isinstance(payload, dict):
        raise RunnerError("tempus output must be a JSON object")
    meta = payload.get("meta")
    if not isinstance(meta, dict):
        raise RunnerError("tempus output missing meta")
    optimize_mode = meta.get("optimize_mode")
    backends = payload.get("backends")
    if not isinstance(backends, dict) or not backends.get("supported"):
        raise RunnerError("tempus backends section is unsupported")
    raw_records = backends.get("records")
    if not isinstance(raw_records, list):
        raise RunnerError("tempus backends records must be a list")
    match = None
    for item in raw_records:
        if not isinstance(item, dict):
            continue
        if item.get("workload") == workload and item.get("backend") == entry["backend"]:
            match = item
            break
    if match is None:
        raise RunnerError(
            f"tempus returned no record for {workload}/{entry['backend']}"
        )
    if match.get("skipped") is True:
        zeros = {"completed": 0, "bytes": 0, "failures": 0}
        zero_stats = dict.fromkeys(
            ("elapsed_ns", "throughput_ops_per_sec", "p50_ns", "p99_ns", "peak_rss_bytes"), 0)
        return _normalized(
            entry,
            workload,
            optimize_mode,
            True,
            match.get("reason", ""),
            zeros,
            zero_stats,
            None,
            dict(WORKLOAD_SPECS[workload]),
        )
    stats_in = match.get("stats")
    metrics = match.get("metrics")
    if not isinstance(stats_in, dict) or not isinstance(metrics, dict):
        raise RunnerError("tempus record missing stats or metrics")
    outcome_in = match.get("outcome")
    if not isinstance(outcome_in, dict):
        raise RunnerError("tempus record missing outcome")
    stats = {
        "elapsed_ns": stats_in.get("elapsed_ns"),
        "throughput_ops_per_sec": stats_in.get("throughput_ops_per_sec"),
        "p50_ns": stats_in.get("p50_ns"),
        "p99_ns": stats_in.get("p99_ns"),
        "peak_rss_bytes": stats_in.get("process_peak_rss_bytes"),
    }
    outcome = {
        "completed": outcome_in.get("completed"),
        "bytes": outcome_in.get("bytes"),
        "failures": outcome_in.get("failures"),
    }
    return _normalized(
        entry,
        workload,
        optimize_mode,
        False,
        match.get("reason", ""),
        outcome,
        stats,
        metrics.get("syscalls"),
        match.get("spec"),
    )


competitor_fallback_reason = records.competitor_fallback_reason


def parse_competitor_output(series_name, workload, stdout, stderr=""):
    entry = records.SERIES_BY_NAME[series_name]
    lines = [line for line in (stdout or "").splitlines() if line.strip()]
    if not lines:
        raise RunnerError(
            f"empty output from {entry['library']} for {workload}"
        )
    try:
        payload = json.loads(lines[-1])
    except json.JSONDecodeError as exc:
        raise RunnerError(
            f"malformed JSON from {entry['library']}: {exc}"
        ) from exc
    if not isinstance(payload, dict):
        raise RunnerError("competitor output must be a JSON object")
    expected_revision = COMPETITORS[entry["library"]]["revision"]
    if payload.get("revision") != expected_revision:
        raise RunnerError(f"{entry['library']} revision does not match pinned checkout")
    if payload.get("library") != entry["library"]:
        raise RunnerError(f"unexpected library name from {entry['library']} binary")
    if payload.get("backend") != entry["backend"]:
        raise RunnerError(f"unexpected backend from {entry['library']} binary")
    fallback_reason = records.competitor_fallback_reason(series_name, stderr)
    if fallback_reason is not None and payload.get("skipped") is not True:
        zero_outcome = {"completed": 0, "bytes": 0, "failures": 0}
        zero_stats = dict.fromkeys(
            ("elapsed_ns", "throughput_ops_per_sec", "p50_ns", "p99_ns", "peak_rss_bytes"), 0)
        return _normalized(
            entry,
            workload,
            payload.get("optimize_mode"),
            True,
            fallback_reason,
            zero_outcome,
            zero_stats,
            None,
            dict(WORKLOAD_SPECS[workload]),
        )
    stats = records.normalized_stats(payload.get("stats"))
    return _normalized(
        entry,
        workload,
        payload.get("optimize_mode"),
        payload.get("skipped"),
        payload.get("reason"),
        payload.get("outcome"),
        stats,
        None,
        payload.get("spec"),
    )


def parse_trial_output(series_name, workload, stdout, stderr=""):
    entry = records.SERIES_BY_NAME[series_name]
    if entry["library"] == "tempus":
        return parse_tempus_output(series_name, workload, stdout)
    return parse_competitor_output(series_name, workload, stdout, stderr=stderr)


def strace_available(strace="strace", run=None, timeout=STRACE_PROBE_TIMEOUT):
    if run is None:
        run = subprocess.run
    try:
        result = run(
            [strace, "-f", "-qq", "-c", "--", "true"],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return getattr(result, "returncode", 1) == 0


def _is_int_token(text):
    if not text:
        return False
    body = text[1:] if text[0] in "+-" else text
    return body.isdigit()


def parse_strace_total(text):
    if not text:
        return None
    for line in text.splitlines():
        tokens = line.split()
        if len(tokens) < 5 or tokens[-1] != "total":
            continue
        values = tokens[:-1]
        if len(values) >= 5 and _is_int_token(values[-1]) and _is_int_token(values[-2]):
            return int(values[-2])
        if _is_int_token(values[-1]):
            return int(values[-1])
        if len(values) >= 2 and _is_int_token(values[-2]):
            return int(values[-2])
    return None


def collect_strace_total(series_name, workload, binary, strace, timeout, run=None):
    command = [strace, "-f", "-qq", "-c", "--"] + command_for(
        series_name, workload, binary
    )
    env = None
    if records.SERIES_BY_NAME[series_name]["library"] == "zix":
        # Timing trials already proved the capability probe; skip the repeat
        # probe in the traced pass so preflight syscalls do not bias the total.
        env = os.environ.copy()
        env["BENCH_ZIX_SKIP_PROBE"] = "1"
    result = run_process(command, timeout, run, env=env)
    stderr = getattr(result, "stderr", "") or ""
    fallback_reason = records.competitor_fallback_reason(series_name, stderr)
    if fallback_reason is not None:
        raise RunnerError(
            f"{series_name}/{workload} fallback detected during strace pass: "
            f"{fallback_reason}"
        )
    payload = records.last_json_object(getattr(result, "stdout", "") or "")
    if payload is not None and payload.get("skipped") is True:
        reason = payload.get("reason") or "skipped"
        raise RunnerError(
            f"{series_name}/{workload} skipped during strace pass: {reason}"
        )
    value = parse_strace_total(stderr)
    if value is None:
        raise RunnerError(
            f"could not parse strace total for {series_name}/{workload}"
        )
    return value


def collect_revisions(libraries, repo_root, run=None):
    if run is None:
        run = subprocess.run
    revisions = {}
    for library in ("tempus", "libxev", "libuv", "zio", "zix"):
        if library not in libraries:
            continue
        if library == "tempus":
            revision = _tempus_revision(repo_root, run)
        else:
            revision = COMPETITORS[library]["revision"]
        revisions[library] = revision
    return revisions


def _tempus_revision(repo_root, run):
    try:
        result = run(
            ["git", "rev-parse", "HEAD"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=STRACE_PROBE_TIMEOUT,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RunnerError(f"failed to read tempus revision: {exc}") from exc
    if getattr(result, "returncode", 1) != 0:
        detail = (getattr(result, "stderr", "") or "").strip()
        raise RunnerError(f"git rev-parse HEAD failed: {detail}")
    revision = (getattr(result, "stdout", "") or "").strip()
    if records.REVISION_PATTERN.fullmatch(revision) is None:
        raise RunnerError(f"invalid tempus revision: {revision!r}")
    return revision


def _validate_trial_or_raise(trial, series_name, workload):
    try:
        records.validate_trial(
            trial,
            series_name,
            workload,
            optimize_mode=records.DEFAULT_OPTIMIZE_MODE,
        )
    except records.ValidationError as exc:
        raise RunnerError(
            f"invalid {series_name}/{workload} record: {exc}"
        ) from exc


def _aggregate_or_raise(series_name, workload, trials_data, syscalls, source):
    try:
        return records.aggregate_record(
            series_name, workload, trials_data, syscalls, source
        )
    except records.ValidationError as exc:
        raise RunnerError(
            f"invalid {series_name}/{workload} aggregate: {exc}"
        ) from exc


def run_comparison(
    cache_dir,
    trials=3,
    timeout=60,
    workloads=None,
    libraries=None,
    use_strace=True,
    strace="strace",
    zig="zig",
    repo_root=None,
    run=None,
):
    if run is None:
        run = subprocess.run
    if not isinstance(trials, int) or isinstance(trials, bool) or trials < 1:
        raise RunnerError("trials must be a positive integer")
    if timeout <= 0:
        raise RunnerError("timeout must be positive")
    cache_dir = Path(cache_dir)
    selected_workloads = (
        list(WORKLOAD_ORDER) if workloads is None else list(workloads)
    )
    selected_libraries = (
        list(DEFAULT_LIBRARIES) if libraries is None else list(libraries)
    )
    for name in selected_workloads:
        if name not in WORKLOAD_SPECS:
            raise RunnerError(f"unknown workload: {name}")
    for name in selected_libraries:
        if name != "tempus" and name not in COMPETITORS:
            raise RunnerError(f"unknown library: {name}")
    if repo_root is None:
        repo_root = Path(__file__).resolve().parents[2]
    series_names = selected_series(selected_libraries)
    if not series_names:
        raise RunnerError("no benchmark series selected")
    binaries = {}
    for library in selected_libraries:
        path = binary_path(cache_dir, library)
        if not path.is_file():
            raise RunnerError(
                f"missing benchmark binary for {library}: {path} "
                "(run setup_competitors.py first)"
            )
        binaries[library] = path
    revisions = collect_revisions(selected_libraries, repo_root, run=run)
    strace_ok = bool(use_strace and strace_available(strace, run=run))
    host = records.collect_host_metadata(
        zig=zig, strace_available=strace_ok, run=run
    )
    trial_results = {}
    for workload in selected_workloads:
        for trial_index in range(trials):
            order = rotate_series(series_names, trial_index)
            for series_name in order:
                entry = records.SERIES_BY_NAME[series_name]
                binary = binaries[entry["library"]]
                command = command_for(series_name, workload, binary)
                result = run_process(command, timeout, run)
                trial = parse_trial_output(
                    series_name,
                    workload,
                    result.stdout,
                    stderr=getattr(result, "stderr", "") or "",
                )
                _validate_trial_or_raise(trial, series_name, workload)
                trial_results.setdefault((series_name, workload), []).append(trial)
    output_records = []
    for workload in selected_workloads:
        for series_name in series_names:
            entry = records.SERIES_BY_NAME[series_name]
            trials_data = trial_results[(series_name, workload)]
            if all(bool(item.get("skipped")) for item in trials_data):
                record = _aggregate_or_raise(
                    series_name, workload, trials_data, None, "skipped"
                )
            else:
                syscalls = None
                source = "unavailable"
                if strace_ok:
                    syscalls = collect_strace_total(
                        series_name,
                        workload,
                        binaries[entry["library"]],
                        strace,
                        timeout,
                        run,
                    )
                    source = "strace_total"
                record = _aggregate_or_raise(
                    series_name, workload, trials_data, syscalls, source
                )
            output_records.append(record)
    artifact = {
        "schema_version": records.SCHEMA_VERSION,
        "optimize_mode": records.DEFAULT_OPTIMIZE_MODE,
        "trials": trials,
        "seed": DEFAULT_SEED,
        "host": host,
        "revisions": revisions,
        "records": output_records,
    }
    try:
        records.validate_artifact(
            artifact, expected_optimize_mode=records.DEFAULT_OPTIMIZE_MODE
        )
    except records.ValidationError as exc:
        raise RunnerError(f"artifact validation failed: {exc}") from exc
    return artifact


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-dir", default=None)
    parser.add_argument("--output", required=True)
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--timeout", type=float, default=60)
    parser.add_argument("--workloads", default="all")
    parser.add_argument("--libraries", default=",".join(DEFAULT_LIBRARIES))
    parser.add_argument("--no-strace", action="store_true")
    parser.add_argument("--strace", default="strace")
    parser.add_argument("--zig", default="zig")
    return parser


def main(argv=None, run=None, stdout=None, stderr=None):
    stdout = sys.stdout if stdout is None else stdout
    stderr = sys.stderr if stderr is None else stderr
    args = build_parser().parse_args(argv)
    try:
        cache_dir = resolve_cache_dir(args.cache_dir)
        workloads = parse_workloads(args.workloads)
        libraries = parse_libraries(args.libraries)
        artifact = run_comparison(
            cache_dir=cache_dir,
            trials=args.trials,
            timeout=args.timeout,
            workloads=workloads,
            libraries=libraries,
            use_strace=not args.no_strace,
            strace=args.strace,
            zig=args.zig,
            run=run,
        )
        output = Path(args.output)
        records.write_json(output, artifact)
    except (RunnerError, records.ValidationError, ValueError, OSError) as exc:
        print(f"error: {exc}", file=stderr)
        return 1
    print(
        f"wrote {output} ({len(artifact['records'])} records, "
        f"trials={artifact['trials']}, "
        f"strace={artifact['host']['strace_available']})",
        file=stdout,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
