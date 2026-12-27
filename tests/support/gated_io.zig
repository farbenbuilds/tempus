const std = @import("std");
const support = @import("../support.zig");

/// Deterministic pre-activation gate over a real std.Io executor.
///
/// Concurrent group tasks pause on `release` before the wrapped start runs,
/// so tests can cancel queued work before activation. Group async, await, and
/// futex, time, cancel, and crash calls forward to the inner std.Io. Group
/// cancel opens `release` before forwarding so shutdown cannot deadlock on a
/// gated worker.
pub const GatedIo = struct {
    const Self = @This();
    const TaskStart = *const fn (context: *const anyopaque) void;
    const gate_timeout_ns: u64 = 5 * std.time.ns_per_s;

    const TaskEnvelope = struct {
        owner: *Self,
        start: TaskStart,
        context: []const u8,
        allocation: []u8,
        alignment: std.mem.Alignment,
    };

    inner: std.Io,
    vtable: std.Io.VTable,
    gpa: std.mem.Allocator,
    entered: *support.FutexGate,
    release: *support.FutexGate,

    pub fn init(
        gpa: std.mem.Allocator,
        inner: std.Io,
        entered: *support.FutexGate,
        release: *support.FutexGate,
    ) Self {
        var self: Self = .{
            .inner = inner,
            .vtable = build_vtable(),
            .gpa = gpa,
            .entered = entered,
            .release = release,
        };
        self.vtable.groupAsync = group_async;
        self.vtable.groupConcurrent = group_concurrent;
        self.vtable.groupAwait = group_await;
        self.vtable.groupCancel = group_cancel;
        self.vtable.futexWait = futex_wait;
        self.vtable.futexWaitUncancelable = futex_wait_uncancelable;
        self.vtable.futexWake = futex_wake;
        self.vtable.now = now;
        self.vtable.checkCancel = check_cancel;
        self.vtable.crashHandler = crash_handler;
        self.vtable.swapCancelProtection = swap_cancel_protection;
        self.vtable.recancel = recancel;
        self.vtable.sleep = sleep;
        return self;
    }

    pub fn io(self: *Self) std.Io {
        return .{ .userdata = self, .vtable = &self.vtable };
    }

    /// Builds a fail-fast vtable so un-overridden calls never alias inner data.
    fn build_vtable() std.Io.VTable {
        const VTable = std.Io.VTable;
        var vtable: VTable = undefined;
        inline for (@typeInfo(VTable).@"struct".field_names) |name| {
            @field(&vtable, name) = unsupported_stub(@FieldType(VTable, name), name);
        }
        return vtable;
    }

    fn create_envelope(
        self: *Self,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: TaskStart,
    ) error{OutOfMemory}!*TaskEnvelope {
        const alignment = context_alignment.max(std.mem.Alignment.of(TaskEnvelope));
        const context_offset = context_alignment.forward(@sizeOf(TaskEnvelope));
        const total = context_offset + context.len;
        const raw = self.gpa.rawAlloc(total, alignment, @returnAddress()) orelse return error.OutOfMemory;
        const allocation = raw[0..total];
        const envelope: *TaskEnvelope = @ptrCast(@alignCast(raw));
        const context_slice = allocation[context_offset..][0..context.len];
        if (context.len > 0) @memcpy(context_slice, context);
        envelope.* = .{
            .owner = self,
            .start = start,
            .context = context_slice,
            .allocation = allocation,
            .alignment = alignment,
        };
        return envelope;
    }

    fn destroy_envelope(self: *Self, envelope: *TaskEnvelope) void {
        self.gpa.rawFree(envelope.allocation, envelope.alignment, @returnAddress());
    }

    fn wait_for_release(self: *Self) void {
        const opened = self.release.wait(self.inner, gate_timeout_ns);
        if (!opened and !self.release.is_open()) {
            std.debug.assert(false);
            return;
        }
    }

    fn gated_start(context: *const anyopaque) void {
        const envelope = @as(*const *TaskEnvelope, @ptrCast(@alignCast(context))).*;
        const owner = envelope.owner;
        owner.entered.open(owner.inner);
        owner.wait_for_release();
        const start = envelope.start;
        const start_context: *const anyopaque = @ptrCast(envelope.context.ptr);
        // Free the wrapped context before the task start wrapper returns.
        defer owner.destroy_envelope(envelope);
        start(start_context);
    }

    fn self_from(userdata: ?*anyopaque) *Self {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn group_async(
        userdata: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: TaskStart,
    ) void {
        const self = self_from(userdata);
        self.inner.vtable.groupAsync(self.inner.userdata, group, context, context_alignment, start);
    }

    fn group_concurrent(
        userdata: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: TaskStart,
    ) std.Io.ConcurrentError!void {
        const self = self_from(userdata);
        const envelope = self.create_envelope(context, context_alignment, start) catch {
            return error.ConcurrencyUnavailable;
        };
        errdefer self.destroy_envelope(envelope);
        var pointer: *TaskEnvelope = envelope;
        try self.inner.vtable.groupConcurrent(
            self.inner.userdata,
            group,
            @ptrCast(&pointer),
            .of(*TaskEnvelope),
            gated_start,
        );
    }

    fn group_await(
        userdata: ?*anyopaque,
        group: *std.Io.Group,
        initial_token: *anyopaque,
    ) std.Io.Cancelable!void {
        const self = self_from(userdata);
        return self.inner.vtable.groupAwait(self.inner.userdata, group, initial_token);
    }

    fn group_cancel(userdata: ?*anyopaque, group: *std.Io.Group, initial_token: *anyopaque) void {
        const self = self_from(userdata);
        // Open first so a gated worker waiting for release can finish before
        // the inner executor waits for group tasks to settle.
        if (!self.release.is_open()) self.release.open(self.inner);
        self.inner.vtable.groupCancel(self.inner.userdata, group, initial_token);
    }

    fn futex_wait(
        userdata: ?*anyopaque,
        ptr: *const u32,
        expected: u32,
        timeout: std.Io.Timeout,
    ) std.Io.Cancelable!void {
        const self = self_from(userdata);
        return self.inner.vtable.futexWait(self.inner.userdata, ptr, expected, timeout);
    }

    fn futex_wait_uncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
        const self = self_from(userdata);
        self.inner.vtable.futexWaitUncancelable(self.inner.userdata, ptr, expected);
    }

    fn futex_wake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
        const self = self_from(userdata);
        self.inner.vtable.futexWake(self.inner.userdata, ptr, max_waiters);
    }

    fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
        const self = self_from(userdata);
        return self.inner.vtable.now(self.inner.userdata, clock);
    }

    fn check_cancel(userdata: ?*anyopaque) std.Io.Cancelable!void {
        const self = self_from(userdata);
        return self.inner.vtable.checkCancel(self.inner.userdata);
    }

    fn crash_handler(userdata: ?*anyopaque) void {
        const self = self_from(userdata);
        self.inner.vtable.crashHandler(self.inner.userdata);
    }

    fn swap_cancel_protection(
        userdata: ?*anyopaque,
        new: std.Io.CancelProtection,
    ) std.Io.CancelProtection {
        const self = self_from(userdata);
        return self.inner.vtable.swapCancelProtection(self.inner.userdata, new);
    }

    fn recancel(userdata: ?*anyopaque) void {
        const self = self_from(userdata);
        self.inner.vtable.recancel(self.inner.userdata);
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const self = self_from(userdata);
        return self.inner.vtable.sleep(self.inner.userdata, timeout);
    }
};

fn unsupported(comptime name: []const u8) noreturn {
    @panic("GatedIo: unsupported std.Io.VTable call: " ++ name);
}

fn unsupported_stub(comptime Field: type, comptime name: []const u8) Field {
    const fn_info = @typeInfo(@typeInfo(Field).pointer.child).@"fn";
    const params = fn_info.param_types;
    const Result = fn_info.return_type.?;
    return switch (params.len) {
        1 => &struct {
            fn call(_: params[0].?) Result {
                return unsupported(name);
            }
        }.call,
        2 => &struct {
            fn call(_: params[0].?, _: params[1].?) Result {
                return unsupported(name);
            }
        }.call,
        3 => &struct {
            fn call(_: params[0].?, _: params[1].?, _: params[2].?) Result {
                return unsupported(name);
            }
        }.call,
        4 => &struct {
            fn call(_: params[0].?, _: params[1].?, _: params[2].?, _: params[3].?) Result {
                return unsupported(name);
            }
        }.call,
        5 => &struct {
            fn call(_: params[0].?, _: params[1].?, _: params[2].?, _: params[3].?, _: params[4].?) Result {
                return unsupported(name);
            }
        }.call,
        6 => &struct {
            fn call(
                _: params[0].?,
                _: params[1].?,
                _: params[2].?,
                _: params[3].?,
                _: params[4].?,
                _: params[5].?,
            ) Result {
                return unsupported(name);
            }
        }.call,
        7 => &struct {
            fn call(
                _: params[0].?,
                _: params[1].?,
                _: params[2].?,
                _: params[3].?,
                _: params[4].?,
                _: params[5].?,
                _: params[6].?,
            ) Result {
                return unsupported(name);
            }
        }.call,
        8 => &struct {
            fn call(
                _: params[0].?,
                _: params[1].?,
                _: params[2].?,
                _: params[3].?,
                _: params[4].?,
                _: params[5].?,
                _: params[6].?,
                _: params[7].?,
            ) Result {
                return unsupported(name);
            }
        }.call,
        9 => &struct {
            fn call(
                _: params[0].?,
                _: params[1].?,
                _: params[2].?,
                _: params[3].?,
                _: params[4].?,
                _: params[5].?,
                _: params[6].?,
                _: params[7].?,
                _: params[8].?,
            ) Result {
                return unsupported(name);
            }
        }.call,
        else => @compileError("GatedIo: unsupported std.Io.VTable arity"),
    };
}
