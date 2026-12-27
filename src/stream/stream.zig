//! Generic transport-agnostic stream core with bounded FIFO write queues.
//!
//! Every public Stream method, transport hook, and completion entry point is
//! loop-thread-only: the core mutates unsynchronized queues and invokes transport
//! hooks. Other threads use `loop.cancel_request` for queued requests; it only
//! updates the request control word and never invokes transport hooks. Accepted
//! callbacks run on the loop thread after submit returns, never inline. Callers
//! keep handles, requests, and borrowed buffers stable and unmodified until the
//! terminal callback returns, including after cancellation and close drain.
//! Transport hooks: start/cancel read, write, and shutdown plus close. Accepted cancels promise a later `complete_*`;
//! a canceled write never resubmits, and partial progress settles as terminal `Canceled` retaining the prefix. Write
//! completions reject zero progress and deliver one deferred callback with cumulative success or failure and prefix
//! progress; shutdown follows writes.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const request = @import("../core/request.zig");
const requests = @import("requests.zig");
const admit = @import("admission.zig");

/// Caller-configured stream admission bounds.
pub const Config = admit.Config;

/// Disposition reported by a transport for an active cancellation request.
pub const CancelDisposition = admit.CancelDisposition;

/// Stream lifecycle visible to callers.
pub const State = admit.State;

/// Comptime-specialized stream over one loop and transport driver.
pub fn StreamType(comptime Loop: type, comptime Transport: type) type {
    comptime {
        if (!@hasDecl(Loop, "submit_request")) @compileError("stream Loop must declare submit_request");
        if (!@hasDecl(Loop, "enqueue_request")) @compileError("stream Loop must declare enqueue_request");
        if (!@hasDecl(Loop, "activate_request")) @compileError("stream Loop must declare activate_request");
        if (!@hasDecl(Loop, "post_completion")) @compileError("stream Loop must declare post_completion");
        if (!@hasDecl(Loop, "post_completion_or_retain"))
            @compileError("stream Loop must declare post_completion_or_retain");
        if (!@hasDecl(Loop, "cancel_request")) @compileError("stream Loop must declare cancel_request");
        if (!@hasDecl(Loop, "close_handle")) @compileError("stream Loop must declare close_handle");
        if (!@hasDecl(Loop, "register_handle")) @compileError("stream Loop must declare register_handle");
        if (!@hasDecl(Loop, "handle_activate")) @compileError("stream Loop must declare handle_activate");
        if (!@hasDecl(Transport, "start_read")) @compileError("stream Transport must declare start_read");
        if (!@hasDecl(Transport, "start_write")) @compileError("stream Transport must declare start_write");
        if (!@hasDecl(Transport, "start_shutdown")) @compileError("stream Transport must declare start_shutdown");
        if (!@hasDecl(Transport, "cancel_read")) @compileError("stream Transport must declare cancel_read");
        if (!@hasDecl(Transport, "cancel_write")) @compileError("stream Transport must declare cancel_write");
        if (!@hasDecl(Transport, "cancel_shutdown")) @compileError("stream Transport must declare cancel_shutdown");
        if (!@hasDecl(Transport, "close")) @compileError("stream Transport must declare close");
    }

    return struct {
        const Self = @This();
        const Admission = admit.Admission(Loop, Self);

        handle: handle.Handle = .{},
        loop: *Loop = undefined,
        io: std.Io = undefined,
        transport: Transport = undefined,
        config: Config = .{},
        state_value: State = .open,
        read_active: ?*ReadRequest = null,
        write_head: ?*WriteRequest = null,
        write_tail: ?*WriteRequest = null,
        write_active: ?*WriteRequest = null,
        write_count: u32 = 0,
        shutdown_req: ?*ShutdownRequest = null,
        write_closed: bool = false,
        close_callback: ?handle.CloseCallback = null,
        transport_closed: bool = false,
        read_cancel_accepted: bool = false,
        write_cancel_accepted: bool = false,
        shutdown_cancel_accepted: bool = false,

        pub const ReadRequest = requests.ReadRequest(dispatch_read_request);
        pub const WriteRequest = requests.WriteRequest(dispatch_write_request);
        pub const ShutdownRequest = requests.ShutdownRequest(dispatch_shutdown_request);
        pub const ReadCallback = ReadRequest.ReadCallback;
        pub const WriteCallback = WriteRequest.WriteCallback;
        pub const ShutdownCallback = ShutdownRequest.ShutdownCallback;

        const ReadHooks = struct {
            pub fn prepare(stream: *Self, req: *ReadRequest, buffer: []u8) errors.Error!void {
                stream.read_cancel_accepted = false;
                req.buffer = buffer;
            }
            pub fn admitted(stream: *Self, req: *ReadRequest, _: []u8, _: admit.Transition) void {
                stream.read_active = req;
                stream.read_cancel_accepted = false;
            }
            pub fn reverted(stream: *Self, req: *ReadRequest, _: []u8, _: admit.Transition) void {
                if (stream.read_active == req) stream.read_active = null;
                stream.read_cancel_accepted = false;
            }
            pub fn start(stream: *Self, req: *ReadRequest, _: []u8) errors.Error!void {
                return Transport.start_read(&stream.transport, stream, req);
            }
        };
        const WriteHooks = struct {
            pub fn prepare(_: *Self, req: *WriteRequest, buffer: []const u8) errors.Error!void {
                req.buffer = buffer;
                req.submitted_buffer = buffer;
                req.written_bytes = 0;
            }
            pub fn before_advance(stream: *Self, req: *WriteRequest, _: []const u8, kind: admit.Transition) void {
                if (kind == .activate) stream.link_write(req);
            }
            pub fn admitted(stream: *Self, req: *WriteRequest, _: []const u8, kind: admit.Transition) void {
                switch (kind) {
                    .activate => {
                        stream.write_active = req;
                        stream.write_cancel_accepted = false;
                    },
                    .enqueue => stream.link_write(req),
                }
            }
            pub fn reverted(stream: *Self, req: *WriteRequest, _: []const u8, kind: admit.Transition) void {
                if (kind == .activate) {
                    if (stream.write_active == req) stream.write_active = null;
                    stream.write_cancel_accepted = false;
                }
                if (req.linked) stream.unlink_write(req);
            }
            pub fn start(stream: *Self, req: *WriteRequest, _: []const u8) errors.Error!void {
                return Transport.start_write(&stream.transport, stream, req);
            }
        };
        const ShutdownHooks = struct {
            pub fn prepare(stream: *Self, req: *ShutdownRequest, _: void) errors.Error!void {
                stream.shutdown_cancel_accepted = false;
                req.started = false;
            }
            pub fn before_advance(stream: *Self, req: *ShutdownRequest, _: void, _: admit.Transition) void {
                stream.shutdown_req = req;
            }
            pub fn reverted(stream: *Self, req: *ShutdownRequest, _: void, _: admit.Transition) void {
                if (stream.shutdown_req == req) stream.shutdown_req = null;
                stream.shutdown_cancel_accepted = false;
                req.started = false;
            }
            pub fn starting(_: *Self, req: *ShutdownRequest, _: void) void {
                req.started = true;
            }
            pub fn start_failed(_: *Self, req: *ShutdownRequest, _: void) void {
                req.started = false;
            }
            pub fn start(stream: *Self, req: *ShutdownRequest, _: void) errors.Error!void {
                return Transport.start_shutdown(&stream.transport, stream, req);
            }
        };

        /// Loop-thread init; validates config and leaves the handle unregistered.
        pub fn init_in_place(
            self: *Self,
            loop: *Loop,
            io: std.Io,
            transport: Transport,
            config: Config,
            close_callback: handle.CloseCallback,
            userdata: ?*anyopaque,
        ) errors.Error!void {
            try config.validate();
            self.* = .{
                .loop = loop,
                .io = io,
                .transport = transport,
                .config = config,
                .close_callback = close_callback,
            };
            self.handle.init_in_place(.stream, dispatch_close, userdata);
            try self.handle.set_prepare_close(prepare_close);
            std.debug.assert(self.state_value == .open);
            std.debug.assert(self.handle.kind == .stream);
        }

        /// Loop-thread registration/activation; adopted release runs before close callback.
        pub fn start(self: *Self, adopted: bool) errors.Error!void {
            if (self.state_value != .open) return error.Closing;
            if (adopted) self.handle.release_callback = dispatch_release;
            try self.loop.register_handle(&self.handle, adopted);
            try self.loop.handle_activate(&self.handle);
        }

        /// Loop-thread lifecycle snapshot.
        pub fn state(self: *const Self) State {
            return self.state_value;
        }

        /// Loop-thread count of admitted writes not yet completed.
        pub fn pending_write_count(self: *const Self) u32 {
            return self.write_count;
        }

        /// Loop-thread admission of the single active read; a second reports
        /// Busy. The deferred callback runs once on the loop thread; `buffer` and
        /// `req` stay borrowed and stable until it returns, even through cancel.
        pub fn read(self: *Self, req: *ReadRequest, buffer: []u8) errors.Error!void {
            if (self.state_value != .open) return error.Closing;
            if (buffer.len == 0) return error.InvalidArgument;
            try req.validate_submission();
            if (self.read_active != null) return error.Busy;
            _ = try Admission.activate(ReadRequest, ReadHooks, []u8, self, req, buffer);
        }

        /// Loop-thread bounded FIFO write admission; a full queue reports
        /// QueueFull. `buffer` and `req` stay borrowed and stable through suffix
        /// retries, cancellation, and close drain until the once-only callback.
        pub fn write(self: *Self, req: *WriteRequest, buffer: []const u8) errors.Error!void {
            if (self.state_value != .open) return error.Closing;
            if (self.write_closed or self.shutdown_req != null) return error.Closing;
            if (buffer.len == 0) return error.InvalidArgument;
            try req.validate_submission();
            if (self.write_count >= self.config.write_queue_max) return error.QueueFull;
            if (self.write_active == null and self.write_head == null) {
                _ = try Admission.activate(WriteRequest, WriteHooks, []const u8, self, req, buffer);
                return;
            }
            _ = try Admission.enqueue(WriteRequest, WriteHooks, []const u8, self, req, buffer);
        }

        /// Loop-thread shutdown admission; queues behind accepted writes and
        /// rejects later writes with Closing. `req` stays stable until its
        /// once-only loop-thread callback, including through cancellation.
        pub fn shutdown(self: *Self, req: *ShutdownRequest) errors.Error!void {
            if (self.state_value != .open) return error.Closing;
            if (self.write_closed) return error.Closing;
            if (self.shutdown_req != null) return error.Busy;
            try req.validate_submission();
            if (self.write_head == null) {
                _ = try Admission.activate(ShutdownRequest, ShutdownHooks, void, self, req, {});
                return;
            }
            _ = try Admission.enqueue(ShutdownRequest, ShutdownHooks, void, self, req, {});
        }

        /// Loop-thread cancellation only: mutates queues and invokes transport
        /// hooks. Other threads use `loop.cancel_request`, which accepts queued
        /// requests only. Accepted cancels keep request and buffers alive until
        /// the single deferred loop-thread callback.
        pub fn cancel(self: *Self, req: *request.Request) errors.Error!request.CancelOutcome {
            const ctrl = req.load_control_atomic();
            if (req.handle) |bound| {
                if (bound != &self.handle) return error.InvalidArgument;
            } else if (ctrl.state != .idle) {
                return error.InvalidArgument;
            }
            const callback = req.callback orelse return error.InvalidArgument;
            const is_read = callback == dispatch_read_request;
            const is_write = callback == dispatch_write_request;
            const is_shutdown = callback == dispatch_shutdown_request;
            if (!is_read and !is_write and !is_shutdown) return error.InvalidArgument;
            switch (req.load_control_atomic().state) {
                .idle => return .not_submitted,
                .submitted, .queued => {
                    const outcome = try self.loop.cancel_request(self.io, req);
                    if (outcome == .accepted) {
                        if (is_write) {
                            const wr: *WriteRequest = @fieldParentPtr("request", req);
                            if (wr.linked) self.unlink_write(wr);
                        } else if (is_shutdown) {
                            const sh: *ShutdownRequest = @fieldParentPtr("request", req);
                            if (self.shutdown_req == sh and !sh.started) self.shutdown_req = null;
                        }
                    }
                    return outcome;
                },
                .active => {
                    if (is_read) {
                        const rd: *ReadRequest = @fieldParentPtr("request", req);
                        if (self.read_active != rd) return error.InvalidArgument;
                        if (self.read_cancel_accepted) return .accepted;
                        self.read_cancel_accepted = true;
                        const disposition = Transport.cancel_read(&self.transport, self, rd) catch |err| {
                            self.read_cancel_accepted = false;
                            return err;
                        };
                        if (disposition != .accepted) self.read_cancel_accepted = false;
                        return disposition_to_outcome(disposition);
                    }
                    if (is_write) {
                        const wr: *WriteRequest = @fieldParentPtr("request", req);
                        if (self.write_active != wr) return error.InvalidArgument;
                        if (self.write_cancel_accepted) return .accepted;
                        self.write_cancel_accepted = true;
                        const disposition = Transport.cancel_write(&self.transport, self, wr) catch |err| {
                            self.write_cancel_accepted = false;
                            return err;
                        };
                        if (disposition != .accepted) self.write_cancel_accepted = false;
                        return disposition_to_outcome(disposition);
                    }
                    const sh: *ShutdownRequest = @fieldParentPtr("request", req);
                    if (self.shutdown_req != sh or !sh.started) return error.InvalidArgument;
                    if (self.shutdown_cancel_accepted) return .accepted;
                    self.shutdown_cancel_accepted = true;
                    const disposition = Transport.cancel_shutdown(&self.transport, self, sh) catch |err| {
                        self.shutdown_cancel_accepted = false;
                        return err;
                    };
                    if (disposition != .accepted) self.shutdown_cancel_accepted = false;
                    return disposition_to_outcome(disposition);
                },
                .completing, .callback => return .already_completed,
            }
        }

        /// Loop-thread asynchronous close; queued requests settle Canceled and
        /// active work drains before the once-only phase-eight close callback.
        /// No callback runs inline; buffers and handle stay valid until callbacks.
        pub fn close(self: *Self) errors.Error!void {
            if (self.state_value != .open) return error.Closing;
            return self.loop.close_handle(&self.handle);
        }

        /// Loop-thread transport completion; callbacks stay deferred and `req`,
        /// its borrowed buffer, and handle stay valid until the terminal callback.
        pub fn complete_read(self: *Self, req: *ReadRequest, result: errors.Result) errors.Error!void {
            if (self.read_active != req) return error.InvalidArgument;
            if (req.request.load_control_atomic().state != .active) return error.InvalidArgument;
            try check_progress_bounds(result, req.buffer.len);
            return self.loop.post_completion_or_retain(self.io, &req.request, result);
        }

        /// Loop-thread transport completion; callbacks stay deferred. Progress is
        /// incremental for `req.buffer`; partial success resubmits only the unsent
        /// suffix unless cancellation was accepted, which settles it terminal.
        pub fn complete_write(self: *Self, req: *WriteRequest, result: errors.Result) errors.Error!void {
            if (self.write_active != req) return error.InvalidArgument;
            if (req.request.load_control_atomic().state != .active) return error.InvalidArgument;
            switch (result) {
                .progress => |progress| {
                    if (progress.amount == 0) return error.InvalidArgument;
                    if (progress.amount > @as(u64, req.buffer.len)) return error.InvalidArgument;
                    std.debug.assert(req.written_bytes <= @as(u64, req.submitted_buffer.len));
                    const next_written = req.written_bytes + progress.amount;
                    if (next_written == @as(u64, req.submitted_buffer.len)) {
                        try self.loop.post_completion_or_retain(self.io, &req.request, .{
                            .progress = .{ .amount = next_written },
                        });
                        req.written_bytes = next_written;
                        req.buffer = req.submitted_buffer;
                        return;
                    }
                    const offset: usize = @intCast(next_written);
                    req.written_bytes = next_written;
                    req.buffer = req.submitted_buffer[offset..];
                    if (self.write_cancel_accepted) {
                        const canceled = failure_result(error.Canceled);
                        try self.loop.post_completion_or_retain(self.io, &req.request, canceled);
                        req.buffer = req.submitted_buffer;
                        return;
                    }
                    self.resubmit_write_suffix(req);
                },
                .failure => {
                    try self.loop.post_completion_or_retain(self.io, &req.request, result);
                    req.buffer = req.submitted_buffer;
                },
            }
        }

        /// Loop-thread transport completion; callbacks stay deferred and request
        /// and handle stay alive until the single terminal callback.
        pub fn complete_shutdown(self: *Self, req: *ShutdownRequest, result: errors.Result) errors.Error!void {
            if (self.shutdown_req != req or !req.started) return error.InvalidArgument;
            if (req.request.load_control_atomic().state != .active) return error.InvalidArgument;
            return self.loop.post_completion_or_retain(self.io, &req.request, result);
        }

        fn check_progress_bounds(result: errors.Result, buffer_len: usize) errors.Error!void {
            switch (result) {
                .progress => |p| if (p.amount > @as(u64, buffer_len)) return error.InvalidArgument,
                .failure => {},
            }
        }

        fn disposition_to_outcome(disposition: CancelDisposition) request.CancelOutcome {
            return switch (disposition) {
                .accepted => .accepted,
                .busy => .busy,
            };
        }

        fn link_write(self: *Self, req: *WriteRequest) void {
            std.debug.assert(!req.linked);
            std.debug.assert(req.queue_prev == null and req.queue_next == null);
            req.linked = true;
            req.queue_prev = self.write_tail;
            req.queue_next = null;
            if (self.write_tail) |tail| {
                std.debug.assert(tail.queue_next == null);
                tail.queue_next = req;
            } else {
                std.debug.assert(self.write_head == null);
                self.write_head = req;
            }
            self.write_tail = req;
            self.write_count += 1;
            std.debug.assert(self.write_count <= self.config.write_queue_max);
        }

        fn unlink_write(self: *Self, req: *WriteRequest) void {
            std.debug.assert(req.linked);
            if (req.queue_prev) |prev| {
                std.debug.assert(prev.queue_next == req);
                prev.queue_next = req.queue_next;
            } else {
                std.debug.assert(self.write_head == req);
                self.write_head = req.queue_next;
            }
            if (req.queue_next) |next| {
                std.debug.assert(next.queue_prev == req);
                next.queue_prev = req.queue_prev;
            } else {
                std.debug.assert(self.write_tail == req);
                self.write_tail = req.queue_prev;
            }
            req.queue_prev = null;
            req.queue_next = null;
            req.linked = false;
            std.debug.assert(self.write_count > 0);
            self.write_count -= 1;
        }

        fn settle_start_failure(self: *Self, raw: *request.Request, start_err: errors.Error) void {
            if (admit.completion_owned(raw)) return;
            self.loop.post_completion_or_retain(self.io, raw, failure_result(start_err)) catch |err| switch (err) {
                error.Canceled, error.Busy, error.InvalidArgument => {},
                // QueueFull is retained by the loop, so no other post error is
                // reachable after an active request's transport start failed.
                else => unreachable,
            };
        }

        fn resubmit_write_suffix(self: *Self, req: *WriteRequest) void {
            Transport.start_write(&self.transport, self, req) catch |start_err| {
                req.buffer = req.submitted_buffer;
                self.settle_start_failure(&req.request, start_err);
            };
        }

        fn pump_writes(self: *Self) void {
            if (self.write_active != null) return;
            while (self.write_head) |head| {
                if (head.request.load_control_atomic().state != .queued) {
                    self.unlink_write(head);
                    continue;
                }
                const outcome = Admission.advance(self, &head.request, .activate, false) catch {
                    if (Admission.settle_stuck_queued(self, &head.request)) {
                        self.unlink_write(head);
                        continue;
                    }
                    return;
                };
                if (outcome == .completion_owned) {
                    self.unlink_write(head);
                    continue;
                }
                self.write_active = head;
                self.write_cancel_accepted = false;
                self.resubmit_write_suffix(head);
                return;
            }
            const sh = self.shutdown_req orelse return;
            if (sh.started) return;
            if (sh.request.load_control_atomic().state != .queued) return;
            const outcome = Admission.advance(self, &sh.request, .activate, false) catch {
                _ = Admission.settle_stuck_queued(self, &sh.request);
                return;
            };
            if (outcome == .completion_owned) return;
            sh.started = true;
            Transport.start_shutdown(&self.transport, self, sh) catch |start_err| {
                self.settle_start_failure(&sh.request, start_err);
            };
        }

        fn failure_result(kind: errors.Error) errors.Result {
            return .{ .failure = .{ .kind = kind } };
        }

        fn prepare_close(h: *handle.Handle) errors.Error!void {
            const stream: *Self = @fieldParentPtr("handle", h);
            if (stream.state_value != .open) return error.Closing;
            // Decide all queued cancels before committing state/links for safe retry.
            var current = stream.write_head;
            while (current) |wr| {
                if (stream.write_active != wr) try Admission.cancel_queued(stream, &wr.request);
                current = wr.queue_next;
            }
            if (stream.shutdown_req) |sh| {
                if (!sh.started) try Admission.cancel_queued(stream, &sh.request);
            }
            stream.state_value = .closing;
            current = stream.write_head;
            while (current) |wr| {
                const next = wr.queue_next;
                if (stream.write_active != wr) stream.unlink_write(wr);
                current = next;
            }
            if (stream.shutdown_req) |sh| {
                if (!sh.started) stream.shutdown_req = null;
            }
        }

        fn dispatch_read_request(req: *request.Request) void {
            const rd: *ReadRequest = @fieldParentPtr("request", req);
            const h = req.handle orelse {
                std.debug.assert(false);
                return;
            };
            const stream: *Self = @fieldParentPtr("handle", h);
            std.debug.assert(stream.read_active == rd);
            stream.read_active = null;
            stream.read_cancel_accepted = false;
            const callback = rd.callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(rd);
        }

        fn dispatch_write_request(req: *request.Request) void {
            const wr: *WriteRequest = @fieldParentPtr("request", req);
            const h = req.handle orelse {
                std.debug.assert(false);
                return;
            };
            const stream: *Self = @fieldParentPtr("handle", h);
            if (stream.write_active == wr) {
                stream.write_active = null;
                stream.write_cancel_accepted = false;
                std.debug.assert(wr.linked);
                stream.unlink_write(wr);
            } else if (wr.linked) {
                stream.unlink_write(wr);
            }
            wr.buffer = wr.submitted_buffer;
            const callback = wr.callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(wr);
            stream.pump_writes();
        }

        fn dispatch_shutdown_request(req: *request.Request) void {
            const sh: *ShutdownRequest = @fieldParentPtr("request", req);
            const h = req.handle orelse {
                std.debug.assert(false);
                return;
            };
            const stream: *Self = @fieldParentPtr("handle", h);
            const was_started = sh.started;
            if (stream.shutdown_req == sh) {
                stream.shutdown_req = null;
                stream.shutdown_cancel_accepted = false;
            }
            if (was_started) stream.write_closed = true;
            const callback = sh.callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(sh);
            stream.pump_writes();
        }

        fn close_transport_once(self: *Self) void {
            if (self.transport_closed) return;
            self.transport_closed = true;
            Transport.close(&self.transport, self);
        }

        fn dispatch_release(h: *handle.Handle) void {
            const stream: *Self = @fieldParentPtr("handle", h);
            stream.close_transport_once();
        }

        fn dispatch_close(h: *handle.Handle) void {
            const stream: *Self = @fieldParentPtr("handle", h);
            std.debug.assert(stream.state_value == .closing);
            stream.close_transport_once();
            stream.state_value = .closed;
            const callback = stream.close_callback orelse {
                std.debug.assert(false);
                return;
            };
            callback(h);
        }

        comptime {
            std.debug.assert(@offsetOf(Self, "handle") == 0);
            std.debug.assert(@offsetOf(ReadRequest, "request") == 0);
            std.debug.assert(@offsetOf(WriteRequest, "request") == 0);
            std.debug.assert(@offsetOf(ShutdownRequest, "request") == 0);
        }
    };
}
