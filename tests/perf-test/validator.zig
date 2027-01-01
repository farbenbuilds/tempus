//! Pure validation of benchmark measurement records.

pub const Error = error{
    WorkloadFailures,
    IncompleteOperations,
    UnexpectedBytes,
    PostInitAllocations,
    LeakedBytes,
    TimerBatchExceeded,
    CompletionBatchExceeded,
    ReadyBatchExceeded,
    CloseBatchExceeded,
};

pub const Metrics = struct {
    max_timer_batch: u32,
    max_completion_batch: u32,
    max_ready_batch: u32,
    max_close_batch: u32,
};

pub const Limits = struct {
    timer_batch_max: u32,
    completion_batch_max: u32,
    ready_batch_max: u32,
    close_batch_max: u32,
};

pub const Record = struct {
    expected_completed: u64,
    expected_bytes: u64 = 0,
    completed: u64,
    bytes: u64 = 0,
    failures: u64,
    post_init_alloc_calls: u64,
    live_bytes_after_deinit: u64,
    metrics: Metrics,
    limits: Limits,
};

pub fn validate(record: Record) Error!void {
    if (record.failures != 0) return error.WorkloadFailures;
    if (record.completed != record.expected_completed) return error.IncompleteOperations;
    if (record.bytes != record.expected_bytes) return error.UnexpectedBytes;
    if (record.post_init_alloc_calls != 0) return error.PostInitAllocations;
    if (record.live_bytes_after_deinit != 0) return error.LeakedBytes;
    if (record.metrics.max_timer_batch > record.limits.timer_batch_max) {
        return error.TimerBatchExceeded;
    }
    if (record.metrics.max_completion_batch > record.limits.completion_batch_max) {
        return error.CompletionBatchExceeded;
    }
    if (record.metrics.max_ready_batch > record.limits.ready_batch_max) {
        return error.ReadyBatchExceeded;
    }
    if (record.metrics.max_close_batch > record.limits.close_batch_max) {
        return error.CloseBatchExceeded;
    }
}
