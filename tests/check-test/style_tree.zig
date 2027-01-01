const std = @import("std");
const rules = @import("style_rules.zig");

const max_scan_depth: usize = 16;
const max_source_bytes = rules.max_source_bytes;

fn join_relative(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

fn read_source(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
) ![:0]u8 {
    return dir.readFileAllocOptions(
        io,
        name,
        allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
}

fn scan_root_file(scan: *rules.Scan, io: std.Io, path: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        scan.allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer scan.allocator.free(source);
    _ = try rules.check_source(scan, path, source);
}

fn scan_source_tree(
    scan: *rules.Scan,
    io: std.Io,
    dir: std.Io.Dir,
    rel_prefix: []const u8,
    root_name: []const u8,
    depth: usize,
    tooling: bool,
) !void {
    if (depth > max_scan_depth) return error.SourceTreeTooDeep;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) {
            const next_prefix = try join_relative(scan.allocator, rel_prefix, entry.name);
            defer scan.allocator.free(next_prefix);
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try scan_source_tree(scan, io, sub, next_prefix, root_name, depth + 1, tooling);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const rel_path = try join_relative(scan.allocator, rel_prefix, entry.name);
        defer scan.allocator.free(rel_path);
        const display_path = try join_relative(scan.allocator, root_name, rel_path);
        defer scan.allocator.free(display_path);
        const source = try read_source(scan.allocator, io, dir, entry.name);
        defer scan.allocator.free(source);
        if (tooling) {
            try rules.check_bench_source(scan, display_path, source);
        } else {
            _ = try rules.check_source(scan, display_path, source);
        }
    }
}

fn scan_tests_tree(
    scan: *rules.Scan,
    io: std.Io,
    dir: std.Io.Dir,
    rel_prefix: []const u8,
    depth: usize,
    main_imports: []const []const u8,
    check_content: bool,
) !void {
    if (depth > max_scan_depth) return error.SourceTreeTooDeep;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) {
            const next_prefix = try join_relative(scan.allocator, rel_prefix, entry.name);
            defer scan.allocator.free(next_prefix);
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try scan_tests_tree(
                scan,
                io,
                sub,
                next_prefix,
                depth + 1,
                main_imports,
                check_content,
            );
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const rel_path = try join_relative(scan.allocator, rel_prefix, entry.name);
        defer scan.allocator.free(rel_path);
        const display_path = try join_relative(scan.allocator, "tests", rel_path);
        defer scan.allocator.free(display_path);
        const source = try read_source(scan.allocator, io, dir, entry.name);
        defer scan.allocator.free(source);
        const summary = if (check_content)
            try rules.check_source(scan, display_path, source)
        else
            rules.Summary{ .has_test_keyword = rules.has_test_keyword(source) };
        try rules.check_aggregation(
            scan,
            rel_path,
            display_path,
            summary.has_test_keyword,
            main_imports,
        );
    }
}

fn scan_tests(scan: *rules.Scan, io: std.Io, check_content: bool) !void {
    const main_source = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        "tests/main.zig",
        scan.allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer scan.allocator.free(main_source);
    const main_imports = try rules.collect_imports(scan.allocator, main_source);
    defer scan.allocator.free(main_imports);
    var tests_dir = try std.Io.Dir.cwd().openDir(io, "tests", .{ .iterate = true });
    defer tests_dir.close(io);
    try scan_tests_tree(scan, io, tests_dir, "", 0, main_imports, check_content);
}

fn collect_root_type_factories(scan: *rules.Scan, io: std.Io, path: []const u8) !void {
    const source = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        scan.allocator,
        .limited(max_source_bytes),
        .of(u8),
        0,
    );
    defer scan.allocator.free(source);
    try rules.collect_type_factories(scan, source);
}

fn collect_tree_type_factories(
    scan: *rules.Scan,
    io: std.Io,
    dir: std.Io.Dir,
    depth: usize,
) !void {
    if (depth > max_scan_depth) return error.SourceTreeTooDeep;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) {
            var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
            defer sub.close(io);
            try collect_tree_type_factories(scan, io, sub, depth + 1);
            continue;
        }
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
        const source = try read_source(scan.allocator, io, dir, entry.name);
        defer scan.allocator.free(source);
        try rules.collect_type_factories(scan, source);
    }
}

pub fn scan_repository(scan: *rules.Scan, io: std.Io) !void {
    try collect_root_type_factories(scan, io, "build.zig");
    {
        var src_dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
        defer src_dir.close(io);
        try collect_tree_type_factories(scan, io, src_dir, 0);
    }
    {
        var tests_dir = try std.Io.Dir.cwd().openDir(io, "tests", .{ .iterate = true });
        defer tests_dir.close(io);
        try collect_tree_type_factories(scan, io, tests_dir, 0);
    }
    {
        var bench_dir = try std.Io.Dir.cwd().openDir(io, "bench", .{ .iterate = true });
        defer bench_dir.close(io);
        try collect_tree_type_factories(scan, io, bench_dir, 0);
    }
    {
        var scripts_dir = try std.Io.Dir.cwd().openDir(io, "scripts", .{ .iterate = true });
        defer scripts_dir.close(io);
        try collect_tree_type_factories(scan, io, scripts_dir, 0);
    }
    try scan_root_file(scan, io, "build.zig");
    {
        var src_dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
        defer src_dir.close(io);
        try scan_source_tree(scan, io, src_dir, "", "src", 0, false);
    }
    {
        var bench_dir = try std.Io.Dir.cwd().openDir(io, "bench", .{ .iterate = true });
        defer bench_dir.close(io);
        try scan_source_tree(scan, io, bench_dir, "", "bench", 0, true);
    }
    {
        var scripts_dir = try std.Io.Dir.cwd().openDir(io, "scripts", .{ .iterate = true });
        defer scripts_dir.close(io);
        try scan_source_tree(scan, io, scripts_dir, "", "scripts", 0, true);
    }
    try scan_tests(scan, io, true);
}

pub fn scan_test_layout(scan: *rules.Scan, io: std.Io) !void {
    try scan_tests(scan, io, false);
}
