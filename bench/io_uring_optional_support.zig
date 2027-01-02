//! Shared helpers for the Linux io_uring optional-feature benchmark.

const std = @import("std");
const tempus = @import("tempus");
const harness = @import("harness.zig");

const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const io_uring = if (platform.is_linux) platform.io_uring else struct {};

pub const default_iterations: usize = 50_000;
pub const payload_len: usize = 64;
pub const measure_attempts_max: usize = 4096;
pub const block_attempts_max: usize = 64;
pub const block_timeout_ns: u64 = 1_000_000;

pub const Scenario = enum {
    multishot_recv,
    registered_buffers,
};

pub const Variant = enum {
    scalar,
    multishot,
    default,
    fixed,
};

pub const WaitMode = enum {
    spin,
    block,
};

pub fn close_fd(fd: posix.Fd) void {
    if (!fd.is_valid()) return;
    // Best-effort teardown; the process exits after the measurement.
    posix.Runtime.close_fd(fd) catch {};
}

pub fn open_backend(
    gpa: std.mem.Allocator,
    config: io_uring.Config,
) !?io_uring.IoUringBackend {
    return io_uring.IoUringBackend.init_with_config(gpa, config) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => null,
        else => return err,
    };
}

pub fn default_optional_disabled() bool {
    const config = io_uring.Config{};
    return !config.enable_multishot and !config.enable_registered_buffers and
        !config.enable_registered_files;
}

pub fn wait_event(
    backend: *io_uring.IoUringBackend,
    token: u64,
    wait_mode: WaitMode,
) !contract.ReadyEvent {
    const attempts_max = if (wait_mode == .spin) measure_attempts_max else block_attempts_max;
    const timeout: ?u64 = if (wait_mode == .spin) 0 else block_timeout_ns;
    var attempts: usize = 0;
    while (attempts < attempts_max) : (attempts += 1) {
        for (try backend.poll(timeout)) |event| {
            if (event.token == token) return event;
        }
    }
    return error.ExpectedReadyEvent;
}

pub fn verify_payload(expected: []const u8, actual: []const u8) !void {
    if (!std.mem.eql(u8, expected, actual)) return error.PayloadMismatch;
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

pub fn send_payload(fd: posix.Fd, payload: []const u8) !void {
    var sent: usize = 0;
    var attempts: usize = 0;
    while (sent < payload.len and attempts < measure_attempts_max) : (attempts += 1) {
        switch (try posix.Runtime.send_nonblocking(fd, payload[sent..])) {
            .progress => |amount| sent += amount,
            // Yield is best-effort backpressure; the bounded attempts loop enforces progress.
            .would_block => std.Thread.yield() catch {},
            .end_of_stream => return error.UnexpectedEndOfStream,
        }
    }
    if (sent != payload.len) return error.SendIncomplete;
}

pub const TcpPair = struct {
    client: posix.Fd,
    server: posix.Fd,

    pub fn deinit(self: TcpPair) void {
        close_fd(self.client);
        close_fd(self.server);
    }
};

pub fn connected_tcp_pair(
    backend: *io_uring.IoUringBackend,
    token: u64,
    wait_mode: WaitMode,
) !TcpPair {
    const listener = try posix.Runtime.socket_nonblocking(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM,
        0,
    );
    defer close_fd(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 4);
    const bound = try posix.Runtime.getsockname(listener);
    const client = try posix.Runtime.socket_nonblocking(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM,
        0,
    );
    errdefer close_fd(client);
    _ = try posix.Runtime.connect_nonblocking(client, &bound);
    const flags = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    _ = try backend.submit_accept(listener, null, null, flags, token);
    const event = try wait_event(backend, token, wait_mode);
    if (event.result_code < 0) return error.AcceptFailed;
    return .{ .client = client, .server = .{ .value = event.result_code } };
}

pub fn append_skipped(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    scenario: Scenario,
    variant: Variant,
    wait_mode: WaitMode,
    reason: []const u8,
    first: *bool,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",");
    first.* = false;
    try out.appendSlice(gpa, "{\"scenario\":");
    try harness.append_json_string(out, gpa, @tagName(scenario));
    try out.appendSlice(gpa, ",\"variant\":");
    try harness.append_json_string(out, gpa, @tagName(variant));
    try out.appendSlice(gpa, ",\"wait\":");
    try harness.append_json_string(out, gpa, @tagName(wait_mode));
    try out.appendSlice(gpa, ",\"skipped\":true,\"reason\":");
    try harness.append_json_string(out, gpa, reason);
    try out.appendSlice(gpa, "}");
}

pub fn append_record(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    scenario: Scenario,
    variant: Variant,
    wait_mode: WaitMode,
    iterations: usize,
    stats: harness.Stats,
    cpu_p50_ns: u64,
    cpu_p99_ns: u64,
    counters: anytype,
    capabilities: contract.RingCapabilities,
    first: *bool,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",");
    first.* = false;
    const cpu_per_op = if (stats.ops == 0) 0 else stats.cpu_ns / stats.ops;
    try out.appendSlice(gpa, "{\"scenario\":");
    try harness.append_json_string(out, gpa, @tagName(scenario));
    try out.appendSlice(gpa, ",\"variant\":");
    try harness.append_json_string(out, gpa, @tagName(variant));
    try out.appendSlice(gpa, ",\"wait\":");
    try harness.append_json_string(out, gpa, @tagName(wait_mode));
    try harness.append_fmt(
        out,
        gpa,
        ",\"iterations\":{d},\"stats\":{{\"ops\":{d},\"elapsed_ns\":{d},\"throughput_ops_per_sec\":{d}," ++
            "\"p50_ns\":{d},\"p99_ns\":{d},\"cpu_ns\":{d},\"cpu_ns_per_op\":{d}," ++
            "\"cpu_p50_ns\":{d},\"cpu_p99_ns\":{d}," ++
            "\"process_peak_rss_bytes\":{d},\"current_rss_bytes\":{d}}}," ++
            "\"backend\":{{\"poll_syscalls\":{d},\"submit_syscalls\":{d}," ++
            "\"reap_syscalls\":{d},\"syscalls\":{d},\"sqes_submitted\":{d}," ++
            "\"ready_events\":{d},\"capabilities\":{{\"multishot_recv\":{}," ++
            "\"registered_buffers\":{}}}}}}}",
        .{
            iterations,
            stats.ops,
            stats.elapsed_ns,
            stats.throughput_ops_per_sec,
            stats.p50_ns,
            stats.p99_ns,
            stats.cpu_ns,
            cpu_per_op,
            cpu_p50_ns,
            cpu_p99_ns,
            stats.process_peak_rss_bytes,
            stats.current_rss_bytes,
            counters.poll_syscalls,
            counters.submit_syscalls,
            counters.reap_syscalls,
            counters.syscalls,
            counters.sqes_submitted,
            counters.ready_events,
            capabilities.multishot_recv,
            capabilities.registered_buffers,
        },
    );
}

pub fn append_meta(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const meta = harness.host_meta();
    try out.appendSlice(gpa, "{\"meta\":{\"os\":");
    try harness.append_json_string(out, gpa, meta.os);
    try out.appendSlice(gpa, ",\"arch\":");
    try harness.append_json_string(out, gpa, meta.arch);
    try out.appendSlice(gpa, ",\"zig_version\":");
    try harness.append_json_string(out, gpa, meta.zig_version);
    try out.appendSlice(gpa, ",\"optimize_mode\":");
    try harness.append_json_string(out, gpa, meta.optimize_mode);
    try out.appendSlice(gpa, "},\"records\":[");
}
