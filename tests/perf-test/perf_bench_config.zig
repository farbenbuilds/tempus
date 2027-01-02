//! Shared capacity profile for the benchmark runner and perf gate tests.

const tempus = @import("tempus");

pub const Capacity = struct {
    loop: tempus.LoopConfig = .{},
    epoll_max_registrations: u32 = 1024,
    epoll_event_batch_max: u32 = 64,
    io_uring_sq_entries: u16 = 256,
    io_uring_cq_entries: u32 = 1024,
    io_uring_cq_cancel_reserve: u32 = 512,
    io_uring_cq_batch_max: u32 = 128,
    io_uring_max_oneshot: u32 = 256,
};

// Caps cover the largest benchmark workload (256 timer handles) and the
// 64-socket cancellation burst, including the callback-edge completion overlap
// and 64 receive plus 64 cancel SQEs staged before the first ring submit.
pub const capacity: Capacity = .{
    .loop = .{
        .handle_capacity_max = 256,
        .timer_capacity_max = 256,
        .completion_capacity_max = 128,
        .op_capacity_max = 64,
        .stream_op_capacity_max = 64,
        .timer_batch_max = 64,
        .idle_batch_max = 32,
        .prepare_batch_max = 32,
        .poll_event_batch_max = 64,
        .completion_batch_max = 64,
        .check_batch_max = 32,
        .async_batch_max = 32,
        .close_batch_max = 64,
    },
    .epoll_max_registrations = 96,
    .epoll_event_batch_max = 64,
    .io_uring_sq_entries = 128,
    .io_uring_cq_entries = 256,
    .io_uring_cq_cancel_reserve = 96,
    .io_uring_cq_batch_max = 64,
    .io_uring_max_oneshot = 64,
};
