//! In-tree zero-dependency benchmark entrypoint (ReleaseSafe by default,
//! ReleaseFast with -Dbench-optimize=fast).

const std = @import("std");
const tempus = @import("tempus");
const workloads = @import("perf_workloads");
const harness = @import("harness.zig");
const simd_bench = @import("simd_bench.zig");
const parity = @import("parity.zig");

const Section = enum {
    all,
    simd,
    backends,
    parity,
};

const Options = struct {
    section: Section = .all,
    filter: ?workloads.Workload = null,
    backend: parity.BackendChoice = .auto,
};

fn parse_section(value: []const u8) !Section {
    if (std.mem.eql(u8, value, "all")) return .all;
    if (std.mem.eql(u8, value, "simd")) return .simd;
    if (std.mem.eql(u8, value, "backends")) return .backends;
    if (std.mem.eql(u8, value, "parity")) return .parity;
    return error.InvalidArgument;
}

fn parse_workload(value: []const u8) !?workloads.Workload {
    if (std.mem.eql(u8, value, "all")) return null;
    const table = [_]struct { name: []const u8, value: workloads.Workload }{
        .{ .name = "timer_churn", .value = .timer_churn },
        .{ .name = "async_wake", .value = .async_wake },
        .{ .name = "tcp_echo", .value = .tcp_echo },
        .{ .name = "udp_exchange", .value = .udp_exchange },
        .{ .name = "cancellation", .value = .cancellation },
        .{ .name = "close_drain", .value = .close_drain },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, value, entry.name)) return entry.value;
    }
    return error.InvalidArgument;
}

fn parse_backend(value: []const u8) !parity.BackendChoice {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "force_epoll")) return .force_epoll;
    if (std.mem.eql(u8, value, "force_io_uring")) return .force_io_uring;
    return error.InvalidArgument;
}

fn isolated_rss_run(options: Options) bool {
    const section_isolated = options.section == .backends or options.section == .parity;
    return section_isolated and options.filter != null and options.backend != .auto;
}

fn parse_args(args: []const [:0]const u8) !Options {
    var options: Options = .{};
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--section=")) {
            options.section = try parse_section(arg["--section=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--workload=")) {
            options.filter = try parse_workload(arg["--workload=".len..]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--backend=")) {
            options.backend = try parse_backend(arg["--backend=".len..]);
            continue;
        }
        return error.InvalidArgument;
    }
    return options;
}

fn append_meta(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    const meta = harness.host_meta();
    try out.appendSlice(gpa, "{\"os\":");
    try harness.append_json_string(out, gpa, meta.os);
    try out.appendSlice(gpa, ",\"arch\":");
    try harness.append_json_string(out, gpa, meta.arch);
    try out.appendSlice(gpa, ",\"zig_version\":");
    try harness.append_json_string(out, gpa, meta.zig_version);
    try out.appendSlice(gpa, ",\"optimize_mode\":");
    try harness.append_json_string(out, gpa, meta.optimize_mode);
    try out.appendSlice(gpa, ",\"active_isa\":");
    try harness.append_json_string(out, gpa, meta.active_isa);
    try harness.append_fmt(
        out,
        gpa,
        ",\"active_width\":{d},\"default_seed\":{d}," ++
            "\"workloads\":[",
        .{ meta.active_width, workloads.default_seed },
    );
    for (workloads.all, 0..) |workload, index| {
        if (index != 0) try out.appendSlice(gpa, ",");
        try harness.append_json_string(out, gpa, @tagName(workload));
    }
    try out.appendSlice(gpa, "]}");
}

fn append_layout_proofs(out: *std.ArrayList(u8), gpa: std.mem.Allocator) !void {
    try harness.append_fmt(
        out,
        gpa,
        "{{\"cache_line\":{d},\"proofs\":[",
        .{tempus.layout.cache_line},
    );
    for (tempus.layout.proofs, 0..) |proof, index| {
        if (index != 0) try out.appendSlice(gpa, ",");
        try out.appendSlice(gpa, "{\"name\":");
        try harness.append_json_string(out, gpa, proof.name);
        try harness.append_fmt(
            out,
            gpa,
            ",\"size\":{d},\"alignment\":{d}}}",
            .{ proof.size, proof.alignment },
        );
    }
    try out.appendSlice(gpa, "],\"offsets\":[");
    for (tempus.layout.offsets, 0..) |offset, index| {
        if (index != 0) try out.appendSlice(gpa, ",");
        try out.appendSlice(gpa, "{\"type_name\":");
        try harness.append_json_string(out, gpa, offset.type_name);
        try out.appendSlice(gpa, ",\"field\":");
        try harness.append_json_string(out, gpa, offset.field);
        try harness.append_fmt(out, gpa, ",\"offset\":{d}}}", .{offset.offset});
    }
    try out.appendSlice(gpa, "]}");
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = try parse_args(args[1..]);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);

    try output.appendSlice(gpa, "{\"meta\":");
    try append_meta(&output, gpa);
    try output.appendSlice(gpa, ",\"layout_proofs\":");
    try append_layout_proofs(&output, gpa);

    switch (options.section) {
        .all => {
            try output.appendSlice(gpa, ",\"simd\":");
            try simd_bench.append_section(io, gpa, &output);
            try output.appendSlice(gpa, ",\"backends\":");
            const isolated = isolated_rss_run(options);
            try parity.append_backends_section(
                io,
                gpa,
                &output,
                options.filter,
                options.backend,
                isolated,
            );
            try output.appendSlice(gpa, ",\"parity\":");
            try parity.append_parity_section(
                io,
                gpa,
                &output,
                options.filter,
                options.backend,
                isolated,
            );
        },
        .simd => {
            try output.appendSlice(gpa, ",\"simd\":");
            try simd_bench.append_section(io, gpa, &output);
        },
        .backends => {
            try output.appendSlice(gpa, ",\"backends\":");
            try parity.append_backends_section(
                io,
                gpa,
                &output,
                options.filter,
                options.backend,
                isolated_rss_run(options),
            );
        },
        .parity => {
            try output.appendSlice(gpa, ",\"parity\":");
            try parity.append_parity_section(
                io,
                gpa,
                &output,
                options.filter,
                options.backend,
                isolated_rss_run(options),
            );
        },
    }
    try output.appendSlice(gpa, "}\n");
    try std.Io.File.stdout().writeStreamingAll(io, output.items);
}
