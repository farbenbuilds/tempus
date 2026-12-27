const std = @import("std");
const tempus = @import("tempus");

/// Deterministic full-ops backend with explicit write submission plumbing.
///
/// Tests inject terminal CQEs so submission, cancellation, rollback, and close
/// drain ordering can be observed without a kernel ring.
pub const WriteOpsBackend = struct {
    pub const Event = tempus.ReadyEvent;
    pub const Fd = u32;
    pub const Interest = tempus.Interest;
    pub const capacity = 16;

    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    polls: usize = 0,
    last_timeout_ns: ?u64 = null,
    watch_calls: u32 = 0,
    submit_read_calls: u32 = 0,
    submit_write_calls: u32 = 0,
    cancel_calls: u32 = 0,
    finish_calls: u32 = 0,
    last_token: u64 = 0,
    last_write_fd: Fd = 0,
    last_write_offset: u64 = 0,
    last_write_buffer: []const u8 = &.{},
    last_write_token: u64 = 0,
    last_read_fd: Fd = 0,
    last_read_offset: u64 = 0,
    last_read_buffer: []u8 = &.{},
    last_read_token: u64 = 0,
    fail_write_error: ?tempus.Error = null,
    fail_write_remaining: u32 = 0,
    fail_read_error: ?tempus.Error = null,
    fail_read_remaining: u32 = 0,
    fail_cancel_queue_full: u32 = 0,
    cancel_error: ?tempus.Error = null,
    cancel_returns_busy: bool = false,
    auto_cancel_event: bool = true,
    canceled_os_value: u32 = @intCast(@backingInt(std.posix.E.CANCELED)),

    pub fn init(allocator: std.mem.Allocator) tempus.Error!WriteOpsBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *WriteOpsBackend) void {
        _ = self;
    }

    pub fn poll_event_limit(_: *const WriteOpsBackend) u32 {
        return capacity;
    }

    pub fn push(self: *WriteOpsBackend, event: Event) tempus.Error!void {
        if (self.event_len == capacity) return error.QueueFull;
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    pub fn poll(self: *WriteOpsBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        self.polls += 1;
        self.last_timeout_ns = timeout_ns;
        return self.events[0..self.event_len];
    }

    pub fn wake(self: *WriteOpsBackend) void {
        _ = self;
    }

    pub fn watch_fd(self: *WriteOpsBackend, fd: Fd, interest: Interest, token: u64) tempus.Error!void {
        _ = fd;
        _ = interest;
        self.watch_calls += 1;
        self.last_token = token;
    }

    pub fn submit_read(
        self: *WriteOpsBackend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        self.submit_read_calls += 1;
        self.last_read_fd = fd;
        self.last_read_offset = offset;
        self.last_read_buffer = buf;
        self.last_read_token = token;
        self.last_token = token;
        if (self.fail_read_remaining > 0) {
            self.fail_read_remaining -= 1;
            return self.fail_read_error orelse error.QueueFull;
        }
    }

    pub fn submit_write(
        self: *WriteOpsBackend,
        fd: Fd,
        buf: []const u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        self.submit_write_calls += 1;
        self.last_write_fd = fd;
        self.last_write_offset = offset;
        self.last_write_buffer = buf;
        self.last_write_token = token;
        self.last_token = token;
        if (self.fail_write_remaining > 0) {
            self.fail_write_remaining -= 1;
            return self.fail_write_error orelse error.QueueFull;
        }
    }

    pub fn cancel_token(self: *WriteOpsBackend, token: u64) tempus.Error!void {
        self.cancel_calls += 1;
        if (self.fail_cancel_queue_full > 0) {
            self.fail_cancel_queue_full -= 1;
            return error.QueueFull;
        }
        if (self.cancel_error) |err| return err;
        if (self.cancel_returns_busy) return error.Busy;
        if (self.auto_cancel_event) {
            var event: Event = .{
                .token = token,
                .result_code = -@as(i32, @intCast(self.canceled_os_value)),
            };
            event.set_flags(.{ .canceled = true });
            try self.push(event);
        }
    }

    pub fn finish_token(self: *WriteOpsBackend, token: u64) tempus.Error!void {
        _ = token;
        self.finish_calls += 1;
    }

    pub fn event_result(self: *const WriteOpsBackend, event: Event) tempus.Result {
        if (event.get_flags().canceled) {
            const raw: u32 = if (event.result_code < 0)
                @intCast(-@as(i64, event.result_code))
            else
                self.canceled_os_value;
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }
        const raw: u32 = @intCast(-@as(i64, event.result_code));
        if (raw == self.canceled_os_value) {
            return .{ .failure = .{
                .kind = error.Canceled,
                .os = .{ .domain = .posix, .value = raw },
            } };
        }
        return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = raw },
        } };
    }
};
