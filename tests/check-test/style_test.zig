const std = @import("std");
const rules = @import("style_rules.zig");
const tree = @import("style_tree.zig");

fn expect_clean_path(path: []const u8, source: [:0]const u8) !void {
    var scan = rules.Scan.init(std.testing.allocator);
    defer scan.deinit();
    _ = try rules.check_source(&scan, path, source);
    try std.testing.expectEqual(@as(usize, 0), scan.items.items.len);
}

fn expect_clean(source: [:0]const u8) !void {
    try expect_clean_path("tests/sample_test.zig", source);
}

fn expect_rule_path(path: []const u8, source: [:0]const u8, rule: rules.Rule) !void {
    var scan = rules.Scan.init(std.testing.allocator);
    defer scan.deinit();
    _ = try rules.check_source(&scan, path, source);
    try std.testing.expect(scan.has_rule(rule));
}

fn expect_rule(source: [:0]const u8, rule: rules.Rule) !void {
    try expect_rule_path("tests/sample_test.zig", source, rule);
}

test "Style rules: clean source covers factories, natively named functions, and literals" {
    const source =
        \\//! Module docs explain why the scanner exists.
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const DWORD = win.DWORD;
        \\const max_items: usize = 4;
        \\const HANDLE = u32;
        \\const Name = struct { value: u8 = 0 };
        \\extern "c" fn NativeName(value: u32) u32;
        \\pub fn TypeFactory(comptime T: type) type {
        \\    return struct { value: T = undefined };
        \\}
        \\fn snake_case(value_name: u32) u32 {
        \\    const local_value = value_name;
        \\    var another_value = local_value;
        \\    const text = "// TODO @intFromEnum";
        \\    _ = text;
        \\    for (items) |item_value| {
        \\        _ = item_value;
        \\    }
        \\    // Bounded by the finite counter below.
        \\    while (true) {
        \\        another_value += 1;
        \\        if (another_value > max_items) break;
        \\    }
        \\    return another_value;
        \\}
        \\test "sample: module imports are allowed" {
        \\    _ = @import("tempus");
        \\    _ = @import("helper.zig");
        \\}
    ;
    try expect_clean(source);
}

test "Style rules: comments and literals handle markers and builtins" {
    try expect_rule("const value = 1; // TODO: remove\n", .comment_marker);
    try expect_rule("// FIXME: boundary check\n", .comment_marker);
    try expect_clean("const text = \"// TODO\";\n");
    try expect_clean("// TODOS are not a marker\n");
    try expect_clean("const text =\n    \\\\// TODO\n;\n");
    try expect_rule("const value = @intFromEnum(E.a);\n", .forbidden_builtin);
    try expect_rule("const value = @enumFromInt(1);\n", .forbidden_builtin);
    try expect_rule("const value = @setRuntimeSafety(false);\n", .forbidden_builtin);
    try expect_clean("// @intFromEnum in a comment is documentation\n");
    try expect_clean("const text = \"@setRuntimeSafety(false)\";\n");
}

test "Style rules: line and file limits use the documented bounds" {
    var line_ok: [120:0]u8 = undefined;
    @memset(line_ok[0..120], 'a');
    line_ok[120] = 0;
    try expect_clean(line_ok[0..120 :0]);

    var line_over: [121:0]u8 = undefined;
    @memset(line_over[0..121], 'a');
    line_over[121] = 0;
    try expect_rule(line_over[0..121 :0], .line_length);

    const ok_len = 600 * 2;
    var ok_source: [ok_len:0]u8 = undefined;
    for (0..ok_len) |index| ok_source[index] = if (index % 2 == 0) 'a' else '\n';
    ok_source[ok_len] = 0;
    try expect_clean(ok_source[0..ok_len :0]);

    const over_len = 601 * 2;
    var over_source: [over_len:0]u8 = undefined;
    for (0..over_len) |index| over_source[index] = if (index % 2 == 0) 'a' else '\n';
    over_source[over_len] = 0;
    try expect_rule(over_source[0..over_len :0], .file_length);
}

test "Style rules: declaration naming follows declaration kind" {
    const clean =
        \\const std = @import("std");
        \\const HANDLE = u32;
        \\const Self = @This();
        \\extern "ws2_32" fn WSARecvFrom() callconv(.winapi) i32;
        \\pub fn StreamType(comptime Loop: type) type {
        \\    return Loop;
        \\}
        \\fn snake_case(comptime T: type, value_name: u32) u32 {
        \\    const local_value = value_name;
        \\    return local_value;
        \\}
    ;
    try expect_clean(clean);

    try expect_rule("fn BadFunction() void {}\n", .naming);
    try expect_rule("fn badName() void {}\n", .naming);
    try expect_rule("fn snake_case(badParam: u32) void {}\n", .naming);
    try expect_rule("fn snake_case(T: u32) void { _ = T; }\n", .naming);
    try expect_rule("fn snake_case() void { const badLocal = 1; _ = badLocal; }\n", .naming);
    try expect_rule("fn snake_case() void { const BadLocal = 1; _ = BadLocal; }\n", .naming);
    try expect_rule("fn snake_case() void { var BadLocal = 1; _ = BadLocal; }\n", .naming);
    try expect_rule("const BadConstant = 1;\n", .naming);
    try expect_rule("const badLocal = 1;\n", .naming);
    try expect_rule("fn snake_case(items: []const u8) void { for (items) |badItem| { _ = badItem; } }\n", .naming);
}

test "Style rules: type-valued constants reject value calls and paths" {
    try expect_rule("const BadValue = std.mem.zeroes(T);\n", .naming);
    try expect_rule("const BadValue = helper();\n", .naming);
    try expect_rule("const BadValue = foo.bar;\n", .naming);
    try expect_rule("fn helper() u32 { return 0; }\nconst BadValue = helper();\n", .naming);

    const valid_types =
        \\const std = @import("std");
        \\const tempus = @import("tempus");
        \\const Allocator = std.mem.Allocator;
        \\const Io = std.Io;
        \\const Imported = @import("std").mem.Allocator;
        \\const Aligned = align(4) u8;
        \\const Function = fn (u8) void;
        \\const Pointer = *u8;
        \\const Slice = []const u8;
        \\const Optional = ?u32;
        \\const Array = [4]u8;
        \\const Record = struct { value: u8 };
        \\const TypeOfValue = @TypeOf(@as(u32, 1));
        \\const Integer = std.meta.Int(.unsigned, 8);
        \\const Alias = SomeType.Child;
        \\const Generic = SomeType(u32);
        \\const OptionalField = fn_info.return_type.?;
        \\const Platform = tempus.platform;
    ;
    try expect_clean(valid_types);

    const local_factory =
        \\fn make_context(comptime T: type) type {
        \\    return T;
        \\}
        \\const Context = make_context(u32);
    ;
    try expect_clean(local_factory);
}

test "Style rules: named tests use Area: behavior format" {
    try expect_clean("test \"Area: behavior\" {}\n");
    try expect_clean("test {}\n");
    try expect_clean("test { _ = 1; }\n");

    try expect_rule("test \"Area\" {}\n", .test_name);
    try expect_rule("test \"Area:behavior\" {}\n", .test_name);
    try expect_rule("test \": behavior\" {}\n", .test_name);
    try expect_rule("test \"Area: \" {}\n", .test_name);
    try expect_rule("test \" Area: behavior\" {}\n", .test_name);
}

test "Style rules: file names and paths are checked" {
    try expect_rule_path("src/BadName.zig", "const value = 1;\n", .file_name);
    try expect_clean_path("src/good_name.zig", "const value = 1;\n");
}

test "Style rules: catch and loop reasons attach to statements or empty blocks" {
    const leading_catch =
        \\fn sample() void {
        \\    // Best-effort close; the failure is not observable here.
        \\    close() catch {};
        \\}
    ;
    try expect_clean(leading_catch);
    try expect_clean("fn sample() void { close() catch {}; // Best-effort close.\n}\n");
    try expect_clean(
        "fn sample() void {\n    close() catch {\n        // Best-effort close.\n    };\n}\n",
    );
    try expect_clean("fn sample() void {\n    close() catch { // Best-effort close.\n    };\n}\n");

    const unreachable_ok =
        \\fn sample() void {
        \\    // State checks guarantee this transition succeeds.
        \\    close() catch unreachable;
        \\}
    ;
    try expect_clean(unreachable_ok);
    try expect_clean("fn sample() void { close() catch unreachable; // Guaranteed by init.\n}\n");

    try expect_rule("fn sample() void { close() catch {};\n}\n", .catch_reason);
    try expect_rule("fn sample() void { close() catch unreachable;\n}\n", .catch_reason);
    const unrelated_prev =
        \\fn sample() void {
        \\    other(); // unrelated trailing note
        \\    close() catch {};
        \\}
    ;
    try expect_rule(unrelated_prev, .catch_reason);
    try expect_rule("fn sample() void {\n    // Best-effort close.\n\n    close() catch {};\n}\n", .catch_reason);

    const bounded_loop =
        \\fn sample() void {
        \\    // Bounded by the caller cancellation contract.
        \\    while (true) {
        \\        break;
        \\    }
        \\}
    ;
    try expect_clean(bounded_loop);
    try expect_clean("fn sample() void { while (true) { break; } // Bounded by counter.\n}\n");
    try expect_rule("fn sample() void { while (true) { break; }\n}\n", .loop_reason);
    try expect_rule(
        "fn sample() void {\n    var x: u32 = 0;\n    x += 1; // unrelated trailing note\n" ++
            "    while (true) { break; }\n}\n",
        .loop_reason,
    );
}

test "Style rules: test blocks import only normal modules, not test files" {
    try expect_clean("test \"sample: names\" { _ = @import(\"tempus\"); }\n");
    try expect_clean("test { _ = @import(\"helper.zig\"); }\n");
    try expect_rule("test \"sample: named import\" { _ = @import(\"other_test.zig\"); }\n", .test_block_import);
    try expect_rule("test { _ = @import(\"other_test.zig\"); }\n", .test_block_import);
    try expect_rule("const other = @import(\"other_test.zig\");\n", .test_block_import);
    try expect_rule(
        "test \"sample: nested import\" { _ = @import(\"nested/other_test.zig\"); }\n",
        .test_block_import,
    );
}

test "Style rules: test aggregation requires direct main imports" {
    var scan = rules.Scan.init(std.testing.allocator);
    defer scan.deinit();
    const imports = [_][]const u8{"check-test/extra_test.zig"};
    try rules.check_aggregation(
        &scan,
        "check-test/extra_test.zig",
        "tests/check-test/extra_test.zig",
        false,
        &imports,
    );
    try std.testing.expectEqual(@as(usize, 0), scan.items.items.len);

    var missing = rules.Scan.init(std.testing.allocator);
    defer missing.deinit();
    const no_imports = [_][]const u8{};
    try rules.check_aggregation(
        &missing,
        "check-test/extra_test.zig",
        "tests/check-test/extra_test.zig",
        false,
        &no_imports,
    );
    try std.testing.expect(missing.has_rule(.test_aggregation));

    var helper = rules.Scan.init(std.testing.allocator);
    defer helper.deinit();
    try rules.check_aggregation(&helper, "support/helper.zig", "tests/support/helper.zig", false, &no_imports);
    try std.testing.expectEqual(@as(usize, 0), helper.items.items.len);

    var helper_tests = rules.Scan.init(std.testing.allocator);
    defer helper_tests.deinit();
    try rules.check_aggregation(
        &helper_tests,
        "support/helper.zig",
        "tests/support/helper.zig",
        true,
        &no_imports,
    );
    try std.testing.expect(helper_tests.has_rule(.test_aggregation));

    var support = rules.Scan.init(std.testing.allocator);
    defer support.deinit();
    try rules.check_aggregation(&support, "support.zig", "tests/support.zig", true, &no_imports);
    try std.testing.expect(support.has_rule(.support_test));

    var support_clean = rules.Scan.init(std.testing.allocator);
    defer support_clean.deinit();
    try rules.check_aggregation(&support_clean, "support.zig", "tests/support.zig", false, &no_imports);
    try std.testing.expectEqual(@as(usize, 0), support_clean.items.items.len);

    var main = rules.Scan.init(std.testing.allocator);
    defer main.deinit();
    try rules.check_aggregation(&main, "main.zig", "tests/main.zig", true, &no_imports);
    try std.testing.expectEqual(@as(usize, 0), main.items.items.len);
}

test "Style: repository sources enforce naming, comment, and size rules" {
    const io = std.testing.io;
    var scan = rules.Scan.init(std.testing.allocator);
    defer scan.deinit();
    try tree.scan_repository(&scan, io);
    if (scan.items.items.len != 0) {
        for (scan.items.items) |item| {
            std.debug.print("style violation: {s}:{d}: {s}\n", .{ item.path, item.line, item.message });
        }
        return error.StyleViolation;
    }
}

test "Layout: tests/main.zig directly aggregates every test source" {
    const io = std.testing.io;
    var scan = rules.Scan.init(std.testing.allocator);
    defer scan.deinit();
    try tree.scan_test_layout(&scan, io);
    if (scan.items.items.len != 0) {
        for (scan.items.items) |item| {
            std.debug.print("layout violation: {s}:{d}: {s}\n", .{ item.path, item.line, item.message });
        }
        return error.LayoutViolation;
    }
}
