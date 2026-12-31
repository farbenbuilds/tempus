//! Handle lifecycle state machine.
//!
//! Transitions are pure: they map the hot record to its next state plus an
//! explicit effect set. Callbacks are never invoked here; the loop thread
//! executes effects after deciding the transition.

const std = @import("std");
const errors = @import("error.zig");

/// Handle categories stored in the hot record with fixed numeric values.
pub const HandleKind = enum(u8) {
    none = 0,
    timer = 1,
    idle = 2,
    prepare = 3,
    check = 4,
    poll = 5,
    stream = 6,
    async = 7,
    process = 8,
    signal = 9,
    fs_poll = 10,
    fs_event = 11,
};

/// Number of handle kinds, indexed by the kind's backing integer.
pub const kind_count: usize = 12;

/// Lifecycle states. A closing handle stays alive until its callback runs.
/// A closed HotRecord is a pure-transition sentinel: loop slots are released on
/// close completion, so loop entry points report InvalidArgument for a closed
/// handle while pure transitions report Closing.
pub const State = enum(u8) {
    unused = 0,
    idle = 1,
    active = 2,
    closing = 3,
    closed = 4,
};

/// Packed per-handle flags converted only through @backingInt/@fromBackingInt.
pub const Flags = packed struct(u8) {
    referenced: bool = true,
    close_queued: bool = false,
    adopted: bool = false,
    descriptor_released: bool = false,
    reserved: u4 = 0,
};

/// Dense slot identity with a generation tag. Generation 0 is always invalid.
pub const SlotId = extern struct {
    index: u32 = invalid_index,
    generation: u32 = invalid_generation,

    pub const invalid_index: u32 = std.math.maxInt(u32);

    pub const invalid_generation: u32 = 0;

    pub const invalid: SlotId = .{};

    pub fn is_valid(self: SlotId) bool {
        return self.index != invalid_index and self.generation != invalid_generation;
    }

    pub fn eql(a: SlotId, b: SlotId) bool {
        return a.index == b.index and a.generation == b.generation;
    }

    /// Wraps past zero so a released slot never collides with the unused sentinel.
    pub fn next_generation(current: u32) u32 {
        const next = current +% 1;
        return if (next == invalid_generation) 1 else next;
    }
};

/// Hot per-handle record stored in the loop's contiguous handle array.
pub const HotRecord = extern struct {
    index: u32 = SlotId.invalid_index,
    generation: u32 = SlotId.invalid_generation,
    state: u8 = @backingInt(State.unused),
    kind: u8 = @backingInt(HandleKind.none),
    flags: u8 = @backingInt(Flags{}),
    reserved: u8 = 0,
    pending_ops: u32 = 0,

    pub fn get_state(self: HotRecord) State {
        return @fromBackingInt(self.state);
    }

    pub fn get_kind(self: HotRecord) HandleKind {
        return @fromBackingInt(self.kind);
    }

    pub fn get_flags(self: HotRecord) Flags {
        return @fromBackingInt(self.flags);
    }

    pub fn slot_id(self: HotRecord) SlotId {
        return .{ .index = self.index, .generation = self.generation };
    }

    /// A closing handle stays alive until close completes; an active handle is
    /// alive only while referenced.
    pub fn is_alive(self: HotRecord) bool {
        return switch (self.get_state()) {
            .closing => true,
            .active => self.get_flags().referenced,
            .unused, .idle, .closed => false,
        };
    }

    pub fn is_registered(self: HotRecord) bool {
        return switch (self.get_state()) {
            .idle, .active, .closing => true,
            .unused, .closed => false,
        };
    }
};

/// Loop-side effects requested by a transition. The loop decides when to run
/// them; transitions never touch callbacks or loop queues directly.
pub const Effect = enum(u4) {
    enqueue_close = 0,
    release_descriptor = 1,
    release_slot = 2,
    invoke_close_callback = 3,
};

fn effect_bit(effect: Effect) u16 {
    return @as(u16, 1) << @backingInt(effect);
}

pub const EffectSet = struct {
    bits: u16 = 0,

    pub const empty: EffectSet = .{};

    pub fn add(self: *EffectSet, effect: Effect) void {
        self.bits |= effect_bit(effect);
    }

    pub fn has(self: EffectSet, effect: Effect) bool {
        return (self.bits & effect_bit(effect)) != 0;
    }

    pub fn is_empty(self: EffectSet) bool {
        return self.bits == 0;
    }
};

/// Next hot record plus the effects and the alive-handle count change.
pub const Transition = struct {
    hot: HotRecord,
    effects: EffectSet = .empty,
    alive_delta: i8 = 0,
};

/// Close callback invoked by the loop after all close bookkeeping completes.
pub const CloseCallback = *const fn (*Handle) void;

/// Phase-8 descriptor release hook invoked strictly before the close callback.
pub const ReleaseCallback = *const fn (*Handle) void;

/// Loop-thread close preparation hook invoked before handle close transitions.
pub const PrepareCloseCallback = *const fn (*Handle) errors.Error!void;

/// Caller-owned handle with a stable address while registered.
///
/// The loop owns walk_prev, walk_next, and close_next while the handle is
/// registered; the caller must keep them untouched until the close callback.
pub const Handle = struct {
    slot: SlotId = .invalid,
    kind: HandleKind = .none,
    close_callback: ?CloseCallback = null,
    release_callback: ?ReleaseCallback = null,
    prepare_close: ?PrepareCloseCallback = null,
    userdata: ?*anyopaque = null,
    walk_prev: ?*Handle = null,
    walk_next: ?*Handle = null,
    close_next: ?*Handle = null,

    /// Initializes a caller-owned handle in place; keep it at a stable address
    /// from registration until its once-only close callback returns.
    pub fn init_in_place(
        self: *Handle,
        kind: HandleKind,
        close_callback: CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        std.debug.assert(kind != .none);
        self.* = .{
            .slot = .invalid,
            .kind = kind,
            .close_callback = close_callback,
            .release_callback = null,
            .prepare_close = null,
            .userdata = userdata,
            .walk_prev = null,
            .walk_next = null,
            .close_next = null,
        };
    }

    /// Initializes a handle that releases an adopted descriptor strictly before
    /// its once-only close callback runs.
    pub fn init_in_place_with_release(
        self: *Handle,
        kind: HandleKind,
        close_callback: CloseCallback,
        release_callback: ReleaseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.init_in_place(kind, close_callback, userdata);
        self.release_callback = release_callback;
    }

    /// Rejects changing the release hook once the handle is registered, so an
    /// adopted handle always retains its descriptor release callback.
    pub fn set_release_callback(self: *Handle, callback: ?ReleaseCallback) errors.Error!void {
        if (self.slot.is_valid()) return error.Busy;
        self.release_callback = callback;
    }

    /// Registers stream-like close preparation once before registration.
    pub fn set_prepare_close(self: *Handle, callback: ?PrepareCloseCallback) errors.Error!void {
        if (self.slot.is_valid()) return error.Busy;
        self.prepare_close = callback;
    }
};

fn with_state(hot: HotRecord, state: State) HotRecord {
    var next = hot;
    next.state = @backingInt(state);
    return next;
}

fn with_flags(hot: HotRecord, flags: Flags) HotRecord {
    var next = hot;
    next.flags = @backingInt(flags);
    return next;
}

fn make_transition(previous: HotRecord, next: HotRecord, effects: EffectSet) Transition {
    const previous_alive: i8 = @as(i8, @intFromBool(previous.is_alive()));
    const next_alive: i8 = @as(i8, @intFromBool(next.is_alive()));
    // Pending operations only exist while active or while closing waits to drain.
    const state = next.get_state();
    std.debug.assert(next.pending_ops == 0 or state == .active or state == .closing);
    return .{
        .hot = next,
        .effects = effects,
        .alive_delta = next_alive - previous_alive,
    };
}

/// Marks close ready to queue and releases an adopted descriptor exactly once.
fn queue_close_effects(hot: *HotRecord) EffectSet {
    var effects = EffectSet.empty;
    var flags = hot.get_flags();
    if (flags.close_queued) return effects;
    flags.close_queued = true;
    if (flags.adopted and !flags.descriptor_released) {
        flags.descriptor_released = true;
        effects.add(.release_descriptor);
    }
    effects.add(.enqueue_close);
    hot.flags = @backingInt(flags);
    return effects;
}

pub fn transition_register(
    hot: HotRecord,
    slot: SlotId,
    kind: HandleKind,
    adopted: bool,
) errors.Error!Transition {
    if (!slot.is_valid()) return error.InvalidArgument;
    if (kind == .none) return error.InvalidArgument;
    if (hot.get_state() != .unused) return error.Busy;

    const flags: Flags = .{
        .referenced = true,
        .close_queued = false,
        .adopted = adopted,
        .descriptor_released = false,
        .reserved = 0,
    };

    const next: HotRecord = .{
        .index = slot.index,
        .generation = slot.generation,
        .state = @backingInt(State.idle),
        .kind = @backingInt(kind),
        .flags = @backingInt(flags),
        .reserved = 0,
        .pending_ops = 0,
    };
    std.debug.assert(next.get_state() == .idle);
    std.debug.assert(next.slot_id().eql(slot));
    return make_transition(hot, next, EffectSet.empty);
}

pub fn transition_activate(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .active => return make_transition(hot, hot, EffectSet.empty),
        .idle => {
            std.debug.assert(hot.pending_ops == 0);
            const next = with_state(hot, .active);
            return make_transition(hot, next, EffectSet.empty);
        },
    }
}

pub fn transition_deactivate(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .idle => return make_transition(hot, hot, EffectSet.empty),
        .active => {
            if (hot.pending_ops > 0) return error.Busy;
            const next = with_state(hot, .idle);
            return make_transition(hot, next, EffectSet.empty);
        },
    }
}

fn referenced_transition(hot: HotRecord, referenced: bool) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .idle, .active => {},
    }

    var flags = hot.get_flags();
    if (flags.referenced == referenced) return make_transition(hot, hot, EffectSet.empty);
    flags.referenced = referenced;
    const next = with_flags(hot, flags);
    return make_transition(hot, next, EffectSet.empty);
}

pub fn transition_ref(hot: HotRecord) errors.Error!Transition {
    return referenced_transition(hot, true);
}

pub fn transition_unref(hot: HotRecord) errors.Error!Transition {
    return referenced_transition(hot, false);
}

/// Marks a handle adopted so close releases its descriptor exactly once.
pub fn transition_adopt(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .idle, .active => {},
    }

    var flags = hot.get_flags();
    if (flags.adopted) return error.Busy;
    flags.adopted = true;
    flags.descriptor_released = false;
    const next = with_flags(hot, flags);
    std.debug.assert(next.get_flags().adopted);
    return make_transition(hot, next, EffectSet.empty);
}

pub fn transition_begin_op(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused, .idle => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .active => {},
    }
    if (hot.pending_ops == std.math.maxInt(u32)) return error.QueueFull;
    var next = hot;
    next.pending_ops += 1;
    return make_transition(hot, next, EffectSet.empty);
}

/// Completes one pending operation and queues close when the last settles.
pub fn transition_finish_op(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused, .idle, .closed => return error.InvalidArgument,
        .active, .closing => {},
    }
    if (hot.pending_ops == 0) return error.InvalidArgument;

    var next = hot;
    next.pending_ops -= 1;
    var effects = EffectSet.empty;
    // Close waits for the last pending operation before releasing the descriptor.
    if (next.get_state() == .closing and next.pending_ops == 0) {
        effects = queue_close_effects(&next);
    }
    return make_transition(hot, next, effects);
}

/// Requests asynchronous close; queues release only once pending ops drain.
pub fn transition_request_close(hot: HotRecord) errors.Error!Transition {
    switch (hot.get_state()) {
        .unused => return error.InvalidArgument,
        .closing, .closed => return error.Closing,
        .idle, .active => {},
    }

    var next = with_state(hot, .closing);
    var effects = EffectSet.empty;
    if (next.pending_ops == 0) effects = queue_close_effects(&next);
    std.debug.assert(next.get_state() == .closing);
    return make_transition(hot, next, effects);
}

/// Completes close after release; the close callback may now free the handle.
pub fn transition_complete_close(hot: HotRecord) errors.Error!Transition {
    std.debug.assert(hot.get_state() == .closing);
    std.debug.assert(hot.pending_ops == 0);
    const flags = hot.get_flags();
    std.debug.assert(flags.close_queued);
    // The close callback may only run after an adopted descriptor was released.
    std.debug.assert(!flags.adopted or flags.descriptor_released);

    var next_flags = flags;
    next_flags.close_queued = false;
    next_flags.referenced = false;

    var next = with_state(hot, .closed);
    next.flags = @backingInt(next_flags);

    var effects = EffectSet.empty;
    effects.add(.release_slot);
    effects.add(.invoke_close_callback);

    const transition = make_transition(hot, next, effects);
    std.debug.assert(transition.alive_delta == -1);
    return transition;
}

comptime {
    std.debug.assert(@as(usize, @backingInt(HandleKind.fs_event)) + 1 == kind_count);
    std.debug.assert(@sizeOf(Flags) == 1);
    std.debug.assert(@sizeOf(SlotId) == 8);
    std.debug.assert(@alignOf(SlotId) == 4);
    std.debug.assert(@offsetOf(SlotId, "index") == 0);
    std.debug.assert(@offsetOf(SlotId, "generation") == 4);
    std.debug.assert(@sizeOf(HotRecord) == 16);
    std.debug.assert(@alignOf(HotRecord) == 4);
    std.debug.assert(@offsetOf(HotRecord, "index") == 0);
    std.debug.assert(@offsetOf(HotRecord, "generation") == 4);
    std.debug.assert(@offsetOf(HotRecord, "state") == 8);
    std.debug.assert(@offsetOf(HotRecord, "kind") == 9);
    std.debug.assert(@offsetOf(HotRecord, "flags") == 10);
    std.debug.assert(@offsetOf(HotRecord, "reserved") == 11);
    std.debug.assert(@offsetOf(HotRecord, "pending_ops") == 12);
}
