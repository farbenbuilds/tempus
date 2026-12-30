//! Native kqueue vnode filesystem-event audit cases.
//!
//! Deterministic note-translation and registration cases run only on kqueue
//! targets, and live directory, rename/delete, stop/restart, and close cases
//! exercise the native vnode watcher through the loop.

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const posix = platform.posix;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;
const is_kqueue_os = switch (builtin.target.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const is_kqueue_target = is_kqueue_os and @sizeOf(usize) >= 8;
const kqueue = if (is_kqueue_os) platform.kqueue else struct {};
const c = std.c;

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
    modify_calls: usize = 0,
    rename_calls: usize = 0,
    delete_calls: usize = 0,
    revoked_calls: usize = 0,

    fn callback(event: *FsEvent) void {
        const self: *LiveProbe = @ptrCast(@alignCast(event.userdata.?));
        self.calls += 1;
        self.flags = event.last_event.flags;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (self.flags.modify) self.modify_calls += 1;
        if (self.flags.rename) self.rename_calls += 1;
        if (self.flags.delete) self.delete_calls += 1;
        if (self.flags.revoked) self.revoked_calls += 1;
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

    fn calls_reached(self: *const LiveProbe) bool {
        return self.calls >= self.target_calls;
    }

    fn closes_reached(self: *const LiveProbe) bool {
        return self.close_calls >= self.close_target;
    }

    fn modify_seen(self: *const LiveProbe) bool {
        return self.modify_calls >= 1;
    }

    fn rename_seen(self: *const LiveProbe) bool {
        return self.rename_calls >= 1;
    }

    fn delete_seen(self: *const LiveProbe) bool {
        return self.delete_calls >= 1;
    }
};

fn event_started(event: *FsEvent) bool {
    return event.state == tempus.fs_event.Status.armed;
}

fn init_kqueue_loop(loop: *tempus.KqueueLoop, tracker: *const PhaseTracker) !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn deinit_exec(exec: *tempus.ExecutorType(tempus.KqueueLoop)) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn drain_loop(loop: *tempus.KqueueLoop) !void {
    var attempts: usize = 0;
    while (loop.alive() and attempts < 20_000) : (attempts += 1) {
        try loop.run_now(io);
        support.yield_quiet();
    }
    try std.testing.expect(!loop.alive());
}

fn close_watched(
    loop: *tempus.KqueueLoop,
    event: *FsEvent,
    probe: *LiveProbe,
) !void {
    try loop.close_handle(&event.handle);
    probe.close_target = probe.close_calls + 1;
    try support.wait_for(tempus.KqueueLoop, loop, io, probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

fn translate_flags(fflags: @TypeOf(@as(c.Kevent, undefined).fflags)) !tempus.FsEventFlags {
    var raw = std.mem.zeroes(c.Kevent);
    raw.filter = c.EVFILT.VNODE;
    raw.fflags = fflags;
    var slot = std.mem.zeroes(kqueue.HotSlot);
    slot.token = 0x77;
    slot.generation = 1;
    slot.state = kqueue.types.slot_registered;
    const event = kqueue.types.translate_slot(&slot, raw) orelse return error.MissingTranslation;
    try std.testing.expectEqual(@as(u64, 0x77), event.token);
    return @fromBackingInt(event.reserved);
}

pub fn run_kqueue_mapping() !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    var flags = try translate_flags(c.NOTE.DELETE);
    try std.testing.expect(flags.delete);
    try std.testing.expect(!flags.modify);
    try std.testing.expect(!flags.rename);
    try std.testing.expect(!flags.revoked);
    flags = try translate_flags(c.NOTE.WRITE);
    try std.testing.expect(flags.modify);
    flags = try translate_flags(c.NOTE.EXTEND);
    try std.testing.expect(flags.modify);
    flags = try translate_flags(c.NOTE.ATTRIB);
    try std.testing.expect(flags.attrib);
    flags = try translate_flags(c.NOTE.LINK);
    try std.testing.expect(flags.attrib);
    flags = try translate_flags(c.NOTE.RENAME);
    try std.testing.expect(flags.rename);
    flags = try translate_flags(c.NOTE.REVOKE);
    try std.testing.expect(flags.revoked);
    flags = try translate_flags(kqueue.types.vnode_notes);
    try std.testing.expect(flags.delete);
    try std.testing.expect(flags.modify);
    try std.testing.expect(flags.attrib);
    try std.testing.expect(flags.rename);
    try std.testing.expect(flags.revoked);
}

pub fn run_kqueue_delivery_and_lifecycle() !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    try std.testing.expectError(error.NotSupported, platform.fs_event.validate_options(.{ .recursive = true }));
    try std.testing.expectError(error.BufferTooSmall, platform.fs_event.validate_buffer(&.{}));
    var one: [1]u8 = .{0};
    try platform.fs_event.validate_buffer(&one);

    var backend = try kqueue.KqueueBackend.init(gpa);
    defer backend.deinit();
    const pair = try posix.Runtime.pipe_nonblocking();
    defer support.close_fd_quiet(pair[1]);
    var state: platform.fs_event.State = .{ .watch_fd = pair[0], .path = "watched" };
    defer platform.fs_event.discard(kqueue.KqueueBackend, &state);
    var raw_buffer: [1]u8 = .{0};
    var name_buffer: [1]u8 = .{0};
    var event: platform.fs_event.Event = .{};
    platform.fs_event.begin_delivery(kqueue.KqueueBackend, &backend, &state, 0x71, -13, 0);
    const failure_outcome = platform.fs_event.next_event(
        kqueue.KqueueBackend,
        &backend,
        &state,
        0x71,
        -13,
        0,
        &raw_buffer,
        &name_buffer,
        &event,
    );
    try std.testing.expect(failure_outcome == .event);
    switch (event.result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.AccessDenied, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 13), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    const none_outcome = platform.fs_event.next_event(
        kqueue.KqueueBackend,
        &backend,
        &state,
        0x71,
        -13,
        0,
        &raw_buffer,
        &name_buffer,
        &event,
    );
    try std.testing.expect(none_outcome == .none);

    const delivered_flags = tempus.FsEventFlags{ .delete = true, .revoked = true };
    platform.fs_event.begin_delivery(
        kqueue.KqueueBackend,
        &backend,
        &state,
        0x72,
        0,
        @backingInt(delivered_flags),
    );
    const flags_outcome = platform.fs_event.next_event(
        kqueue.KqueueBackend,
        &backend,
        &state,
        0x72,
        0,
        @backingInt(delivered_flags),
        &raw_buffer,
        &name_buffer,
        &event,
    );
    try std.testing.expect(flags_outcome == .event);
    try std.testing.expect(event.flags.delete);
    try std.testing.expect(event.flags.revoked);
    try std.testing.expectEqualStrings("watched", event.path);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "watched.txt", .data = "one" });
    const path = try temp_path(&tmp, "watched.txt");
    defer gpa.free(path);
    var file_state: platform.fs_event.State = .{};
    var buffer: [1]u8 = .{0};
    const prepared = platform.fs_event.prepare(kqueue.KqueueBackend, &file_state, path, .{}, &buffer);
    try std.testing.expect(prepared == .progress);
    const started = platform.fs_event.start(kqueue.KqueueBackend, &backend, &file_state, 0x73, &buffer);
    try std.testing.expect(started == .progress);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    const duplicate = platform.fs_event.start(kqueue.KqueueBackend, &backend, &file_state, 0x73, &buffer);
    switch (duplicate) {
        .failure => |failure| try std.testing.expectEqual(error.AlreadyExists, failure.kind),
        .progress => return error.ExpectedDuplicateRejection,
    }
    const stopped = try platform.fs_event.stop(kqueue.KqueueBackend, &backend, &file_state, 0x73, false);
    try std.testing.expectEqual(platform.fs_event.StopOutcome.stopped, stopped);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
    try std.testing.expect(!file_state.watch_fd.is_valid());
    const re_prepared = platform.fs_event.prepare(kqueue.KqueueBackend, &file_state, path, .{}, &buffer);
    try std.testing.expect(re_prepared == .progress);
    const restarted = platform.fs_event.start(kqueue.KqueueBackend, &backend, &file_state, 0x74, &buffer);
    try std.testing.expect(restarted == .progress);
    try std.testing.expectEqual(@as(u32, 1), backend.active_count());
    const stopped_again = try platform.fs_event.stop(
        kqueue.KqueueBackend,
        &backend,
        &file_state,
        0x74,
        true,
    );
    try std.testing.expectEqual(platform.fs_event.StopOutcome.stopped, stopped_again);
    platform.fs_event.discard(kqueue.KqueueBackend, &file_state);
    try std.testing.expectEqual(@as(u32, 0), backend.active_count());
}

pub fn run_live_directory_restart() !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.KqueueLoop = undefined;
    try init_kqueue_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.KqueueLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "watched", .default_dir);
    const path = try temp_path(&tmp, "watched");
    defer gpa.free(path);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [256]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.KqueueLoop, &loop, io, &event, event_started, timeout_ns);
    const first_token = event.token;

    try tmp.dir.writeFile(io, .{ .sub_path = "watched/a.txt", .data = "one" });
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.modify_seen, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    const calls_after_first = probe.calls;
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/b.txt", .data = "two" });
    probe.target_calls = calls_after_first + 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.revoked_calls);

    try loop.fs_event_stop(&event);
    try drain_loop(&loop);
    const calls_after_stop = probe.calls;
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/c.txt", .data = "three" });
    support.pump_quiet(&loop, 16);
    try std.testing.expectEqual(calls_after_stop, probe.calls);

    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.KqueueLoop, &loop, io, &event, event_started, timeout_ns);
    const second_token = event.token;
    try std.testing.expect(first_token != second_token);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched/d.txt", .data = "four" });
    probe.target_calls = calls_after_stop + 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try close_watched(&loop, &event, &probe);
}

pub fn run_live_file_rename_delete() !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.KqueueLoop = undefined;
    try init_kqueue_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.KqueueLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "orig.txt", .data = "one" });
    const path = try temp_path(&tmp, "orig.txt");
    defer gpa.free(path);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [256]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.KqueueLoop, &loop, io, &event, event_started, timeout_ns);

    try tmp.dir.writeFile(io, .{ .sub_path = "orig.txt", .data = "two" });
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.modify_seen, timeout_ns);
    try tmp.dir.rename("orig.txt", tmp.dir, "moved.txt", io);
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.rename_seen, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.revoked_calls);
    const calls_after_rename = probe.calls;
    try tmp.dir.writeFile(io, .{ .sub_path = "moved.txt", .data = "three" });
    probe.target_calls = calls_after_rename + 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.calls_reached, timeout_ns);
    try tmp.dir.deleteFile(io, "moved.txt");
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.delete_seen, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.revoked_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try close_watched(&loop, &event, &probe);
}

pub fn run_live_close_armed() !void {
    if (comptime !is_kqueue_target) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.KqueueLoop = undefined;
    try init_kqueue_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.KqueueLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "watched", .default_dir);
    const path = try temp_path(&tmp, "watched");
    defer gpa.free(path);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [256]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.KqueueLoop, &loop, io, &event, event_started, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.close_handle(&event.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    probe.close_target = 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}
