//! ReleaseSafe scalar-vs-active SIMD kernel benchmarks with fixed inputs.

const std = @import("std");
const tempus = @import("tempus");
const harness = @import("harness.zig");

const stream = tempus.stream_simd;
const udp = tempus.udp_simd;
const Endpoint = tempus.platform.contract.Endpoint;
const seed: u64 = 0x9e37_79b9_7f4a_7c15;

const stream_sizes = [_]usize{ 64, 1024, 16384 };
const udp_match_sizes = [_]usize{ 16, 128 };
const trial_count: usize = 5;
const warmup_divisor: usize = 8;
const regression_tolerance: f64 = 1.03;

const Variant = enum { scalar, active };

const StreamKernel = enum {
    find_byte,
    find_delimiter,
    find_crlf,
    validate_byte_range,
    validate_header,
    checksum32,
    validate_checksum,
    copy,
    gather,
    scatter,
};

const UdpKernel = enum {
    endpoint_equal,
    endpoint_match,
    endpoint_match_batch,
    address16_equal,
    dns_address_equal,
};

const stream_kernel_names = [_]struct { name: []const u8, kernel: StreamKernel }{
    .{ .name = "find_byte", .kernel = .find_byte },
    .{ .name = "find_delimiter", .kernel = .find_delimiter },
    .{ .name = "find_crlf", .kernel = .find_crlf },
    .{ .name = "validate_byte_range", .kernel = .validate_byte_range },
    .{ .name = "validate_header", .kernel = .validate_header },
    .{ .name = "checksum32", .kernel = .checksum32 },
    .{ .name = "validate_checksum", .kernel = .validate_checksum },
    .{ .name = "copy", .kernel = .copy },
    .{ .name = "gather", .kernel = .gather },
    .{ .name = "scatter", .kernel = .scatter },
};

const Record = struct {
    kernel: []const u8,
    size: usize,
    iterations: usize,
    scalar_ns_per_op: f64,
    vector_ns_per_op: f64,
    speedup: f64,
    regressed: bool,
};

const StreamMeasureParams = struct {
    input: []const u8,
    dst: []u8,
    read_parts: []const []const u8,
    write_parts: []const []u8,
    expected_checksum: u32,
};

const UdpMeasureParams = struct {
    endpoints: []const Endpoint,
    target: Endpoint,
    targets: []const Endpoint,
    out: []u32,
    left: *const [16]u8,
    right: *const [16]u8,
    dns_left: tempus.DnsAddress,
    dns_right: tempus.DnsAddress,
};

fn fill_bytes(dst: []u8, start_seed: u64) void {
    var state = start_seed;
    for (dst) |*byte| {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        byte.* = @intCast(0x61 + ((state *% 0x2545_f491_4f6c_dd1d) % 25));
    }
}

fn stream_iterations(size: usize) usize {
    return switch (size) {
        64 => 100_000,
        1024 => 10_000,
        16384 => 1_000,
        else => 1_000,
    };
}

fn measure_stream(
    comptime kernel: StreamKernel,
    comptime variant: Variant,
    params: *const StreamMeasureParams,
    iterations: usize,
) void {
    const input = params.input;
    const dst = params.dst;
    const read_parts = params.read_parts;
    const write_parts = params.write_parts;
    const expected_checksum = params.expected_checksum;
    const range: stream.ByteRange = .{ .min = 0x20, .max = 0x7e };
    const rules: stream.HeaderRules = .{};
    var sink: u64 = 0;
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        std.mem.doNotOptimizeAway(input.ptr);
        std.mem.doNotOptimizeAway(dst.ptr);
        switch (kernel) {
            .find_byte => {
                const found = if (variant == .scalar)
                    stream.find_byte_scalar(input, '|')
                else
                    stream.find_byte(input, '|');
                sink ^= if (found) |value| @as(u64, value) +% 1 else 0;
            },
            .find_delimiter => {
                const found = if (variant == .scalar)
                    stream.find_delimiter_scalar(input, '|')
                else
                    stream.find_delimiter(input, '|');
                sink ^= if (found) |value| @as(u64, value) +% 1 else 0;
            },
            .find_crlf => {
                const found = if (variant == .scalar)
                    stream.find_crlf_scalar(input)
                else
                    stream.find_crlf(input);
                sink ^= if (found) |value| @as(u64, value) +% 1 else 0;
            },
            .validate_byte_range => {
                const valid = if (variant == .scalar)
                    stream.validate_byte_range_scalar(input, range)
                else
                    stream.validate_byte_range(input, range);
                sink ^= if (valid) 1 else 0;
            },
            .validate_header => {
                const valid = if (variant == .scalar)
                    stream.validate_header_scalar(input, rules)
                else
                    stream.validate_header(input, rules);
                sink ^= if (valid) 1 else 0;
            },
            .checksum32 => {
                const sum = if (variant == .scalar)
                    stream.checksum32_scalar(input)
                else
                    stream.checksum32(input);
                sink ^= sum;
            },
            .validate_checksum => {
                const valid = if (variant == .scalar)
                    stream.validate_checksum_scalar(input, expected_checksum)
                else
                    stream.validate_checksum(input, expected_checksum);
                sink ^= if (valid) 1 else 0;
            },
            .copy => {
                const count = if (variant == .scalar)
                    stream.copy_scalar(dst, input)
                else
                    stream.copy(dst, input);
                sink ^= count;
            },
            .gather => {
                const count = if (variant == .scalar)
                    stream.gather_scalar(dst, read_parts)
                else
                    stream.gather(dst, read_parts);
                sink ^= count;
            },
            .scatter => {
                const count = if (variant == .scalar)
                    stream.scatter_scalar(input, write_parts)
                else
                    stream.scatter(input, write_parts);
                sink ^= count;
            },
        }
        std.mem.doNotOptimizeAway(&sink);
    }
    std.mem.doNotOptimizeAway(sink);
}

fn measure_udp(
    comptime kernel: UdpKernel,
    comptime variant: Variant,
    params: *const UdpMeasureParams,
    iterations: usize,
) void {
    const endpoints = params.endpoints;
    const target = params.target;
    const targets = params.targets;
    const out = params.out;
    const left = params.left;
    const right = params.right;
    const dns_left = params.dns_left;
    const dns_right = params.dns_right;
    var sink: u64 = 0;
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        std.mem.doNotOptimizeAway(endpoints.ptr);
        std.mem.doNotOptimizeAway(targets.ptr);
        std.mem.doNotOptimizeAway(out.ptr);
        switch (kernel) {
            .endpoint_equal => {
                const equal = if (variant == .scalar)
                    udp.endpoint_equal_scalar(endpoints[0], target)
                else
                    udp.endpoint_equal(endpoints[0], target);
                sink ^= if (equal) 1 else 0;
            },
            .endpoint_match => {
                const found = if (variant == .scalar)
                    udp.endpoint_match_scalar(endpoints, target)
                else
                    udp.endpoint_match(endpoints, target);
                sink ^= if (found) |value| @as(u64, value) +% 1 else 0;
            },
            .endpoint_match_batch => {
                const matched = if (variant == .scalar)
                    udp.endpoint_match_batch_scalar(endpoints, targets, out)
                else
                    udp.endpoint_match_batch(endpoints, targets, out);
                sink ^= matched;
            },
            .address16_equal => {
                const equal = if (variant == .scalar)
                    udp.address16_equal_scalar(left, right)
                else
                    udp.address16_equal(left, right);
                sink ^= if (equal) 1 else 0;
            },
            .dns_address_equal => {
                const equal = if (variant == .scalar)
                    udp.dns_address_equal_scalar(dns_left, dns_right)
                else
                    udp.dns_address_equal(dns_left, dns_right);
                sink ^= if (equal) 1 else 0;
            },
        }
        std.mem.doNotOptimizeAway(&sink);
    }
    std.mem.doNotOptimizeAway(sink);
}

fn append_record(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    record: Record,
    first: *bool,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",");
    first.* = false;
    const isa = @tagName(tempus.simd.active_isa);
    const width = tempus.simd.active_width;
    try harness.append_fmt(
        out,
        gpa,
        "{{\"kernel\":\"{s}\",\"size\":{d},\"iterations\":{d}," ++
            "\"scalar_ns_per_op\":{d:.4},\"vector_ns_per_op\":{d:.4}," ++
            "\"speedup\":{d:.4},\"active_isa\":\"{s}\",\"active_width\":{d},\"regressed\":{s}}}",
        .{
            record.kernel,
            record.size,
            record.iterations,
            record.scalar_ns_per_op,
            record.vector_ns_per_op,
            record.speedup,
            isa,
            width,
            if (record.regressed) "true" else "false",
        },
    );
}

fn timed_stream(
    io: std.Io,
    comptime kernel: StreamKernel,
    comptime variant: Variant,
    params: *const StreamMeasureParams,
    iterations: usize,
) u64 {
    const start = harness.now_ns(io);
    measure_stream(kernel, variant, params, iterations);
    return harness.elapsed_ns(start, harness.now_ns(io));
}

fn timed_udp(
    io: std.Io,
    comptime kernel: UdpKernel,
    comptime variant: Variant,
    params: *const UdpMeasureParams,
    iterations: usize,
) u64 {
    const start = harness.now_ns(io);
    measure_udp(kernel, variant, params, iterations);
    return harness.elapsed_ns(start, harness.now_ns(io));
}

fn median_ns_per_op(elapsed: [trial_count]u64, iterations: usize) f64 {
    var sorted = elapsed;
    std.mem.sort(u64, &sorted, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(sorted[trial_count / 2])) /
        @as(f64, @floatFromInt(iterations));
}

fn measured_record(
    kernel: []const u8,
    size: usize,
    iterations: usize,
    scalar_elapsed: [trial_count]u64,
    vector_elapsed: [trial_count]u64,
) Record {
    const scalar_ns = median_ns_per_op(scalar_elapsed, iterations);
    const vector_ns = median_ns_per_op(vector_elapsed, iterations);
    const speedup = if (vector_ns > 0) scalar_ns / vector_ns else 0;
    return .{
        .kernel = kernel,
        .size = size,
        .iterations = iterations,
        .scalar_ns_per_op = scalar_ns,
        .vector_ns_per_op = vector_ns,
        .speedup = speedup,
        .regressed = tempus.simd.vector_enabled and
            vector_ns > scalar_ns * regression_tolerance,
    };
}

pub fn append_section(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    try out.appendSlice(gpa, "[");
    var first = true;

    var input: [16384]u8 align(32) = undefined;
    var dst: [16384]u8 align(32) = undefined;
    for (stream_sizes) |size| {
        fill_bytes(input[0..size], seed);
        @memset(dst[0..size], 0);
        const expected_checksum = stream.checksum32_scalar(input[0..size]);
        const part_len = size / 4;
        var read_parts: [4][]const u8 = undefined;
        var write_parts: [4][]u8 = undefined;
        for (0..4) |part| {
            read_parts[part] = input[part * part_len .. (part + 1) * part_len];
            write_parts[part] = dst[part * part_len .. (part + 1) * part_len];
        }
        const iterations = stream_iterations(size);
        const stream_params: StreamMeasureParams = .{
            .input = input[0..size],
            .dst = dst[0..size],
            .read_parts = &read_parts,
            .write_parts = &write_parts,
            .expected_checksum = expected_checksum,
        };
        const warmup_iterations = @max(iterations / warmup_divisor, 1);
        inline for (stream_kernel_names) |entry| {
            _ = timed_stream(io, entry.kernel, .scalar, &stream_params, warmup_iterations);
            _ = timed_stream(io, entry.kernel, .active, &stream_params, warmup_iterations);
            var scalar_elapsed: [trial_count]u64 = undefined;
            var vector_elapsed: [trial_count]u64 = undefined;
            for (0..trial_count) |trial| {
                if (trial % 2 == 0) {
                    scalar_elapsed[trial] = timed_stream(
                        io,
                        entry.kernel,
                        .scalar,
                        &stream_params,
                        iterations,
                    );
                    vector_elapsed[trial] = timed_stream(
                        io,
                        entry.kernel,
                        .active,
                        &stream_params,
                        iterations,
                    );
                } else {
                    vector_elapsed[trial] = timed_stream(
                        io,
                        entry.kernel,
                        .active,
                        &stream_params,
                        iterations,
                    );
                    scalar_elapsed[trial] = timed_stream(
                        io,
                        entry.kernel,
                        .scalar,
                        &stream_params,
                        iterations,
                    );
                }
            }
            try append_record(
                out,
                gpa,
                measured_record(entry.name, size, iterations, scalar_elapsed, vector_elapsed),
                &first,
            );
        }
    }

    var endpoints: [128]Endpoint = undefined;
    for (&endpoints, 0..) |*endpoint, endpoint_index| {
        endpoint.* = .{
            .port = @intCast(1024 + endpoint_index),
            .addr = 0x7f00_0001,
        };
    }
    var targets: [16]Endpoint = undefined;
    var batch_out: [16]u32 = @splat(0);
    var left: [16]u8 = undefined;
    var right: [16]u8 = undefined;
    fill_bytes(&left, seed);
    right = left;
    const dns_left = tempus.DnsAddress.ipv6(left, 443, 0, 0);
    const dns_right = tempus.DnsAddress.ipv6(right, 443, 0, 0);

    for (udp_match_sizes) |size| {
        for (&targets, 0..) |*slot, target_index| {
            slot.* = endpoints[(target_index * 7 + 3) % size];
        }
        const target = endpoints[size - 1];
        const match_iterations: usize = if (size <= 16) 50_000 else 10_000;
        const batch_iterations: usize = if (size <= 16) 5_000 else 1_000;
        const endpoint_slice = endpoints[0..size];
        try append_udp_measurement(
            io,
            gpa,
            out,
            &first,
            .endpoint_match,
            "endpoint_match",
            size,
            match_iterations,
            endpoint_slice,
            target,
            targets[0..],
            &batch_out,
            &left,
            &right,
            dns_left,
            dns_right,
        );
        try append_udp_measurement(
            io,
            gpa,
            out,
            &first,
            .endpoint_match_batch,
            "endpoint_match_batch",
            size,
            batch_iterations,
            endpoint_slice,
            target,
            targets[0..],
            &batch_out,
            &left,
            &right,
            dns_left,
            dns_right,
        );
    }

    try append_udp_measurement(
        io,
        gpa,
        out,
        &first,
        .endpoint_equal,
        "endpoint_equal",
        8,
        200_000,
        endpoints[0..16],
        endpoints[0],
        targets[0..],
        &batch_out,
        &left,
        &right,
        dns_left,
        dns_right,
    );
    try append_udp_measurement(
        io,
        gpa,
        out,
        &first,
        .address16_equal,
        "address16_equal",
        16,
        200_000,
        endpoints[0..16],
        endpoints[0],
        targets[0..],
        &batch_out,
        &left,
        &right,
        dns_left,
        dns_right,
    );
    try append_udp_measurement(
        io,
        gpa,
        out,
        &first,
        .dns_address_equal,
        "dns_address_equal",
        16,
        100_000,
        endpoints[0..16],
        endpoints[0],
        targets[0..],
        &batch_out,
        &left,
        &right,
        dns_left,
        dns_right,
    );

    try out.appendSlice(gpa, "]");
}

fn append_udp_measurement(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    first: *bool,
    comptime kernel: UdpKernel,
    name: []const u8,
    size: usize,
    iterations: usize,
    endpoints: []const Endpoint,
    target: Endpoint,
    targets: []const Endpoint,
    batch_out: []u32,
    left: *const [16]u8,
    right: *const [16]u8,
    dns_left: tempus.DnsAddress,
    dns_right: tempus.DnsAddress,
) !void {
    const params: UdpMeasureParams = .{
        .endpoints = endpoints,
        .target = target,
        .targets = targets,
        .out = batch_out,
        .left = left,
        .right = right,
        .dns_left = dns_left,
        .dns_right = dns_right,
    };
    const warmup_iterations = @max(iterations / warmup_divisor, 1);
    _ = timed_udp(io, kernel, .scalar, &params, warmup_iterations);
    _ = timed_udp(io, kernel, .active, &params, warmup_iterations);
    var scalar_elapsed: [trial_count]u64 = undefined;
    var vector_elapsed: [trial_count]u64 = undefined;
    for (0..trial_count) |trial| {
        if (trial % 2 == 0) {
            scalar_elapsed[trial] = timed_udp(io, kernel, .scalar, &params, iterations);
            vector_elapsed[trial] = timed_udp(io, kernel, .active, &params, iterations);
        } else {
            vector_elapsed[trial] = timed_udp(io, kernel, .active, &params, iterations);
            scalar_elapsed[trial] = timed_udp(io, kernel, .scalar, &params, iterations);
        }
    }
    try append_record(
        out,
        gpa,
        measured_record(name, size, iterations, scalar_elapsed, vector_elapsed),
        first,
    );
}
