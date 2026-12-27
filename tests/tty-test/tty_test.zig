const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");
const socket_pair = @import("../support/socket_pair.zig");

const platform = tempus.platform;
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
    try std.testing.expect(caps.window_size);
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

    try tty.set_window_size(.{ .rows = 24, .cols = 80 });
    const size = try tty.window_size();
    try std.testing.expectEqual(@as(u16, 24), size.rows);
    try std.testing.expectEqual(@as(u16, 80), size.cols);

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
    if (comptime platform.is_linux and Loop != void) try pty_scenario(false);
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
    try std.testing.expectError(error.NotSupported, platform.tty.query_mode(ends.read));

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
extern "kernel32" fn CreateFileA(
    name: [*:0]const u8,
    access: DWORD,
    share: DWORD,
    attributes: ?*anyopaque,
    disposition: DWORD,
    flags: DWORD,
    template: ?HANDLE,
) callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

fn windows_tty_scenario() !void {
    const file_flag_overlapped: DWORD = 0x4000_0000;
    const pipe_access_duplex: DWORD = 0x0000_0003;
    const file_flag_first_pipe_instance: DWORD = 0x0008_0000;
    const generic_read: DWORD = 0x8000_0000;
    const generic_write: DWORD = 0x4000_0000;
    const open_existing: DWORD = 3;
    const share_read_write: DWORD = 0x0000_0003;

    var name_buffer: [128]u8 = @splat(0);
    const written = try std.fmt.bufPrint(
        name_buffer[0 .. name_buffer.len - 1],
        "\\\\.\\pipe\\tempus-tty-{d}-{d}",
        .{ win.GetCurrentProcessId(), 0 },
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
    var named_pipe = try Handle.from_raw(@intFromPtr(raw_pipe), .named_pipe);
    defer named_pipe.close();
    const caps = try platform.tty.capabilities(named_pipe);
    try std.testing.expect(!caps.terminal);
    try std.testing.expect(!caps.async_stream);
    try std.testing.expectError(error.NotSupported, platform.tty.query_mode(named_pipe));

    var loop: Loop = undefined;
    try init_loop(&loop, false);
    defer loop.deinit(gpa);
    const Close = struct {
        fn noop(_: *tempus.Handle) void {}
    };
    var disabled: Stream = undefined;
    try disabled.init_in_place(&loop, io, .{}, Close.noop, null);
    try std.testing.expectError(error.NotSupported, disabled.adopt(named_pipe));

    const console_raw = CreateFileA(
        "CONOUT$",
        generic_read | generic_write,
        share_read_write,
        null,
        open_existing,
        0,
        null,
    );
    if (console_raw == win.INVALID_HANDLE_VALUE) return error.SkipZigTest;
    var console = try Handle.from_raw(@intFromPtr(console_raw), .console);
    defer console.close();
    const console_caps = try platform.tty.capabilities(console);
    try std.testing.expect(console_caps.terminal);
    try std.testing.expect(!console_caps.async_stream);
    try std.testing.expect(console_caps.mode_control);
    const original_mode = try platform.tty.query_mode(console);
    try platform.tty.set_mode(console, original_mode);
    const restored = try platform.tty.query_mode(console);
    try std.testing.expectEqual(original_mode, restored);
    if (console_caps.window_size) {
        const size = try platform.tty.query_window_size(console);
        try std.testing.expect(size.rows > 0 or size.cols > 0);
    }
    try std.testing.expectError(error.NotSupported, platform.tty.set_window_size(
        console,
        .{ .rows = 24, .cols = 80 },
    ));

    var console_stream: Stream = undefined;
    var console_ctx: StreamCtx = .{ .stream = &console_stream };
    try console_stream.init_adopted_in_place(&loop, io, console, .{}, StreamCtx.on_close, &console_ctx);
    console = .invalid;
    try console_stream.start(true);
    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(StreamCtx.on_read, &console_ctx);
    var buffer: [4]u8 = @splat(0);
    try std.testing.expectError(error.NotSupported, console_stream.read(&read_req, &buffer));
    var write_req: Stream.WriteRequest = undefined;
    write_req.init_in_place(StreamCtx.on_write, &console_ctx);
    try std.testing.expectError(error.NotSupported, console_stream.write(&write_req, "x"));
    var shutdown_req: Stream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(StreamCtx.on_shutdown, &console_ctx);
    try std.testing.expectError(error.NotSupported, console_stream.shutdown(&shutdown_req));
    try console_stream.close();
    try wait(&loop, StreamCtx, &console_ctx, struct {
        fn ready(context: *StreamCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expectEqual(@as(usize, 1), console_ctx.close_calls);
    try std.testing.expect(!loop.alive());
}

test "TTY: Windows console capabilities, controls, and async NotSupported" {
    if (comptime platform.is_windows) try windows_tty_scenario();
}
