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

fn expect_cancel_reaped(action: CqeAction) !void {
    switch (action) {
        .cancel_reaped => {},
        else => return error.ExpectedCancelReaped,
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
    switch (ring.classify_cqe(wake, 8, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try expect_ignore(ring.classify_cqe(timeout, 0, 0, ecanceled));
    try std.testing.expect(!ring.has_in_flight_work());
}

fn expect_wake_result_mode(
    ring: *RingState,
    mode: state.WakeMode,
    res: i32,
) !CqeAction {
    const wake = try ring.arm_wake();
    ring.mark_submitted(1);
    const generation_before = ring.wake_generation;
    const action = ring.classify_cqe_mode(wake, res, 0, ecanceled, mode);
    try std.testing.expect(!ring.wake_armed);
    try std.testing.expect(ring.wake_generation != generation_before);
    return action;
}

fn expect_wake_result(ring: *RingState, res: i32) !CqeAction {
    return expect_wake_result_mode(ring, .read_in_ring, res);
}

test "IO uring state: wake CQE result classification clears armed state and advances generation" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    switch (try expect_wake_result(&ring, 8)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try std.testing.expect(!ring.has_in_flight_work());

    const first = try ring.arm_wake();
    ring.mark_submitted(1);
    switch (ring.classify_cqe(first, 8, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    const second = try ring.arm_wake();
    ring.mark_submitted(1);
    try expect_ignore(ring.classify_cqe(first, 8, 0, ecanceled));
    try std.testing.expect(ring.wake_armed);
    switch (ring.classify_cqe(second, 8, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }

    switch (try expect_wake_result(&ring, -4)) {
        .wake_interrupted => {},
        else => return error.ExpectedWakeInterrupted,
    }
    switch (try expect_wake_result(&ring, -11)) {
        .wake_would_block => {},
        else => return error.ExpectedWakeWouldBlock,
    }
    switch (try expect_wake_result(&ring, ecanceled)) {
        .wake_canceled => {},
        else => return error.ExpectedWakeCanceled,
    }
    const protocol_results = [_]i32{ 0, 4, -9, -14, 16 };
    for (protocol_results) |res| {
        switch (try expect_wake_result(&ring, res)) {
            .wake_protocol_error => |raw| try std.testing.expectEqual(res, raw),
            else => return error.ExpectedWakeProtocolError,
        }
    }
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: poll_add wake classification accepts masks and cancellation" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const rearm_results = [_]i32{ 1, 3, 8 };
    for (rearm_results) |res| {
        switch (try expect_wake_result_mode(&ring, .poll_add_drain, res)) {
            .wake_rearm => {},
            else => return error.ExpectedWakeRearm,
        }
    }
    switch (try expect_wake_result_mode(&ring, .poll_add_drain, ecanceled)) {
        .wake_canceled => {},
        else => return error.ExpectedWakeCanceled,
    }
    switch (try expect_wake_result_mode(&ring, .poll_add_drain, -4)) {
        .wake_interrupted => {},
        else => return error.ExpectedWakeInterrupted,
    }
    const protocol_results = [_]i32{ 0, -11, -14 };
    for (protocol_results) |res| {
        switch (try expect_wake_result_mode(&ring, .poll_add_drain, res)) {
            .wake_protocol_error => |raw| try std.testing.expectEqual(res, raw),
            else => return error.ExpectedWakeProtocolError,
        }
    }
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: poll_add wake ignores stale generations and unarmed completions" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const first = try ring.arm_wake();
    ring.mark_submitted(1);
    switch (ring.classify_cqe_mode(first, 1, 0, ecanceled, .poll_add_drain)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try expect_ignore(ring.classify_cqe_mode(first, 1, 0, ecanceled, .poll_add_drain));

    const second = try ring.arm_wake();
    ring.mark_submitted(1);
    try expect_ignore(ring.classify_cqe_mode(first, 1, 0, ecanceled, .poll_add_drain));
    try std.testing.expect(ring.wake_armed);
    switch (ring.classify_cqe_mode(second, 1, 0, ecanceled, .poll_add_drain)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try expect_ignore(ring.classify_cqe_mode(second, 1, 0, ecanceled, .poll_add_drain));
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: wake cancel targets current generation and never drains" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const first_wake = try ring.arm_wake();
    ring.mark_submitted(1);
    switch (ring.classify_cqe(first_wake, 8, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }

    const rearmed = try ring.arm_wake();
    ring.mark_submitted(1);
    const cancel = try ring.begin_cancel_wake();
    try std.testing.expectEqual(rearmed, cancel.target_user_data);
    const decoded = contract.UserData.decode(cancel.cancel_user_data).?;
    try std.testing.expectEqual(contract.UserDataTag.cancel, decoded.tag);
    ring.mark_submitted(1);
    switch (ring.classify_cqe(rearmed, ecanceled, 0, ecanceled)) {
        .wake_canceled => {},
        else => return error.ExpectedWakeCanceled,
    }
    try std.testing.expect(!ring.wake_armed);
    try std.testing.expect(ring.has_in_flight_work());
    switch (ring.classify_cqe_mode(rearmed, ecanceled, 0, ecanceled, .poll_add_drain)) {
        .ignore => {},
        else => return error.ExpectedIgnore,
    }
    switch (ring.classify_cqe_mode(rearmed, ecanceled, 0, ecanceled, .read_in_ring)) {
        .ignore => {},
        else => return error.ExpectedIgnore,
    }
    try std.testing.expectEqual(@as(u32, 1), ring.in_flight_cancels);
    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, 0, 0, ecanceled));
    try std.testing.expect(!ring.has_in_flight_work());

    const rolled = try ring.arm_wake();
    ring.mark_submitted(1);
    _ = try ring.begin_cancel_wake();
    ring.rollback_cancel_control();
    try std.testing.expect(ring.wake_armed);
    try std.testing.expectEqual(@as(u32, 0), ring.in_flight_cancels);
    switch (ring.classify_cqe(rolled, 8, 0, ecanceled)) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
    try std.testing.expect(!ring.has_in_flight_work());
}
