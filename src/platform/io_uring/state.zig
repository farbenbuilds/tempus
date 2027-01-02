//! Platform-neutral io_uring completion state machine.
//! All storage is allocated once at init and completion classification is pure.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");
const types = @import("types.zig");
const cqe = @import("cqe.zig");

const Err = errors.Error;

pub const cqe_flag_buffer = types.cqe_flag_buffer;

pub const cqe_flag_more = types.cqe_flag_more;

pub const cqe_buffer_shift = types.cqe_buffer_shift;

pub const OpKind = types.OpKind;

pub const OpId = types.OpId;

pub const OneshotState = types.OneshotState;

pub const OneshotFlags = types.OneshotFlags;

pub const OneshotSlot = types.OneshotSlot;

pub const MultishotState = types.MultishotState;

pub const MultishotSlot = types.MultishotSlot;

pub const ProvidedBufferOwner = types.ProvidedBufferOwner;

pub const BudgetConfig = types.BudgetConfig;

pub const StageResult = types.StageResult;

pub const CancelRequest = types.CancelRequest;

pub const CancelBegin = struct {
    request: CancelRequest,
    prior_state: OneshotState,
};

pub const MultishotEvent = types.MultishotEvent;

pub const CqeAction = types.CqeAction;

pub const WakeMode = types.WakeMode;

/// Generation-tagged ring state machine shared by the io_uring backend.
pub const RingState = struct {
    config: BudgetConfig,
    oneshots: []OneshotSlot,
    multishots: []MultishotSlot,
    provided_buffers: types.ProvidedBuffers,
    staged_order: []u32,
    oneshots_free_head: u32 = types.no_oneshot_slot,
    multishots_free_head: u32 = types.no_oneshot_slot,
    last_oneshot_index: u32 = 0,
    staged_order_head: u32 = 0,
    staged_order_len: u32 = 0,
    staged_sqes: u32 = 0,
    in_flight_oneshot: u32 = 0,
    active_multishot: u32 = 0,
    in_flight_cancels: u32 = 0,
    in_flight_timeouts: u32 = 0,
    wake_armed: bool = false,
    wake_generation: u32 = types.first_generation,
    cleanup_mode: bool = false,

    pub fn init_in_place(self: *RingState, gpa: std.mem.Allocator, config: BudgetConfig) Err!void {
        try config.validate();
        const oneshots = try gpa.alloc(OneshotSlot, @intCast(config.max_oneshot));
        errdefer gpa.free(oneshots);
        const multishots = try gpa.alloc(MultishotSlot, @intCast(config.max_multishot));
        errdefer gpa.free(multishots);
        var buffers: types.ProvidedBuffers = undefined;
        try buffers.init_in_place(gpa, config.max_provided_buffers);
        errdefer buffers.deinit(gpa);
        const staged_order = try gpa.alloc(u32, @intCast(config.sq_entries));
        errdefer gpa.free(staged_order);

        for (oneshots, 0..) |*slot, index| {
            slot.* = .{};
            slot.token = if (index + 1 < oneshots.len)
                @intCast(index + 1)
            else
                @as(u64, types.no_oneshot_slot);
        }
        for (multishots, 0..) |*slot, index| {
            slot.* = .{};
            slot.token = if (index + 1 < multishots.len)
                @intCast(index + 1)
            else
                @as(u64, types.no_oneshot_slot);
        }

        self.* = .{
            .config = config,
            .oneshots = oneshots,
            .multishots = multishots,
            .provided_buffers = buffers,
            .staged_order = staged_order,
            .oneshots_free_head = 0,
            .multishots_free_head = 0,
        };
    }

    pub fn deinit(self: *RingState, gpa: std.mem.Allocator) void {
        std.debug.assert(self.in_flight_oneshot == 0);
        std.debug.assert(self.active_multishot == 0);
        std.debug.assert(self.in_flight_cancels == 0);
        std.debug.assert(self.in_flight_timeouts == 0);
        std.debug.assert(self.staged_sqes == 0);
        std.debug.assert(self.staged_order_len == 0);
        std.debug.assert(!self.wake_armed);
        self.provided_buffers.assert_no_active_groups();

        gpa.free(self.staged_order);
        self.provided_buffers.deinit(gpa);
        gpa.free(self.multishots);
        gpa.free(self.oneshots);
    }

    fn push_staged(self: *RingState, entry: u32) void {
        const capacity = self.staged_order.len;
        std.debug.assert(self.staged_order_len < capacity);
        const offset: usize = @as(usize, self.staged_order_head) +
            @as(usize, self.staged_order_len);
        const index = if (offset >= capacity) offset - capacity else offset;
        self.staged_order[index] = entry;
        self.staged_order_len += 1;
    }

    fn pop_staged_head(self: *RingState) u32 {
        std.debug.assert(self.staged_order_len > 0);
        const capacity = self.staged_order.len;
        const head: usize = @intCast(self.staged_order_head);
        const entry = self.staged_order[head];
        const next = head + 1;
        self.staged_order_head = @intCast(if (next == capacity) 0 else next);
        self.staged_order_len -= 1;
        return entry;
    }

    fn pop_staged_tail(self: *RingState) u32 {
        std.debug.assert(self.staged_order_len > 0);
        const capacity = self.staged_order.len;
        const offset: usize = @as(usize, self.staged_order_head) +
            @as(usize, self.staged_order_len) - 1;
        const index = if (offset >= capacity) offset - capacity else offset;
        self.staged_order_len -= 1;
        return self.staged_order[index];
    }

    fn find_free_oneshot(self: *RingState) ?usize {
        if (self.oneshots_free_head == types.no_oneshot_slot) return null;
        const index: usize = @intCast(self.oneshots_free_head);
        const slot = &self.oneshots[index];
        const unused: u8 = @backingInt(OneshotState.unused);
        std.debug.assert(slot.state == unused);
        self.oneshots_free_head = @intCast(slot.token);
        return index;
    }

    fn find_free_multishot(self: *RingState) ?usize {
        if (self.multishots_free_head == types.no_oneshot_slot) return null;
        const index: usize = @intCast(self.multishots_free_head);
        const slot = &self.multishots[index];
        const unused: u8 = @backingInt(MultishotState.unused);
        std.debug.assert(slot.state == unused);
        self.multishots_free_head = @intCast(slot.token);
        return index;
    }

    pub fn release_oneshot_slot(self: *RingState, index: usize) void {
        std.debug.assert(index < self.oneshots.len);
        const slot = &self.oneshots[index];
        slot.clear();
        slot.token = @as(u64, self.oneshots_free_head);
        self.oneshots_free_head = @intCast(index);
    }

    pub fn release_multishot_slot(self: *RingState, index: usize) void {
        std.debug.assert(index < self.multishots.len);
        const slot = &self.multishots[index];
        slot.clear();
        slot.token = @as(u64, self.multishots_free_head);
        self.multishots_free_head = @intCast(index);
    }

    pub fn mark_registered_buffer(self: *RingState, id: OpId) void {
        std.debug.assert(id.is_valid());
        std.debug.assert(id.index < self.oneshots.len);
        const slot = &self.oneshots[@as(usize, @intCast(id.index))];
        std.debug.assert(slot.generation == id.generation and slot.get_state() == .staged);
        var flags = slot.get_flags();
        flags.registered_buffer = true;
        slot.set_flags(flags);
    }

    pub fn has_registered_buffer_work(self: *const RingState) bool {
        const unused: u8 = @backingInt(OneshotState.unused);
        for (self.oneshots) |slot| {
            if (slot.state == unused) continue;
            if (slot.get_flags().registered_buffer) return true;
        }
        return false;
    }

    fn is_cancelable_oneshot(slot: OneshotSlot, token: u64) bool {
        if (slot.token != token) return false;
        const slot_state = slot.get_state();
        if (slot_state != .staged and slot_state != .submitted) return false;
        return !slot.get_flags().discard_completion;
    }

    pub fn find_oneshot_by_token(self: *const RingState, token: u64) ?OpId {
        if (self.last_oneshot_index < self.oneshots.len) {
            const hinted = self.oneshots[self.last_oneshot_index];
            if (is_cancelable_oneshot(hinted, token)) {
                return .{ .index = self.last_oneshot_index, .generation = hinted.generation };
            }
        }
        for (self.oneshots, 0..) |slot, index| {
            if (!is_cancelable_oneshot(slot, token)) continue;
            return .{ .index = @intCast(index), .generation = slot.generation };
        }
        return null;
    }

    pub fn user_cq_limit(self: *const RingState) u32 {
        const limit = self.config.cq_entries - self.config.cq_cancel_reserve;
        std.debug.assert(limit > 0);
        return limit;
    }

    pub fn used_user_cq(self: *const RingState) u32 {
        const used = self.in_flight_oneshot + self.active_multishot;
        std.debug.assert(used <= types.cancel_namespace_limit);
        return used;
    }

    pub fn can_accept_user_sqe(self: *const RingState) bool {
        return self.staged_sqes < self.config.sq_entries and
            self.used_user_cq() < self.user_cq_limit();
    }

    pub fn can_accept_control_sqe(self: *const RingState) bool {
        const controls = self.in_flight_cancels + self.in_flight_timeouts;
        // Normal control SQEs leave one reserved slot for wake; cleanup may use one extra slot.
        const reserve = if (self.cleanup_mode)
            self.config.cq_cancel_reserve
        else
            self.config.cq_cancel_reserve - 1;

        return self.staged_sqes < self.config.sq_entries and controls < reserve;
    }

    pub fn arm_wake(self: *RingState) Err!u64 {
        if (self.wake_armed) return error.Busy;
        if (self.staged_sqes >= self.config.sq_entries) return error.QueueFull;
        std.debug.assert(self.in_flight_cancels + self.in_flight_timeouts < self.config.cq_cancel_reserve);
        std.debug.assert(self.wake_generation != OpId.invalid_generation);

        self.staged_sqes += 1;
        self.wake_armed = true;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        return contract.UserData.encode(0, self.wake_generation, .wake);
    }

    pub fn rollback_wake(self: *RingState) void {
        std.debug.assert(self.wake_armed);
        std.debug.assert(self.staged_sqes > 0);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        self.staged_sqes -= 1;
        self.wake_armed = false;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn stage_timeout(self: *RingState) Err!u64 {
        if (!self.can_accept_control_sqe()) return error.QueueFull;

        self.in_flight_timeouts += 1;
        self.staged_sqes += 1;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(self.staged_order_len == self.staged_sqes);
        return types.timeout_user_data;
    }

    pub fn rollback_timeout(self: *RingState) void {
        std.debug.assert(self.in_flight_timeouts > 0);
        std.debug.assert(self.staged_sqes > 0);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        self.in_flight_timeouts -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    fn begin_control_cancel(self: *RingState) Err!void {
        if (!self.can_accept_control_sqe()) return error.QueueFull;

        self.in_flight_cancels += 1;
        self.staged_sqes += 1;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(self.staged_sqes <= self.config.sq_entries);
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn rollback_cancel_control(self: *RingState) void {
        std.debug.assert(self.in_flight_cancels > 0);
        std.debug.assert(self.staged_sqes > 0);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        self.in_flight_cancels -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn begin_cancel_wake(self: *RingState) Err!CancelRequest {
        if (!self.wake_armed) return error.InvalidArgument;
        try self.begin_control_cancel();

        return .{
            .target_user_data = contract.UserData.encode(0, self.wake_generation, .wake),
            .cancel_user_data = types.control_cancel_user_data,
        };
    }

    pub fn begin_cancel_timeouts(self: *RingState) Err!CancelRequest {
        if (self.in_flight_timeouts == 0) return error.InvalidArgument;
        try self.begin_control_cancel();
        return .{
            .target_user_data = types.timeout_user_data,
            .cancel_user_data = types.control_cancel_user_data,
        };
    }

    pub fn stage_oneshot(self: *RingState, fd: i32, op_kind: OpKind, token: u64, pins: bool) Err!StageResult {
        if (op_kind == .accept_multishot or op_kind == .recv_multishot) {
            return error.InvalidArgument;
        }
        if (!self.can_accept_user_sqe()) return error.QueueFull;
        const index = self.find_free_oneshot() orelse return error.QueueFull;

        const slot = &self.oneshots[index];
        const generation = OpId.next_generation(slot.generation);
        slot.* = .{
            .token = token,
            .generation = generation,
            .fd = fd,
            .state = @backingInt(OneshotState.staged),
            .op_kind = @backingInt(op_kind),
            .flags = @backingInt(OneshotFlags{ .buffer_pinned = pins }),
            .reserved = 0,
        };

        self.last_oneshot_index = @intCast(index);
        self.in_flight_oneshot += 1;
        self.staged_sqes += 1;
        self.push_staged(@intCast(index));
        std.debug.assert(@as(usize, self.in_flight_oneshot) <= self.oneshots.len);
        std.debug.assert(self.staged_sqes <= self.config.sq_entries);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        return .{
            .id = .{ .index = @intCast(index), .generation = generation },
            .user_data = contract.UserData.encode(@intCast(index), generation, .oneshot),
        };
    }

    pub fn rollback_oneshot(self: *RingState, id: OpId) void {
        std.debug.assert(self.in_flight_oneshot > 0);
        std.debug.assert(id.is_valid());
        const index: usize = @intCast(id.index);
        std.debug.assert(index < self.oneshots.len);
        std.debug.assert(self.pop_staged_tail() == id.index);
        const slot = &self.oneshots[index];
        std.debug.assert(slot.get_state() == .staged);
        std.debug.assert(slot.generation == id.generation);

        self.release_oneshot_slot(index);
        self.in_flight_oneshot -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn mark_submitted(self: *RingState, count: u32) void {
        std.debug.assert(count <= self.staged_sqes);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        self.staged_sqes -= count;
        var popped: u32 = 0;
        while (popped < count) : (popped += 1) {
            const entry = self.pop_staged_head();
            if (entry == types.no_oneshot_slot) continue;
            const slot = &self.oneshots[entry];
            if (slot.state == @backingInt(OneshotState.staged)) {
                slot.set_state(.submitted);
            }
        }

        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    fn resolve_oneshot(self: *RingState, id: OpId) Err!*OneshotSlot {
        if (!id.is_valid()) return error.InvalidArgument;
        const index: usize = @intCast(id.index);
        if (index >= self.oneshots.len) return error.InvalidArgument;
        const slot = &self.oneshots[index];
        if (slot.state == @backingInt(OneshotState.unused)) return error.InvalidArgument;
        if (slot.generation != id.generation) return error.InvalidArgument;
        return slot;
    }

    fn resolve_multishot(self: *RingState, id: OpId) Err!*MultishotSlot {
        if (!id.is_valid()) return error.InvalidArgument;
        const index: usize = @intCast(id.index);
        if (index >= self.multishots.len) return error.InvalidArgument;
        const slot = &self.multishots[index];
        if (slot.state == @backingInt(MultishotState.unused)) return error.InvalidArgument;
        if (slot.generation != id.generation) return error.InvalidArgument;
        return slot;
    }

    pub fn begin_cancel_oneshot_detail(self: *RingState, id: OpId) Err!CancelBegin {
        const slot = try self.resolve_oneshot(id);
        if (slot.state == @backingInt(OneshotState.cancel_requested)) return error.Busy;
        if (!self.can_accept_control_sqe()) return error.QueueFull;
        const prior_state = slot.get_state();
        std.debug.assert(prior_state == .staged or prior_state == .submitted);

        slot.set_state(.cancel_requested);
        self.in_flight_cancels += 1;
        self.staged_sqes += 1;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(self.staged_sqes <= self.config.sq_entries);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        const index: u24 = @intCast(id.index);
        return .{
            .request = .{
                .target_user_data = contract.UserData.encode(index, id.generation, .oneshot),
                .cancel_user_data = contract.UserData.encode(index, id.generation, .cancel),
            },
            .prior_state = prior_state,
        };
    }

    pub fn begin_cancel_oneshot(self: *RingState, id: OpId) Err!CancelRequest {
        return (try self.begin_cancel_oneshot_detail(id)).request;
    }

    pub fn rollback_cancel_oneshot(self: *RingState, id: OpId, prior_state: OneshotState) void {
        std.debug.assert(self.in_flight_cancels > 0);
        std.debug.assert(prior_state == .staged or prior_state == .submitted);
        std.debug.assert(id.is_valid());
        const index: usize = @intCast(id.index);
        std.debug.assert(index < self.oneshots.len);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        const slot = &self.oneshots[index];
        std.debug.assert(slot.get_state() == .cancel_requested);
        std.debug.assert(slot.generation == id.generation);

        slot.set_state(prior_state);
        self.in_flight_cancels -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn is_buffer_pinned(self: *const RingState, id: OpId) bool {
        if (!id.is_valid()) return false;
        const index: usize = @intCast(id.index);
        if (index >= self.oneshots.len) return false;
        const slot = self.oneshots[index];
        if (slot.state == @backingInt(OneshotState.unused)) return false;
        if (slot.generation != id.generation) return false;
        return slot.get_flags().buffer_pinned;
    }

    pub fn stage_multishot(self: *RingState, fd: i32, op: OpKind, group: u16, tok: u64) Err!StageResult {
        if (op != .accept_multishot and op != .recv_multishot) {
            return error.InvalidArgument;
        }
        if (!self.can_accept_user_sqe()) return error.QueueFull;
        const index = self.find_free_multishot() orelse return error.QueueFull;

        const slot = &self.multishots[index];
        const generation = OpId.next_generation(slot.generation);
        slot.* = .{
            .token = tok,
            .generation = generation,
            .fd = fd,
            .group_id = group,
            .state = @backingInt(MultishotState.active),
            .op_kind = @backingInt(op),
            .deliveries = 0,
        };

        self.active_multishot += 1;
        self.staged_sqes += 1;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(@as(usize, self.active_multishot) <= self.multishots.len);
        std.debug.assert(self.staged_sqes <= self.config.sq_entries);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        return .{
            .id = .{ .index = @intCast(index), .generation = generation },
            .user_data = contract.UserData.encode(@intCast(index), generation, .multishot),
        };
    }

    pub fn rollback_multishot(self: *RingState, id: OpId) void {
        std.debug.assert(self.active_multishot > 0);
        std.debug.assert(id.is_valid());
        const index: usize = @intCast(id.index);
        std.debug.assert(index < self.multishots.len);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        const slot = &self.multishots[index];
        std.debug.assert(slot.get_state() == .active);
        std.debug.assert(slot.generation == id.generation);

        self.release_multishot_slot(index);
        self.active_multishot -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn begin_cancel_multishot(self: *RingState, id: OpId) Err!CancelRequest {
        const slot = try self.resolve_multishot(id);
        if (slot.state == @backingInt(MultishotState.cancel_requested)) return error.Busy;
        if (!self.can_accept_control_sqe()) return error.QueueFull;

        slot.set_state(.cancel_requested);
        self.in_flight_cancels += 1;
        self.staged_sqes += 1;
        self.push_staged(types.no_oneshot_slot);
        std.debug.assert(self.staged_sqes <= self.config.sq_entries);
        std.debug.assert(self.staged_order_len == self.staged_sqes);

        const cancel_index = self.config.max_oneshot + id.index;
        std.debug.assert(cancel_index < types.cancel_namespace_limit);
        const target_index: u24 = @intCast(id.index);
        const cancel_slot: u24 = @intCast(cancel_index);
        return .{
            .target_user_data = contract.UserData.encode(target_index, id.generation, .multishot),
            .cancel_user_data = contract.UserData.encode(cancel_slot, id.generation, .cancel),
        };
    }

    pub fn rollback_cancel_multishot(self: *RingState, id: OpId) void {
        std.debug.assert(self.in_flight_cancels > 0);
        std.debug.assert(id.is_valid());
        const index: usize = @intCast(id.index);
        std.debug.assert(index < self.multishots.len);
        std.debug.assert(self.pop_staged_tail() == types.no_oneshot_slot);
        const slot = &self.multishots[index];
        std.debug.assert(slot.get_state() == .cancel_requested);
        std.debug.assert(slot.generation == id.generation);

        slot.set_state(.active);
        self.in_flight_cancels -= 1;
        self.staged_sqes -= 1;
        std.debug.assert(self.staged_order_len == self.staged_sqes);
    }

    pub fn classify_cqe(self: *RingState, user_data: u64, res: i32, flags: u32, ec: i32) CqeAction {
        return cqe.classify_cqe(self, user_data, res, flags, ec);
    }

    pub fn classify_cqe_mode(self: *RingState, data: u64, res: i32, flags: u32, ec: i32, mode: WakeMode) CqeAction {
        return cqe.classify_cqe_mode(self, data, res, flags, ec, mode);
    }

    pub fn has_in_flight_work(self: *const RingState) bool {
        return self.in_flight_oneshot > 0 or self.active_multishot > 0 or
            self.in_flight_cancels > 0 or self.in_flight_timeouts > 0 or
            self.staged_sqes > 0 or self.wake_armed;
    }

    pub fn has_user_work(self: *const RingState) bool {
        return self.in_flight_oneshot > 0 or self.active_multishot > 0 or
            self.in_flight_cancels > 0;
    }
};
