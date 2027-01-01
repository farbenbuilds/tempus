//! Shared layout and metrics assertion helpers for perf gate tests.

const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

pub fn find_proof(name: []const u8) !tempus.layout.Proof {
    for (tempus.layout.proofs) |proof| {
        if (std.mem.eql(u8, proof.name, name)) return proof;
    }
    return error.MissingProof;
}

pub fn expect_proof(name: []const u8, size: usize, alignment: usize) !void {
    const proof = try find_proof(name);
    try std.testing.expectEqual(size, proof.size);
    try std.testing.expectEqual(alignment, proof.alignment);
}

pub fn expect_offset(type_name: []const u8, field: []const u8, expected: usize) !void {
    for (tempus.layout.offsets) |offset| {
        if (!std.mem.eql(u8, offset.type_name, type_name)) continue;
        if (!std.mem.eql(u8, offset.field, field)) continue;
        try std.testing.expectEqual(expected, offset.offset);
        return;
    }
    return error.MissingOffset;
}

pub fn expect_record(comptime T: type, name: []const u8, size: usize, alignment: usize) !void {
    try std.testing.expectEqual(size, @as(usize, @sizeOf(T)));
    try std.testing.expectEqual(alignment, @as(usize, @alignOf(T)));
    try expect_proof(name, size, alignment);
}

pub fn expect_field(
    comptime T: type,
    type_name: []const u8,
    comptime field: []const u8,
    offset: usize,
) !void {
    try std.testing.expectEqual(offset, @as(usize, @offsetOf(T, field)));
    try expect_offset(type_name, field, offset);
}

pub fn expect_counts(
    actual: support.CountingAllocator.Snapshot,
    alloc_calls: usize,
    resize_calls: usize,
    remap_calls: usize,
    free_calls: usize,
    bytes_allocated: usize,
    bytes_freed: usize,
    live_bytes: usize,
    peak_bytes: usize,
) !void {
    try std.testing.expectEqual(alloc_calls, actual.alloc_calls);
    try std.testing.expectEqual(resize_calls, actual.resize_calls);
    try std.testing.expectEqual(remap_calls, actual.remap_calls);
    try std.testing.expectEqual(free_calls, actual.free_calls);
    try std.testing.expectEqual(bytes_allocated, actual.bytes_allocated);
    try std.testing.expectEqual(bytes_freed, actual.bytes_freed);
    try std.testing.expectEqual(live_bytes, actual.live_bytes);
    try std.testing.expectEqual(peak_bytes, actual.peak_bytes);
}

/// Gate-suppressed wake requests still increment wake_calls, so OS wake and
/// drain syscalls stay bounded by a small multiple of presented calls.
pub fn expect_wake_syscalls_bounded(snapshot: tempus.metrics.Snapshot, max_per_call: u64) !void {
    try std.testing.expect(
        snapshot.backend.wake_syscalls <= snapshot.backend.wake_calls * max_per_call,
    );
}

pub fn expect_linux_syscall_accounting(snapshot: tempus.metrics.Snapshot, kind: tempus.BackendKind) !void {
    const backend = snapshot.backend;
    const aggregate = switch (kind) {
        .epoll => backend.poll_syscalls + backend.register_calls + backend.update_calls +
            backend.unregister_calls + backend.cancel_calls + backend.finish_calls +
            backend.wake_syscalls,
        .io_uring => backend.submit_syscalls + backend.reap_syscalls + backend.wake_syscalls,
        else => return error.UnexpectedBackend,
    };
    try std.testing.expectEqual(backend.syscalls, aggregate);
}
