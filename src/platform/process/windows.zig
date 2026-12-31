//! Windows process lifecycle using CreateProcessW and a stoppable bounded wait.
//!
//! Spawn builds a UTF-16 command line in caller scratch and creates the child
//! without handle inheritance. Exit waiting runs on the caller-supplied bounded
//! executor in short slices that observe cancel/close/executor-shutdown flags
//! and terminate the child before returning, so shutdown cannot strand a worker
//! or leave an orphaned live child behind.

const std = @import("std");
const errors = @import("../../core/error.zig");
const sys = @import("../windows/sys.zig");
const types = @import("types.zig");

const win = std.os.windows;
const windows = win;

extern "kernel32" fn CreateProcessW(
    application_name: ?[*:0]const u16,
    command_line: [*:0]u16,
    process_attributes: ?*anyopaque,
    thread_attributes: ?*anyopaque,
    inherit_handles: windows.BOOL,
    creation_flags: u32,
    environment: ?*anyopaque,
    current_directory: ?[*:0]const u16,
    startup_info: *StartupInfoW,
    process_information: *ProcessInformation,
) callconv(.winapi) windows.BOOL;

extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(handle: windows.HANDLE, exit_code: *u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn TerminateProcess(handle: windows.HANDLE, exit_code: u32) callconv(.winapi) windows.BOOL;
extern "kernel32" fn GetProcessId(handle: windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;
extern "kernel32" fn DuplicateHandle(
    source_process: windows.HANDLE,
    source_handle: windows.HANDLE,
    target_process: windows.HANDLE,
    target_handle: *windows.HANDLE,
    desired_access: windows.DWORD,
    inherit_handle: windows.BOOL,
    options: windows.DWORD,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn CloseHandle(handle: windows.HANDLE) callconv(.winapi) windows.BOOL;
extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn SearchPathW(
    path: ?[*:0]const u16,
    file_name: [*:0]const u16,
    extension: ?[*:0]const u16,
    buffer_len: u32,
    buffer: [*]u16,
    file_part: ?*?[*]u16,
) callconv(.winapi) u32;

const StartupInfoW = extern struct {
    cb: u32 = 0,
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: ?windows.HANDLE = null,
    hStdOutput: ?windows.HANDLE = null,
    hStdError: ?windows.HANDLE = null,
};

const ProcessInformation = extern struct {
    hProcess: windows.HANDLE = windows.INVALID_HANDLE_VALUE,
    hThread: windows.HANDLE = windows.INVALID_HANDLE_VALUE,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};

const create_no_window: u32 = 0x08000000;
const wait_object_0: u32 = 0;
const wait_timeout: u32 = 0x102;
const wait_failed: u32 = 0xffffffff;
const still_active: u32 = 259;

fn failure(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

pub fn validate_backend(_: anytype) errors.Error!void {
    return;
}

fn sum_command_bytes(executable: []const u8, argv: []const []const u8) errors.Error!usize {
    var total: usize = 0;
    if (argv.len == 0) {
        total = executable.len;
    } else {
        for (argv) |argument| {
            total = std.math.add(usize, total, argument.len) catch return error.BufferTooSmall;
        }
    }
    return total;
}

pub fn validate_spawn(
    executable: []const u8,
    argv: []const []const u8,
    scratch: []const u8,
) errors.Error!void {
    try types.validate_common(executable, argv);
    if (@intFromPtr(scratch.ptr) % @alignOf(u16) != 0) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(executable)) return error.InvalidArgument;
    for (argv) |argument| {
        if (!std.unicode.utf8ValidateSlice(argument)) return error.InvalidArgument;
    }
    const count = types.argument_count(argv);
    const bytes = try sum_command_bytes(executable, argv);
    const units = std.math.mul(usize, bytes, 2) catch return error.BufferTooSmall;
    const overhead = std.math.mul(usize, count, 3) catch return error.BufferTooSmall;
    const with_overhead = std.math.add(usize, units, overhead) catch return error.BufferTooSmall;
    const with_app = std.math.add(usize, with_overhead, executable.len + 2) catch return error.BufferTooSmall;
    const needed = std.math.mul(usize, with_app, 2) catch return error.BufferTooSmall;
    if (scratch.len < needed) return error.BufferTooSmall;
}

fn append_unit(dest: []u16, len: *usize, unit: u16) errors.Error!void {
    if (len.* + 1 >= dest.len) return error.BufferTooSmall;
    dest[len.*] = unit;
    len.* += 1;
}

fn append_codepoint(dest: []u16, len: *usize, codepoint: u21) errors.Error!void {
    if (codepoint <= 0xffff) {
        try append_unit(dest, len, @intCast(codepoint));
    } else {
        const adjusted = codepoint - 0x10000;
        try append_unit(dest, len, @intCast(0xd800 + (adjusted >> 10)));
        try append_unit(dest, len, @intCast(0xdc00 + (adjusted & 0x3ff)));
    }
}

fn needs_quotes(argument: []const u8) bool {
    if (argument.len == 0) return true;
    for (argument) |byte| {
        if (byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r' or byte == '"' or byte == 0x0b) {
            return true;
        }
    }
    return false;
}

fn append_arg(dest: []u16, len: *usize, argument: []const u8) errors.Error!void {
    var view = std.unicode.Utf8View.init(argument) catch return error.InvalidArgument;
    var iterator = view.iterator();
    if (!needs_quotes(argument)) {
        while (iterator.nextCodepoint()) |codepoint| try append_codepoint(dest, len, codepoint);
        return;
    }
    try append_unit(dest, len, '"');
    var backslashes: usize = 0;
    while (iterator.nextCodepoint()) |codepoint| {
        if (codepoint == '\\') {
            backslashes += 1;
            continue;
        }
        if (codepoint == '"') {
            var count: usize = 0;
            while (count < backslashes * 2 + 1) : (count += 1) try append_unit(dest, len, '\\');
            backslashes = 0;
            try append_unit(dest, len, '"');
            continue;
        }
        while (backslashes > 0) : (backslashes -= 1) try append_unit(dest, len, '\\');
        try append_codepoint(dest, len, codepoint);
    }
    var trailing: usize = 0;
    while (trailing < backslashes * 2) : (trailing += 1) try append_unit(dest, len, '\\');
    try append_unit(dest, len, '"');
}

const ProcessArguments = struct {
    application: [:0]const u16,
    command_line: [:0]u16,
};

fn build_process_arguments(
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Error!ProcessArguments {
    try validate_spawn(executable, argv, scratch);
    const dest: []u16 = @as([*]u16, @ptrCast(@alignCast(scratch.ptr)))[0 .. scratch.len / 2];
    var len: usize = 0;
    if (argv.len == 0) {
        try append_arg(dest, &len, executable);
    } else {
        for (argv, 0..) |argument, index| {
            if (index != 0) try append_unit(dest, &len, ' ');
            try append_arg(dest, &len, argument);
        }
    }
    if (len + 1 >= dest.len) return error.BufferTooSmall;
    dest[len] = 0;
    const command_line = dest[0..len :0];
    len += 1;
    const app_start = len;
    var view = std.unicode.Utf8View.init(executable) catch return error.InvalidArgument;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |codepoint| try append_codepoint(dest, &len, codepoint);
    if (len >= dest.len) return error.BufferTooSmall;
    dest[len] = 0;
    return .{
        .application = dest[app_start..len :0],
        .command_line = command_line,
    };
}

pub fn spawn(
    state: *types.State,
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Result {
    state.* = .{};
    const built = build_process_arguments(executable, argv, scratch) catch |err| {
        return .{ .failure = failure(err) };
    };
    var resolved_storage: [4096]u16 = undefined;
    var application: [*:0]const u16 = built.application.ptr;
    if (std.mem.indexOfAny(u8, executable, "\\/:") == null) {
        const resolved_len = SearchPathW(
            null,
            built.application.ptr,
            null,
            @intCast(resolved_storage.len),
            &resolved_storage,
            null,
        );
        if (resolved_len > 0 and resolved_len < resolved_storage.len) {
            resolved_storage[resolved_len] = 0;
            application = @ptrCast(&resolved_storage);
        }
    }
    var startup: StartupInfoW = .{};
    startup.cb = @sizeOf(StartupInfoW);
    var info: ProcessInformation = .{};
    const ok = CreateProcessW(
        application,
        built.command_line.ptr,
        null,
        null,
        windows.BOOL.FALSE,
        create_no_window,
        null,
        null,
        &startup,
        &info,
    );
    if (!ok.toBool()) return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    _ = CloseHandle(info.hThread);
    if (info.hProcess == windows.INVALID_HANDLE_VALUE or @intFromPtr(info.hProcess) == 0) {
        return .{ .failure = failure(error.Os) };
    }
    state.handle = @intFromPtr(info.hProcess);
    state.process_id = info.dwProcessId;
    state.pid = 0;
    state.worker_wait = true;
    return .{ .progress = .{ .amount = info.dwProcessId } };
}

pub fn adopt(state: *types.State, id: types.NativeId) errors.Result {
    state.* = .{};
    const raw_ptr = id.handle orelse return .{ .failure = failure(error.InvalidArgument) };
    const raw: windows.HANDLE = @ptrCast(@alignCast(raw_ptr));
    if (!sys.Handle.from_raw(raw).is_valid()) return .{ .failure = failure(error.InvalidArgument) };
    const pid = GetProcessId(raw);
    if (pid == 0) return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    if (id.pid != 0 and id.pid != pid) return .{ .failure = failure(error.InvalidArgument) };
    var code: u32 = 0;
    if (!GetExitCodeProcess(raw, &code).toBool()) {
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    var duplicate: windows.HANDLE = windows.INVALID_HANDLE_VALUE;
    if (!DuplicateHandle(
        GetCurrentProcess(),
        raw,
        GetCurrentProcess(),
        &duplicate,
        0,
        windows.BOOL.FALSE,
        2,
    ).toBool()) {
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    state.handle = @intFromPtr(duplicate);
    state.process_id = pid;
    state.worker_wait = true;
    if (code == still_active) return .{ .progress = .{ .amount = pid } };
    state.reaped = true;
    state.early_exit = true;
    state.early_status = code;
    return .{ .progress = .{ .amount = pid } };
}

pub fn needs_worker_wait(state: *const types.State) bool {
    return state.worker_wait or state.early_exit;
}

pub fn arm(
    _: anytype,
    _: *types.State,
    _: u64,
    _: ?*anyopaque,
) errors.Result {
    return .{ .progress = .{ .amount = 0 } };
}

pub fn stop(
    _: anytype,
    state: *types.State,
    _: u64,
    _: bool,
    _: ?*anyopaque,
) errors.Error!types.StopOutcome {
    _ = state;
    return .stopped;
}

pub fn retry_cancel(
    _: anytype,
    _: *types.State,
    _: u64,
    _: ?*anyopaque,
) errors.Error!types.StopOutcome {
    return .stopped;
}

pub fn finish_stop(
    _: anytype,
    _: *types.State,
    _: u64,
    _: ?*anyopaque,
) void {}

fn close_handle(state: *types.State) void {
    if (state.handle == 0) return;
    const raw: windows.HANDLE = @ptrFromInt(state.handle);
    state.handle = 0;
    if (!CloseHandle(raw).toBool()) {
        // Best-effort teardown: the handle ownership ended and is not reused.
    }
}

pub fn discard(state: *types.State) void {
    close_handle(state);
    state.* = .{};
}

pub fn relinquish(state: *types.State) void {
    // Adoption duplicates the borrowed HANDLE; closing only our duplicate
    // preserves caller ownership and never kills or reaps the process.
    close_handle(state);
    state.* = .{};
}

fn should_stop(flags: *const types.WaitFlags) bool {
    if (flags.cancel.load(.acquire) or flags.stop.load(.acquire)) return true;
    if (flags.lifecycle) |lifecycle| return lifecycle.load(.acquire) != 0;
    return false;
}

pub fn wait(
    state: *types.State,
    flags: *const types.WaitFlags,
    _: ?*anyopaque,
) errors.Result {
    if (state.handle == 0) return .{ .failure = failure(error.InvalidArgument) };
    if (state.early_exit) return .{ .progress = .{ .amount = state.early_status } };
    const handle: windows.HANDLE = @ptrFromInt(state.handle);
    var stop_started = false;
    var stop_slices: u32 = 0;
    // Bounded by object signal, stop flag, and max_stop_slices after stop starts.
    while (true) {
        if (!stop_started and should_stop(flags)) {
            if (!flags.terminate_on_stop) return .{ .failure = failure(error.Canceled) };
            stop_started = true;
            if (!TerminateProcess(handle, 1).toBool()) {
                const terminate_error = sys.get_last_error();
                // A concurrent cancel may have already terminated the child.
                if (WaitForSingleObject(handle, types.wait_slice_ms) != wait_object_0) {
                    return .{ .failure = sys.failure_from_code(terminate_error) };
                }
                var code: u32 = 0;
                if (!GetExitCodeProcess(handle, &code).toBool()) {
                    return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
                }
                return .{ .progress = .{ .amount = code } };
            }
        }
        const rc = WaitForSingleObject(handle, types.wait_slice_ms);
        if (rc == wait_object_0) {
            var code: u32 = 0;
            if (!GetExitCodeProcess(handle, &code).toBool()) {
                return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
            }
            return .{ .progress = .{ .amount = code } };
        }
        if (rc == wait_failed) {
            return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
        }
        if (stop_started) {
            stop_slices += 1;
            if (stop_slices >= types.max_stop_slices) return .{ .failure = failure(error.Timeout) };
        }
        Sleep(types.wait_slice_ms);
    }
}

pub fn reap(state: *types.State, wait_result: ?errors.Result, _: ?*anyopaque) errors.Result {
    if (state.early_exit) {
        close_handle(state);
        state.reaped = true;
        return .{ .progress = .{ .amount = state.early_status } };
    }
    if (wait_result == null) {
        if (state.reaped or state.handle == 0) return .{ .failure = failure(error.InvalidArgument) };
        const handle: windows.HANDLE = @ptrFromInt(state.handle);
        const rc = WaitForSingleObject(handle, 0);
        if (rc == wait_object_0) {
            var code: u32 = 0;
            if (!GetExitCodeProcess(handle, &code).toBool()) {
                return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
            }
            close_handle(state);
            state.reaped = true;
            return .{ .progress = .{ .amount = code } };
        }
        if (rc == wait_timeout) return .{ .failure = failure(error.WouldBlock) };
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    const result: errors.Result = wait_result.?;
    close_handle(state);
    switch (result) {
        .progress => {
            state.reaped = true;
            return result;
        },
        .failure => return result,
    }
}

pub fn kill(state: *types.State, signal: ?u32, _: ?*anyopaque) errors.Result {
    if (state.handle == 0 or state.reaped or state.early_exit) {
        return .{ .failure = failure(error.InvalidArgument) };
    }
    if (signal) |value| {
        if (value == 0 or value > 64) return .{ .failure = failure(error.InvalidArgument) };
    }
    const handle: windows.HANDLE = @ptrFromInt(state.handle);
    var code: u32 = 0;
    if (GetExitCodeProcess(handle, &code).toBool() and code != still_active) {
        return .{ .failure = failure(error.NotFound) };
    }
    const exit_code = signal orelse 1;
    if (!TerminateProcess(handle, exit_code).toBool()) {
        return .{ .failure = sys.failure_from_code(sys.get_last_error()) };
    }
    return .{ .progress = .{ .amount = 0 } };
}

pub fn terminate(state: *types.State, ctx: ?*anyopaque) errors.Result {
    return kill(state, null, ctx);
}

pub fn decode_exit(result: errors.Result) types.ExitStatus {
    return switch (result) {
        .progress => |progress| .{ .code = @truncate(progress.amount), .signal = 0 },
        .failure => .{},
    };
}
