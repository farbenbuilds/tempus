const std = @import("std");
const tempus = @import("tempus");

const platform = tempus.platform;

const contract = platform.contract;

const state = platform.io_uring_state;

const BudgetConfig = state.BudgetConfig;

const CqeAction = state.CqeAction;

const OpId = state.OpId;

const OpKind = state.OpKind;

const RingState = state.RingState;

const ecanceled: i32 = -125;

fn new_ring(config: BudgetConfig) !RingState {
    var ring: RingState = undefined;
    try ring.init_in_place(std.testing.allocator, config);
    return ring;
}

fn expect_invalid(config: BudgetConfig) !void {
    try std.testing.expectError(error.InvalidArgument, config.validate());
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

fn expect_wake_rearm(action: CqeAction) !void {
    switch (action) {
        .wake_rearm => {},
        else => return error.ExpectedWakeRearm,
    }
}

fn expect_oneshot_complete(ring: *RingState, user_data: u64, res: i32) !contract.ReadyEvent {
    return switch (ring.classify_cqe(user_data, res, 0, ecanceled)) {
        .oneshot_complete => |event| event,
        else => error.ExpectedOneshotComplete,
    };
}

fn expect_multishot_event(ring: *RingState, user_data: u64, res: i32, flags: u32) !state.MultishotEvent {
    return switch (ring.classify_cqe(user_data, res, flags, ecanceled)) {
        .multishot_event => |event| event,
        else => error.ExpectedMultishotEvent,
    };
}

test "IO uring state: layout constants and budget validation" {
    try std.testing.expectEqual(@as(u32, 1), state.cqe_flag_buffer);
    try std.testing.expectEqual(@as(u32, 2), state.cqe_flag_more);
    try std.testing.expectEqual(@as(u5, 16), state.cqe_buffer_shift);
    try std.testing.expectEqual(@as(u8, 0), @as(u8, @backingInt(state.OneshotState.unused)));
    try std.testing.expectEqual(@as(u8, 3), @as(u8, @backingInt(state.OneshotState.cancel_requested)));
    try std.testing.expectEqual(@as(u8, 10), @as(u8, @backingInt(OpKind.recv_multishot)));
    try (BudgetConfig{}).validate();
    const boundary: BudgetConfig = .{
        .sq_entries = 4,
        .cq_entries = 11,
        .cq_cancel_reserve = 2,
        .max_oneshot = 4,
        .max_multishot = 4,
        .max_provided_buffers = 1,
    };
    try boundary.validate();
    try expect_invalid(.{
        .sq_entries = 4,
        .cq_entries = 10,
        .cq_cancel_reserve = 2,
        .max_oneshot = 4,
        .max_multishot = 4,
        .max_provided_buffers = 1,
    });
    try (BudgetConfig{ .cq_entries = 97 }).validate();
    try expect_invalid(.{ .cq_entries = 96 });
    try (BudgetConfig{
        .max_oneshot = (1 << 24) - 1,
        .max_multishot = 1,
        .cq_entries = (1 << 24) + 17,
    }).validate();
    try expect_invalid(.{ .max_oneshot = 1 << 24, .max_multishot = 1, .cq_entries = (1 << 24) + 17 });
    try expect_invalid(.{
        .max_oneshot = std.math.maxInt(u32),
        .max_multishot = std.math.maxInt(u32),
        .cq_cancel_reserve = std.math.maxInt(u32),
        .cq_entries = std.math.maxInt(u32),
    });
    try expect_invalid(.{ .sq_entries = 0 });
    try expect_invalid(.{ .cq_entries = 16, .cq_cancel_reserve = 16 });
    try expect_invalid(.{ .cq_cancel_reserve = 0 });
    try expect_invalid(.{ .max_oneshot = 0 });
    try expect_invalid(.{ .max_multishot = 0 });
    try expect_invalid(.{ .max_oneshot = 1 << 24, .max_multishot = 1 });
    try expect_invalid(.{ .max_provided_buffers = 0 });
}

test "IO uring state: invalid op kinds and stale ids are rejected" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    try std.testing.expectError(error.InvalidArgument, ring.stage_oneshot(1, .accept_multishot, 1, false));
    try std.testing.expectError(error.InvalidArgument, ring.stage_oneshot(1, .recv_multishot, 1, false));
    try std.testing.expectError(error.InvalidArgument, ring.stage_multishot(1, .read, 1, 1));
    try std.testing.expectError(error.InvalidArgument, ring.begin_cancel_oneshot(OpId.invalid));
    try std.testing.expectError(error.InvalidArgument, ring.begin_cancel_multishot(OpId.invalid));

    const staged = try ring.stage_oneshot(5, .read, 0x77, true);
    ring.mark_submitted(1);
    _ = try expect_oneshot_complete(&ring, staged.user_data, 2);
    try std.testing.expectError(error.InvalidArgument, ring.begin_cancel_oneshot(staged.id));
    try std.testing.expect(!ring.is_buffer_pinned(staged.id));
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: cancel CQE before target CQE keeps buffer pinned" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const staged = try ring.stage_oneshot(7, .read, 0xAA, true);
    try std.testing.expect(staged.id.is_valid());
    const decoded = contract.UserData.decode(staged.user_data).?;
    try std.testing.expectEqual(contract.UserDataTag.oneshot, decoded.tag);
    try std.testing.expectEqual(@as(u24, @intCast(staged.id.index)), decoded.index);
    try std.testing.expectEqual(staged.id.generation, decoded.generation);
    ring.mark_submitted(1);
    try std.testing.expect(ring.is_buffer_pinned(staged.id));

    const cancel = try ring.begin_cancel_oneshot(staged.id);
    try std.testing.expectEqual(staged.user_data, cancel.target_user_data);
    const cancel_decoded = contract.UserData.decode(cancel.cancel_user_data).?;
    try std.testing.expectEqual(contract.UserDataTag.cancel, cancel_decoded.tag);
    try std.testing.expectEqual(decoded.index, cancel_decoded.index);
    try std.testing.expectEqual(decoded.generation, cancel_decoded.generation);
    ring.mark_submitted(1);
    try std.testing.expectError(error.Busy, ring.begin_cancel_oneshot(staged.id));

    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, ecanceled, 0, ecanceled));
    try std.testing.expect(ring.is_buffer_pinned(staged.id));
    try std.testing.expect(ring.has_in_flight_work());

    const event = try expect_oneshot_complete(&ring, staged.user_data, ecanceled);
    try std.testing.expectEqual(@as(u64, 0xAA), event.token);
    try std.testing.expectEqual(ecanceled, event.result_code);
    try std.testing.expect(event.get_flags().canceled);
    try std.testing.expect(!event.get_flags().more);
    try std.testing.expect(!ring.is_buffer_pinned(staged.id));
    try std.testing.expect(!ring.has_in_flight_work());
    try expect_ignore(ring.classify_cqe(staged.user_data, 0, 0, ecanceled));
}

test "IO uring state: target CQE before late cancel CQE allows immediate slot reuse" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const first = try ring.stage_oneshot(7, .read, 0x11, true);
    ring.mark_submitted(1);
    const cancel = try ring.begin_cancel_oneshot(first.id);
    ring.mark_submitted(1);

    const first_event = try expect_oneshot_complete(&ring, first.user_data, 5);
    try std.testing.expectEqual(@as(u64, 0x11), first_event.token);
    try std.testing.expectEqual(@as(i32, 5), first_event.result_code);
    try std.testing.expect(!first_event.get_flags().canceled);
    try std.testing.expect(!ring.is_buffer_pinned(first.id));

    const second = try ring.stage_oneshot(8, .write, 0x22, true);
    try std.testing.expectEqual(first.id.index, second.id.index);
    try std.testing.expect(second.id.generation != first.id.generation);
    ring.mark_submitted(1);
    try std.testing.expect(ring.is_buffer_pinned(second.id));

    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, ecanceled, 0, ecanceled));
    try std.testing.expect(ring.is_buffer_pinned(second.id));
    const live_slot = &ring.oneshots[@as(usize, second.id.index)];
    try std.testing.expect(!live_slot.get_flags().cancel_cqe_seen);
    try std.testing.expect(ring.has_in_flight_work());

    const second_event = try expect_oneshot_complete(&ring, second.user_data, 3);
    try std.testing.expectEqual(@as(u64, 0x22), second_event.token);
    try std.testing.expectEqual(@as(i32, 3), second_event.result_code);
    try std.testing.expect(!ring.is_buffer_pinned(second.id));
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: multishot F_MORE stays active and terminal CQE releases slot" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const staged = try ring.stage_multishot(9, .accept_multishot, 5, 0xCC);
    try std.testing.expect(staged.id.is_valid());
    const decoded = contract.UserData.decode(staged.user_data).?;
    try std.testing.expectEqual(contract.UserDataTag.multishot, decoded.tag);
    ring.mark_submitted(1);

    const first = try expect_multishot_event(&ring, staged.user_data, 4, state.cqe_flag_more);
    try std.testing.expectEqual(@as(u64, 0xCC), first.event.token);
    try std.testing.expectEqual(@as(i32, 4), first.event.result_code);
    try std.testing.expect(first.event.get_flags().more);
    try std.testing.expect(!first.event.get_flags().canceled);
    try std.testing.expect(!first.terminal);
    try std.testing.expect(first.buffer_id == null);
    try std.testing.expect(ring.has_in_flight_work());
    const index: usize = @intCast(staged.id.index);
    try std.testing.expectEqual(@as(u32, 1), ring.multishots[index].deliveries);

    const second = try expect_multishot_event(&ring, staged.user_data, 5, state.cqe_flag_more);
    try std.testing.expect(!second.terminal);
    try std.testing.expectEqual(@as(u32, 2), ring.multishots[index].deliveries);

    const terminal = try expect_multishot_event(&ring, staged.user_data, 0, 0);
    try std.testing.expect(terminal.terminal);
    try std.testing.expectEqual(@as(u64, 0xCC), terminal.event.token);
    try std.testing.expect(!terminal.event.get_flags().more);
    try std.testing.expect(!ring.has_in_flight_work());
    try expect_ignore(ring.classify_cqe(staged.user_data, 0, 0, ecanceled));

    const reused = try ring.stage_multishot(10, .recv_multishot, 2, 0xDD);
    try std.testing.expectEqual(staged.id.index, reused.id.index);
    try std.testing.expect(reused.id.generation != staged.id.generation);
    ring.mark_submitted(1);
    try expect_ignore(ring.classify_cqe(staged.user_data, 0, 0, ecanceled));
    try std.testing.expect(ring.has_in_flight_work());

    const live = try expect_multishot_event(&ring, reused.user_data, 7, state.cqe_flag_more);
    try std.testing.expectEqual(@as(u64, 0xDD), live.event.token);
    try std.testing.expect(!live.terminal);

    const error_terminal = try expect_multishot_event(&ring, reused.user_data, -5, 0);
    try std.testing.expect(error_terminal.terminal);
    try std.testing.expectEqual(@as(i32, -5), error_terminal.event.result_code);
    try std.testing.expect(!error_terminal.event.get_flags().canceled);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: timeout staging, rollback, and timeout CQE accounting" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const rolled = try ring.stage_timeout();
    try std.testing.expectEqual(@as(u32, 1), ring.in_flight_timeouts);
    try std.testing.expect(ring.has_in_flight_work());
    ring.rollback_timeout();
    try std.testing.expectEqual(@as(u32, 0), ring.in_flight_timeouts);
    try std.testing.expect(!ring.has_in_flight_work());

    const first = try ring.stage_timeout();
    const second = try ring.stage_timeout();
    try std.testing.expectEqual(rolled, first);
    try std.testing.expectEqual(first, second);
    ring.mark_submitted(2);
    try std.testing.expectEqual(@as(u32, 2), ring.in_flight_timeouts);
    try std.testing.expect(ring.has_in_flight_work());
    try expect_ignore(ring.classify_cqe(first, 0, 0, ecanceled));
    try std.testing.expectEqual(@as(u32, 1), ring.in_flight_timeouts);
    try std.testing.expect(ring.has_in_flight_work());
    try expect_ignore(ring.classify_cqe(second, 0, 0, ecanceled));
    try std.testing.expectEqual(@as(u32, 0), ring.in_flight_timeouts);
    try std.testing.expect(!ring.has_in_flight_work());
    try expect_ignore(ring.classify_cqe(second, 0, 0, ecanceled));
    try std.testing.expectEqual(@as(u32, 0), ring.in_flight_timeouts);
}

test "IO uring state: reserved CQ headroom keeps control SQEs accepted" {
    const gpa = std.testing.allocator;
    const config: BudgetConfig = .{
        .sq_entries = 8,
        .cq_entries = 9,
        .cq_cancel_reserve = 2,
        .max_oneshot = 4,
        .max_multishot = 2,
        .max_provided_buffers = 4,
    };
    try std.testing.expectEqual(
        @as(u64, config.cq_entries),
        @as(u64, config.max_oneshot) + config.max_multishot + config.cq_cancel_reserve + 1,
    );

    var ring = try new_ring(config);
    defer ring.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 7), ring.user_cq_limit());

    var oneshots: [4]state.StageResult = undefined;
    for (&oneshots, 0..) |*staged, index| {
        staged.* = try ring.stage_oneshot(3 + @as(i32, @intCast(index)), .read, 0x10 + index, false);
    }
    const multi_a = try ring.stage_multishot(7, .accept_multishot, 1, 0x20);
    const multi_b = try ring.stage_multishot(8, .accept_multishot, 1, 0x21);
    try std.testing.expectEqual(@as(u32, 6), ring.used_user_cq());
    try std.testing.expectError(error.QueueFull, ring.stage_oneshot(9, .poll_add, 0x22, false));
    try std.testing.expectError(error.QueueFull, ring.stage_multishot(9, .accept_multishot, 1, 0x23));

    const cancel = try ring.begin_cancel_oneshot(oneshots[0].id);
    const wake = try ring.arm_wake();
    try std.testing.expectError(error.Busy, ring.arm_wake());
    try std.testing.expectError(error.QueueFull, ring.begin_cancel_oneshot(oneshots[1].id));
    ring.mark_submitted(8);
    try std.testing.expect(ring.has_in_flight_work());

    try expect_wake_rearm(ring.classify_cqe(wake, 8, 0, ecanceled));
    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, ecanceled, 0, ecanceled));
    _ = try expect_oneshot_complete(&ring, oneshots[0].user_data, ecanceled);
    for (oneshots[1..]) |staged| {
        _ = try expect_oneshot_complete(&ring, staged.user_data, 6);
    }
    for ([_]state.StageResult{ multi_a, multi_b }) |staged| {
        _ = try expect_multishot_event(&ring, staged.user_data, 0, 0);
    }
    try std.testing.expectEqual(@as(u32, 0), ring.used_user_cq());
    try std.testing.expect(!ring.has_in_flight_work());

    const recovered = try ring.stage_multishot(8, .accept_multishot, 2, 0x24);
    ring.mark_submitted(1);
    _ = try expect_multishot_event(&ring, recovered.user_data, 0, 0);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: SQ staging capacity returns QueueFull" {
    const gpa = std.testing.allocator;
    const config: BudgetConfig = .{
        .sq_entries = 2,
        .cq_entries = 9,
        .cq_cancel_reserve = 2,
        .max_oneshot = 4,
        .max_multishot = 2,
        .max_provided_buffers = 2,
    };

    var ring = try new_ring(config);
    defer ring.deinit(gpa);

    const first = try ring.stage_oneshot(1, .read, 1, false);
    const second = try ring.stage_oneshot(2, .write, 2, false);
    try std.testing.expectError(error.QueueFull, ring.stage_oneshot(3, .read, 3, false));
    try std.testing.expectError(error.QueueFull, ring.arm_wake());
    ring.mark_submitted(2);
    const wake = try ring.arm_wake();
    ring.mark_submitted(1);
    try expect_wake_rearm(ring.classify_cqe(wake, 8, 0, ecanceled));
    _ = try expect_oneshot_complete(&ring, first.user_data, 1);
    _ = try expect_oneshot_complete(&ring, second.user_data, 2);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: multishot cancel uses distinct cancel index namespace" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const oneshot = try ring.stage_oneshot(3, .read, 0x41, true);
    const multi = try ring.stage_multishot(4, .accept_multishot, 1, 0x42);
    ring.mark_submitted(2);
    const cancel = try ring.begin_cancel_multishot(multi.id);
    try std.testing.expectEqual(multi.user_data, cancel.target_user_data);
    const decoded = contract.UserData.decode(cancel.cancel_user_data).?;
    try std.testing.expectEqual(contract.UserDataTag.cancel, decoded.tag);
    const expected_index: u24 = @intCast(ring.config.max_oneshot + multi.id.index);
    try std.testing.expectEqual(expected_index, decoded.index);
    try std.testing.expect(decoded.index >= @as(u24, @intCast(ring.config.max_oneshot)));
    ring.mark_submitted(1);
    try std.testing.expectError(error.Busy, ring.begin_cancel_multishot(multi.id));

    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, ecanceled, 0, ecanceled));
    try std.testing.expect(ring.is_buffer_pinned(oneshot.id));
    const live_oneshot = ring.oneshots[@as(usize, oneshot.id.index)];
    try std.testing.expect(!live_oneshot.get_flags().cancel_cqe_seen);
    try std.testing.expect(ring.has_in_flight_work());

    const terminal = try expect_multishot_event(&ring, multi.user_data, 0, 0);
    try std.testing.expect(terminal.terminal);
    try std.testing.expectEqual(@as(u64, 0x42), terminal.event.token);
    _ = try expect_oneshot_complete(&ring, oneshot.user_data, 9);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: wake arm rearm rejects stale generation and mark_submitted is FIFO" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const first = try ring.stage_oneshot(3, .read, 0x31, false);
    const second = try ring.stage_oneshot(4, .write, 0x32, false);
    const staged_state: u8 = @backingInt(state.OneshotState.staged);
    const submitted_state: u8 = @backingInt(state.OneshotState.submitted);
    try std.testing.expectEqual(staged_state, ring.oneshots[0].state);
    try std.testing.expectEqual(staged_state, ring.oneshots[1].state);
    ring.mark_submitted(1);
    try std.testing.expectEqual(submitted_state, ring.oneshots[0].state);
    try std.testing.expectEqual(staged_state, ring.oneshots[1].state);
    ring.mark_submitted(1);
    try std.testing.expectEqual(submitted_state, ring.oneshots[1].state);

    const first_wake = try ring.arm_wake();
    const decoded = contract.UserData.decode(first_wake).?;
    try std.testing.expectEqual(contract.UserDataTag.wake, decoded.tag);
    try std.testing.expectEqual(@as(u24, 0), decoded.index);
    try std.testing.expectError(error.Busy, ring.arm_wake());
    ring.mark_submitted(1);
    try expect_wake_rearm(ring.classify_cqe(first_wake, 8, 0, ecanceled));
    try expect_ignore(ring.classify_cqe(first_wake, 8, 0, ecanceled));

    const second_wake = try ring.arm_wake();
    const second_decoded = contract.UserData.decode(second_wake).?;
    try std.testing.expect(second_decoded.generation != decoded.generation);
    ring.mark_submitted(1);
    try expect_ignore(ring.classify_cqe(first_wake, 8, 0, ecanceled));
    try expect_wake_rearm(ring.classify_cqe(second_wake, 8, 0, ecanceled));
    try expect_ignore(ring.classify_cqe(second_wake, 8, 0, ecanceled));

    _ = try expect_oneshot_complete(&ring, first.user_data, 1);
    _ = try expect_oneshot_complete(&ring, second.user_data, 2);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: staged order tracks wake and cancel_requested survives submit" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const wake = try ring.arm_wake();
    try std.testing.expect(ring.has_in_flight_work());
    try std.testing.expect(!ring.has_user_work());
    const op = try ring.stage_oneshot(3, .read, 0x71, false);
    const staged_state: u8 = @backingInt(state.OneshotState.staged);
    const submitted_state: u8 = @backingInt(state.OneshotState.submitted);
    ring.mark_submitted(1);
    try std.testing.expectEqual(staged_state, ring.oneshots[@as(usize, op.id.index)].state);
    ring.mark_submitted(1);
    try std.testing.expectEqual(submitted_state, ring.oneshots[@as(usize, op.id.index)].state);
    try std.testing.expect(ring.has_user_work());
    try expect_wake_rearm(ring.classify_cqe(wake, 8, 0, ecanceled));
    _ = try expect_oneshot_complete(&ring, op.user_data, 1);
    try std.testing.expect(!ring.has_in_flight_work());

    const staged = try ring.stage_oneshot(4, .read, 0x81, false);
    const cancel = try ring.begin_cancel_oneshot(staged.id);
    ring.mark_submitted(2);
    const cancel_state: u8 = @backingInt(state.OneshotState.cancel_requested);
    try std.testing.expectEqual(cancel_state, ring.oneshots[@as(usize, staged.id.index)].state);
    try expect_cancel_reaped(ring.classify_cqe(cancel.cancel_user_data, ecanceled, 0, ecanceled));
    _ = try expect_oneshot_complete(&ring, staged.user_data, ecanceled);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: rollback helpers restore staged state and counters" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    _ = try ring.arm_wake();
    ring.rollback_wake();
    try std.testing.expect(!ring.wake_armed);
    try std.testing.expectEqual(@as(u32, 0), ring.staged_sqes);

    const one = try ring.stage_oneshot(3, .read, 1, true);
    ring.rollback_oneshot(one.id);
    const two = try ring.stage_oneshot(3, .read, 2, true);
    try std.testing.expect(two.id.generation != one.id.generation);
    _ = try ring.begin_cancel_oneshot(two.id);
    ring.rollback_cancel_oneshot(two.id, .staged);
    ring.mark_submitted(1);
    _ = try ring.begin_cancel_oneshot(two.id);
    ring.rollback_cancel_oneshot(two.id, .submitted);
    const submitted: u8 = @backingInt(state.OneshotState.submitted);
    try std.testing.expectEqual(submitted, ring.oneshots[@as(usize, two.id.index)].state);
    const multi = try ring.stage_multishot(4, .accept_multishot, 1, 3);
    _ = try ring.begin_cancel_multishot(multi.id);
    ring.rollback_cancel_multishot(multi.id);
    const active: u8 = @backingInt(state.MultishotState.active);
    try std.testing.expectEqual(active, ring.multishots[@as(usize, multi.id.index)].state);
    ring.rollback_multishot(multi.id);
    try std.testing.expectEqual(@as(u32, 0), ring.staged_sqes);
    try std.testing.expectEqual(@as(u32, 0), ring.staged_order_len);
    try std.testing.expectEqual(@as(u32, 1), ring.in_flight_oneshot);
    try std.testing.expect(ring.active_multishot == 0 and ring.in_flight_cancels == 0);
    _ = try expect_oneshot_complete(&ring, two.user_data, 1);
    try std.testing.expect(!ring.has_in_flight_work());
}

test "IO uring state: duplicate cancel CQE is ignored without undercounting" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const a = try ring.stage_oneshot(3, .read, 1, false);
    const b = try ring.stage_oneshot(4, .write, 2, false);
    ring.mark_submitted(2);
    const ca = try ring.begin_cancel_oneshot(a.id);
    const cb = try ring.begin_cancel_oneshot(b.id);
    ring.mark_submitted(2);
    try std.testing.expectEqual(@as(u32, 2), ring.in_flight_cancels);
    try expect_cancel_reaped(ring.classify_cqe(ca.cancel_user_data, ecanceled, 0, ecanceled));
    try expect_ignore(ring.classify_cqe(ca.cancel_user_data, ecanceled, 0, ecanceled));
    try std.testing.expectEqual(@as(u32, 1), ring.in_flight_cancels);
    try expect_cancel_reaped(ring.classify_cqe(cb.cancel_user_data, ecanceled, 0, ecanceled));
    try expect_ignore(ring.classify_cqe(cb.cancel_user_data, ecanceled, 0, ecanceled));
    try std.testing.expectEqual(@as(u32, 0), ring.in_flight_cancels);
    _ = try expect_oneshot_complete(&ring, a.user_data, ecanceled);
    _ = try expect_oneshot_complete(&ring, b.user_data, ecanceled);
    try expect_ignore(ring.classify_cqe(ca.cancel_user_data, ecanceled, 0, ecanceled));
}

test "IO uring state: poll_add CQE interest follows ready mask and errors stay empty" {
    const gpa = std.testing.allocator;
    var ring = try new_ring(.{});
    defer ring.deinit(gpa);

    const poll = try ring.stage_oneshot(3, .poll_add, 0x77, false);
    ring.mark_submitted(1);
    const ready = try expect_oneshot_complete(&ring, poll.user_data, 1 | 4 | 16 | 0x2000);
    try std.testing.expectEqual(@as(u64, 0x77), ready.token);
    try std.testing.expect(ready.get_interest().readable);
    try std.testing.expect(ready.get_interest().writable);
    try std.testing.expect(ready.get_interest().hangup);
    try std.testing.expect(ready.get_interest().rdhup);
    try std.testing.expect(!ready.get_interest().error_event);

    const failed = try ring.stage_oneshot(4, .poll_add, 0x78, false);
    ring.mark_submitted(1);
    const error_event = try expect_oneshot_complete(&ring, failed.user_data, 8);
    try std.testing.expect(error_event.get_interest().error_event);
    try std.testing.expect(!error_event.get_interest().readable);
    try std.testing.expect(!error_event.get_interest().writable);

    const canceled = try ring.stage_oneshot(5, .poll_add, 0x79, false);
    ring.mark_submitted(1);
    const canceled_event = try expect_oneshot_complete(&ring, canceled.user_data, ecanceled);
    try std.testing.expect(canceled_event.get_flags().canceled);
    try std.testing.expect(!canceled_event.get_interest().readable);
    try std.testing.expect(!canceled_event.get_interest().writable);
    try std.testing.expect(!canceled_event.get_interest().error_event);
    try std.testing.expect(!canceled_event.get_interest().hangup);
    try std.testing.expect(!canceled_event.get_interest().rdhup);

    const read_op = try ring.stage_oneshot(6, .read, 0x7a, false);
    ring.mark_submitted(1);
    const read_event = try expect_oneshot_complete(&ring, read_op.user_data, 4);
    try std.testing.expect(!read_event.get_interest().readable);
    try std.testing.expect(!read_event.get_interest().writable);
    try std.testing.expect(!read_event.get_interest().error_event);
    try std.testing.expect(!read_event.get_interest().hangup);
    try std.testing.expect(!read_event.get_interest().rdhup);
}

test "Platform signatures: io_uring slots clear through concrete methods" {
    comptime {
        std.debug.assert(@TypeOf(state.OneshotSlot.clear) == fn (*state.OneshotSlot) void);
        std.debug.assert(@TypeOf(state.MultishotSlot.clear) == fn (*state.MultishotSlot) void);
    }
}
