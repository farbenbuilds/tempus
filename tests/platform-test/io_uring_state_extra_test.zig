const std = @import("std");
const tempus = @import("tempus");

const platform = tempus.platform;
const contract = platform.contract;
const state = platform.io_uring_state;

const BudgetConfig = state.BudgetConfig;
const CqeAction = state.CqeAction;
const RingState = state.RingState;

const ecanceled: i32 = -125;

fn new_ring(config: BudgetConfig) !RingState {
    var ring: RingState = undefined;
    try ring.init_in_place(std.testing.allocator, config);
    return ring;
}

fn expect_ignore(action: CqeAction) !void {
    switch (action) {
        .ignore => {},
        else => return error.ExpectedIgnore,
    }
}

fn expect_multishot_event(ring: *RingState, user_data: u64, res: i32, flags: u32) !state.MultishotEvent {
    return switch (ring.classify_cqe(user_data, res, flags, ecanceled)) {
        .multishot_event => |event| event,
        else => return error.ExpectedMultishotEvent,
    };
}

test "IO uring state: provided buffer ownership is keyed by group and buffer id" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    try ring.provided_buffers.reserve_group(0, 4);
    defer ring.provided_buffers.release_group(0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.free, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expect(ring.provided_buffers.owner(0, 100) == null);
    try std.testing.expectError(error.InvalidArgument, ring.provided_buffers.provide(0, 100));
    try std.testing.expectError(error.InvalidArgument, ring.provided_buffers.checkout(0, 0));
    try std.testing.expectError(error.InvalidArgument, ring.provided_buffers.release(0, 0));

    try ring.provided_buffers.provide(0, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expectError(error.Busy, ring.provided_buffers.provide(0, 0));
    try std.testing.expectError(error.Busy, ring.provided_buffers.release(0, 0));
    try ring.provided_buffers.checkout(0, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.consumer, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expectError(error.InvalidArgument, ring.provided_buffers.checkout(0, 0));
    try std.testing.expectError(error.Busy, ring.provided_buffers.provide(0, 0));
    try ring.provided_buffers.release(0, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.free, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expectError(error.InvalidArgument, ring.provided_buffers.release(0, 0));

    try ring.provided_buffers.provide(0, 1);
    const staged = try ring.stage_multishot(9, .recv_multishot, 0, 0xB1);
    ring.mark_submitted(1);
    const flags = state.cqe_flag_more | state.cqe_flag_buffer |
        (@as(u32, 1) << state.cqe_buffer_shift);
    const part = try expect_multishot_event(&ring, staged.user_data, 8, flags);
    try std.testing.expect(!part.terminal);
    try std.testing.expectEqual(@as(u16, 1), part.buffer_id.?);
    try std.testing.expect(part.event.get_flags().buffer_selected);
    try std.testing.expectEqual(state.ProvidedBufferOwner.consumer, ring.provided_buffers.owner(0, 1).?);

    const terminal = try expect_multishot_event(&ring, staged.user_data, -5, 0);
    try std.testing.expect(terminal.terminal);
    try std.testing.expect(!ring.has_in_flight_work());
    try std.testing.expectEqual(state.ProvidedBufferOwner.consumer, ring.provided_buffers.owner(0, 1).?);
    try ring.provided_buffers.reprovide(0, 1);
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(0, 1).?);
    ring.provided_buffers.rollback_reprovide(0, 1);
    try std.testing.expectEqual(state.ProvidedBufferOwner.consumer, ring.provided_buffers.owner(0, 1).?);
    try ring.provided_buffers.release(0, 1);
    try std.testing.expectEqual(state.ProvidedBufferOwner.free, ring.provided_buffers.owner(0, 1).?);

    const invalid = try ring.stage_multishot(9, .recv_multishot, 4, 0xB2);
    ring.mark_submitted(1);
    const bad_flags = state.cqe_flag_more | state.cqe_flag_buffer |
        (@as(u32, 50) << state.cqe_buffer_shift);
    try expect_ignore(ring.classify_cqe(invalid.user_data, 1, bad_flags, ecanceled));
    const bad_terminal = state.cqe_flag_buffer | (@as(u32, 50) << state.cqe_buffer_shift);
    try expect_ignore(ring.classify_cqe(invalid.user_data, 0, bad_terminal, ecanceled));
    try std.testing.expectEqual(@as(u32, 0), ring.active_multishot);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: distinct buffer groups do not collide on buffer id zero" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{ .max_provided_buffers = 8 });
    defer ring.deinit(gpa);

    try ring.provided_buffers.reserve_group(0, 4);
    defer ring.provided_buffers.release_group(0);
    try ring.provided_buffers.reserve_group(1, 4);
    defer ring.provided_buffers.release_group(1);
    try std.testing.expectError(error.Busy, ring.provided_buffers.reserve_group(0, 1));
    try ring.provided_buffers.provide(0, 0);
    try ring.provided_buffers.provide(1, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(1, 0).?);
    try ring.provided_buffers.checkout(1, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(0, 0).?);
    try std.testing.expectEqual(state.ProvidedBufferOwner.consumer, ring.provided_buffers.owner(1, 0).?);

    const staged = try ring.stage_multishot(9, .recv_multishot, 1, 0xC1);
    ring.mark_submitted(1);
    const flags = state.cqe_flag_buffer | (@as(u32, 0) << state.cqe_buffer_shift);
    try expect_ignore(ring.classify_cqe(staged.user_data, 1, flags, ecanceled));
    try std.testing.expectEqual(state.ProvidedBufferOwner.kernel, ring.provided_buffers.owner(0, 0).?);
    try ring.provided_buffers.release(1, 0);
    try std.testing.expectEqual(state.ProvidedBufferOwner.free, ring.provided_buffers.owner(1, 0).?);
}

test "IO uring state: timeout control shares cancel reserve and cleanup mode adds one slot" {
    const gpa = std.testing.allocator;
    const config: BudgetConfig = .{ .cq_cancel_reserve = 2 };
    var ring = try new_ring(config);
    defer ring.deinit(gpa);

    const wake = try ring.arm_wake();
    const timeout = try ring.stage_timeout();
    try std.testing.expectError(error.QueueFull, ring.stage_timeout());
    try std.testing.expectError(error.QueueFull, ring.begin_cancel_timeouts());
    ring.mark_submitted(2);
    ring.cleanup_mode = true;
    const cancel = try ring.begin_cancel_timeouts();
    try std.testing.expectEqual(timeout, cancel.target_user_data);
    try std.testing.expectError(error.QueueFull, ring.begin_cancel_wake());
    ring.rollback_cancel_control();
    ring.cleanup_mode = false;
    switch (ring.classify_cqe(wake, 0, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try expect_ignore(ring.classify_cqe(timeout, 0, 0, ecanceled));
    try std.testing.expect(!ring.has_in_flight_work());
}
