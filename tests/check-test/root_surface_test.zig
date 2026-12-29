const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");

const max_scan_depth = 16;

const max_source_bytes = 1 << 20;

fn is_in_error_set(name: []const u8) bool {
    const names = @typeInfo(tempus.Error).error_set.error_names.?;
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}

fn has_test_token(source: [:0]const u8) bool {
    var tokenizer = std.zig.Tokenizer.init(source);
    // Tokenizer iteration is bounded by the finite source and returns at eof.
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) return false;
        if (token.tag == .keyword_test) return true;
    }
}

fn file_has_test_block(io: std.Io, dir: std.Io.Dir, name: []const u8) !bool {
    if (!std.mem.endsWith(u8, name, ".zig")) return false;
    const source = try dir.readFileAllocOptions(
        io,
        name,
        std.testing.allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer std.testing.allocator.free(source);
    return has_test_token(source);
}

fn scan_source_tree(
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    depth: usize,
    offender: *?[]u8,
) !void {
    if (depth > max_scan_depth) return error.SourceTreeTooDeep;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const path = try std.fs.path.join(std.testing.allocator, &.{ prefix, entry.name });
        defer std.testing.allocator.free(path);
        if (entry.kind == .file) {
            if (try file_has_test_block(io, dir, entry.name)) {
                offender.* = try std.testing.allocator.dupe(u8, path);
                return;
            }
            continue;
        }
        if (entry.kind != .directory) continue;
        var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
        defer sub.close(io);
        try scan_source_tree(io, sub, path, depth + 1, offender);
        if (offender.* != null) return;
    }
}

fn validate_manifest(manifest: [:0]const u8) !void {
    const Manifest = struct {
        name: enum { tempus },
        version: []const u8,
        fingerprint: u64,
        minimum_zig_version: []const u8,
        dependencies: struct {},
        paths: []const []const u8,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(Manifest, .{
        .gpa = std.testing.allocator,
        .arena = arena_state.allocator(),
        .source = manifest,
        .diagnostics = &diagnostics,
    });
    if (!std.mem.eql(u8, parsed.minimum_zig_version, "0.17.1")) {
        return error.WrongMinimumZigVersion;
    }
}

test "Root surface: re-exports the M0 error surface with explicit types" {
    try std.testing.expect(@hasDecl(tempus, "errors"));
    try std.testing.expect(@hasDecl(tempus, "Error"));
    try std.testing.expect(@hasDecl(tempus, "Failure"));
    try std.testing.expect(@hasDecl(tempus, "MapHook"));
    try std.testing.expect(@hasDecl(tempus, "OsDomain"));
    try std.testing.expect(@hasDecl(tempus, "Progress"));
    try std.testing.expect(@hasDecl(tempus, "RawOsCode"));
    try std.testing.expect(@hasDecl(tempus, "Result"));
    try std.testing.expect(@hasDecl(tempus, "map_os"));

    try std.testing.expect(tempus.Error == tempus.errors.Error);
    try std.testing.expect(tempus.Failure == tempus.errors.Failure);
    try std.testing.expect(tempus.MapHook == tempus.errors.MapHook);
    try std.testing.expect(tempus.OsDomain == tempus.errors.OsDomain);
    try std.testing.expect(tempus.Progress == tempus.errors.Progress);
    try std.testing.expect(tempus.RawOsCode == tempus.errors.RawOsCode);
    try std.testing.expect(tempus.Result == tempus.errors.Result);
}

test "Root surface: re-exports handle lifecycle types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "handle"));
    try std.testing.expect(@hasDecl(tempus, "Handle"));
    try std.testing.expect(@hasDecl(tempus, "HandleKind"));
    try std.testing.expect(@hasDecl(tempus, "HandleState"));
    try std.testing.expect(@hasDecl(tempus, "HandleFlags"));
    try std.testing.expect(@hasDecl(tempus, "HandleSlotId"));
    try std.testing.expect(@hasDecl(tempus, "HandleHotRecord"));
    try std.testing.expect(@hasDecl(tempus, "HandleEffect"));
    try std.testing.expect(@hasDecl(tempus, "HandleEffectSet"));
    try std.testing.expect(@hasDecl(tempus, "HandleTransition"));
    try std.testing.expect(@hasDecl(tempus, "HandleCloseCallback"));
    try std.testing.expect(@hasDecl(tempus, "HandleReleaseCallback"));

    try std.testing.expect(tempus.Handle == tempus.handle.Handle);
    try std.testing.expect(tempus.HandleKind == tempus.handle.HandleKind);
    try std.testing.expect(tempus.HandleState == tempus.handle.State);
    try std.testing.expect(tempus.HandleFlags == tempus.handle.Flags);
    try std.testing.expect(tempus.HandleSlotId == tempus.handle.SlotId);
    try std.testing.expect(tempus.HandleHotRecord == tempus.handle.HotRecord);
    try std.testing.expect(tempus.HandleEffect == tempus.handle.Effect);
    try std.testing.expect(tempus.HandleEffectSet == tempus.handle.EffectSet);
    try std.testing.expect(tempus.HandleTransition == tempus.handle.Transition);
    try std.testing.expect(tempus.HandleCloseCallback == tempus.handle.CloseCallback);
    try std.testing.expect(tempus.HandleReleaseCallback == tempus.handle.ReleaseCallback);
}

test "Root surface: re-exports request lifecycle types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "request"));
    try std.testing.expect(@hasDecl(tempus, "Request"));
    try std.testing.expect(@hasDecl(tempus, "RequestState"));
    try std.testing.expect(@hasDecl(tempus, "RequestCancelOutcome"));
    try std.testing.expect(@hasDecl(tempus, "RequestFlags"));
    try std.testing.expect(@hasDecl(tempus, "RequestControl"));
    try std.testing.expect(@hasDecl(tempus, "RequestHotRecord"));
    try std.testing.expect(@hasDecl(tempus, "RequestEffect"));
    try std.testing.expect(@hasDecl(tempus, "RequestEffectSet"));
    try std.testing.expect(@hasDecl(tempus, "RequestTransition"));
    try std.testing.expect(@hasDecl(tempus, "RequestCancelTransition"));
    try std.testing.expect(@hasDecl(tempus, "RequestCallback"));

    try std.testing.expect(tempus.Request == tempus.request.Request);
    try std.testing.expect(tempus.RequestState == tempus.request.State);
    try std.testing.expect(tempus.RequestCancelOutcome == tempus.request.CancelOutcome);
    try std.testing.expect(tempus.RequestFlags == tempus.request.Flags);
    try std.testing.expect(tempus.RequestControl == tempus.request.Control);
    try std.testing.expect(tempus.RequestHotRecord == tempus.request.HotRecord);
    try std.testing.expect(tempus.RequestEffect == tempus.request.Effect);
    try std.testing.expect(tempus.RequestEffectSet == tempus.request.EffectSet);
    try std.testing.expect(tempus.RequestTransition == tempus.request.Transition);
    try std.testing.expect(tempus.RequestCancelTransition == tempus.request.CancelTransition);
    try std.testing.expect(tempus.RequestCallback == tempus.request.Callback);
}

test "Root surface: re-exports completion queue types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "completion"));
    try std.testing.expect(@hasDecl(tempus, "CompletionBatch"));
    try std.testing.expect(@hasDecl(tempus, "CompletionQueue"));

    try std.testing.expect(tempus.CompletionBatch == tempus.completion.Batch);
    try std.testing.expect(tempus.CompletionQueue == tempus.completion.CompletionQueue);
}

test "Root surface: re-exports timer scheduler types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "timer"));
    try std.testing.expect(@hasDecl(tempus, "Timer"));
    try std.testing.expect(@hasDecl(tempus, "TimerCallback"));
    try std.testing.expect(@hasDecl(tempus, "TimerEffect"));
    try std.testing.expect(@hasDecl(tempus, "TimerEffectSet"));
    try std.testing.expect(@hasDecl(tempus, "TimerHotEntry"));
    try std.testing.expect(@hasDecl(tempus, "TimerArmTransition"));
    try std.testing.expect(@hasDecl(tempus, "TimerFireTransition"));
    try std.testing.expect(@hasDecl(tempus, "TimerDisarmTransition"));
    try std.testing.expect(@hasDecl(tempus, "TimerHeap"));

    try std.testing.expect(tempus.Timer == tempus.timer.Timer);
    try std.testing.expect(tempus.TimerCallback == tempus.timer.Callback);
    try std.testing.expect(tempus.TimerEffect == tempus.timer.Effect);
    try std.testing.expect(tempus.TimerEffectSet == tempus.timer.EffectSet);
    try std.testing.expect(tempus.TimerHotEntry == tempus.timer.HotEntry);
    try std.testing.expect(tempus.TimerArmTransition == tempus.timer.ArmTransition);
    try std.testing.expect(tempus.TimerFireTransition == tempus.timer.FireTransition);
    try std.testing.expect(tempus.TimerDisarmTransition == tempus.timer.DisarmTransition);
    try std.testing.expect(tempus.TimerHeap == tempus.timer.TimerHeap);
}

test "Root surface: re-exports M5 observer and async types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "observers"));
    try std.testing.expect(@hasDecl(tempus, "async"));
    try std.testing.expect(@hasDecl(tempus, "Idle"));
    try std.testing.expect(@hasDecl(tempus, "Prepare"));
    try std.testing.expect(@hasDecl(tempus, "Check"));
    try std.testing.expect(@hasDecl(tempus, "Poll"));
    try std.testing.expect(@hasDecl(tempus, "PollCallback"));
    try std.testing.expect(@hasDecl(tempus, "PollEvent"));
    try std.testing.expect(@hasDecl(tempus, "IdleCallback"));
    try std.testing.expect(@hasDecl(tempus, "PrepareCallback"));
    try std.testing.expect(@hasDecl(tempus, "CheckCallback"));
    try std.testing.expect(@hasDecl(tempus, "PollTokenFlag"));
    try std.testing.expect(@hasDecl(tempus, "Async"));
    try std.testing.expect(@hasDecl(tempus, "AsyncCallback"));
    try std.testing.expect(@hasDecl(tempus, "AsyncState"));
    try std.testing.expect(@hasDecl(tempus, "AsyncWakeFn"));

    try std.testing.expect(tempus.Idle == tempus.observers.Idle);
    try std.testing.expect(tempus.Prepare == tempus.observers.Prepare);
    try std.testing.expect(tempus.Check == tempus.observers.Check);
    try std.testing.expect(tempus.Poll == tempus.observers.Poll);
    try std.testing.expect(tempus.PollCallback == tempus.observers.PollCallback);
    try std.testing.expect(tempus.PollEvent == tempus.observers.PollEvent);
    try std.testing.expect(tempus.IdleCallback == tempus.observers.Idle.Callback);
    try std.testing.expect(tempus.PrepareCallback == tempus.observers.Prepare.Callback);
    try std.testing.expect(tempus.CheckCallback == tempus.observers.Check.Callback);
    try std.testing.expectEqual(tempus.observers.token_flag, tempus.PollTokenFlag);
    try std.testing.expect(tempus.Async == tempus.async.Async);
    try std.testing.expect(tempus.AsyncCallback == tempus.async.Callback);
    try std.testing.expect(tempus.AsyncState == tempus.async.State);
    try std.testing.expect(tempus.AsyncWakeFn == tempus.async.WakeFn);
}

test "Root surface: re-exports work request types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "work"));
    try std.testing.expect(@hasDecl(tempus, "Work"));
    try std.testing.expect(@hasDecl(tempus, "WorkFn"));
    try std.testing.expect(@hasDecl(tempus, "WorkCallback"));
    try std.testing.expect(@hasDecl(tempus, "WorkState"));
    try std.testing.expect(@hasDecl(tempus, "WorkCancelOutcome"));

    try std.testing.expect(tempus.Work == tempus.work.Work);
    try std.testing.expect(tempus.WorkFn == tempus.work.WorkFn);
    try std.testing.expect(tempus.WorkCallback == tempus.work.Callback);
    try std.testing.expect(tempus.WorkState == tempus.work.State);
    try std.testing.expect(tempus.WorkCancelOutcome == tempus.work.CancelOutcome);
    try std.testing.expect(tempus.WorkState == tempus.RequestState);
    try std.testing.expect(tempus.WorkCancelOutcome == tempus.RequestCancelOutcome);
}

test "Root surface: re-exports loop types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "loop"));
    try std.testing.expect(@hasDecl(tempus, "LoopType"));
    try std.testing.expect(@hasDecl(tempus, "LoopConfig"));
    try std.testing.expect(@hasDecl(tempus, "LoopPhase"));
    try std.testing.expect(@hasDecl(tempus, "LoopPhaseHook"));
    try std.testing.expect(@hasDecl(tempus, "HandleWalk"));
    try std.testing.expect(@hasDecl(tempus, "LinuxLoop"));
    try std.testing.expect(@hasDecl(tempus, "KqueueLoop"));
    try std.testing.expect(@hasDecl(tempus, "WindowsLoop"));

    try std.testing.expect(tempus.LoopType == tempus.loop.LoopType);
    try std.testing.expect(tempus.LoopConfig == tempus.loop.Config);
    try std.testing.expect(tempus.LoopPhase == tempus.loop.Phase);
    try std.testing.expect(tempus.LoopPhaseHook == tempus.loop.PhaseHook);
    try std.testing.expect(tempus.HandleWalk == tempus.loop.HandleWalk);
    try std.testing.expect(tempus.LinuxLoop == tempus.platform.LinuxLoop);
    try std.testing.expect(tempus.KqueueLoop == tempus.platform.KqueueLoop);
    try std.testing.expect(tempus.WindowsLoop == tempus.platform.WindowsLoop);
    if (comptime builtin.target.os.tag == .linux) {
        try std.testing.expect(tempus.LinuxLoop != void);
        try std.testing.expect(
            tempus.LinuxLoop == tempus.LoopType(tempus.platform.linux.Backend, tempus.platform.posix.MonotonicClock),
        );
    } else {
        try std.testing.expect(tempus.LinuxLoop == void);
    }
    if (comptime tempus.platform.is_kqueue) {
        try std.testing.expect(tempus.KqueueLoop != void);
        try std.testing.expect(
            tempus.KqueueLoop == tempus.LoopType(tempus.platform.kqueue.Backend, tempus.platform.posix.MonotonicClock),
        );
    } else {
        try std.testing.expect(tempus.KqueueLoop == void);
    }
    if (comptime tempus.platform.is_windows) {
        try std.testing.expect(tempus.WindowsLoop != void);
        try std.testing.expect(
            tempus.WindowsLoop == tempus.LoopType(
                tempus.platform.windows.Backend,
                tempus.platform.windows.MonotonicClock,
            ),
        );
    } else {
        try std.testing.expect(tempus.WindowsLoop == void);
    }
}

test "Root surface: re-exports executor types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "executor"));
    try std.testing.expect(@hasDecl(tempus, "ExecutorType"));
    try std.testing.expect(@hasDecl(tempus, "ExecutorConfig"));
    try std.testing.expect(@hasDecl(tempus, "ExecutorLifecycle"));
    try std.testing.expect(@hasDecl(tempus, "ExecutorSlotState"));
    try std.testing.expect(@hasDecl(tempus, "LinuxExecutor"));
    try std.testing.expect(@hasDecl(tempus, "KqueueExecutor"));
    try std.testing.expect(@hasDecl(tempus, "WindowsExecutor"));

    try std.testing.expect(tempus.ExecutorType == tempus.executor.ExecutorType);
    try std.testing.expect(tempus.ExecutorConfig == tempus.executor.Config);
    try std.testing.expect(tempus.ExecutorLifecycle == tempus.executor.Lifecycle);
    try std.testing.expect(tempus.ExecutorSlotState == tempus.executor.SlotState);
    try std.testing.expect(tempus.LinuxExecutor == tempus.platform.LinuxExecutor);
    try std.testing.expect(tempus.KqueueExecutor == tempus.platform.KqueueExecutor);
    try std.testing.expect(tempus.WindowsExecutor == tempus.platform.WindowsExecutor);
    if (comptime builtin.target.os.tag == .linux) {
        try std.testing.expect(tempus.LinuxExecutor != void);
        try std.testing.expect(tempus.LinuxExecutor == tempus.ExecutorType(tempus.LinuxLoop));
    } else {
        try std.testing.expect(tempus.LinuxExecutor == void);
    }
    if (comptime tempus.platform.is_kqueue) {
        try std.testing.expect(tempus.KqueueExecutor != void);
        try std.testing.expect(tempus.KqueueExecutor == tempus.ExecutorType(tempus.KqueueLoop));
    } else {
        try std.testing.expect(tempus.KqueueExecutor == void);
    }
    if (comptime tempus.platform.is_windows) {
        try std.testing.expect(tempus.WindowsExecutor != void);
        try std.testing.expect(tempus.WindowsExecutor == tempus.ExecutorType(tempus.WindowsLoop));
    } else {
        try std.testing.expect(tempus.WindowsExecutor == void);
    }
}

test "Root surface: re-exports platform contract with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "platform"));
    try std.testing.expect(@hasDecl(tempus, "Interest"));
    try std.testing.expect(@hasDecl(tempus, "ReadyEvent"));
    try std.testing.expect(@hasDecl(tempus, "ReadyFlags"));
    try std.testing.expect(@hasDecl(tempus, "BackendKind"));
    try std.testing.expect(@hasDecl(tempus, "LinuxBackendPreference"));
    try std.testing.expect(@hasDecl(tempus, "RingCapabilities"));
    try std.testing.expect(@hasDecl(tempus, "RingSetupStatus"));
    try std.testing.expect(@hasDecl(tempus, "UserDataTag"));
    try std.testing.expect(@hasDecl(tempus, "UserData"));
    try std.testing.expect(@hasDecl(tempus, "decide_linux_backend"));
    try std.testing.expect(@hasDecl(tempus, "validate_backend"));

    try std.testing.expect(tempus.Interest == tempus.platform.contract.Interest);
    try std.testing.expect(tempus.ReadyEvent == tempus.platform.contract.ReadyEvent);
    try std.testing.expect(tempus.ReadyFlags == tempus.platform.contract.ReadyFlags);
    try std.testing.expect(tempus.BackendKind == tempus.platform.contract.BackendKind);
    try std.testing.expect(tempus.LinuxBackendPreference == tempus.platform.contract.LinuxBackendPreference);
    try std.testing.expect(tempus.RingCapabilities == tempus.platform.contract.RingCapabilities);
    try std.testing.expect(tempus.RingSetupStatus == tempus.platform.contract.RingSetupStatus);
    try std.testing.expect(tempus.UserDataTag == tempus.platform.contract.UserDataTag);
    try std.testing.expect(tempus.UserData == tempus.platform.contract.UserData);

    try std.testing.expect(@hasDecl(tempus.platform, "contract"));
    try std.testing.expect(@hasDecl(tempus.platform, "posix"));
    try std.testing.expect(@hasDecl(tempus.platform, "fs"));
    try std.testing.expect(@hasDecl(tempus.platform, "LinuxFs"));
    try std.testing.expect(@hasDecl(tempus.platform, "KqueueFs"));
    try std.testing.expect(@hasDecl(tempus.platform, "WindowsFs"));
    try std.testing.expect(@hasDecl(tempus.platform, "LinuxLoop"));
    try std.testing.expect(@hasDecl(tempus.platform, "KqueueLoop"));
    try std.testing.expect(@hasDecl(tempus.platform, "WindowsLoop"));
    try std.testing.expect(@hasDecl(tempus.platform, "is_posix"));
    try std.testing.expect(@hasDecl(tempus.platform, "is_linux"));
    try std.testing.expect(@hasDecl(tempus.platform, "is_kqueue"));
    try std.testing.expect(@hasDecl(tempus.platform, "is_macos"));
    try std.testing.expect(@hasDecl(tempus.platform, "is_windows"));
    try std.testing.expect(@hasDecl(tempus.platform, "kqueue"));
    try std.testing.expect(@hasDecl(tempus.platform, "windows"));
    try std.testing.expectEqual(builtin.target.os.tag == .linux, tempus.platform.is_linux);
    try std.testing.expectEqual(builtin.target.os.tag == .macos, tempus.platform.is_macos);
    try std.testing.expectEqual(builtin.target.os.tag == .windows, tempus.platform.is_windows);
    const expects_kqueue = switch (builtin.target.os.tag) {
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
        else => false,
    };
    try std.testing.expectEqual(expects_kqueue, tempus.platform.is_kqueue);
    try std.testing.expectEqual(tempus.platform.posix.is_posix, tempus.platform.is_posix);
    if (builtin.target.os.tag == .linux) {
        try std.testing.expect(tempus.platform.epoll != void);
        try std.testing.expect(tempus.platform.linux != void);
    } else {
        try std.testing.expect(tempus.platform.epoll == void);
        try std.testing.expect(tempus.platform.linux == void);
    }
    if (comptime expects_kqueue) {
        try std.testing.expect(tempus.platform.kqueue != void);
    } else {
        try std.testing.expect(tempus.platform.kqueue == void);
    }
    if (comptime builtin.target.os.tag == .windows) {
        try std.testing.expect(tempus.platform.windows != void);
    } else {
        try std.testing.expect(tempus.platform.windows == void);
    }
}

test "Root surface: re-exports M7 UDP types with explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "udp"));
    try std.testing.expect(@hasDecl(tempus, "UdpConfig"));
    try std.testing.expect(@hasDecl(tempus, "UdpEndpoint"));
    try std.testing.expect(@hasDecl(tempus, "UdpState"));
    try std.testing.expect(@hasDecl(tempus, "UdpSocketType"));
    try std.testing.expect(@hasDecl(tempus, "UdpSendRequest"));
    try std.testing.expect(@hasDecl(tempus, "UdpReceiveRequest"));
    try std.testing.expect(tempus.UdpConfig == tempus.udp.Config);
    try std.testing.expect(tempus.UdpEndpoint == tempus.udp.Endpoint);
    try std.testing.expect(tempus.UdpState == tempus.udp.State);
    try std.testing.expect(tempus.UdpSocketType == tempus.udp.SocketType);
    try std.testing.expect(tempus.UdpSendRequest == tempus.udp.SendRequest);
    try std.testing.expect(tempus.UdpReceiveRequest == tempus.udp.ReceiveRequest);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.UdpSendRequest, "request"));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.UdpReceiveRequest, "request"));
}
test "Root surface: ReadyFlags layout and ReadyEvent flag helpers round-trip" {
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(tempus.ReadyFlags));
    try std.testing.expectEqual(@as(u8, 0), @backingInt(tempus.ReadyFlags{}));
    const flags: tempus.ReadyFlags = .{
        .canceled = true,
        .more = true,
        .buffer_selected = true,
        .datagram_truncated = true,
    };
    try std.testing.expectEqual(@as(u8, 0b0000_1111), @backingInt(flags));
    var event: tempus.ReadyEvent = .{ .token = 0x1122_3344_5566_7788 };
    try std.testing.expectEqual(@as(u8, 0), @backingInt(event.get_flags()));
    event.set_flags(flags);
    try std.testing.expectEqual(@as(u8, 0b0000_1111), event.flags);
    const restored = event.get_flags();
    try std.testing.expect(restored.canceled);
    try std.testing.expect(restored.more);
    try std.testing.expect(restored.buffer_selected);
    try std.testing.expect(restored.datagram_truncated);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(tempus.ReadyEvent));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(tempus.ReadyEvent));
    try std.testing.expectEqual(@as(usize, 9), @offsetOf(tempus.ReadyEvent, "flags"));
}
test "Root surface: error taxonomy includes distinct planned outcomes" {
    const required = [_][]const u8{
        "Canceled",
        "EndOfStream",
        "Timeout",
        "Busy",
        "QueueFull",
        "BufferTooSmall",
        "NotSupported",
        "InvalidArgument",
        "Closing",
        "ConcurrencyUnavailable",
        "Os",
    };
    for (required) |name| {
        try std.testing.expect(is_in_error_set(name));
    }
    try std.testing.expect(@as(anyerror, error.Canceled) != @as(anyerror, error.EndOfStream));
    try std.testing.expect(@as(anyerror, error.Timeout) != @as(anyerror, error.EndOfStream));
}
test "Root surface: re-exports M8 pipe and TTY modules and explicit aliases" {
    try std.testing.expect(@hasDecl(tempus, "pipe"));
    try std.testing.expect(@hasDecl(tempus, "tty"));
    try std.testing.expect(@hasDecl(tempus, "PipeStreamType"));
    try std.testing.expect(@hasDecl(tempus, "PipeHandle"));
    try std.testing.expect(@hasDecl(tempus, "PipeKind"));
    try std.testing.expect(@hasDecl(tempus, "TtyStreamType"));
    try std.testing.expect(@hasDecl(tempus, "TtyHandle"));
    try std.testing.expect(@hasDecl(tempus, "TtyMode"));
    try std.testing.expect(@hasDecl(tempus, "TtyCapabilities"));
    try std.testing.expect(tempus.PipeHandle == tempus.platform.pipe.Handle);
    try std.testing.expect(tempus.TtyMode == tempus.platform.tty.Mode);
    try std.testing.expect(tempus.PipeStreamType == tempus.pipe.StreamType);
    try std.testing.expect(tempus.TtyStreamType == tempus.tty.StreamType);
    try std.testing.expect(@hasDecl(tempus.platform, "tty"));
}
test "Root surface: re-exports filesystem baseline types and loop aliases" {
    try std.testing.expect(@hasDecl(tempus, "fs"));
    try std.testing.expect(@hasDecl(tempus, "FsType"));
    try std.testing.expect(@hasDecl(tempus, "FsRequest"));
    try std.testing.expect(@hasDecl(tempus, "FsCallback"));
    try std.testing.expect(@hasDecl(tempus, "FsOp"));
    try std.testing.expect(@hasDecl(tempus, "FsPlan"));
    try std.testing.expect(@hasDecl(tempus, "FsFile"));
    try std.testing.expect(@hasDecl(tempus, "FsStat"));
    try std.testing.expect(@hasDecl(tempus, "FsFileKind"));
    try std.testing.expect(@hasDecl(tempus, "FsOpenOptions"));
    try std.testing.expect(@hasDecl(tempus, "FsAccessOptions"));
    try std.testing.expect(@hasDecl(tempus, "FsTimespec"));
    try std.testing.expect(@hasDecl(tempus, "FsTimestamps"));
    try std.testing.expect(@hasDecl(tempus, "FsPoll"));
    try std.testing.expect(@hasDecl(tempus, "FsPollCallback"));
    try std.testing.expect(@hasDecl(tempus, "FsPollEvent"));
    try std.testing.expect(@hasDecl(tempus, "LinuxFs"));
    try std.testing.expect(@hasDecl(tempus, "KqueueFs"));
    try std.testing.expect(@hasDecl(tempus, "WindowsFs"));
    try std.testing.expect(tempus.FsType == tempus.fs.FsType);
    try std.testing.expect(tempus.FsRequest == tempus.fs.Request);
    try std.testing.expect(tempus.FsFile == tempus.fs.File);
    try std.testing.expect(tempus.FsStat == tempus.fs.Stat);
    try std.testing.expect(tempus.FsFileKind == tempus.fs.FileKind);
    try std.testing.expect(tempus.FsPoll == tempus.fs.FsPoll);
    try std.testing.expect(tempus.FsPollCallback == tempus.fs.FsPollCallback);
    try std.testing.expect(tempus.FsPollEvent == tempus.fs.FsPollEvent);
    try std.testing.expect(@hasDecl(tempus, "fs_event"));
    try std.testing.expect(@hasDecl(tempus, "FsEvent"));
    try std.testing.expect(@hasDecl(tempus, "FsEventCallback"));
    try std.testing.expect(@hasDecl(tempus, "FsEventFlags"));
    try std.testing.expect(@hasDecl(tempus, "FsEventEvent"));
    try std.testing.expect(@hasDecl(tempus, "FsEventOptions"));
    try std.testing.expect(@hasDecl(tempus, "FsEventCapabilities"));
    try std.testing.expect(tempus.FsEvent == tempus.fs.FsEvent);
    try std.testing.expect(tempus.FsEventCallback == tempus.fs.FsEventCallback);
    try std.testing.expect(tempus.FsEventFlags == tempus.fs.FsEventFlags);
    try std.testing.expect(tempus.FsEventEvent == tempus.fs.FsEventEvent);
    try std.testing.expect(tempus.FsEventOptions == tempus.fs.FsEventOptions);
    try std.testing.expect(tempus.FsEventCapabilities == tempus.fs.FsEventCapabilities);
    try std.testing.expect(tempus.FsPoll == tempus.observers.FsPoll);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.FsPoll, "handle"));
    try std.testing.expect(tempus.LinuxFs == tempus.platform.LinuxFs);
    try std.testing.expect(tempus.KqueueFs == tempus.platform.KqueueFs);
    try std.testing.expect(tempus.WindowsFs == tempus.platform.WindowsFs);
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(tempus.FsRequest, "work"));
}
test "Manifest: build.zig.zon declares no third-party dependencies" {
    const io = std.testing.io;
    const manifest = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        "build.zig.zon",
        std.testing.allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer std.testing.allocator.free(manifest);
    try validate_manifest(manifest);
}
test "Manifest: validation ignores comments and spacing and rejects path dependencies" {
    try validate_manifest(
        \\.{
        \\    // .url = "https://example.invalid/unused"
        \\    .name = .tempus,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0,
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies=.{ },
        \\    .paths = .{ "build.zig", "src" },
        \\}
    );
    try std.testing.expectError(error.ParseZon, validate_manifest(
        \\.{
        \\    .name = .tempus,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0,
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies = .{ .local = .{ .path = "deps/local" } },
        \\    .paths = .{ "build.zig", "src" },
        \\}
    ));
    try std.testing.expectError(error.ParseZon, validate_manifest(
        \\.{
        \\    .name = .tempus,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0,
        \\    .minimum_zig_version = "0.17.1",
        \\    .dependencies = .{
        \\        .remote = .{
        \\            .url = "https://example.invalid/dep.tar.gz",
        \\            .hash = "x",
        \\        },
        \\    },
        \\    .paths = .{ "build.zig", "src" },
        \\}
    ));
}
test "Manifest: validation requires minimum_zig_version 0.17.1" {
    try std.testing.expectError(error.WrongMinimumZigVersion, validate_manifest(
        \\.{
        \\    .name = .tempus,
        \\    .version = "0.0.0",
        \\    .fingerprint = 0,
        \\    .minimum_zig_version = "0.17.0",
        \\    .dependencies = .{},
        \\    .paths = .{ "build.zig", "src" },
        \\}
    ));
}
test "Library sources: contain no test blocks" {
    const io = std.testing.io;
    var src_dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer src_dir.close(io);
    var offender: ?[]u8 = null;
    defer if (offender) |path| std.testing.allocator.free(path);
    try scan_source_tree(io, src_dir, "src", 0, &offender);
    if (offender) |path| {
        std.debug.print("library source contains a test block: {s}\n", .{path});
        return error.LibraryTestBlock;
    }
}
