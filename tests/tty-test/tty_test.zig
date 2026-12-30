const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
const platform_tty = platform.tty;
const posix = platform.posix;
const Loop = if (platform.is_linux)
    tempus.LinuxLoop
else if (platform.is_kqueue)
    tempus.KqueueLoop
else if (platform.is_windows)
    tempus.WindowsLoop
else
    void;
const Stream = if (Loop == void) void else tempus.tty.StreamType(Loop);
const Handle = tempus.tty.Handle;
const Mode = tempus.tty.Mode;
const WindowSize = tempus.tty.WindowSize;
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;
const win = std.os.windows;
const DWORD = win.DWORD;
const HANDLE = win.HANDLE;

fn init_loop(loop: *Loop, force_epoll: bool) !void {
    const config: tempus.LoopConfig = .{
        .handle_capacity_max = 32,
        .completion_capacity_max = 64,
        .stream_op_capacity_max = 32,
        .poll_event_batch_max = 64,
        .completion_batch_max = 32,
    };
    if (comptime platform.is_linux) {
        if (force_epoll) {
            try loop.init_in_place_with_backend_config(
                gpa,
                posix.MonotonicClock{},
                .{ .preference = .force_epoll },
                config,
            );
            return;
        }
        try loop.init_in_place(gpa, posix.MonotonicClock{}, config);
    } else if (comptime platform.is_kqueue) {
        try loop.init_in_place(gpa, posix.MonotonicClock{}, config);
    } else if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, config);
    }
}

fn wait(
    loop: *Loop,
    comptime Context: type,
    context: *Context,
    comptime predicate: fn (*Context) bool,
) !void {
    return support.wait_for(Loop, loop, io, context, predicate, support.io_wait_timeout_ns);
}

fn expect_failure(result: Result, kind: tempus.Error) !tempus.Failure {
    return switch (result) {
        .failure => |failure| blk: {
            try std.testing.expectEqual(kind, failure.kind);
            break :blk failure;
        },
        .progress => error.ExpectedFailure,
    };
}

fn expect_progress(result: Result, amount: u64) !void {
    switch (result) {
        .progress => |progress| try std.testing.expectEqual(amount, progress.amount),
        .failure => return error.ExpectedProgress,
    }
}

const StreamCtx = struct {
    stream: *Stream,
    read_results: [4]?Result = @splat(null),
    read_canceled: [4]bool = @splat(false),
    read_calls: usize = 0,
    write_results: [4]?Result = @splat(null),
    write_calls: usize = 0,
    shutdown_calls: usize = 0,
    close_calls: usize = 0,
    handle_valid_at_close: bool = true,

    fn on_read(req: *Stream.ReadRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_results[self.read_calls] = req.result();
        self.read_canceled[self.read_calls] = req.is_canceled();
        self.read_calls += 1;
    }

    fn on_write(req: *Stream.WriteRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        self.write_results[self.write_calls] = req.result();
        self.write_calls += 1;
    }

    fn on_shutdown(req: *Stream.ShutdownRequest) void {
        const self: *StreamCtx = @ptrCast(@alignCast(req.userdata.?));
        self.shutdown_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *StreamCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
        self.handle_valid_at_close = self.stream.core.transport.handle.is_valid();
    }
};

fn pty_scenario(force_epoll: bool) !void {
    var loop: Loop = undefined;
    try init_loop(&loop, force_epoll);
    defer loop.deinit(gpa);

    var pty = try tempus.tty.open_pty();
    defer pty.close();
    const slave_fd = posix.Fd{ .value = @intCast(pty.slave.raw()) };
    const master_fd = posix.Fd{ .value = @intCast(pty.master.raw()) };

    const caps = try platform.tty.capabilities(pty.slave);
    try std.testing.expect(caps.terminal);
    try std.testing.expect(caps.async_stream);
    try std.testing.expect(caps.mode_control);
    try std.testing.expect(caps.window_size_query);
    try std.testing.expectEqual(!@hasDecl(std.c.T, "IOCSWINSZ"), !caps.window_size_resize);
    try std.testing.expect(!caps.shutdown);

    var tty: Stream = undefined;
    var ctx: StreamCtx = .{ .stream = &tty };
    try tty.init_adopted_in_place(&loop, io, pty.slave, .{}, StreamCtx.on_close, &ctx);
    pty.slave = .invalid;
    try tty.start(true);
    try std.testing.expect(tty.capabilities().terminal);
    try std.testing.expect(tty.capabilities().async_stream);

    try tty.set_mode(Mode.raw);
    const mode = try tty.mode();
    try std.testing.expect(!mode.echo);
    try std.testing.expect(!mode.canonical);
    try std.testing.expect(!mode.signal_chars);
    try std.testing.expect(!mode.output_processing);
    try tty.set_mode(.{ .echo = true, .canonical = true, .signal_chars = true, .output_processing = true });
    const cooked = try tty.mode();
    try std.testing.expect(cooked.echo);
    try std.testing.expect(cooked.canonical);
    try std.testing.expect(cooked.signal_chars);
    try std.testing.expect(cooked.output_processing);
    try tty.set_mode(Mode.raw);

    if (caps.window_size_resize) {
        try tty.set_window_size(.{ .rows = 24, .cols = 80 });
        const size = try tty.window_size();
        try std.testing.expectEqual(@as(u16, 24), size.rows);
        try std.testing.expectEqual(@as(u16, 80), size.cols);
    } else {
        try std.testing.expectError(error.NotSupported, tty.set_window_size(.{ .rows = 24, .cols = 80 }));
        _ = try tty.window_size();
    }

    var shutdown_req: Stream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(StreamCtx.on_shutdown, &ctx);
    try std.testing.expectError(error.NotSupported, tty.shutdown(&shutdown_req));
    try std.testing.expectEqual(tempus.RequestState.idle, shutdown_req.request.load_control_atomic().state);
    try std.testing.expectEqual(@as(usize, 0), ctx.shutdown_calls);

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(StreamCtx.on_read, &ctx);
    var buffer: [16]u8 = @splat(0);
    try tty.read(&read_req, &buffer);
    switch (try pty.master.write_now("ping")) {
        .progress => |amount| try std.testing.expectEqual(@as(usize, 4), amount),
        .end_of_stream, .would_block => return error.ExpectedMasterWrite,
        .failure => return error.ExpectedMasterWrite,
    }
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.read_calls >= 1;
        }
    }.ready);
    try expect_progress(ctx.read_results[0].?, 4);
    try std.testing.expectEqualStrings("ping", buffer[0..4]);

    var write_req: Stream.WriteRequest = undefined;
    write_req.init_in_place(StreamCtx.on_write, &ctx);
    try tty.write(&write_req, "pong");
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.write_calls >= 1;
        }
    }.ready);
    try expect_progress(ctx.write_results[0].?, 4);
    _ = try socket_pair.wait_fd(
        io,
        master_fd,
        std.posix.POLL.IN,
        socket_pair.wait_timeout_ns,
    );
    var master_buffer: [8]u8 = @splat(0);
    switch (try pty.master.read_now(&master_buffer)) {
        .progress => |amount| {
            try std.testing.expectEqual(@as(usize, 4), amount);
            try std.testing.expectEqualStrings("pong", master_buffer[0..4]);
        },
        .end_of_stream, .would_block => return error.ExpectedMasterRead,
        .failure => return error.ExpectedMasterRead,
    }

    var cancel_req: Stream.ReadRequest = undefined;
    cancel_req.init_in_place(StreamCtx.on_read, &ctx);
    var cancel_buffer: [4]u8 = @splat(0);
    try tty.read(&cancel_req, &cancel_buffer);
    try std.testing.expectEqual(
        tempus.RequestCancelOutcome.accepted,
        try tty.cancel(&cancel_req.request),
    );
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.read_calls >= 2;
        }
    }.ready);
    try std.testing.expect(ctx.read_canceled[1]);
    const canceled = try expect_failure(ctx.read_results[1].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, canceled.os.domain);

    var drain_req: Stream.ReadRequest = undefined;
    drain_req.init_in_place(StreamCtx.on_read, &ctx);
    try tty.read(&drain_req, &cancel_buffer);
    try tty.close();
    try wait(&loop, StreamCtx, &ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.read_calls >= 3 and context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), ctx.close_calls);
    try std.testing.expect(ctx.read_canceled[2]);
    const drained = try expect_failure(ctx.read_results[2].?, error.Canceled);
    try std.testing.expectEqual(tempus.OsDomain.none, drained.os.domain);
    try std.testing.expect(!ctx.handle_valid_at_close);
    try socket_pair.expect_fd_closed(slave_fd);
    try std.testing.expect(!loop.alive());
    pty.master.close();
    try socket_pair.expect_fd_closed(master_fd);
}

test "TTY: POSIX terminal stream controls, read/write, cancel, and close drain" {
    if (comptime platform.is_posix and Loop != void) try pty_scenario(false);
}

test "TTY: forced epoll readiness performs terminal stream lifecycle" {
    if (comptime platform.is_linux and Loop != void) try pty_scenario(true);
}

fn non_terminal_scenario() !void {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    var ends = try tempus.pipe.create_pipe();
    defer ends.close();
    const caps = try platform.tty.capabilities(ends.read);
    try std.testing.expect(!caps.terminal);
    try std.testing.expect(!caps.async_stream);
    try std.testing.expect(!caps.mode_control);
    try std.testing.expect(!caps.window_size_query);
    try std.testing.expect(!caps.window_size_resize);
    try std.testing.expectError(error.NotSupported, platform.tty.query_mode(ends.read));
    try std.testing.expectError(error.NotSupported, platform.tty.set_mode(ends.read, Mode.raw));
    try std.testing.expectError(error.NotSupported, platform.tty.query_window_size(ends.read));
    try std.testing.expectError(
        error.NotSupported,
        platform.tty.set_window_size(ends.read, .{ .rows = 24, .cols = 80 }),
    );

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    const Close = struct {
        fn noop(_: *tempus.Handle) void {}
    };
    var tty: Stream = undefined;
    try tty.init_in_place(&loop, io, .{}, Close.noop, null);
    try std.testing.expectError(error.NotSupported, tty.adopt(ends.read));
    const disabled: Mode = .{
        .echo = false,
        .canonical = false,
        .signal_chars = false,
        .output_processing = false,
    };
    try std.testing.expectEqual(Mode.raw.echo, disabled.echo);
    const window_size: WindowSize = .{ .rows = 0, .cols = 0 };
    try std.testing.expectEqual(@as(u16, 0), window_size.rows);
}

test "TTY: non-terminal descriptors report no capabilities and reject adoption" {
    if (comptime platform.is_posix and Loop != void) try non_terminal_scenario();
}

extern "kernel32" fn CreateNamedPipeA(
    name: [*:0]const u8,
    open_mode: DWORD,
    pipe_mode: DWORD,
    max_instances: DWORD,
    out_buffer: DWORD,
    in_buffer: DWORD,
    timeout: DWORD,
    attributes: ?*anyopaque,
) callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

fn open_named_pipe_handle(suffix: usize) !Handle {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    const file_flag_overlapped: DWORD = 0x4000_0000;
    const pipe_access_duplex: DWORD = 0x0000_0003;
    const file_flag_first_pipe_instance: DWORD = 0x0008_0000;

    var name_buffer: [128]u8 = @splat(0);
    const written = try std.fmt.bufPrint(
        name_buffer[0 .. name_buffer.len - 1],
        "\\\\.\\pipe\\tempus-tty-{d}-{d}",
        .{ win.GetCurrentProcessId(), suffix },
    );
    name_buffer[written.len] = 0;
    const name: [*:0]const u8 = @ptrCast(&name_buffer);
    const raw_pipe = CreateNamedPipeA(
        name,
        pipe_access_duplex | file_flag_overlapped | file_flag_first_pipe_instance,
        0,
        1,
        4096,
        4096,
        0,
        null,
    );
    try std.testing.expect(raw_pipe != win.INVALID_HANDLE_VALUE);
    errdefer _ = CloseHandle(raw_pipe);
    return Handle.from_raw(@intFromPtr(raw_pipe), .named_pipe);
}

fn windows_tty_scenario() !void {
    var named_pipe = try open_named_pipe_handle(0);
    defer named_pipe.close();
    const raw_pipe = @as(HANDLE, @ptrFromInt(named_pipe.raw()));
    const caps = try platform_tty.capabilities(named_pipe);
    try std.testing.expect(!caps.terminal);
    try std.testing.expect(!caps.async_stream);
    try std.testing.expect(!caps.mode_control);
    try std.testing.expect(!caps.window_size_query);
    try std.testing.expect(!caps.window_size_resize);
    try std.testing.expectError(error.NotSupported, platform_tty.query_mode(named_pipe));
    try std.testing.expectError(error.NotSupported, platform_tty.set_mode(named_pipe, Mode.raw));
    try std.testing.expectError(error.NotSupported, platform_tty.query_window_size(named_pipe));
    try std.testing.expectError(
        error.NotSupported,
        platform_tty.set_window_size(named_pipe, .{ .rows = 24, .cols = 80 }),
    );
    try std.testing.expectError(
        error.NotSupported,
        Handle.from_raw(@intFromPtr(raw_pipe), .console),
    );

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    const Close = struct {
        fn noop(_: *tempus.Handle) void {}
    };
    var disabled: Stream = undefined;
    try disabled.init_in_place(&loop, io, .{}, Close.noop, null);
    try std.testing.expectError(error.NotSupported, disabled.adopt(named_pipe));
}

test "TTY: Windows named pipe handles reject console controls without host console" {
    if (comptime platform.is_windows) try windows_tty_scenario();
}

const FakeConsoleInfo = struct {
    window: struct {
        top: i16 = 0,
        bottom: i16 = 0,
        left: i16 = 0,
        right: i16 = 0,
    } = .{},
};

const FakeConsole = struct {
    pub fn is_console(_: anytype) bool {
        return true;
    }

    pub fn get_console_mode(_: anytype) tempus.Error!u32 {
        return platform_tty.enable_line_input |
            platform_tty.enable_echo_input |
            platform_tty.enable_processed_output;
    }

    pub fn set_console_mode(_: anytype, _: u32) tempus.Error!void {}

    pub fn get_console_screen_buffer_info(_: anytype) tempus.Error!FakeConsoleInfo {
        return .{ .window = .{ .top = 0, .bottom = 23, .left = 0, .right = 79 } };
    }
};

const ConsoleSubstituteTty = struct {
    pub fn configure(_: Handle) tempus.Error!void {}

    pub fn capabilities(handle: Handle) tempus.Error!platform_tty.Capabilities {
        return platform_tty.capabilities_with(FakeConsole, handle);
    }

    pub fn query_mode(handle: Handle) tempus.Error!Mode {
        return platform_tty.query_mode_with(FakeConsole, handle);
    }

    pub fn set_mode(handle: Handle, mode: Mode) tempus.Error!void {
        return platform_tty.set_mode_with(FakeConsole, handle, mode);
    }

    pub fn query_window_size(handle: Handle) tempus.Error!WindowSize {
        return platform_tty.query_window_size_with(FakeConsole, handle);
    }

    pub fn set_window_size(handle: Handle, size: WindowSize) tempus.Error!void {
        return platform_tty.set_window_size(handle, size);
    }
};

fn console_test_context(comptime ConsoleStream: type) type {
    return struct {
        close_calls: usize = 0,

        pub fn on_read(_: *ConsoleStream.ReadRequest) void {}
        pub fn on_write(_: *ConsoleStream.WriteRequest) void {}
        pub fn on_shutdown(_: *ConsoleStream.ShutdownRequest) void {}

        pub fn on_close(h: *tempus.Handle) void {
            const self: *@This() = @ptrCast(@alignCast(h.userdata.?));
            self.close_calls += 1;
        }
    };
}

fn close_wait_ready(comptime Context: type) type {
    return struct {
        fn ready(context: *Context) bool {
            return context.close_calls >= 1;
        }
    };
}

fn windows_console_scenario() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    const ConsoleStream = tempus.tty.stream_type_with(Loop, ConsoleSubstituteTty);
    const ConsoleContext = console_test_context(ConsoleStream);

    var console_handle = try open_named_pipe_handle(1);
    defer console_handle.close();
    console_handle.kind = .console;

    const caps = try platform_tty.capabilities_with(FakeConsole, console_handle);
    try std.testing.expect(caps.terminal);
    try std.testing.expect(!caps.async_stream);
    try std.testing.expect(caps.mode_control);
    try std.testing.expect(caps.window_size_query);
    try std.testing.expect(!caps.window_size_resize);
    try std.testing.expect(!caps.shutdown);
    const mode = try platform_tty.query_mode_with(FakeConsole, console_handle);
    try std.testing.expect(!mode.echo);
    try std.testing.expect(!mode.canonical);
    try std.testing.expect(mode.output_processing);
    const window = try platform_tty.query_window_size_with(FakeConsole, console_handle);
    try std.testing.expectEqual(@as(u16, 24), window.rows);
    try std.testing.expectEqual(@as(u16, 80), window.cols);

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    var stream: ConsoleStream = undefined;
    var ctx: ConsoleContext = .{};
    try stream.init_adopted_in_place(&loop, io, console_handle, .{}, ConsoleContext.on_close, &ctx);
    console_handle = .invalid;
    try stream.start(true);
    const stream_caps = stream.capabilities();
    try std.testing.expect(stream_caps.terminal);
    try std.testing.expect(!stream_caps.async_stream);
    try std.testing.expectEqual(@as(u16, 24), (try stream.window_size()).rows);

    var buffer: [4]u8 = @splat(0);
    var read_req: ConsoleStream.ReadRequest = undefined;
    read_req.init_in_place(ConsoleContext.on_read, &ctx);
    try std.testing.expectError(error.NotSupported, stream.read(&read_req, &buffer));
    var write_req: ConsoleStream.WriteRequest = undefined;
    write_req.init_in_place(ConsoleContext.on_write, &ctx);
    try std.testing.expectError(error.NotSupported, stream.write(&write_req, "x"));
    var shutdown_req: ConsoleStream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(ConsoleContext.on_shutdown, &ctx);
    try std.testing.expectError(error.NotSupported, stream.shutdown(&shutdown_req));
    try stream.set_mode(Mode.raw);
    try std.testing.expectError(error.NotSupported, stream.set_window_size(.{ .rows = 24, .cols = 80 }));

    try stream.close();
    try wait(&loop, ConsoleContext, &ctx, close_wait_ready(ConsoleContext).ready);
    try std.testing.expect(!loop.alive());
}

test "TTY: Windows console substitute reports capabilities and rejects async streams" {
    if (comptime platform.is_windows) try windows_console_scenario();
}

test "TTY: Linux native termios controls survive libc linkage" {
    if (comptime platform.is_linux) {
        var pty = try tempus.tty.open_pty();
        defer pty.close();
        const caps = try platform_tty.capabilities(pty.slave);
        try std.testing.expect(caps.terminal);
        try std.testing.expect(caps.mode_control);
        try platform_tty.set_mode(pty.slave, Mode.raw);
        const raw_mode = try platform_tty.query_mode(pty.slave);
        try std.testing.expect(!raw_mode.echo);
        try std.testing.expect(!raw_mode.canonical);
        try std.testing.expect(!raw_mode.signal_chars);
        try std.testing.expect(!raw_mode.output_processing);
        try platform_tty.set_mode(pty.slave, .{
            .echo = true,
            .canonical = true,
            .signal_chars = true,
            .output_processing = true,
        });
        const cooked = try platform_tty.query_mode(pty.slave);
        try std.testing.expect(cooked.echo);
        try std.testing.expect(cooked.canonical);
        try std.testing.expect(cooked.signal_chars);
        try std.testing.expect(cooked.output_processing);
    }
}
test "TTY: high-bit POSIX ioctl request bits are preserved" {
    if (comptime !platform.is_posix) return error.SkipZigTest;
    const set_request: usize = 0x8008_7467;
    const set_bits: u32 = @bitCast(platform_tty.libc_ioctl_request(set_request));
    try std.testing.expectEqual(@as(u32, 0x8008_7467), set_bits);
    const get_request: usize = 0x4008_7468;
    const get_bits: u32 = @bitCast(platform_tty.libc_ioctl_request(get_request));
    try std.testing.expectEqual(@as(u32, 0x4008_7468), get_bits);
}

test "TTY: console mode and signed window bounds convert hermetically" {
    const tty = platform.tty;
    const input = tty.console_mode_to_mode(tty.enable_line_input | tty.enable_echo_input, false);
    try std.testing.expect(input.echo);
    try std.testing.expect(input.canonical);
    try std.testing.expect(!input.signal_chars);
    try std.testing.expect(!input.output_processing);
    const applied = tty.apply_console_mode(0, true, .{ .output_processing = true });
    try std.testing.expectEqual(tty.enable_processed_output, applied);

    const size = try tty.window_size_from_console_bounds(.{
        .top = 1,
        .bottom = 24,
        .left = 2,
        .right = 81,
    });
    try std.testing.expectEqual(@as(u16, 24), size.rows);
    try std.testing.expectEqual(@as(u16, 80), size.cols);
    try std.testing.expectError(error.NotSupported, tty.window_size_from_console_bounds(.{
        .top = 5,
        .bottom = 4,
        .left = 2,
        .right = 81,
    }));
    try std.testing.expectError(error.NotSupported, tty.window_size_from_console_bounds(.{
        .top = std.math.minInt(i16),
        .bottom = std.math.maxInt(i16),
        .left = 0,
        .right = 1,
    }));
}
