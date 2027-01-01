//! Validator test records for benchmark measurement validation.

const validator = @import("perf_workloads").validator;

pub fn valid_record() validator.Record {
    return .{
        .expected_completed = 100,
        .expected_bytes = 4096,
        .completed = 100,
        .bytes = 4096,
        .failures = 0,
        .post_init_alloc_calls = 0,
        .live_bytes_after_deinit = 0,
        .metrics = .{
            .max_timer_batch = 64,
            .max_completion_batch = 64,
            .max_ready_batch = 128,
            .max_close_batch = 128,
        },
        .limits = .{
            .timer_batch_max = 64,
            .completion_batch_max = 64,
            .ready_batch_max = 128,
            .close_batch_max = 128,
        },
    };
}
