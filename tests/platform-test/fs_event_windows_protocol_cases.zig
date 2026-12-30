//! Native Windows filesystem-event protocol and validation audit cases.
//!
//! Deterministic record parsing, buffer bounds, and path rejection cases live
//! here so the directly aggregated platform test file stays small.

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const is_windows_target = builtin.target.os.tag == .windows;
const windows = if (is_windows_target) platform.windows else struct {};

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

pub fn run_platform_validation() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var aligned: [65]u8 align(4) = undefined;
    try platform.fs_event.validate_buffer_for(windows.IocpBackend, aligned[0..64]);
    try std.testing.expectError(
        error.BufferTooSmall,
        platform.fs_event.validate_buffer_for(windows.IocpBackend, aligned[0..63]),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        platform.fs_event.validate_buffer_for(windows.IocpBackend, aligned[1..65]),
    );
    const base_ptr: [*]u8 = @ptrCast(&aligned);
    const max_i32_len: usize = @intCast(std.math.maxInt(i32));
    try platform.fs_event.validate_buffer_for(windows.IocpBackend, base_ptr[0..max_i32_len]);
    try std.testing.expectError(
        error.InvalidArgument,
        platform.fs_event.validate_buffer_for(windows.IocpBackend, base_ptr[0 .. max_i32_len + 1]),
    );
    try platform.fs_event.validate_options(.{ .recursive = true });

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.txt", .data = "data" });
    const file_path = try temp_path(&tmp, "plain.txt");
    defer gpa.free(file_path);
    const missing_path = try temp_path(&tmp, "missing.txt");
    defer gpa.free(missing_path);
    var buffer: [64]u8 align(4) = undefined;
    var state: platform.fs_event.State = .{};
    const file_result = platform.fs_event.prepare(
        windows.IocpBackend,
        &state,
        file_path,
        .{},
        &buffer,
    );
    switch (file_result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.NotSupported, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedFileRejection,
    }
    try std.testing.expect(!state.bound.is_valid());
    platform.fs_event.discard(windows.IocpBackend, &state);

    const missing_result = platform.fs_event.prepare(
        windows.IocpBackend,
        &state,
        missing_path,
        .{},
        &buffer,
    );
    switch (missing_result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.NotFound, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.windows, failure.os.domain);
            try std.testing.expectEqual(windows.sys.error_file_not_found, failure.os.value);
        },
        .progress => return error.ExpectedMissingPathFailure,
    }
    platform.fs_event.discard(windows.IocpBackend, &state);

    const small_result = platform.fs_event.prepare(
        windows.IocpBackend,
        &state,
        file_path,
        .{},
        aligned[0..63],
    );
    try expect_result_error(small_result, error.BufferTooSmall);
    const misaligned_result = platform.fs_event.prepare(
        windows.IocpBackend,
        &state,
        file_path,
        .{},
        aligned[1..65],
    );
    try expect_result_error(misaligned_result, error.InvalidArgument);
    const huge_result = platform.fs_event.prepare(
        windows.IocpBackend,
        &state,
        file_path,
        .{},
        base_ptr[0 .. max_i32_len + 1],
    );
    try expect_result_error(huge_result, error.InvalidArgument);
}

fn expect_result_error(result: tempus.Result, kind: tempus.Error) !void {
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(kind, failure.kind),
        .progress => return error.ExpectedFailure,
    }
}

fn append_notify_record(
    buf: []u8,
    offset: *usize,
    action: u32,
    name: []const u16,
    is_last: bool,
) void {
    const name_bytes = name.len * 2;
    const total = (12 + name_bytes + 3) & ~@as(usize, 3);
    const start = offset.*;
    std.debug.assert(start + total <= buf.len);
    const next_offset: u32 = if (is_last) 0 else @intCast(total);
    std.mem.writeInt(u32, buf[start..][0..4], next_offset, .little);
    std.mem.writeInt(u32, buf[start + 4 ..][0..4], action, .little);
    std.mem.writeInt(u32, buf[start + 8 ..][0..4], @intCast(name_bytes), .little);
    for (name, 0..) |unit, index| {
        std.mem.writeInt(u16, buf[start + 12 + index * 2 ..][0..2], unit, .little);
    }
    @memset(buf[start + 12 + name_bytes .. start + total], 0);
    offset.* = start + total;
}

fn notify_next(
    backend: *windows.IocpBackend,
    state: *platform.fs_event.State,
    buffer: []u8,
    pending_code: i32,
    name_buffer: []u8,
    event_out: *platform.fs_event.Event,
) platform.fs_event.NextOutcome {
    return platform.fs_event.next_event(
        windows.IocpBackend,
        backend,
        state,
        0xaa,
        pending_code,
        0,
        buffer,
        name_buffer,
        event_out,
    );
}

fn expect_event_failure(event: platform.fs_event.Event, kind: tempus.Error) !void {
    switch (event.result) {
        .failure => |failure| try std.testing.expectEqual(kind, failure.kind),
        .progress => return error.ExpectedFailure,
    }
}

pub fn run_completion_parsing() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var backend = try windows.IocpBackend.init(gpa);
    defer backend.deinit();
    var state: platform.fs_event.State = .{ .path = "root" };
    var notify_buf: [256]u8 align(4) = undefined;
    var len: usize = 0;
    const create_name: [5]u16 = .{ 'a', '.', 't', 'x', 't' };
    const delete_name: [5]u16 = .{ 'b', '.', 't', 'x', 't' };
    const modify_name: [5]u16 = .{ 'c', '.', 't', 'x', 't' };
    const rename_name: [5]u16 = .{ 'd', '.', 't', 'x', 't' };
    append_notify_record(&notify_buf, &len, 1, &create_name, false);
    append_notify_record(&notify_buf, &len, 2, &delete_name, false);
    append_notify_record(&notify_buf, &len, 3, &modify_name, false);
    append_notify_record(&notify_buf, &len, 4, &rename_name, true);

    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, @intCast(len), 0);
    var name_buffer: [64]u8 = undefined;
    var event: platform.fs_event.Event = .{};
    try expect_notify_event(&backend, &state, notify_buf[0..len], @intCast(len), &name_buffer, &event);
    try std.testing.expect(event.flags.create);
    try std.testing.expectEqualStrings("a.txt", event.path);
    try expect_notify_event(&backend, &state, notify_buf[0..len], @intCast(len), &name_buffer, &event);
    try std.testing.expect(event.flags.delete);
    try std.testing.expectEqualStrings("b.txt", event.path);
    try expect_notify_event(&backend, &state, notify_buf[0..len], @intCast(len), &name_buffer, &event);
    try std.testing.expect(event.flags.modify);
    try std.testing.expectEqualStrings("c.txt", event.path);
    try expect_notify_event(&backend, &state, notify_buf[0..len], @intCast(len), &name_buffer, &event);
    try std.testing.expect(event.flags.rename);
    try std.testing.expectEqualStrings("d.txt", event.path);
    const none = notify_next(&backend, &state, notify_buf[0..len], @intCast(len), &name_buffer, &event);
    try std.testing.expect(none == .none);

    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, -1026, 0);
    try expect_notify_event(&backend, &state, notify_buf[0..len], -1026, &name_buffer, &event);
    try std.testing.expect(event.flags.overflow);
    try std.testing.expectEqualStrings("root", event.path);

    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, -5, 0);
    try expect_notify_event(&backend, &state, notify_buf[0..len], -5, &name_buffer, &event);
    try expect_event_failure(event, error.AccessDenied);
    try std.testing.expectEqual(tempus.OsDomain.windows, event.result.failure.os.domain);
    try std.testing.expectEqual(@as(u32, 5), event.result.failure.os.value);

    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, @intCast(len + 1), 0);
    const too_large = notify_next(
        &backend,
        &state,
        notify_buf[0..len],
        @intCast(len + 1),
        &name_buffer,
        &event,
    );
    switch (too_large) {
        .failure => |failure| try std.testing.expectEqual(error.Os, failure.kind),
        else => return error.ExpectedFailure,
    }

    var short_buf: [8]u8 align(4) = @splat(0);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 8, 0);
    try expect_notify_event(&backend, &state, short_buf[0..8], 8, &name_buffer, &event);
    try expect_event_failure(event, error.Os);

    var malformed: [32]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, malformed[0..4], 0, .little);
    std.mem.writeInt(u32, malformed[4..8], 1, .little);
    std.mem.writeInt(u32, malformed[8..12], 100, .little);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 16, 0);
    try expect_notify_event(&backend, &state, malformed[0..16], 16, &name_buffer, &event);
    try expect_event_failure(event, error.Os);

    std.mem.writeInt(u32, malformed[8..12], 0, .little);
    std.mem.writeInt(u32, malformed[0..4], 8, .little);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 16, 0);
    try expect_notify_event(&backend, &state, malformed[0..16], 16, &name_buffer, &event);
    try expect_event_failure(event, error.Os);

    std.mem.writeInt(u32, malformed[0..4], 13, .little);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 16, 0);
    try expect_notify_event(&backend, &state, malformed[0..16], 16, &name_buffer, &event);
    try expect_event_failure(event, error.Os);

    std.mem.writeInt(u32, malformed[0..4], 64, .little);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 16, 0);
    try expect_notify_event(&backend, &state, malformed[0..16], 16, &name_buffer, &event);
    try expect_event_failure(event, error.Os);

    std.mem.writeInt(u32, malformed[0..4], 0, .little);
    std.mem.writeInt(u32, malformed[4..8], 1, .little);
    std.mem.writeInt(u32, malformed[8..12], 3, .little);
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, 16, 0);
    try expect_notify_event(&backend, &state, malformed[0..16], 16, &name_buffer, &event);
    try expect_event_failure(event, error.InvalidArgument);

    var len_again: usize = 0;
    append_notify_record(&notify_buf, &len_again, 1, &create_name, true);
    var tiny_name: [2]u8 = undefined;
    platform.fs_event.begin_delivery(windows.IocpBackend, &backend, &state, 0xaa, @intCast(len_again), 0);
    try expect_notify_event(
        &backend,
        &state,
        notify_buf[0..len_again],
        @intCast(len_again),
        &tiny_name,
        &event,
    );
    try expect_event_failure(event, error.BufferTooSmall);
}

fn expect_notify_event(
    backend: *windows.IocpBackend,
    state: *platform.fs_event.State,
    buffer: []u8,
    pending_code: i32,
    name_buffer: []u8,
    event_out: *platform.fs_event.Event,
) !void {
    const outcome = notify_next(backend, state, buffer, pending_code, name_buffer, event_out);
    switch (outcome) {
        .event => {},
        .none => return error.MissingEvent,
        .failure => |failure| return failure.kind,
    }
}
