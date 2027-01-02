//! Shared CLI, fixed-spec, statistics, and JSON helpers for competitor
//! comparison harnesses. Workload semantics mirror tests/perf-test/workloads.zig.

const std = @import("std");
const builtin = @import("builtin");

pub const default_seed: u64 = 0x9e37_79b9_7f4a_7c15;
pub const max_handles: usize = 256;
pub const max_pairs: usize = 32;
pub const max_payload: usize = 1024;
pub const max_samples: usize = 16384;
pub const timeout_ns: u64 = 10 * std.time.ns_per_s;

pub const Workload = enum(u8) {
    timer_churn = 0,
    async_wake = 1,
    tcp_echo = 2,
    udp_exchange = 3,
    cancellation = 4,
    close_drain = 5,
};

pub const Spec = struct {
    handles: u32,
    iterations: u32,
    payload_len: usize,
    seed: u64,
};

pub const Options = struct {
    workload: Workload,
    spec: Spec,
};

pub const Outcome = struct {
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,
};

pub const RunResult = struct {
    outcome: Outcome,
    sample_count: usize,
    setup_ns: ?u64 = null,
};

pub const Stats = struct {
    elapsed_ns: u64,
    throughput_ops_per_sec: u64,
    p50_ns: u64,
    p99_ns: u64,
    peak_rss_bytes: u64,
    setup_ns: ?u64 = null,
    probe_ns: ?u64 = null,
};

pub fn default_spec(workload: Workload) Spec {
    return switch (workload) {
        .timer_churn => .{ .handles = 256, .iterations = 10_000, .payload_len = 0, .seed = default_seed },
        .async_wake => .{ .handles = 32, .iterations = 5_000, .payload_len = 0, .seed = default_seed },
        .tcp_echo => .{ .handles = 16, .iterations = 2_000, .payload_len = 1024, .seed = default_seed },
        .udp_exchange => .{ .handles = 16, .iterations = 5_000, .payload_len = 512, .seed = default_seed },
        .cancellation => .{ .handles = 64, .iterations = 2_000, .payload_len = 0, .seed = default_seed },
        .close_drain => .{ .handles = 64, .iterations = 1_000, .payload_len = 0, .seed = default_seed },
    };
}

pub fn validate_spec(workload: Workload, spec: Spec) !void {
    if (spec.handles == 0) return error.InvalidArgument;
    switch (workload) {
        .timer_churn, .async_wake, .cancellation, .close_drain => {
            if (spec.handles > max_handles) return error.InvalidArgument;
        },
        .tcp_echo, .udp_exchange => {
            if (spec.handles > max_pairs) return error.InvalidArgument;
            if (spec.payload_len == 0 or spec.payload_len > max_payload) {
                return error.InvalidArgument;
            }
        },
    }
}

fn parse_u64(text: []const u8) !u64 {
    if (text.len == 0) return error.InvalidArgument;
    if (std.mem.startsWith(u8, text, "0x") or std.mem.startsWith(u8, text, "0X")) {
        if (text.len == 2) return error.InvalidArgument;
        return std.fmt.parseInt(u64, text[2..], 16);
    }
    return std.fmt.parseInt(u64, text, 10);
}

fn parse_workload(text: []const u8) !Workload {
    const table = [_]struct { name: []const u8, value: Workload }{
        .{ .name = "timer_churn", .value = .timer_churn },
        .{ .name = "async_wake", .value = .async_wake },
        .{ .name = "tcp_echo", .value = .tcp_echo },
        .{ .name = "udp_exchange", .value = .udp_exchange },
        .{ .name = "cancellation", .value = .cancellation },
        .{ .name = "close_drain", .value = .close_drain },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, text, entry.name)) return entry.value;
    }
    return error.InvalidArgument;
}

pub fn parse_args(args: []const [:0]const u8) !Options {
    var selected: ?Workload = null;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--workload=")) {
            selected = try parse_workload(arg["--workload=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--handles=") or
            std.mem.startsWith(u8, arg, "--iterations=") or
            std.mem.startsWith(u8, arg, "--payload-len=") or
            std.mem.startsWith(u8, arg, "--seed="))
        {
            continue;
        }
        return error.InvalidArgument;
    }
    const workload = selected orelse return error.InvalidArgument;
    var spec = default_spec(workload);
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--handles=")) {
            spec.handles = std.math.cast(u32, try parse_u64(arg["--handles=".len..])) orelse {
                return error.InvalidArgument;
            };
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            spec.iterations = std.math.cast(u32, try parse_u64(arg["--iterations=".len..])) orelse {
                return error.InvalidArgument;
            };
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--payload-len=")) {
            spec.payload_len = std.math.cast(usize, try parse_u64(arg["--payload-len=".len..])) orelse {
                return error.InvalidArgument;
            };
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--seed=")) {
            spec.seed = try parse_u64(arg["--seed=".len..]);
        }
    }
    try validate_spec(workload, spec);
    return .{ .workload = workload, .spec = spec };
}

pub fn now_ns(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

pub fn elapsed_ns(start_ns: u64, end_ns: u64) u64 {
    return if (end_ns >= start_ns) end_ns - start_ns else 0;
}

pub fn percentile_ns(samples: []u64, pct: u8) u64 {
    if (samples.len == 0) return 0;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    if (pct == 0) return samples[0];
    const rank = (@as(usize, pct) * samples.len + 99) / 100;
    const index = @min(rank - 1, samples.len - 1);
    return samples[index];
}

fn read_proc_status_kib(marker: []const u8) u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    const fd_rc = std.os.linux.open("/proc/self/status", .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
    }, 0);
    if (std.posix.errno(fd_rc) != .SUCCESS) return 0;
    const fd: std.os.linux.fd_t = @intCast(fd_rc);
    defer _ = std.os.linux.close(fd);
    var buffer: [4096]u8 = undefined;
    var filled: usize = 0;
    while (filled < buffer.len) {
        const rc = std.os.linux.read(fd, buffer[filled..].ptr, buffer.len - filled);
        if (std.posix.errno(rc) != .SUCCESS) return 0;
        const count: usize = rc;
        if (count == 0) break;
        filled += count;
    }
    const contents = buffer[0..filled];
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

/// Peak process RSS from `/proc/self/status` `VmHWM:` on Linux, with
/// `getrusage(RUSAGE_SELF).ru_maxrss` only as a fallback. Reading `VmHWM`
/// matches `bench/harness.zig` so every harness is apples-to-apples and does
/// not inherit a parent Python runner's `ru_maxrss` across fork+exec.
pub fn peak_rss_bytes() u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    const vmhwm = read_proc_status_kib("VmHWM:");
    if (vmhwm != 0) return vmhwm;
    var usage: std.os.linux.rusage = undefined;
    const rc = std.os.linux.getrusage(std.os.linux.rusage.SELF, &usage);
    if (std.posix.errno(rc) != .SUCCESS) return 0;
    if (usage.maxrss <= 0) return 0;
    return @as(u64, @intCast(usage.maxrss)) *| 1024;
}

pub fn make_stats(start_ns: u64, end_ns: u64, outcome: Outcome, samples: []u64) Stats {
    const elapsed = elapsed_ns(start_ns, end_ns);
    const raw_throughput: u128 = if (elapsed == 0)
        0
    else
        (@as(u128, outcome.completed) * std.time.ns_per_s) / elapsed;
    const throughput: u64 = @intCast(@min(raw_throughput, @as(u128, std.math.maxInt(u64))));
    return .{
        .elapsed_ns = elapsed,
        .throughput_ops_per_sec = throughput,
        .p50_ns = percentile_ns(samples, 50),
        .p99_ns = percentile_ns(samples, 99),
        .peak_rss_bytes = peak_rss_bytes(),
    };
}

pub fn active_count(handles: u32, iterations: u32, limit: usize) usize {
    const wanted: u32 = @min(handles, iterations);
    return @min(@as(usize, wanted), limit);
}

pub fn quota_for(index: usize, active: usize, iterations: u32) u32 {
    const total: u64 = iterations;
    const base: u32 = @intCast(total / active);
    const remainder: u32 = @intCast(total % active);
    return base + (if (index < remainder) @as(u32, 1) else 0);
}

pub fn expected_bytes(workload: Workload, spec: Spec) u64 {
    return switch (workload) {
        .tcp_echo, .udp_exchange => 2 * @as(u64, spec.iterations) * @as(u64, spec.payload_len),
        .timer_churn, .async_wake, .cancellation, .close_drain => 0,
    };
}

pub fn validate_outcome(workload: Workload, spec: Spec, outcome: Outcome) error{InvalidOutcome}!void {
    if (outcome.failures != 0) return error.InvalidOutcome;
    if (outcome.completed != @as(u64, spec.iterations)) return error.InvalidOutcome;
    if (outcome.bytes != expected_bytes(workload, spec)) return error.InvalidOutcome;
}

pub fn report_invalid_outcome(
    io: std.Io,
    gpa: std.mem.Allocator,
    workload: Workload,
    spec: Spec,
    outcome: Outcome,
) !void {
    const text = try std.fmt.allocPrint(
        gpa,
        "error: invalid outcome for {s}: completed={d} bytes={d} failures={d} " ++
            "expected_completed={d} expected_bytes={d}\n",
        .{
            @tagName(workload),
            outcome.completed,
            outcome.bytes,
            outcome.failures,
            @as(u64, spec.iterations),
            expected_bytes(workload, spec),
        },
    );
    defer gpa.free(text);
    try std.Io.File.stderr().writeStreamingAll(io, text);
}

pub fn deadline_exceeded(start_ns: u64, io: std.Io) bool {
    return elapsed_ns(start_ns, now_ns(io)) >= timeout_ns;
}

/// Best-effort yield for bounded spin loops: a failed yield is harmless
/// because the monotonic deadline still bounds every wait.
pub fn yield_best_effort() void {
    std.Thread.yield() catch {};
}

pub fn fill_payload(dst: []u8, seed: u64) void {
    var state = seed;
    for (dst) |*byte| {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        byte.* = @intCast(0x61 + ((state *% 0x2545_f491_4f6c_dd1d) % 25));
    }
}

pub fn record_sample(samples: []u64, count: *usize, value: u64) void {
    if (count.* >= samples.len) return;
    samples[count.*] = value;
    count.* += 1;
}

pub fn optimize_mode_name() []const u8 {
    return switch (builtin.mode) {
        .debug => "Debug",
        .safe => "ReleaseSafe",
        .fast => "ReleaseFast",
        .small => "ReleaseSmall",
    };
}

fn append_string(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: []const u8) !void {
    try out.append(gpa, '"');
    for (value) |byte| {
        switch (byte) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => try out.append(gpa, byte),
        }
    }
    try out.append(gpa, '"');
}

fn append_fmt(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const text = try std.fmt.allocPrint(gpa, fmt, args);
    defer gpa.free(text);
    try out.appendSlice(gpa, text);
}

pub fn print_result(
    io: std.Io,
    gpa: std.mem.Allocator,
    library: []const u8,
    backend: []const u8,
    revision: []const u8,
    options: Options,
    outcome: Outcome,
    stats: Stats,
    skipped: bool,
    reason: []const u8,
) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "{\"library\":");
    try append_string(&out, gpa, library);
    try out.appendSlice(gpa, ",\"backend\":");
    try append_string(&out, gpa, backend);
    try out.appendSlice(gpa, ",\"revision\":");
    try append_string(&out, gpa, revision);
    try out.appendSlice(gpa, ",\"optimize_mode\":");
    try append_string(&out, gpa, optimize_mode_name());
    try out.appendSlice(gpa, ",\"workload\":");
    try append_string(&out, gpa, @tagName(options.workload));
    try append_fmt(
        &out,
        gpa,
        ",\"spec\":{{\"handles\":{d},\"iterations\":{d},\"payload_len\":{d},\"seed\":{d}}}," ++
            "\"outcome\":{{\"completed\":{d},\"bytes\":{d},\"failures\":{d}}}," ++
            "\"stats\":{{\"elapsed_ns\":{d},\"throughput_ops_per_sec\":{d},\"p50_ns\":{d}," ++
            "\"p99_ns\":{d},\"peak_rss_bytes\":{d}",
        .{
            options.spec.handles,
            options.spec.iterations,
            options.spec.payload_len,
            options.spec.seed,
            outcome.completed,
            outcome.bytes,
            outcome.failures,
            stats.elapsed_ns,
            stats.throughput_ops_per_sec,
            stats.p50_ns,
            stats.p99_ns,
            stats.peak_rss_bytes,
        },
    );
    if (stats.setup_ns) |value| {
        try append_fmt(&out, gpa, ",\"setup_ns\":{d}", .{value});
    }
    if (stats.probe_ns) |value| {
        try append_fmt(&out, gpa, ",\"probe_ns\":{d}", .{value});
    }
    try out.appendSlice(gpa, "},\"skipped\":");
    try out.appendSlice(gpa, if (skipped) "true" else "false");
    try out.appendSlice(gpa, ",\"reason\":");
    try append_string(&out, gpa, reason);
    try out.appendSlice(gpa, "}\n");
    try std.Io.File.stdout().writeStreamingAll(io, out.items);
}

pub fn local_ipv4_port(fd: i32) !u16 {
    var addr: std.os.linux.sockaddr.in = undefined;
    var len: std.os.linux.socklen_t = @sizeOf(std.os.linux.sockaddr.in);
    const rc = std.os.linux.getsockname(fd, @ptrCast(&addr), &len);
    if (std.posix.errno(rc) != .SUCCESS) return error.Unexpected;
    return std.mem.bigToNative(u16, addr.port);
}
