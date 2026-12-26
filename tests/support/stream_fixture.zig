const std = @import("std");
const tempus = @import("tempus");
const transport_mod = @import("stream_transport.zig");
const FakeStreamTransport = transport_mod.FakeStreamTransport;

/// Builds stream test fixtures specialized to one loop type.
pub fn StreamFixture(comptime Loop: type, comptime Clock: type) type {
    const Stream = tempus.stream.StreamType(Loop, FakeStreamTransport);
    const Handle = tempus.Handle;
    const Phase = tempus.LoopPhase;
    const Result = tempus.Result;
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    return struct {
        pub const StreamType = Stream;
        pub const Config = tempus.StreamConfig;

        pub const Tag = struct {
            rec: *Probe,
            code: u8,
        };

        pub const Probe = struct {
            log: [64]u8 = @splat(0),
            log_len: usize = 0,
            phase: u8 = 255,
            last_callback_phase: u8 = 255,
            close_calls: usize = 0,
            close_phase: u8 = 255,
            transport_close_calls_at_callback: usize = 0,
            transport_state: ?*FakeStreamTransport.State = null,
            read_results: [8]Result = @splat(.{ .progress = .{ .amount = 0 } }),
            read_len: usize = 0,
            read_canceled: [8]bool = @splat(false),
            write_results: [8]Result = @splat(.{ .progress = .{ .amount = 0 } }),
            write_len: usize = 0,
            write_canceled: [8]bool = @splat(false),
            shutdown_results: [8]Result = @splat(.{ .progress = .{ .amount = 0 } }),
            shutdown_len: usize = 0,
            shutdown_canceled: [8]bool = @splat(false),

            pub fn append(self: *Probe, code: u8) void {
                std.debug.assert(self.log_len < self.log.len);
                self.log[self.log_len] = code;
                self.log_len += 1;
            }

            fn phase_hook(context: ?*anyopaque, phase: Phase) void {
                const self: *Probe = @ptrCast(@alignCast(context.?));
                self.phase = @backingInt(phase);
            }

            fn on_read(req: *Stream.ReadRequest) void {
                const tag: *Tag = @ptrCast(@alignCast(req.userdata.?));
                tag.rec.append(tag.code);
                tag.rec.last_callback_phase = tag.rec.phase;
                tag.rec.read_results[tag.rec.read_len] = req.result();
                tag.rec.read_canceled[tag.rec.read_len] = req.is_canceled();
                tag.rec.read_len += 1;
            }

            fn on_write(req: *Stream.WriteRequest) void {
                const tag: *Tag = @ptrCast(@alignCast(req.userdata.?));
                tag.rec.append(tag.code);
                tag.rec.last_callback_phase = tag.rec.phase;
                tag.rec.write_results[tag.rec.write_len] = req.result();
                tag.rec.write_canceled[tag.rec.write_len] = req.is_canceled();
                tag.rec.write_len += 1;
            }

            fn on_shutdown(req: *Stream.ShutdownRequest) void {
                const tag: *Tag = @ptrCast(@alignCast(req.userdata.?));
                tag.rec.append(tag.code);
                tag.rec.last_callback_phase = tag.rec.phase;
                tag.rec.shutdown_results[tag.rec.shutdown_len] = req.result();
                tag.rec.shutdown_canceled[tag.rec.shutdown_len] = req.is_canceled();
                tag.rec.shutdown_len += 1;
            }

            fn on_close(h: *Handle) void {
                const self: *Probe = @ptrCast(@alignCast(h.userdata.?));
                self.close_calls += 1;
                self.close_phase = self.phase;
                if (self.transport_state) |state| self.transport_close_calls_at_callback = state.close_calls;
                self.append('C');
            }

            pub fn expect_log(self: *const Probe, expected: []const u8) !void {
                try std.testing.expectEqualStrings(expected, self.log[0..self.log_len]);
            }
        };

        pub const Fixture = struct {
            clock: Clock = .{},
            rec: Probe = .{},
            transport_state: FakeStreamTransport.State = .{},
            loop: Loop = undefined,
            stream: Stream = undefined,
            loop_ready: bool = false,

            pub fn setup(self: *@This(), config: Config, adopted: bool) !void {
                return self.setup_with_completion_limits(config, adopted, 16, 32);
            }

            pub fn setup_with_completion_limits(
                self: *@This(),
                config: Config,
                adopted: bool,
                completion_capacity_max: u32,
                completion_batch_max: u32,
            ) !void {
                self.* = .{};
                try self.loop.init_in_place(gpa, &self.clock, .{
                    .handle_capacity_max = 8,
                    .completion_capacity_max = completion_capacity_max,
                    .completion_batch_max = completion_batch_max,
                    .phase_hook = Probe.phase_hook,
                    .phase_hook_context = &self.rec,
                });
                self.loop_ready = true;
                self.rec.transport_state = &self.transport_state;
                try self.stream.init_in_place(
                    &self.loop,
                    io,
                    .{ .state = &self.transport_state },
                    config,
                    Probe.on_close,
                    &self.rec,
                );
                try self.stream.start(adopted);
            }

            pub fn drain(self: *@This()) !void {
                var attempts: usize = 0;
                while (self.loop.alive() and attempts < 16) : (attempts += 1) try self.loop.run_now(io);
                try std.testing.expect(!self.loop.alive());
            }

            pub fn teardown(self: *@This()) void {
                if (self.loop_ready) self.loop.deinit(gpa);
                self.loop_ready = false;
            }
        };

        pub fn init_read(req: *Stream.ReadRequest, tag: *Tag) void {
            req.init_in_place(Probe.on_read, tag);
        }

        pub fn init_write(req: *Stream.WriteRequest, tag: *Tag) void {
            req.init_in_place(Probe.on_write, tag);
        }

        pub fn init_shutdown(req: *Stream.ShutdownRequest, tag: *Tag) void {
            req.init_in_place(Probe.on_shutdown, tag);
        }

        pub fn failure(kind: tempus.Error, raw: u32) Result {
            return .{ .failure = .{ .kind = kind, .os = .{ .domain = .posix, .value = raw } } };
        }

        pub fn noop_close(_: *Handle) void {}

        pub fn expect_progress(result: Result, expected: u64) !void {
            switch (result) {
                .progress => |p| try std.testing.expectEqual(expected, p.amount),
                .failure => return error.ExpectedProgress,
            }
        }

        pub fn expect_failure(result: Result, kind: tempus.Error) !?tempus.Failure {
            return switch (result) {
                .failure => |f| blk: {
                    try std.testing.expectEqual(kind, f.kind);
                    break :blk f;
                },
                .progress => error.ExpectedFailure,
            };
        }

        pub const ReentrantWriteCtx = struct {
            stream: *Stream,
            next_req: *Stream.WriteRequest,
            next_buf: []const u8,
            rec: *Probe,
            submit_error: ?tempus.Error = null,

            pub fn on_write(req: *Stream.WriteRequest) void {
                const self: *ReentrantWriteCtx = @ptrCast(@alignCast(req.userdata.?));
                self.rec.append('1');
                self.rec.write_results[self.rec.write_len] = req.result();
                self.rec.write_len += 1;
                self.stream.write(self.next_req, self.next_buf) catch |err| {
                    self.submit_error = err;
                };
            }
        };

        pub const ReadCloseCtx = struct {
            stream: *Stream,
            next_req: *Stream.ReadRequest,
            next_buf: []u8,
            rec: *Probe,
            submit_error: ?tempus.Error = null,
            close_error: ?tempus.Error = null,

            pub fn on_read(req: *Stream.ReadRequest) void {
                const self: *ReadCloseCtx = @ptrCast(@alignCast(req.userdata.?));
                self.rec.append('1');
                self.rec.read_results[self.rec.read_len] = req.result();
                self.rec.read_len += 1;
                self.stream.read(self.next_req, self.next_buf) catch |err| {
                    self.submit_error = err;
                };
                self.stream.close() catch |err| {
                    self.close_error = err;
                };
            }
        };

        pub const CloseWriteCtx = struct {
            stream: *Stream,
            rec: *Probe,
            close_error: ?tempus.Error = null,

            pub fn on_write(req: *Stream.WriteRequest) void {
                const self: *CloseWriteCtx = @ptrCast(@alignCast(req.userdata.?));
                self.rec.append('1');
                self.rec.write_results[self.rec.write_len] = req.result();
                self.rec.write_len += 1;
                self.stream.close() catch |err| {
                    self.close_error = err;
                };
            }
        };
    };
}
