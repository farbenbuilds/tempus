//! POSIX bounded copyfile and sendfile helpers.

const std = @import("std");
const errors = @import("../../../core/error.zig");
const types = @import("../types.zig");
const common = @import("common.zig");
const transfer = @import("../transfer.zig");

const max_transfer_len: usize = std.math.maxInt(i32);

fn prefer_failure(primary: errors.Result, cleanup: errors.Result) errors.Result {
    return switch (primary) {
        .failure => primary,
        .progress => switch (cleanup) {
            .failure => cleanup,
            .progress => primary,
        },
    };
}

fn same_file(first: common.FileInfo, second: common.FileInfo) bool {
    return first.dev == second.dev and first.ino == second.ino;
}

fn prepare_destination(
    dst: common.File,
    src_info: common.FileInfo,
    options: types.CopyOptions,
) errors.Result {
    if (!options.overwrite) return common.ok(0);
    var dst_info: common.FileInfo = .{};
    const info_result = common.file_info(dst, &dst_info);
    switch (info_result) {
        .failure => return info_result,
        .progress => {},
    }
    if (same_file(src_info, dst_info)) return common.fail_error(error.InvalidArgument);
    return common.ftruncate(dst, 0);
}

fn canceled(cancel: ?types.CancelCheck) bool {
    const probe = cancel orelse return false;
    return probe.requested();
}

pub fn copyfile(
    src_path: []const u8,
    dst_path: []const u8,
    scratch: []u8,
    options: types.CopyOptions,
    transferred: *u64,
) errors.Result {
    return copyfile_cancellable(src_path, dst_path, scratch, options, transferred, null);
}

pub fn copyfile_cancellable(
    src_path: []const u8,
    dst_path: []const u8,
    scratch: []u8,
    options: types.CopyOptions,
    transferred: *u64,
    cancel: ?types.CancelCheck,
) errors.Result {
    options.validate() catch |err| return common.fail_error(err);
    transferred.* = 0;
    if (scratch.len == 0) return common.fail_error(error.BufferTooSmall);
    if (canceled(cancel)) return common.fail_error(error.Canceled);
    var src_file: common.File = .invalid;
    const open_src = common.open(src_path, .{ .read = true }, &src_file);
    switch (open_src) {
        .failure => return open_src,
        .progress => {},
    }
    var src_info: common.FileInfo = .{};
    const src_info_result = common.file_info(src_file, &src_info);
    switch (src_info_result) {
        .failure => {
            _ = common.close(src_file);
            return src_info_result;
        },
        .progress => {},
    }
    if (src_info.kind != .file) {
        _ = common.close(src_file);
        return common.fail_error(error.NotSupported);
    }
    if (canceled(cancel)) {
        _ = common.close(src_file);
        return common.fail_error(error.Canceled);
    }

    var dst_file: common.File = .invalid;
    const open_dst = common.open(dst_path, .{
        .read = false,
        .write = true,
        .create = true,
        .exclusive = !options.overwrite,
        .truncate = false,
        .mode = options.mode,
    }, &dst_file);
    switch (open_dst) {
        .failure => {
            _ = common.close(src_file);
            return open_dst;
        },
        .progress => {},
    }
    if (canceled(cancel)) {
        const closed_src = common.close(src_file);
        const closed_dst = common.close(dst_file);
        return prefer_failure(
            common.fail_error(error.Canceled),
            prefer_failure(closed_src, closed_dst),
        );
    }

    var result = prepare_destination(dst_file, src_info, options);
    switch (result) {
        .failure => {},
        .progress => {
            const limit = if (options.max_bytes) |max_bytes|
                @min(max_bytes, src_info.size)
            else
                src_info.size;
            result = transfer.run_with_cancel(
                common,
                src_file,
                dst_file,
                0,
                0,
                limit,
                scratch,
                max_transfer_len,
                transferred,
                cancel,
            );
        },
    }
    const closed_src = common.close(src_file);
    const closed_dst = common.close(dst_file);
    return prefer_failure(result, prefer_failure(closed_src, closed_dst));
}

pub fn sendfile(
    input: common.File,
    output: common.File,
    input_offset: u64,
    output_offset: u64,
    count: u64,
    scratch: []u8,
    transferred: *u64,
) errors.Result {
    return sendfile_cancellable(
        input,
        output,
        input_offset,
        output_offset,
        count,
        scratch,
        transferred,
        null,
    );
}

pub fn sendfile_cancellable(
    input: common.File,
    output: common.File,
    input_offset: u64,
    output_offset: u64,
    count: u64,
    scratch: []u8,
    transferred: *u64,
    cancel: ?types.CancelCheck,
) errors.Result {
    transferred.* = 0;
    if (!input.is_valid() or !output.is_valid()) return common.fail_error(error.InvalidArgument);
    if (scratch.len == 0) return common.fail_error(error.BufferTooSmall);
    if (!common.offset_ok(input_offset) or !common.offset_ok(output_offset)) {
        return common.fail_error(error.InvalidArgument);
    }
    if (!common.offset_ok(count)) return common.fail_error(error.InvalidArgument);
    if (count == 0) return common.ok(0);
    // Linux sendfile(2) writes through the output descriptor's shared file
    // position, which mutates caller state and races concurrent callers.
    // Positional pread/pwrite keeps explicit offsets isolated on every POSIX.
    return transfer.run_with_cancel(
        common,
        input,
        output,
        input_offset,
        output_offset,
        count,
        scratch,
        max_transfer_len,
        transferred,
        cancel,
    );
}
