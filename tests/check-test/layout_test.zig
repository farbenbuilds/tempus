const std = @import("std");

const implemented_paths = [_][]const u8{
    "src/root.zig",
    "src/core/error.zig",
    "src/core/handle.zig",
    "src/core/request.zig",
    "src/core/completion.zig",
    "src/loop/loop.zig",
    "src/loop/config.zig",
    "src/loop/handles.zig",
    "src/loop/close.zig",
    "src/loop/ops.zig",
    "src/loop/drive.zig",
    "src/loop/snapshot.zig",
    "src/loop/observers_driver.zig",
    "src/loop/poll_rearm.zig",
    "src/loop/async_driver.zig",
    "src/loop/timer.zig",
    "src/loop/observers.zig",
    "src/loop/async.zig",
    "src/executor/executor.zig",
    "src/executor/state.zig",
    "src/executor/work.zig",
    "src/platform/platform.zig",
    "src/platform/contract.zig",
    "src/platform/posix.zig",
    "src/platform/epoll.zig",
    "src/platform/io_uring.zig",
    "src/platform/io_uring/sys.zig",
    "src/platform/io_uring/state.zig",
    "src/platform/io_uring/types.zig",
    "src/platform/io_uring/optional.zig",
    "src/platform/linux.zig",
    "src/platform/kqueue.zig",
    "src/platform/kqueue/types.zig",
    "src/platform/windows.zig",
    "src/platform/windows/sys.zig",
    "src/stream/stream.zig",
    "src/stream/requests.zig",
    "src/stream/admission.zig",
};

const removed_paths = [_][]const u8{
    "src/error.zig",
    "src/handle.zig",
    "src/request.zig",
    "src/completion.zig",
    "src/loop.zig",
    "src/timer.zig",
    "src/async.zig",
    "src/observers.zig",
    "src/executor.zig",
    "src/work.zig",
    "src/platform.zig",
};

fn path_exists(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

test "Layout: implemented sources use subsystem directories" {
    const io = std.testing.io;

    for (implemented_paths) |path| {
        if (!path_exists(io, path)) {
            std.debug.print("missing implemented source path: {s}\n", .{path});
            return error.MissingImplementedSource;
        }
    }

    for (removed_paths) |path| {
        if (path_exists(io, path)) {
            std.debug.print("removed source path still exists: {s}\n", .{path});
            return error.RemovedSourceStillExists;
        }
    }
}
