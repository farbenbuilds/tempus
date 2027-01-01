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

pub const token_flag: u64 = contract.TokenNamespace.observer_flag;

pub const token_generation_max: u32 = contract.TokenNamespace.generation_max;

pub const TokenInfo = struct {
    index: u32,
    generation: u32,
};

pub fn encode_token(index: u32, generation: u32) u64 {
    return contract.TokenNamespace.encode(token_flag, index, generation);
}

pub fn decode_token(raw: u64) ?TokenInfo {
    const decoded = contract.TokenNamespace.decode(token_flag, raw) orelse return null;
    return .{ .index = decoded.index, .generation = decoded.generation };
}

pub fn next_token_generation(current: u32) u32 {
    const masked = current & token_generation_max;
    const next = (masked +% 1) & token_generation_max;
    return if (next == 0) 1 else next;
}

/// Readiness handle kinds share the poll registry and event driver.
pub fn is_poll_kind(kind: handle.HandleKind) bool {
    return kind == .poll or kind == .fs_poll;
}

fn Watcher(comptime kind: handle.HandleKind) type {
    return struct {
        const Self = @This();

        pub const Callback = *const fn (*Self) void;

        handle: handle.Handle = .{},
        callback: ?Callback = null,
        userdata: ?*anyopaque = null,

        /// Initializes a caller-owned observer handle; keep it stable until its
        /// once-only close callback returns. Observer callbacks run on the loop
        /// thread and may repeat while started.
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

        /// Initializes an adopted observer handle whose release hook runs before
        /// its once-only close callback.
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

/// Caller-owned idle observer handle; callbacks run on the loop thread.
pub const Idle = Watcher(.idle);
/// Caller-owned prepare observer handle; callbacks run on the loop thread.
pub const Prepare = Watcher(.prepare);
/// Caller-owned check observer handle; callbacks run on the loop thread.
pub const Check = Watcher(.check);

/// Per-delivery readiness snapshot exposed on the poll handle.
pub const PollEvent = struct {
    interest: contract.Interest = .{},
    flags: contract.ReadyFlags = .{},
    result: errors.Result = .{ .progress = .{ .amount = 0 } },
};

/// One caller-owned readiness handle specialized over a poll handle kind.
pub fn PollHandle(comptime kind: handle.HandleKind) type {
    comptime {
        if (kind != .poll and kind != .fs_poll) {
            @compileError("PollHandle kind must be poll or fs_poll");
        }
    }
    return struct {
        const Self = @This();

        pub const Callback = *const fn (*Self) void;

        handle: handle.Handle align(16) = .{},
        callback: ?Callback = null,
        userdata: ?*anyopaque = null,
        interest: contract.Interest = .{},
        last_event: PollEvent = .{},

        /// Initializes a caller-owned readiness handle; keep it stable until
        /// close and start/stop only on the loop thread. Callbacks may repeat.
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

        /// Initializes an adopted readiness handle whose release hook runs
        /// before its once-only close callback.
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

/// Caller-owned descriptor poll handle with per-delivery readiness snapshots.
pub const Poll = PollHandle(.poll);

pub const PollCallback = Poll.Callback;

/// Caller-owned filesystem descriptor readiness handle.
pub const FsPoll = PollHandle(.fs_poll);

pub const FsPollCallback = FsPoll.Callback;

pub const FsPollEvent = PollEvent;

/// Per-poll lifecycle state in the loop-owned registration table.
pub const PollState = enum(u8) {
    inactive = 0,
    armed = 1,
    delivered = 2,
    cancelling = 3,
};

/// Loop-owned poll registration table specialized over a backend descriptor type.
/// All slots are loop-thread-only and indexed by handle slot so stale tokens fail.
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
        live_slots: u32 = 0,

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (capacity_max == 0) return error.InvalidArgument;
            const slots = try gpa.alloc(Slot, @intCast(capacity_max));
            for (slots) |*slot| slot.* = .{};
            self.* = .{ .slots = slots, .live_slots = 0 };
        }

        /// Frees registration storage; requires no bound handles or close ops.
        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            std.debug.assert(self.live_slots == 0);
            for (self.slots) |slot| {
                std.debug.assert(slot.handle == null);
                std.debug.assert(!slot.close_op_held);
            }
            if (self.slots.len > 0) gpa.free(self.slots);
            self.* = .{};
        }

        pub fn descriptor_in_use(self: *const Self, fd: Fd, ignore: ?*const handle.Handle) bool {
            if (self.live_slots == 0) return false;
            for (self.slots) |slot| {
                const owner = slot.handle orelse continue;
                if (ignore) |ignored| {
                    if (owner == ignored) continue;
                }
                const existing = slot.fd orelse continue;
                if (std.meta.eql(existing, fd)) return true;
            }
            return false;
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
            if (self.descriptor_in_use(fd, h)) return error.AlreadyExists;
            slot.* = .{
                .handle = h,
                .fd = fd,
                .generation = next_token_generation(slot.generation),
                .registration = .invalid,
                .interest = interest,
                .state = .inactive,
            };
            std.debug.assert(self.live_slots < self.slots.len);
            self.live_slots += 1;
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

        /// Resolves an armed readiness token by generation without stale delivery.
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
            if (token == 0 or self.live_slots == 0) return null;
            for (self.slots) |*slot| {
                if (!slot.pending_cancel) continue;
                if (slot.cancel_token == token) return slot;
            }
            return null;
        }

        /// Clears a slot and advances its generation so stale events fail.
        pub fn invalidate(self: *Self, slot: *Slot) void {
            std.debug.assert(!slot.close_op_held);
            if (slot.handle != null) {
                std.debug.assert(self.live_slots > 0);
                self.live_slots -= 1;
            }
            const generation = next_token_generation(slot.generation);
            slot.* = .{ .generation = generation };
        }

        pub fn discard(self: *Self, slot: *Slot) void {
            self.invalidate(slot);
        }

        pub fn pending_cancel_count(self: *const Self) u32 {
            if (self.live_slots == 0) return 0;
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.pending_cancel) count += 1;
            }
            return count;
        }

        pub fn close_pending_count(self: *const Self) u32 {
            if (self.live_slots == 0) return 0;
            var count: u32 = 0;
            for (self.slots) |slot| {
                if (slot.close_op_held) count += 1;
            }
            return count;
        }

        pub fn needs_cancel_retry(self: *const Self) bool {
            if (self.live_slots == 0) return false;
            for (self.slots) |slot| {
                if (slot.pending_cancel and slot.cancel_retry) return true;
            }
            return false;
        }

        pub fn needs_rearm(self: *const Self) bool {
            if (self.live_slots == 0) return false;
            for (self.slots) |slot| {
                if (slot.handle != null and slot.state == .delivered) return true;
            }
            return false;
        }

        pub fn active_count(self: *const Self) u32 {
            return self.live_slots;
        }
    };
}

comptime {
    std.debug.assert(token_flag == 0x8000_0000_0000_0000);
    std.debug.assert(@offsetOf(Idle, "handle") == 0);
    std.debug.assert(@offsetOf(Prepare, "handle") == 0);
    std.debug.assert(@offsetOf(Check, "handle") == 0);
    std.debug.assert(@offsetOf(Poll, "handle") == 0);
    std.debug.assert(@offsetOf(FsPoll, "handle") == 0);
}
