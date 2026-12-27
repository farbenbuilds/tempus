const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const platform = tempus.platform;
const Loop = tempus.WindowsLoop;
const Stream = if (platform.is_windows) tempus.pipe.StreamType(Loop) else void;
const Handle = tempus.pipe.Handle;
const Result = tempus.Result;
const io = std.testing.io;
const gpa = std.testing.allocator;
const win = std.os.windows;
const DWORD = win.DWORD;
const HANDLE = win.HANDLE;

fn init_loop(loop: *Loop) !void {
    if (comptime platform.is_windows) {
        const clock = try platform.windows.MonotonicClock.init();
        try loop.init_in_place(gpa, clock, .{
            .handle_capacity_max = 32,
            .completion_capacity_max = 64,
            .stream_op_capacity_max = 32,
            .poll_event_batch_max = 64,
            .completion_batch_max = 32,
        });
    }
}

fn wait(
    loop: *Loop,
    comptime Context: type,
    context: *Context,
    comptime predicate: fn (*Context) bool,
) !void {
    if (comptime platform.is_windows) {
        return support.wait_for(Loop, loop, io, context, predicate, support.io_wait_timeout_ns);
    }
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

const WindowsCtx = struct {
    stream: *Stream,
    read_results: [4]?Result = @splat(null),
    read_calls: usize = 0,
    write_results: [4]?Result = @splat(null),
    write_calls: usize = 0,
    shutdown_calls: usize = 0,
    close_calls: usize = 0,

    fn on_read(req: *Stream.ReadRequest) void {
        const self: *WindowsCtx = @ptrCast(@alignCast(req.userdata.?));
        self.read_results[self.read_calls] = req.result();
        self.read_calls += 1;
    }

    fn on_write(req: *Stream.WriteRequest) void {
        const self: *WindowsCtx = @ptrCast(@alignCast(req.userdata.?));
        self.write_results[self.write_calls] = req.result();
        self.write_calls += 1;
    }

    fn on_shutdown(req: *Stream.ShutdownRequest) void {
        const self: *WindowsCtx = @ptrCast(@alignCast(req.userdata.?));
        self.shutdown_calls += 1;
    }

    fn on_close(h: *tempus.Handle) void {
        const self: *WindowsCtx = @ptrCast(@alignCast(h.userdata.?));
        self.close_calls += 1;
    }
};

fn init_adopted(
    stream: *Stream,
    ctx: *WindowsCtx,
    loop: *Loop,
    handle: Handle,
) !void {
    if (comptime platform.is_windows) {
        try stream.init_adopted_in_place(loop, io, handle, .{}, WindowsCtx.on_close, ctx);
        try stream.start(true);
    }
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
extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, overlapped: ?*anyopaque) callconv(.winapi) win.BOOL;
extern "kernel32" fn CreatePipe(
    read_pipe: *HANDLE,
    write_pipe: *HANDLE,
    attributes: ?*anyopaque,
    size: DWORD,
) callconv(.winapi) win.BOOL;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) win.BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

fn windows_named_pipe_scenario() !void {
    if (comptime !platform.is_windows) return error.SkipZigTest;
    const pipe_access_duplex: DWORD = 0x0000_0003;
    const file_flag_overlapped: DWORD = 0x4000_0000;
    const file_flag_first_pipe_instance: DWORD = 0x0008_0000;
    const generic_read: DWORD = 0x8000_0000;
    const generic_write: DWORD = 0x4000_0000;
    const open_existing: DWORD = 3;
    const error_pipe_connected: DWORD = 535;
    var read_anon: HANDLE = win.INVALID_HANDLE_VALUE;
    var write_anon: HANDLE = win.INVALID_HANDLE_VALUE;
    try std.testing.expect(CreatePipe(&read_anon, &write_anon, null, 0).toBool());
    defer _ = CloseHandle(read_anon);
    defer _ = CloseHandle(write_anon);
    try std.testing.expectError(
        error.NotSupported,
        Handle.from_raw(@intFromPtr(read_anon), .named_pipe),
    );

    var name_buf: [128]u8 = @splat(0);
    const written = try std.fmt.bufPrint(
        name_buf[0 .. name_buf.len - 1],
        "\\\\.\\pipe\\tempus-pipe-{d}",
        .{win.GetCurrentProcessId()},
    );
    name_buf[written.len] = 0;
    const name: [*:0]const u8 = @ptrCast(&name_buf);
    const server_raw = CreateNamedPipeA(
        name,
        pipe_access_duplex | file_flag_overlapped | file_flag_first_pipe_instance,
        0,
        1,
        4096,
        4096,
        0,
        null,
    );
    try std.testing.expect(server_raw != win.INVALID_HANDLE_VALUE);
    var server = try Handle.from_raw(@intFromPtr(server_raw), .named_pipe);
    defer server.close();
    const client_raw = CreateFileA(
        name,
        generic_read | generic_write,
        0,
        null,
        open_existing,
        file_flag_overlapped,
        null,
    );
    try std.testing.expect(client_raw != win.INVALID_HANDLE_VALUE);
    var client = try Handle.from_raw(@intFromPtr(client_raw), .named_pipe);
    defer client.close();
    if (!ConnectNamedPipe(server_raw, null).toBool()) {
        try std.testing.expectEqual(error_pipe_connected, GetLastError());
    }

    var loop: Loop = undefined;
    try init_loop(&loop);
    defer loop.deinit(gpa);
    var server_stream: Stream = undefined;
    var client_stream: Stream = undefined;
    var sctx: WindowsCtx = .{ .stream = &server_stream };
    var cctx: WindowsCtx = .{ .stream = &client_stream };
    try init_adopted(&server_stream, &sctx, &loop, server);
    server = .invalid;
    try init_adopted(&client_stream, &cctx, &loop, client);
    client = .invalid;

    var read_req: Stream.ReadRequest = undefined;
    read_req.init_in_place(WindowsCtx.on_read, &sctx);
    var buffer: [4]u8 = @splat(0);
    try server_stream.read(&read_req, &buffer);
    var write_req: Stream.WriteRequest = undefined;
    write_req.init_in_place(WindowsCtx.on_write, &cctx);
    try client_stream.write(&write_req, "ok");
    try wait(&loop, WindowsCtx, &cctx, struct {
        fn ready(context: *WindowsCtx) bool {
            return context.write_calls >= 1;
        }
    }.ready);
    try wait(&loop, WindowsCtx, &sctx, struct {
        fn ready(context: *WindowsCtx) bool {
            return context.read_calls >= 1;
        }
    }.ready);
    try expect_progress(cctx.write_results[0].?, 2);
    try expect_progress(sctx.read_results[0].?, 2);
    try std.testing.expectEqualStrings("ok", buffer[0..2]);

    var shutdown_req: Stream.ShutdownRequest = undefined;
    shutdown_req.init_in_place(WindowsCtx.on_shutdown, &sctx);
    try std.testing.expectError(error.NotSupported, server_stream.shutdown(&shutdown_req));

    var read_req2: Stream.ReadRequest = undefined;
    read_req2.init_in_place(WindowsCtx.on_read, &sctx);
    try server_stream.read(&read_req2, &buffer);
    try client_stream.close();
    try wait(&loop, WindowsCtx, &cctx, struct {
        fn ready(context: *WindowsCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try wait(&loop, WindowsCtx, &sctx, struct {
        fn ready(context: *WindowsCtx) bool {
            return context.read_calls >= 2;
        }
    }.ready);
    const eof = try expect_failure(sctx.read_results[1].?, error.EndOfStream);
    try std.testing.expect(eof.os.domain == .windows or eof.os.domain == .none);
    try server_stream.close();
    try wait(&loop, WindowsCtx, &sctx, struct {
        fn ready(context: *WindowsCtx) bool {
            return context.close_calls >= 1;
        }
    }.ready);
    try std.testing.expect(!loop.alive());
}

test "Pipe: Windows overlapped named pipe adoption, EOF, and synchronous rejection" {
    if (comptime platform.is_windows) try windows_named_pipe_scenario();
}
