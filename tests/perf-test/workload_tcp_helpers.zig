//! Loopback TCP echo workload over ephemeral 127.0.0.1:0 endpoints.

const std = @import("std");
const tempus = @import("tempus");
const common = @import("workload_helpers.zig");

const max_pairs = common.max_pairs;
const max_payload = common.max_payload;
const Outcome = common.Outcome;
const Spec = common.Spec;

pub fn run_tcp_echo(
    comptime Loop: type,
    loop: *Loop,
    io: std.Io,
    spec: Spec,
    samples: []u64,
) tempus.Error!Outcome {
    if (spec.handles == 0 or spec.handles > max_pairs) return error.InvalidArgument;
    if (spec.payload_len == 0 or spec.payload_len > max_payload) return error.InvalidArgument;
    const active = common.active_count(spec.handles, spec.iterations, max_pairs);
    if (active == 0) return common.outcome_for(Loop, loop, 0, 0, 0);
    const State = TcpEcho(Loop);
    var state: State = .{
        .loop = loop,
        .io = io,
        .samples = samples,
        .active = active,
        .total = spec.iterations,
        .payload_len = spec.payload_len,
    };
    common.fill_payload(state.payload[0..spec.payload_len], spec.seed);
    errdefer {
        state.close_all();
        common.drain_quiet(Loop, loop, io);
    }
    for (0..active) |index| try state.setup_pair(index);
    try common.drive_bounded(Loop, State, loop, io, &state, common.timeout_ns);
    return common.outcome_for(Loop, loop, state.completed, state.bytes, state.failures);
}

fn TcpEcho(comptime Loop: type) type {
    const Listener = tempus.TcpListenerType(Loop);
    const Stream = tempus.TcpStreamType(Loop);
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            listener: Listener = undefined,
            client: Stream = undefined,
            server: Stream = undefined,
            accept_req: tempus.TcpAcceptRequest = undefined,
            connect_req: tempus.TcpConnectRequest = undefined,
            client_write_req: Stream.WriteRequest = undefined,
            client_read_req: Stream.ReadRequest = undefined,
            server_read_req: Stream.ReadRequest = undefined,
            server_write_req: Stream.WriteRequest = undefined,
            client_buf: [max_payload]u8 = undefined,
            server_buf: [max_payload]u8 = undefined,
            client_read_len: usize = 0,
            server_read_len: usize = 0,
            quota: u32 = 0,
            rounds: u32 = 0,
            finishing: bool = false,
            failed: bool = false,
            listener_ready: bool = false,
            client_ready: bool = false,
            server_ready: bool = false,
            round_started_ns: u64 = 0,
        };

        loop: *Loop,
        io: std.Io,
        samples: []u64,
        sample_index: usize = 0,
        active: usize,
        total: u64,
        completed: u64 = 0,
        bytes: u64 = 0,
        failures: u64 = 0,
        progress: u64 = 0,
        attempted: usize = 0,
        payload_len: usize,
        payload: [max_payload]u8 = undefined,
        slots: [max_pairs]Slot = undefined,

        pub fn progress_count(self: *const Self) u64 {
            return self.progress;
        }

        fn all_finished(self: *const Self) bool {
            for (self.slots[0..self.active]) |slot| {
                if (!slot.finishing) return false;
            }
            return true;
        }

        pub fn done(self: *const Self) bool {
            return self.all_finished() and !self.loop.alive();
        }

        fn close_all(self: *Self) void {
            for (self.slots[0..self.attempted]) |*slot| {
                if (slot.listener_ready) common.close_quiet(Loop, self.loop, &slot.listener.handle, &self.failures);
                if (slot.client_ready) common.close_quiet(Loop, self.loop, &slot.client.core.handle, &self.failures);
                if (slot.server_ready) common.close_quiet(Loop, self.loop, &slot.server.core.handle, &self.failures);
            }
        }

        fn finish_pair(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            slot.finishing = true;
            self.progress += 1;
            if (slot.listener_ready) common.close_quiet(Loop, self.loop, &slot.listener.handle, &self.failures);
            if (slot.client_ready) common.close_quiet(Loop, self.loop, &slot.client.core.handle, &self.failures);
            if (slot.server_ready) common.close_quiet(Loop, self.loop, &slot.server.core.handle, &self.failures);
        }

        fn pair_fail(self: *Self, slot: *Slot) void {
            if (slot.failed) return;
            slot.failed = true;
            self.failures += 1;
            self.progress += 1;
            self.finish_pair(slot);
        }

        fn setup_pair(self: *Self, index: usize) tempus.Error!void {
            const slot = &self.slots[index];
            slot.* = .{
                .owner = self,
                .index = index,
                .quota = common.quota_for(index, self.active, @intCast(self.total)),
            };
            self.attempted = index + 1;
            slot.accept_req.init_in_place(Self.on_accept, slot);
            slot.connect_req.init_in_place(Self.on_connect, slot);
            slot.client_write_req.init_in_place(Self.on_client_write, slot);
            slot.client_read_req.init_in_place(Self.on_client_read, slot);
            slot.server_read_req.init_in_place(Self.on_server_read, slot);
            slot.server_write_req.init_in_place(Self.on_server_write, slot);
            try slot.listener.init_in_place(self.loop, self.io, .{ .accept_queue_max = 4 }, Self.on_close, slot);
            slot.listener_ready = true;
            try slot.listener.listen(tempus.TcpEndpoint.loopback(0), 8);
            const bound = try slot.listener.local_endpoint();
            try slot.listener.accept(&slot.accept_req);
            try slot.client.init_in_place(self.loop, self.io, .{}, Self.on_close, slot);
            slot.client_ready = true;
            try slot.client.start(false);
            try slot.client.connect(&slot.connect_req, bound);
        }

        fn start_client_round(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            if (self.samples.len > 0) slot.round_started_ns = common.now_ns(self.io);
            slot.client.write(
                &slot.client_write_req,
                self.payload[0..self.payload_len],
            ) catch {
                self.pair_fail(slot);
            };
        }

        fn record_round(self: *Self, slot: *Slot) void {
            if (self.samples.len > 0) {
                const now = common.now_ns(self.io);
                common.record_sample(
                    self.samples,
                    &self.sample_index,
                    common.elapsed_ns(slot.round_started_ns, now),
                );
            }
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            slot.owner.progress += 1;
        }

        fn on_accept(req: *tempus.TcpAcceptRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) {
                req.close_socket();
                return;
            }
            switch (req.result()) {
                .progress => {
                    var sock = req.take_socket() catch {
                        self.pair_fail(slot);
                        return;
                    };
                    slot.server.init_adopted_in_place(
                        self.loop,
                        self.io,
                        sock,
                        .{},
                        Self.on_close,
                        slot,
                    ) catch {
                        sock.close();
                        self.pair_fail(slot);
                        return;
                    };
                    slot.server_ready = true;
                    slot.server.start(true) catch {
                        self.pair_fail(slot);
                        return;
                    };
                    self.progress += 1;
                    slot.server.read(
                        &slot.server_read_req,
                        slot.server_buf[0..self.payload_len],
                    ) catch {
                        self.pair_fail(slot);
                    };
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_connect(req: *tempus.TcpConnectRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            switch (req.result()) {
                .progress => {
                    self.progress += 1;
                    self.start_client_round(slot);
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_client_write(req: *Stream.WriteRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    self.bytes += progress.amount;
                    self.progress += 1;
                    slot.client.read(
                        &slot.client_read_req,
                        slot.client_buf[0..self.payload_len],
                    ) catch {
                        self.pair_fail(slot);
                    };
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_client_read(req: *Stream.ReadRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            switch (req.result()) {
                .progress => |progress| {
                    const remaining = self.payload_len - slot.client_read_len;
                    const amount: usize = @intCast(progress.amount);
                    if (amount == 0 or amount > remaining) {
                        self.pair_fail(slot);
                        return;
                    }
                    slot.client_read_len += amount;
                    self.bytes += progress.amount;
                    if (slot.client_read_len < self.payload_len) {
                        slot.client.read(
                            &slot.client_read_req,
                            slot.client_buf[slot.client_read_len..self.payload_len],
                        ) catch {
                            self.pair_fail(slot);
                        };
                        return;
                    }
                    slot.client_read_len = 0;
                    if (!std.mem.eql(
                        u8,
                        slot.client_buf[0..self.payload_len],
                        self.payload[0..self.payload_len],
                    )) {
                        self.failures += 1;
                    }
                    self.completed += 1;
                    slot.rounds += 1;
                    self.progress += 1;
                    self.record_round(slot);
                    if (slot.rounds >= slot.quota) {
                        self.finish_pair(slot);
                        return;
                    }
                    self.start_client_round(slot);
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_server_read(req: *Stream.ReadRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            switch (req.result()) {
                .progress => |progress| {
                    const remaining = self.payload_len - slot.server_read_len;
                    const amount: usize = @intCast(progress.amount);
                    if (amount == 0 or amount > remaining) {
                        self.pair_fail(slot);
                        return;
                    }
                    slot.server_read_len += amount;
                    if (slot.server_read_len < self.payload_len) {
                        slot.server.read(
                            &slot.server_read_req,
                            slot.server_buf[slot.server_read_len..self.payload_len],
                        ) catch {
                            self.pair_fail(slot);
                        };
                        return;
                    }
                    slot.server_read_len = 0;
                    self.progress += 1;
                    slot.server.write(
                        &slot.server_write_req,
                        slot.server_buf[0..self.payload_len],
                    ) catch {
                        self.pair_fail(slot);
                    };
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_server_write(req: *Stream.WriteRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    self.progress += 1;
                    slot.server.read(
                        &slot.server_read_req,
                        slot.server_buf[0..self.payload_len],
                    ) catch {
                        self.pair_fail(slot);
                    };
                },
                .failure => self.pair_fail(slot),
            }
        }
    };
}
