const std = @import("std");
const support = @import("support");
const tempus = @import("tempus");

const contract = tempus.platform.contract;
const stream_stubs = support.stream_stubs;
const Socket = stream_stubs.Socket;
const AcceptState = stream_stubs.AcceptState;
const SendState = stream_stubs.SendState;
const RecvState = stream_stubs.RecvState;

/// Deterministic readiness and direct stream backend for socket-driver tests.
///
/// Registrations are keyed by the loop token so tests can inject readiness,
/// stale generations, and backend teardown failures without touching a kernel.
pub const FakeStreamBackend = struct {
    pub const Event = tempus.ReadyEvent;
    pub const Fd = u32;
    pub const Interest = tempus.Interest;

    const capacity = 32;

    const Registration = struct {
        token: u64 = 0,
        interest: Interest = .{},
        active: bool = false,
    };

    stream_registrations: [capacity]Registration = @splat(.{}),
    generic_registrations: [capacity]Registration = @splat(.{}),
    events: [capacity]Event = @splat(.{}),
    event_len: usize = 0,
    active_registrations: u32 = 0,
    generic_registrations_active: u32 = 0,
    watch_calls: u32 = 0,
    watch_fd_calls: u32 = 0,
    rearm_calls: u32 = 0,
    finish_calls: u32 = 0,
    cancel_calls: u32 = 0,
    direct_submit_calls: u32 = 0,
    inject_calls: u32 = 0,
    last_watch_token: u64 = 0,
    last_submit_token: u64 = 0,
    legacy_supports_direct: bool = true,
    direct_ops: [6]bool = .{ true, true, true, true, true, true },
    recvmsg_outcome: contract.DatagramSubmitOutcome = .pending,
    fail_watch_remaining: u32 = 0,
    fail_rearm_remaining: u32 = 0,
    fail_finish_remaining: u32 = 0,
    fail_cancel_remaining: u32 = 0,
    fail_submit_remaining: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) tempus.Error!FakeStreamBackend {
        _ = allocator;
        return .{};
    }

    pub fn deinit(self: *FakeStreamBackend) void {
        _ = self;
    }

    pub fn poll(self: *FakeStreamBackend, timeout_ns: ?u64) tempus.Error![]const Event {
        _ = timeout_ns;
        const result = self.events[0..self.event_len];
        self.event_len = 0;
        return result;
    }

    pub fn wake(self: *FakeStreamBackend) void {
        _ = self;
    }

    pub fn poll_event_limit(_: *const FakeStreamBackend) u32 {
        return capacity;
    }

    pub fn event_result(_: *const FakeStreamBackend, event: Event) tempus.Result {
        if (event.get_flags().canceled) {
            return .{ .failure = .{ .kind = error.Canceled } };
        }
        if (event.result_code >= 0) {
            return .{ .progress = .{ .amount = @intCast(event.result_code) } };
        }
        return .{ .failure = .{
            .kind = error.Os,
            .os = .{ .domain = .posix, .value = @intCast(-@as(i64, event.result_code)) },
        } };
    }

    fn find_in(table: *[capacity]Registration, token: u64) ?*Registration {
        for (table) |*registration| {
            if (registration.active and registration.token == token) return registration;
        }
        return null;
    }

    fn register_in(
        table: *[capacity]Registration,
        active_count: *u32,
        token: u64,
        interest: Interest,
    ) tempus.Error!void {
        if (find_in(table, token) != null) return error.AlreadyExists;
        if (!interest.readable and !interest.writable) return error.InvalidArgument;
        for (table) |*registration| {
            if (registration.active) continue;
            registration.* = .{ .token = token, .interest = interest, .active = true };
            active_count.* += 1;
            return;
        }
        return error.QueueFull;
    }

    fn unregister_in(
        table: *[capacity]Registration,
        active_count: *u32,
        token: u64,
    ) tempus.Error!void {
        const registration = find_in(table, token) orelse return error.InvalidArgument;
        registration.active = false;
        active_count.* -= 1;
    }

    pub fn has_registration(self: *const FakeStreamBackend, token: u64) bool {
        return find_in(@constCast(&self.stream_registrations), token) != null;
    }

    pub fn interest_for(self: *const FakeStreamBackend, token: u64) ?Interest {
        const registration = find_in(@constCast(&self.stream_registrations), token) orelse
            return null;
        return registration.interest;
    }

    pub fn inject(self: *FakeStreamBackend, token: u64, interest: Interest) tempus.Error!void {
        self.inject_calls += 1;
        return self.push(token, interest, .{}, 0);
    }

    /// Repeats one-shot readable injection until `predicate` observes progress.
    /// Shares the monotonic deadline and backoff loop with support.wait_for.
    pub fn inject_readable_until(
        self: *FakeStreamBackend,
        comptime Loop: type,
        loop: *Loop,
        io: std.Io,
        token: u64,
        context: anytype,
        comptime predicate: fn (@TypeOf(context)) bool,
        timeout_ns: u64,
    ) !void {
        if (predicate(context)) return;
        const Context = @TypeOf(context);
        const WaitContext = struct {
            backend: *FakeStreamBackend,
            token: u64,
            context: Context,

            fn ready(wait: *@This()) bool {
                return predicate(wait.context);
            }

            fn before_tick(wait: *@This()) tempus.Error!void {
                try wait.backend.inject(wait.token, .{ .readable = true });
            }
        };
        var wait_context: WaitContext = .{
            .backend = self,
            .token = token,
            .context = context,
        };
        return support.wait_until(
            Loop,
            loop,
            io,
            &wait_context,
            WaitContext.ready,
            WaitContext.before_tick,
            timeout_ns,
        );
    }

    pub fn push(
        self: *FakeStreamBackend,
        token: u64,
        interest: Interest,
        flags: tempus.ReadyFlags,
        result_code: i32,
    ) tempus.Error!void {
        if (self.event_len >= capacity) return error.QueueFull;
        var event: Event = .{ .token = token, .result_code = result_code };
        event.set_interest(interest);
        event.set_flags(flags);
        self.events[self.event_len] = event;
        self.event_len += 1;
    }

    pub fn watch_fd(self: *FakeStreamBackend, fd: Fd, interest: Interest, token: u64) tempus.Error!void {
        _ = fd;
        self.watch_fd_calls += 1;
        if (self.fail_watch_remaining > 0) {
            self.fail_watch_remaining -= 1;
            return error.Os;
        }
        if (find_in(&self.generic_registrations, token)) |registration| {
            registration.interest = interest;
        } else {
            try register_in(
                &self.generic_registrations,
                &self.generic_registrations_active,
                token,
                interest,
            );
        }
        self.last_watch_token = token;
    }

    pub fn submit_read(
        self: *FakeStreamBackend,
        fd: Fd,
        buf: []u8,
        offset: u64,
        token: u64,
    ) tempus.Error!void {
        _ = self;
        _ = fd;
        _ = buf;
        _ = offset;
        _ = token;
        return error.NotSupported;
    }

    pub fn cancel_token(self: *FakeStreamBackend, token: u64) tempus.Error!void {
        self.cancel_calls += 1;
        if (self.fail_cancel_remaining > 0) {
            self.fail_cancel_remaining -= 1;
            return error.Os;
        }
        try unregister_in(&self.generic_registrations, &self.generic_registrations_active, token);
        try self.push(token, .{}, .{ .canceled = true }, 0);
    }

    pub fn finish_token(self: *FakeStreamBackend, token: u64) tempus.Error!void {
        self.finish_calls += 1;
        if (self.fail_finish_remaining > 0) {
            self.fail_finish_remaining -= 1;
            return error.Os;
        }
        try unregister_in(&self.generic_registrations, &self.generic_registrations_active, token);
    }

    pub fn stream_supports_direct(self: *const FakeStreamBackend) bool {
        return self.legacy_supports_direct;
    }

    pub fn stream_supports_kind(self: *const FakeStreamBackend, kind: contract.StreamOp) bool {
        const raw: usize = @backingInt(kind);
        if (raw >= self.direct_ops.len) return false;
        return self.direct_ops[raw];
    }

    fn direct_submit(self: *FakeStreamBackend, kind: usize, token: u64) tempus.Error!void {
        self.direct_submit_calls += 1;
        if (kind >= self.direct_ops.len or !self.direct_ops[kind]) return error.NotSupported;
        if (self.fail_submit_remaining > 0) {
            self.fail_submit_remaining -= 1;
            return error.Os;
        }
        self.last_submit_token = token;
        try register_in(
            &self.stream_registrations,
            &self.active_registrations,
            token,
            .{ .readable = true },
        );
    }

    pub fn stream_submit_accept(
        self: *FakeStreamBackend,
        _: *Socket,
        _: *AcceptState,
        token: u64,
    ) tempus.Error!void {
        return self.direct_submit(0, token);
    }

    pub fn stream_submit_connect(
        self: *FakeStreamBackend,
        _: *Socket,
        _: *const anyopaque,
        _: u32,
        token: u64,
    ) tempus.Error!void {
        return self.direct_submit(1, token);
    }

    pub fn stream_submit_send(
        self: *FakeStreamBackend,
        _: *Socket,
        _: []const u8,
        token: u64,
    ) tempus.Error!void {
        return self.direct_submit(2, token);
    }

    pub fn stream_submit_recv(
        self: *FakeStreamBackend,
        _: *Socket,
        _: []u8,
        token: u64,
    ) tempus.Error!void {
        return self.direct_submit(3, token);
    }

    pub fn stream_submit_sendmsg(
        self: *FakeStreamBackend,
        _: *Socket,
        _: *SendState,
        _: []const u8,
        token: u64,
    ) tempus.Error!void {
        return self.direct_submit(4, token);
    }

    fn prime_recv_source(state: *RecvState) void {
        const source_port: u16 = 9;
        const source_addr: u32 = 0x7f00_0001;
        if (comptime @hasField(RecvState, "msg")) {
            const address: *std.posix.sockaddr.in = @ptrCast(@alignCast(&state.address));
            address.* = .{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, source_port),
                .addr = std.mem.nativeToBig(u32, source_addr),
            };
            state.msg.namelen = @intCast(@sizeOf(std.posix.sockaddr.in));
            return;
        }
        if (comptime @hasField(RecvState, "source_len")) {
            const NativeAddress = extern struct {
                family: u16,
                port: u16,
                addr: u32,
                zero: [8]u8,
            };
            const address: *NativeAddress = @ptrCast(@alignCast(&state.address));
            address.* = .{
                .family = 2,
                .port = std.mem.nativeToBig(u16, source_port),
                .addr = std.mem.nativeToBig(u32, source_addr),
                .zero = @splat(0),
            };
            state.source_len = @intCast(@sizeOf(NativeAddress));
        }
    }

    pub fn stream_submit_recvmsg(
        self: *FakeStreamBackend,
        _: *Socket,
        state: *RecvState,
        _: []const u8,
        token: u64,
    ) tempus.Error!contract.DatagramSubmitOutcome {
        const outcome = self.recvmsg_outcome;
        try self.direct_submit(5, token);
        if (outcome == .immediate_truncated) {
            try unregister_in(&self.stream_registrations, &self.active_registrations, token);
            prime_recv_source(state);
        }
        return outcome;
    }

    pub fn stream_watch(
        self: *FakeStreamBackend,
        sock: *Socket,
        interest: Interest,
        token: u64,
    ) tempus.Error!void {
        if (!sock.is_valid()) return error.InvalidArgument;
        self.watch_calls += 1;
        if (self.fail_watch_remaining > 0) {
            self.fail_watch_remaining -= 1;
            return error.Os;
        }
        try register_in(
            &self.stream_registrations,
            &self.active_registrations,
            token,
            interest,
        );
        self.last_watch_token = token;
    }

    pub fn stream_rearm(
        self: *FakeStreamBackend,
        token: u64,
        interest: Interest,
    ) tempus.Error!void {
        self.rearm_calls += 1;
        if (self.fail_rearm_remaining > 0) {
            self.fail_rearm_remaining -= 1;
            return error.Os;
        }
        const registration = find_in(&self.stream_registrations, token) orelse
            return error.InvalidArgument;
        if (!interest.readable and !interest.writable) return error.InvalidArgument;
        registration.interest = interest;
    }

    pub fn stream_cancel(self: *FakeStreamBackend, token: u64) tempus.Error!void {
        self.cancel_calls += 1;
        if (self.fail_cancel_remaining > 0) {
            self.fail_cancel_remaining -= 1;
            return error.Os;
        }
        try self.push(token, .{}, .{ .canceled = true }, 0);
    }

    pub fn stream_finish(self: *FakeStreamBackend, token: u64) tempus.Error!void {
        self.finish_calls += 1;
        if (self.fail_finish_remaining > 0) {
            self.fail_finish_remaining -= 1;
            return error.Os;
        }
        try unregister_in(&self.stream_registrations, &self.active_registrations, token);
    }
};
