//! Native OS entropy platform wrapper and deterministic chunked-fill seam.
//!
//! Linux uses the getrandom syscall, BSD/macOS use libc getentropy, and
//! Windows uses BCryptGenRandom. Failures map to EntropyUnavailable while
//! preserving the raw OS code.

const std = @import("std");
const builtin = @import("builtin");
const errors = @import("../core/error.zig");

pub const ReadOutcome = union(enum) {
    progress: usize,
    failure: errors.Failure,
};

fn entropy_failure(domain: errors.OsDomain, raw: u32) errors.Failure {
    return .{
        .kind = error.EntropyUnavailable,
        .os = .{ .domain = domain, .value = raw },
    };
}

fn fill_failure() errors.Result {
    return .{ .failure = .{ .kind = error.EntropyUnavailable } };
}

/// Fills a caller buffer in bounded chunks, accumulating partial progress.
pub fn fill_chunked(
    comptime chunk_max: usize,
    buffer: []u8,
    context: anytype,
    comptime read: fn (@TypeOf(context), []u8) ReadOutcome,
) errors.Result {
    if (buffer.len == 0) return .{ .progress = .{ .amount = 0 } };
    var offset: usize = 0;
    while (offset < buffer.len) {
        const remaining = buffer[offset..];
        const chunk_len = if (chunk_max == 0 or remaining.len <= chunk_max)
            remaining.len
        else
            chunk_max;
        switch (read(context, remaining[0..chunk_len])) {
            .failure => |failure| return .{ .failure = failure },
            .progress => |amount| {
                if (amount == 0 or amount > chunk_len) return fill_failure();
                offset += amount;
            },
        }
    }
    return .{ .progress = .{ .amount = @intCast(buffer.len) } };
}

extern "c" fn getentropy(buffer: [*]u8, size: usize) c_int;
extern "bcrypt" fn BCryptGenRandom(
    algorithm: ?*anyopaque,
    buffer: [*]u8,
    buffer_len: u32,
    flags: u32,
) callconv(.winapi) i32;

const bcrypt_use_system_preferred_rng: u32 = 0x00000002;
const bsd_getentropy_max: usize = 256;
const max_linux_interrupt_retries: usize = 64;

const LinuxSource = struct {
    const chunk_max: usize = 0;

    fn read(_: void, buffer: []u8) ReadOutcome {
        var retries: usize = 0;
        while (retries < max_linux_interrupt_retries) : (retries += 1) {
            const rc = std.os.linux.getrandom(buffer.ptr, buffer.len, 0);
            const errno = std.os.linux.errno(rc);
            if (errno == .SUCCESS) {
                const signed: isize = @bitCast(rc);
                if (signed <= 0) return .{ .failure = .{ .kind = error.EntropyUnavailable } };
                return .{ .progress = @intCast(signed) };
            }
            if (errno == .INTR) continue;
            return .{
                .failure = entropy_failure(.posix, @intCast(@backingInt(errno))),
            };
        }
        return .{
            .failure = entropy_failure(.posix, @intCast(@backingInt(std.posix.E.INTR))),
        };
    }
};

const BsdSource = struct {
    const chunk_max: usize = bsd_getentropy_max;

    fn read(_: void, buffer: []u8) ReadOutcome {
        if (getentropy(buffer.ptr, buffer.len) == 0) {
            return .{ .progress = buffer.len };
        }
        const errno_value = std.c._errno().*;
        const raw: u32 = if (errno_value > 0) @intCast(errno_value) else 0;
        return .{ .failure = entropy_failure(.posix, raw) };
    }
};

const WindowsSource = struct {
    const chunk_max: usize = std.math.maxInt(u32);

    fn read(_: void, buffer: []u8) ReadOutcome {
        std.debug.assert(buffer.len <= std.math.maxInt(u32));
        const length: u32 = @intCast(buffer.len);
        const status = BCryptGenRandom(null, buffer.ptr, length, bcrypt_use_system_preferred_rng);
        if (status == 0) return .{ .progress = buffer.len };
        const raw: u32 = @bitCast(status);
        return .{ .failure = entropy_failure(.windows, raw) };
    }
};

const UnsupportedSource = struct {
    const chunk_max: usize = 0;

    fn read(_: void, _: []u8) ReadOutcome {
        return .{ .failure = .{ .kind = error.NotSupported } };
    }
};

const Source = switch (builtin.target.os.tag) {
    .linux => LinuxSource,
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => BsdSource,
    .windows => WindowsSource,
    else => UnsupportedSource,
};

/// Fills the caller buffer from the native OS entropy source.
pub fn fill(buffer: []u8) errors.Result {
    return fill_chunked(Source.chunk_max, buffer, {}, Source.read);
}
