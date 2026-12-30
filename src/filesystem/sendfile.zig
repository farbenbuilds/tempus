//! Sequential positioned direct sendfile state machine over ring read/write ops.
//!
//! Each read and write is a separate terminal loop op on alternating internal
//! request storage, so the caller request settles exactly once with the written
//! prefix preserved on failure or cancellation. The plan is selected before
//! submission and no chunk falls back or replays after acceptance.

const std = @import("std");
const errors = @import("../core/error.zig");
const request_mod = @import("../core/request.zig");
const admission_mod = @import("admission.zig");

const max_transfer_len: usize = std.math.maxInt(i32);
const max_offset: u64 = std.math.maxInt(i64);

pub const Phase = enum(u8) {
    idle,
    read,
    write,
    done,
};

pub const State = struct {
    phase: Phase = .idle,
    input_offset: u64 = 0,
    output_offset: u64 = 0,
    remaining: u64 = 0,
    request_len: usize = 0,
    chunk_len: usize = 0,
    written: usize = 0,
    use_second: bool = false,
    cancel_requested: bool = false,
    fs_ptr: ?*anyopaque = null,
    active_chunk: ?*request_mod.Request = null,
    chunk_a: request_mod.Request = .{},
    chunk_b: request_mod.Request = .{},
};

fn fail_kind(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

pub fn Driver(comptime Loop: type, comptime Fs: type, comptime Request: type) type {
    return struct {
        const Self = @This();

        pub fn start(fs: *Fs, req: *Request) errors.Error!void {
            const outcome = try admission_mod.submit_and_activate(
                Loop,
                fs.loop,
                fs.executor.io,
                &req.work.request,
                null,
                null,
            );
            if (outcome == .completion_owned) return;
            const st = &req.sendfile;
            st.* = .{
                .phase = .read,
                .input_offset = req.offset,
                .output_offset = req.output_offset,
                .remaining = req.count,
                .fs_ptr = fs,
            };
            if (req.count == 0) {
                st.phase = .done;
                post_outer(fs, req, .{ .progress = .{ .amount = 0 } });
                return;
            }
            st.chunk_a.init_in_place(on_first, req);
            st.chunk_b.init_in_place(on_second, req);
            submit_read(fs, req) catch |err| {
                st.phase = .idle;
                st.active_chunk = null;
                if (try admission_mod.resolve_failure(
                    Loop,
                    fs.loop,
                    fs.executor.io,
                    &req.work.request,
                    err,
                )) return;
                return err;
            };
        }

        pub fn cancel_operation(
            fs: *Fs,
            req: *Request,
            cancel_request: *request_mod.Request,
        ) errors.Error!request_mod.CancelOutcome {
            const target = req.sendfile.active_chunk orelse &req.work.request;
            const outcome = try fs.loop.cancel_operation(fs.executor.io, target, cancel_request);
            if (outcome == .accepted) req.sendfile.cancel_requested = true;
            return outcome;
        }

        fn on_first(raw: *request_mod.Request) void {
            on_chunk(raw);
        }

        fn on_second(raw: *request_mod.Request) void {
            on_chunk(raw);
        }

        fn on_chunk(inner: *request_mod.Request) void {
            const req: *Request = @ptrCast(@alignCast(inner.userdata.?));
            const fs: *Fs = @ptrCast(@alignCast(req.sendfile.fs_ptr.?));
            const st = &req.sendfile;
            const result = inner.result;
            st.active_chunk = null;
            switch (st.phase) {
                .read => handle_read(fs, req, result),
                .write => handle_write(fs, req, result),
                else => {
                    std.debug.assert(false);
                },
            }
        }

        fn next_inner(st: *State) *request_mod.Request {
            const inner = if (st.use_second) &st.chunk_b else &st.chunk_a;
            st.use_second = !st.use_second;
            return inner;
        }

        fn chunk_request_len(req: *const Request) usize {
            const limit: u64 = @intCast(@min(req.scratch.len, max_transfer_len));
            return @intCast(@min(req.sendfile.remaining, limit));
        }

        fn submit_read(fs: *Fs, req: *Request) errors.Error!void {
            const st = &req.sendfile;
            std.debug.assert(st.remaining > 0);
            if (st.input_offset > max_offset) return error.InvalidArgument;
            const fd = req.file.posix_fd() orelse return error.InvalidArgument;
            const want = chunk_request_len(req);
            st.phase = .read;
            st.request_len = want;
            st.chunk_len = 0;
            st.written = 0;
            const inner = next_inner(st);
            const outcome = try admission_mod.submit_and_activate(
                Loop,
                fs.loop,
                fs.executor.io,
                inner,
                null,
                null,
            );
            std.debug.assert(outcome == .admitted);
            fs.loop.submit_read(inner, fd, req.scratch[0..want], st.input_offset) catch |err| {
                const owned = try admission_mod.resolve_failure(
                    Loop,
                    fs.loop,
                    fs.executor.io,
                    inner,
                    err,
                );
                std.debug.assert(!owned);
                return err;
            };
            st.active_chunk = inner;
        }

        fn submit_write(fs: *Fs, req: *Request) errors.Error!void {
            const st = &req.sendfile;
            std.debug.assert(st.written < st.chunk_len);
            if (st.output_offset > max_offset) return error.InvalidArgument;
            const fd = req.output_file.posix_fd() orelse return error.InvalidArgument;
            const pending = req.scratch[st.written..st.chunk_len];
            st.phase = .write;
            st.request_len = pending.len;
            const inner = next_inner(st);
            const outcome = try admission_mod.submit_and_activate(
                Loop,
                fs.loop,
                fs.executor.io,
                inner,
                null,
                null,
            );
            std.debug.assert(outcome == .admitted);
            fs.loop.submit_write(inner, fd, pending, st.output_offset) catch |err| {
                const owned = try admission_mod.resolve_failure(
                    Loop,
                    fs.loop,
                    fs.executor.io,
                    inner,
                    err,
                );
                std.debug.assert(!owned);
                return err;
            };
            st.active_chunk = inner;
        }

        fn handle_read(fs: *Fs, req: *Request, result: errors.Result) void {
            const st = &req.sendfile;
            switch (result) {
                .failure => |failure| post_outer(fs, req, .{ .failure = failure }),
                .progress => |progress| {
                    if (progress.amount > @as(u64, @intCast(st.request_len))) {
                        post_outer(fs, req, fail_kind(error.Os));
                        return;
                    }
                    if (st.cancel_requested) {
                        post_outer(fs, req, fail_kind(error.Canceled));
                        return;
                    }
                    if (progress.amount == 0) {
                        post_outer(fs, req, .{ .progress = .{ .amount = req.transferred() } });
                        return;
                    }
                    const amount: usize = @intCast(progress.amount);
                    st.input_offset = std.math.add(u64, st.input_offset, @intCast(amount)) catch {
                        post_outer(fs, req, fail_kind(error.InvalidArgument));
                        return;
                    };
                    st.remaining -= @as(u64, @intCast(amount));
                    st.chunk_len = amount;
                    st.written = 0;
                    submit_write(fs, req) catch |err| post_outer(fs, req, fail_kind(err));
                },
            }
        }

        fn handle_write(fs: *Fs, req: *Request, result: errors.Result) void {
            const st = &req.sendfile;
            switch (result) {
                .failure => |failure| post_outer(fs, req, .{ .failure = failure }),
                .progress => |progress| {
                    if (progress.amount == 0 or progress.amount > @as(u64, @intCast(st.request_len))) {
                        post_outer(fs, req, fail_kind(error.Os));
                        return;
                    }
                    const amount: usize = @intCast(progress.amount);
                    st.output_offset = std.math.add(
                        u64,
                        st.output_offset,
                        @intCast(amount),
                    ) catch {
                        post_outer(fs, req, fail_kind(error.InvalidArgument));
                        return;
                    };
                    st.written += amount;
                    const total = std.math.add(u64, req.transferred(), @intCast(amount)) catch {
                        post_outer(fs, req, fail_kind(error.InvalidArgument));
                        return;
                    };
                    req.transferred_bytes.store(total);
                    if (st.cancel_requested) {
                        post_outer(fs, req, fail_kind(error.Canceled));
                        return;
                    }
                    if (st.written < st.chunk_len) {
                        submit_write(fs, req) catch |err| post_outer(fs, req, fail_kind(err));
                        return;
                    }
                    if (st.remaining == 0) {
                        post_outer(fs, req, .{ .progress = .{ .amount = total } });
                        return;
                    }
                    submit_read(fs, req) catch |err| post_outer(fs, req, fail_kind(err));
                },
            }
        }

        fn post_outer(fs: *Fs, req: *Request, result: errors.Result) void {
            const st = &req.sendfile;
            st.phase = .done;
            st.active_chunk = null;
            fs.loop.post_completion_or_retain(
                fs.executor.io,
                &req.work.request,
                result,
            ) catch {
                // Invariant: the admitted outer request is active and completion storage is bounded.
                std.debug.assert(false);
            };
        }
    };
}
