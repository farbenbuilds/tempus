//! Pure io_uring state types shared by the state machine and platform backends.

const std = @import("std");
const errors = @import("../error.zig");
const contract = @import("contract.zig");

const Err = errors.Error;
const Event = contract.ReadyEvent;

/// Platform-neutral io_uring CQE flag bits, matched against kernel values on Linux.
pub const cqe_flag_buffer: u32 = 1 << 0;
pub const cqe_flag_more: u32 = 1 << 1;
pub const cqe_buffer_shift: u5 = 16;

pub const cancel_namespace_limit: u32 = 1 << 24;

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
};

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

pub const OneshotState = enum(u8) { unused = 0, staged = 1, submitted = 2, cancel_requested = 3 };
pub const OneshotFlags = packed struct(u8) {
    buffer_pinned: bool = false,
    cancel_cqe_seen: bool = false,
    reserved: u6 = 0,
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
};

pub const MultishotState = enum(u8) { unused = 0, active = 1, cancel_requested = 2 };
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
};

pub const ProvidedBufferOwner = enum(u8) { free = 0, kernel = 1, consumer = 2 };

pub const BudgetConfig = struct {
    sq_entries: u32 = 64,
    cq_entries: u32 = 128,
    cq_cancel_reserve: u32 = 16,
    max_oneshot: u32 = 64,
    max_multishot: u32 = 16,
    max_provided_buffers: u16 = 32,
    pub fn validate(self: BudgetConfig) Err!void {
        const user_slots: u64 = @as(u64, self.max_oneshot) + @as(u64, self.max_multishot);
        const valid = self.sq_entries > 0 and self.cq_cancel_reserve > 0 and
            self.cq_entries > self.cq_cancel_reserve and self.max_oneshot > 0 and
            self.max_multishot > 0 and user_slots <= @as(u64, cancel_namespace_limit) and
            self.max_provided_buffers > 0;
        if (!valid) return error.InvalidArgument;
    }
};

pub const StageResult = struct { id: OpId, user_data: u64 };
pub const CancelRequest = struct { target_user_data: u64, cancel_user_data: u64 };
pub const MultishotEvent = struct { event: Event, terminal: bool, buffer_id: ?u16 };
pub const Multishot = MultishotEvent;
pub const CqeAction = union(enum) {
    ignore,
    wake_rearm,
    cancel_reaped,
    oneshot_complete: Event,
    multishot_event: Multishot,
};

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
