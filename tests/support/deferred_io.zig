const std = @import("std");

/// Deterministic std.Io wrapper that defers group task starts.
///
/// Queued tasks run only from run_next, run_all, groupAwait, or groupCancel.
/// Group queueing is mutex-protected so tasks may submit concurrently.
/// Futex, time, cancel, and crash calls forward to the inner std.Io.
pub const DeferredIo = struct {
    const Self = @This();
    const TaskStart = *const fn (context: *const anyopaque) void;

    const Task = struct {
        start: TaskStart,
        group: *std.Io.Group,
        next: ?*Task = null,
        allocation: []u8,
        context_offset: usize,
        context_alignment: std.mem.Alignment,
    };

    pub const Options = struct {
        concurrent_limit: ?usize = null,
        before_concurrent_error: ?*const fn (?*anyopaque) void = null,
        before_concurrent_error_context: ?*anyopaque = null,
    };

    inner: std.Io,
    vtable: std.Io.VTable,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    concurrent_limit: ?usize = null,
    before_concurrent_error: ?*const fn (?*anyopaque) void = null,
    before_concurrent_error_context: ?*anyopaque = null,
    head: ?*Task = null,
    tail: ?*Task = null,
    len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, inner: std.Io, options: Options) Self {
        var self: Self = .{
            .inner = inner,
            .vtable = build_vtable(),
            .gpa = gpa,
            .concurrent_limit = options.concurrent_limit,
            .before_concurrent_error = options.before_concurrent_error,
            .before_concurrent_error_context = options.before_concurrent_error_context,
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

    pub fn deinit(self: *Self) void {
        while (self.pop_task()) |task| self.destroy_task(task);
    }

    pub fn pending_count(self: *Self) usize {
        self.mutex.lockUncancelable(self.inner);
        defer self.mutex.unlock(self.inner);
        return self.len;
    }

    pub fn run_next(self: *Self) bool {
        const task = self.pop_task() orelse return false;
        self.run_task(task);
        return true;
    }

    pub fn run_all(self: *Self) usize {
        const remaining = self.pending_count();
        var ran: usize = 0;
        while (ran < remaining) : (ran += 1) {
            if (!self.run_next()) break;
        }
        return ran;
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

    fn pop_task(self: *Self) ?*Task {
        self.mutex.lockUncancelable(self.inner);
        defer self.mutex.unlock(self.inner);
        return self.pop_task_locked();
    }

    fn pop_task_locked(self: *Self) ?*Task {
        const task = self.head orelse return null;
        self.head = task.next;
        if (self.head == null) self.tail = null;
        self.len -= 1;
        task.next = null;
        return task;
    }

    fn take_for_group_locked(self: *Self, group: *std.Io.Group) ?*Task {
        var prev: ?*Task = null;
        var current = self.head;
        while (current) |task| : (current = task.next) {
            if (task.group != group) {
                prev = task;
                continue;
            }
            if (prev) |p| {
                p.next = task.next;
            } else {
                self.head = task.next;
            }
            if (self.tail) |tail| {
                if (tail == task) self.tail = prev;
            }
            self.len -= 1;
            task.next = null;
            return task;
        }
        return null;
    }

    fn run_task(self: *Self, task: *Task) void {
        defer self.destroy_task(task);
        const start = task.start;
        const context: *const anyopaque = @ptrCast(task.allocation.ptr + task.context_offset);
        start(context);
    }

    fn run_group(self: *Self, group: *std.Io.Group) void {
        // Group contract drains tasks spawned while the group is running.
        while (true) {
            self.mutex.lockUncancelable(self.inner);
            const task = self.take_for_group_locked(group);
            if (task == null) {
                group.token.store(null, .release);
                group.state = 0;
                self.mutex.unlock(self.inner);
                return;
            }
            self.mutex.unlock(self.inner);
            self.run_task(task.?);
        }
    }

    fn create_task(
        self: *Self,
        group: *std.Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: TaskStart,
    ) error{OutOfMemory}!*Task {
        const alignment = context_alignment.max(std.mem.Alignment.of(Task));
        const context_offset = context_alignment.forward(@sizeOf(Task));
        const total = context_offset + context.len;
        const raw = self.gpa.rawAlloc(total, alignment, @returnAddress()) orelse return error.OutOfMemory;
        const allocation = raw[0..total];
        const task: *Task = @ptrCast(@alignCast(raw));
        task.* = .{
            .start = start,
            .group = group,
            .allocation = allocation,
            .context_offset = context_offset,
            .context_alignment = context_alignment,
        };
        if (context.len > 0) @memcpy(allocation[context_offset..][0..context.len], context);
        return task;
    }

    fn destroy_task(self: *Self, task: *Task) void {
        const allocation = task.allocation;
        const alignment = task.context_alignment.max(std.mem.Alignment.of(Task));
        self.gpa.rawFree(allocation, alignment, @returnAddress());
    }

    fn enqueue_locked(self: *Self, task: *Task) void {
        std.debug.assert(task.next == null);
        if (self.tail) |tail| {
            tail.next = task;
        } else {
            self.head = task;
        }
        self.tail = task;
        self.len += 1;
        task.group.token.store(@ptrFromInt(1), .release);
    }

    fn notify_concurrent_error(self: *Self) void {
        if (self.before_concurrent_error) |hook| hook(self.before_concurrent_error_context);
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
        self.mutex.lockUncancelable(self.inner);
        const task = self.create_task(group, context, context_alignment, start) catch {
            self.mutex.unlock(self.inner);
            start(@ptrCast(context.ptr));
            return;
        };
        self.enqueue_locked(task);
        self.mutex.unlock(self.inner);
    }

    fn group_concurrent(
        userdata: ?*anyopaque,
        group: *std.Io.Group,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: TaskStart,
    ) std.Io.ConcurrentError!void {
        const self = self_from(userdata);
        self.mutex.lockUncancelable(self.inner);
        if (self.concurrent_limit) |limit| {
            if (self.len >= limit) {
                self.mutex.unlock(self.inner);
                self.notify_concurrent_error();
                return error.ConcurrencyUnavailable;
            }
        }
        const task = self.create_task(group, context, context_alignment, start) catch {
            self.mutex.unlock(self.inner);
            self.notify_concurrent_error();
            return error.ConcurrencyUnavailable;
        };
        self.enqueue_locked(task);
        self.mutex.unlock(self.inner);
    }

    fn group_await(
        userdata: ?*anyopaque,
        group: *std.Io.Group,
        initial_token: *anyopaque,
    ) std.Io.Cancelable!void {
        _ = initial_token;
        self_from(userdata).run_group(group);
    }

    fn group_cancel(userdata: ?*anyopaque, group: *std.Io.Group, initial_token: *anyopaque) void {
        _ = initial_token;
        self_from(userdata).run_group(group);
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
    @panic("DeferredIo: unsupported std.Io.VTable call: " ++ name);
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
        else => @compileError("DeferredIo: unsupported std.Io.VTable arity"),
    };
}
