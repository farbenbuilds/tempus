//! Aggregates every tempus test category for the Debug and ReleaseSafe steps.
//!
//! Each import pulls the category's test declarations into this root module, so
//! `zig build test` runs the whole suite twice without compiling tests into the
//! library.

test {
    _ = @import("async-test/async_race_test.zig");
    _ = @import("async-test/async_test.zig");
    _ = @import("check-test/layout_test.zig");
    _ = @import("check-test/root_surface_test.zig");
    _ = @import("check-test/style_test.zig");
    _ = @import("check-test/support_test.zig");
    _ = @import("completion-test/completion_test.zig");
    _ = @import("concurrency-test/cancellation_race_test.zig");
    _ = @import("concurrency-test/cancellation_replay_test.zig");
    _ = @import("concurrency-test/inline_test.zig");
    _ = @import("concurrency-test/live_executor_test.zig");
    _ = @import("concurrency-test/overload_test.zig");
    _ = @import("contract-test/cancel_operation_test.zig");
    _ = @import("contract-test/close_drain_live.zig");
    _ = @import("contract-test/close_drain_ops_test.zig");
    _ = @import("contract-test/close_drain_test.zig");
    _ = @import("contract-test/completion_reservation_test.zig");
    _ = @import("contract-test/event_retention_test.zig");
    _ = @import("contract-test/platform_hardening_live_test.zig");
    _ = @import("error-test/error_test.zig");
    _ = @import("fs-test/copy_hardening_test.zig");
    _ = @import("fs-test/copy_test.zig");
    _ = @import("fs-test/fs_admission_test.zig");
    _ = @import("fs-test/fs_plan_test.zig");
    _ = @import("fs-test/fs_tree_test.zig");
    _ = @import("fs-test/tree_hardening_test.zig");
    _ = @import("fs-test/fs_poll_test.zig");
    _ = @import("fs-test/fs_poll_update_test.zig");
    _ = @import("fs-test/fs_test.zig");
    _ = @import("executor-test/executor_state_test.zig");
    _ = @import("executor-test/executor_test.zig");
    _ = @import("handle-test/handle_test.zig");
    _ = @import("loop-test/ops_admission_test.zig");
    _ = @import("loop-test/ops_rollback_test.zig");
    _ = @import("loop-test/ops_write_test.zig");
    _ = @import("loop-test/standalone_ops_test.zig");
    _ = @import("loop-test/phase_order_test.zig");
    _ = @import("loop-test/timer_order_test.zig");
    _ = @import("observers-test/observers_oneshot_test.zig");
    _ = @import("observers-test/observers_platform_test.zig");
    _ = @import("observers-test/observers_rearm_test.zig");
    _ = @import("observers-test/observers_test.zig");
    _ = @import("pipe-test/pipe_test.zig");
    _ = @import("pipe-test/readiness_test.zig");
    _ = @import("pipe-test/sigpipe_test.zig");
    _ = @import("platform-test/epoll_test.zig");
    _ = @import("platform-test/iocp_binding_test.zig");
    _ = @import("platform-test/iocp_ops_test.zig");
    _ = @import("platform-test/iocp_pipe_test.zig");
    _ = @import("platform-test/iocp_stream_test.zig");
    _ = @import("platform-test/iocp_test.zig");
    _ = @import("platform-test/iocp_udp_test.zig");
    _ = @import("platform-test/io_uring_optional_test.zig");
    _ = @import("platform-test/kqueue_ops_test.zig");
    _ = @import("platform-test/kqueue_test.zig");
    _ = @import("platform-test/io_uring_ops_test.zig");
    _ = @import("platform-test/io_uring_state_extra_test.zig");
    _ = @import("platform-test/io_uring_state_test.zig");
    _ = @import("platform-test/io_uring_test.zig");
    _ = @import("platform-test/posix_test.zig");
    _ = @import("platform-test/socket_test.zig");
    _ = @import("platform-test/winsock_startup_test.zig");
    _ = @import("request-test/lifecycle_test.zig");
    _ = @import("stream-test/cancel_race_test.zig");
    _ = @import("stream-test/stream_test.zig");
    _ = @import("stream-test/write_progress_test.zig");
    _ = @import("tcp-test/accept_queue_test.zig");
    _ = @import("tcp-test/stream_capability_test.zig");
    _ = @import("tcp-test/stream_fallback_test.zig");
    _ = @import("tcp-test/stream_teardown_test.zig");
    _ = @import("tcp-test/tcp_refusal_test.zig");
    _ = @import("tcp-test/tcp_test.zig");
    _ = @import("tcp-test/token_routing_test.zig");
    _ = @import("timer-test/timer_test.zig");
    _ = @import("tty-test/tty_test.zig");
    _ = @import("udp-test/udp_deterministic_lifecycle_test.zig");
    _ = @import("udp-test/udp_deterministic_test.zig");
    _ = @import("udp-test/udp_ring_capability_test.zig");
    _ = @import("udp-test/udp_test.zig");
    _ = @import("work-test/work_test.zig");
}
