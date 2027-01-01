//! Native filesystem-event watcher handles over the loop completion phase.
//!
//! Watchers borrow caller paths, native scratch buffers, and caller-owned event
//! state until stop or close. Callbacks run only on the loop thread in the
//! completions phase, never from poll, a worker, or an inline start/stop call.

const std = @import("std");
const errors = @import("../core/error.zig");
const handle = @import("../core/handle.zig");
const work_mod = @import("../executor/work.zig");
const platform_fs_event = @import("../platform/fs_event.zig");

pub const EventFlags = platform_fs_event.EventFlags;
pub const Event = platform_fs_event.Event;
pub const Options = platform_fs_event.Options;
pub const Capabilities = platform_fs_event.Capabilities;
pub const max_name_len = platform_fs_event.max_name_len;
pub const min_buffer_len = platform_fs_event.min_buffer_len;
pub const capabilities = platform_fs_event.capabilities;
pub const validate_path = platform_fs_event.validate_path;
pub const validate_options = platform_fs_event.validate_options;
pub const validate_buffer = platform_fs_event.validate_buffer;

pub const Status = enum(u8) {
    idle = 0,
    preparing = 1,
    armed = 2,
    ready = 3,
    delivering = 4,
    cancelling = 5,
};

/// Caller-owned filesystem event handle; keep it stable until close callback.
pub const FsEvent = struct {
    const Self = @This();

    handle: handle.Handle align(16) = .{},
    callback: ?Callback = null,
    userdata: ?*anyopaque = null,
    path: []const u8 = &.{},
    buffer: []u8 = &.{},
    options: Options = .{},
    last_event: Event = .{},
    state: Status = .idle,
    native: platform_fs_event.State = .{},
    token: u64 = 0,
    generation: u32 = 0,
    rearm_pending: bool = false,
    rearm_attempts: u32 = 0,
    cancel_retry: bool = false,
    stop_requested: bool = false,
    pending_result_code: i32 = 0,
    pending_flags: u16 = 0,
    pending_failure: ?errors.Failure = null,
    start_work: work_mod.Work = .{},
    name_buffer: [max_name_len]u8 = undefined,

    pub const Callback = *const fn (*Self) void;

    /// Initializes a caller-owned watcher; register and start it on the loop thread.
    pub fn init_in_place(
        self: *Self,
        callback: Callback,
        close_callback: handle.CloseCallback,
        userdata: ?*anyopaque,
    ) void {
        self.* = .{};
        self.handle.init_in_place(.fs_event, close_callback, userdata);
        self.callback = callback;
        self.userdata = userdata;
    }

    pub fn is_active(self: *const Self) bool {
        return self.state != .idle;
    }
};

comptime {
    std.debug.assert(@offsetOf(FsEvent, "handle") == 0);
}
