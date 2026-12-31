//! Shared POSIX process spawn, ownership validation, and bounded wait helpers.
//!
//! Spawn runs on a caller-supplied executor worker and never mutates any other
//! thread's signal mask: the child resets its signal mask to empty before exec
//! so temporary loop or watcher masks cannot leak, while the parent worker mask
//! is left untouched. Exclusive child reaping requires SIGCHLD to remain
//! default: ignored SIGCHLD or SA_NOCLDWAIT is rejected before spawn/adopt.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");
const types = @import("types.zig");

const c = std.c;

extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn nanosleep(req: *const c.timespec, rem: ?*c.timespec) c_int;

const max_path_units: usize = 4096;
const exec_access_mode: c_int = 1;

const has_pipe2: bool = switch (builtin.target.os.tag) {
    .linux, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos => true,
    else => false,
};

// Only serializes pipe+fork on targets without atomic O_CLOEXEC pipe2 so a
// concurrent fork cannot inherit another spawn's error-report descriptors.
var spawn_lock = std.atomic.Value(u32).init(0);

fn lock_spawn() void {
    var spins: usize = 0;
    // Bounded by the holder's short pipe+fork critical section and periodic yield.
    while (spawn_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        spins += 1;
        if ((spins & 1023) == 0) {
            // Best-effort yield: lock acquisition is retried until the holder releases.
            std.Thread.yield() catch {};
        } else {
            std.atomic.spinLoopHint();
        }
    }
}

fn unlock_spawn() void {
    spawn_lock.store(0, .release);
}

fn last_errno() c_int {
    return c._errno().*;
}

fn errno_is(value: c_int, comptime tag: std.posix.E) bool {
    return value == @as(c_int, @intCast(@backingInt(tag)));
}

fn failure_raw(raw: c_int) errors.Failure {
    if (raw <= 0) return .{ .kind = error.Os };
    const value: u32 = @intCast(raw);
    const errno = std.enums.fromInt(std.posix.E, value) orelse {
        return .{ .kind = error.Os, .os = .{ .domain = .posix, .value = value } };
    };
    return posix.failure_from_errno(errno);
}

fn failure_error(kind: errors.Error) errors.Failure {
    return .{ .kind = kind };
}

pub fn sigchld_allows_exclusive_reap(default_handler: bool, nocldwait: bool) errors.Error!void {
    if (!default_handler or nocldwait) return error.InvalidArgument;
}

fn validate_sigchld() errors.Error!void {
    var old: c.Sigaction = undefined;
    if (c.sigaction(c.SIG.CHLD, null, &old) != 0) return failure_raw(last_errno()).kind;
    const default_handler = old.handler.handler == c.SIG.DFL;
    const nocldwait = (@as(u32, @intCast(old.flags)) & @as(u32, @intCast(c.SA.NOCLDWAIT))) != 0;
    return sigchld_allows_exclusive_reap(default_handler, nocldwait);
}

pub fn validate_spawn(
    executable: []const u8,
    argv: []const []const u8,
    scratch: []const u8,
) errors.Error!void {
    try types.validate_common(executable, argv);
    const needed = try required_scratch(executable, argv);
    if (scratch.len < needed) return error.BufferTooSmall;
    if (@intFromPtr(scratch.ptr) % @alignOf(?[*:0]const u8) != 0) return error.InvalidArgument;
}

fn required_scratch_for(argv: []const []const u8, original_len: usize) errors.Error!usize {
    const count = types.argument_count(argv);
    const ptr_bytes = std.math.mul(usize, count + 1, @sizeOf(?[*:0]const u8)) catch return error.BufferTooSmall;
    const ptr_region = std.mem.alignForward(usize, ptr_bytes, @alignOf(?[*:0]const u8));
    var strings_len: usize = 0;
    if (argv.len == 0) {
        strings_len = std.math.add(usize, original_len, 1) catch return error.BufferTooSmall;
    } else {
        for (argv) |argument| {
            const add = std.math.add(usize, argument.len, 1) catch return error.BufferTooSmall;
            strings_len = std.math.add(usize, strings_len, add) catch return error.BufferTooSmall;
        }
    }
    return std.math.add(usize, ptr_region, strings_len) catch error.BufferTooSmall;
}

fn required_scratch(executable: []const u8, argv: []const []const u8) errors.Error!usize {
    return required_scratch_for(argv, executable.len);
}

const ScratchLayout = struct {
    pointers: [*]?[*:0]const u8,
    strings: []u8,
};

fn layout_scratch_for(
    original_len: usize,
    argv: []const []const u8,
    scratch: []u8,
) errors.Error!ScratchLayout {
    const needed = try required_scratch_for(argv, original_len);
    if (scratch.len < needed) return error.BufferTooSmall;
    if (@intFromPtr(scratch.ptr) % @alignOf(?[*:0]const u8) != 0) return error.InvalidArgument;
    const count = types.argument_count(argv);
    const ptr_slice: [*]?[*:0]const u8 = @ptrCast(@alignCast(scratch.ptr));
    const ptr_bytes = (count + 1) * @sizeOf(?[*:0]const u8);
    const strings_offset = std.mem.alignForward(usize, ptr_bytes, @alignOf(?[*:0]const u8));
    return .{ .pointers = ptr_slice, .strings = scratch[strings_offset..] };
}

fn write_cstring(dest: []u8, offset: *usize, source: []const u8) [:0]const u8 {
    const start = offset.*;
    @memcpy(dest[start .. start + source.len], source);
    dest[start + source.len] = 0;
    offset.* = start + source.len + 1;
    return dest[start .. start + source.len :0];
}

fn resolve_executable(executable: []const u8, buffer: *[max_path_units + 1]u8) [:0]const u8 {
    if (std.mem.indexOfScalar(u8, executable, '/') != null) {
        @memcpy(buffer[0..executable.len], executable);
        buffer[executable.len] = 0;
        return buffer[0..executable.len :0];
    }
    var entry_index: usize = 0;
    while (entry_index < 1024) : (entry_index += 1) {
        const entry_ptr = std.c.environ[entry_index] orelse break;
        const entry = std.mem.span(entry_ptr);
        if (!std.mem.startsWith(u8, entry, "PATH=")) continue;
        const path = entry[5..];
        var cursor: usize = 0;
        var components: usize = 0;
        // Bounded by PATH bytes and candidate count.
        while (cursor <= path.len and components < 1024) : (components += 1) {
            const end = std.mem.indexOfScalarPos(u8, path, cursor, ':') orelse path.len;
            const directory = path[cursor..end];
            const need = if (directory.len == 0)
                1 + executable.len + 1
            else
                directory.len + 1 + executable.len + 1;
            if (need <= buffer.len) {
                var len: usize = 0;
                if (directory.len == 0) {
                    buffer[len] = '.';
                    len += 1;
                } else {
                    @memcpy(buffer[len .. len + directory.len], directory);
                    len += directory.len;
                }
                buffer[len] = '/';
                len += 1;
                @memcpy(buffer[len .. len + executable.len], executable);
                len += executable.len;
                buffer[len] = 0;
                const candidate: [*:0]const u8 = @ptrCast(buffer);
                if (access(candidate, exec_access_mode) == 0) return buffer[0..len :0];
            }
            if (end == path.len) break;
            cursor = end + 1;
        }
        break;
    }
    @memcpy(buffer[0..executable.len], executable);
    buffer[executable.len] = 0;
    return buffer[0..executable.len :0];
}

fn prepare_argv(
    executable: []const u8,
    file_path: [:0]const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Error!struct { file: [:0]const u8, pointers: [*]?[*:0]const u8 } {
    const layout = try layout_scratch_for(executable.len, argv, scratch);
    var offset: usize = 0;
    if (argv.len == 0) {
        const arg0 = write_cstring(layout.strings, &offset, executable);
        layout.pointers[0] = arg0.ptr;
        layout.pointers[1] = null;
    } else {
        for (argv, 0..) |argument, index| {
            const text = write_cstring(layout.strings, &offset, argument);
            layout.pointers[index] = text.ptr;
        }
        layout.pointers[argv.len] = null;
    }
    return .{ .file = file_path, .pointers = layout.pointers };
}

fn reset_child_signal_mask() void {
    var empty: c.sigset_t = undefined;
    _ = c.sigemptyset(&empty);
    const setmask: c_int = if (builtin.os.tag == .linux) 2 else 3;
    _ = c.sigprocmask(setmask, &empty, null);
}

fn child_exec(
    read_fd: c_int,
    write_fd: c_int,
    file: [:0]const u8,
    pointers: [*]?[*:0]const u8,
) noreturn {
    _ = c.close(read_fd);
    reset_child_signal_mask();
    _ = std.c.execve(file.ptr, @ptrCast(pointers), @ptrCast(std.c.environ));
    const value: c_int = last_errno();
    const bytes: [*]const u8 = @ptrCast(&value);
    _ = c.write(write_fd, bytes, @sizeOf(c_int));
    c._exit(127);
}

fn close_fd_quiet(fd: c_int) void {
    if (fd >= 0) _ = c.close(fd);
}

fn wait_blocking(pid: c_int) void {
    var status: c_int = 0;
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        const rc = c.waitpid(pid, &status, 0);
        if (rc == pid) return;
        if (rc < 0 and errno_is(last_errno(), .INTR)) continue;
        return;
    }
}

fn create_report_pipe(fds: *[2]c_int) ?c_int {
    if (comptime has_pipe2) {
        if (c.pipe2(fds, .{ .CLOEXEC = true }) != 0) return last_errno();
        return null;
    }
    if (pipe(fds) != 0) return last_errno();
    for (fds) |fd| {
        const failure = posix.set_cloexec_failure(.{ .value = fd }) catch {
            close_fd_quiet(fds[0]);
            close_fd_quiet(fds[1]);
            return last_errno();
        };
        if (failure != null) {
            close_fd_quiet(fds[0]);
            close_fd_quiet(fds[1]);
            return @intCast(failure.?.os.value);
        }
    }
    return null;
}

const max_eintr_retries: usize = 64;

fn spawn_locked(
    state: *types.State,
    prepared: anytype,
) errors.Result {
    var fds: [2]c_int = undefined;
    if (create_report_pipe(&fds)) |err| return .{ .failure = failure_raw(err) };
    const pid_raw = c.fork();
    if (pid_raw < 0) {
        const err = last_errno();
        close_fd_quiet(fds[0]);
        close_fd_quiet(fds[1]);
        return .{ .failure = failure_raw(err) };
    }
    if (pid_raw == 0) child_exec(fds[0], fds[1], prepared.file, prepared.pointers);
    _ = c.close(fds[1]);
    var value: c_int = 0;
    var got: usize = 0;
    var retries: usize = 0;
    while (got < @sizeOf(c_int)) {
        const dest: [*]u8 = @ptrCast(&value);
        const n = c.read(fds[0], dest + got, @sizeOf(c_int) - got);
        if (n < 0) {
            const err = last_errno();
            if (errno_is(err, .INTR) and retries < max_eintr_retries) {
                retries += 1;
                continue;
            }
            const captured = failure_raw(err);
            close_fd_quiet(fds[0]);
            const pid: c_int = @intCast(pid_raw);
            _ = c.kill(pid, c.SIG.KILL);
            wait_blocking(pid);
            return .{ .failure = captured };
        }
        if (n == 0) break;
        got += @intCast(n);
    }
    close_fd_quiet(fds[0]);
    const pid: c_int = @intCast(pid_raw);
    if (got == @sizeOf(c_int)) {
        wait_blocking(pid);
        return .{ .failure = failure_raw(value) };
    }
    if (got != 0) {
        wait_blocking(pid);
        return .{ .failure = failure_error(error.Os) };
    }
    state.pid = pid;
    return .{ .progress = .{ .amount = @intCast(pid_raw) } };
}

pub fn spawn_raw(
    state: *types.State,
    executable: []const u8,
    argv: []const []const u8,
    scratch: []u8,
) errors.Result {
    validate_spawn(executable, argv, scratch) catch |err| {
        return .{ .failure = failure_error(err) };
    };
    validate_sigchld() catch |err| return .{ .failure = failure_error(err) };
    var path_buffer: [max_path_units + 1]u8 = undefined;
    const file_path = resolve_executable(executable, &path_buffer);
    const prepared = prepare_argv(executable, file_path, argv, scratch) catch |err| {
        return .{ .failure = failure_error(err) };
    };
    if (comptime has_pipe2) return spawn_locked(state, prepared);
    lock_spawn();
    defer unlock_spawn();
    return spawn_locked(state, prepared);
}

pub fn adopt(state: *types.State, id: types.NativeId) errors.Result {
    if (id.pid == 0 or id.pid > @as(u32, @intCast(std.math.maxInt(i32)))) {
        return .{ .failure = failure_error(error.InvalidArgument) };
    }
    validate_sigchld() catch |err| return .{ .failure = failure_error(err) };
    const pid: c_int = @intCast(id.pid);
    var status: c_int = 0;
    var attempts: usize = 0;
    while (attempts < 64) : (attempts += 1) {
        const rc = c.waitpid(pid, &status, @intCast(c.W.NOHANG));
        if (rc == pid) {
            state.pid = pid;
            state.reaped = true;
            state.early_exit = true;
            state.early_status = @bitCast(status);
            return .{ .progress = .{ .amount = 0 } };
        }
        if (rc == 0) {
            state.pid = pid;
            return .{ .progress = .{ .amount = 0 } };
        }
        const err = last_errno();
        if (errno_is(err, .INTR)) continue;
        return .{ .failure = failure_raw(err) };
    }
    return .{ .failure = failure_error(error.Interrupted) };
}

fn try_lock_state(state: *types.State) bool {
    return state.wait_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) == null;
}

fn unlock_state(state: *types.State) void {
    state.wait_lock.store(0, .release);
}

fn lock_state_bounded(state: *types.State) bool {
    var attempts: usize = 0;
    while (attempts < 4096) : (attempts += 1) {
        if (try_lock_state(state)) return true;
        std.atomic.spinLoopHint();
    }
    return false;
}

fn kill_raw_unlocked(state: *types.State, signal: ?u32) errors.Result {
    if (state.pid <= 0 or state.reaped) return .{ .failure = failure_error(error.InvalidArgument) };
    const raw_signal: u32 = signal orelse @as(u32, @intCast(@backingInt(std.c.SIG.KILL)));
    if (raw_signal == 0 or raw_signal > 64) return .{ .failure = failure_error(error.InvalidArgument) };
    const SignalInt = @TypeOf(@backingInt(std.c.SIG.KILL));
    const sig = std.enums.fromInt(std.c.SIG, @as(SignalInt, @intCast(raw_signal))) orelse {
        return .{ .failure = failure_error(error.InvalidArgument) };
    };
    if (c.kill(state.pid, sig) == 0) return .{ .progress = .{ .amount = 0 } };
    const err = last_errno();
    if (errno_is(err, .SRCH)) {
        return .{ .failure = .{ .kind = error.NotFound, .os = .{ .domain = .posix, .value = @intCast(err) } } };
    }
    return .{ .failure = failure_raw(err) };
}

pub fn kill_raw(state: *types.State, signal: ?u32) errors.Result {
    if (!lock_state_bounded(state)) return .{ .failure = failure_error(error.Busy) };
    defer unlock_state(state);
    return kill_raw_unlocked(state, signal);
}

pub fn terminate_raw(state: *types.State) errors.Result {
    return kill_raw(state, null);
}

const registration_miss_reap_attempts: usize = 64;

/// Bounded WNOHANG cleanup for a failed process exit registration. An early
/// exit can race the kqueue filter attach; verifying with waitpid preserves the
/// real status instead of reporting the registration error.
pub fn reap_registration_miss(state: *types.State) bool {
    if (state.early_exit) return true;
    if (state.reaped or state.pid <= 0) return false;
    var attempts: usize = 0;
    while (attempts < registration_miss_reap_attempts) : (attempts += 1) {
        var status: c_int = 0;
        const rc = c.waitpid(state.pid, &status, @intCast(c.W.NOHANG));
        if (rc == state.pid) {
            state.reaped = true;
            state.early_exit = true;
            state.early_status = @bitCast(status);
            return true;
        }
        if (rc == 0) {
            if (attempts + 1 < registration_miss_reap_attempts) sleep_ms(1);
            continue;
        }
        const err = last_errno();
        if (errno_is(err, .INTR)) continue;
        if (errno_is(err, .CHILD)) {
            // The child was already reaped elsewhere; never signal that stale PID.
            state.reaped = true;
        }
        return false;
    }
    return false;
}

pub fn reap_posix(state: *types.State, wait_result: ?errors.Result) errors.Result {
    if (state.early_exit) return .{ .progress = .{ .amount = state.early_status } };
    if (wait_result) |result| {
        switch (result) {
            .progress => |progress| {
                state.reaped = true;
                return .{ .progress = progress };
            },
            .failure => return result,
        }
    }
    if (state.reaped) return .{ .failure = failure_error(error.InvalidArgument) };
    if (state.pid <= 0) return .{ .failure = failure_error(error.InvalidArgument) };
    var status: c_int = 0;
    var attempts: usize = 0;
    while (attempts < 64) : (attempts += 1) {
        const rc = c.waitpid(state.pid, &status, @intCast(c.W.NOHANG));
        if (rc == state.pid) {
            state.reaped = true;
            return .{ .progress = .{ .amount = @as(u32, @bitCast(status)) } };
        }
        if (rc == 0) return .{ .failure = failure_error(error.WouldBlock) };
        const err = last_errno();
        if (errno_is(err, .INTR)) continue;
        return .{ .failure = failure_raw(err) };
    }
    return .{ .failure = failure_error(error.Interrupted) };
}

pub fn decode_exit(result: errors.Result) types.ExitStatus {
    switch (result) {
        .failure => return .{},
        .progress => |progress| {
            const status: u32 = @truncate(progress.amount);
            if (c.W.IFEXITED(status)) return .{ .code = c.W.EXITSTATUS(status), .signal = 0 };
            if (c.W.IFSIGNALED(status)) {
                return .{ .code = 0, .signal = @intCast(@backingInt(c.W.TERMSIG(status))) };
            }
            return .{};
        },
    }
}

fn should_stop(flags: *const types.WaitFlags) bool {
    if (flags.cancel.load(.acquire) or flags.stop.load(.acquire)) return true;
    if (flags.lifecycle) |lifecycle| return lifecycle.load(.acquire) != 0;
    return false;
}

fn sleep_ms(ms: u32) void {
    const req: c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = nanosleep(&req, null);
}

pub fn wait_worker(
    state: *types.State,
    flags: *const types.WaitFlags,
) errors.Result {
    if (state.pid <= 0) return .{ .failure = failure_error(error.InvalidArgument) };
    if (state.early_exit) return .{ .progress = .{ .amount = state.early_status } };
    var stop_started = false;
    var stop_slices: u32 = 0;
    var status: c_int = 0;
    // Bounded by exit, stop flag, and max_stop_slices after stop starts.
    while (true) {
        if (!stop_started and should_stop(flags)) {
            if (!flags.terminate_on_stop) {
                return .{ .failure = failure_error(error.Canceled) };
            }
            stop_started = true;
            _ = kill_raw(state, null);
        }
        if (!lock_state_bounded(state)) {
            sleep_ms(types.wait_slice_ms);
            continue;
        }
        if (state.pid <= 0 or state.reaped) {
            unlock_state(state);
            return .{ .failure = failure_error(error.InvalidArgument) };
        }
        const rc = c.waitpid(state.pid, &status, @intCast(c.W.NOHANG));
        if (rc == state.pid) {
            state.reaped = true;
            unlock_state(state);
            return .{ .progress = .{ .amount = @as(u32, @bitCast(status)) } };
        }
        const wait_err = if (rc < 0) last_errno() else 0;
        unlock_state(state);
        if (rc < 0 and !errno_is(wait_err, .INTR)) {
            return .{ .failure = failure_raw(wait_err) };
        }
        if (stop_started) {
            stop_slices += 1;
            if (stop_slices >= types.max_stop_slices) {
                return .{ .failure = failure_error(error.Timeout) };
            }
        }
        sleep_ms(types.wait_slice_ms);
    }
}

pub fn abort_spawned_child(state: *types.State) void {
    if (state.pid > 0) {
        _ = c.kill(state.pid, c.SIG.KILL);
        wait_blocking(state.pid);
    }
    state.* = .{};
}

pub fn discard_posix(state: *types.State) void {
    const fd = state.fd;
    state.* = .{};
    if (fd >= 0) close_fd_quiet(fd);
}

pub fn close_pidfd_quiet(state: *types.State) void {
    const fd = state.fd;
    state.fd = -1;
    if (fd >= 0) close_fd_quiet(fd);
}
