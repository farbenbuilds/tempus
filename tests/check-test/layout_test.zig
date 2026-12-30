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
    "src/loop/stream_driver.zig",
    "src/loop/fs_event_driver.zig",
    "src/loop/fs_event_driver/token.zig",
    "src/loop/stream_driver/types.zig",
    "src/loop/stream_driver/pipe.zig",
    "src/loop/stream_driver/attach.zig",
    "src/loop/timer.zig",
    "src/loop/observers.zig",
    "src/loop/async.zig",
    "src/executor/executor.zig",
    "src/executor/state.zig",
    "src/executor/work.zig",
    "src/filesystem/fs.zig",
    "src/filesystem/sendfile.zig",
    "src/filesystem/worker.zig",
    "src/filesystem/fs_event.zig",
    "src/filesystem/admission.zig",
    "src/platform/platform.zig",
    "src/platform/contract.zig",
    "src/platform/posix.zig",
    "src/platform/posix/net.zig",
    "src/platform/fs.zig",
    "src/platform/fs_event.zig",
    "src/platform/fs_event/types.zig",
    "src/platform/fs_event/linux.zig",
    "src/platform/fs_event/kqueue.zig",
    "src/platform/fs_event/windows.zig",
    "src/platform/fs/types.zig",
    "src/platform/fs/transfer.zig",
    "src/platform/fs/posix.zig",
    "src/platform/fs/posix/common.zig",
    "src/platform/fs/posix/path.zig",
    "src/platform/fs/posix/tree.zig",
    "src/platform/fs/posix/transfer.zig",
    "src/platform/fs/windows.zig",
    "src/platform/fs/windows/common.zig",
    "src/platform/fs/windows/path.zig",
    "src/platform/fs/windows/tree.zig",
    "src/platform/fs/windows/transfer.zig",
    "src/platform/fs/windows/nt_path.zig",
    "src/platform/dns.zig",
    "src/platform/dns/types.zig",
    "src/platform/dns/posix.zig",
    "src/platform/dns/windows.zig",
    "src/platform/random.zig",
    "src/platform/socket.zig",
    "src/platform/datagram.zig",
    "src/platform/pipe.zig",
    "src/platform/tty.zig",
    "src/platform/epoll.zig",
    "src/platform/io_uring.zig",
    "src/platform/io_uring/sys.zig",
    "src/platform/io_uring/datagram.zig",
    "src/platform/io_uring/state.zig",
    "src/platform/io_uring/types.zig",
    "src/platform/io_uring/optional.zig",
    "src/platform/linux.zig",
    "src/platform/kqueue.zig",
    "src/platform/kqueue/types.zig",
    "src/platform/windows.zig",
    "src/platform/windows/sys.zig",
    "src/platform/windows/net.zig",
    "src/platform/windows/winsock_startup.zig",
    "src/platform/windows/datagram.zig",
    "src/platform/windows/pipe.zig",
    "src/platform/windows/stream.zig",
    "src/stream/stream.zig",
    "src/stream/requests.zig",
    "src/stream/admission.zig",
    "src/stream/pipe.zig",
    "src/stream/tty.zig",
    "src/network/tcp/listener.zig",
    "src/network/tcp/requests.zig",
    "src/network/tcp/tcp.zig",
    "src/network/tcp/transport.zig",
    "src/network/udp/udp.zig",
    "src/network/udp/requests.zig",
    "src/network/dns.zig",
    "src/random/random.zig",
};

const implemented_test_paths = [_][]const u8{
    "tests/fs-test/fs_test.zig",
    "tests/fs-test/fs_admission_test.zig",
    "tests/fs-test/fs_event_test.zig",
    "tests/fs-test/fs_event_hardening_test.zig",
    "tests/fs-test/fs_event_live_cases.zig",
    "tests/fs-test/fs_plan_test.zig",
    "tests/platform-test/iocp_fs_event_test.zig",
    "tests/platform-test/kqueue_fs_event_test.zig",
    "tests/platform-test/fs_event_kqueue_cases.zig",
    "tests/platform-test/fs_event_windows_cases.zig",
    "tests/platform-test/fs_event_windows_protocol_cases.zig",
    "tests/fs-test/fs_tree_test.zig",
    "tests/fs-test/tree_hardening_test.zig",
    "tests/fs-test/copy_test.zig",
    "tests/fs-test/copy_hardening_test.zig",
    "tests/fs-test/copy_fixture.zig",
    "tests/fs-test/direct_cases.zig",
    "tests/fs-test/live_cases.zig",
    "tests/fs-test/fs_poll_test.zig",
    "tests/fs-test/fs_poll_update_test.zig",
    "tests/stream-test/stream_test.zig",
    "tests/stream-test/cancel_race_test.zig",
    "tests/stream-test/write_progress_test.zig",
    "tests/support/stream_transport.zig",
    "tests/support/stream_fixture.zig",
    "tests/tcp-test/accept_queue_test.zig",
    "tests/tcp-test/tcp_refusal_test.zig",
    "tests/tcp-test/tcp_test.zig",
    "tests/tcp-test/stream_capability_test.zig",
    "tests/tcp-test/stream_fallback_test.zig",
    "tests/tcp-test/stream_teardown_test.zig",
    "tests/tcp-test/token_routing_test.zig",
    "tests/udp-test/udp_test.zig",
    "tests/udp-test/udp_deterministic_test.zig",
    "tests/udp-test/udp_deterministic_lifecycle_test.zig",
    "tests/udp-test/udp_ring_capability_test.zig",
    "tests/dns-test/dns_test.zig",
    "tests/dns-test/dns_lifecycle_test.zig",
    "tests/dns-test/dns_platform_test.zig",
    "tests/random-test/random_test.zig",
    "tests/check-test/m11_surface_test.zig",
    "tests/pipe-test/pipe_test.zig",
    "tests/pipe-test/readiness_test.zig",
    "tests/pipe-test/sigpipe_test.zig",
    "tests/tty-test/tty_test.zig",
    "tests/platform-test/iocp_pipe_test.zig",
    "tests/platform-test/socket_test.zig",
    "tests/platform-test/iocp_stream_test.zig",
    "tests/platform-test/iocp_udp_test.zig",
    "tests/support/fake_stream_backend.zig",
    "tests/support/socket_pair.zig",
    "tests/support/stream_stubs.zig",
    "tests/support/fs_event_backend.zig",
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
    "src/loop/stream_driver_types.zig",
    "src/network/tcp.zig",
    "src/network/tcp_listener.zig",
    "src/network/tcp_requests.zig",
    "src/network/tcp_transport.zig",
    "src/network/udp.zig",
    "src/platform/posix_net.zig",
    "src/platform/fs/nt_path.zig",
    "src/platform/fs/posix_common.zig",
    "src/platform/fs/posix_path.zig",
    "src/platform/fs/posix_tree.zig",
    "src/platform/fs/posix_transfer.zig",
    "src/platform/fs/windows_common.zig",
    "src/platform/fs/windows_path.zig",
    "src/platform/fs/windows_tree.zig",
    "src/platform/fs/windows_transfer.zig",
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

test "Layout: transport tests and helpers use expected paths" {
    const io = std.testing.io;

    for (implemented_test_paths) |path| {
        if (!path_exists(io, path)) {
            std.debug.print("missing implemented test/helper path: {s}\n", .{path});
            return error.MissingImplementedTestPath;
        }
    }
}
