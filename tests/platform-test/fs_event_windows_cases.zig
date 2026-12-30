//! Native Windows live filesystem-event audit cases.
//!
//! Live IOCP watcher cases cover recursion, rearm, stop/restart, cancellation
//! drain, off-loop file rejection, and invalid buffer admission.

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
    result: ?tempus.Result = null,
    last_path: [512]u8 = @splat(0),
    create_calls: usize = 0,
    expect: ?[]const u8 = null,
    observed_expect: bool = false,

    fn callback(event: *FsEvent) void {
        const self: *LiveProbe = @ptrCast(@alignCast(event.userdata.?));
        self.calls += 1;
        const flags = event.last_event.flags;
        self.result = event.last_event.result;
        if (self.tracker) |tracker| self.phase = tracker.current;
        if (flags.create) self.create_calls += 1;
        const path = event.last_event.path;
        const copy_len = @min(path.len, self.last_path.len);
        @memcpy(self.last_path[0..copy_len], path[0..copy_len]);
        const observed = self.last_path[0..copy_len];
        if (self.expect) |needle| {
            if (std.mem.indexOf(u8, observed, needle) != null) self.observed_expect = true;
        }
    }

    fn close(handle_ptr: *Handle) void {
        const self: *LiveProbe = @ptrCast(@alignCast(handle_ptr.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn set_expect(self: *LiveProbe, needle: ?[]const u8) void {
        self.expect = needle;
        self.observed_expect = false;
    }

    fn expect_seen(self: *const LiveProbe) bool {
        return self.observed_expect;
    }

    fn calls_reached(self: *const LiveProbe) bool {
        return self.calls >= self.target_calls;
    }

    fn closes_reached(self: *const LiveProbe) bool {
        return self.close_calls >= self.close_target;
    }
};

fn event_started(event: *FsEvent) bool {
    return event.state == tempus.fs_event.Status.armed;
}

fn init_windows_loop(loop: *tempus.WindowsLoop, tracker: *const PhaseTracker) !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    const clock = try platform.windows.MonotonicClock.init();
    try loop.init_in_place(gpa, clock, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn deinit_exec(exec: *tempus.ExecutorType(tempus.WindowsLoop)) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn temp_root(tmp: *std.testing.TmpDir) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

fn drain_loop(loop: *tempus.WindowsLoop) !void {
    var attempts: usize = 0;
    while (loop.alive() and attempts < 20_000) : (attempts += 1) {
        try loop.run_now(io);
        support.yield_quiet();
    }
    try std.testing.expect(!loop.alive());
}

fn close_watched(
    loop: *tempus.WindowsLoop,
    event: *FsEvent,
    probe: *LiveProbe,
) !void {
    try loop.close_handle(&event.handle);
    probe.close_target = probe.close_calls + 1;
    try support.wait_for(tempus.WindowsLoop, loop, io, probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

pub fn run_live_recursive() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{ .recursive = true });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);

    probe.set_expect("sub");
    try tmp.dir.createDir(io, "sub", .default_dir);
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    probe.set_expect("nested.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/nested.txt", .data = "nested" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(probe.create_calls >= 1);
    try close_watched(&loop, &event, &probe);
}

pub fn run_live_rearm() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);

    probe.set_expect("first.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "one" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    const calls_after_first = probe.calls;
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);

    probe.set_expect("second.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "two" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    try std.testing.expect(probe.calls > calls_after_first);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try close_watched(&loop, &event, &probe);
}

pub fn run_live_stop_restart() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);

    probe.set_expect("before.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "before.txt", .data = "one" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    const first_token = event.token;
    const calls_before_stop = probe.calls;
    try loop.fs_event_stop(&event);
    try drain_loop(&loop);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, calls_before_stop), probe.calls);

    probe.set_expect("during.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "during.txt", .data = "during" });
    support.pump_quiet(&loop, 16);
    try std.testing.expectEqual(@as(usize, calls_before_stop), probe.calls);

    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);
    const second_token = event.token;
    try std.testing.expect(first_token != second_token);
    probe.set_expect("after.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "after.txt", .data = "after" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.expect_seen, timeout_ns);
    try std.testing.expect(probe.calls > calls_before_stop);
    try close_watched(&loop, &event, &probe);
}

pub fn run_live_cancel_close() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.close_handle(&event.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    probe.close_target = 1;
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());
}

pub fn run_live_file_rejected() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var entered: support.FutexGate = .{};
    var release: support.FutexGate = .{};
    var gated = support.GatedIo.init(gpa, threaded.io(), &entered, &release);
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, gated.io(), .{ .concurrent_limit_max = 1 });
    var exec_cleaned = false;
    defer {
        release.open(io);
        if (!exec_cleaned) deinit_exec(&exec);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.txt", .data = "file" });
    const path = try temp_path(&tmp, "plain.txt");
    defer gpa.free(path);

    var probe: LiveProbe = .{ .tracker = &tracker, .target_calls = 1 };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try std.testing.expect(event.state == tempus.fs_event.Status.preparing);
    try std.testing.expect(entered.wait(io, timeout_ns));
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(loop.alive());

    release.open(io);
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, LiveProbe.calls_reached, timeout_ns);
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(error.NotSupported, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.none, failure.os.domain);
            try std.testing.expectEqual(@as(u32, 0), failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try close_watched(&loop, &event, &probe);
    deinit_exec(&exec);
    exec_cleaned = true;
}

pub fn run_live_invalid_buffers() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_windows_loop(&loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 1 });
    defer deinit_exec(&exec);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: LiveProbe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(LiveProbe.callback, LiveProbe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var small: [63]u8 align(4) = undefined;
    try std.testing.expectError(
        error.BufferTooSmall,
        loop.fs_event_start(&event, &exec, root, &small, .{}),
    );
    var raw: [65]u8 align(4) = undefined;
    try std.testing.expectError(
        error.InvalidArgument,
        loop.fs_event_start(&event, &exec, root, raw[1..65], .{}),
    );
    const base_ptr: [*]u8 = @ptrCast(&raw);
    const max_i32_len: usize = @intCast(std.math.maxInt(i32));
    try std.testing.expectError(
        error.InvalidArgument,
        loop.fs_event_start(&event, &exec, root, base_ptr[0 .. max_i32_len + 1], .{}),
    );
    try std.testing.expectEqual(tempus.fs_event.Status.idle, event.state);
    try std.testing.expectEqual(tempus.HandleState.idle, loop.handle_hot[event.handle.slot.index].get_state());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try close_watched(&loop, &event, &probe);
}
