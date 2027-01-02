"""Marker-scoped benchmark summary table and chart report generation."""

import argparse
import json
import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from bench_compare import WORKLOAD_ORDER
    from bench_compare import charts, records
else:
    from . import WORKLOAD_ORDER
    from . import charts, records

START_MARKER = "<!-- bench-results:start -->"
END_MARKER = "<!-- bench-results:end -->"
MAX_LINE_COLUMNS = 120
WRAP_COLUMNS = 114
BULLET_WRAP_COLUMNS = 116
CHART_ORDER = (
    (
        "throughput-chart.svg",
        "Throughput comparison (ops/s, higher is better)",
    ),
    (
        "latency-chart.svg",
        "Latency comparison (p50 solid and p99 translucent, lower is better)",
    ),
    (
        "rss-chart.svg",
        "Peak RSS comparison (MiB, lower is better)",
    ),
    (
        "syscalls-chart.svg",
        "Whole-process syscall comparison (lower is better)",
    ),
)
REVISION_ORDER = ("tempus", "libxev", "libuv", "zio", "zix")
ZIX_TOPOLOGY_CAVEAT = (
    "Comparability caveat: zix rows are not a like-for-like topology ranking. "
    "The zix harness uses one in-process zix .URING server worker (pinned to a "
    "CPU slot by pinned zix) serving one shared server endpoint, plus a "
    "single-thread nonblocking client loop. The other series run one unpinned "
    "loop thread with one independent server endpoint per pair. Treat zix rows "
    "as observed zix results, not directly rank-comparable with the other series."
)


class ReportError(RuntimeError):
    """Raised when report inputs or markers are invalid."""


def _read_exact(path):
    path = Path(path)
    try:
        with open(path, "r", encoding="ascii", newline="") as handle:
            return handle.read()
    except OSError as exc:
        raise ReportError(f"cannot read {path}: {exc}") from exc
    except UnicodeDecodeError as exc:
        raise ReportError(f"{path} must be ASCII: {exc}") from exc


def _write_exact(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        payload = text.encode("ascii")
    except UnicodeEncodeError as exc:
        raise ReportError(f"{path} must be ASCII: {exc}") from exc
    with open(path, "wb") as handle:
        handle.write(payload)


def locate_block(text):
    if text.count(START_MARKER) != 1 or text.count(END_MARKER) != 1:
        raise ReportError("README must contain exactly one bench-results marker pair")
    start_index = text.index(START_MARKER)
    end_index = text.index(END_MARKER)
    if end_index < start_index:
        raise ReportError("bench-results end marker appears before start marker")
    return start_index + len(START_MARKER), end_index


def replace_block(text, body):
    start, end = locate_block(text)
    return text[:start] + "\n" + body + "\n" + text[end:]


def _wrap_plain(text, width=WRAP_COLUMNS):
    words = str(text).split()
    if not words:
        return [""]
    lines = []
    current = words[0]
    for word in words[1:]:
        if len(current) + 1 + len(word) <= width:
            current = current + " " + word
        else:
            lines.append(current)
            current = word
    lines.append(current)
    return lines


def _append_paragraph(lines, text):
    lines.extend(_wrap_plain(text))


def _append_bullet(lines, label, value):
    prefix = f"- {label}: "
    words = str(value).split()
    if not words:
        lines.append(prefix.rstrip())
        return
    current = prefix + words[0]
    for word in words[1:]:
        if len(current) + 1 + len(word) <= BULLET_WRAP_COLUMNS:
            current = current + " " + word
        else:
            lines.append(current)
            current = "  " + word
    lines.append(current)


def _validate_bounds(text, label):
    try:
        text.encode("ascii")
    except UnicodeEncodeError as exc:
        raise ReportError(f"{label} must be ASCII: {exc}") from exc
    for number, line in enumerate(text.splitlines(), 1):
        if len(line) > MAX_LINE_COLUMNS:
            raise ReportError(
                f"{label}:{number} has {len(line)} columns "
                f"(limit {MAX_LINE_COLUMNS})"
            )


def _table_row(record):
    if record["skipped"]:
        return (
            f"| {record['workload']} | {record['library']} | "
            f"{record['backend']} | skipped | n/a | n/a | n/a | n/a | skipped |"
        )
    throughput = charts.format_throughput(record["throughput_ops_per_sec"])
    p50 = charts.format_latency(record["p50_ns"])
    p99 = charts.format_latency(record["p99_ns"])
    rss = charts.format_rss(record["peak_rss_bytes"])
    syscalls = charts.format_syscalls(record["syscalls"])
    notes = ""
    if record.get("backend_syscalls") is not None:
        notes = f"backend_syscalls={record['backend_syscalls']}"
    return (
        f"| {record['workload']} | {record['library']} | {record['backend']} | "
        f"{throughput} | {p50} | {p99} | {rss} | {syscalls} | {notes} |"
    )


def _setup_notes(artifact):
    parts = []
    for record in artifact["records"]:
        if record["skipped"]:
            continue
        setup = record.get("setup_ns")
        probe = record.get("probe_ns")
        if setup is None and probe is None:
            continue
        label = f"{record['library']} `{record['workload']}`"
        details = []
        if setup is not None:
            details.append(f"setup={charts.format_latency(setup)}")
        if probe is not None:
            details.append(f"probe={charts.format_latency(probe)}")
        parts.append(label + " " + ", ".join(details))
    if not parts:
        return None
    return (
        "Setup timing (median across trials; included in throughput elapsed to "
        "match peer harness boundaries, while the zix capability probe runs "
        "outside the timer): " + "; ".join(parts) + "."
    )


def render_markdown(artifact):
    try:
        records.validate_artifact(artifact)
    except records.ValidationError as exc:
        raise ReportError(f"invalid artifact: {exc}") from exc
    host = artifact["host"]
    lines = [
        "## Head-to-Head Comparison",
        "",
        f"- Optimize mode: {artifact['optimize_mode']}",
        f"- Timing: medians of {artifact['trials']} fresh isolated processes "
        "per series and workload (throughput, p50, p99, peak RSS)",
        f"- Fixed seed: 0x{artifact['seed']:x} ({artifact['seed']})",
        f"- Host: {host['os']} {host['arch']}",
    ]
    _append_bullet(lines, "Kernel", host["kernel"])
    _append_bullet(lines, "CPU", host["cpu"])
    lines.append(f"- Zig: {host['zig_version']}")
    if host["strace_available"]:
        lines.append(
            "- Syscalls: single separate `strace -f -qq -c` pass per series "
            "and workload (not a median)"
        )
    else:
        lines.append("- Syscalls: unavailable (whole-process counts are n/a)")
    lines.append("- Pinned revisions:")
    for library in REVISION_ORDER:
        if library in artifact["revisions"]:
            lines.append(f"  - {library}: `{artifact['revisions'][library]}`")
    lines.extend(["", "### Charts", ""])
    for filename, alt_text in CHART_ORDER:
        lines.append(f"![{alt_text}](charts/{filename})")
        lines.append("")
    lines.append("### Summary Table")
    lines.append("")
    lines.append(
        "| Workload | Library | Backend | Throughput | p50 | p99 | "
        "Peak RSS | Syscalls | Notes |"
    )
    lines.append("| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | --- |")
    records_by_key = {}
    for record in artifact["records"]:
        records_by_key[(record["workload"], record["series"])] = record
    series_names = [entry["name"] for entry in records.SERIES]
    present = [
        name
        for name in series_names
        if any(key[1] == name for key in records_by_key)
    ]
    workloads = [
        name
        for name in WORKLOAD_ORDER
        if any(key[0] == name for key in records_by_key)
    ]
    for workload in workloads:
        for series_name in present:
            record = records_by_key.get((workload, series_name))
            if record is None:
                continue
            lines.append(_table_row(record))
    skipped_items = []
    for record in artifact["records"]:
        if record["skipped"]:
            item = f"- {record['library']} `{record['workload']}`: {record['reason']}"
            if item not in skipped_items:
                skipped_items.append(item)
    lines.append("")
    if skipped_items:
        lines.append("Skipped rows:")
        lines.extend(skipped_items)
        lines.append("")
    setup_notes = _setup_notes(artifact)
    if setup_notes is not None:
        _append_paragraph(lines, setup_notes)
    if any(record["library"] == "zix" for record in artifact["records"]):
        _append_paragraph(lines, ZIX_TOPOLOGY_CAVEAT)
    _append_paragraph(
        lines,
        "Syscalls are whole-process `strace -f -qq -c` totals collected in a "
        "separate pass from timing and include process startup and teardown; "
        "`n/a` means the count was not collected.",
    )
    _append_paragraph(
        lines,
        "Notes of the form `backend_syscalls=N` are Tempus internal loop "
        "backend counters and are never merged with whole-process strace totals.",
    )
    body = "\n".join(lines)
    _validate_bounds(body, "bench-results block")
    return body


def load_artifact(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        raise ReportError(f"cannot read artifact {path}: {exc}") from exc
    try:
        return records.validate_artifact(payload)
    except records.ValidationError as exc:
        raise ReportError(f"invalid artifact: {exc}") from exc


def write_outputs(artifact, readme_path, charts_dir):
    try:
        records.validate_artifact(artifact)
    except records.ValidationError as exc:
        raise ReportError(f"invalid artifact: {exc}") from exc
    readme_path = Path(readme_path)
    charts_dir = Path(charts_dir)
    text = _read_exact(readme_path)
    body = render_markdown(artifact)
    new_text = replace_block(text, body)
    _validate_bounds(new_text, str(readme_path))
    svgs = charts.render_all(artifact)
    charts_dir.mkdir(parents=True, exist_ok=True)
    written = []
    for filename in charts.CHART_FILES:
        target = charts_dir / filename
        _write_exact(target, svgs[filename])
        written.append(target)
    _write_exact(readme_path, new_text)
    return [readme_path] + written


def _first_diff_summary(actual, expected):
    actual_lines = actual.splitlines()
    expected_lines = expected.splitlines()
    count = max(len(actual_lines), len(expected_lines))
    for index in range(count):
        left = actual_lines[index] if index < len(actual_lines) else "<missing>"
        right = expected_lines[index] if index < len(expected_lines) else "<missing>"
        if left != right:
            return (
                f"line {index + 1}: expected {right[:56]!r}, "
                f"found {left[:56]!r}"
            )
    if actual != expected:
        return "trailing newline differs"
    return "unknown difference"


def check_outputs(artifact, readme_path, charts_dir):
    try:
        records.validate_artifact(artifact)
    except records.ValidationError as exc:
        raise ReportError(f"invalid artifact: {exc}") from exc
    readme_path = Path(readme_path)
    charts_dir = Path(charts_dir)
    mismatches = []
    svgs = charts.render_all(artifact)
    try:
        text = _read_exact(readme_path)
    except ReportError as exc:
        mismatches.append(str(exc))
    else:
        try:
            start, end = locate_block(text)
            expected_block = "\n" + render_markdown(artifact) + "\n"
            actual_block = text[start:end]
            if actual_block != expected_block:
                mismatches.append(
                    f"{readme_path}: generated block differs "
                    f"({_first_diff_summary(actual_block, expected_block)})"
                )
        except ReportError as exc:
            mismatches.append(f"{readme_path}: {exc}")
    for filename in charts.CHART_FILES:
        target = charts_dir / filename
        try:
            current = _read_exact(target)
        except ReportError as exc:
            mismatches.append(str(exc))
            continue
        expected = svgs[filename]
        if current != expected:
            mismatches.append(
                f"{target}: content differs "
                f"({_first_diff_summary(current, expected)})"
            )
    return mismatches


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", required=True)
    parser.add_argument("--readme", default="bench/README.md")
    parser.add_argument("--charts-dir", default="bench/charts")
    parser.add_argument("--check", action="store_true")
    return parser


def main(argv=None, stdout=None, stderr=None):
    stdout = sys.stdout if stdout is None else stdout
    stderr = sys.stderr if stderr is None else stderr
    args = build_parser().parse_args(argv)
    try:
        artifact = load_artifact(args.input)
        if args.check:
            mismatches = check_outputs(artifact, args.readme, args.charts_dir)
            if mismatches:
                for item in mismatches:
                    print(f"mismatch: {item}", file=stderr)
                print(
                    f"out of date: {len(mismatches)} file(s) differ",
                    file=stderr,
                )
                return 1
            print(
                f"up to date: {args.readme} and {len(charts.CHART_FILES)} charts "
                "match generated output",
                file=stdout,
            )
            return 0
        written = write_outputs(artifact, args.readme, args.charts_dir)
    except (ReportError, records.ValidationError, ValueError, OSError) as exc:
        print(f"error: {exc}", file=stderr)
        return 1
    print(f"wrote {len(written)} file(s)", file=stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
