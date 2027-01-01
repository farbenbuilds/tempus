//! libxev loopback UDP exchange workload.

const std = @import("std");
const xev = @import("xev");
const common = @import("common.zig");

const bit_sr: u8 = 1;
const bit_ss: u8 = 2;
const bit_cr: u8 = 4;
const bit_cs: u8 = 8;

pub fn run_udp_exchange(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = UdpExchange;
    var loop = try xev.Loop.init(.{});
    defer loop.deinit();
    var state: State = .{
        .loop = &loop,
        .io = io,
        .samples = samples,
        .active = active,
        .payload_len = spec.payload_len,
    };
    common.fill_payload(state.payload[0..spec.payload_len], spec.seed);
    const any_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    for (0..active) |index| {
        const slot = &state.slots[index];
        slot.* = .{
            .state = &state,
            .index = index,
            .quota = common.quota_for(index, active, spec.iterations),
        };
        slot.server = try xev.UDP.init(any_addr);
        try slot.server.bind(any_addr);
        const server_port = try common.local_ipv4_port(@intCast(slot.server.fd));
        slot.server_addr = .{ .ip4 = .loopback(server_port) };
        slot.server_ready = true;
        slot.client = try xev.UDP.init(any_addr);
        try slot.client.bind(any_addr);
        const client_port = try common.local_ipv4_port(@intCast(slot.client.fd));
        slot.client_addr = .{ .ip4 = .loopback(client_port) };
        slot.client_ready = true;
        State.start_server(slot);
        State.start_client_round(slot);
    }
    const start_ns = common.now_ns(io);
    var steps: usize = 0;
    while (!state.all_done()) {
        try loop.run(.no_wait);
        steps += 1;
        if (steps % 64 == 0) {
            if (common.deadline_exceeded(start_ns, io)) return error.Timeout;
            common.yield_best_effort();
        }
    }
    return .{
        .outcome = .{
            .completed = state.completed,
            .bytes = state.bytes,
            .failures = state.failures,
        },
        .sample_count = state.sample_count,
    };
}

const UdpExchange = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        server: xev.UDP = undefined,
        client: xev.UDP = undefined,
        server_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },
        client_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },
        server_ready: bool = false,
        client_ready: bool = false,
        server_recv_c: xev.Completion = .{},
        server_send_c: xev.Completion = .{},
        client_recv_c: xev.Completion = .{},
        client_send_c: xev.Completion = .{},
        server_recv_state: xev.UDP.State = undefined,
        server_send_state: xev.UDP.State = undefined,
        client_recv_state: xev.UDP.State = undefined,
        client_send_state: xev.UDP.State = undefined,
        cancel_cs: [4]xev.Completion = .{ .{}, .{}, .{}, .{} },
        close_server_c: xev.Completion = .{},
        close_client_c: xev.Completion = .{},
        active_mask: u8 = 0,
        pending_cancels: u8 = 0,
        pending_closes: u8 = 0,
        quota: u32 = 0,
        rounds: u32 = 0,
        round_started_ns: u64 = 0,
        send_needed: bool = false,
        finishing: bool = false,
        closing: bool = false,
        server_buf: [common.max_payload]u8 = undefined,
        client_buf: [common.max_payload]u8 = undefined,
    };

    loop: *xev.Loop,
    io: std.Io,
    samples: []u64,
    sample_count: usize = 0,
    active: usize,
    completed: u64 = 0,
    bytes: u64 = 0,
    failures: u64 = 0,
    payload_len: usize,
    payload: [common.max_payload]u8 = undefined,
    slots: [common.max_pairs]Slot = undefined,

    fn mark_bit(slot: *Slot, bit: u8) void {
        slot.active_mask |= bit;
    }

    fn clear_bit(slot: *Slot, bit: u8) void {
        slot.active_mask &= ~bit;
    }

    fn fail_pair(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        self.failures += 1;
        self.finish_pair(slot);
    }

    fn finish_pair(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.finishing = true;
        self.submit_cancel(slot, slot.active_mask & bit_sr, bit_sr, &slot.server_recv_c);
        self.submit_cancel(slot, slot.active_mask & bit_ss, bit_ss, &slot.server_send_c);
        self.submit_cancel(slot, slot.active_mask & bit_cr, bit_cr, &slot.client_recv_c);
        self.submit_cancel(slot, slot.active_mask & bit_cs, bit_cs, &slot.client_send_c);
        self.maybe_close(slot);
    }

    fn submit_cancel(self: *Self, slot: *Slot, masked: u8, bit: u8, target: *xev.Completion) void {
        if (masked == 0) return;
        const index: usize = @intCast(@ctz(bit));
        slot.cancel_cs[index] = .{
            .op = .{ .cancel = .{ .c = target } },
            .userdata = slot,
            .callback = on_cancel_cb,
        };
        slot.pending_cancels += 1;
        self.loop.add(&slot.cancel_cs[index]);
    }

    fn maybe_close(self: *Self, slot: *Slot) void {
        if (!slot.finishing or slot.closing) return;
        if (slot.active_mask != 0 or slot.pending_cancels != 0) return;
        slot.closing = true;
        if (slot.server_ready) {
            slot.pending_closes += 1;
            slot.server.close(self.loop, &slot.close_server_c, Slot, slot, on_close_cb);
        }
        if (slot.client_ready) {
            slot.pending_closes += 1;
            slot.client.close(self.loop, &slot.close_client_c, Slot, slot, on_close_cb);
        }
    }

    fn all_done(self: *Self) bool {
        for (self.slots[0..self.active]) |slot| {
            if (!slot.finishing or !slot.closing or slot.pending_closes != 0) return false;
        }
        return true;
    }

    fn start_server(slot: *Slot) void {
        const self = slot.state;
        if (slot.finishing) return;
        if ((slot.active_mask & (bit_sr | bit_ss)) != 0) return;
        mark_bit(slot, bit_sr);
        slot.server.read(
            self.loop,
            &slot.server_recv_c,
            &slot.server_recv_state,
            .{ .slice = slot.server_buf[0..self.payload_len] },
            Slot,
            slot,
            on_server_recv,
        );
    }

    fn start_client_round(slot: *Slot) void {
        const self = slot.state;
        if (slot.finishing) return;
        slot.send_needed = true;
        slot.round_started_ns = common.now_ns(self.io);
        pump_client(slot);
    }

    fn pump_client(slot: *Slot) void {
        const self = slot.state;
        if (slot.finishing) return;
        if ((slot.active_mask & bit_cr) == 0) {
            mark_bit(slot, bit_cr);
            slot.client.read(
                self.loop,
                &slot.client_recv_c,
                &slot.client_recv_state,
                .{ .slice = slot.client_buf[0..self.payload_len] },
                Slot,
                slot,
                on_client_recv,
            );
        }
        if (!slot.send_needed or (slot.active_mask & bit_cs) != 0) return;
        mark_bit(slot, bit_cs);
        slot.client.write(
            self.loop,
            &slot.client_send_c,
            &slot.client_send_state,
            slot.server_addr,
            .{ .slice = self.payload[0..self.payload_len] },
            Slot,
            slot,
            on_client_send,
        );
        slot.send_needed = false;
    }

    fn on_server_recv(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: *xev.UDP.State,
        _: std.Io.net.IpAddress,
        _: xev.UDP,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_sr);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const received = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (received != self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        self.bytes += received;
        mark_bit(slot, bit_ss);
        slot.server.write(
            self.loop,
            &slot.server_send_c,
            &slot.server_send_state,
            slot.client_addr,
            .{ .slice = slot.server_buf[0..received] },
            Slot,
            slot,
            on_server_send,
        );
        return .disarm;
    }

    fn on_server_send(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: *xev.UDP.State,
        _: xev.UDP,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_ss);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const written = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (written != self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        start_server(slot);
        return .disarm;
    }

    fn on_client_send(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: *xev.UDP.State,
        _: xev.UDP,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_cs);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const written = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (written != self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        pump_client(slot);
        return .disarm;
    }

    fn on_client_recv(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: *xev.UDP.State,
        _: std.Io.net.IpAddress,
        _: xev.UDP,
        _: xev.ReadBuffer,
        result: xev.ReadError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_cr);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const received = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (received != self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        if (!std.mem.eql(
            u8,
            slot.client_buf[0..self.payload_len],
            self.payload[0..self.payload_len],
        )) {
            self.failures += 1;
        }
        self.bytes += received;
        self.completed += 1;
        slot.rounds += 1;
        const now = common.now_ns(self.io);
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.round_started_ns, now),
        );
        if (slot.rounds >= slot.quota) {
            self.finish_pair(slot);
            return .disarm;
        }
        start_client_round(slot);
        return .disarm;
    }

    fn on_cancel_cb(
        ud: ?*anyopaque,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.Result,
    ) xev.CallbackAction {
        const slot: *Slot = @ptrCast(@alignCast(ud orelse return .disarm));
        if (result.cancel) |_| {} else |err| {
            // A cancel racing a completed op reports NotFound; count the rest.
            if (err != error.NotFound) slot.state.failures += 1;
        }
        slot.pending_cancels -= 1;
        slot.state.maybe_close(slot);
        return .disarm;
    }

    fn on_close_cb(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.UDP,
        result: xev.CloseError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        if (result) |_| {} else |_| slot.state.failures += 1;
        slot.pending_closes -= 1;
        return .disarm;
    }
};
