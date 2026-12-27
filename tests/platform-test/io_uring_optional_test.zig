const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;

const contract = platform.contract;

const posix = platform.posix;

const io_uring_state = platform.io_uring_state;

const io_uring = if (platform.is_linux) platform.io_uring else struct {};

const optional = if (platform.is_linux) platform.io_uring_optional else struct {};

const ecanceled: i32 = -@as(i32, @intCast(@backingInt(std.posix.E.CANCELED)));

fn require_capability(ok: bool) !void {
    if (!ok) return error.SkipZigTest;
}

fn map_optional(err: anyerror) anyerror {
    if (err == error.NotSupported) return error.SkipZigTest;
    return err;
}

fn close_valid(fds: []const posix.Fd) void {
    for (fds) |fd| {
        if (fd.is_valid()) support.close_fd_quiet(fd);
    }
}

fn open_backend(gpa: std.mem.Allocator, config: io_uring.Config) !io_uring.IoUringBackend {
    return io_uring.IoUringBackend.init_with_config(gpa, config) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
}

fn poll_token(
    backend: *io_uring.IoUringBackend,
    token: u64,
    attempts_max: usize,
) !contract.ReadyEvent {
    var attempts: usize = 0;
    while (attempts < attempts_max) : (attempts += 1) {
        for (try backend.poll(1_000_000)) |event| {
            if (event.token == token) return event;
        }
    }
    return error.ExpectedReadyEvent;
}

fn connected_tcp_pair(backend: *io_uring.IoUringBackend) ![2]posix.Fd {
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 4);
    const bound = try posix.Runtime.getsockname(listener);
    const client = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    errdefer support.close_fd_quiet(client);
    _ = try posix.Runtime.connect_nonblocking(client, &bound);
    const flags = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    _ = try backend.submit_accept(listener, null, null, flags, 0xA00);
    const event = try poll_token(backend, 0xA00, 200);
    if (event.result_code < 0) return error.ExpectedAcceptedSocket;
    return .{ client, .{ .value = event.result_code } };
}

fn disabled_by_default() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{});
    defer backend.deinit();
    const fds = [_]std.posix.fd_t{0};
    try std.testing.expectError(error.NotSupported, optional.register_files(&backend, &fds));
    try std.testing.expectError(error.NotSupported, optional.update_registered_files(&backend, 0, &fds));
    try std.testing.expectError(error.NotSupported, optional.unregister_files(&backend));
    var buffer: [4]u8 = @splat(0);
    const iovecs = [_]std.posix.iovec{.{ .base = &buffer, .len = buffer.len }};
    try std.testing.expectError(error.NotSupported, optional.register_buffers(&backend, &iovecs));
    try std.testing.expectError(error.NotSupported, optional.unregister_buffers(&backend));
    try std.testing.expectError(
        error.NotSupported,
        optional.submit_accept_multishot(&backend, posix.Fd{ .value = 0 }, 0, 0x700),
    );
    try std.testing.expectError(
        error.NotSupported,
        optional.ProvidedBufferRing.init(&backend, gpa, 16, 4, 0),
    );
}

fn registered_files_lifecycle() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{ .enable_registered_files = true });
    defer backend.deinit();
    try require_capability(backend.capabilities().registered_files);
    const p1 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p1[0]);
    defer support.close_fd_quiet(p1[1]);
    const p2 = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(p2[0]);
    defer support.close_fd_quiet(p2[1]);
    try std.testing.expectError(error.InvalidArgument, optional.register_files(&backend, &.{}));
    const table = [_]std.posix.fd_t{ p1[0].raw(), p1[1].raw() };
    optional.register_files(&backend, &table) catch |err| return map_optional(err);
    const update = [_]std.posix.fd_t{p2[0].raw()};
    try optional.update_registered_files(&backend, 1, &update);
    try std.testing.expectError(
        error.InvalidArgument,
        optional.update_registered_files(&backend, 0, &.{}),
    );
    try optional.unregister_files(&backend);
    try std.testing.expectError(error.InvalidArgument, optional.unregister_files(&backend));
}

fn registered_buffers_fixed_io() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{ .enable_registered_buffers = true });
    defer backend.deinit();
    try require_capability(backend.capabilities().registered_buffers);
    try std.testing.expectError(error.InvalidArgument, optional.register_buffers(&backend, &.{}));
    var source: [8]u8 = @splat(0);
    @memcpy(source[0..6], "fixed!");
    var destination: [8]u8 = @splat(0);
    const iovecs = [_]std.posix.iovec{
        .{ .base = &source, .len = source.len },
        .{ .base = &destination, .len = destination.len },
    };
    optional.register_buffers(&backend, &iovecs) catch |err| return map_optional(err);
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[0]);
    defer support.close_fd_quiet(pair[1]);
    const write_id = try optional.submit_write_fixed(&backend, pair[1], source[0..6], 0, 0, 0x801);
    try std.testing.expect(backend.is_buffer_pinned(write_id));
    const write_event = try poll_token(&backend, 0x801, 200);
    try std.testing.expectEqual(@as(i32, 6), write_event.result_code);
    try std.testing.expect(!backend.is_buffer_pinned(write_id));
    const read_id = try optional.submit_read_fixed(&backend, pair[0], destination[0..6], 0, 1, 0x802);
    try std.testing.expect(backend.is_buffer_pinned(read_id));
    const read_event = try poll_token(&backend, 0x802, 200);
    try std.testing.expectEqual(@as(i32, 6), read_event.result_code);
    try std.testing.expectEqualStrings("fixed!", destination[0..6]);
    try std.testing.expect(!backend.is_buffer_pinned(read_id));
    try optional.unregister_buffers(&backend);
    try std.testing.expectError(error.InvalidArgument, optional.unregister_buffers(&backend));
}

fn multishot_accept_connections() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{ .enable_multishot = true });
    defer backend.deinit();
    try require_capability(backend.capabilities().multishot_accept);
    const listener = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    defer support.close_fd_quiet(listener);
    try posix.Runtime.bind_ephemeral_loopback(listener);
    try posix.Runtime.listen(listener, 8);
    const bound = try posix.Runtime.getsockname(listener);
    const flags = std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC;
    const id = optional.submit_accept_multishot(&backend, listener, flags, 0x901) catch |err| {
        return map_optional(err);
    };
    try std.testing.expect(id.is_valid());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    var clients: [2]posix.Fd = .{ .invalid, .invalid };
    var accepted: [2]posix.Fd = .{ .invalid, .invalid };
    defer close_valid(&clients);
    defer close_valid(&accepted);
    var index: usize = 0;
    while (index < 2) : (index += 1) {
        clients[index] = try posix.Runtime.socket_nonblocking(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        _ = try posix.Runtime.connect_nonblocking(clients[index], &bound);
        const event = try poll_token(&backend, 0x901, 200);
        try std.testing.expect(event.result_code >= 0);
        try std.testing.expect(event.get_flags().more);
        try std.testing.expect(!event.get_flags().canceled);
        accepted[index] = .{ .value = event.result_code };
    }
    try backend.cancel_multishot(id);
    const terminal = try poll_token(&backend, 0x901, 200);
    try std.testing.expect(!terminal.get_flags().more);
    try std.testing.expect(terminal.get_flags().canceled);
    try std.testing.expectEqual(ecanceled, terminal.result_code);
    try std.testing.expect(!backend.has_user_work());
}

fn multishot_recv_provided_buffers() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{ .enable_multishot = true, .max_provided_buffers = 4 });
    defer backend.deinit();
    try require_capability(backend.capabilities().multishot_recv);
    const pair = try connected_tcp_pair(&backend);
    defer close_valid(&pair);
    var buf_ring = optional.ProvidedBufferRing.init(&backend, gpa, 32, 4, 0) catch |err| {
        return map_optional(err);
    };
    defer buf_ring.deinit(&backend);
    try std.testing.expectError(error.InvalidArgument, optional.buffer_slice(&buf_ring, 99, 1));
    try std.testing.expectError(error.InvalidArgument, optional.buffer_slice(&buf_ring, 0, 33));
    try std.testing.expectError(error.Busy, buf_ring.release_buffer(&backend, 0));
    const id = optional.submit_recv_multishot(&backend, &buf_ring, pair[1], 0, 0xA01) catch |err| {
        return map_optional(err);
    };
    try std.testing.expect(id.is_valid());
    try std.testing.expectEqual(@as(usize, 0), (try backend.poll(0)).len);
    const chunks = [_][]const u8{ "alpha", "beta" };
    for (chunks) |chunk| {
        _ = try posix.Runtime.send_nonblocking(pair[0], chunk);
        const event = try poll_token(&backend, 0xA01, 200);
        try std.testing.expectEqual(@as(i32, @intCast(chunk.len)), event.result_code);
        try std.testing.expect(event.get_flags().more);
        try std.testing.expect(event.get_flags().buffer_selected);
        try std.testing.expect(!event.get_flags().canceled);
        const buffer_id = event.reserved;
        try std.testing.expect(buffer_id < 4);
        const slice = try optional.buffer_slice(&buf_ring, buffer_id, @intCast(event.result_code));
        try std.testing.expectEqualStrings(chunk, slice);
        try std.testing.expectEqual(
            io_uring_state.ProvidedBufferOwner.consumer,
            backend.state.provided_buffers.owner(0, buffer_id).?,
        );
        try buf_ring.release_buffer(&backend, buffer_id);
        try std.testing.expectEqual(
            io_uring_state.ProvidedBufferOwner.kernel,
            backend.state.provided_buffers.owner(0, buffer_id).?,
        );
        try std.testing.expectError(error.Busy, buf_ring.release_buffer(&backend, buffer_id));
    }
    try backend.cancel_multishot(id);
    const terminal = try poll_token(&backend, 0xA01, 200);
    try std.testing.expect(!terminal.get_flags().more);
    try std.testing.expect(terminal.get_flags().canceled);
    try std.testing.expect(!backend.has_user_work());
}

fn provided_buffer_groups_are_independent() !void {
    const gpa = std.testing.allocator;
    var backend = try open_backend(gpa, .{ .enable_multishot = true, .max_provided_buffers = 8 });
    defer backend.deinit();
    try require_capability(backend.capabilities().multishot_recv);
    var first = optional.ProvidedBufferRing.init(&backend, gpa, 16, 4, 0) catch |err| {
        return map_optional(err);
    };
    defer first.deinit(&backend);
    var second = optional.ProvidedBufferRing.init(&backend, gpa, 16, 4, 1) catch |err| {
        return map_optional(err);
    };
    defer second.deinit(&backend);
    try std.testing.expectError(
        error.Busy,
        optional.ProvidedBufferRing.init(&backend, gpa, 16, 4, 0),
    );
    try std.testing.expectEqual(
        io_uring_state.ProvidedBufferOwner.kernel,
        backend.state.provided_buffers.owner(0, 0).?,
    );
    try std.testing.expectEqual(
        io_uring_state.ProvidedBufferOwner.kernel,
        backend.state.provided_buffers.owner(1, 0).?,
    );
    try std.testing.expectError(error.Busy, first.release_buffer(&backend, 0));
}

test "Platform io_uring optional: disabled by default returns NotSupported" {
    if (comptime platform.is_linux) {
        try disabled_by_default();
    }
}

test "Platform io_uring optional: registered files register, update, unregister" {
    if (comptime platform.is_linux) {
        try registered_files_lifecycle();
    }
}

test "Platform io_uring optional: registered buffers with fixed read and write" {
    if (comptime platform.is_linux) {
        try registered_buffers_fixed_io();
    }
}

test "Platform io_uring optional: multishot accept delivers multiple connections and cancel terminal" {
    if (comptime platform.is_linux) {
        try multishot_accept_connections();
    }
}

test "Platform io_uring optional: multishot recv with provided buffer ring lifecycle" {
    if (comptime platform.is_linux) {
        try multishot_recv_provided_buffers();
    }
}

test "Platform io_uring optional: provided buffer groups stay independent" {
    if (comptime platform.is_linux) {
        try provided_buffer_groups_are_independent();
    }
}

fn oversized_file_table_rejects_before_walk() !void {
    if (comptime @sizeOf(usize) <= 4) return error.SkipZigTest;
    var backend: io_uring.IoUringBackend = undefined;
    backend.config = .{ .enable_registered_files = true };
    backend.caps = .{ .registered_files = true };
    const tiny = [_]std.posix.fd_t{0};
    const too_large: usize = @as(usize, std.math.maxInt(u32)) + 1;
    const fds: []const std.posix.fd_t = @as([*]const std.posix.fd_t, &tiny)[0..too_large];
    try std.testing.expectError(
        error.InvalidArgument,
        optional.register_files(&backend, fds),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        optional.update_registered_files(&backend, 0, fds),
    );
}

test "Platform io_uring optional: registered files reject oversized count before walk" {
    if (comptime platform.is_linux) {
        try oversized_file_table_rejects_before_walk();
    }
}

fn registered_buffer_count_boundaries() !void {
    try std.testing.expectEqual(@as(u32, 1), try optional.checked_buffer_count(1));
    try std.testing.expectEqual(
        @as(u32, std.math.maxInt(u32)),
        try optional.checked_buffer_count(std.math.maxInt(u32)),
    );
    try std.testing.expectError(error.InvalidArgument, optional.checked_buffer_count(0));
    if (comptime @sizeOf(usize) > @sizeOf(u32)) {
        const too_many: usize = @as(usize, std.math.maxInt(u32)) + 1;
        try std.testing.expectError(error.InvalidArgument, optional.checked_buffer_count(too_many));
    }
}

test "Platform io_uring optional: registered buffer count rejects zero and overflow" {
    if (comptime platform.is_linux) {
        try registered_buffer_count_boundaries();
    }
}
