const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const support = @import("support");
const audit_cases = @import("fs_event_live_cases.zig");

const platform = tempus.platform;
const gpa = std.testing.allocator;
const io = std.testing.io;
const timeout_ns = support.io_wait_timeout_ns;

const FakeLoop = tempus.LoopType(support.FakeFsEventBackend, *support.Clock);
const FakeExecutor = tempus.ExecutorType(FakeLoop);
const FsEvent = tempus.FsEvent;
const Handle = tempus.Handle;

const PhaseTracker = struct {
    current: u8 = 255,

    fn hook(context: ?*anyopaque, phase: tempus.LoopPhase) void {
        const self: *PhaseTracker = @ptrCast(@alignCast(context.?));
        self.current = @backingInt(phase);
    }
};

const Probe = struct {
    tracker: ?*const PhaseTracker = null,
    calls: usize = 0,
    target_calls: usize = 0,
    phase: u8 = 255,
    close_calls: usize = 0,
    close_target: usize = 0,
    close_phase: u8 = 255,
    flags: tempus.FsEventFlags = .{},
    result: ?tempus.Result = null,
    last_path: [256]u8 = @splat(0),
    last_path_len: usize = 0,
    expect_a: ?[]const u8 = null,
    expect_b: ?[]const u8 = null,
    saw_a: bool = false,
    saw_b: bool = false,
    saw_create: bool = false,

    fn callback(event: *FsEvent) void {
        const self: *Probe = @ptrCast(@alignCast(event.userdata.?));
        self.calls += 1;
        self.flags = event.last_event.flags;
        if (self.flags.create) self.saw_create = true;
        self.result = event.last_event.result;
        if (self.tracker) |tracker| self.phase = tracker.current;
        const path = event.last_event.path;
        const copy_len = @min(path.len, self.last_path.len);
        @memcpy(self.last_path[0..copy_len], path[0..copy_len]);
        self.last_path_len = copy_len;
        const observed = self.last_path[0..copy_len];
        if (self.expect_a) |needle| {
            if (std.mem.indexOf(u8, observed, needle) != null) self.saw_a = true;
        }
        if (self.expect_b) |needle| {
            if (std.mem.indexOf(u8, observed, needle) != null) self.saw_b = true;
        }
    }

    fn close(handle_ptr: *Handle) void {
        const self: *Probe = @ptrCast(@alignCast(handle_ptr.userdata.?));
        self.close_calls += 1;
        if (self.tracker) |tracker| self.close_phase = tracker.current;
    }

    fn calls_reached(self: *const Probe) bool {
        return self.calls >= self.target_calls;
    }

    fn closes_reached(self: *const Probe) bool {
        return self.close_calls >= self.close_target;
    }

    fn observed_a(self: *const Probe) bool {
        return self.saw_a;
    }

    fn observed_b(self: *const Probe) bool {
        return self.saw_b;
    }
};

fn noop_callback(_: *FsEvent) void {}

fn noop_close(_: *Handle) void {}

fn init_fake(
    loop: *FakeLoop,
    clock: *support.Clock,
    backend: support.FakeFsEventBackend,
    tracker: *const PhaseTracker,
) !void {
    try loop.init_in_place_with_backend(gpa, clock, backend, .{
        .phase_hook = PhaseTracker.hook,
        .phase_hook_context = @constCast(tracker),
    });
}

fn init_fake_exec(exec: *FakeExecutor, loop: *FakeLoop) !void {
    try exec.init_in_place(gpa, loop, io, .{ .concurrent_limit_max = 2 });
}

fn deinit_fake_exec(exec: *FakeExecutor) void {
    exec.shutdown();
    exec.deinit(gpa);
}

fn event_started(event: *FsEvent) bool {
    return event.state == tempus.fs_event.Status.armed;
}

fn wait_started_fake(loop: *FakeLoop, event: *FsEvent) !void {
    try support.wait_for(FakeLoop, loop, io, event, event_started, timeout_ns);
}

fn expect_failure(probe: *const Probe, kind: tempus.Error, raw: u32) !void {
    const result = probe.result orelse return error.MissingResult;
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(kind, failure.kind);
            try std.testing.expectEqual(tempus.OsDomain.posix, failure.os.domain);
            try std.testing.expectEqual(raw, failure.os.value);
        },
        .progress => return error.ExpectedFailure,
    }
}

test "Filesystem event: root and fs exports use the fs_event handle kind" {
    try std.testing.expect(@hasDecl(tempus, "FsEvent"));
    try std.testing.expect(@hasDecl(tempus, "FsEventCallback"));
    try std.testing.expect(@hasDecl(tempus, "FsEventFlags"));
    try std.testing.expect(@hasDecl(tempus, "FsEventOptions"));
    try std.testing.expect(@hasDecl(tempus, "FsEventCapabilities"));
    try std.testing.expect(@hasDecl(tempus.fs, "FsEvent"));
    try std.testing.expect(@hasDecl(tempus.fs_event, "capabilities"));
    try std.testing.expect(tempus.FsEvent == tempus.fs.FsEvent);
    try std.testing.expect(tempus.FsEventCallback == tempus.fs.FsEventCallback);
    try std.testing.expect(tempus.FsEventFlags == tempus.fs.FsEventFlags);
    try std.testing.expect(tempus.FsEventOptions == tempus.fs.FsEventOptions);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(FsEvent, "handle"));

    var event: FsEvent = undefined;
    event.init_in_place(noop_callback, noop_close, null);
    try std.testing.expectEqual(tempus.HandleKind.fs_event, event.handle.kind);
    try std.testing.expect(event.callback != null);
    try std.testing.expectEqual(@as(u8, 0), @backingInt(tempus.FsEventFlags{}));
}

test "Filesystem event: fake validation rejects bad input and NotSupported" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .supported = false }, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);

    var probe: Probe = .{};
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    var buffer: [4096]u8 = undefined;
    try std.testing.expectError(error.InvalidArgument, loop.fs_event_start(&event, &exec, "x", &buffer, .{}));
    try loop.register_handle(&event.handle, false);
    try std.testing.expectError(error.InvalidArgument, loop.fs_event_start(&event, &exec, "", &buffer, .{}));
    try std.testing.expectError(error.InvalidArgument, loop.fs_event_start(&event, &exec, "bad\x00path", &buffer, .{}));
    try std.testing.expectError(error.BufferTooSmall, loop.fs_event_start(&event, &exec, "x", &.{}, .{}));
    try std.testing.expectError(error.NotSupported, loop.fs_event_start(&event, &exec, "x", &buffer, .{}));
    const capabilities = tempus.fs_event.capabilities();
    if (!capabilities.recursive) {
        try std.testing.expectError(
            error.NotSupported,
            loop.fs_event_start(&event, &exec, "x", &buffer, .{ .recursive = true }),
        );
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(!loop.alive());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());

    try loop.close_handle(&event.handle);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expect(!loop.alive());
}

test "Filesystem event: fake delivery rearm retry overflow and failure" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "watched", &buffer, .{});
    try wait_started_fake(&loop, &event);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.start_calls);
    try std.testing.expectEqual(std.Thread.getCurrentId(), loop.backend.start_thread);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.active_count());
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    const token = event.token;

    try loop.backend.inject_change(token, .{ .flags = .{ .create = true }, .path = "alpha" });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(probe.flags.create);
    try std.testing.expectEqualStrings("alpha", probe.last_path[0..probe.last_path_len]);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.rearm_calls);

    loop.backend.fail_rearm_queue_full = 1;
    try loop.backend.inject_change(token, .{ .flags = .{ .modify = true }, .path = "beta" });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u32, 2), loop.backend.rearm_calls);
    try std.testing.expect(event.rearm_pending);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(u32, 3), loop.backend.rearm_calls);
    try std.testing.expect(!event.rearm_pending);

    try loop.backend.inject_change(token, .{ .flags = .{ .overflow = true } });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 3), probe.calls);
    try std.testing.expect(probe.flags.overflow);

    try loop.backend.inject_change(token, .{
        .result = .{ .failure = .{ .kind = error.Os, .os = .{ .domain = .posix, .value = 13 } } },
    });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 4), probe.calls);
    try expect_failure(&probe, error.Os, 13);

    try loop.fs_event_stop(&event);
    try std.testing.expect(!loop.alive());
    try loop.close_handle(&event.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
}

test "Filesystem event: fake stop and restart reject stale tokens" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{}, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "watched", &buffer, .{});
    try wait_started_fake(&loop, &event);
    const first_token = event.token;
    try loop.fs_event_stop(&event);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());

    try loop.backend.inject_ready(first_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);

    try loop.fs_event_start(&event, &exec, "watched", &buffer, .{});
    try wait_started_fake(&loop, &event);
    const second_token = event.token;
    try std.testing.expect(first_token != second_token);
    try loop.backend.inject_ready(first_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try loop.backend.inject_change(second_token, .{ .flags = .{ .delete = true }, .path = "gone" });
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.flags.delete);
    try std.testing.expectEqualStrings("gone", probe.last_path[0..probe.last_path_len]);

    try loop.close_handle(&event.handle);
    try std.testing.expect(loop.alive());
    probe.close_target = 1;
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
    try loop.backend.inject_ready(second_token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "Filesystem event: fake cancel retry and close drain ordering" {
    var clock: support.Clock = .{};
    var tracker: PhaseTracker = .{};
    var loop: FakeLoop = undefined;
    try init_fake(&loop, &clock, .{ .async_cancel = true, .fail_cancel_queue_full = 2 }, &tracker);
    defer loop.deinit(gpa);
    var exec: FakeExecutor = undefined;
    try init_fake_exec(&exec, &loop);
    defer deinit_fake_exec(&exec);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, "watched", &buffer, .{});
    try wait_started_fake(&loop, &event);
    const token = event.token;
    try loop.close_handle(&event.handle);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(loop.alive());
    try std.testing.expect(event.cancel_retry);

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(event.cancel_retry);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());

    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.close_calls);
    try std.testing.expect(!event.cancel_retry);
    try std.testing.expectEqual(@as(u32, 1), loop.backend.pending_cancel_count());
    try std.testing.expect(loop.alive());

    try loop.backend.inject_cancel_complete(token);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.close_calls);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expectEqual(@as(u32, 0), loop.backend.pending_cancel_count());
    try std.testing.expect(!loop.alive());

    try loop.backend.inject_ready(token, 0);
    try loop.run_now(io);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

const LiveWait = struct {
    loop_alive: bool = true,
};

fn init_native_loop(comptime Loop: type, loop: *Loop, tracker: *const PhaseTracker) !void {
    if (comptime builtin.os.tag == .linux) {
        loop.init_in_place_with_backend_config(
            gpa,
            platform.posix.MonotonicClock{},
            .{ .preference = .auto },
            .{ .phase_hook = PhaseTracker.hook, .phase_hook_context = @constCast(tracker) },
        ) catch |err| switch (err) {
            error.AccessDenied, error.NotSupported => return error.SkipZigTest,
            else => return err,
        };
    } else if (comptime builtin.os.tag == .windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(tracker),
        });
    } else {
        try loop.init_in_place(gpa, platform.posix.MonotonicClock{}, .{
            .phase_hook = PhaseTracker.hook,
            .phase_hook_context = @constCast(tracker),
        });
    }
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

fn temp_path(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

fn temp_root(tmp: *std.testing.TmpDir) ![]u8 {
    return std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

fn drain_loop(loop: anytype) !void {
    var attempts: usize = 0;
    while (loop.alive() and attempts < 20_000) : (attempts += 1) {
        try loop.run_now(io);
        support.yield_quiet();
    }
    try std.testing.expect(!loop.alive());
}

fn run_linux_live(preference: tempus.LinuxBackendPreference, close_only: bool) !void {
    if (comptime !platform.is_linux) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.LinuxLoop = undefined;
    try init_linux_loop(&loop, &tracker, preference);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.LinuxLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: Probe = .{ .tracker = &tracker, .expect_a = "first", .expect_b = "second" };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &event, event_started, timeout_ns);

    if (close_only) {
        try loop.close_handle(&event.handle);
        probe.close_target = 1;
        try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.close)), probe.close_phase);
        try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
        try std.testing.expect(!loop.alive());
        return;
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = "one" });
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.observed_a, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(probe.flags.create or probe.flags.modify);

    try tmp.dir.writeFile(io, .{ .sub_path = "second", .data = "two" });
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.observed_b, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);

    try loop.fs_event_stop(&event);
    try drain_loop(&loop);
    const calls_before = probe.calls;
    try tmp.dir.writeFile(io, .{ .sub_path = "third", .data = "three" });
    support.pump_quiet(&loop, 16);
    try std.testing.expectEqual(calls_before, probe.calls);

    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.LinuxLoop, &loop, io, &event, event_started, timeout_ns);
    try tmp.dir.writeFile(io, .{ .sub_path = "first", .data = "again" });
    probe.target_calls = calls_before + 1;
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try loop.close_handle(&event.handle);
    probe.close_target = 1;
    try support.wait_for(tempus.LinuxLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

test "Filesystem event live: linux epoll delivers and rearms" {
    if (comptime platform.is_linux) try run_linux_live(.force_epoll, false);
}

test "Filesystem event live: linux epoll close drains without callback" {
    if (comptime platform.is_linux) try run_linux_live(.force_epoll, true);
}

test "Filesystem event live: linux io_uring delivers and rearms" {
    if (comptime platform.is_linux) try run_linux_live(.force_io_uring, false);
}

test "Filesystem event live: linux io_uring close drains cancel" {
    if (comptime platform.is_linux) try run_linux_live(.force_io_uring, true);
}

fn run_kqueue_live() !void {
    if (comptime !platform.is_kqueue) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.KqueueLoop = undefined;
    try init_native_loop(tempus.KqueueLoop, &loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.KqueueLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "watched", .data = "one" });
    const path = try temp_path(&tmp, "watched");
    defer gpa.free(path);

    var probe: Probe = .{ .tracker = &tracker };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [256]u8 = undefined;
    try loop.fs_event_start(&event, &exec, path, &buffer, .{});
    try support.wait_for(tempus.KqueueLoop, &loop, io, &event, event_started, timeout_ns);
    try tmp.dir.writeFile(io, .{ .sub_path = "watched", .data = "two" });
    probe.target_calls = 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, Probe.calls_reached, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(probe.flags.modify or probe.flags.attrib or probe.flags.rename);

    try loop.close_handle(&event.handle);
    probe.close_target = 1;
    try support.wait_for(tempus.KqueueLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

test "Filesystem event live: kqueue vnode delivery and close drain" {
    if (comptime platform.is_kqueue) try run_kqueue_live();
}

fn run_windows_live() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    var tracker: PhaseTracker = .{};
    var loop: tempus.WindowsLoop = undefined;
    try init_native_loop(tempus.WindowsLoop, &loop, &tracker);
    defer loop.deinit(gpa);
    var exec: tempus.ExecutorType(tempus.WindowsLoop) = undefined;
    try exec.init_in_place(gpa, &loop, io, .{ .concurrent_limit_max = 2 });
    defer {
        exec.shutdown();
        exec.deinit(gpa);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try temp_root(&tmp);
    defer gpa.free(root);

    var probe: Probe = .{ .tracker = &tracker, .expect_a = "made.txt" };
    var event: FsEvent = undefined;
    event.init_in_place(Probe.callback, Probe.close, &probe);
    try loop.register_handle(&event.handle, false);
    var buffer: [4096]u8 align(4) = undefined;
    try loop.fs_event_start(&event, &exec, root, &buffer, .{});
    try support.wait_for(tempus.WindowsLoop, &loop, io, &event, event_started, timeout_ns);
    try tmp.dir.writeFile(io, .{ .sub_path = "made.txt", .data = "data" });
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, Probe.observed_a, timeout_ns);
    try std.testing.expectEqual(@as(u8, @backingInt(tempus.LoopPhase.completions)), probe.phase);
    try std.testing.expect(probe.saw_create);

    try loop.close_handle(&event.handle);
    probe.close_target = 1;
    try support.wait_for(tempus.WindowsLoop, &loop, io, &probe, Probe.closes_reached, timeout_ns);
    try std.testing.expectEqual(@as(u32, 0), loop.backend.active_count());
    try std.testing.expect(!loop.alive());
}

test "Filesystem event live: windows directory delivery and close drain" {
    if (comptime platform.is_windows) try run_windows_live();
}

test "Filesystem event live: linux epoll file delete revokes once" {
    if (comptime platform.is_linux) try audit_cases.run_linux_file_delete(.force_epoll);
}

test "Filesystem event live: linux io_uring file delete revokes once" {
    if (comptime platform.is_linux) try audit_cases.run_linux_file_delete(.force_io_uring);
}
