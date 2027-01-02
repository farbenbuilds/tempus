//! Pure io_uring state types shared by the state machine and platform backends.

const std = @import("std");
const errors = @import("../../core/error.zig");
const contract = @import("../contract.zig");

const Err = errors.Error;

const Event = contract.ReadyEvent;

/// Platform-neutral io_uring CQE flag bits, matched against kernel values on Linux.
pub const cqe_flag_buffer: u32 = 1 << 0;

pub const cqe_flag_more: u32 = 1 << 1;

pub const cqe_buffer_shift: u5 = 16;

pub const cancel_namespace_limit: u32 = 1 << 24;

pub const first_generation: u32 = 1;

/// Sentinel staged-order entry for SQEs that are not oneshot operations.
pub const no_oneshot_slot: u32 = std.math.maxInt(u32);

/// Shared user-data tags for kernel-owned timeout and control-cancel SQEs.
pub const timeout_user_data: u64 = contract.UserData.encode(0, 1, .timeout);

pub const control_cancel_user_data: u64 = contract.UserData.encode(0, 0, .cancel);

/// Eventfd wake read success length; mirrored against Linux errno values and
/// u64 size with comptime assertions in the Linux backend.
pub const wake_read_bytes: i32 = 8;

pub const neg_eintr: i32 = -4;

pub const neg_eagain: i32 = -11;

/// Wake implementation selected once by the init probe; never switched live.
pub const WakeMode = enum(u8) {
    read_in_ring = 0,
    poll_add_drain = 1,
};

pub const OpKind = enum(u8) {
    nop = 0,
    poll_add = 1,
    read = 2,
    write = 3,
    accept = 4,
    connect = 5,
    send = 6,
    recv = 7,
    close = 8,
    accept_multishot = 9,
    recv_multishot = 10,
    sendmsg = 11,
    recvmsg = 12,
};

pub fn translate_poll_mask(mask: u32) contract.Interest {
    const linux = std.os.linux;
    var interest: contract.Interest = .{};
    if ((mask & linux.POLL.IN) != 0) interest.readable = true;
    if ((mask & linux.POLL.OUT) != 0) interest.writable = true;
    if ((mask & linux.POLL.ERR) != 0) interest.error_event = true;
    if ((mask & linux.POLL.HUP) != 0) interest.hangup = true;
    if ((mask & linux.EPOLL.RDHUP) != 0) interest.rdhup = true;
    return interest;
}

/// Dense slot identity with a generation tag. Generation 0 is always invalid.
pub const OpId = extern struct {
    index: u32 = invalid_index,
    generation: u32 = invalid_generation,

    pub const invalid_index: u32 = std.math.maxInt(u32);

    pub const invalid_generation: u32 = 0;

    pub const invalid: OpId = .{};

    pub fn is_valid(self: OpId) bool {
        return self.index != invalid_index and self.generation != invalid_generation;
    }

    pub fn eql(a: OpId, b: OpId) bool {
        return a.index == b.index and a.generation == b.generation;
    }

    pub fn next_generation(current: u32) u32 {
        const next = current +% 1;
        return if (next == invalid_generation) 1 else next;
    }
};

pub const OneshotState = enum(u8) {
    unused = 0,
    staged = 1,
    submitted = 2,
    cancel_requested = 3,
};

pub const OneshotFlags = packed struct(u8) {
    buffer_pinned: bool = false,
    cancel_cqe_seen: bool = false,
    discard_completion: bool = false,
    registered_buffer: bool = false,
    reserved: u4 = 0,
};

pub const OneshotSlot = extern struct {
    token: u64 align(8) = 0,
    generation: u32 = 0,
    fd: i32 = -1,
    state: u8 = @backingInt(OneshotState.unused),
    op_kind: u8 = @backingInt(OpKind.nop),
    flags: u8 = 0,
    reserved: u8 = 0,

    pub fn get_state(self: OneshotSlot) OneshotState {
        return @fromBackingInt(self.state);
    }

    pub fn set_state(self: *OneshotSlot, value: OneshotState) void {
        self.state = @backingInt(value);
    }

    pub fn get_flags(self: OneshotSlot) OneshotFlags {
        return @fromBackingInt(self.flags);
    }

    pub fn set_flags(self: *OneshotSlot, flags: OneshotFlags) void {
        self.flags = @backingInt(flags);
    }

    pub fn clear(self: *OneshotSlot) void {
        std.debug.assert(self.get_state() != .unused);
        const generation = OpId.next_generation(self.generation);
        self.* = .{ .generation = generation };
        std.debug.assert(self.get_state() == .unused);
    }
};

pub const MultishotState = enum(u8) {
    unused = 0,
    active = 1,
    cancel_requested = 2,
};

pub const MultishotSlot = extern struct {
    token: u64 align(8) = 0,
    generation: u32 = 0,
    fd: i32 = -1,
    group_id: u16 = 0,
    state: u8 = @backingInt(MultishotState.unused),
    op_kind: u8 = @backingInt(OpKind.accept_multishot),
    deliveries: u32 = 0,

    pub fn get_state(self: MultishotSlot) MultishotState {
        return @fromBackingInt(self.state);
    }

    pub fn set_state(self: *MultishotSlot, value: MultishotState) void {
        self.state = @backingInt(value);
    }

    pub fn clear(self: *MultishotSlot) void {
        std.debug.assert(self.get_state() != .unused);
        const generation = OpId.next_generation(self.generation);
        self.* = .{ .generation = generation };
        std.debug.assert(self.get_state() == .unused);
    }
};

pub const ProvidedBufferOwner = enum(u8) {
    free = 0,
    kernel = 1,
    consumer = 2,
};

/// Per-buffer ownership entry keyed by (group_id, buffer_id).
pub const ProvidedBufferSlot = extern struct {
    group_id: u16 = 0,
    buffer_id: u16 = 0,
    owner: u8 = @backingInt(ProvidedBufferOwner.free),
    active: u8 = 0,

    pub fn get_owner(self: ProvidedBufferSlot) ProvidedBufferOwner {
        return @fromBackingInt(self.owner);
    }

    pub fn set_owner(self: *ProvidedBufferSlot, value: ProvidedBufferOwner) void {
        self.owner = @backingInt(value);
    }
};

/// Bounded per-group provided-buffer ownership table.
pub const ProvidedBuffers = struct {
    slots: []ProvidedBufferSlot,

    pub fn init_in_place(self: *ProvidedBuffers, gpa: std.mem.Allocator, capacity: u32) Err!void {
        const slots = try gpa.alloc(ProvidedBufferSlot, @intCast(capacity));
        errdefer gpa.free(slots);
        for (slots) |*slot| slot.* = .{};

        self.* = .{ .slots = slots };
    }

    pub fn deinit(self: *ProvidedBuffers, gpa: std.mem.Allocator) void {
        gpa.free(self.slots);
    }

    fn find(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) ?*ProvidedBufferSlot {
        for (self.slots) |*slot| {
            if (slot.active != 0 and slot.group_id == group_id and slot.buffer_id == buffer_id) return slot;
        }
        return null;
    }

    fn find_const(self: *const ProvidedBuffers, group_id: u16, buffer_id: u16) ?ProvidedBufferSlot {
        for (self.slots) |slot| {
            if (slot.active != 0 and slot.group_id == group_id and slot.buffer_id == buffer_id) return slot;
        }
        return null;
    }

    pub fn reserve_group(self: *ProvidedBuffers, group_id: u16, count: u16) Err!void {
        var available: u16 = 0;
        for (self.slots) |slot| {
            if (slot.active != 0 and slot.group_id == group_id) return error.Busy;
            if (slot.active == 0) available += 1;
        }
        if (available < count) return error.QueueFull;

        var assigned: u16 = 0;
        for (self.slots) |*slot| {
            if (slot.active != 0) continue;
            slot.* = .{ .group_id = group_id, .buffer_id = assigned, .active = 1 };
            assigned += 1;
            if (assigned == count) return;
        }
    }

    pub fn release_group(self: *ProvidedBuffers, group_id: u16) void {
        for (self.slots) |*slot| {
            if (slot.active != 0 and slot.group_id == group_id) slot.* = .{};
        }
    }

    pub fn assert_no_active_groups(self: *const ProvidedBuffers) void {
        for (self.slots) |slot| std.debug.assert(slot.active == 0);
    }

    pub fn provide(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) Err!void {
        const slot = self.find(group_id, buffer_id) orelse return error.InvalidArgument;
        if (slot.get_owner() != .free) return error.Busy;
        slot.set_owner(.kernel);
    }

    pub fn checkout(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) Err!void {
        const slot = self.find(group_id, buffer_id) orelse return error.InvalidArgument;
        if (slot.get_owner() != .kernel) return error.InvalidArgument;
        slot.set_owner(.consumer);
    }

    pub fn release(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) Err!void {
        const slot = self.find(group_id, buffer_id) orelse return error.InvalidArgument;
        switch (slot.get_owner()) {
            .consumer => slot.set_owner(.free),
            .kernel => return error.Busy,
            .free => return error.InvalidArgument,
        }
    }

    pub fn reprovide(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) Err!void {
        const slot = self.find(group_id, buffer_id) orelse return error.InvalidArgument;
        switch (slot.get_owner()) {
            .consumer => slot.set_owner(.kernel),
            .kernel => return error.Busy,
            .free => return error.InvalidArgument,
        }
    }

    pub fn rollback_reprovide(self: *ProvidedBuffers, group_id: u16, buffer_id: u16) void {
        const slot = self.find(group_id, buffer_id) orelse {
            std.debug.assert(false);
            return;
        };
        std.debug.assert(slot.get_owner() == .kernel);
        slot.set_owner(.consumer);
    }

    pub fn owner(self: *const ProvidedBuffers, group_id: u16, buffer_id: u16) ?ProvidedBufferOwner {
        const slot = self.find_const(group_id, buffer_id) orelse return null;
        return slot.get_owner();
    }
};

pub const BudgetConfig = struct {
    sq_entries: u32 = 64,
    cq_entries: u32 = 128,
    cq_cancel_reserve: u32 = 16,
    max_oneshot: u32 = 64,
    max_multishot: u32 = 16,
    max_provided_buffers: u16 = 32,

    pub fn validate(self: BudgetConfig) Err!void {
        const user_slots: u64 = @as(u64, self.max_oneshot) + @as(u64, self.max_multishot);
        // User CQEs, the wake CQE, and the reserved control CQEs must all fit.
        const required_cq: u64 = user_slots + @as(u64, self.cq_cancel_reserve) + 1;
        const valid = self.sq_entries > 0 and self.cq_cancel_reserve > 0 and
            self.max_oneshot > 0 and self.max_multishot > 0 and
            user_slots <= @as(u64, cancel_namespace_limit) and
            @as(u64, self.cq_entries) >= required_cq and
            self.max_provided_buffers > 0;

        if (!valid) return error.InvalidArgument;
    }
};

pub const StageResult = struct {
    id: OpId,
    user_data: u64,
};

pub const CancelRequest = struct {
    target_user_data: u64,
    cancel_user_data: u64,
};

pub const MultishotEvent = struct {
    event: Event,
    terminal: bool,
    buffer_id: ?u16,
};

pub const Multishot = MultishotEvent;

pub const CqeAction = union(enum) {
    ignore,
    wake_rearm,
    wake_interrupted,
    wake_canceled,
    wake_would_block,
    wake_protocol_error: i32,
    cancel_reaped,
    oneshot_complete: Event,
    multishot_event: Multishot,
};

/// Pure classification of an in-ring eventfd wake read CQE result. `canceled`
/// is the negative ECANCELED result code supplied by the platform layer.
pub fn classify_wake_read(res: i32, canceled: i32) CqeAction {
    if (res == wake_read_bytes) return .wake_rearm;
    if (res == canceled) return .wake_canceled;
    if (res == neg_eintr) return .wake_interrupted;
    if (res == neg_eagain) return .wake_would_block;
    return .{ .wake_protocol_error = res };
}

/// Pure classification of an eventfd poll-add wake CQE result: a positive
/// readiness mask rearms, and cancellation never requires a read length.
pub fn classify_wake_poll(res: i32, canceled: i32) CqeAction {
    if (res > 0) return .wake_rearm;
    if (res == canceled) return .wake_canceled;
    if (res == neg_eintr) return .wake_interrupted;
    return .{ .wake_protocol_error = res };
}

/// Dispatches wake CQE classification by the backend's probed wake mode.
pub fn classify_wake_result(mode: WakeMode, res: i32, canceled: i32) CqeAction {
    return switch (mode) {
        .read_in_ring => classify_wake_read(res, canceled),
        .poll_add_drain => classify_wake_poll(res, canceled),
    };
}

comptime {
    std.debug.assert(@sizeOf(OpId) == 8);
    std.debug.assert(@alignOf(OpId) == 4);
    std.debug.assert(@offsetOf(OpId, "index") == 0);
    std.debug.assert(@offsetOf(OpId, "generation") == 4);
    std.debug.assert(@sizeOf(OneshotFlags) == 1);
    std.debug.assert(@backingInt(OneshotFlags{}) == 0);
    std.debug.assert(@sizeOf(OneshotSlot) == 24);
    std.debug.assert(@alignOf(OneshotSlot) == 8);
    std.debug.assert(@offsetOf(OneshotSlot, "token") == 0);
    std.debug.assert(@offsetOf(OneshotSlot, "generation") == 8);
    std.debug.assert(@offsetOf(OneshotSlot, "fd") == 12);
    std.debug.assert(@offsetOf(OneshotSlot, "state") == 16);
    std.debug.assert(@offsetOf(OneshotSlot, "op_kind") == 17);
    std.debug.assert(@offsetOf(OneshotSlot, "flags") == 18);
    std.debug.assert(@offsetOf(OneshotSlot, "reserved") == 19);
    std.debug.assert(@sizeOf(MultishotSlot) == 24);
    std.debug.assert(@alignOf(MultishotSlot) == 8);
    std.debug.assert(@offsetOf(MultishotSlot, "token") == 0);
    std.debug.assert(@offsetOf(MultishotSlot, "generation") == 8);
    std.debug.assert(@offsetOf(MultishotSlot, "fd") == 12);
    std.debug.assert(@offsetOf(MultishotSlot, "group_id") == 16);
    std.debug.assert(@offsetOf(MultishotSlot, "state") == 18);
    std.debug.assert(@offsetOf(MultishotSlot, "op_kind") == 19);
    std.debug.assert(@offsetOf(MultishotSlot, "deliveries") == 20);
}
