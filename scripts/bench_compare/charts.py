"""Deterministic pure-SVG comparison chart rendering."""

import sys
from pathlib import Path
from xml.sax.saxutils import escape

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from bench_compare import WORKLOAD_ORDER, WORKLOAD_SPECS
    from bench_compare import records
else:
    from . import WORKLOAD_ORDER, WORKLOAD_SPECS
    from . import records

FONT_FAMILY = "-apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif"
SVG_WIDTH = 960
CONTENT_LEFT = 32
CONTENT_RIGHT = 928
LABEL_X = 48
BAR_X = 200
BAR_MAX_WIDTH = 520
ROW_HEIGHT = 18
BAR_HEIGHT = 13
GROUP_HEADER_HEIGHT = 20
GROUP_GAP = 14
MAX_LINE_COLUMNS = 120
MAX_LINES = 600
CHART_FILES = (
    "throughput-chart.svg",
    "latency-chart.svg",
    "rss-chart.svg",
    "syscalls-chart.svg",
)
CHART_CONFIG = {
    "throughput": {
        "filename": "throughput-chart.svg",
        "title": "Throughput Comparison (ops/s)",
        "direction": "Higher is better",
        "desc": (
            "Grouped horizontal bars comparing throughput in operations per second; "
            "higher is better."
        ),
    },
    "latency": {
        "filename": "latency-chart.svg",
        "title": "Latency Comparison (p50 / p99)",
        "direction": "Lower is better",
        "desc": (
            "Grouped horizontal bars comparing latency; p50 is drawn solid over a "
            "translucent p99 bar; lower is better."
        ),
    },
    "rss": {
        "filename": "rss-chart.svg",
        "title": "Peak RSS Comparison (MiB)",
        "direction": "Lower is better",
        "desc": (
            "Grouped horizontal bars comparing process peak resident set size in "
            "MiB; lower is better."
        ),
    },
    "syscalls": {
        "filename": "syscalls-chart.svg",
        "title": "Syscall Comparison (strace totals)",
        "direction": "Lower is better",
        "desc": (
            "Grouped horizontal bars comparing whole-process strace syscall totals "
            "collected in a separate pass; lower is better."
        ),
    },
}


def xml_escape(text):
    return escape(str(text), {'"': "&quot;", "'": "&apos;"})


def format_throughput(value):
    if value is None:
        return "n/a"
    if value >= 1_000_000_000:
        text = f"{value / 1_000_000_000:.2f}G"
    elif value >= 1_000_000:
        text = f"{value / 1_000_000:.2f}M"
    elif value >= 1_000:
        text = f"{value / 1_000:.1f}k"
    else:
        text = str(int(value))
    return f"{text} ops/s"


def format_latency(ns):
    if ns is None:
        return "n/a"
    if ns >= 1_000_000:
        return f"{ns / 1_000_000:.2f} ms"
    if ns >= 1_000:
        return f"{ns / 1_000:.1f} us"
    return f"{int(ns)} ns"


def _latency_unit(ns):
    if ns >= 1_000_000:
        return "ms"
    if ns >= 1_000:
        return "us"
    return "ns"


def format_latency_pair(p50, p99):
    if p50 is None or p99 is None:
        return "n/a"
    p50_unit, p99_unit = _latency_unit(p50), _latency_unit(p99)
    if p50_unit != p99_unit:
        return f"{format_latency(p50)} / {format_latency(p99)}"
    if p50_unit == "ms":
        return f"{p50 / 1_000_000:.2f} / {p99 / 1_000_000:.2f} ms"
    if p50_unit == "us":
        return f"{p50 / 1_000:.1f} / {p99 / 1_000:.1f} us"
    return f"{int(p50)} / {int(p99)} ns"


def format_rss(value):
    if value is None:
        return "n/a"
    return f"{value / (1024 * 1024):.2f} MiB"


def format_syscalls(value):
    if value is None:
        return "n/a"
    return f"{int(value):,}"


def _wrap_escaped(text, max_width):
    words = str(text).split()
    if not words:
        return [""]
    lines = []
    current = ""
    for word in words:
        escaped = xml_escape(word)
        if not current:
            current = escaped
        elif len(current) + 1 + len(escaped) <= max_width:
            current = current + " " + escaped
        else:
            lines.append(current)
            current = escaped
    lines.append(current)
    return lines


def _record_map(artifact):
    mapping = {}
    for record in artifact["records"]:
        mapping[(record["workload"], record["series"])] = record
    return mapping


def present_workloads(artifact):
    seen = {record["workload"] for record in artifact["records"]}
    return [name for name in WORKLOAD_ORDER if name in seen]


def present_series(artifact):
    seen = {record["series"] for record in artifact["records"]}
    return [entry for entry in records.SERIES if entry["name"] in seen]


def _workload_label(workload):
    spec = WORKLOAD_SPECS[workload]
    unit = "pairs" if workload in ("tcp_echo", "udp_exchange") else "h"
    return (
        f"{workload} ({spec['handles']} {unit}, {spec['iterations']} it, "
        f"{spec['payload_len']} B)"
    )


def _metric_values(record, metric):
    if record is None:
        return "n/a", True, []
    if record["skipped"]:
        return "skipped", True, []
    if metric == "throughput":
        value = record["throughput_ops_per_sec"]
        if value is None:
            return "n/a", True, []
        return format_throughput(value), False, [("solid", value)]
    if metric == "latency":
        p50 = record["p50_ns"]
        p99 = record["p99_ns"]
        if p50 is None or p99 is None:
            return "n/a", True, []
        return format_latency_pair(p50, p99), False, [("p99", p99), ("p50", p50)]
    if metric == "rss":
        value = record["peak_rss_bytes"]
        if value is None:
            return "n/a", True, []
        return format_rss(value), False, [("solid", value)]
    if metric == "syscalls":
        value = record["syscalls"]
        if value is None:
            return "n/a", True, []
        return format_syscalls(value), False, [("solid", value)]
    raise ValueError(f"unknown chart metric: {metric}")


def _syscalls_banner(artifact):
    if not artifact["host"]["strace_available"]:
        return "strace unavailable - whole-process syscall counts are n/a"
    has_data = any(
        (not record["skipped"]) and record.get("syscalls") is not None
        for record in artifact["records"]
    )
    if not has_data:
        return "whole-process syscall counts were not collected - rows are n/a"
    return None


def _bar_width(value, scale_max):
    if value <= 0:
        return 0.0
    return max(2.0, (float(value) / float(scale_max)) * BAR_MAX_WIDTH)


ZIX_CAVEAT = (
    "Topology caveat: zix uses one in-process pinned .URING server worker "
    "and a shared server endpoint; zix rows are not directly rank-comparable."
)


def _has_zix(series_entries):
    return any(entry["library"] == "zix" for entry in series_entries)


def _desc_text(artifact, config, workloads, series_entries):
    host = artifact["host"]
    cpu = records.ascii_text(host["cpu"])
    kernel = records.ascii_text(host["kernel"])
    zig_version = records.ascii_text(host["zig_version"])
    optimize_mode = records.ascii_text(artifact["optimize_mode"])
    series_names = ", ".join(entry["name"] for entry in series_entries)
    workload_names = ", ".join(workloads)
    caveat = f" {ZIX_CAVEAT}" if _has_zix(series_entries) else ""
    return (
        f"{config['title']}. {config['desc']} "
        f"Series: {series_names}. Workloads: {workload_names}. "
        f"Host CPU: {cpu}; kernel {kernel}; "
        f"Zig {zig_version}; {optimize_mode}; "
        f"seed 0x{artifact['seed']:x}; median of {artifact['trials']} trials. "
        "Skipped rows have no measured value and n/a rows have no collected value. "
        "Deterministic offline SVG with no scripts, foreignObject, or external resources."
        f"{caveat}"
    )


def _append_desc(lines, text):
    wrapped = _wrap_escaped(text, 64)
    lines.append(f'  <desc id="chart-desc">{wrapped[0]}')
    for part in wrapped[1:-1]:
        lines.append(f"    {part}")
    if len(wrapped) > 1:
        lines.append(f"    {wrapped[-1]}</desc>")
    else:
        lines[-1] += "</desc>"


def _render(artifact, metric, scale):
    config = CHART_CONFIG[metric]
    rec_map = _record_map(artifact)
    workloads = present_workloads(artifact)
    series_entries = present_series(artifact)
    host = artifact["host"]
    strace_text = "strace available" if host["strace_available"] else "strace unavailable"
    optimize_mode = records.ascii_text(artifact["optimize_mode"])
    subtitle_texts = [
        (
            f"{config['direction']} - {optimize_mode} - "
            f"median of {artifact['trials']} trials"
        ),
        (
            f"seed 0x{artifact['seed']:x} - Zig "
            f"{records.ascii_text(host['zig_version'])} - {strace_text}"
        ),
        (
            f"{records.ascii_text(host['os'])}/{records.ascii_text(host['arch'])} - "
            f"kernel {records.ascii_text(host['kernel'])}"
        ),
    ]
    if _has_zix(series_entries):
        subtitle_texts.append(ZIX_CAVEAT)
    subtitle_lines = []
    for text in subtitle_texts:
        subtitle_lines.extend(_wrap_escaped(text, 84))
    banner = _syscalls_banner(artifact) if metric == "syscalls" else None
    banner_lines = _wrap_escaped(banner, 84) if banner else []
    y_cursor = 60
    subtitle_ys = []
    for _ in subtitle_lines:
        subtitle_ys.append(y_cursor)
        y_cursor += 16
    banner_ys = []
    for _ in banner_lines:
        banner_ys.append(y_cursor)
        y_cursor += 16
    legend_y = y_cursor + 8
    content_top = legend_y + 26
    cursor = content_top
    body = []
    for workload in workloads:
        label = _workload_label(workload)
        body.append(
            f'  <text x="{CONTENT_LEFT}" y="{cursor + 12}" font-size="12" '
            f'font-weight="600" fill="#374151">{xml_escape(label)}</text>'
        )
        cursor += GROUP_HEADER_HEIGHT
        for entry in series_entries:
            record = rec_map.get((workload, entry["name"]))
            text, muted, bars = _metric_values(record, metric)
            bar_y = cursor + 2
            text_y = cursor + 12
            color = entry["color"]
            for kind, value in bars:
                width = _bar_width(value, scale)
                if width <= 0:
                    continue
                if kind == "p99":
                    body.append(
                        f'  <rect x="{BAR_X}" y="{bar_y}" width="{width:.1f}" '
                        f'height="{BAR_HEIGHT}" rx="3" fill="{color}" '
                        f'fill-opacity="0.35"/>'
                    )
                else:
                    body.append(
                        f'  <rect x="{BAR_X}" y="{bar_y}" width="{width:.1f}" '
                        f'height="{BAR_HEIGHT}" rx="3" fill="{color}"/>'
                    )
            body.append(
                f'  <text x="{LABEL_X}" y="{text_y}" font-size="11" '
                f'fill="#374151">{xml_escape(entry["name"])}</text>'
            )
            fill = "#9ca3af" if muted else "#374151"
            body.append(
                f'  <text x="{CONTENT_RIGHT}" y="{text_y}" text-anchor="end" '
                f'font-size="11" fill="{fill}">{xml_escape(text)}</text>'
            )
            cursor += ROW_HEIGHT
        body.append(
            f'  <line x1="{CONTENT_LEFT}" y1="{cursor + 4}" x2="{CONTENT_RIGHT}" '
            f'y2="{cursor + 4}" stroke="#e5e7eb" stroke-width="1"/>'
        )
        cursor += GROUP_GAP
    height = int(cursor + 12)
    lines = ['<?xml version="1.0" encoding="UTF-8"?>']
    lines.append(
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{SVG_WIDTH}" '
        f'height="{height}" viewBox="0 0 {SVG_WIDTH} {height}"'
    )
    lines.append('     role="img" aria-labelledby="chart-title chart-desc"')
    lines.append(f'     font-family="{xml_escape(FONT_FAMILY)}">')
    lines.append(
        f'  <title id="chart-title">{xml_escape(config["title"])}</title>'
    )
    _append_desc(lines, _desc_text(artifact, config, workloads, series_entries))
    lines.append('  <rect width="100%" height="100%" fill="#ffffff"/>')
    lines.append('  <rect x="0.5" y="0.5" width="959" height="'
                 f'{height - 1}" fill="none" stroke="#e5e7eb" rx="12"/>')
    lines.append('  <g font-size="20" font-weight="600" fill="#111827">')
    lines.append(f'    <text x="{CONTENT_LEFT}" y="38">{xml_escape(config["title"])}</text>')
    lines.append("  </g>")
    lines.append('  <g font-size="11" fill="#6b7280">')
    for index, text in enumerate(subtitle_lines):
        lines.append(
            f'    <text x="{CONTENT_LEFT}" y="{subtitle_ys[index]}">{text}</text>'
        )
    lines.append("  </g>")
    if banner_lines:
        lines.append('  <g font-size="11" fill="#b91c1c">')
        for index, text in enumerate(banner_lines):
            lines.append(
                f'    <text x="{CONTENT_LEFT}" y="{banner_ys[index]}">{text}</text>'
            )
        lines.append("  </g>")
    legend_x = CONTENT_LEFT
    for entry in series_entries:
        lines.append(
            f'  <rect x="{legend_x}" y="{legend_y - 9}" width="12" height="12" '
            f'rx="3" fill="{entry["color"]}"/>'
        )
        lines.append(
            f'  <text x="{legend_x + 18}" y="{legend_y}" font-size="11" '
            f'fill="#374151">{xml_escape(entry["name"])}</text>'
        )
        legend_x += 20 + len(entry["name"]) * 7 + 18
    lines.append(
        f'  <line x1="{CONTENT_LEFT}" y1="{legend_y + 6}" '
        f'x2="{CONTENT_RIGHT}" y2="{legend_y + 6}" '
        'stroke="#e5e7eb" stroke-width="1"/>'
    )
    lines.extend(body)
    lines.append("</svg>")
    return "\n".join(lines) + "\n"


def _compute_scale(artifact, metric):
    scale = 0
    for record in artifact["records"]:
        _, _, bars = _metric_values(record, metric)
        for _, value in bars:
            if value > scale:
                scale = value
    return max(scale, 1)


def validate_svg_text(text, label):
    try:
        text.encode("ascii")
    except UnicodeEncodeError as exc:
        raise ValueError(f"{label} contains non-ASCII characters") from exc
    lines = text.splitlines()
    if len(lines) > MAX_LINES:
        raise ValueError(f"{label} has {len(lines)} lines (limit {MAX_LINES})")
    for number, line in enumerate(lines, 1):
        if len(line) > MAX_LINE_COLUMNS:
            raise ValueError(
                f"{label}:{number} has {len(line)} columns "
                f"(limit {MAX_LINE_COLUMNS})"
            )


def _render_checked(artifact, metric):
    text = _render(artifact, metric, _compute_scale(artifact, metric))
    validate_svg_text(text, CHART_CONFIG[metric]["filename"])
    return text


def render_throughput(artifact):
    return _render_checked(artifact, "throughput")


def render_latency(artifact):
    return _render_checked(artifact, "latency")


def render_rss(artifact):
    return _render_checked(artifact, "rss")


def render_syscalls(artifact):
    return _render_checked(artifact, "syscalls")


def render_all(artifact):
    return {
        "throughput-chart.svg": render_throughput(artifact),
        "latency-chart.svg": render_latency(artifact),
        "rss-chart.svg": render_rss(artifact),
        "syscalls-chart.svg": render_syscalls(artifact),
    }
