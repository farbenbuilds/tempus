const std = @import("std");
const tempus = @import("tempus");

const handle = tempus.handle;

const Handle = tempus.Handle;

const HandleEffectSet = tempus.HandleEffectSet;

const HandleFlags = tempus.HandleFlags;

const HandleHotRecord = tempus.HandleHotRecord;

const HandleKind = tempus.HandleKind;

const HandleSlotId = tempus.HandleSlotId;

const HandleState = tempus.HandleState;

const CloseProbe = struct {
    calls: usize = 0,

    fn callback(handle_ptr: *Handle) void {
        const raw = handle_ptr.userdata orelse return;
        const probe: *CloseProbe = @ptrCast(@alignCast(raw));
        probe.calls += 1;
    }
};

fn slot_for(index: u32) HandleSlotId {
    return .{ .index = index, .generation = 5 };
}

fn registered_hot(adopted: bool) !HandleHotRecord {
    const transition = try handle.transition_register(.{}, slot_for(1), .timer, adopted);
    return transition.hot;
}

test "Handle: layout matches the fixed hot record on every target" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(HandleSlotId));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(HandleSlotId, "index"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(HandleSlotId, "generation"));
    try std.testing.expectEqual(@as(usize, 1), @sizeOf(HandleFlags));

    try std.testing.expectEqual(@as(usize, 16), @sizeOf(HandleHotRecord));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(HandleHotRecord));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(HandleHotRecord, "index"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(HandleHotRecord, "generation"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HandleHotRecord, "state"));
    try std.testing.expectEqual(@as(usize, 9), @offsetOf(HandleHotRecord, "kind"));
    try std.testing.expectEqual(@as(usize, 10), @offsetOf(HandleHotRecord, "flags"));
    try std.testing.expectEqual(@as(usize, 11), @offsetOf(HandleHotRecord, "reserved"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(HandleHotRecord, "pending_ops"));
}

test "Handle: SlotId sentinels and generation wrapping skip zero" {
    const invalid = HandleSlotId.invalid;
    try std.testing.expectEqual(HandleSlotId.invalid_index, invalid.index);
    try std.testing.expectEqual(HandleSlotId.invalid_generation, invalid.generation);
    try std.testing.expect(!invalid.is_valid());

    try std.testing.expect(!(HandleSlotId{ .index = 0, .generation = 0 }).is_valid());
    try std.testing.expect(!(HandleSlotId{ .index = HandleSlotId.invalid_index, .generation = 1 }).is_valid());
    const valid: HandleSlotId = .{ .index = 3, .generation = 2 };
    try std.testing.expect(valid.is_valid());
    try std.testing.expect(valid.eql(.{ .index = 3, .generation = 2 }));
    try std.testing.expect(!valid.eql(.{ .index = 3, .generation = 3 }));

    try std.testing.expectEqual(@as(u32, 1), HandleSlotId.next_generation(0));
    try std.testing.expectEqual(@as(u32, 2), HandleSlotId.next_generation(1));
    try std.testing.expectEqual(@as(u32, 1), HandleSlotId.next_generation(std.math.maxInt(u32)));
}

test "Handle: init_in_place resets cold fields and links" {
    var probe: CloseProbe = .{};
    var self: Handle = undefined;
    self.slot = .{ .index = 5, .generation = 6 };
    self.walk_prev = &self;
    self.walk_next = &self;
    self.close_next = &self;

    self.init_in_place(.stream, CloseProbe.callback, &probe);
    try std.testing.expectEqualDeep(HandleSlotId.invalid, self.slot);
    try std.testing.expectEqual(HandleKind.stream, self.kind);
    try std.testing.expect(self.close_callback == CloseProbe.callback);
    try std.testing.expect(self.walk_prev == null);
    try std.testing.expect(self.walk_next == null);
    try std.testing.expect(self.close_next == null);

    const raw = self.userdata orelse return error.MissingUserdata;
    const recovered: *CloseProbe = @ptrCast(@alignCast(raw));
    try std.testing.expect(recovered == &probe);
}

test "Handle: register admits a valid slot as idle and resets close state" {
    const slot: HandleSlotId = .{ .index = 2, .generation = 9 };
    const transition = try handle.transition_register(.{}, slot, .timer, true);
    const hot = transition.hot;
    try std.testing.expectEqual(@as(i8, 0), transition.alive_delta);
    try std.testing.expect(transition.effects.is_empty());
    try std.testing.expectEqual(HandleState.idle, hot.get_state());
    try std.testing.expectEqual(HandleKind.timer, hot.get_kind());
    try std.testing.expectEqual(@as(u32, 2), hot.index);
    try std.testing.expectEqual(@as(u32, 9), hot.generation);
    try std.testing.expectEqual(@as(u32, 0), hot.pending_ops);
    try std.testing.expectEqual(@as(u8, 0), hot.reserved);
    try std.testing.expectEqualDeep(slot, hot.slot_id());
    const flags = hot.get_flags();
    try std.testing.expect(flags.referenced);
    try std.testing.expect(!flags.close_queued);
    try std.testing.expect(flags.adopted);
    try std.testing.expect(!flags.descriptor_released);
    try std.testing.expectEqual(@as(u4, 0), flags.reserved);
    try std.testing.expect(hot.is_registered());
    try std.testing.expect(!hot.is_alive());
}

test "Handle: register rejects invalid slots, none kind, and busy records" {
    const slot = slot_for(1);
    try std.testing.expectError(
        error.InvalidArgument,
        handle.transition_register(.{}, HandleSlotId.invalid, .timer, false),
    );
    try std.testing.expectError(
        error.InvalidArgument,
        handle.transition_register(.{}, .{ .index = 1, .generation = 0 }, .timer, false),
    );
    try std.testing.expectError(error.InvalidArgument, handle.transition_register(.{}, slot, .none, false));

    const registered = try registered_hot(false);
    try std.testing.expectError(
        error.Busy,
        handle.transition_register(registered, slot_for(2), .timer, false),
    );
}

test "Handle: activate and deactivate track alive deltas against the referenced flag" {
    const idle = try registered_hot(false);
    const activated = try handle.transition_activate(idle);
    try std.testing.expectEqual(@as(i8, 1), activated.alive_delta);
    try std.testing.expectEqual(HandleState.active, activated.hot.get_state());
    try std.testing.expect(activated.hot.is_alive());
    try std.testing.expect(activated.effects.is_empty());

    const again = try handle.transition_activate(activated.hot);
    try std.testing.expectEqual(@as(i8, 0), again.alive_delta);
    try std.testing.expectEqualDeep(activated.hot, again.hot);

    const deactivated = try handle.transition_deactivate(activated.hot);
    try std.testing.expectEqual(@as(i8, -1), deactivated.alive_delta);
    try std.testing.expectEqual(HandleState.idle, deactivated.hot.get_state());
    try std.testing.expect(!deactivated.hot.is_alive());
    try std.testing.expect(deactivated.effects.is_empty());

    const idle_again = try handle.transition_deactivate(deactivated.hot);
    try std.testing.expectEqual(@as(i8, 0), idle_again.alive_delta);

    const unref = try handle.transition_unref(idle);
    try std.testing.expectEqual(@as(i8, 0), unref.alive_delta);
    const unreferenced_active = try handle.transition_activate(unref.hot);
    try std.testing.expectEqual(@as(i8, 0), unreferenced_active.alive_delta);
    try std.testing.expectEqual(HandleState.active, unreferenced_active.hot.get_state());
    try std.testing.expect(!unreferenced_active.hot.is_alive());
    const unreferenced_idle = try handle.transition_deactivate(unreferenced_active.hot);
    try std.testing.expectEqual(@as(i8, 0), unreferenced_idle.alive_delta);
}

test "Handle: activate and deactivate reject unused, closing, and pending work" {
    try std.testing.expectError(error.InvalidArgument, handle.transition_activate(.{}));
    try std.testing.expectError(error.InvalidArgument, handle.transition_deactivate(.{}));

    const idle = try registered_hot(false);
    const active = (try handle.transition_activate(idle)).hot;
    const busy = (try handle.transition_begin_op(active)).hot;
    try std.testing.expectError(error.Busy, handle.transition_deactivate(busy));

    const closing = (try handle.transition_request_close(idle)).hot;
    try std.testing.expectError(error.Closing, handle.transition_activate(closing));
    try std.testing.expectError(error.Closing, handle.transition_deactivate(closing));

    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.Closing, handle.transition_activate(closed));
    try std.testing.expectError(error.Closing, handle.transition_deactivate(closed));
}

test "Handle: ref and unref adjust alive deltas only while active" {
    const idle = try registered_hot(false);
    const idle_unref = try handle.transition_unref(idle);
    try std.testing.expectEqual(@as(i8, 0), idle_unref.alive_delta);
    try std.testing.expect(!idle_unref.hot.get_flags().referenced);
    const idle_unref_again = try handle.transition_unref(idle_unref.hot);
    try std.testing.expectEqual(@as(i8, 0), idle_unref_again.alive_delta);

    const active = (try handle.transition_activate(idle)).hot;
    const active_unref = try handle.transition_unref(active);
    try std.testing.expectEqual(@as(i8, -1), active_unref.alive_delta);
    try std.testing.expect(!active_unref.hot.get_flags().referenced);

    const active_reref = try handle.transition_ref(active_unref.hot);
    try std.testing.expectEqual(@as(i8, 1), active_reref.alive_delta);
    try std.testing.expect(active_reref.hot.get_flags().referenced);
    const ref_again = try handle.transition_ref(active_reref.hot);
    try std.testing.expectEqual(@as(i8, 0), ref_again.alive_delta);
    try std.testing.expectEqual(@as(i8, 0), (try handle.transition_ref(idle)).alive_delta);
}

test "Handle: ref and unref reject unused, closing, and closed handles" {
    try std.testing.expectError(error.InvalidArgument, handle.transition_ref(.{}));
    try std.testing.expectError(error.InvalidArgument, handle.transition_unref(.{}));

    const closing = (try handle.transition_request_close(try registered_hot(false))).hot;
    try std.testing.expectError(error.Closing, handle.transition_ref(closing));
    try std.testing.expectError(error.Closing, handle.transition_unref(closing));

    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.Closing, handle.transition_ref(closed));
    try std.testing.expectError(error.Closing, handle.transition_unref(closed));
}

test "Handle: adopt records ownership once and clears stale descriptor release" {
    const idle = try registered_hot(false);
    const adopted = try handle.transition_adopt(idle);
    try std.testing.expectEqual(@as(i8, 0), adopted.alive_delta);
    try std.testing.expect(adopted.effects.is_empty());
    try std.testing.expect(adopted.hot.get_flags().adopted);
    try std.testing.expect(!adopted.hot.get_flags().descriptor_released);

    const stale_flags: HandleFlags = .{ .referenced = true, .adopted = false, .descriptor_released = true };
    const stale: HandleHotRecord = .{
        .index = 1,
        .generation = 2,
        .state = @backingInt(HandleState.idle),
        .kind = @backingInt(HandleKind.stream),
        .flags = @backingInt(stale_flags),
    };

    const readopted = try handle.transition_adopt(stale);
    try std.testing.expect(readopted.hot.get_flags().adopted);
    try std.testing.expect(!readopted.hot.get_flags().descriptor_released);
}

test "Handle: adopt rejects unused, closing, and already adopted handles" {
    try std.testing.expectError(error.InvalidArgument, handle.transition_adopt(.{}));

    const idle = try registered_hot(false);
    const adopted = (try handle.transition_adopt(idle)).hot;
    try std.testing.expectError(error.Busy, handle.transition_adopt(adopted));

    const closing = (try handle.transition_request_close(adopted)).hot;
    try std.testing.expectError(error.Closing, handle.transition_adopt(closing));

    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.Closing, handle.transition_adopt(closed));
}

test "Handle: begin_op and finish_op bound pending work while active" {
    const idle = try registered_hot(false);
    try std.testing.expectError(error.InvalidArgument, handle.transition_begin_op(.{}));
    try std.testing.expectError(error.InvalidArgument, handle.transition_begin_op(idle));

    const active = (try handle.transition_activate(idle)).hot;
    const first = try handle.transition_begin_op(active);
    try std.testing.expectEqual(@as(u32, 1), first.hot.pending_ops);
    try std.testing.expect(first.effects.is_empty());
    try std.testing.expectEqual(@as(i8, 0), first.alive_delta);

    const second = try handle.transition_begin_op(first.hot);
    try std.testing.expectEqual(@as(u32, 2), second.hot.pending_ops);

    const first_done = try handle.transition_finish_op(second.hot);
    try std.testing.expectEqual(@as(u32, 1), first_done.hot.pending_ops);
    try std.testing.expect(first_done.effects.is_empty());
    try std.testing.expectEqual(@as(i8, 0), first_done.alive_delta);

    const second_done = try handle.transition_finish_op(first_done.hot);
    try std.testing.expectEqual(@as(u32, 0), second_done.hot.pending_ops);
    try std.testing.expect(second_done.effects.is_empty());
    try std.testing.expectEqual(HandleState.active, second_done.hot.get_state());

    try std.testing.expectError(error.InvalidArgument, handle.transition_finish_op(second_done.hot));
    try std.testing.expectError(error.InvalidArgument, handle.transition_finish_op(.{}));

    var saturated = active;
    saturated.pending_ops = std.math.maxInt(u32);
    try std.testing.expectError(error.QueueFull, handle.transition_begin_op(saturated));

    const closing = (try handle.transition_request_close(active)).hot;
    try std.testing.expectError(error.Closing, handle.transition_begin_op(closing));

    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expectError(error.InvalidArgument, handle.transition_finish_op(closed));
}

test "Handle: close queues immediately when no operations are pending" {
    const idle = try registered_hot(false);
    const closing = try handle.transition_request_close(idle);
    try std.testing.expectEqual(HandleState.closing, closing.hot.get_state());
    try std.testing.expectEqual(@as(i8, 1), closing.alive_delta);
    try std.testing.expect(closing.hot.get_flags().close_queued);
    try std.testing.expect(closing.effects.has(.enqueue_close));
    try std.testing.expect(!closing.effects.has(.release_descriptor));
    try std.testing.expect(!closing.effects.has(.release_slot));
    try std.testing.expect(!closing.effects.has(.invoke_close_callback));

    const active = (try handle.transition_activate(idle)).hot;
    const active_closing = try handle.transition_request_close(active);
    try std.testing.expectEqual(@as(i8, 0), active_closing.alive_delta);
    try std.testing.expect(active_closing.effects.has(.enqueue_close));

    const unref_active = (try handle.transition_unref(active)).hot;
    const unref_closing = try handle.transition_request_close(unref_active);
    try std.testing.expectEqual(@as(i8, 1), unref_closing.alive_delta);

    try std.testing.expectError(error.InvalidArgument, handle.transition_request_close(.{}));
    try std.testing.expectError(error.Closing, handle.transition_request_close(closing.hot));
    const closed = (try handle.transition_complete_close(closing.hot)).hot;
    try std.testing.expectError(error.Closing, handle.transition_request_close(closed));
}

test "Handle: close releases an adopted descriptor once before the callback" {
    const adopted = try registered_hot(true);
    const closing = try handle.transition_request_close(adopted);
    try std.testing.expect(closing.effects.has(.release_descriptor));
    try std.testing.expect(closing.effects.has(.enqueue_close));
    try std.testing.expect(closing.hot.get_flags().descriptor_released);
    try std.testing.expect(closing.hot.get_flags().close_queued);

    const closed = try handle.transition_complete_close(closing.hot);
    try std.testing.expectEqual(HandleState.closed, closed.hot.get_state());
    try std.testing.expectEqual(@as(i8, -1), closed.alive_delta);
    try std.testing.expect(closed.effects.has(.release_slot));
    try std.testing.expect(closed.effects.has(.invoke_close_callback));
    try std.testing.expect(!closed.effects.has(.release_descriptor));
    try std.testing.expect(!closed.effects.has(.enqueue_close));
    const flags = closed.hot.get_flags();
    try std.testing.expect(!flags.referenced);
    try std.testing.expect(!flags.close_queued);
    try std.testing.expect(!closed.hot.is_registered());
    try std.testing.expect(!closed.hot.is_alive());
}

test "Handle: close waits for pending operations to drain before queueing" {
    const active = (try handle.transition_activate(try registered_hot(false))).hot;
    const with_one = (try handle.transition_begin_op(active)).hot;
    const with_two = (try handle.transition_begin_op(with_one)).hot;

    const closing = try handle.transition_request_close(with_two);
    try std.testing.expectEqual(HandleState.closing, closing.hot.get_state());
    try std.testing.expectEqual(@as(u32, 2), closing.hot.pending_ops);
    try std.testing.expect(closing.effects.is_empty());
    try std.testing.expect(!closing.hot.get_flags().close_queued);
    try std.testing.expectEqual(@as(i8, 0), closing.alive_delta);

    const still_waiting = try handle.transition_finish_op(closing.hot);
    try std.testing.expectEqual(@as(u32, 1), still_waiting.hot.pending_ops);
    try std.testing.expect(still_waiting.effects.is_empty());
    try std.testing.expect(!still_waiting.hot.get_flags().close_queued);
    try std.testing.expectEqual(@as(i8, 0), still_waiting.alive_delta);

    const drained = try handle.transition_finish_op(still_waiting.hot);
    try std.testing.expectEqual(@as(u32, 0), drained.hot.pending_ops);
    try std.testing.expect(drained.hot.get_flags().close_queued);
    try std.testing.expect(drained.effects.has(.enqueue_close));
    try std.testing.expect(!drained.effects.has(.release_descriptor));
    try std.testing.expectEqual(@as(i8, 0), drained.alive_delta);

    const closed = try handle.transition_complete_close(drained.hot);
    try std.testing.expectEqual(@as(i8, -1), closed.alive_delta);
    try std.testing.expect(closed.effects.has(.invoke_close_callback));
}

test "Handle: adopted descriptor releases when the last pending operation finishes" {
    const adopted = try registered_hot(true);
    const active = (try handle.transition_activate(adopted)).hot;
    const busy = (try handle.transition_begin_op(active)).hot;

    const closing = try handle.transition_request_close(busy);
    try std.testing.expect(closing.effects.is_empty());
    try std.testing.expect(!closing.hot.get_flags().descriptor_released);
    try std.testing.expect(!closing.hot.get_flags().close_queued);

    const drained = try handle.transition_finish_op(closing.hot);
    try std.testing.expect(drained.hot.get_flags().close_queued);
    try std.testing.expect(drained.hot.get_flags().descriptor_released);
    try std.testing.expect(drained.effects.has(.release_descriptor));
    try std.testing.expect(drained.effects.has(.enqueue_close));
    try std.testing.expect(!drained.effects.has(.invoke_close_callback));

    try std.testing.expectError(error.InvalidArgument, handle.transition_finish_op(drained.hot));
}

test "Handle: complete_close releases the slot and requests the callback" {
    const active = (try handle.transition_activate(try registered_hot(false))).hot;
    const closing = try handle.transition_request_close(active);
    try std.testing.expect(closing.effects.has(.enqueue_close));

    const closed = try handle.transition_complete_close(closing.hot);
    try std.testing.expectEqual(HandleState.closed, closed.hot.get_state());
    try std.testing.expectEqual(@as(i8, -1), closed.alive_delta);
    try std.testing.expect(closed.effects.has(.release_slot));
    try std.testing.expect(closed.effects.has(.invoke_close_callback));
    try std.testing.expect(!closed.effects.has(.release_descriptor));
    try std.testing.expect(!closed.effects.has(.enqueue_close));
    const flags = closed.hot.get_flags();
    try std.testing.expect(!flags.close_queued);
    try std.testing.expect(!flags.referenced);
    try std.testing.expectEqual(@as(u32, 0), closed.hot.pending_ops);
    try std.testing.expect(!closed.hot.is_registered());
    try std.testing.expect(!closed.hot.is_alive());
}

test "Handle: EffectSet tracks independent effects" {
    var set = HandleEffectSet.empty;
    try std.testing.expect(set.is_empty());
    try std.testing.expect(!set.has(.enqueue_close));

    set.add(.enqueue_close);
    set.add(.invoke_close_callback);
    try std.testing.expect(!set.is_empty());
    try std.testing.expect(set.has(.enqueue_close));
    try std.testing.expect(set.has(.invoke_close_callback));
    try std.testing.expect(!set.has(.release_slot));
    try std.testing.expect(!set.has(.release_descriptor));
}

test "Handle: HotRecord alive and registered predicates match lifecycle states" {
    const unused: HandleHotRecord = .{};
    try std.testing.expect(!unused.is_alive());
    try std.testing.expect(!unused.is_registered());
    try std.testing.expectEqual(HandleState.unused, unused.get_state());
    try std.testing.expectEqual(HandleKind.none, unused.get_kind());

    const idle = try registered_hot(false);
    try std.testing.expect(idle.is_registered());
    try std.testing.expect(!idle.is_alive());

    const active = (try handle.transition_activate(idle)).hot;
    try std.testing.expect(active.is_alive());

    const unreferenced_active = (try handle.transition_unref(active)).hot;
    try std.testing.expect(!unreferenced_active.is_alive());
    try std.testing.expect(unreferenced_active.is_registered());

    const closing = (try handle.transition_request_close(unreferenced_active)).hot;
    try std.testing.expect(closing.is_alive());
    try std.testing.expect(closing.is_registered());

    const closed = (try handle.transition_complete_close(closing)).hot;
    try std.testing.expect(!closed.is_alive());
    try std.testing.expect(!closed.is_registered());
}

test "Handle: release callback set, reset, and preserved by release init" {
    const ReleaseProbe = struct {
        fn callback(h: *Handle) void {
            _ = h;
        }
    };

    const release_cb: tempus.HandleReleaseCallback = ReleaseProbe.callback;
    var self: Handle = undefined;
    self.release_callback = release_cb;
    self.init_in_place(.stream, CloseProbe.callback, null);
    try std.testing.expect(self.release_callback == null);
    try self.set_release_callback(release_cb);
    try std.testing.expect(self.release_callback == release_cb);
    self.init_in_place_with_release(.timer, CloseProbe.callback, release_cb, null);
    try std.testing.expectEqual(HandleKind.timer, self.kind);
    try std.testing.expect(self.close_callback == CloseProbe.callback);
    try std.testing.expect(self.release_callback == release_cb);
    try self.set_release_callback(null);
    try std.testing.expect(self.release_callback == null);
}

test "Handle: set_release_callback rejects changes once registered" {
    const ReleaseProbe = struct {
        fn callback(h: *Handle) void {
            _ = h;
        }
    };

    const release_cb: tempus.HandleReleaseCallback = ReleaseProbe.callback;
    var self: Handle = undefined;
    self.init_in_place_with_release(.stream, CloseProbe.callback, release_cb, null);
    self.slot = slot_for(3);
    try std.testing.expectError(error.Busy, self.set_release_callback(null));
    try std.testing.expect(self.release_callback == release_cb);
    try std.testing.expectError(error.Busy, self.set_release_callback(release_cb));
    try std.testing.expect(self.release_callback == release_cb);
}

test "Handle: pure transitions never invoke the close callback" {
    var probe: CloseProbe = .{};
    var self: Handle = undefined;
    self.init_in_place(.stream, CloseProbe.callback, &probe);

    var hot = (try handle.transition_register(.{}, slot_for(0), .stream, true)).hot;
    hot = (try handle.transition_activate(hot)).hot;
    hot = (try handle.transition_begin_op(hot)).hot;
    hot = (try handle.transition_request_close(hot)).hot;
    hot = (try handle.transition_finish_op(hot)).hot;
    const closed = try handle.transition_complete_close(hot);
    try std.testing.expect(closed.effects.has(.invoke_close_callback));
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try std.testing.expect(self.walk_next == null);
    try std.testing.expect(self.close_next == null);
}
