const std = @import("std");
const tempus = @import("tempus");
const support = @import("support");

const Loop = tempus.LoopType(support.FakeBackend, *support.Clock);
const ops = tempus.loop.ops;
const gpa = std.testing.allocator;

fn noop_callback(_: *tempus.Request) void {}

test "Loop ops: rollback_submitted_request returns true unless a cancel won" {
    var clock: support.Clock = .{};
    var loop: Loop = undefined;
    try loop.init_in_place(gpa, &clock, .{});
    defer loop.deinit(gpa);
    const io = std.testing.io;

    var submitted: tempus.Request = undefined;
    submitted.init_in_place(noop_callback, null);
    try loop.submit_request(&submitted);
    try std.testing.expectEqual(
        tempus.RequestState.submitted,
        submitted.load_control_atomic().state,
    );
    try std.testing.expect(ops.rollback_submitted_request(Loop, &loop, &submitted));
    try std.testing.expectEqual(tempus.RequestState.idle, submitted.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u64, 0), submitted.hot.sequence);

    var queued: tempus.Request = undefined;
    queued.init_in_place(noop_callback, null);
    try loop.submit_request(&queued);
    try loop.enqueue_request(&queued);
    try std.testing.expectEqual(tempus.RequestState.queued, queued.load_control_atomic().state);
    try std.testing.expect(ops.rollback_submitted_request(Loop, &loop, &queued));
    try std.testing.expectEqual(tempus.RequestState.idle, queued.load_control_atomic().state);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(@as(u64, 0), queued.hot.sequence);

    var canceled: tempus.Request = undefined;
    canceled.init_in_place(noop_callback, null);
    try loop.submit_request(&canceled);
    try loop.enqueue_request(&canceled);
    const sequence_before = canceled.hot.sequence;
    const cancel_tr = canceled.try_cancel_atomic();
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, cancel_tr.outcome);
    const ctrl_before = canceled.load_control_atomic();
    try std.testing.expect(!ops.rollback_submitted_request(Loop, &loop, &canceled));
    try std.testing.expectEqual(@as(u32, 1), loop.pending_requests);
    try std.testing.expectEqual(sequence_before, canceled.hot.sequence);
    const ctrl_after = canceled.load_control_atomic();
    try std.testing.expectEqual(@backingInt(ctrl_before), @backingInt(ctrl_after));
    try std.testing.expectEqual(tempus.RequestState.completing, ctrl_after.state);
    try std.testing.expect(ctrl_after.flags.cancel_requested);
    try std.testing.expectEqual(tempus.RequestCancelOutcome.accepted, ctrl_after.cancel_outcome);

    try ops.publish_canceled_request(
        Loop,
        &loop,
        io,
        &canceled,
        .{ .failure = .{ .kind = error.Canceled } },
    );
    try loop.run_now(io);
    try std.testing.expectEqual(@as(u32, 0), loop.pending_requests);
    try std.testing.expectEqual(tempus.RequestState.idle, canceled.load_control_atomic().state);
}
