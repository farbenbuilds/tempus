//! Loop observer handles: idle, prepare, check, and poll readiness.
//!
//! Handles are caller-owned and embed the base handle first so the loop can
//! recover the concrete watcher from a snapshot of registered handles. Poll
//! registrations live in a generation-tagged loop-owned table so stale events
//! and torn-down descriptors never reach a callback.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const contract = @import("../platform/contract.zig");

pub const token_flag: u64 = 1 << 63;

pub const token_generation_max: u32 = 0x7fff_ffff;

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn encode_token(index: u32, generation: u32) u64 {
    std.debug.assert(generation != 0);
    std.debug.assert(generation <= token_generation_max);
    return token_flag | (@as(u64, generation) << 32) | @as(u64, index);
}

pub fn decode_token(raw: u64) ?TokenInfo {
    if ((raw & token_flag) == 0) return null;
    const generation: u32 = @truncate((raw >> 32) & token_generation_max);
    if (generation == 0) return null;
    return .{ .index = @truncate(raw), .generation = generation };
}

pub fn next_token_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}

fn Watcher(comptime kind: handle.HandleKind) type {
    return struct {
        const Self = @This();

        pub const Callback = *const fn (*Self) void;

        handle: handle.Handle = .{},
        callback: ?Callback = null,
        userdata: ?*anyopaque = null,

        pub fn init_in_place(
            self: *Self,
            callback: Callback,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) void {
            self.* = .{};
            self.handle.init_in_place(kind, close_callback, userdata);
            self.callback = callback;
            self.userdata = userdata;
        }

        pub fn init_in_place_with_release(
            self: *Self,
            callback: Callback,
            close_callback: handle.CloseCallback,
            release_callback: handle.ReleaseCallback,
            userdata: ?*anyopaque,
        ) void {
            self.* = .{};
            self.handle.init_in_place_with_release(kind, close_callback, release_callback, userdata);
            self.callback = callback;
            self.userdata = userdata;
        }
    };
}

pub const Idle = Watcher(.idle);
pub const Prepare = Watcher(.prepare);
pub const Check = Watcher(.check);

pub const PollCallback = *const fn (*Poll) void;

/// Per-delivery readiness snapshot exposed on the poll handle.
pub const PollEvent = struct {
    interest: contract.Interest = .{},
    flags: contract.ReadyFlags = .{},
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
};

pub const Poll = struct {
    handle: handle.Handle = .{},
    callback: ?PollCallback = null,
    userdata: ?*anyopaque = null,
    interest: contract.Interest = .{},
    last_event: PollEvent = .{},

    pub fn init_in_place(
        self: *Poll,
        callback: PollCallback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place(.poll, close_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn init_in_place_with_release(
        self: *Poll,
        callback: PollCallback,
        close_callback: handle.CloseCallback,
        release_callback: handle.ReleaseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place_with_release(.poll, close_callback, release_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
    }
};

/// Per-poll lifecycle state in the loop-owned registration table.
pub const PollState = enum(u8) {
    inactive = 0,
    armed = 1,
    delivered = 2,
    cancelling = 3,
};

/// Loop-owned poll registration table specialized over a backend descriptor type.
pub fn PollRegistry(comptime Fd: type) type {
    return struct {
        const Self = @This();

        pub const Slot = struct {
            handle: ?*handle.Handle = null,
            fd: ?Fd = null,
            generation: u32 = 0,
            token: u64 = 0,
            registration: contract.RegistrationId = .invalid,
            interest: contract.Interest = .{},
            state: PollState = .inactive,
            cancel_token: u64 = 0,
            pending_cancel: bool = false,
            cancel_retry: bool = false,
            close_op_held: bool = false,
            last_iteration: u64 = 0,
            rearm_attempts: u32 = 0,
        };

        slots: []Slot = &.{},

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (capacity_max == 0) return error.InvalidArgument;
            const slots = try gpa.alloc(Slot, @intCast(capacity_max));
            for (slots) |*slot| slot.* = .{};
            self.* = .{ .slots = slots };
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            for (self.slots) |slot| {
                std.debug.assert(slot.handle == null);
                std.debug.assert(!slot.close_op_held);
            }
            if (self.slots.len > 0) gpa.free(self.slots);
            self.* = .{};
        }

        pub fn acquire(
            self: *Self,
            h: *handle.Handle,
            fd: Fd,
            interest: contract.Interest,
        ) errors.Error!*Slot {
            if (!h.slot.is_valid()) return error.InvalidArgument;
            const index: usize = @intCast(h.slot.index);
            if (index >= self.slots.len) return error.InvalidArgument;
            const slot = &self.slots[index];
            if (slot.handle != null or slot.close_op_held) return error.Busy;
            slot.* = .{
                .handle = h,
                .fd = fd,
                .generation = next_token_generation(slot.generation),
                .registration = .invalid,
                .interest = interest,
                .state = .inactive,
            };
            slot.token = encode_token(@intCast(index), slot.generation);
            std.debug.assert(slot.token & token_flag != 0);
            return slot;
        }

        pub fn find_handle(self: *Self, h: *const handle.Handle) ?*Slot {
            if (!h.slot.is_valid()) return null;
            const index: usize = @intCast(h.slot.index);
            if (index >= self.slots.len) return null;
            const slot = &self.slots[index];
            if (slot.handle != h) return null;
            return slot;
        }

        pub fn resolve_token(self: *Self, token: u64) ?*Slot {
            const info = decode_token(token) orelse return null;
            const index: usize = @intCast(info.index);
            if (index >= self.slots.len) return null;
            const slot = &self.slots[index];
            if (slot.handle == null) return null;
            if (slot.state != .armed) return null;
            if (slot.token != token) return null;
            if (slot.generation != info.generation) return null;
            return slot;
        }

        pub fn resolve_cancel_token(self: *Self, token: u64) ?*Slot {
            if (token == 0) return null;
            for (self.slots) |*slot| {
                if (!slot.pending_cancel) continue;
                if (slot.cancel_token == token) return slot;
            }
            return null;
        }

        pub fn invalidate(self: *Self, slot: *Slot) void {
            _ = self;
            std.debug.assert(!slot.close_op_held);
            const generation = next_token_generation(slot.generation);
            slot.* = .{ .generation = generation };
        }

        pub fn discard(self: *Self, slot: *Slot) void {
            self.invalidate(slot);
        }

        pub fn pending_cancel_count(self: *const Self) u32 {
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.pending_cancel) count += 1;
            }
            return count;
        }

        pub fn close_pending_count(self: *const Self) u32 {
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.close_op_held) count += 1;
            }
            return count;
        }

        pub fn needs_cancel_retry(self: *const Self) bool {
            for (self.slots) |slot| {
                if (slot.pending_cancel and slot.cancel_retry) return true;
            }
            return false;
        }

        pub fn needs_rearm(self: *const Self) bool {
            for (self.slots) |slot| {
                if (slot.handle != null and slot.state == .delivered) return true;
            }
            return false;
        }

        pub fn active_count(self: *const Self) u32 {
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.handle != null) count += 1;
            }
            return count;
        }
    };
}

comptime {
    std.debug.assert(token_flag == 0x8000_0000_0000_0000);
    std.debug.assert(@offsetOf(Idle, "handle") == 0);
    std.debug.assert(@offsetOf(Prepare, "handle") == 0);
    std.debug.assert(@offsetOf(Check, "handle") == 0);
    std.debug.assert(@offsetOf(Poll, "handle") == 0);
}
