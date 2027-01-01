//! Linux filesystem-event live and synthetic-record audit cases.
//!
//! The cases keep native watcher setup, event ordering probes, and synthetic
//! inotify record bytes out of the directly aggregated test files so new
//! coverage stays under the repository line limits.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const FsEvent = tempus.FsEvent;
const Handle = tempus.Handle;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const LiveProbe = struct {
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    target_calls: usize = 0,
    phase: u8 = 255,
    close_calls: usize = 0,
    close_target: usize = 0,
    close_phase: u8 = 255,
    flags: tempus.FsEventFlags = .{},
    last_path: [512]u8 = @splat(0),
    last_path_len: usize = 0,
    revoked_calls: usize = 0,
    delete_calls: usize = 0,
    rename_calls: usize = 0,
    modify_calls: usize = 0,

    fn callback(event: *FsEvent) void {
        const self: *LiveProbe = @ptrCast(@alignCast(event.userdata.?));
        self.calls += 1;
        self.flags = event.last_event.flags;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.flags.revoked) self.revoked_calls += 1;
        if (self.flags.delete) self.delete_calls += 1;
        if (self.flags.rename) self.rename_calls += 1;
        if (self.flags.modify) self.modify_calls += 1;
        const path = event.last_event.path;
        const copy_len = @min(path.len, self.last_path.len);
        @memcpy(self.last_path[0..copy_len], path[0..copy_len]);
        self.last_path_len = copy_len;
    }

    fn close(handle_ptr: *Handle) void {
        const self: *LiveProbe = @ptrCast(@alignCast(handle_ptr.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn revoked_seen(self: *const LiveProbe) bool {
        return self.revoked_calls >= 1;
    }

    fn rename_seen(self: *const LiveProbe) bool {
        return self.rename_calls >= 1;
    }

    fn modify_seen(self: *const LiveProbe) bool {
        return self.modify_calls >= 1;
    }

    fn closes_reached(self: *const LiveProbe) bool {
        return self.close_calls >= self.close_target;
    }

    fn calls_reached(self: *const LiveProbe) bool {
        return self.calls >= self.target_calls;
    }
};

fn event_started(event: *FsEvent) bool {
    return event.state == tempus.fs_event.Status.armed;
}

fn init_linux_loop(
    loop: *tempus.LinuxLoop,
    tracker: *const PhaseTracker,
    preference: tempus.LinuxBackendPreference,
) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    loop.init_in_place_with_backend_config(
        gpa,
        platform.posix.MonotonicClock{},
        .{ .preference = preference },
        .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = @constCast(tracker) },
    ) catch |err| switch (err) {
        error.AccessDenied, error.NotSupported => return error.SkipZigTest,
        else => return err,
    };
}

fn deinit_exec(exec: *tempus.ExecutorType(tempus.LinuxLoop)) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn drain_loop(loop: *tempus.LinuxLoop) !void {
    var attempts: usize = 0;
    while (loop.alive() and attempts < 20_000) : (attempts += 1) {
        try loop.run_now(io);
        support.yield_quiet();
    }
    try std.testing.expect(!loop.alive());
}

/// Retry context for fs_event starts rejected before acceptance with
/// `ConcurrencyUnavailable`.
///
/// A rejected start resets watcher token/generation state: `start` publishes a
/// new generation and token before submitting work, and the rejection rollback
/// clears the token and advances the generation again while reinitializing the
/// embedded start work request. This helper therefore asserts only the
/// documented backpressure contract: idle watcher state, unchanged pending
/// accounting, and no callback.
fn EventStartRetry(comptime Loop: type, comptime Executor: type) type {
    return struct {
        const Self = @This();

        loop: *Loop,
        event: *FsEvent,
        executor: *Executor,
        path: []const u8,
        buffer: []u8,
        callback_calls: *const usize,

        pub fn attempt(self: *Self) anyerror!void {
            const pending_before = self.loop.pending_requests;
            const calls_before = self.callback_calls.*;
            self.loop.fs_event_start(self.event, self.executor, self.path, self.buffer, .{}) catch |err| {
                if (err == error.ConcurrencyUnavailable) {
                    try std.testing.expectEqual(tempus.fs_event.Status.idle, self.event.state);
                    try std.testing.expectEqual(pending_before, self.loop.pending_requests);
                    try std.testing.expectEqual(calls_before, self.callback_calls.*);
                }
                return err;
            };
        }
    };
}

pub fn start_event_with_retry(
    comptime Loop: type,
    comptime Executor: type,
    loop: *Loop,
    event: *FsEvent,
    executor: *Executor,
    path: []const u8,
    buffer: []u8,
    callback_calls: *const usize,
    wait_timeout_ns: u64,
) !void {
    var retry: EventStartRetry(Loop, Executor) = .{
        .loop = loop,
        .event = event,
        .executor = executor,
        .path = path,
        .buffer = buffer,
        .callback_calls = callback_calls,
    };
    try support.retry_backpressure(io, wait_timeout_ns, &retry, @TypeOf(retry).attempt);
}

fn expect_completion_phase(probe: *const LiveProbe) !void {
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
}

pub fn run_linux_file_delete(preference: tempus.LinuxBackendPreference) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.LinuxLoop = undefined;
    try init_linux_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.LinuxLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try temp_path(&tmp, "target.txt");
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "one" });

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &event, event_started, timeout_ns);

    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "two" });
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.modify_seen, timeout_ns);
    const calls_before_delete = probe.calls;

    try tmp.dir.deleteFile(io, "target.txt");
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.revoked_seen, timeout_ns);
    try expect_completion_phase(&probe);
    try std.testing.expectEqual(@as(usize, 1), probe.revoked_calls);
    try std.testing.expect(probe.delete_calls >= 1);
    try std.testing.expect(probe.calls >= calls_before_delete + 2);
    try std.testing.expect(probe.flags.revoked);
    try std.testing.expectEqualStrings(path, probe.last_path[0..probe.last_path_len]);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expect(!loop.alive());
    try loop.fs_event_stop(&event);

    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "three" });
    const calls_before_restart = probe.calls;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &event, event_started, timeout_ns);
    try std.testing.expectEqual(@as(usize, calls_before_restart), probe.calls);
    try tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "four" });
    probe.target_calls = calls_before_restart + 1;
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.calls_reached, timeout_ns);
    try loop.fs_event_stop(&event);
    try drain_loop(&loop);
    const calls_after_stop = probe.calls;
    try tmp.dir.deleteFile(io, "target.txt");
    support.pump_quiet(&loop, 16);
    try std.testing.expectEqual(calls_after_stop, probe.calls);
    try loop.close_handle(&event.handle);
    probe.close_target = 1;
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

pub fn run_linux_file_rename(preference: tempus.LinuxBackendPreference) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.LinuxLoop = undefined;
    try init_linux_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.LinuxLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try temp_path(&tmp, "orig.txt");
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "orig.txt", .data = "one" });

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &event, event_started, timeout_ns);

    try tmp.dir.rename("orig.txt", tmp.dir, "moved.txt", io);
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.rename_seen, timeout_ns);
    try expect_completion_phase(&probe);
    try std.testing.expect(probe.flags.rename);
    try std.testing.expectEqual(@as(usize, 0), probe.revoked_calls);

    try tmp.dir.writeFile(io, .{ .sub_path = "moved.txt", .data = "two" });
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.modify_seen, timeout_ns);
    try expect_completion_phase(&probe);
    try std.testing.expectEqual(@as(usize, 0), probe.revoked_calls);
    try std.testing.expect(!probe.flags.rename);

    try loop.fs_event_stop(&event);
    try drain_loop(&loop);
    const calls_after_stop = probe.calls;
    try tmp.dir.rename("moved.txt", tmp.dir, "third.txt", io);
    try tmp.dir.deleteFile(io, "third.txt");
    support.pump_quiet(&loop, 16);
    try std.testing.expectEqual(calls_after_stop, probe.calls);
    try loop.close_handle(&event.handle);
    probe.close_target = 1;
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

const inotify_header_len: usize = 16;

fn append_inotify_record(
    buf: []u8,
    offset: *usize,
    wd: i32,
    mask: u32,
    name: []const u8,
) void {
    std.debug.assert(@sizeOf(std.os.linux.inotify_event) == inotify_header_len);
    const padded_len = (name.len + 3) & ~@as(usize, 3);
    const start = offset.*;
    std.debug.assert(start + inotify_header_len + padded_len <= buf.len);
    std.mem.writeInt(i32, buf[start..][0..4], wd, .little);
    std.mem.writeInt(u32, buf[start + 4 ..][0..4], mask, .little);
    std.mem.writeInt(u32, buf[start + 8 ..][0..4], 0, .little);
    std.mem.writeInt(u32, buf[start + 12 ..][0..4], @intCast(padded_len), .little);
    @memset(buf[start + inotify_header_len .. start + inotify_header_len + padded_len], 0);
    @memcpy(buf[start + inotify_header_len ..][0..name.len], name);
    offset.* = start + inotify_header_len + padded_len;
}

fn write_pipe_bytes(fd: platform.posix.Fd, bytes: []const u8) !void {
    const outcome = try platform.posix.Runtime.write_nonblocking(fd, bytes);
    switch (outcome) {
        .progress => |amount| try std.testing.expectEqual(@as(usize, bytes.len), amount),
        else => return error.UnexpectedWriteOutcome,
    }
}

const ParsedEvent = struct {
    flags: tempus.FsEventFlags = .{},
    path: [64]u8 = @splat(0),
    path_len: usize = 0,
};

fn next_parsed(
    backend: *platform.linux.Backend,
    state: *platform.fs_event.State,
    buffer: []u8,
    out: *ParsedEvent,
) !void {
    var name_buffer: [64]u8 = undefined;
    var event: platform.fs_event.Event = .{};
    const outcome = platform.fs_event.next_event(
        platform.linux.Backend,
        backend,
        state,
        0x91,
        0,
        0,
        buffer,
        &name_buffer,
        &event,
    );
    switch (outcome) {
        .event => {},
        .none => return error.MissingEvent,
        .failure => |failure| return failure.kind,
    }
    const copy_len = @min(event.path.len, out.path.len);
    @memcpy(out.path[0..copy_len], event.path[0..copy_len]);
    out.path_len = copy_len;
    out.flags = event.flags;
}

fn expect_no_event(
    backend: *platform.linux.Backend,
    state: *platform.fs_event.State,
    buffer: []u8,
) !void {
    var name_buffer: [64]u8 = undefined;
    var event: platform.fs_event.Event = .{};
    const outcome = platform.fs_event.next_event(
        platform.linux.Backend,
        backend,
        state,
        0x91,
        0,
        0,
        buffer,
        &name_buffer,
        &event,
    );
    switch (outcome) {
        .none => {},
        .event => return error.UnexpectedEvent,
        .failure => |failure| return failure.kind,
    }
}

pub fn run_linux_inotify_records() !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    const linux = std.os.linux;
    var backend = try platform.linux.Backend.init_with_config(gpa, .{ .preference = .force_epoll });
    defer backend.deinit();

    var record_bytes: [512]u8 = undefined;
    var record_len: usize = 0;
    append_inotify_record(&record_bytes, &record_len, 3, linux.IN.CREATE, "child");
    append_inotify_record(&record_bytes, &record_len, 3, linux.IN.DELETE_SELF | linux.IN.IGNORED, "");
    append_inotify_record(&record_bytes, &record_len, 3, linux.IN.IGNORED, "");

    const pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var state: platform.fs_event.State = .{ .fd = pair[0], .path = "watched" };
    defer platform.fs_event.discard(platform.linux.Backend, &state);
    try write_pipe_bytes(pair[1], record_bytes[0..record_len]);

    var read_buffer: [4096]u8 = undefined;
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &state, 0x91, 0, 0);
    var parsed: ParsedEvent = .{};
    try next_parsed(&backend, &state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.create);
    try std.testing.expect(!parsed.flags.revoked);
    try std.testing.expectEqualStrings("child", parsed.path[0..parsed.path_len]);
    try next_parsed(&backend, &state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.delete);
    try std.testing.expect(!parsed.flags.revoked);
    try std.testing.expectEqualStrings("watched", parsed.path[0..parsed.path_len]);
    try next_parsed(&backend, &state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.revoked);
    try std.testing.expect(!parsed.flags.delete);
    try std.testing.expect(!parsed.flags.modify);
    try std.testing.expectEqualStrings("watched", parsed.path[0..parsed.path_len]);
    try expect_no_event(&backend, &state, &read_buffer);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &state, 0x91, 0, 0);
    try expect_no_event(&backend, &state, &read_buffer);

    const standalone_pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(standalone_pair[1]);
    var standalone_state: platform.fs_event.State = .{
        .fd = standalone_pair[0],
        .path = "standalone",
    };
    defer platform.fs_event.discard(platform.linux.Backend, &standalone_state);
    record_len = 0;
    append_inotify_record(&record_bytes, &record_len, 5, linux.IN.IGNORED, "");
    try write_pipe_bytes(standalone_pair[1], record_bytes[0..record_len]);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &standalone_state, 0x92, 0, 0);
    try next_parsed(&backend, &standalone_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.revoked);
    try std.testing.expectEqualStrings("standalone", parsed.path[0..parsed.path_len]);
    try expect_no_event(&backend, &standalone_state, &read_buffer);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &standalone_state, 0x92, 0, 0);
    try expect_no_event(&backend, &standalone_state, &read_buffer);
    const stop_outcome = try platform.fs_event.stop(
        platform.linux.Backend,
        &backend,
        &standalone_state,
        0x92,
        false,
    );
    try std.testing.expectEqual(platform.fs_event.StopOutcome.stopped, stop_outcome);
    try std.testing.expect(!standalone_state.fd.is_valid());

    const unmount_pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(unmount_pair[1]);
    var unmount_state: platform.fs_event.State = .{
        .fd = unmount_pair[0],
        .path = "unmounted",
    };
    defer platform.fs_event.discard(platform.linux.Backend, &unmount_state);
    record_len = 0;
    append_inotify_record(&record_bytes, &record_len, 9, linux.IN.UNMOUNT | linux.IN.ISDIR, "");
    try write_pipe_bytes(unmount_pair[1], record_bytes[0..record_len]);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &unmount_state, 0x94, 0, 0);
    try next_parsed(&backend, &unmount_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.revoked);
    try std.testing.expect(!parsed.flags.create);
    try std.testing.expect(!parsed.flags.delete);
    try std.testing.expect(!parsed.flags.modify);
    try std.testing.expect(!parsed.flags.rename);
    try std.testing.expect(!parsed.flags.attrib);
    try std.testing.expect(!parsed.flags.overflow);
    try std.testing.expectEqualStrings("unmounted", parsed.path[0..parsed.path_len]);
    try expect_no_event(&backend, &unmount_state, &read_buffer);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &unmount_state, 0x94, 0, 0);
    try expect_no_event(&backend, &unmount_state, &read_buffer);

    const combined_unmount_pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(combined_unmount_pair[1]);
    var combined_unmount_state: platform.fs_event.State = .{
        .fd = combined_unmount_pair[0],
        .path = "unmounted-combined",
    };
    defer platform.fs_event.discard(platform.linux.Backend, &combined_unmount_state);
    record_len = 0;
    append_inotify_record(
        &record_bytes,
        &record_len,
        10,
        linux.IN.CREATE | linux.IN.UNMOUNT | linux.IN.ISDIR,
        "entry",
    );
    try write_pipe_bytes(combined_unmount_pair[1], record_bytes[0..record_len]);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &combined_unmount_state, 0x95, 0, 0);
    try next_parsed(&backend, &combined_unmount_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.create);
    try std.testing.expect(!parsed.flags.revoked);
    try std.testing.expectEqualStrings("entry", parsed.path[0..parsed.path_len]);
    try next_parsed(&backend, &combined_unmount_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.revoked);
    try std.testing.expect(!parsed.flags.create);
    try std.testing.expectEqualStrings("unmounted-combined", parsed.path[0..parsed.path_len]);
    try expect_no_event(&backend, &combined_unmount_state, &read_buffer);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &combined_unmount_state, 0x95, 0, 0);
    try expect_no_event(&backend, &combined_unmount_state, &read_buffer);

    const rename_pair = try platform.posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(rename_pair[1]);
    var rename_state: platform.fs_event.State = .{ .fd = rename_pair[0], .path = "watched" };
    defer platform.fs_event.discard(platform.linux.Backend, &rename_state);
    record_len = 0;
    append_inotify_record(&record_bytes, &record_len, 7, linux.IN.MOVED_FROM, "a");
    append_inotify_record(&record_bytes, &record_len, 7, linux.IN.MOVED_TO, "b");
    append_inotify_record(&record_bytes, &record_len, 7, linux.IN.MOVE_SELF, "");
    try write_pipe_bytes(rename_pair[1], record_bytes[0..record_len]);
    platform.fs_event.begin_delivery(platform.linux.Backend, &backend, &rename_state, 0x93, 0, 0);
    try next_parsed(&backend, &rename_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.rename);
    try std.testing.expect(!parsed.flags.revoked);
    try std.testing.expectEqualStrings("a", parsed.path[0..parsed.path_len]);
    try next_parsed(&backend, &rename_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.rename);
    try std.testing.expectEqualStrings("b", parsed.path[0..parsed.path_len]);
    try next_parsed(&backend, &rename_state, &read_buffer, &parsed);
    try std.testing.expect(parsed.flags.rename);
    try std.testing.expectEqualStrings("watched", parsed.path[0..parsed.path_len]);
    try expect_no_event(&backend, &rename_state, &read_buffer);
}
