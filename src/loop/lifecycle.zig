//! Loop storage ownership extraction kept separate to bound loop.zig size.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const timer = @import("timer.zig");
const snapshot = @import("snapshot.zig");

/// Allocates all loop storage once; per-request and per-timer work never allocates.
pub fn init_storage_owned(
    comptime Self: type,
    comptime Backend: type,
    comptime Clock: type,
    comptime Config: type,
    self: *Self,
    gpa: std.mem.Allocator,
    clock: Clock,
    backend: Backend,
    config: Config,
) errors.Error!void {
    self.* = .{ .backend = backend, .clock = clock, .config = config };
    errdefer self.backend.deinit();
    try config.validate();
    const hot_capacity: usize = @intCast(config.handle_capacity_max);
    self.handle_hot = try gpa.alloc(handle.HotRecord, hot_capacity);
    errdefer gpa.free(self.handle_hot);
    for (self.handle_hot, 0..) |*hot, index| {
        hot.* = .{ .index = @intCast(index), .generation = handle.SlotId.invalid_generation };
    }
    self.handle_ptrs = try gpa.alloc(?*handle.Handle, hot_capacity);
    errdefer gpa.free(self.handle_ptrs);
    @memset(self.handle_ptrs, null);
    self.handle_free = try gpa.alloc(u32, hot_capacity);
    errdefer gpa.free(self.handle_free);
    for (self.handle_free, 0..) |*entry, position| {
        entry.* = @intCast(hot_capacity - 1 - position);
    }
    self.handle_free_len = @intCast(hot_capacity);
    const active_words = ((@as(usize, config.handle_capacity_max) - 1) / 64) + 1;
    self.active_bits = try gpa.alloc(u64, active_words * handle.kind_count);
    errdefer gpa.free(self.active_bits);
    @memset(self.active_bits, 0);
    self.closing_bits = try gpa.alloc(u64, active_words * handle.kind_count);
    errdefer gpa.free(self.closing_bits);
    @memset(self.closing_bits, 0);
    try self.poll_registry.init_in_place(gpa, config.handle_capacity_max);
    errdefer self.poll_registry.deinit(gpa);
    const observer_batch_len = @max(
        @max(config.idle_batch_max, config.prepare_batch_max),
        @max(config.check_batch_max, config.async_batch_max),
    );
    self.observer_batch = try gpa.alloc(snapshot.Entry, @intCast(observer_batch_len));
    errdefer gpa.free(self.observer_batch);
    try self.timer_heap.init_in_place(gpa, config.timer_capacity_max);
    errdefer self.timer_heap.deinit(gpa);
    try self.completions.init_in_place(config.completion_capacity_max);
    self.retained_completions = try gpa.alloc(*request.Request, @intCast(config.completion_capacity_max));
    errdefer gpa.free(self.retained_completions);
    self.timer_batch = try gpa.alloc(*timer.Timer, config.timer_batch_max);
    errdefer gpa.free(self.timer_batch);
    self.close_batch = try gpa.alloc(*handle.Handle, config.close_batch_max);
    errdefer gpa.free(self.close_batch);
    self.deferred_events = try gpa.alloc(Backend.Event, @intCast(config.poll_event_batch_max));
    errdefer gpa.free(self.deferred_events);
    try self.ops.init_in_place(gpa, config.op_capacity_max);
    errdefer self.ops.deinit(gpa);
    try self.stream_ops.init_in_place(gpa, config.stream_op_capacity_max);
    errdefer self.stream_ops.deinit(gpa);
    if (comptime @hasDecl(Backend, "poll_event_limit")) {
        const limit: u32 = Backend.poll_event_limit(&self.backend);
        if (config.poll_event_batch_max < limit) return error.InvalidArgument;
    }
    self.now_ns = self.clock.now();
    std.debug.assert(self.alive_handles == 0 and self.pending_requests == 0);
}

/// Frees loop-owned storage and backend state; the caller must have
/// closed every handle and settled every request first.
pub fn deinit(comptime Self: type, self: *Self, gpa: std.mem.Allocator) void {
    std.debug.assert(!self.iterating and self.alive_handles == 0 and self.pending_requests == 0);
    std.debug.assert(self.close.is_empty() and self.walk_head == null and self.timer_heap.is_empty());
    std.debug.assert(self.loop_ref_count == 0 and self.ops.active_count() == 0 and self.deferred_len == 0);
    std.debug.assert(self.stream_ops.active_count() == 0);
    std.debug.assert(self.retained_completion_len == 0);
    std.debug.assert(self.handle_free_len == self.handle_free.len);
    for (self.handle_ptrs) |pointer| std.debug.assert(pointer == null);
    gpa.free(self.retained_completions);
    gpa.free(self.deferred_events);
    gpa.free(self.close_batch);
    gpa.free(self.timer_batch);
    self.timer_heap.deinit(gpa);
    self.stream_ops.deinit(gpa);
    self.ops.deinit(gpa);
    gpa.free(self.observer_batch);
    self.poll_registry.deinit(gpa);
    gpa.free(self.handle_free);
    gpa.free(self.handle_ptrs);
    gpa.free(self.closing_bits);
    gpa.free(self.active_bits);
    gpa.free(self.handle_hot);
    self.backend.deinit();
}
