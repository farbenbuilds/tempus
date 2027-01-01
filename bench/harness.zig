//! Benchmark statistics, host metadata, JSON formatting, and OS counters.

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

pub const Stats = struct {
    ops: u64,
    elapsed_ns: u64,
    throughput_ops_per_sec: u64,
    p50_ns: u64,
    p99_ns: u64,
    cpu_ns: u64,
    alloc_calls: u64,
    process_peak_rss_bytes: u64,
    current_rss_bytes: u64,
};

pub const HostMeta = struct {
    os: []const u8,
    arch: []const u8,
    zig_version: []const u8,
    optimize_mode: []const u8,
    active_isa: []const u8,
    active_width: usize,
};

pub fn now_ns(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

pub fn elapsed_ns(start_ns: u64, end_ns: u64) u64 {
    return if (end_ns >= start_ns) end_ns - start_ns else 0;
}

/// Sorts the caller slice in place and returns the nearest-rank percentile.
pub fn percentile_ns(samples: []u64, pct: u8) u64 {
    std.debug.assert(pct <= 100);
    if (samples.len == 0) return 0;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    if (pct == 0) return samples[0];
    const rank = (@as(usize, pct) * samples.len + 99) / 100;
    const index = @min(rank - 1, samples.len - 1);
    return samples[index];
}

/// Process CPU time on supported native targets, or zero where unavailable.
pub fn cpu_time_ns(io: std.Io) u64 {
    switch (builtin.os.tag) {
        .linux,
        .macos,
        .ios,
        .tvos,
        .watchos,
        .visionos,
        .freebsd,
        .netbsd,
        .openbsd,
        .dragonfly,
        .illumos,
        .haiku,
        .windows,
        => {
            const timestamp = std.Io.Clock.cpu_process.now(io);
            if (timestamp.nanoseconds <= 0) return 0;
            return @intCast(timestamp.nanoseconds);
        },
        else => return 0,
    }
}

fn read_status_kib(io: std.Io, marker: []const u8) u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    var buffer: [4096]u8 = undefined;
    const contents = std.Io.Dir.cwd().readFile(io, "/proc/self/status", &buffer) catch return 0;
    const marker_at = std.mem.indexOf(u8, contents, marker) orelse return 0;
    var cursor = marker_at + marker.len;
    while (cursor < contents.len and (contents[cursor] == ' ' or contents[cursor] == '\t')) {
        cursor += 1;
    }
    const digits_start = cursor;
    while (cursor < contents.len and std.ascii.isDigit(contents[cursor])) {
        cursor += 1;
    }
    if (cursor == digits_start) return 0;
    const value = std.fmt.parseInt(u64, contents[digits_start..cursor], 10) catch return 0;
    return value *| 1024;
}

/// Process-lifetime high-water mark from `VmHWM:` on Linux, zero elsewhere.
pub fn process_peak_rss_bytes(io: std.Io) u64 {
    return read_status_kib(io, "VmHWM:");
}

/// Current resident set size from `VmRSS:` on Linux, zero elsewhere.
pub fn current_rss_bytes(io: std.Io) u64 {
    return read_status_kib(io, "VmRSS:");
}

pub fn optimize_mode_name() []const u8 {
    return switch (builtin.mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

pub fn host_meta() HostMeta {
    return .{
        .os = @tagName(builtin.os.tag),
        .arch = @tagName(builtin.cpu.arch),
        .zig_version = builtin.zig_version_string,
        .optimize_mode = optimize_mode_name(),
        .active_isa = @tagName(tempus.simd.active_isa),
        .active_width = tempus.simd.active_width,
    };
}

pub fn make_stats(
    ops: u64,
    elapsed: u64,
    samples: []u64,
    cpu_ns: u64,
    alloc_calls: u64,
    process_peak_rss: u64,
    current_rss: u64,
) Stats {
    const raw_throughput: u128 = if (elapsed == 0)
        0
    else
        (@as(u128, ops) * std.time.ns_per_s) / elapsed;
    const throughput: u64 = @intCast(@min(raw_throughput, @as(u128, std.math.maxInt(u64))));
    return .{
        .ops = ops,
        .elapsed_ns = elapsed,
        .throughput_ops_per_sec = throughput,
        .p50_ns = percentile_ns(samples, 50),
        .p99_ns = percentile_ns(samples, 99),
        .cpu_ns = cpu_ns,
        .alloc_calls = alloc_calls,
        .process_peak_rss_bytes = process_peak_rss,
        .current_rss_bytes = current_rss,
    };
}

pub fn append_fmt(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const text = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(text);
    try out.appendSlice(gpa, text);
}

pub fn append_json_string(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: []const u8) !void {
    try out.append(gpa, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => if (byte < 0x20) {
                try append_fmt(out, gpa, "\\u{x:0>4}", .{byte});
            } else {
                try out.append(gpa, byte);
            },
        }
    }
    try out.append(gpa, '"');
}

pub fn append_stats_json(out: *std.ArrayList(u8), gpa: std.mem.Allocator, stats: Stats) !void {
    try append_fmt(
        out,
        gpa,
        "{{\"ops\":{d},\"elapsed_ns\":{d},\"throughput_ops_per_sec\":{d}," ++
            "\"p50_ns\":{d},\"p99_ns\":{d},\"cpu_ns\":{d},\"alloc_calls\":{d}," ++
            "\"process_peak_rss_bytes\":{d},\"current_rss_bytes\":{d}}}",
        .{
            stats.ops,
            stats.elapsed_ns,
            stats.throughput_ops_per_sec,
            stats.p50_ns,
            stats.p99_ns,
            stats.cpu_ns,
            stats.alloc_calls,
            stats.process_peak_rss_bytes,
            stats.current_rss_bytes,
        },
    );
}
