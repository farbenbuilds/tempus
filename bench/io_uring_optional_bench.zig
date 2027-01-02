//! Dedicated Linux io_uring optional benchmark: capability-gated multishot recv
//! and registered-buffer fixed I/O against the scalar/default backend path.
//!
//! Build through `zig build bench-optional-install -Dbench-optimize=fast` or
//! externally:
//! zig build-exe --dep tempus -O fast -Mroot=bench/io_uring_optional_bench.zig
//!     -Mtempus=src/root.zig -lc -femit-bin=zig-out/bin/tempus-io-uring-optional-bench

const std = @import("std");
const tempus = @import("tempus");
const harness = @import("harness.zig");
const support = @import("io_uring_optional_support.zig");

const platform = tempus.platform;
const contract = platform.contract;
const posix = platform.posix;
const io_uring = if (platform.is_linux) platform.io_uring else struct {};
const optional = if (platform.is_linux) platform.io_uring_optional else struct {};

const Scenario = support.Scenario;
const Variant = support.Variant;
const WaitMode = support.WaitMode;
const payload_len = support.payload_len;

const WaitSelection = enum {
    spin,
    block,
    all,
};

const Options = struct {
    scenario: ?Scenario = null,
    variant: ?Variant = null,
    wait: WaitSelection = .spin,
    iterations: usize = support.default_iterations,
};

fn parse_scenario(value: []const u8) !?Scenario {
    if (std.mem.eql(u8, value, "all")) return null;
    if (std.mem.eql(u8, value, "multishot_recv")) return .multishot_recv;
    if (std.mem.eql(u8, value, "registered_buffers")) return .registered_buffers;
    return error.InvalidArgument;
}

fn parse_variant(value: []const u8) !?Variant {
    if (std.mem.eql(u8, value, "all")) return null;
    if (std.mem.eql(u8, value, "scalar")) return .scalar;
    if (std.mem.eql(u8, value, "multishot")) return .multishot;
    if (std.mem.eql(u8, value, "default")) return .default;
    if (std.mem.eql(u8, value, "fixed")) return .fixed;
    return error.InvalidArgument;
}

fn parse_wait(value: []const u8) !WaitSelection {
    if (std.mem.eql(u8, value, "spin")) return .spin;
    if (std.mem.eql(u8, value, "block")) return .block;
    if (std.mem.eql(u8, value, "all")) return .all;
    return error.InvalidArgument;
}

fn parse_args(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--scenario=")) {
            options.scenario = try parse_scenario(arg["--scenario=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--variant=")) {
            options.variant = try parse_variant(arg["--variant=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--wait=")) {
            options.wait = try parse_wait(arg["--wait=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            const value = try std.fmt.parseInt(usize, arg["--iterations=".len..], 10);
            if (value == 0) return error.InvalidArgument;
            options.iterations = value;
            continue;
        }
        return error.InvalidArgument;
    }
    return options;
}

fn append_measurement(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    scenario: Scenario,
    variant: Variant,
    wait_mode: WaitMode,
    iterations: usize,
    samples: []u64,
    cpu_samples: []u64,
    start_ns: u64,
    cpu_start_ns: u64,
    io: std.Io,
    backend: *const io_uring.IoUringBackend,
    counters_before: anytype,
    capabilities: contract.RingCapabilities,
    first: *bool,
) !void {
    const elapsed_ns = harness.elapsed_ns(start_ns, harness.now_ns(io));
    const cpu_ns = harness.elapsed_ns(cpu_start_ns, harness.cpu_time_ns(io));
    const counters_after = backend.metrics();
    const stats = harness.make_stats(
        iterations,
        elapsed_ns,
        samples[0..iterations],
        cpu_ns,
        0,
        harness.process_peak_rss_bytes(io),
        harness.current_rss_bytes(io),
    );
    const cpu_p50_ns = harness.percentile_ns(cpu_samples[0..iterations], 50);
    const cpu_p99_ns = harness.percentile_ns(cpu_samples[0..iterations], 99);
    try support.append_record(
        out,
        gpa,
        scenario,
        variant,
        wait_mode,
        iterations,
        stats,
        cpu_p50_ns,
        cpu_p99_ns,
        counters_after.delta(counters_before),
        capabilities,
        first,
    );
}

fn run_multishot_scalar(
    gpa: std.mem.Allocator,
    io: std.Io,
    iterations: usize,
    samples: []u64,
    cpu_samples: []u64,
    wait_mode: WaitMode,
    out: *std.ArrayList(u8),
    first: *bool,
) !void {
    if (!support.default_optional_disabled()) return error.OptionalEnabledByDefault;
    const backend_value = try support.open_backend(gpa, .{});
    if (backend_value == null) {
        try support.append_skipped(
            out,
            gpa,
            .multishot_recv,
            .scalar,
            wait_mode,
            "io_uring_unavailable",
            first,
        );
        return;
    }
    var backend = backend_value.?;
    defer backend.deinit();
    const capabilities = backend.capabilities();
    const pair = try support.connected_tcp_pair(&backend, 0x100, wait_mode);
    defer pair.deinit();
    var payload: [payload_len]u8 = undefined;
    var received: [payload_len]u8 = @splat(0);
    support.fill_payload(payload[0..], 0x9e37_79b9_7f4a_7c15);
    const counters_before = backend.metrics();
    const start_ns = harness.now_ns(io);
    const cpu_start_ns = harness.cpu_time_ns(io);
    for (0..iterations) |index| {
        const sample_start = harness.now_ns(io);
        const cpu_sample_start = harness.cpu_time_ns(io);
        try support.send_payload(pair.client, payload[0..]);
        _ = try backend.submit_recv(pair.server, received[0..], 0, 0x101);
        const event = try support.wait_event(&backend, 0x101, wait_mode);
        if (event.result_code != @as(i32, @intCast(payload_len))) return error.ShortReceive;
        try support.verify_payload(payload[0..], received[0..]);
        samples[index] = harness.elapsed_ns(sample_start, harness.now_ns(io));
        cpu_samples[index] = harness.elapsed_ns(cpu_sample_start, harness.cpu_time_ns(io));
    }
    try append_measurement(
        out,
        gpa,
        .multishot_recv,
        .scalar,
        wait_mode,
        iterations,
        samples,
        cpu_samples,
        start_ns,
        cpu_start_ns,
        io,
        &backend,
        counters_before,
        capabilities,
        first,
    );
}

fn run_multishot_recv(
    gpa: std.mem.Allocator,
    io: std.Io,
    iterations: usize,
    samples: []u64,
    cpu_samples: []u64,
    wait_mode: WaitMode,
    out: *std.ArrayList(u8),
    first: *bool,
) !void {
    const backend_value = try support.open_backend(gpa, .{
        .enable_multishot = true,
        .max_provided_buffers = 8,
    });
    if (backend_value == null) {
        try support.append_skipped(
            out,
            gpa,
            .multishot_recv,
            .multishot,
            wait_mode,
            "io_uring_unavailable",
            first,
        );
        return;
    }
    var backend = backend_value.?;
    defer backend.deinit();
    const capabilities = backend.capabilities();
    if (!capabilities.multishot_recv) {
        try support.append_skipped(
            out,
            gpa,
            .multishot_recv,
            .multishot,
            wait_mode,
            "multishot_recv_unsupported",
            first,
        );
        return;
    }
    const pair = try support.connected_tcp_pair(&backend, 0x200, wait_mode);
    defer pair.deinit();
    var buffer_ring = optional.ProvidedBufferRing.init(&backend, gpa, payload_len, 4, 0) catch |err| {
        if (err == error.NotSupported) {
            try support.append_skipped(
                out,
                gpa,
                .multishot_recv,
                .multishot,
                wait_mode,
                "multishot_recv_unsupported",
                first,
            );
            return;
        }
        return err;
    };
    defer buffer_ring.deinit(&backend);
    const recv_id = optional.submit_recv_multishot(&backend, &buffer_ring, pair.server, 0, 0x201) catch |err| {
        if (err == error.NotSupported) return;
        return err;
    };
    var payload: [payload_len]u8 = undefined;
    support.fill_payload(payload[0..], 0x9e37_79b9_7f4a_7c15);
    const counters_before = backend.metrics();
    const start_ns = harness.now_ns(io);
    const cpu_start_ns = harness.cpu_time_ns(io);
    for (0..iterations) |index| {
        const sample_start = harness.now_ns(io);
        const cpu_sample_start = harness.cpu_time_ns(io);
        try support.send_payload(pair.client, payload[0..]);
        const event = try support.wait_event(&backend, 0x201, wait_mode);
        if (event.result_code != @as(i32, @intCast(payload_len))) return error.ShortReceive;
        if (!event.get_flags().buffer_selected or !event.get_flags().more) {
            return error.ExpectedMultishotEvent;
        }
        const buffer_id: u16 = @intCast(event.reserved);
        const slice = try optional.buffer_slice(&buffer_ring, buffer_id, payload_len);
        try support.verify_payload(payload[0..], slice);
        try buffer_ring.release_buffer(&backend, buffer_id);
        samples[index] = harness.elapsed_ns(sample_start, harness.now_ns(io));
        cpu_samples[index] = harness.elapsed_ns(cpu_sample_start, harness.cpu_time_ns(io));
    }
    try append_measurement(
        out,
        gpa,
        .multishot_recv,
        .multishot,
        wait_mode,
        iterations,
        samples,
        cpu_samples,
        start_ns,
        cpu_start_ns,
        io,
        &backend,
        counters_before,
        capabilities,
        first,
    );
    try backend.cancel_multishot(recv_id);
    const terminal = try support.wait_event(&backend, 0x201, wait_mode);
    if (!terminal.get_flags().canceled) return error.ExpectedCanceledTerminal;
}

fn run_registered_variant(
    gpa: std.mem.Allocator,
    io: std.Io,
    iterations: usize,
    samples: []u64,
    cpu_samples: []u64,
    wait_mode: WaitMode,
    out: *std.ArrayList(u8),
    first: *bool,
    fixed: bool,
) !void {
    if (!fixed and !support.default_optional_disabled()) return error.OptionalEnabledByDefault;
    const backend_value = try support.open_backend(gpa, if (fixed)
        .{ .enable_registered_buffers = true }
    else
        .{});
    if (backend_value == null) {
        try support.append_skipped(
            out,
            gpa,
            .registered_buffers,
            if (fixed) .fixed else .default,
            wait_mode,
            "io_uring_unavailable",
            first,
        );
        return;
    }
    var backend = backend_value.?;
    defer backend.deinit();
    const capabilities = backend.capabilities();
    if (fixed and !capabilities.registered_buffers) {
        try support.append_skipped(
            out,
            gpa,
            .registered_buffers,
            .fixed,
            wait_mode,
            "registered_buffers_unsupported",
            first,
        );
        return;
    }
    const pair = try posix.Runtime.pipe_nonblocking();
    defer {
        support.close_fd(pair[0]);
        support.close_fd(pair[1]);
    }
    var source: [payload_len]u8 = undefined;
    var destination: [payload_len]u8 = @splat(0);
    support.fill_payload(source[0..], 0x9e37_79b9_7f4a_7c15);
    if (fixed) {
        const iovecs = [_]std.posix.iovec{
            .{ .base = &source, .len = source.len },
            .{ .base = &destination, .len = destination.len },
        };
        try optional.register_buffers(&backend, &iovecs);
    }
    const counters_before = backend.metrics();
    const start_ns = harness.now_ns(io);
    const cpu_start_ns = harness.cpu_time_ns(io);
    for (0..iterations) |index| {
        const sample_start = harness.now_ns(io);
        const cpu_sample_start = harness.cpu_time_ns(io);
        if (fixed) {
            _ = try optional.submit_write_fixed(&backend, pair[1], source[0..], 0, 0, 0x301);
        } else {
            _ = try backend.submit_write(pair[1], source[0..], 0, 0x301);
        }
        const wrote = try support.wait_event(&backend, 0x301, wait_mode);
        if (wrote.result_code != @as(i32, @intCast(payload_len))) return error.ShortWrite;
        if (fixed) {
            _ = try optional.submit_read_fixed(&backend, pair[0], destination[0..], 0, 1, 0x302);
        } else {
            _ = try backend.submit_read(pair[0], destination[0..], 0, 0x302);
        }
        const read = try support.wait_event(&backend, 0x302, wait_mode);
        if (read.result_code != @as(i32, @intCast(payload_len))) return error.ShortRead;
        try support.verify_payload(source[0..], destination[0..]);
        samples[index] = harness.elapsed_ns(sample_start, harness.now_ns(io));
        cpu_samples[index] = harness.elapsed_ns(cpu_sample_start, harness.cpu_time_ns(io));
    }
    try append_measurement(
        out,
        gpa,
        .registered_buffers,
        if (fixed) .fixed else .default,
        wait_mode,
        iterations,
        samples,
        cpu_samples,
        start_ns,
        cpu_start_ns,
        io,
        &backend,
        counters_before,
        capabilities,
        first,
    );
    if (fixed) try optional.unregister_buffers(&backend);
}

pub fn main(init: std.process.Init) !void {
    if (comptime !platform.is_linux) {
        // Best-effort non-Linux placeholder output; no benchmark scenarios apply.
        std.Io.File.stdout().writeStreamingAll(init.io, "{\"records\":[]}\n") catch {};
        return;
    }
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_args(args[1..]);
    const samples = try gpa.alloc(u64, options.iterations);
    defer gpa.free(samples);
    const cpu_samples = try gpa.alloc(u64, options.iterations);
    defer gpa.free(cpu_samples);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    try support.append_meta(&output, gpa);
    var first = true;
    for ([_]WaitMode{ .spin, .block }) |wait_mode| {
        if ((options.wait == .spin and wait_mode != .spin) or
            (options.wait == .block and wait_mode != .block))
        {
            continue;
        }
        if (options.scenario == null or options.scenario == .multishot_recv) {
            if (options.variant == null or options.variant == .scalar) {
                @memset(samples, 0);
                @memset(cpu_samples, 0);
                try run_multishot_scalar(
                    gpa,
                    init.io,
                    options.iterations,
                    samples,
                    cpu_samples,
                    wait_mode,
                    &output,
                    &first,
                );
            }
            if (options.variant == null or options.variant == .multishot) {
                @memset(samples, 0);
                @memset(cpu_samples, 0);
                try run_multishot_recv(
                    gpa,
                    init.io,
                    options.iterations,
                    samples,
                    cpu_samples,
                    wait_mode,
                    &output,
                    &first,
                );
            }
        }
        if (options.scenario == null or options.scenario == .registered_buffers) {
            if (options.variant == null or options.variant == .default) {
                @memset(samples, 0);
                @memset(cpu_samples, 0);
                try run_registered_variant(
                    gpa,
                    init.io,
                    options.iterations,
                    samples,
                    cpu_samples,
                    wait_mode,
                    &output,
                    &first,
                    false,
                );
            }
            if (options.variant == null or options.variant == .fixed) {
                @memset(samples, 0);
                @memset(cpu_samples, 0);
                try run_registered_variant(
                    gpa,
                    init.io,
                    options.iterations,
                    samples,
                    cpu_samples,
                    wait_mode,
                    &output,
                    &first,
                    true,
                );
            }
        }
    }
    try output.appendSlice(gpa, "]}\n");
    try std.Io.File.stdout().writeStreamingAll(init.io, output.items);
}
