//! Pure io_uring CQE classification over RingState ownership.

const std = @import("std");
const contract = @import("../contract.zig");
const types = @import("types.zig");
const state = @import("state.zig");

const RingState = state.RingState;
const Event = contract.ReadyEvent;
const Decoded = contract.UserData.Decoded;
const CqeAction = types.CqeAction;

pub fn classify_cqe(ring: *RingState, user_data: u64, res: i32, flags: u32, ec: i32) CqeAction {
    return classify_cqe_mode(ring, user_data, res, flags, ec, .read_in_ring);
}

pub fn classify_cqe_mode(
    ring: *RingState,
    data: u64,
    res: i32,
    flags: u32,
    ec: i32,
    mode: types.WakeMode,
) CqeAction {
    const decoded = contract.UserData.decode(data) orelse return .ignore;
    return switch (decoded.tag) {
        .timeout => classify_timeout(ring),
        .wake => classify_wake(ring, decoded, res, ec, mode),
        .cancel => classify_cancel(ring, decoded),
        .oneshot => classify_oneshot(ring, decoded, res, ec),
        .multishot => classify_multishot(ring, decoded, res, flags, ec),
    };
}

fn classify_timeout(ring: *RingState) CqeAction {
    if (ring.in_flight_timeouts == 0) return .ignore;
    ring.in_flight_timeouts -= 1;
    return .ignore;
}

fn classify_wake(ring: *RingState, decoded: Decoded, res: i32, ec: i32, mode: types.WakeMode) CqeAction {
    if (!ring.wake_armed) return .ignore;
    if (decoded.generation != ring.wake_generation) return .ignore;
    ring.wake_armed = false;
    ring.wake_generation = types.OpId.next_generation(ring.wake_generation);
    return types.classify_wake_result(mode, res, ec);
}

fn classify_cancel(ring: *RingState, decoded: Decoded) CqeAction {
    if (ring.in_flight_cancels == 0) return .ignore;
    const index: usize = @intCast(decoded.index);
    if (index < ring.oneshots.len) {
        const slot = &ring.oneshots[index];
        const live = slot.state != @backingInt(state.OneshotState.unused) and
            slot.generation == decoded.generation;
        if (live) {
            if (slot.get_state() != .cancel_requested) return .ignore;
            var flags = slot.get_flags();
            if (flags.cancel_cqe_seen) return .ignore;
            flags.cancel_cqe_seen = true;
            slot.set_flags(flags);
        }
    }

    ring.in_flight_cancels -= 1;
    return .cancel_reaped;
}

fn classify_oneshot(ring: *RingState, decoded: Decoded, res: i32, ec: i32) CqeAction {
    const index: usize = @intCast(decoded.index);
    if (index >= ring.oneshots.len) return .ignore;
    const slot = &ring.oneshots[index];
    if (slot.state == @backingInt(state.OneshotState.unused)) return .ignore;
    if (slot.generation != decoded.generation) return .ignore;

    const token = slot.token;
    const poll_add = slot.op_kind == @backingInt(types.OpKind.poll_add);
    const discard = slot.get_flags().discard_completion;
    ring.release_oneshot_slot(index);
    std.debug.assert(ring.in_flight_oneshot > 0);
    ring.in_flight_oneshot -= 1;
    if (discard) return .ignore;

    var event: Event = .{ .token = token, .result_code = res };
    if (poll_add and res >= 0) event.set_interest(types.translate_poll_mask(@intCast(res)));
    event.set_flags(.{ .canceled = res == ec });
    return .{ .oneshot_complete = event };
}

fn release_multishot(ring: *RingState, index: usize) void {
    ring.release_multishot_slot(index);
    std.debug.assert(ring.active_multishot > 0);
    ring.active_multishot -= 1;
}

fn classify_multishot(ring: *RingState, decoded: Decoded, res: i32, flags: u32, ec: i32) CqeAction {
    const index: usize = @intCast(decoded.index);
    if (index >= ring.multishots.len) return .ignore;
    const slot = &ring.multishots[index];
    if (slot.state == @backingInt(state.MultishotState.unused)) return .ignore;
    if (slot.generation != decoded.generation) return .ignore;

    const has_more = (flags & types.cqe_flag_more) != 0;
    const has_buf = (flags & types.cqe_flag_buffer) != 0;
    var buf_id: u16 = 0;
    if (has_buf) {
        buf_id = @truncate(flags >> types.cqe_buffer_shift);
        // A kernel-reported buffer id must already be kernel-owned; release terminal slots anyway.
        ring.provided_buffers.checkout(slot.group_id, buf_id) catch {
            if (!has_more) release_multishot(ring, index);
            return .ignore;
        };
    }

    const token = slot.token;
    slot.deliveries +|= 1;
    var event: Event = .{ .token = token, .result_code = res };
    event.set_flags(.{ .canceled = res == ec, .more = has_more, .buffer_selected = has_buf });
    const terminal = !has_more;
    if (terminal) release_multishot(ring, index);

    const multishot_event: state.MultishotEvent = .{
        .event = event,
        .terminal = terminal,
        .buffer_id = if (has_buf) buf_id else null,
    };
    return .{ .multishot_event = multishot_event };
}
