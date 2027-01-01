//! Caller-owned TCP listener with a bounded accept queue and loop driver.

const std = @import("std");
const errors = @import("../../core/error.zig");
const handle = @import("../../core/handle.zig");
const request = @import("../../core/request.zig");
const contract = @import("../../platform/contract.zig");
const socket_mod = @import("../../platform/socket.zig");
const admission = @import("../../stream/admission.zig");
const tcp_requests = @import("requests.zig");
const AcceptRequest = tcp_requests.AcceptRequest;

pub const Config = struct {
    write_queue_max: u32 = 16,
    accept_queue_max: u32 = 16,

    pub fn validate(self: Config) errors.Error!void {
        if (self.write_queue_max == 0 or self.accept_queue_max == 0) return error.InvalidArgument;
    }
};

pub const Endpoint = contract.Endpoint;

pub const State = enum(u8) {
    initial = 0,
    listening = 1,
    closing = 2,
    closed = 3,
};

/// Comptime-specialized caller-owned TCP listener over one loop.
///
/// The caller keeps the listener at a stable address from init until its
/// once-only close callback returns. Accept requests and their callbacks are
/// loop-thread-only; the listener owns the created socket and closes it during
/// asynchronous close after active accepts settle.
pub fn ListenerType(comptime Loop: type) type {
    return struct {
        const Self = @This();
        const Admission = admission.Admission(Loop, Self);

        handle: handle.Handle align(16) = .{},
        loop: *Loop = undefined,
        io: std.Io = undefined,
        socket: socket_mod.Socket = .invalid,
        config: Config = .{},
        state_value: State = .initial,
        close_callback: ?handle.CloseCallback = null,
        accept_head: ?*AcceptRequest = null,
        accept_tail: ?*AcceptRequest = null,
        accept_active: ?*AcceptRequest = null,
        accept_count: u32 = 0,
        accept_token: u64 = 0,

        const AcceptHooks = struct {
            pub fn prepare(listener: *Self, req: *AcceptRequest, _: void) errors.Error!void {
                _ = listener;
                req.pending_token = 0;
                req.accepted = .invalid;
            }
            pub fn before_advance(
                listener: *Self,
                req: *AcceptRequest,
                _: void,
                kind: admission.Transition,
            ) void {
                if (kind == .activate) listener.link_accept(req);
            }
            pub fn admitted(
                listener: *Self,
                req: *AcceptRequest,
                _: void,
                kind: admission.Transition,
            ) void {
                switch (kind) {
                    .activate => listener.accept_active = req,
                    .enqueue => listener.link_accept(req),
                }
            }
            pub fn reverted(
                listener: *Self,
                req: *AcceptRequest,
                _: void,
                kind: admission.Transition,
            ) void {
                if (kind == .activate and listener.accept_active == req) {
                    listener.accept_active = null;
                    listener.accept_token = 0;
                }
                if (req.linked) listener.unlink_accept(req);
                req.pending_token = 0;
                restore_failed_accept(req);
            }
            pub fn start(listener: *Self, req: *AcceptRequest, _: void) errors.Error!void {
                const token = try listener.loop.stream_ops.submit(
                    Loop,
                    listener.loop,
                    .accept,
                    &listener.socket,
                    &listener.handle,
                    &.{},
                    .{},
                    null,
                    req,
                    complete_accept,
                );
                listener.accept_token = token;
                req.pending_token = token;
            }
        };

        /// Initializes a caller-owned listener; registration occurs in listen.
        pub fn init_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            try config.validate();
            self.* = .{
                .loop = loop,
                .io = io,
                .config = config,
                .close_callback = close_callback,
            };
            self.handle.init_in_place(.stream, dispatch_close, userdata);
            try self.handle.set_prepare_close(prepare_close);
        }

        pub fn state(self: *const Self) State {
            return self.state_value;
        }

        /// Creates and binds the listening socket, then registers and activates
        /// the caller-owned handle; the listener owns the socket until close.
        pub fn listen(self: *Self, endpoint: Endpoint, backlog: u32) errors.Error!void {
            if (self.state_value != .initial) return error.Busy;
            if (self.socket.is_valid()) return error.Busy;
            var sock = socket_mod.Socket.create() catch |err| return err;
            sock.bind_endpoint(endpoint) catch |err| {
                sock.close();
                return err;
            };
            sock.listen(backlog) catch |err| {
                sock.close();
                return err;
            };
            self.socket = sock;
            self.loop.register_handle(&self.handle, false) catch |err| {
                self.socket.close();
                self.socket = .invalid;
                return err;
            };
            self.loop.handle_activate(&self.handle) catch |err| {
                self.socket.close();
                self.socket = .invalid;
                return err;
            };
            self.state_value = .listening;
        }

        pub fn local_endpoint(self: *Self) errors.Error!Endpoint {
            if (!self.socket.is_valid()) return error.InvalidArgument;
            return self.socket.local_endpoint();
        }

        /// Admits one caller-owned accept request into the bounded queue; the
        /// request stays stable until its once-only loop-thread callback, where
        /// it owns the accepted socket until taken or closed.
        pub fn accept(self: *Self, req: *AcceptRequest) errors.Error!void {
            if (self.state_value != .listening) return error.Closing;
            try req.validate_submission();
            if (self.accept_count >= self.config.accept_queue_max) return error.QueueFull;
            req.request.callback = dispatch_accept;
            const outcome = if (self.accept_active == null and self.accept_head == null)
                Admission.activate(AcceptRequest, AcceptHooks, void, self, req, {})
            else
                Admission.enqueue(AcceptRequest, AcceptHooks, void, self, req, {});
            _ = outcome catch |err| {
                restore_failed_accept(req);
                return err;
            };
        }

        /// Loop-thread cancellation of an accept request; accepted cancels keep
        /// the request and accepted socket storage alive until the deferred callback.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            const ctrl = req.load_control_atomic();
            if (req.handle) |bound| {
                if (bound != &self.handle) return error.InvalidArgument;
            } else if (ctrl.state != .idle) {
                return error.InvalidArgument;
            }
            const callback = req.callback orelse return error.InvalidArgument;
            const original = callback == AcceptRequest.dispatch_accept;
            const installed = callback == dispatch_accept;
            if (!original and !installed) return error.InvalidArgument;
            switch (ctrl.state) {
                .idle => {
                    if (!original) return error.InvalidArgument;
                    return .not_submitted;
                },
                .callback => return .already_completed,
                .submitted, .queued => {
                    if (!installed) return error.InvalidArgument;
                    const acc: *AcceptRequest = @fieldParentPtr("request", req);
                    if (!self.contains_accept(acc)) return error.InvalidArgument;
                    const outcome = try self.loop.cancel_request(self.io, req);
                    if (outcome == .accepted) {
                        if (acc != self.accept_active and acc.linked) self.unlink_accept(acc);
                    }
                    return outcome;
                },
                .active => {
                    if (!installed) return error.InvalidArgument;
                    const acc: *AcceptRequest = @fieldParentPtr("request", req);
                    if (self.accept_active != acc or !acc.linked) return error.InvalidArgument;
                    if (acc.pending_token == 0 or acc.pending_token != self.accept_token) {
                        return error.InvalidArgument;
                    }
                    const outcome = try self.loop.stream_ops.cancel(
                        Loop,
                        self.loop,
                        acc.pending_token,
                    );
                    return switch (outcome) {
                        .accepted => .accepted,
                        .busy => .busy,
                    };
                },
                .completing => {
                    if (!installed) return error.InvalidArgument;
                    return .already_completed;
                },
            }
        }

        /// Requests asynchronous close; queued accepts drain and the socket
        /// closes in phase eight before the once-only close callback.
        pub fn close(self: *Self) errors.Error!void {
            if (self.state_value != .listening) return error.Closing;
            return self.loop.close_handle(&self.handle);
        }

        fn link_accept(self: *Self, req: *AcceptRequest) void {
            std.debug.assert(!req.linked);
            std.debug.assert(req.queue_prev == null and req.queue_next == null);
            req.linked = true;
            req.queue_prev = self.accept_tail;
            req.queue_next = null;
            if (self.accept_tail) |tail| {
                std.debug.assert(tail.queue_next == null);
                tail.queue_next = req;
            } else {
                std.debug.assert(self.accept_head == null);
                self.accept_head = req;
            }
            self.accept_tail = req;
            self.accept_count += 1;
            std.debug.assert(self.accept_count <= self.config.accept_queue_max);
        }

        fn contains_accept(self: *const Self, req: *const AcceptRequest) bool {
            var remaining = self.accept_count;
            var current = self.accept_head;
            while (remaining > 0) : (remaining -= 1) {
                const acc = current orelse return false;
                if (acc == req) return true;
                current = acc.queue_next;
            }
            return false;
        }

        fn unlink_accept(self: *Self, req: *AcceptRequest) void {
            std.debug.assert(req.linked);
            if (req.queue_prev) |prev| {
                std.debug.assert(prev.queue_next == req);
                prev.queue_next = req.queue_next;
            } else {
                std.debug.assert(self.accept_head == req);
                self.accept_head = req.queue_next;
            }
            if (req.queue_next) |next| {
                std.debug.assert(next.queue_prev == req);
                next.queue_prev = req.queue_prev;
            } else {
                std.debug.assert(self.accept_tail == req);
                self.accept_tail = req.queue_prev;
            }
            req.queue_prev = null;
            req.queue_next = null;
            req.linked = false;
            std.debug.assert(self.accept_count > 0);
            self.accept_count -= 1;
        }

        fn restore_failed_accept(req: *AcceptRequest) void {
            if (req.request.load_control_atomic().state != .idle) return;
            if (req.request.callback != dispatch_accept) return;
            req.request.callback = AcceptRequest.dispatch_accept;
            req.pending_token = 0;
        }

        fn parent_listener(h: *handle.Handle) *Self {
            std.debug.assert(@offsetOf(Self, "handle") == 0);
            return @ptrCast(@alignCast(h));
        }

        fn complete_accept(
            context: *anyopaque,
            result: errors.Result,
            accepted_raw: usize,
            datagram: @import("../../loop/stream_driver/types.zig").DatagramInfo,
        ) errors.Error!void {
            _ = datagram;
            const req: *AcceptRequest = @ptrCast(@alignCast(context));
            const h = req.request.handle orelse return error.InvalidArgument;
            const listener: *Self = parent_listener(h);
            listener.accept_token = 0;
            req.pending_token = 0;
            var final_result = result;
            switch (result) {
                .progress => {
                    const sock = socket_mod.Socket.from_raw(accepted_raw) catch |err| {
                        final_result = .{ .failure = .{ .kind = err } };
                        req.accepted = .invalid;
                        return listener.loop.post_completion_or_retain(
                            listener.io,
                            &req.request,
                            final_result,
                        );
                    };
                    req.accepted = sock;
                },
                .failure => req.accepted = .invalid,
            }
            return listener.loop.post_completion_or_retain(
                listener.io,
                &req.request,
                final_result,
            );
        }

        fn dispatch_accept(req: *request.Request) void {
            const acc: *AcceptRequest = @fieldParentPtr("request", req);
            const h = req.handle orelse {
                std.debug.assert(false);
                return;
            };
            const listener: *Self = parent_listener(h);
            if (listener.accept_active == acc) {
                std.debug.assert(acc.linked);
                listener.accept_active = null;
                listener.accept_token = 0;
                listener.unlink_accept(acc);
            } else if (acc.linked) {
                listener.unlink_accept(acc);
            }
            acc.pending_token = 0;
            req.callback = AcceptRequest.dispatch_accept;
            const callback = acc.callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(acc);
            listener.pump_accepts();
        }

        fn settle_accept_start_failure(
            self: *Self,
            head: *AcceptRequest,
            start_err: errors.Error,
        ) void {
            self.loop.post_completion_or_retain(
                self.io,
                &head.request,
                .{ .failure = .{ .kind = start_err } },
            ) catch |post_err| switch (post_err) {
                error.Canceled, error.Busy, error.InvalidArgument => {},
                // Proof: QueueFull is retained by the loop, so no other post
                // error reaches this branch after an active start failed.
                else => unreachable,
            };
        }

        fn pump_accepts(self: *Self) void {
            if (self.state_value != .listening) return;
            if (self.accept_active != null) return;
            // Queue length is bounded by config.accept_queue_max.
            while (self.accept_head) |head| {
                if (head.request.load_control_atomic().state != .queued) {
                    self.unlink_accept(head);
                    continue;
                }
                const outcome = Admission.advance(self, &head.request, .activate, false) catch {
                    if (Admission.settle_stuck_queued(self, &head.request)) {
                        self.unlink_accept(head);
                        continue;
                    }
                    return;
                };
                if (outcome == .completion_owned) {
                    self.unlink_accept(head);
                    continue;
                }
                self.accept_active = head;
                self.accept_token = 0;
                const token = self.loop.stream_ops.submit(
                    Loop,
                    self.loop,
                    .accept,
                    &self.socket,
                    &self.handle,
                    &.{},
                    .{},
                    null,
                    head,
                    complete_accept,
                ) catch |err| {
                    head.pending_token = 0;
                    self.settle_accept_start_failure(head, err);
                    return;
                };
                self.accept_token = token;
                head.pending_token = token;
                return;
            }
        }

        fn prepare_close(h: *handle.Handle) errors.Error!void {
            const listener: *Self = parent_listener(h);
            if (listener.state_value != .listening) return error.Closing;
            var current = listener.accept_head;
            // Both passes walk the queue bounded by config.accept_queue_max.
            while (current) |acc| {
                if (acc != listener.accept_active) {
                    try Admission.cancel_queued(listener, &acc.request);
                }
                current = acc.queue_next;
            }
            listener.state_value = .closing;
            current = listener.accept_head;
            while (current) |acc| {
                const next = acc.queue_next;
                if (acc != listener.accept_active) listener.unlink_accept(acc);
                current = next;
            }
        }

        fn dispatch_close(h: *handle.Handle) void {
            const listener: *Self = parent_listener(h);
            std.debug.assert(listener.state_value == .closing);
            listener.socket.close();
            listener.state_value = .closed;
            const callback = listener.close_callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(h);
        }

        comptime {
            std.debug.assert(@offsetOf(Self, "handle") == 0);
        }
    };
}
