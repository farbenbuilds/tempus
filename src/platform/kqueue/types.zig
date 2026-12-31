//! Shared kqueue configuration, dense slots, and kevent user-data helpers.
const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const posix = @import("../posix.zig");
const socket_mod = @import("../socket.zig");
const pipe_mod = @import("../pipe.zig");
const kqueue = @import("../kqueue.zig");
const fs_event_types = @import("../fs_event/types.zig");
const c = std.c;
pub const Change = c.Kevent;
pub const ChangeFilter = @TypeOf(@as(Change, undefined).filter);
pub const ChangeFlags = @TypeOf(@as(Change, undefined).flags);
pub const ChangeFflags = @TypeOf(@as(Change, undefined).fflags);
pub const slot_unused: u8 = 0;
pub const slot_registered: u8 = 1;
pub const slot_reported_flag: u8 = 1 << 0;
pub const read_filter_bit: u8 = 1 << 0;
pub const write_filter_bit: u8 = 1 << 1;
pub const vnode_filter_bit: u8 = 1 << 2;
pub const proc_filter_bit: u8 = 1 << 3;
pub const max_registrations_limit: u32 = if (@sizeOf(usize) >= 8) 1 << 24 else 1 << 17;
/// Fixed capacities for the kqueue backend; per-operation work never allocates.
pub const BackendConfig = struct {
    max_registrations: u32 = 1024,
    event_batch_max: u32 = 64,
    /// Test-only fault injection for add and rollback failures.
    test_fail_filter_bits: u8 = 0,
    /// Test-only mask of filter deletions that fail.
    test_fail_remove_bits: u8 = 0,
    /// Test-only count of delete attempts allowed before removal faults apply.
    test_fail_remove_after: u8 = 0,
    pub fn validate(self: BackendConfig) errors.Error!void {
        if (self.max_registrations == 0 or self.max_registrations > max_registrations_limit) {
            return error.InvalidArgument;
        }
        if (self.event_batch_max == 0) return error.InvalidArgument;
        const filter_mask = read_filter_bit | write_filter_bit | vnode_filter_bit | proc_filter_bit;
        if ((self.test_fail_filter_bits & ~filter_mask) != 0) return error.InvalidArgument;
        if ((self.test_fail_remove_bits & ~filter_mask) != 0) return error.InvalidArgument;
        _ = try raw_scratch_capacity(self);
    }
};
pub fn raw_scratch_capacity(config: BackendConfig) errors.Error!usize {
    const slot_count: usize = @intCast(config.max_registrations);
    const filter_events = std.math.mul(usize, slot_count, 2) catch return error.InvalidArgument;
    const snapshot_events = std.math.add(usize, filter_events, 1) catch return error.InvalidArgument;
    const batch_events: usize = @intCast(config.event_batch_max);
    const capacity = @max(snapshot_events, batch_events);
    if (capacity > @as(usize, @intCast(std.math.maxInt(c_int)))) return error.InvalidArgument;
    return capacity;
}
/// Hot per-registration slot stored in the backend's contiguous slot array.
pub const HotSlot = extern struct {
    token: u64 align(8),
    generation: u32,
    fd: i32,
    interest: u8,
    filters: u8,
    state: u8,
    flags: u8,
};
comptime {
    std.debug.assert(@sizeOf(HotSlot) == 24);
    std.debug.assert(@alignOf(HotSlot) == 8);
    std.debug.assert(@offsetOf(HotSlot, "token") == 0);
    std.debug.assert(@offsetOf(HotSlot, "generation") == 8);
    std.debug.assert(@offsetOf(HotSlot, "fd") == 12);
    std.debug.assert(@offsetOf(HotSlot, "interest") == 16);
    std.debug.assert(@offsetOf(HotSlot, "filters") == 17);
    std.debug.assert(@offsetOf(HotSlot, "state") == 18);
    std.debug.assert(@offsetOf(HotSlot, "flags") == 19);
    std.debug.assert(@offsetOf(Change, "ident") == 0);
    std.debug.assert(@offsetOf(Change, "filter") == @sizeOf(usize));
}
pub const Decoded = struct {
    index: u32,
    generation: u32,
};
pub fn validate_interest(interest: contract.Interest) errors.Error!void {
    if (!interest.readable and !interest.writable) return error.InvalidArgument;
}
pub fn filter_bits(interest: contract.Interest) u8 {
    var bits: u8 = 0;
    if (interest.readable) bits |= read_filter_bit;
    if (interest.writable) bits |= write_filter_bit;
    return bits;
}
pub fn encode_udata(index: u32, generation: u32) errors.Error!usize {
    if (comptime @sizeOf(usize) < 8) return error.NotSupported;
    return @intCast(contract.UserData.encode(@intCast(index), generation, .oneshot));
}
pub fn decode_udata(raw: usize) ?Decoded {
    if (comptime @sizeOf(usize) < 8) return null;
    const decoded = contract.UserData.decode(@as(u64, @intCast(raw))) orelse return null;
    if (decoded.tag != .oneshot) return null;
    return .{ .index = decoded.index, .generation = decoded.generation };
}
pub fn generation_matches(slot_generation: u32, decoded_generation: u32) bool {
    if (comptime @sizeOf(usize) < 8) return false;
    return slot_generation == decoded_generation;
}
pub fn merge_event(existing: *contract.ReadyEvent, incoming: contract.ReadyEvent) bool {
    if (existing.token != incoming.token) return false;
    const combined = existing.get_interest();
    const next_interest = incoming.get_interest();
    var merged: contract.Interest = combined;
    if (next_interest.readable) merged.readable = true;
    if (next_interest.writable) merged.writable = true;
    if (next_interest.error_event) merged.error_event = true;
    if (next_interest.hangup) merged.hangup = true;
    if (next_interest.rdhup) merged.rdhup = true;
    existing.set_interest(merged);
    if (incoming.result_code != 0) existing.result_code = incoming.result_code;
    existing.reserved |= incoming.reserved;
    return true;
}
pub fn is_interest_filter(filter: ChangeFilter) bool {
    return filter == c.EVFILT.READ or filter == c.EVFILT.WRITE or filter == c.EVFILT.VNODE or
        filter == c.EVFILT.PROC;
}
pub fn slot_is_process(slot: HotSlot) bool {
    return (slot.filters & proc_filter_bit) != 0;
}
pub fn slot_conflicts_with_fd(slot: HotSlot, fd: i32) bool {
    return slot.state == slot_registered and slot.fd == fd and !slot_is_process(slot);
}
pub fn slot_conflicts_with_pid(slot: HotSlot, pid: i32) bool {
    return slot.state == slot_registered and slot.fd == pid and slot_is_process(slot);
}
pub const vnode_notes = c.NOTE.DELETE | c.NOTE.WRITE | c.NOTE.EXTEND | c.NOTE.ATTRIB |
    c.NOTE.LINK | c.NOTE.RENAME | c.NOTE.REVOKE;
pub fn add_vnode_filter(kq_fd: posix.Fd, config: *const BackendConfig, fd: i32, udata: usize) errors.Error!void {
    if ((config.test_fail_filter_bits & vnode_filter_bit) != 0) return error.Os;
    const changes = [1]Change{make_change(
        @intCast(fd),
        c.EVFILT.VNODE,
        c.EV.ADD | c.EV.CLEAR,
        @intCast(vnode_notes),
        udata,
    )};
    try apply_changes(kq_fd, changes[0..]);
}
pub fn translate_slot(slot: *const HotSlot, raw: Change) ?contract.ReadyEvent {
    var interest: contract.Interest = .{};
    if (raw.filter == c.EVFILT.READ) interest.readable = true;
    if (raw.filter == c.EVFILT.WRITE) interest.writable = true;
    const flags = raw.flags;
    if ((flags & c.EV.EOF) != 0) {
        interest.hangup = true;
        interest.rdhup = true;
    }
    var event: contract.ReadyEvent = .{ .token = slot.token, .result_code = 0 };
    if (raw.filter == c.EVFILT.VNODE) {
        var event_flags: fs_event_types.EventFlags = .{};
        if ((raw.fflags & c.NOTE.DELETE) != 0) event_flags.delete = true;
        if ((raw.fflags & (c.NOTE.WRITE | c.NOTE.EXTEND)) != 0) event_flags.modify = true;
        if ((raw.fflags & (c.NOTE.ATTRIB | c.NOTE.LINK)) != 0) event_flags.attrib = true;
        if ((raw.fflags & c.NOTE.RENAME) != 0) event_flags.rename = true;
        if ((raw.fflags & c.NOTE.REVOKE) != 0) event_flags.revoked = true;
        event.reserved = @backingInt(event_flags);
    }
    if ((flags & c.EV.ERROR) != 0) {
        if (raw.data > 0) event.result_code = -@as(i32, @intCast(raw.data));
    }
    event.set_interest(interest);
    return event;
}
pub fn make_change(
    ident: usize,
    filter: ChangeFilter,
    flags: ChangeFlags,
    fflags: ChangeFflags,
    udata: usize,
) Change {
    return .{
        .ident = ident,
        .filter = filter,
        .flags = flags,
        .fflags = fflags,
        .data = 0,
        .udata = udata,
    };
}
const retry_max: usize = 8;
pub fn submit_user_change(kq_fd: posix.Fd, flags: ChangeFlags, fflags: ChangeFflags) errors.Error!void {
    const changes = [1]Change{make_change(0, c.EVFILT.USER, flags, fflags, 0)};
    var dummy = [1]Change{std.mem.zeroes(Change)};
    var attempt: usize = 0;
    while (attempt < retry_max) : (attempt += 1) {
        const rc = c.kevent(kq_fd.raw(), changes[0..].ptr, 1, dummy[0..].ptr, 0, null);
        if (rc >= 0) return;
        const errno = std.posix.errno(rc);
        if (errno == .INTR) continue;
        return posix.map_errno(errno);
    }
    return error.Interrupted;
}
pub fn checked_change_count(count: usize) errors.Error!c_int {
    const max_count: usize = @intCast(std.math.maxInt(c_int));
    if (count > max_count) return error.InvalidArgument;
    return @intCast(count);
}

pub fn apply_changes(kq_fd: posix.Fd, changes: []const Change) errors.Error!void {
    var ignored: ?errors.Failure = null;
    return apply_changes_failure(kq_fd, changes, &ignored);
}

pub fn apply_changes_failure(
    kq_fd: posix.Fd,
    changes: []const Change,
    failure: *?errors.Failure,
) errors.Error!void {
    failure.* = null;
    const count = try checked_change_count(changes.len);
    var dummy = [1]Change{std.mem.zeroes(Change)};
    var attempt: usize = 0;
    while (attempt < retry_max) : (attempt += 1) {
        const rc = c.kevent(kq_fd.raw(), changes.ptr, count, dummy[0..].ptr, 0, null);
        if (rc >= 0) return;
        const errno = std.posix.errno(rc);
        if (errno == .INTR) continue;
        const value = posix.failure_from_errno(errno);
        failure.* = value;
        return value.kind;
    }
    failure.* = posix.failure_from_errno(.INTR);
    return error.Interrupted;
}

pub fn delete_filter(kq_fd: posix.Fd, fd: i32, filter: ChangeFilter) errors.Error!void {
    const changes = [1]Change{make_change(@intCast(fd), filter, c.EV.DELETE, 0, 0)};
    var dummy = [1]Change{std.mem.zeroes(Change)};
    var attempt: usize = 0;
    while (attempt < retry_max) : (attempt += 1) {
        const rc = c.kevent(kq_fd.raw(), changes[0..].ptr, 1, dummy[0..].ptr, 0, null);
        if (rc >= 0) return;
        const errno = std.posix.errno(rc);
        if (errno == .NOENT) return;
        if (errno == .INTR) continue;
        return posix.map_errno(errno);
    }
    return error.Interrupted;
}

pub fn add_filter(
    kq_fd: posix.Fd,
    fd: i32,
    filter: ChangeFilter,
    interest: contract.Interest,
    udata: usize,
) errors.Error!void {
    var flags: ChangeFlags = c.EV.ADD;
    if (interest.oneshot) flags |= c.EV.ONESHOT;
    const changes = [1]Change{make_change(@intCast(fd), filter, flags, 0, udata)};
    try apply_changes(kq_fd, changes[0..]);
}

pub fn add_filter_bit(
    kq_fd: posix.Fd,
    config: *const BackendConfig,
    fd: i32,
    interest: contract.Interest,
    bit: u8,
    udata: usize,
) errors.Error!void {
    if (bit == read_filter_bit) {
        if ((config.test_fail_filter_bits & read_filter_bit) != 0) return error.Os;
        try add_filter(kq_fd, fd, c.EVFILT.READ, interest, udata);
    } else if (bit == write_filter_bit) {
        if ((config.test_fail_filter_bits & write_filter_bit) != 0) return error.Os;
        try add_filter(kq_fd, fd, c.EVFILT.WRITE, interest, udata);
    } else {
        return error.InvalidArgument;
    }
}

pub fn add_slot_bits(
    kq_fd: posix.Fd,
    config: *const BackendConfig,
    slot: *HotSlot,
    interest: contract.Interest,
    bits: u8,
    udata: usize,
) errors.Error!void {
    var first_error: ?errors.Error = null;
    if ((bits & read_filter_bit) != 0) {
        if (add_filter_bit(kq_fd, config, slot.fd, interest, read_filter_bit, udata)) |_| {
            slot.filters |= read_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if ((bits & write_filter_bit) != 0) {
        if (add_filter_bit(kq_fd, config, slot.fd, interest, write_filter_bit, udata)) |_| {
            slot.filters |= write_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if (first_error) |err| return err;
}

fn delete_filter_bit(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    fd: i32,
    bit: u8,
) errors.Error!void {
    if ((config.test_fail_remove_bits & bit) != 0) {
        if (config.test_fail_remove_after > 0) {
            config.test_fail_remove_after -= 1;
        } else {
            return error.Os;
        }
    }
    if (bit == read_filter_bit) {
        try delete_filter(kq_fd, fd, c.EVFILT.READ);
    } else if (bit == write_filter_bit) {
        try delete_filter(kq_fd, fd, c.EVFILT.WRITE);
    } else if (bit == vnode_filter_bit) {
        try delete_filter(kq_fd, fd, c.EVFILT.VNODE);
    } else if (bit == proc_filter_bit) {
        try delete_filter(kq_fd, fd, c.EVFILT.PROC);
    } else {
        return error.InvalidArgument;
    }
}

pub fn remove_slot_bits(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    slot: *HotSlot,
    bits: u8,
) errors.Error!void {
    const selected = bits & slot.filters;
    var first_error: ?errors.Error = null;
    if ((selected & read_filter_bit) != 0) {
        if (delete_filter_bit(kq_fd, config, slot.fd, read_filter_bit)) |_| {
            slot.filters &= ~read_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if ((selected & write_filter_bit) != 0) {
        if (delete_filter_bit(kq_fd, config, slot.fd, write_filter_bit)) |_| {
            slot.filters &= ~write_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if ((selected & vnode_filter_bit) != 0) {
        if (delete_filter_bit(kq_fd, config, slot.fd, vnode_filter_bit)) |_| {
            slot.filters &= ~vnode_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if ((selected & proc_filter_bit) != 0) {
        if (delete_filter_bit(kq_fd, config, slot.fd, proc_filter_bit)) |_| {
            slot.filters &= ~proc_filter_bit;
        } else |err| {
            first_error = first_error orelse err;
        }
    }
    if (first_error) |err| return err;
}

/// Restores filters removed during a failed update; returns the first rollback error.
pub fn restore_removed_bits(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    slot: *HotSlot,
    old_interest: contract.Interest,
    removed_now: u8,
    udata: usize,
) ?errors.Error {
    if (removed_now == 0) return null;
    add_slot_bits(kq_fd, config, slot, old_interest, removed_now, udata) catch |err| return err;
    return null;
}

pub fn rollback_added_bits(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    slot: *HotSlot,
    added_now: u8,
) ?errors.Error {
    if (added_now == 0) return null;
    remove_slot_bits(kq_fd, config, slot, added_now) catch |err| return err;
    return null;
}

pub fn rollback_update_bits(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    slot: *HotSlot,
    old_interest: contract.Interest,
    added_now: u8,
    removed_now: u8,
    udata: usize,
) ?errors.Error {
    var rollback_err = rollback_added_bits(kq_fd, config, slot, added_now);
    if (restore_removed_bits(kq_fd, config, slot, old_interest, removed_now, udata)) |err| {
        rollback_err = rollback_err orelse err;
    }
    return rollback_err;
}

/// Removes consumed one-shot filters while preserving the first cleanup error.
pub fn remove_oneshot_filters(
    kq_fd: posix.Fd,
    config: *BackendConfig,
    slot: *HotSlot,
    interest: contract.Interest,
    first_error: *?errors.Error,
) void {
    if (!interest.oneshot or slot.filters == 0) return;
    remove_slot_bits(kq_fd, config, slot, slot.filters) catch |err| {
        first_error.* = first_error.* orelse err;
    };
}

pub const TimespecParts = struct {
    sec: u64,
    nsec: u64,
};

/// Splits nanoseconds, saturating when whole seconds exceed `max_seconds`.
pub fn split_timeout_ns(ns: u64, max_seconds: u64) TimespecParts {
    const seconds = ns / std.time.ns_per_s;
    if (seconds > max_seconds) {
        return .{ .sec = max_seconds, .nsec = std.time.ns_per_s - 1 };
    }
    return .{ .sec = seconds, .nsec = ns % std.time.ns_per_s };
}

/// Converts nanoseconds to a saturated kqueue timespec.
pub fn timespec_from_ns(ns: u64) c.timespec {
    const second_type = @TypeOf(@as(c.timespec, undefined).sec);
    const max_seconds: u64 = @intCast(std.math.maxInt(second_type));
    const parts = split_timeout_ns(ns, max_seconds);
    return .{ .sec = @intCast(parts.sec), .nsec = @intCast(parts.nsec) };
}

pub fn wait_raw(
    kq_fd: posix.Fd,
    raw_events: []Change,
    max_events: usize,
    timeout_ns: ?u64,
) errors.Error!usize {
    std.debug.assert(max_events > 0 and max_events <= raw_events.len);
    var ts: c.timespec = undefined;
    var timeout_ptr: ?*const c.timespec = null;
    if (timeout_ns) |ns| {
        ts = timespec_from_ns(ns);
        timeout_ptr = &ts;
    }
    const empty_changes = [1]Change{std.mem.zeroes(Change)};
    const rc = c.kevent(
        kq_fd.raw(),
        empty_changes[0..].ptr,
        0,
        raw_events.ptr,
        @intCast(max_events),
        timeout_ptr,
    );
    if (rc >= 0) {
        std.debug.assert(rc <= max_events);
        return @intCast(rc);
    }
    const errno = std.posix.errno(rc);
    if (errno == .INTR) return 0;
    return posix.map_errno(errno);
}

pub fn event_result(event: contract.ReadyEvent) errors.Result {
    const canceled_code: u32 = @intCast(@backingInt(std.posix.E.CANCELED));
    if (event.get_flags().canceled) {
        return .{ .failure = .{
            .kind = error.Canceled,
            .os = .{ .domain = .posix, .value = canceled_code },
        } };
    }
    if (event.result_code >= 0) {
        return .{ .progress = .{ .amount = @intCast(event.result_code) } };
    }
    const magnitude: u32 = @intCast(-@as(i64, event.result_code));
    if (magnitude == canceled_code) {
        return .{ .failure = .{
            .kind = error.Canceled,
            .os = .{ .domain = .posix, .value = magnitude },
        } };
    }
    const errno = std.enums.fromInt(std.posix.E, magnitude) orelse return .{
        .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = magnitude },
        },
    };
    return .{ .failure = posix.failure_from_errno(errno) };
}

pub fn stream_always_false(_: *const kqueue.KqueueBackend) bool {
    return false;
}

pub fn stream_unsupported_accept(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: *socket_mod.AcceptState,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_connect(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: *const anyopaque,
    _: u32,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_send(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: []const u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_recv(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: []u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_sendmsg(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: *socket_mod.DatagramSendState,
    _: []const u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_recvmsg(
    _: *kqueue.KqueueBackend,
    _: *socket_mod.Socket,
    _: *socket_mod.DatagramRecvState,
    _: []const u8,
    _: u64,
) errors.Error!contract.DatagramSubmitOutcome {
    return error.NotSupported;
}

pub fn stream_pipe_always_false(_: *const kqueue.KqueueBackend) bool {
    return false;
}

pub fn stream_unsupported_pipe_read(
    _: *kqueue.KqueueBackend,
    _: *pipe_mod.Handle,
    _: []u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_unsupported_pipe_write(
    _: *kqueue.KqueueBackend,
    _: *pipe_mod.Handle,
    _: []const u8,
    _: u64,
) errors.Error!void {
    return error.NotSupported;
}

pub fn stream_watch_pipe(
    backend: *kqueue.KqueueBackend,
    pipe: *pipe_mod.Handle,
    interest: contract.Interest,
    token: u64,
) errors.Error!void {
    if (!pipe.is_valid()) return error.InvalidArgument;
    return backend.watch_fd(pipe.posix_fd(), interest, token);
}
