const std = @import("std");
const verify_release = @import("verify_release");
const Reporter = verify_release.Reporter;

const max_manifest_bytes: usize = 64 * 1024;
const clean_package_build_timeout_seconds: i64 = 300;

const manifest_paths_valid =
    "\"build.zig\", \"build.zig.zon\", \"src\", \"scripts\", " ++
    "\"CHANGELOG.md\", \"LICENSE\", \"README.md\"";

const package_file_names = [_][]const u8{
    "build.zig.zon",
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
};

fn make_manifest(
    allocator: std.mem.Allocator,
    minimum_zig_version: []const u8,
    dependencies: []const u8,
    paths: []const u8,
) ![:0]u8 {
    return allocator.printSentinel(
        \\.{{
        \\    .name = .tempus,
        \\    .version = "0.1.0",
        \\    .fingerprint = 0,
        \\    .minimum_zig_version = "{s}",
        \\    .dependencies = {s},
        \\    .paths = .{{ {s} }},
        \\}}
    ,
        .{ minimum_zig_version, dependencies, paths },
        0,
    );
}

fn expect_manifest_failure(source: [:0]const u8) !void {
    const reporter: Reporter = .{ .enabled = false };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const parsed = verify_release.parse_manifest(
        reporter,
        std.testing.allocator,
        arena_state.allocator(),
        source,
    ) catch |err| {
        try std.testing.expectEqual(error.VerifyFailed, err);
        return;
    };
    try std.testing.expectError(error.VerifyFailed, verify_release.verify_manifest(reporter, parsed));
}

fn write_archive_header(buffer: []u8, size_text: []const u8, terminator: []const u8) void {
    std.debug.assert(buffer.len == 68);
    std.debug.assert(size_text.len <= 10);
    std.debug.assert(terminator.len == 2);
    @memset(buffer, ' ');
    @memcpy(buffer[0..8], "!<arch>\n");
    @memcpy(buffer[56 .. 56 + size_text.len], size_text);
    @memcpy(buffer[66 .. 66 + terminator.len], terminator);
}

fn temp_prefix(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

fn copy_package_path(
    io: std.Io,
    allocator: std.mem.Allocator,
    source_dir: std.Io.Dir,
    dest_dir: std.Io.Dir,
    path: []const u8,
) !void {
    const stat = try source_dir.statFile(io, path, .{});
    switch (stat.kind) {
        .file => try std.Io.Dir.copyFile(source_dir, path, dest_dir, path, io, .{
            .make_path = true,
            .replace = true,
        }),
        .directory => {
            try dest_dir.createDirPath(io, path);
            var source = try source_dir.openDir(io, path, .{ .iterate = true });
            defer source.close(io);
            var iterator = source.iterate();
            while (try iterator.next(io)) |entry| {
                if (entry.kind != .file and entry.kind != .directory) {
                    return error.UnsupportedPackagePath;
                }
                const child = try std.fs.path.join(allocator, &.{ path, entry.name });
                defer allocator.free(child);
                try copy_package_path(io, allocator, source_dir, dest_dir, child);
            }
        },
        else => return error.UnsupportedPackagePath,
    }
}

test "Release: option parsing accepts explicit and inline values" {
    const reporter: Reporter = .{ .enabled = false };
    const defaults = try verify_release.parse_options(reporter, &.{});
    try std.testing.expectEqualStrings("zig-out", defaults.prefix);
    try std.testing.expectEqual(@as(?[]const u8, null), defaults.tag);
    try std.testing.expectEqual(@as(?[]const u8, null), defaults.library_name);

    const options = try verify_release.parse_options(reporter, &.{
        "--prefix",     "dist",
        "--tag=v0.1.0", "--library-name=libcustom.a",
    });
    try std.testing.expectEqualStrings("dist", options.prefix);
    try std.testing.expectEqualStrings("v0.1.0", options.tag.?);
    try std.testing.expectEqualStrings("libcustom.a", options.library_name.?);

    const inline_options = try verify_release.parse_options(reporter, &.{
        "--prefix=out",
        "--tag",
        "0.1.0",
        "--library-name",
        "tempus.lib",
    });
    try std.testing.expectEqualStrings("out", inline_options.prefix);
    try std.testing.expectEqualStrings("0.1.0", inline_options.tag.?);
    try std.testing.expectEqualStrings("tempus.lib", inline_options.library_name.?);
}

test "Release: option parsing rejects missing and invalid values" {
    const reporter: Reporter = .{ .enabled = false };
    const cases = [_][]const []const u8{
        &.{"--unknown"},
        &.{"--prefix"},
        &.{ "--prefix", "" },
        &.{"--prefix="},
        &.{"--tag"},
        &.{ "--tag", "" },
        &.{"--tag="},
        &.{"--library-name"},
        &.{ "--library-name", "" },
        &.{"--library-name="},
    };
    for (cases) |args| {
        try std.testing.expectError(error.VerifyFailed, verify_release.parse_options(reporter, args));
    }
}

test "Release: manifest parsing rejects dependencies and invalid package paths" {
    const reporter: Reporter = .{ .enabled = false };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const valid_source = try make_manifest(arena, "0.17.1", ".{}", manifest_paths_valid);
    const manifest = try verify_release.parse_manifest(reporter, std.testing.allocator, arena, valid_source);
    try verify_release.verify_manifest(reporter, manifest);
    try std.testing.expectEqualStrings("0.1.0", manifest.version);
    try std.testing.expectEqual(@as(usize, 7), manifest.paths.len);

    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{ .local = .{ .path = \"deps/local\" } }",
        manifest_paths_valid,
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{ .remote = .{ .url = \"https://example.invalid/dep.tar.gz\", .hash = \"x\" } }",
        manifest_paths_valid,
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.0",
        ".{}",
        manifest_paths_valid,
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        "\"build.zig\", \"build.zig.zon\", \"src\", \"CHANGELOG.md\", \"LICENSE\", \"README.md\"",
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        manifest_paths_valid ++ ", \"src\"",
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        manifest_paths_valid ++ ", \"/absolute\"",
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        manifest_paths_valid ++ ", \"../escape\"",
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        manifest_paths_valid ++ ", \"src\\\\windows\"",
    ));
    try expect_manifest_failure(try make_manifest(
        arena,
        "0.17.1",
        ".{}",
        manifest_paths_valid ++ ", \"\"",
    ));
    try expect_manifest_failure(".{ .name = .tempus, .version = \"0.1.0\" }");
}

test "Release: semantic version aligns manifest, changelog, readme, and tag" {
    const reporter: Reporter = .{ .enabled = false };
    const changelog = "# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - Unreleased\n";
    const readme = "Package version `0.1.0` is unreleased.\n";
    try verify_release.verify_version(reporter, "0.1.0", changelog, readme, null);
    try verify_release.verify_version(reporter, "0.1.0", changelog, readme, "0.1.0");
    try verify_release.verify_version(reporter, "0.1.0", changelog, "See tag `v0.1.0`.\n", "v0.1.0");
    try verify_release.verify_version(reporter, "0.1.0", changelog, "Version 0.1.0.\n", null);

    const bad_tags = [_][]const u8{ "v0.1.1", "0.1.1", "v0.1.0-rc.1", "vv0.1.0", "0.1", "" };
    for (bad_tags) |tag| {
        try std.testing.expectError(
            error.VerifyFailed,
            verify_release.verify_version(reporter, "0.1.0", changelog, readme, tag),
        );
    }

    const bad_changelogs = [_][]const u8{
        "# Changelog\n",
        "## [0.1.0\n",
        "## [Unreleased]\n",
        "## [0.2.0] - Unreleased\n",
        "## [0.2.0] - Unreleased\n## [0.1.0] - Unreleased\n",
    };
    for (bad_changelogs) |bad| {
        try std.testing.expectError(
            error.VerifyFailed,
            verify_release.verify_version(reporter, "0.1.0", bad, readme, null),
        );
    }

    const bad_readmes = [_][]const u8{
        "No version here.\n",
        "Version 10.1.0 only.\n",
        "Version 0.1.0-rc.1 only.\n",
        "Version 0.1.0.1 only.\n",
        "Version 0.2.0 only.\n",
    };
    for (bad_readmes) |bad| {
        try std.testing.expectError(
            error.VerifyFailed,
            verify_release.verify_version(reporter, "0.1.0", changelog, bad, null),
        );
    }

    try std.testing.expectError(
        error.VerifyFailed,
        verify_release.verify_version(reporter, "0.1", changelog, readme, null),
    );
}

test "Release: semver syntax accepts valid versions and rejects malformed ones" {
    const valid = [_][]const u8{
        "0.1.0",
        "1.2.3",
        "1.2.3-alpha.1",
        "1.2.3+build.5",
        "1.2.3-rc.1+build.5",
        "10.20.30",
    };
    for (valid) |version| {
        try std.testing.expect(verify_release.is_semver(version));
    }
    const invalid = [_][]const u8{
        "",
        "0.1",
        "0.1.0.0",
        "01.2.3",
        "0.02.3",
        "0.2.03",
        "1.2.3-",
        "1.2.3+",
        "1.2.3-01",
        "1.2.3+a..b",
        " 1.2.3",
        "1.2.3 ",
    };
    for (invalid) |version| {
        try std.testing.expect(!verify_release.is_semver(version));
    }
}

test "Release: archive validation rejects empty and malformed prefixes" {
    try std.testing.expect(!verify_release.valid_archive_prefix("", 0));
    try std.testing.expect(!verify_release.valid_archive_prefix("!<arch>\n", 8));
    var header: [68]u8 = undefined;
    write_archive_header(header[0..], "4", "`\n");
    try std.testing.expect(verify_release.valid_archive_prefix(header[0..], 72));
    try std.testing.expect(verify_release.valid_archive_prefix(header[0..], 4096));
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..67], 72));
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 71));

    write_archive_header(header[0..], "4", "`\n");
    header[0] = '?';
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));

    write_archive_header(header[0..], "0", "`\n");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
    write_archive_header(header[0..], "  ", "`\n");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
    write_archive_header(header[0..], "4x", "`\n");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
    write_archive_header(header[0..], "-4", "`\n");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
    write_archive_header(header[0..], "5", "`\n");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
    write_archive_header(header[0..], "4", "xx");
    try std.testing.expect(!verify_release.valid_archive_prefix(header[0..], 72));
}

test "Release: library verification rejects empty archives and accepts members" {
    const reporter: Reporter = .{ .enabled = false };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "lib");
    const prefix = try temp_prefix(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(prefix);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectError(
        error.VerifyFailed,
        verify_release.verify_library(reporter, io, arena, prefix, "tempus-test.a"),
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/tempus-test.a", .data = "!<arch>\n" });
    try std.testing.expectError(
        error.VerifyFailed,
        verify_release.verify_library(reporter, io, arena, prefix, "tempus-test.a"),
    );

    var archive: [72]u8 = undefined;
    write_archive_header(archive[0..68], "4", "`\n");
    @memset(archive[68..72], 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/tempus-test.a", .data = &archive });
    try verify_release.verify_library(reporter, io, arena, prefix, "tempus-test.a");
    try std.testing.expectError(
        error.VerifyFailed,
        verify_release.verify_library(reporter, io, arena, prefix, "missing.a"),
    );
}

test "Release: installed package metadata must match source files" {
    const reporter: Reporter = .{ .enabled = false };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "share/tempus");
    const prefix = try temp_prefix(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(prefix);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source_dir = std.Io.Dir.cwd();
    for (package_file_names) |name| {
        const dest_path = try std.fs.path.join(arena, &.{ "share", "tempus", name });
        try std.Io.Dir.copyFile(source_dir, name, tmp.dir, dest_path, io, .{
            .make_path = true,
            .replace = true,
        });
    }
    try verify_release.verify_package_files(reporter, io, arena, prefix);

    try tmp.dir.writeFile(io, .{
        .sub_path = "share/tempus/CHANGELOG.md",
        .data = "changed\n",
    });
    try std.testing.expectError(
        error.VerifyFailed,
        verify_release.verify_package_files(reporter, io, arena, prefix),
    );
}

test "Release: clean source package builds from manifest paths subset" {
    const reporter: Reporter = .{ .enabled = false };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const manifest_source = try std.Io.Dir.cwd().readFileAllocOptions(
        io,
        "build.zig.zon",
        gpa,
        .limited(max_manifest_bytes),
        .of(u8),
        0,
    );
    defer gpa.free(manifest_source);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const manifest = try verify_release.parse_manifest(reporter, gpa, arena_state.allocator(), manifest_source);
    try verify_release.verify_manifest(reporter, manifest);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source_dir = std.Io.Dir.cwd();
    for (manifest.paths) |path| {
        try copy_package_path(io, gpa, source_dir, tmp.dir, path);
    }

    const prefix = try temp_prefix(gpa, &tmp);
    defer gpa.free(prefix);
    const build_timeout: std.Io.Timeout = .{
        .deadline = std.Io.Clock.Timestamp.fromNow(io, .{
            .raw = .fromSeconds(clean_package_build_timeout_seconds),
            .clock = .awake,
        }),
    };
    const result = std.process.run(gpa, io, .{
        .argv = &.{ "zig", "build", "--cache-dir", ".zig-cache", "verify-release" },
        .cwd = .{ .path = prefix },
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(256 * 1024),
        .timeout = build_timeout,
    }) catch |err| {
        std.debug.print("clean package verification failed to run: {t}\n", .{err});
        return err;
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("clean package verification failed:\n{s}\n{s}\n", .{
            result.stdout,
            result.stderr,
        });
    }
    try std.testing.expect(result.term.success());
}
