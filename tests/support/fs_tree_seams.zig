//! Deterministic seam checks for native filesystem path and tree helpers.

const std = @import("std");
const builtin = @import("builtin");
const tempus = @import("tempus");
const fixture = @import("fs_tree_fixture.zig");

const platform = tempus.platform;

fn expect_result_failure(result: tempus.Result, kind: tempus.Error) !void {
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(kind, failure.kind),
        .progress => return error.ExpectedFailure,
    }
}

fn write_linux_dirent(batch: []u8, offset: usize, reclen: u16, kind: u8, name: []const u8) void {
    // linux_dirent64 has reclen at 16, type at 18, and d_name at 19.
    fixture.write_u16_le(batch, offset + 16, reclen);
    batch[offset + 18] = kind;
    @memcpy(batch[offset + 19 .. offset + 19 + name.len], name);
    batch[offset + 19 + name.len] = 0;
}

pub fn native_finish_boundaries() !void {
    const finish = platform.fs.native_path.finish_native_path;
    const full = "abcdefgh";
    var out: [10]u8 = @splat(0xaa);
    var transferred: u64 = 0;
    const exact = finish(full, true, out[0..full.len], &transferred);
    switch (exact) {
        .progress => |progress| try std.testing.expectEqual(@as(u64, full.len), progress.amount),
        .failure => return error.ExpectedProgress,
    }
    try std.testing.expectEqual(@as(u64, full.len), transferred);
    try std.testing.expectEqualStrings(full, out[0..full.len]);
    out = @splat(0xaa);
    try expect_result_failure(finish(full, true, out[0..3], &transferred), error.BufferTooSmall);
    try std.testing.expectEqual(@as(u64, 3), transferred);
    try std.testing.expectEqualStrings("abc", out[0..3]);
    try std.testing.expectEqual(@as(u8, 0xaa), out[3]);
    out = @splat(0xaa);
    try expect_result_failure(finish(full[0..5], false, &out, &transferred), error.BufferTooSmall);
    try std.testing.expectEqual(@as(u64, 5), transferred);
    try std.testing.expectEqualStrings("abcde", out[0..5]);
    out = @splat(0xaa);
    try expect_result_failure(finish(full[0..5], false, out[0..2], &transferred), error.BufferTooSmall);
    try std.testing.expectEqual(@as(u64, 2), transferred);
    try std.testing.expectEqualStrings("ab", out[0..2]);
    try expect_result_failure(finish(full, true, out[0..0], &transferred), error.BufferTooSmall);
    try std.testing.expectEqual(@as(u64, 0), transferred);
}

pub fn posix_readlink_boundary() !void {
    if (comptime platform.is_posix) {
        const native = platform.fs.native_path;
        const storage = "abcd".*;
        var out: [8]u8 = @splat(0xaa);
        var transferred: u64 = 0;
        try expect_result_failure(
            native.finish_native_result(&storage, storage.len, &out, &transferred),
            error.BufferTooSmall,
        );
        try std.testing.expectEqual(@as(u64, storage.len), transferred);
        try std.testing.expectEqualStrings(&storage, out[0..storage.len]);
        out = @splat(0xaa);
        const shorter = native.finish_native_result(&storage, 3, &out, &transferred);
        switch (shorter) {
            .progress => |progress| try std.testing.expectEqual(@as(u64, 3), progress.amount),
            .failure => return error.ExpectedProgress,
        }
        try std.testing.expectEqual(@as(u64, 3), transferred);
        try std.testing.expectEqualStrings("abc", out[0..3]);
        try expect_result_failure(
            native.finish_native_result(&storage, storage.len, out[0..2], &transferred),
            error.BufferTooSmall,
        );
        try std.testing.expectEqual(@as(u64, 2), transferred);
        try std.testing.expectEqualStrings("ab", out[0..2]);
    }
}

pub fn windows_reparse_validation() !void {
    if (comptime builtin.os.tag == .windows) {
        const parse = platform.fs.native_path.parse_reparse_target;
        const sub = fixture.ascii_units("\\??\\C:\\target\\file.txt");
        const print = fixture.ascii_units("C:\\target\\file.txt");
        var record: [512]u8 = @splat(0);
        var units: [128]u16 = undefined;
        const mount_len = try fixture.build_reparse_record(
            &record,
            fixture.reparse_tag_mount_point,
            &sub,
            &print,
        );
        var parsed = try parse(record[0..mount_len], &units);
        try std.testing.expectEqual(print.len, parsed.units_len);
        try std.testing.expect(!parsed.truncated);
        try std.testing.expectEqualSlices(u16, &print, units[0..print.len]);
        parsed = try parse(record[0..mount_len], units[0..4]);
        try std.testing.expectEqual(@as(usize, 4), parsed.units_len);
        try std.testing.expect(parsed.truncated);
        try std.testing.expectEqualSlices(u16, print[0..4], units[0..4]);
        var no_print: [512]u8 = @splat(0);
        const no_print_len = try fixture.build_reparse_record(
            &no_print,
            fixture.reparse_tag_symlink,
            &sub,
            &.{},
        );
        parsed = try parse(no_print[0..no_print_len], &units);
        try std.testing.expectEqual(print.len, parsed.units_len);
        try std.testing.expectEqualSlices(u16, &print, units[0..print.len]);
        var mutated: [512]u8 = @splat(0);
        @memcpy(mutated[0..mount_len], record[0..mount_len]);
        fixture.write_u16_le(&mutated, 4, @intCast(mount_len - 4));
        try std.testing.expectError(error.InvalidArgument, parse(mutated[0..mount_len], &units));
        fixture.write_u32_le(&mutated, 0, 0xE000_0001);
        try std.testing.expectError(error.NotSupported, parse(mutated[0..mount_len], &units));
        @memcpy(mutated[0..mount_len], record[0..mount_len]);
        fixture.write_u16_le(&mutated, 14, 3);
        try std.testing.expectError(error.InvalidArgument, parse(mutated[0..mount_len], &units));
        fixture.write_u16_le(&mutated, 14, @intCast(print.len * 2));
        fixture.write_u16_le(&mutated, 12, @intCast((sub.len + print.len) * 2));
        try std.testing.expectError(error.InvalidArgument, parse(mutated[0..mount_len], &units));
        try std.testing.expectError(error.InvalidArgument, parse(record[0..7], &units));
        var empty_record: [256]u8 = @splat(0);
        const empty_len = try fixture.build_reparse_record(
            &empty_record,
            fixture.reparse_tag_symlink,
            &.{},
            &.{},
        );
        try std.testing.expectError(error.InvalidArgument, parse(empty_record[0..empty_len], &units));
    }
}

pub fn windows_wide_conversion() !void {
    if (comptime builtin.os.tag == .windows) {
        const convert_prefix = platform.fs.native_path.convert_wide_prefix;
        const convert_path = platform.fs.native_path.convert_wide_path;
        const max_units = platform.fs.max_path_len;
        var units: [max_units + 2]u16 = @splat('a');
        var utf8: [max_units * 3 + 1]u8 = @splat(0);
        const exact = try convert_path(units[0..max_units], max_units, &utf8);
        try std.testing.expectEqual(@as(usize, max_units), exact.utf8_len);
        try std.testing.expect(!exact.truncated);
        try std.testing.expectEqual(@as(u8, 'a'), utf8[max_units - 1]);
        const over = try convert_path(units[0 .. max_units + 1], max_units, &utf8);
        try std.testing.expectEqual(@as(usize, max_units), over.utf8_len);
        try std.testing.expect(over.truncated);
        units[max_units - 1] = 0xD83D;
        units[max_units] = 0xDE00;
        const split = try convert_path(units[0 .. max_units + 1], max_units, &utf8);
        try std.testing.expectEqual(@as(usize, max_units - 1), split.utf8_len);
        try std.testing.expect(split.truncated);
        try std.testing.expectEqual(@as(u8, 'a'), utf8[split.utf8_len - 1]);
        units[max_units - 2] = 0xD83D;
        units[max_units - 1] = 0xDE00;
        const inside = try convert_path(units[0 .. max_units + 1], max_units, &utf8);
        try std.testing.expectEqual(@as(usize, max_units + 2), inside.utf8_len);
        try std.testing.expect(inside.truncated);
        const emoji = [_]u8{ 0xF0, 0x9F, 0x98, 0x80 };
        try std.testing.expectEqualSlices(u8, &emoji, utf8[max_units - 2 .. max_units + 2]);
        units[0] = 0xD83D;
        const split_prefix = try convert_prefix(units[0..1], true, &utf8);
        try std.testing.expectEqual(@as(usize, 0), split_prefix);
        try std.testing.expectError(error.InvalidArgument, convert_prefix(units[0..1], false, &utf8));
    }
}

pub fn native_record_validation() !void {
    if (comptime builtin.os.tag == .windows) {
        const bounded = platform.fs.native_tree.bounded_name_units;
        const units = [_]u16{ 'o', 'k', 0, 'x' };
        try std.testing.expectEqualSlices(u16, units[0..2], try bounded(&units));
        try std.testing.expectError(error.InvalidArgument, bounded(&[_]u16{ 'n', 'o' }));
        try std.testing.expectError(error.InvalidArgument, bounded(&[_]u16{0}));
    }
    if (comptime builtin.os.tag == .linux) {
        const tree = platform.fs.native_tree;
        var batch: [64]u8 = @splat(0);
        write_linux_dirent(&batch, 0, 24, 8, "x");
        var pos: usize = 0;
        const first = (try tree.next_linux_entry(&batch, &pos)) orelse return error.MissingEntry;
        try std.testing.expectEqualStrings("x", first.name);
        try std.testing.expectEqual(tempus.FsFileKind.file, first.kind);
        try std.testing.expectEqual(@as(usize, 24), pos);
        write_linux_dirent(&batch, 0, 25, 8, "x");
        pos = 0;
        try std.testing.expectError(error.InvalidArgument, tree.next_linux_entry(&batch, &pos));
        write_linux_dirent(&batch, 0, 16, 8, "x");
        pos = 0;
        try std.testing.expectError(error.InvalidArgument, tree.next_linux_entry(&batch, &pos));
        write_linux_dirent(&batch, 0, 32, 8, "x");
        pos = 0;
        try std.testing.expectError(error.InvalidArgument, tree.next_linux_entry(batch[0..24], &pos));
        write_linux_dirent(&batch, 0, 24, 8, "x");
        @memset(batch[19..24], 'y');
        pos = 0;
        try std.testing.expectError(error.InvalidArgument, tree.next_linux_entry(&batch, &pos));
        @memset(&batch, 0);
        write_linux_dirent(&batch, 0, 24, 4, ".");
        write_linux_dirent(&batch, 24, 24, 8, "y");
        pos = 0;
        const second = (try tree.next_linux_entry(&batch, &pos)) orelse return error.MissingEntry;
        try std.testing.expectEqualStrings("y", second.name);
        try std.testing.expectEqual(@as(usize, 48), pos);
    }
}
