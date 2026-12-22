//! Generation-tagged loop operation table and comptime backend op driver.
//!
//! Backends opt into loop-managed operations by declaring all optional op
//! hooks. Backends without them compile with fallback types and never allocate
//! an op table.

const std = @import("std");
const errors = @import("../error.zig");
const handle = @import("../handle.zig");
const request = @import("../request.zig");

pub const OpState = enum(u8) {
    unused = 0,
    reserved = 1,
    active = 2,
    cancel_pending = 3,
    cancel_requested = 4,
};

pub const Token = struct {
    pub fn encode(index: u32, generation: u32) u64 {
        return (@as(u64, generation) << 32) | @as(u64, index);
    }

    pub const Decoded = struct {
        index: u32,
        generation: u32,
    };

    pub fn decode(raw: u64) Decoded {
        return .{
            .index = @truncate(raw),
            .generation = @truncate(raw >> 32),
        };
    }
};

pub const Slot = struct {
    request: ?*request.Request = null,
    handle: ?*handle.Handle = null,
    generation: u32 = 0,
    state: OpState = .unused,
};

pub const Reservation = struct {
    index: u32,
    token: u64,
};

pub const Table = struct {
    slots: []Slot = &.{},

    pub fn init_in_place(self: *Table, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
        if (capacity_max == 0) return error.InvalidArgument;
        const slots = try gpa.alloc(Slot, @intCast(capacity_max));
        for (slots) |*slot| slot.* = .{};
        self.* = .{ .slots = slots };
    }

    pub fn deinit(self: *Table, gpa: std.mem.Allocator) void {
        if (self.slots.len > 0) gpa.free(self.slots);
        self.* = .{};
    }

    pub fn active_count(self: *const Table) u32 {
        var count: u32 = 0;
        for (self.slots) |slot| {
            if (slot.state != .unused) count += 1;
        }
        return count;
    }

    pub fn reserve(self: *Table) errors.Error!Reservation {
        for (self.slots, 0..) |*slot, raw_index| {
            if (slot.state != .unused) continue;
            const generation = next_generation(slot.generation);
            slot.* = .{ .generation = generation, .state = .reserved };
            const index: u32 = @intCast(raw_index);
            return .{ .index = index, .token = Token.encode(index, generation) };
        }
        return error.QueueFull;
    }

    pub fn commit(self: *Table, r: Reservation, req: *request.Request, h: *handle.Handle) void {
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        std.debug.assert(slot.generation == Token.decode(r.token).generation);
        slot.request = req;
        slot.handle = h;
        slot.state = .active;
    }

    pub fn abort(self: *Table, r: Reservation) void {
        const slot = &self.slots[r.index];
        std.debug.assert(slot.state == .reserved);
        slot.* = .{ .generation = slot.generation, .state = .unused };
    }

    pub fn resolve(self: *Table, token: u64) ?*Slot {
        const decoded = Token.decode(token);
        if (decoded.index >= self.slots.len) return null;
        const slot = &self.slots[decoded.index];
        if (slot.state == .unused or slot.state == .reserved) return null;
        if (slot.generation != decoded.generation) return null;
        return slot;
    }

    pub fn clear(self: *Table, index: u32) void {
        const slot = &self.slots[index];
        std.debug.assert(slot.state != .unused and slot.state != .reserved);
        slot.* = .{ .generation = next_generation(slot.generation), .state = .unused };
    }
};

fn next_generation(current: u32) u32 {
    const next = current +% 1;
    return if (next == 0) 1 else next;
}

fn has_all_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") and @hasDecl(Backend, "Interest") and
        @hasDecl(Backend, "watch_fd") and @hasDecl(Backend, "submit_read") and
        @hasDecl(Backend, "cancel_token") and @hasDecl(Backend, "finish_token") and
        @hasDecl(Backend, "event_result") and @hasDecl(Backend, "poll_event_limit");
}

fn has_any_ops(comptime Backend: type) bool {
    return @hasDecl(Backend, "Fd") or @hasDecl(Backend, "Interest") or
        @hasDecl(Backend, "watch_fd") or @hasDecl(Backend, "submit_read") or
        @hasDecl(Backend, "cancel_token") or @hasDecl(Backend, "finish_token") or
        @hasDecl(Backend, "event_result");
}

pub fn Driver(comptime Backend: type) type {
    return struct {
        const Self = @This();
        const has_ops = has_all_ops(Backend);

        comptime {
            if (has_any_ops(Backend) and !has_ops) {
                @compileError("loop Backend must declare all optional op hooks");
            }
        }

        pub const Fd = if (@hasDecl(Backend, "Fd")) Backend.Fd else u8;
        pub const Interest = if (@hasDecl(Backend, "Interest")) Backend.Interest else u8;

        table: Table = .{},

        pub fn init_in_place(self: *Self, gpa: std.mem.Allocator, capacity_max: u32) errors.Error!void {
            if (comptime has_ops) return self.table.init_in_place(gpa, capacity_max);
        }

        pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
            if (comptime has_ops) {
                self.table.deinit(gpa);
                return;
            }
            self.table = .{};
        }

        pub fn active_count(self: *const Self) u32 {
            if (comptime has_ops) return self.table.active_count();
            return 0;
        }

        fn validate_request_op(
            self: *const Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
        ) errors.Error!*handle.Handle {
            for (self.table.slots) |slot| {
                if (slot.state != .unused and slot.request == req) return error.Busy;
            }

            const h = req.handle orelse return error.InvalidArgument;
            const hot = try loop.validated_hot(h);
            switch (hot.get_state()) {
                .closing, .closed => return error.Closing,
                .active => {},
                .idle, .unused => return error.InvalidArgument,
            }
            if (req.load_control_atomic().state != .active) return error.InvalidArgument;
            return h;
        }

        pub fn watch_fd(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
            fd: Fd,
            interest: Interest,
        ) errors.Error!void {
            if (comptime has_ops) {
                const h = try self.validate_request_op(Loop, loop, req);
                const reservation = try self.table.reserve();
                Backend.watch_fd(&loop.backend, fd, interest, reservation.token) catch |err| {
                    self.table.abort(reservation);
                    return err;
                };
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn submit_read(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            req: *request.Request,
            fd: Fd,
            buf: []u8,
            offset: u64,
        ) errors.Error!void {
            if (comptime has_ops) {
                const h = try self.validate_request_op(Loop, loop, req);
                const reservation = try self.table.reserve();
                Backend.submit_read(&loop.backend, fd, buf, offset, reservation.token) catch |err| {
                    self.table.abort(reservation);
                    return err;
                };
                self.table.commit(reservation, req, h);
                return;
            }
            return error.NotSupported;
        }

        pub fn has_pending_cancels(self: *const Self) bool {
            if (comptime has_ops) {
                for (self.table.slots) |slot| {
                    if (slot.state == .cancel_pending) return true;
                }
            }
            return false;
        }

        /// Best-effort close cancellation: failed attempts stay pending for retry_cancels.
        pub fn cancel_for_handle(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            h: *handle.Handle,
        ) void {
            if (comptime has_ops) {
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .active or slot.handle != h) continue;
                    slot.state = .cancel_pending;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch continue;
                    slot.state = .cancel_requested;
                }
            }
        }

        pub fn retry_cancels(self: *Self, comptime Loop: type, loop: *Loop) errors.Error!void {
            if (comptime has_ops) {
                for (self.table.slots, 0..) |*slot, raw_index| {
                    if (slot.state != .cancel_pending) continue;
                    const token = Token.encode(@intCast(raw_index), slot.generation);
                    Backend.cancel_token(&loop.backend, token) catch |err| switch (err) {
                        error.QueueFull => continue,
                        else => return err,
                    };
                    slot.state = .cancel_requested;
                }
                return;
            }
        }

        pub fn process_ready(
            self: *Self,
            comptime Loop: type,
            loop: *Loop,
            io: std.Io,
            events: []const Backend.Event,
        ) errors.Error!void {
            if (comptime has_ops) {
                for (events) |event| {
                    const decoded = Token.decode(event.token);
                    const slot = self.table.resolve(event.token) orelse continue;
                    if (slot.state != .active and slot.state != .cancel_pending and
                        slot.state != .cancel_requested) continue;
                    const req = slot.request orelse continue;
                    const index = decoded.index;
                    const ctrl = req.load_control_atomic();
                    const hot: request.HotRecord = .{
                        .control = @backingInt(ctrl),
                        .generation = req.hot.generation,
                        .sequence = req.hot.sequence,
                    };

                    const tr = try request.transition_post_completion(hot);
                    if (!loop.completions.has_capacity(io)) return error.QueueFull;
                    const result: errors.Result = if (event.get_flags().canceled)
                        .{ .failure = .{ .kind = error.Canceled } }
                    else
                        Backend.event_result(&loop.backend, event);
                    try Backend.finish_token(&loop.backend, event.token);
                    self.table.clear(index);
                    req.result = result;
                    req.hot.generation = tr.hot.generation;
                    req.hot.sequence = tr.hot.sequence;
                    req.store_control_atomic(tr.hot.get_control());
                    loop.completions.push_assuming_capacity(io, req);
                }
                return;
            }
        }
    };
}
