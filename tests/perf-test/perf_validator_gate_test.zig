const std = @import("std");
const validator = @import("perf_workloads").validator;
const validator_cases = @import("validator_cases.zig");

test "Validator: accepts a complete valid record at configured batch bounds" {
    try validator.validate(validator_cases.valid_record());
}

test "Validator: rejects workload failures" {
    var record = validator_cases.valid_record();
    record.failures = 1;
    try std.testing.expectError(error.WorkloadFailures, validator.validate(record));
}

test "Validator: rejects incomplete operations" {
    var record = validator_cases.valid_record();
    record.completed = 99;
    try std.testing.expectError(error.IncompleteOperations, validator.validate(record));

    record.completed = 101;
    try std.testing.expectError(error.IncompleteOperations, validator.validate(record));
}

test "Validator: rejects unexpected byte totals" {
    var record = validator_cases.valid_record();
    record.bytes = 4095;
    try std.testing.expectError(error.UnexpectedBytes, validator.validate(record));
}

test "Validator: rejects post-init allocations" {
    var record = validator_cases.valid_record();
    record.post_init_alloc_calls = 1;
    try std.testing.expectError(error.PostInitAllocations, validator.validate(record));
}

test "Validator: rejects leaked bytes after deinit" {
    var record = validator_cases.valid_record();
    record.live_bytes_after_deinit = 64;
    try std.testing.expectError(error.LeakedBytes, validator.validate(record));
}

test "Validator: rejects timer batch above configured bound" {
    var record = validator_cases.valid_record();
    record.metrics.max_timer_batch = 65;
    try std.testing.expectError(error.TimerBatchExceeded, validator.validate(record));
}

test "Validator: rejects completion batch above configured bound" {
    var record = validator_cases.valid_record();
    record.metrics.max_completion_batch = 65;
    try std.testing.expectError(error.CompletionBatchExceeded, validator.validate(record));
}

test "Validator: rejects ready batch above configured bound" {
    var record = validator_cases.valid_record();
    record.metrics.max_ready_batch = 129;
    try std.testing.expectError(error.ReadyBatchExceeded, validator.validate(record));
}

test "Validator: rejects close batch above configured bound" {
    var record = validator_cases.valid_record();
    record.metrics.max_close_batch = 129;
    try std.testing.expectError(error.CloseBatchExceeded, validator.validate(record));
}
