//! libxev loopback TCP echo workload.

const std = @import("std");
const xev = @import("xev");
const common = @import("common.zig");

const bit_cw: u8 = 1;
const bit_cr: u8 = 2;
const bit_sr: u8 = 4;
const bit_sw: u8 = 8;

pub fn run_tcp_echo(io: std.Io, spec: common.Spec, samples: []u64) !common.RunResult {
    const active = common.active_count(spec.handles, spec.iterations, common.max_pairs);
    if (active == 0) return .{ .outcome = .{}, .sample_count = 0 };
    const State = TcpEcho;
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
        slot.listener = try xev.TCP.init(any_addr);
        try slot.listener.bind(any_addr);
        try slot.listener.listen(8);
        slot.listener_ready = true;
        const port = try common.local_ipv4_port(@intCast(slot.listener.fd));
        const server_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        slot.listener.accept(&loop, &slot.accept_c, State.Slot, slot, State.on_accept);
        slot.client = try xev.TCP.init(any_addr);
        slot.client_ready = true;
        slot.client.connect(&loop, &slot.connect_c, server_addr, State.Slot, slot, State.on_connect);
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

const TcpEcho = struct {
    const Self = @This();
    const Slot = struct {
        state: *Self,
        index: usize,
        listener: xev.TCP = undefined,
        client: xev.TCP = undefined,
        server: xev.TCP = undefined,
        listener_ready: bool = false,
        client_ready: bool = false,
        server_ready: bool = false,
        accept_c: xev.Completion = .{},
        connect_c: xev.Completion = .{},
        client_write_c: xev.Completion = .{},
        client_read_c: xev.Completion = .{},
        server_read_c: xev.Completion = .{},
        server_write_c: xev.Completion = .{},
        cancel_cs: [4]xev.Completion = .{ .{}, .{}, .{}, .{} },
        close_listener_c: xev.Completion = .{},
        close_client_c: xev.Completion = .{},
        close_server_c: xev.Completion = .{},
        active_mask: u8 = 0,
        pending_cancels: u8 = 0,
        pending_closes: u8 = 0,
        quota: u32 = 0,
        rounds: u32 = 0,
        client_write_offset: usize = 0,
        client_read_offset: usize = 0,
        server_read_offset: usize = 0,
        server_write_offset: usize = 0,
        round_started_ns: u64 = 0,
        finishing: bool = false,
        closing: bool = false,
        client_buf: [common.max_payload]u8 = undefined,
        server_buf: [common.max_payload]u8 = undefined,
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
        self.cancel_pending(slot);
        self.maybe_close(slot);
    }

    fn cancel_pending(self: *Self, slot: *Slot) void {
        self.submit_cancel(slot, slot.active_mask & bit_cw, bit_cw, &slot.client_write_c);
        self.submit_cancel(slot, slot.active_mask & bit_cr, bit_cr, &slot.client_read_c);
        self.submit_cancel(slot, slot.active_mask & bit_sr, bit_sr, &slot.server_read_c);
        self.submit_cancel(slot, slot.active_mask & bit_sw, bit_sw, &slot.server_write_c);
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
        if (slot.listener_ready) {
            slot.pending_closes += 1;
            slot.listener.close(self.loop, &slot.close_listener_c, Slot, slot, on_close_cb);
        }
        if (slot.client_ready) {
            slot.pending_closes += 1;
            slot.client.close(self.loop, &slot.close_client_c, Slot, slot, on_close_cb);
        }
        if (slot.server_ready) {
            slot.pending_closes += 1;
            slot.server.close(self.loop, &slot.close_server_c, Slot, slot, on_close_cb);
        }
    }

    fn all_done(self: *Self) bool {
        for (self.slots[0..self.active]) |slot| {
            if (!slot.finishing or !slot.closing or slot.pending_closes != 0) return false;
        }
        return true;
    }

    fn start_client_round(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.round_started_ns = common.now_ns(self.io);
        slot.client_write_offset = 0;
        self.start_client_write(slot);
    }

    fn start_client_write(self: *Self, slot: *Slot) void {
        const data = self.payload[slot.client_write_offset..self.payload_len];
        mark_bit(slot, bit_cw);
        slot.client.write(
            self.loop,
            &slot.client_write_c,
            .{ .slice = data },
            Slot,
            slot,
            on_client_write,
        );
    }

    fn start_client_read(self: *Self, slot: *Slot) void {
        const data = slot.client_buf[slot.client_read_offset..self.payload_len];
        mark_bit(slot, bit_cr);
        slot.client.read(
            self.loop,
            &slot.client_read_c,
            .{ .slice = data },
            Slot,
            slot,
            on_client_read,
        );
    }

    fn start_server_read(self: *Self, slot: *Slot) void {
        if (slot.finishing) return;
        slot.server_read_offset = 0;
        mark_bit(slot, bit_sr);
        slot.server.read(
            self.loop,
            &slot.server_read_c,
            .{ .slice = slot.server_buf[0..self.payload_len] },
            Slot,
            slot,
            on_server_read,
        );
    }

    fn start_server_write(self: *Self, slot: *Slot) void {
        slot.server_write_offset = 0;
        mark_bit(slot, bit_sw);
        slot.server.write(
            self.loop,
            &slot.server_write_c,
            .{ .slice = slot.server_buf[0..self.payload_len] },
            Slot,
            slot,
            on_server_write,
        );
    }

    fn on_accept(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        result: xev.AcceptError!xev.TCP,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        const accepted = result catch {
            if (!slot.finishing) self.fail_pair(slot);
            return .disarm;
        };
        if (slot.finishing) return .disarm;
        slot.server = accepted;
        slot.server_ready = true;
        self.start_server_read(slot);
        return .disarm;
    }

    fn on_connect(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
        result: xev.ConnectError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        if (result) |_| {} else |_| {
            if (!slot.finishing) self.fail_pair(slot);
            return .disarm;
        }
        if (slot.finishing) return .disarm;
        self.start_client_round(slot);
        return .disarm;
    }

    fn on_client_write(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_cw);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const written = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (written == 0 or slot.client_write_offset + written > self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        slot.client_write_offset += written;
        if (slot.client_write_offset < self.payload_len) {
            self.start_client_write(slot);
            return .disarm;
        }
        self.bytes += self.payload_len;
        slot.client_read_offset = 0;
        self.start_client_read(slot);
        return .disarm;
    }

    fn on_client_read(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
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
        if (received == 0 or slot.client_read_offset + received > self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        slot.client_read_offset += received;
        self.bytes += received;
        if (slot.client_read_offset < self.payload_len) {
            self.start_client_read(slot);
            return .disarm;
        }
        if (!std.mem.eql(
            u8,
            slot.client_buf[0..self.payload_len],
            self.payload[0..self.payload_len],
        )) {
            self.failures += 1;
        }
        const now = common.now_ns(self.io);
        common.record_sample(
            self.samples,
            &self.sample_count,
            common.elapsed_ns(slot.round_started_ns, now),
        );
        self.completed += 1;
        slot.rounds += 1;
        if (slot.rounds >= slot.quota) {
            self.finish_pair(slot);
            return .disarm;
        }
        self.start_client_round(slot);
        return .disarm;
    }

    fn on_server_read(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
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
        if (received == 0 or slot.server_read_offset + received > self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        slot.server_read_offset += received;
        if (slot.server_read_offset < self.payload_len) {
            const data = slot.server_buf[slot.server_read_offset..self.payload_len];
            mark_bit(slot, bit_sr);
            slot.server.read(
                self.loop,
                &slot.server_read_c,
                .{ .slice = data },
                Slot,
                slot,
                on_server_read,
            );
            return .disarm;
        }
        self.start_server_write(slot);
        return .disarm;
    }

    fn on_server_write(
        ud: ?*Slot,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
        _: xev.WriteBuffer,
        result: xev.WriteError!usize,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        const self = slot.state;
        clear_bit(slot, bit_sw);
        if (slot.finishing) {
            self.maybe_close(slot);
            return .disarm;
        }
        const written = result catch {
            self.fail_pair(slot);
            return .disarm;
        };
        if (written == 0 or slot.server_write_offset + written > self.payload_len) {
            self.fail_pair(slot);
            return .disarm;
        }
        slot.server_write_offset += written;
        if (slot.server_write_offset < self.payload_len) {
            const data = slot.server_buf[slot.server_write_offset..self.payload_len];
            mark_bit(slot, bit_sw);
            slot.server.write(
                self.loop,
                &slot.server_write_c,
                .{ .slice = data },
                Slot,
                slot,
                on_server_write,
            );
            return .disarm;
        }
        self.start_server_read(slot);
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
        _: xev.TCP,
        result: xev.CloseError!void,
    ) xev.CallbackAction {
        const slot = ud orelse return .disarm;
        if (result) |_| {} else |_| slot.state.failures += 1;
        slot.pending_closes -= 1;
        return .disarm;
    }
};
