const errors = @import("../../core/error.zig");
const contract = @import("../../platform/contract.zig");
const types = @import("types.zig");

fn wait_index(waits: []types.WaitSlot, wait: *const types.WaitSlot) u32 {
    return @intCast((@intFromPtr(wait) - @intFromPtr(waits.ptr)) / @sizeOf(types.WaitSlot));
}

pub fn attach_wait(
    driver: anytype,
    comptime Loop: type,
    loop: *Loop,
    slot: *types.Slot,
    comptime has_pipe: bool,
) errors.Error!void {
    const sock = slot.socket;
    const pipe = slot.pipe;
    if (sock == null and pipe == null) return error.InvalidArgument;
    const dir = types.direction_interest(slot.kind);
    var existing: ?*types.WaitSlot = null;
    for (driver.waits) |*wait| {
        if (!wait.active) continue;
        if (sock) |s| {
            if (wait.socket == s) {
                existing = wait;
                break;
            }
        } else if (comptime has_pipe) {
            if (wait.pipe == pipe.?) {
                existing = wait;
                break;
            }
        }
    }
    if (existing) |wait| {
        var merged = wait.interest;
        if (dir.readable) merged.readable = true;
        if (dir.writable) merged.writable = true;
        const changed = @backingInt(merged) != @backingInt(wait.interest);
        if (changed or wait.needs_rearm) {
            wait.needs_rearm = true;
            try loop.backend.stream_rearm(wait.token, merged);
            wait.interest = merged;
            wait.needs_rearm = false;
        }
        slot.wait = wait;
        slot.waiting = true;
        return;
    }
    var free_wait: ?*types.WaitSlot = null;
    for (driver.waits) |*wait| {
        if (!wait.active) {
            free_wait = wait;
            break;
        }
    }
    const wait = free_wait orelse return error.QueueFull;
    const generation = types.next_generation(wait.generation);
    const token = types.encode_wait_token(wait_index(driver.waits, wait), generation);
    var initial = contract.Interest{ .oneshot = true };
    if (dir.readable) initial.readable = true;
    if (dir.writable) initial.writable = true;
    wait.* = .{
        .token = token,
        .generation = generation,
        .active = true,
        .socket = sock,
        .pipe = pipe,
        .interest = initial,
    };
    if (sock) |s| {
        loop.backend.stream_watch(s, initial, token) catch |err| {
            types.clear_wait(wait);
            return err;
        };
    } else if (comptime has_pipe) {
        loop.backend.stream_watch_pipe(pipe.?, initial, token) catch |err| {
            types.clear_wait(wait);
            return err;
        };
    } else {
        types.clear_wait(wait);
        return error.NotSupported;
    }
    slot.wait = wait;
    slot.waiting = true;
}
