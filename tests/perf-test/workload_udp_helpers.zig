//! Loopback UDP echo workload over ephemeral 127.0.0.1:0 endpoints.

const std = @import("std");
const tempus = @import("tempus");
const common = @import("workload_helpers.zig");

const max_pairs = common.max_pairs;
const max_payload = common.max_payload;
const Outcome = common.Outcome;
const Spec = common.Spec;

pub fn run_udp_exchange(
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
    const State = UdpExchange(Loop);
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

fn UdpExchange(comptime Loop: type) type {
    const Socket = tempus.UdpSocketType(Loop);
    return struct {
        const Self = @This();
        const Slot = struct {
            owner: *Self,
            index: usize,
            server: Socket = undefined,
            client: Socket = undefined,
            client_send_reqs: [2]tempus.UdpSendRequest = undefined,
            client_send_index: u1 = 0,
            server_recv_req: tempus.UdpReceiveRequest = undefined,
            server_send_req: tempus.UdpSendRequest = undefined,
            client_recv_reqs: [2]tempus.UdpReceiveRequest = undefined,
            client_recv_index: u1 = 0,
            client_buf: [max_payload]u8 = undefined,
            server_buf: [max_payload]u8 = undefined,
            server_ep: tempus.UdpEndpoint = .{},
            client_ep: tempus.UdpEndpoint = .{},
            quota: u32 = 0,
            rounds: u32 = 0,
            finishing: bool = false,
            failed: bool = false,
            server_ready: bool = false,
            client_ready: bool = false,
            server_recv_pending: bool = false,
            server_send_pending: bool = false,
            client_recv_pending: bool = false,
            client_send_pending: bool = false,
            send_needed: bool = false,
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
                if (slot.server_ready) common.close_quiet(Loop, self.loop, &slot.server.handle, &self.failures);
                if (slot.client_ready) common.close_quiet(Loop, self.loop, &slot.client.handle, &self.failures);
            }
        }

        fn finish_pair(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            slot.finishing = true;
            self.progress += 1;
            if (slot.server_ready) common.close_quiet(Loop, self.loop, &slot.server.handle, &self.failures);
            if (slot.client_ready) common.close_quiet(Loop, self.loop, &slot.client.handle, &self.failures);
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
            slot.server_recv_req.init_in_place(Self.on_server_recv, slot);
            slot.server_send_req.init_in_place(Self.on_server_send, slot);
            for (0..2) |which| {
                slot.client_recv_reqs[which].init_in_place(Self.on_client_recv, slot);
                slot.client_send_reqs[which].init_in_place(Self.on_client_send, slot);
            }
            try slot.server.init_in_place(self.loop, self.io, .{}, Self.on_close, slot);
            slot.server_ready = true;
            try slot.server.bind(tempus.UdpEndpoint.loopback(0));
            slot.server_ep = try slot.server.local_endpoint();
            try slot.client.init_in_place(self.loop, self.io, .{}, Self.on_close, slot);
            slot.client_ready = true;
            try slot.client.bind(tempus.UdpEndpoint.loopback(0));
            slot.client_ep = try slot.client.local_endpoint();
            self.start_server(slot);
            self.start_client_round(slot);
        }

        fn start_server(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            if (slot.server_recv_pending or slot.server_send_pending) return;
            slot.server.receive(
                &slot.server_recv_req,
                slot.server_buf[0..self.payload_len],
            ) catch {
                self.pair_fail(slot);
                return;
            };
            slot.server_recv_pending = true;
        }

        fn start_client_round(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            slot.send_needed = true;
            if (self.samples.len > 0) slot.round_started_ns = common.now_ns(self.io);
            self.pump_client(slot);
        }

        fn pump_client(self: *Self, slot: *Slot) void {
            if (slot.finishing) return;
            if (!slot.client_recv_pending) {
                const which = slot.client_recv_index;
                slot.client.receive(
                    &slot.client_recv_reqs[which],
                    slot.client_buf[0..self.payload_len],
                ) catch {
                    self.pair_fail(slot);
                    return;
                };
                slot.client_recv_index ^= 1;
                slot.client_recv_pending = true;
            }
            if (!slot.send_needed or slot.client_send_pending) return;
            const which = slot.client_send_index;
            slot.client.send(
                &slot.client_send_reqs[which],
                self.payload[0..self.payload_len],
                slot.server_ep,
            ) catch {
                self.pair_fail(slot);
                return;
            };
            slot.client_send_index ^= 1;
            slot.send_needed = false;
            slot.client_send_pending = true;
        }

        fn on_close(h: *tempus.Handle) void {
            const slot: *Slot = @ptrCast(@alignCast(h.userdata.?));
            slot.owner.progress += 1;
        }

        fn on_client_send(req: *tempus.UdpSendRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            slot.client_send_pending = false;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    self.progress += 1;
                    self.pump_client(slot);
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_client_recv(req: *tempus.UdpReceiveRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            slot.client_recv_pending = false;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    if (!std.mem.eql(
                        u8,
                        slot.client_buf[0..self.payload_len],
                        self.payload[0..self.payload_len],
                    )) {
                        self.failures += 1;
                    }
                    self.bytes += progress.amount;
                    self.completed += 1;
                    slot.rounds += 1;
                    self.progress += 1;
                    if (self.samples.len > 0) {
                        const now = common.now_ns(self.io);
                        common.record_sample(
                            self.samples,
                            &self.sample_index,
                            common.elapsed_ns(slot.round_started_ns, now),
                        );
                    }
                    if (slot.rounds >= slot.quota) {
                        self.finish_pair(slot);
                        return;
                    }
                    self.start_client_round(slot);
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_server_recv(req: *tempus.UdpReceiveRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            slot.server_recv_pending = false;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    self.bytes += progress.amount;
                    self.progress += 1;
                    const received: usize = @intCast(progress.amount);
                    slot.server.send(
                        &slot.server_send_req,
                        slot.server_buf[0..received],
                        slot.client_ep,
                    ) catch {
                        self.pair_fail(slot);
                        return;
                    };
                    slot.server_send_pending = true;
                },
                .failure => self.pair_fail(slot),
            }
        }

        fn on_server_send(req: *tempus.UdpSendRequest) void {
            const slot: *Slot = @ptrCast(@alignCast(req.userdata.?));
            const self = slot.owner;
            if (slot.finishing) return;
            slot.server_send_pending = false;
            switch (req.result()) {
                .progress => |progress| {
                    if (progress.amount != @as(u64, self.payload_len)) {
                        self.pair_fail(slot);
                        return;
                    }
                    self.progress += 1;
                    self.start_server(slot);
                },
                .failure => self.pair_fail(slot),
            }
        }
    };
}
