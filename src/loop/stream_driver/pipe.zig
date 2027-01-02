const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const pipe_mod = @import("../../platform/pipe.zig");
const socket_mod = @import("../../platform/socket.zig");
const types = @import("types.zig");
const attach = @import("attach.zig");
const Liveness = @import("liveness.zig").Liveness;

fn reserve_slot(slots: []types.Slot) ?*types.Slot {
    for (slots) |*slot| {
        if (slot.state == .unused) return slot;
    }
    return null;
}

fn submit_direct(
    comptime Loop: type,
    loop: *Loop,
    kind: types.OpKind,
    pipe: *pipe_mod.Handle,
    slot: *types.Slot,
    token: u64,
) errors.Error!void {
    slot.mode = .direct;
    switch (kind) {
        .pipe_read => try loop.backend.stream_submit_pipe_read(pipe, slot.buffer, token),
        .pipe_write => try loop.backend.stream_submit_pipe_write(pipe, slot.buffer, token),
        else => return error.InvalidArgument,
    }
}

/// Submits a pipe read or write on driver-owned storage; loop-thread-only.
pub fn submit(
    slots: []types.Slot,
    waits: []types.WaitSlot,
    comptime Loop: type,
    loop: *Loop,
    kind: types.OpKind,
    pipe: *pipe_mod.Handle,
    bound: *handle.Handle,
    buffer: []const u8,
    context: *anyopaque,
    callback: types.CompletionCallback,
    liveness: *Liveness,
) errors.Error!u64 {
    if (kind != .pipe_read and kind != .pipe_write) return error.InvalidArgument;
    if (!pipe.is_valid()) return error.InvalidArgument;
    if (kind == .pipe_read and !pipe.kind.readable()) return error.InvalidArgument;
    if (kind == .pipe_write and !pipe.kind.writable()) return error.InvalidArgument;
    if (buffer.len == 0) return error.InvalidArgument;
    const slot = reserve_slot(slots) orelse return error.QueueFull;
    const generation = types.next_generation(slot.generation);
    const token = types.encode_token(types.slot_index(slots, slot), generation);
    slot.* = .{
        .token = token,
        .generation = generation,
        .kind = kind,
        .pipe = pipe,
        .bound_handle = bound,
        .context = context,
        .callback = callback,
        .buffer = @constCast(buffer),
    };
    liveness.set_slot_state(slot, .active);
    errdefer liveness.clear_slot(slot);

    if (loop.backend.stream_pipe_supports_direct()) {
        try submit_direct(Loop, loop, kind, pipe, slot, token);
        return token;
    }

    slot.mode = .readiness;
    if (comptime socket_mod.is_windows) return error.NotSupported;
    if (try types.try_ready_syscall(slot)) {
        liveness.set_slot_state(slot, .pending_complete);
        return token;
    }
    try attach.attach_wait(slots, waits, Loop, loop, slot, true, liveness);
    return token;
}
