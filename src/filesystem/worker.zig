//! Worker-side filesystem execution moved out of the request lifecycle.
//!
//! Transfers check cooperative cancellation between bounded syscalls without
//! touching caller buffers after return, and publish the written prefix before
//! the completion is posted back to the loop thread.

const std = @import("std");
const errors = @import("../core/error.zig");
const executor_mod = @import("../executor/executor.zig");
const platform_fs = @import("../platform/fs.zig");
const request_mod = @import("../core/request.zig");

pub const TransferState = enum(u8) {
    idle = 0,
    active = 1,
    canceled = 2,
    finishing = 3,
};

/// Portable 64-bit progress published through two tagged 32-bit slots so
/// 32-bit targets keep coherent monotonic progress with bounded waits and a
/// single writer. The committed slot is never written until the next commit
/// invalidates it, so forced writer preemption returns a coherent older value.
pub const Progress = struct {
    version: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    tag0: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    tag1: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    slot0_low: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    slot0_high: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    slot1_low: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    slot1_high: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn store(self: *Progress, value: u64) void {
        const current = self.version.load(.acquire);
        var next = current +% 1;
        if (next == 0) next = 2;
        if ((next & 1) == 0) {
            self.tag0.store(0, .release);
            self.slot0_low.store(@truncate(value), .release);
            self.slot0_high.store(@truncate(value >> 32), .release);
            self.tag0.store(next, .release);
        } else {
            self.tag1.store(0, .release);
            self.slot1_low.store(@truncate(value), .release);
            self.slot1_high.store(@truncate(value >> 32), .release);
            self.tag1.store(next, .release);
        }
        self.version.store(next, .release);
    }

    pub fn load(self: *const Progress) u64 {
        var attempts: usize = 0;
        // Bounded wait for the committed slot; one writer only invalidates the
        // alternate slot while the committed slot stays untouched.
        while (attempts < 64) : (attempts += 1) {
            const version = self.version.load(.acquire);
            if ((version & 1) == 0) {
                if (self.tag0.load(.acquire) != version) continue;
                const low = self.slot0_low.load(.acquire);
                const high = self.slot0_high.load(.acquire);
                if (self.tag0.load(.acquire) != version) continue;
                return (@as(u64, high) << 32) | low;
            }
            if (self.tag1.load(.acquire) != version) continue;
            const low = self.slot1_low.load(.acquire);
            const high = self.slot1_high.load(.acquire);
            if (self.tag1.load(.acquire) != version) continue;
            return (@as(u64, high) << 32) | low;
        }
        // Under sustained writer progress, validate either untouched slot with
        // its tag around the data reads; a torn or invalidated slot is skipped.
        var scans: usize = 0;
        while (scans < 64) : (scans += 1) {
            const first_tag = self.tag0.load(.acquire);
            if (first_tag != 0) {
                const low = self.slot0_low.load(.acquire);
                const high = self.slot0_high.load(.acquire);
                if (self.tag0.load(.acquire) == first_tag) {
                    return (@as(u64, high) << 32) | low;
                }
            }
            const second_tag = self.tag1.load(.acquire);
            if (second_tag != 0) {
                const low = self.slot1_low.load(.acquire);
                const high = self.slot1_high.load(.acquire);
                if (self.tag1.load(.acquire) == second_tag) {
                    return (@as(u64, high) << 32) | low;
                }
            }
        }
        return 0;
    }
};

pub fn worker_cancel_requested(req: anytype) bool {
    if (req.transfer_state.load(.acquire) == @backingInt(TransferState.canceled)) return true;
    if (req.executor_lifecycle) |lifecycle| {
        return lifecycle.load(.acquire) != @backingInt(executor_mod.Lifecycle.running);
    }
    return false;
}

pub fn Probe(comptime Request: type) type {
    return struct {
        pub const Context = struct {
            request: *Request,
            transferred: *u64,
        };

        pub fn check(context: ?*anyopaque) bool {
            const ctx: *Context = @ptrCast(@alignCast(context.?));
            ctx.request.transferred_bytes.store(ctx.transferred.*);
            if (ctx.request.transfer_seam) |seam| seam.notify();
            return worker_cancel_requested(ctx.request);
        }
    };
}

fn fail_kind(kind: errors.Error) errors.Result {
    return .{ .failure = .{ .kind = kind } };
}

pub fn cancel_worker(
    comptime Request: type,
    executor: anytype,
    req: *Request,
) request_mod.CancelOutcome {
    const ctrl = req.work.request.load_control_atomic();
    switch (ctrl.state) {
        .idle => return .not_submitted,
        .submitted, .queued => return executor.cancel_work(&req.work),
        .active => {
            const active = @backingInt(TransferState.active);
            const canceled = @backingInt(TransferState.canceled);
            if (req.transfer_state.cmpxchgStrong(active, canceled, .acq_rel, .acquire) == null) {
                return .accepted;
            }
            if (req.transfer_state.load(.acquire) == canceled) return .accepted;
            return .busy;
        },
        .completing, .callback => return .already_completed,
    }
}

fn finalize_transfer(comptime Request: type, req: *Request, result: errors.Result) errors.Result {
    const finalized: errors.Result = switch (result) {
        .progress => if (worker_cancel_requested(req))
            fail_kind(error.Canceled)
        else
            result,
        .failure => result,
    };
    const active = @backingInt(TransferState.active);
    const finishing = @backingInt(TransferState.finishing);
    if (req.transfer_state.cmpxchgStrong(active, finishing, .acq_rel, .acquire)) |_| {
        return fail_kind(error.Canceled);
    }
    return finalized;
}

pub fn execute(comptime Request: type, req: *Request) errors.Result {
    var transferred: u64 = 0;
    const is_transfer = req.operation == .copyfile or req.operation == .sendfile;
    var context: Probe(Request).Context = .{ .request = req, .transferred = &transferred };
    const cancel: ?platform_fs.CancelCheck = if (is_transfer)
        .{ .context = &context, .is_canceled = Probe(Request).check }
    else
        null;
    const result: errors.Result = switch (req.operation) {
        .open => if (req.file_out) |out|
            platform_fs.open(req.path, req.open_options, out)
        else
            fail_kind(error.InvalidArgument),
        .close => platform_fs.close(req.file),
        .read => platform_fs.read(req.file, req.read_buffer, req.offset),
        .write => platform_fs.write(req.file, req.write_buffer, req.offset),
        .stat => if (req.stat_out) |out|
            platform_fs.stat(req.path, out)
        else
            fail_kind(error.InvalidArgument),
        .access => platform_fs.access(req.path, req.access_options),
        .chmod => platform_fs.chmod(req.path, req.mode),
        .chown => platform_fs.chown(req.path, req.uid, req.gid),
        .utime => platform_fs.utime(req.path, req.timestamps),
        .link => platform_fs.link(req.path, req.new_path),
        .mkdir => platform_fs.mkdir(req.path, req.mode),
        .rename => platform_fs.rename(req.path, req.new_path),
        .unlink => platform_fs.unlink(req.path),
        .readlink => platform_fs.readlink(req.path, req.buffer, &transferred),
        .realpath => platform_fs.realpath(req.path, req.buffer, &transferred),
        .walk => platform_fs.walk(
            req.path,
            req.walk_path_buffer,
            req.walk_entries,
            req.walk_scratch,
            req.walk_options,
            &req.walk_entry_count,
            &req.walk_path_bytes,
        ),
        .copyfile => platform_fs.copyfile_cancellable(
            req.path,
            req.new_path,
            req.scratch,
            req.copy_options,
            &transferred,
            cancel,
        ),
        .sendfile => platform_fs.sendfile_cancellable(
            req.file,
            req.output_file,
            req.offset,
            req.output_offset,
            req.count,
            req.scratch,
            &transferred,
            cancel,
        ),
    };
    req.transferred_bytes.store(transferred);
    if (is_transfer) return finalize_transfer(Request, req, result);
    return result;
}
