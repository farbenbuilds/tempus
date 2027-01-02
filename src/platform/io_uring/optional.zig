//! Linux io_uring optional enhancements: registered files and buffers,
//! multishot accept, and multishot recv with a provided buffer ring.
//! Every entry point is opt-in and also checks the probed ring capabilities.

const std = @import("std");
const errors = @import("../../core/error.zig");
const posix = @import("../posix.zig");
const io_uring = @import("../io_uring.zig");
const io_uring_state = @import("state.zig");
const sys = @import("sys.zig");

const linux = std.os.linux;

const Err = errors.Error;

const Backend = io_uring.IoUringBackend;

const OpId = io_uring_state.OpId;

fn map_register_errno(errno: linux.E, unregister: bool) Err {
    return switch (errno) {
        .SUCCESS => error.Os,
        .INVAL, .OPNOTSUPP, .NOSYS => error.NotSupported,
        .BADF => error.InvalidArgument,
        .BUSY, .EXIST => error.Busy,
        .NXIO => if (unregister) error.InvalidArgument else error.Busy,
        .MFILE, .NFILE, .NOMEM => error.OutOfMemory,
        .PERM, .ACCES => error.AccessDenied,
        else => error.Os,
    };
}

fn check_register_result(res: usize, unregister: bool) Err!void {
    const errno = linux.errno(res);
    if (errno == .SUCCESS) return;
    return map_register_errno(errno, unregister);
}

fn map_buf_ring_error(err: anyerror) Err {
    if (err == error.Busy or err == error.AlreadyExists) return error.Busy;
    if (err == error.OutOfMemory or err == error.LockedMemoryLimitExceeded or
        err == error.SystemResources) return error.OutOfMemory;
    if (err == error.ArgumentsInvalid or err == error.NotSupported or
        err == error.OperationUnsupported) return error.NotSupported;
    if (err == error.EntriesNotInRange or err == error.EntriesNotPowerOfTwo or
        err == error.InvalidArgument) return error.InvalidArgument;
    return error.Os;
}

fn require_registered_files(backend: *const Backend) Err!void {
    if (!backend.config.enable_registered_files or !backend.capabilities().registered_files) {
        return error.NotSupported;
    }
}

fn require_registered_buffers(backend: *const Backend) Err!void {
    if (!backend.config.enable_registered_buffers or !backend.capabilities().registered_buffers) {
        return error.NotSupported;
    }
}

fn validate_fds(fds: []const linux.fd_t) Err!void {
    if (fds.len == 0) return error.InvalidArgument;
    for (fds) |fd| {
        if (fd < -1) return error.InvalidArgument;
    }
}

pub fn register_files(backend: *Backend, fds: []const linux.fd_t) Err!void {
    try require_registered_files(backend);
    if (fds.len > std.math.maxInt(u32)) return error.InvalidArgument;
    try validate_fds(fds);
    const res = linux.io_uring_register(
        backend.ring.fd,
        .REGISTER_FILES,
        @as(*const anyopaque, @ptrCast(fds.ptr)),
        @as(u32, @intCast(fds.len)),
    );
    try check_register_result(res, false);
}

pub fn update_registered_files(backend: *Backend, offset: u32, fds: []const linux.fd_t) Err!void {
    try require_registered_files(backend);
    if (fds.len > std.math.maxInt(u32)) return error.InvalidArgument;
    try validate_fds(fds);
    const FilesUpdate = extern struct {
        offset: u32,
        resv: u32,
        fds: u64 align(8),
    };

    var update: FilesUpdate = .{ .offset = offset, .resv = 0, .fds = @intFromPtr(fds.ptr) };
    const res = linux.io_uring_register(
        backend.ring.fd,
        .REGISTER_FILES_UPDATE,
        @as(*const anyopaque, @ptrCast(&update)),
        @as(u32, @intCast(fds.len)),
    );
    try check_register_result(res, false);
}

pub fn unregister_files(backend: *Backend) Err!void {
    try require_registered_files(backend);
    const res = linux.io_uring_register(backend.ring.fd, .UNREGISTER_FILES, null, 0);
    try check_register_result(res, true);
}

pub fn checked_buffer_count(count: usize) Err!u32 {
    const max_count: usize = std.math.maxInt(u32);
    if (count == 0 or count > max_count) return error.InvalidArgument;
    return @intCast(count);
}

pub fn register_buffers(backend: *Backend, buffers: []const std.posix.iovec) Err!void {
    try require_registered_buffers(backend);
    const count = try checked_buffer_count(buffers.len);
    for (buffers) |buffer| {
        if (buffer.len == 0) return error.InvalidArgument;
    }

    const res = linux.io_uring_register(
        backend.ring.fd,
        .REGISTER_BUFFERS,
        @as(*const anyopaque, @ptrCast(buffers.ptr)),
        count,
    );
    try check_register_result(res, false);
}

pub fn unregister_buffers(backend: *Backend) Err!void {
    try require_registered_buffers(backend);
    if (backend.state.has_registered_buffer_work()) return error.Busy;
    const res = linux.io_uring_register(backend.ring.fd, .UNREGISTER_BUFFERS, null, 0);
    try check_register_result(res, true);
}

pub fn submit_read_fixed(
    backend: *Backend,
    fd: posix.Fd,
    buf: []u8,
    offset: u64,
    buffer_index: u16,
    token: u64,
) Err!OpId {
    try require_registered_buffers(backend);
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const staged = try backend.state.stage_oneshot(fd.raw(), .read, token, true);
    backend.state.mark_registered_buffer(staged.id);
    var iovec: std.posix.iovec = .{ .base = buf.ptr, .len = buf.len };
    _ = backend.ring.read_fixed(staged.user_data, fd.raw(), &iovec, offset, buffer_index) catch {
        backend.state.rollback_oneshot(staged.id);
        return error.QueueFull;
    };
    return staged.id;
}

pub fn submit_write_fixed(
    backend: *Backend,
    fd: posix.Fd,
    buf: []const u8,
    offset: u64,
    buffer_index: u16,
    token: u64,
) Err!OpId {
    try require_registered_buffers(backend);
    if (!fd.is_valid() or buf.len == 0) return error.InvalidArgument;
    const staged = try backend.state.stage_oneshot(fd.raw(), .write, token, true);
    backend.state.mark_registered_buffer(staged.id);
    var iovec: std.posix.iovec = .{ .base = @constCast(buf.ptr), .len = buf.len };
    _ = backend.ring.write_fixed(staged.user_data, fd.raw(), &iovec, offset, buffer_index) catch {
        backend.state.rollback_oneshot(staged.id);
        return error.QueueFull;
    };
    return staged.id;
}

pub fn submit_accept_multishot(
    backend: *Backend,
    fd: posix.Fd,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!backend.config.enable_multishot or !backend.capabilities().multishot_accept) {
        return error.NotSupported;
    }
    if (!fd.is_valid()) return error.InvalidArgument;
    const staged = try backend.state.stage_multishot(fd.raw(), .accept_multishot, 0, token);
    _ = backend.ring.accept_multishot(staged.user_data, fd.raw(), null, null, flags) catch {
        backend.state.rollback_multishot(staged.id);
        return error.QueueFull;
    };
    return staged.id;
}

/// Owns a ring-mapped provided buffer group coordinated with RingState ownership.
pub const ProvidedBufferRing = struct {
    group: linux.IoUring.BufferGroup,
    gpa: std.mem.Allocator,

    pub fn init(
        backend: *Backend,
        gpa: std.mem.Allocator,
        buffer_size: u32,
        buffers_count: u16,
        group_id: u16,
    ) Err!ProvidedBufferRing {
        if (!backend.config.enable_multishot or !backend.capabilities().multishot_recv) {
            return error.NotSupported;
        }
        if (buffer_size == 0 or buffers_count == 0) return error.InvalidArgument;
        if (!std.math.isPowerOfTwo(buffers_count)) return error.InvalidArgument;
        if (buffers_count > backend.config.max_provided_buffers) return error.InvalidArgument;
        try backend.state.provided_buffers.reserve_group(group_id, buffers_count);
        errdefer backend.state.provided_buffers.release_group(group_id);
        const size: usize = @intCast(buffer_size);
        const total = std.math.mul(usize, size, @as(usize, buffers_count)) catch return error.InvalidArgument;
        const buffers = try gpa.alloc(u8, total);
        errdefer gpa.free(buffers);
        const heads = try gpa.alloc(u32, buffers_count);
        errdefer gpa.free(heads);
        const br = sys.setup_buf_ring(backend.ring.fd, buffers_count, group_id) catch |err| {
            return map_buf_ring_error(err);
        };
        errdefer linux.IoUring.free_buf_ring(backend.ring.fd, br, buffers_count, group_id);
        linux.IoUring.buf_ring_init(br);
        const mask = linux.IoUring.buf_ring_mask(buffers_count);
        var i: u16 = 0;
        while (i < buffers_count) : (i += 1) {
            const offset: usize = size * @as(usize, i);
            heads[i] = 0;
            linux.IoUring.buf_ring_add(br, buffers[offset .. offset + size], i, mask, i);
        }
        linux.IoUring.buf_ring_advance(br, buffers_count);
        var provided: u16 = 0;
        while (provided < buffers_count) : (provided += 1) {
            try backend.state.provided_buffers.provide(group_id, provided);
        }
        return .{
            .gpa = gpa,
            .group = .{
                .ring = &backend.ring,
                .br = br,
                .buffers = buffers,
                .buffer_size = buffer_size,
                .buffers_count = buffers_count,
                .heads = heads,
                .group_id = group_id,
            },
        };
    }

    /// Frees the buffer ring. Any multishot recv using this group must be cancelled and reaped first.
    pub fn deinit(self: *ProvidedBufferRing, backend: *Backend) void {
        std.debug.assert(self.group.ring == &backend.ring);
        // An active multishot recv could still reference the shared buffer ring memory.
        for (backend.state.multishots) |slot| {
            const unused = @backingInt(io_uring_state.MultishotState.unused);
            std.debug.assert(slot.state == unused or slot.group_id != self.group.group_id);
        }
        backend.state.provided_buffers.release_group(self.group.group_id);
        self.group.deinit(self.gpa);
    }

    pub fn release_buffer(self: *ProvidedBufferRing, backend: *Backend, buffer_id: u16) Err!void {
        if (self.group.ring != &backend.ring) return error.InvalidArgument;
        if (buffer_id >= self.group.buffers_count) return error.InvalidArgument;
        try backend.state.provided_buffers.reprovide(self.group.group_id, buffer_id);
        const flags: u32 = io_uring_state.cqe_flag_buffer |
            (@as(u32, buffer_id) << io_uring_state.cqe_buffer_shift);
        const cqe: linux.io_uring_cqe = .{ .user_data = 0, .res = 0, .flags = flags };
        self.group.put(cqe) catch {
            backend.state.provided_buffers.rollback_reprovide(self.group.group_id, buffer_id);
            return error.InvalidArgument;
        };
    }
};

pub fn submit_recv_multishot(
    backend: *Backend,
    buf_ring: *ProvidedBufferRing,
    fd: posix.Fd,
    flags: u32,
    token: u64,
) Err!OpId {
    if (!backend.config.enable_multishot or !backend.capabilities().multishot_recv) {
        return error.NotSupported;
    }
    if (!fd.is_valid()) return error.InvalidArgument;
    if (buf_ring.group.ring != &backend.ring) return error.InvalidArgument;
    const staged = try backend.state.stage_multishot(
        fd.raw(),
        .recv_multishot,
        buf_ring.group.group_id,
        token,
    );
    _ = buf_ring.group.recv_multishot(staged.user_data, fd.raw(), flags) catch {
        backend.state.rollback_multishot(staged.id);
        return error.QueueFull;
    };
    return staged.id;
}

pub fn buffer_slice(buf_ring: *const ProvidedBufferRing, buffer_id: u16, byte_len: usize) Err![]const u8 {
    if (buffer_id >= buf_ring.group.buffers_count) return error.InvalidArgument;
    const size: usize = @intCast(buf_ring.group.buffer_size);
    if (byte_len > size) return error.InvalidArgument;
    const offset: usize = size * @as(usize, buffer_id);
    return buf_ring.group.buffers[offset .. offset + byte_len];
}
