//! Intrusive min-heap timer scheduler and pure timer transitions.
//!
//! The heap owns one fixed contiguous allocation of hot entries and timer
//! pointers, so arm, rearm, and disarm never allocate per timer. The transition
//! functions are pure: they map the hot record to its next state plus an
//! explicit effect set, and never invoke callbacks.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const metrics = @import("metrics.zig");
const timer_fifo = @import("timer_fifo.zig");

/// Sentinel heap index for a timer that is not armed.
pub const no_index: u32 = timer_fifo.no_index;

/// Timer expiry callback invoked on the loop thread after a fire effect.
pub const Callback = *const fn (*Timer) void;

/// Kind of work the loop thread must perform after a timer transition.
pub const Effect = enum(u4) {
    heap_arm = 0,
    heap_rearm = 1,
    heap_disarm = 2,
    deactivate_handle = 3,
    invoke_timer_callback = 4,
};

fn effect_bit(effect: Effect) u16 {
    return @as(u16, 1) << @backingInt(effect);
}

/// Bit set of loop-side effects requested by a timer transition.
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

/// Hot heap entry kept contiguous so sift steps touch only the front arrays.
pub const HotEntry = extern struct {
    deadline_ns: u64,
    sequence: u64,
    slot_index: u32,
    generation: u32,
};

/// Caller-owned timer with a stable address while armed or registered.
pub const Timer = struct {
    handle: handle.Handle = .{},
    deadline_ns: u64 = 0,
    repeat_ns: u64 = 0,
    sequence: u64 = 0,
    heap_index: u32 = no_index,
    pending_index: u32 = no_index,
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,

    /// Initializes a caller-owned timer in place; keep it stable while armed or
    /// registered until its once-only close callback returns.
    pub fn init_in_place(
        self: *Timer,
        callback: Callback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.handle.init_in_place(.timer, close_callback, userdata);
        self.deadline_ns = 0;
        self.repeat_ns = 0;
        self.sequence = 0;
        self.heap_index = no_index;
        self.pending_index = no_index;
        self.callback = callback;
        self.userdata = userdata;
        std.debug.assert(!self.is_armed());
    }

    pub fn is_armed(self: *const Timer) bool {
        return self.heap_index != no_index or self.pending_index != no_index;
    }
};

/// Next state for a timer arm request plus the heap write the loop must make.
pub const ArmTransition = struct {
    handle_transition: handle.Transition,
    deadline_ns: u64,
    repeat_ns: u64,
    sequence: u64,
    effects: EffectSet,
};

/// Next state for a timer expiry plus the follow-up heap work.
pub const FireTransition = struct {
    handle_transition: ?handle.Transition,
    next_deadline_ns: ?u64,
    next_sequence: u64,
    effects: EffectSet,
};

/// Next state for a timer disarm request plus the heap removal effect.
pub const DisarmTransition = struct {
    handle_transition: ?handle.Transition,
    effects: EffectSet,
};

/// Arms an idle timer or rearms an already active timer.
///
/// A new handle needs a fresh heap entry, while an active handle already owns
/// a slot and only updates its key in place.
pub fn transition_arm(
    hot: handle.HotRecord,
    now_ns: u64,
    timeout_ns: u64,
    repeat_ns: u64,
    sequence: u64,
) errors.Error!ArmTransition {
    if (hot.get_kind() != .timer) return error.InvalidArgument;
    const activated = try handle.transition_activate(hot);
    const deadline_ns = now_ns +| timeout_ns;

    var effects = EffectSet.empty;
    effects.add(if (hot.get_state() == .active) .heap_rearm else .heap_arm);
    std.debug.assert(activated.hot.get_state() == .active);
    std.debug.assert(deadline_ns >= now_ns);

    return .{
        .handle_transition = activated,
        .deadline_ns = deadline_ns,
        .repeat_ns = repeat_ns,
        .sequence = sequence,
        .effects = effects,
    };
}

/// Resolves a timer expiry as one-shot or repeating.
///
/// Repeating timers rearm from the previous deadline so callback latency cannot
/// accumulate into drift; one-shot timers deactivate their handle.
pub fn transition_fire(
    hot: handle.HotRecord,
    deadline_ns: u64,
    repeat_ns: u64,
    next_sequence: u64,
) errors.Error!FireTransition {
    if (hot.get_kind() != .timer) return error.InvalidArgument;
    switch (hot.get_state()) {
        .active => {},
        .closing, .closed => return error.Closing,
        .unused, .idle => return error.InvalidArgument,
    }

    var effects = EffectSet.empty;
    effects.add(.invoke_timer_callback);
    if (repeat_ns != 0) {
        effects.add(.heap_rearm);
        const next_deadline_ns = deadline_ns +| repeat_ns;
        std.debug.assert(next_deadline_ns >= deadline_ns);
        return .{
            .handle_transition = null,
            .next_deadline_ns = next_deadline_ns,
            .next_sequence = next_sequence,
            .effects = effects,
        };
    }

    const deactivated = try handle.transition_deactivate(hot);
    effects.add(.deactivate_handle);
    std.debug.assert(deactivated.hot.get_state() == .idle);
    return .{
        .handle_transition = deactivated,
        .next_deadline_ns = null,
        .next_sequence = next_sequence,
        .effects = effects,
    };
}

/// Removes an armed timer and deactivates its active handle.
///
/// Disarming an unarmed timer is idempotent and requests no effects.
pub fn transition_disarm(hot: handle.HotRecord, armed: bool) errors.Error!DisarmTransition {
    if (hot.get_kind() != .timer) return error.InvalidArgument;
    switch (hot.get_state()) {
        .closing, .closed => return error.Closing,
        .unused => return error.InvalidArgument,
        .idle, .active => {},
    }
    if (!armed) return .{ .handle_transition = null, .effects = EffectSet.empty };

    var effects = EffectSet.empty;
    effects.add(.heap_disarm);
    if (hot.get_state() == .active) {
        const deactivated = try handle.transition_deactivate(hot);
        effects.add(.deactivate_handle);
        std.debug.assert(deactivated.hot.get_state() == .idle);
        return .{ .handle_transition = deactivated, .effects = effects };
    }
    return .{ .handle_transition = null, .effects = effects };
}

/// Loop-owned contiguous min-heap allocated once with an ordered zero-delay FIFO.
pub const TimerHeap = struct {
    entries: []HotEntry = &.{},
    timers: []?*Timer = &.{},
    pending: timer_fifo.Fifo(Timer) = .{},
    len: u32 = 0,
    capacity_max: u32 = 0,
    sequence_next: u64 = 1,
    counters: metrics.TimerCounters = .{},

    pub fn init_in_place(self: *TimerHeap, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
        if (capacity_max == 0) return error.InvalidArgument;
        const cap: usize = @intCast(capacity_max);
        const entries = gpa.alloc(HotEntry, cap) catch return error.OutOfMemory;
        errdefer gpa.free(entries);
        const timers = gpa.alloc(?*Timer, cap) catch return error.OutOfMemory;
        errdefer gpa.free(timers);
        @memset(timers, null);
        const pending_slots = gpa.alloc(?*Timer, cap) catch return error.OutOfMemory;
        @memset(pending_slots, null);
        self.* = .{
            .entries = entries,
            .timers = timers,
            .capacity_max = capacity_max,
        };
        self.pending.bind(pending_slots, capacity_max);
        std.debug.assert(self.capacity_max == @as(u32, @intCast(self.entries.len)));
        std.debug.assert(self.capacity_max == @as(u32, @intCast(self.timers.len)));
    }

    /// Frees heap storage; requires every armed timer disarmed first.
    pub fn deinit(self: *TimerHeap, gpa: std.mem.Allocator) void {
        std.debug.assert(self.len == 0 and self.pending.is_empty());
        if (self.entries.len > 0) gpa.free(self.entries);
        if (self.timers.len > 0) gpa.free(self.timers);
        self.pending.deinit(gpa);

        self.* = .{};
    }

    pub fn count(self: *const TimerHeap) u32 {
        return self.len + self.pending.count();
    }

    pub fn is_empty(self: *const TimerHeap) bool {
        return self.len == 0 and self.pending.is_empty();
    }

    pub fn capacity(self: *const TimerHeap) u32 {
        return self.capacity_max;
    }

    /// Returns the next FIFO tie-break sequence and advances it with wrapping.
    pub fn next_sequence(self: *TimerHeap) u64 {
        const sequence = self.sequence_next;
        self.sequence_next +%= 1;
        return sequence;
    }

    /// Arms a timer, or updates an armed timer in place without extra capacity.
    pub fn arm(self: *TimerHeap, timer: *Timer, deadline_ns: u64, repeat_ns: u64) errors.Error!void {
        return self.schedule(timer, deadline_ns, repeat_ns, null);
    }

    /// Arms from the loop clock so zero-delay rearms use the ordered FIFO.
    pub fn arm_at_now(
        self: *TimerHeap,
        timer: *Timer,
        deadline_ns: u64,
        repeat_ns: u64,
        now_ns: u64,
    ) errors.Error!void {
        return self.schedule(timer, deadline_ns, repeat_ns, now_ns);
    }

    fn schedule(
        self: *TimerHeap,
        timer: *Timer,
        deadline_ns: u64,
        repeat_ns: u64,
        now_ns: ?u64,
    ) errors.Error!void {
        std.debug.assert(timer.handle.kind == .timer);
        std.debug.assert(self.len <= self.capacity_max);
        std.debug.assert(self.pending.count() <= self.capacity_max);
        if (timer.pending_index != no_index) {
            self.pending.detach(timer);
            self.counters.rearms += 1;
            const sequence = self.next_sequence();
            self.complete_arm(timer, deadline_ns, repeat_ns, sequence, now_ns);
            return;
        }
        if (timer.heap_index != no_index) {
            self.rearm(timer, deadline_ns, repeat_ns);
            return;
        }
        if (self.count() >= self.capacity_max) return error.QueueFull;

        self.counters.arms += 1;
        const sequence = self.next_sequence();
        self.complete_arm(timer, deadline_ns, repeat_ns, sequence, now_ns);
    }

    fn complete_arm(
        self: *TimerHeap,
        timer: *Timer,
        deadline_ns: u64,
        repeat_ns: u64,
        sequence: u64,
        now_ns: ?u64,
    ) void {
        if (self.pending.eligible(deadline_ns, sequence, now_ns)) {
            std.debug.assert(timer.heap_index == no_index and timer.pending_index == no_index);
            std.debug.assert(self.len + self.pending.count() <= self.capacity_max);
            self.pending.append(timer, deadline_ns, repeat_ns, sequence);
            self.counters.immediate_arms += 1;
            std.debug.assert(timer.is_armed());
            return;
        }
        self.push_heap(timer, deadline_ns, repeat_ns, sequence);
    }

    fn push_heap(
        self: *TimerHeap,
        timer: *Timer,
        deadline_ns: u64,
        repeat_ns: u64,
        sequence: u64,
    ) void {
        std.debug.assert(self.len < self.capacity_max);
        std.debug.assert(timer.heap_index == no_index and timer.pending_index == no_index);
        const index = self.len;
        self.entries[index] = .{
            .deadline_ns = deadline_ns,
            .sequence = sequence,
            .slot_index = timer.handle.slot.index,
            .generation = timer.handle.slot.generation,
        };
        self.timers[index] = timer;
        timer.heap_index = index;
        timer.deadline_ns = deadline_ns;
        timer.repeat_ns = repeat_ns;
        timer.sequence = sequence;
        self.len += 1;
        self.sift_up(index);

        std.debug.assert(timer.is_armed() and timer.heap_index < self.len);
        std.debug.assert(self.timers[timer.heap_index] == timer);
        std.debug.assert(self.entries[timer.heap_index].deadline_ns == deadline_ns);
        std.debug.assert(self.entries[timer.heap_index].sequence == sequence);
    }

    /// Updates an armed timer's key and sequence in place with O(log n) sifts.
    pub fn rearm(self: *TimerHeap, timer: *Timer, new_deadline_ns: u64, new_repeat_ns: u64) void {
        if (timer.pending_index != no_index) {
            // Detach frees the timer's own slot, so rearming cannot overflow capacity.
            self.schedule(timer, new_deadline_ns, new_repeat_ns, null) catch unreachable;
            return;
        }
        std.debug.assert(timer.heap_index != no_index);
        self.counters.rearms += 1;
        const index = timer.heap_index;
        self.assert_live(index, timer);
        const sequence = self.next_sequence();
        timer.deadline_ns = new_deadline_ns;
        timer.repeat_ns = new_repeat_ns;
        timer.sequence = sequence;
        self.entries[index] = .{
            .deadline_ns = new_deadline_ns,
            .sequence = sequence,
            .slot_index = timer.handle.slot.index,
            .generation = timer.handle.slot.generation,
        };
        self.sift_up(index);
        self.sift_down(timer.heap_index);

        std.debug.assert(self.timers[timer.heap_index] == timer);
        std.debug.assert(self.entries[timer.heap_index].deadline_ns == new_deadline_ns);
        std.debug.assert(self.entries[timer.heap_index].sequence == sequence);
    }

    /// Removes an armed timer and reports whether a slot was freed.
    pub fn disarm(self: *TimerHeap, timer: *Timer) bool {
        if (timer.pending_index != no_index) {
            self.counters.disarms += 1;
            self.pending.detach(timer);
            std.debug.assert(!timer.is_armed());
            return true;
        }
        if (timer.heap_index == no_index) return false;
        self.counters.disarms += 1;
        const index = timer.heap_index;
        self.assert_live(index, timer);
        const last = self.len - 1;
        if (index != last) {
            self.entries[index] = self.entries[last];
            self.timers[index] = self.timers[last];
            std.debug.assert(self.timers[index] != null);
            self.timers[index].?.heap_index = index;
        }

        self.timers[last] = null;
        self.len = last;
        timer.heap_index = no_index;
        if (index < self.len) {
            const moved = self.timers[index].?;
            self.sift_up(index);
            self.sift_down(moved.heap_index);
        }

        std.debug.assert(!timer.is_armed() and self.timers[self.len] == null);
        return true;
    }

    /// Bounded cold scan used by handle close to avoid a handle -> timer cycle.
    pub fn disarm_handle(self: *TimerHeap, target: *const handle.Handle) bool {
        var index: u32 = 0;
        while (index < self.len) : (index += 1) {
            std.debug.assert(self.timers[index] != null);
            const entry_timer = self.timers[index].?;
            if (&entry_timer.handle == target) return self.disarm(entry_timer);
        }
        if (!self.pending.is_empty()) {
            for (self.pending.slots) |maybe_timer| {
                const entry_timer = maybe_timer orelse continue;
                if (&entry_timer.handle == target) return self.disarm(entry_timer);
            }
        }
        return false;
    }

    pub fn peek_deadline_ns(self: *const TimerHeap) ?u64 {
        const heap_deadline: ?u64 = if (self.len != 0) self.entries[0].deadline_ns else null;
        const pending_deadline: ?u64 = if (self.pending.front()) |timer| timer.deadline_ns else null;
        if (heap_deadline == null) return pending_deadline;
        if (pending_deadline == null) return heap_deadline;
        return @min(heap_deadline.?, pending_deadline.?);
    }

    /// Returns the poll wait until the earliest deadline, saturating at zero.
    pub fn next_timeout_ns(self: *const TimerHeap, now_ns: u64) ?u64 {
        const deadline = self.peek_deadline_ns() orelse return null;
        return deadline -| now_ns;
    }

    /// Pops the earliest due timer from the heap or immediate FIFO.
    pub fn pop_due(self: *TimerHeap, now_ns: u64) ?*Timer {
        const heap_due = self.len != 0 and self.entries[0].deadline_ns <= now_ns;
        const pending_timer = self.pending.front();
        const pending_due = if (pending_timer) |timer| timer.deadline_ns <= now_ns else false;
        if (!heap_due and !pending_due) return null;
        const take_pending = if (pending_due and heap_due) blk: {
            const pending_value = pending_timer.?;
            const heap_entry = self.entries[0];
            break :blk !timer_fifo.key_less(
                heap_entry.deadline_ns,
                heap_entry.sequence,
                pending_value.deadline_ns,
                pending_value.sequence,
            );
        } else pending_due;
        if (take_pending) {
            self.counters.pops += 1;
            const timer = self.pending.pop_front();
            std.debug.assert(!timer.is_armed());
            return timer;
        }
        return self.pop_heap_root();
    }

    fn pop_heap_root(self: *TimerHeap) *Timer {
        std.debug.assert(self.len > 0);
        const timer = self.timers[0].?;
        std.debug.assert(timer.heap_index == 0);
        self.assert_live(0, timer);
        self.counters.pops += 1;
        const last = self.len - 1;
        if (last != 0) {
            self.entries[0] = self.entries[last];
            self.timers[0] = self.timers[last];
            std.debug.assert(self.timers[0] != null);
            self.timers[0].?.heap_index = 0;
        }

        self.timers[last] = null;
        self.len = last;
        timer.heap_index = no_index;
        if (self.len > 0) self.sift_down(0);

        std.debug.assert(!timer.is_armed() and self.timers[self.len] == null);
        return timer;
    }

    fn assert_live(self: *const TimerHeap, index: u32, timer: *const Timer) void {
        std.debug.assert(index < self.len);
        std.debug.assert(self.timers[index] == timer);
        std.debug.assert(self.entries[index].slot_index == timer.handle.slot.index);
        std.debug.assert(self.entries[index].generation == timer.handle.slot.generation);
    }

    fn min_child(self: *const TimerHeap, index: u32) ?u32 {
        const left_u64 = @as(u64, index) * 2 + 1;
        if (left_u64 >= @as(u64, self.len)) return null;
        const left: u32 = @intCast(left_u64);
        const right_u64 = left_u64 + 1;
        if (right_u64 >= @as(u64, self.len)) return left;
        const right: u32 = @intCast(right_u64);
        return if (entry_less(self.entries[right], self.entries[left])) right else left;
    }

    /// Iterative hole sift toward the root with explicit bounded steps.
    fn sift_up(self: *TimerHeap, start_index: u32) void {
        std.debug.assert(start_index < self.len);
        const item_entry = self.entries[start_index];
        const item_timer = self.timers[start_index].?;
        var hole = start_index;
        var step: u32 = 0;
        var swaps: u32 = 0;
        while (step < max_sift_steps) : (step += 1) {
            if (hole == 0) break;
            const parent = (hole - 1) / 2;
            if (!entry_less(item_entry, self.entries[parent])) break;
            self.entries[hole] = self.entries[parent];
            const parent_timer = self.timers[parent].?;
            self.timers[hole] = parent_timer;
            parent_timer.heap_index = hole;
            swaps += 1;
            hole = parent;
        }
        if (swaps != 0) {
            self.entries[hole] = item_entry;
            self.timers[hole] = item_timer;
            item_timer.heap_index = hole;
        }
        self.counters.sift_up_steps += @as(u64, swaps);
        self.counters.max_sift_up = @max(self.counters.max_sift_up, swaps);
        if (hole > 0) std.debug.assert(!entry_less(self.entries[hole], self.entries[(hole - 1) / 2]));
        std.debug.assert(self.timers[hole].?.heap_index == hole);
    }

    /// Iterative hole sift away from the root with explicit bounded steps.
    fn sift_down(self: *TimerHeap, start_index: u32) void {
        std.debug.assert(start_index < self.len);
        const item_entry = self.entries[start_index];
        const item_timer = self.timers[start_index].?;
        var hole = start_index;
        var step: u32 = 0;
        var swaps: u32 = 0;
        while (step < max_sift_steps) : (step += 1) {
            const child = self.min_child(hole) orelse break;
            if (!entry_less(self.entries[child], item_entry)) break;
            self.entries[hole] = self.entries[child];
            const child_timer = self.timers[child].?;
            self.timers[hole] = child_timer;
            child_timer.heap_index = hole;
            swaps += 1;
            hole = child;
        }
        if (swaps != 0) {
            self.entries[hole] = item_entry;
            self.timers[hole] = item_timer;
            item_timer.heap_index = hole;
        }
        self.counters.sift_down_steps += @as(u64, swaps);
        self.counters.max_sift_down = @max(self.counters.max_sift_down, swaps);
        if (self.min_child(hole)) |child| {
            std.debug.assert(!entry_less(self.entries[child], self.entries[hole]));
        }
        std.debug.assert(self.timers[hole].?.heap_index == hole);
    }
};

/// Heap capacity is u32, so the tree depth never exceeds 32 parent steps.
const max_sift_steps: u32 = 32;

fn entry_less(a: HotEntry, b: HotEntry) bool {
    return timer_fifo.key_less(a.deadline_ns, a.sequence, b.deadline_ns, b.sequence);
}

comptime {
    std.debug.assert(@sizeOf(Effect) == 1);
    std.debug.assert(@sizeOf(EffectSet) == 2);
    std.debug.assert(@sizeOf(HotEntry) == 24);
    std.debug.assert(@alignOf(HotEntry) >= 4);
    std.debug.assert(@offsetOf(HotEntry, "deadline_ns") == 0);
    std.debug.assert(@offsetOf(HotEntry, "sequence") == 8);
    std.debug.assert(@offsetOf(HotEntry, "slot_index") == 16);
    std.debug.assert(@offsetOf(HotEntry, "generation") == 20);
}
