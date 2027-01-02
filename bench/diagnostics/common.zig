const std = @import("std");
const tempus = @import("tempus");

pub const BackendChoice = enum {
    epoll,
    io_uring,
};

pub const loop_config: tempus.LoopConfig = .{
    .handle_capacity_max = 512,
    .timer_capacity_max = 512,
    .completion_capacity_max = 512,
    .op_capacity_max = 512,
    .stream_op_capacity_max = 512,
    .timer_batch_max = 64,
    .idle_batch_max = 32,
    .prepare_batch_max = 32,
    .poll_event_batch_max = 128,
    .completion_batch_max = 64,
    .check_batch_max = 32,
    .async_batch_max = 64,
    .close_batch_max = 128,
};

pub fn parse_backend(value: []const u8) error{InvalidArgument}!BackendChoice {
    if (std.mem.eql(u8, value, "epoll")) return .epoll;
    if (std.mem.eql(u8, value, "io_uring")) return .io_uring;
    return error.InvalidArgument;
}

pub fn preference(choice: BackendChoice) tempus.LinuxBackendPreference {
    return switch (choice) {
        .epoll => .force_epoll,
        .io_uring => .force_io_uring,
    };
}

pub fn parse_u32(value: []const u8) error{InvalidArgument}!u32 {
    return std.fmt.parseInt(u32, value, 10) catch error.InvalidArgument;
}

pub fn parse_usize(value: []const u8) error{InvalidArgument}!usize {
    return std.fmt.parseInt(usize, value, 10) catch error.InvalidArgument;
}

pub fn parse_u64(value: []const u8) error{InvalidArgument}!u64 {
    return std.fmt.parseInt(u64, value, 10) catch error.InvalidArgument;
}

pub fn now_ns(io: std.Io) u64 {
    const timestamp = std.Io.Clock.awake.now(io);
    if (timestamp.nanoseconds <= 0) return 0;
    return @intCast(timestamp.nanoseconds);
}

pub fn elapsed_ns(start_ns: u64, end_ns: u64) u64 {
    return if (end_ns >= start_ns) end_ns - start_ns else 0;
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

pub fn write_stdout(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

pub fn sort_u64(values: []u64) void {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
}

pub fn percentile(samples: []u64, pct: u8) u64 {
    std.debug.assert(pct <= 100);
    if (samples.len == 0) return 0;
    sort_u64(samples);
    if (pct == 0) return samples[0];
    const rank = (@as(usize, pct) * samples.len + 99) / 100;
    return samples[@min(rank - 1, samples.len - 1)];
}
