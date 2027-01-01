//! Verify semantic version consistency and staged release artifacts.

const std = @import("std");
const builtin = @import("builtin");

const max_manifest_bytes: usize = 64 * 1024;
const max_document_bytes: usize = 1024 * 1024;
const archive_magic = "!<arch>\n";
const archive_header_len: usize = 60;
const archive_prefix_len: usize = archive_magic.len + archive_header_len;

const required_package_paths = [_][]const u8{
    "build.zig",
    "build.zig.zon",
    "src",
    "scripts",
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
};

const package_files = [_][]const u8{
    "build.zig.zon",
    "CHANGELOG.md",
    "LICENSE",
    "README.md",
};

pub const Options = struct {
    prefix: []const u8 = "zig-out",
    tag: ?[]const u8 = null,
    library_name: ?[]const u8 = null,
};

pub const Manifest = struct {
    name: enum { tempus },
    version: []const u8,
    fingerprint: u64,
    minimum_zig_version: []const u8,
    // An empty struct makes any declared dependency fail ZON parsing.
    dependencies: struct {},
    paths: []const []const u8,
};

pub const Reporter = struct {
    enabled: bool = true,

    fn fail(self: Reporter, comptime format: []const u8, args: anytype) error{VerifyFailed} {
        if (self.enabled) std.log.err("verify-release: " ++ format, args);
        return error.VerifyFailed;
    }
};

fn read_required(
    reporter: Reporter,
    io: std.Io,
    arena: std.mem.Allocator,
    path: []const u8,
    limit: usize,
) ![:0]u8 {
    return std.Io.Dir.cwd().readFileAllocOptions(
        io,
        path,
        arena,
        .limited(limit),
        .of(u8),
        0,
    ) catch |err| {
        return reporter.fail("cannot read {s}: {s}", .{ path, @errorName(err) });
    };
}

pub fn parse_options(reporter: Reporter, args: []const []const u8) !Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.startsWith(u8, arg, "--prefix=")) {
            options.prefix = arg["--prefix=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--prefix")) {
            index += 1;
            if (index >= args.len) return reporter.fail("missing value for --prefix", .{});
            options.prefix = args[index];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--tag=")) {
            options.tag = arg["--tag=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--tag")) {
            index += 1;
            if (index >= args.len) return reporter.fail("missing value for --tag", .{});
            options.tag = args[index];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--library-name=")) {
            options.library_name = arg["--library-name=".len..];
            continue;
        }
        if (std.mem.eql(u8, arg, "--library-name")) {
            index += 1;
            if (index >= args.len) return reporter.fail("missing value for --library-name", .{});
            options.library_name = args[index];
            continue;
        }
        return reporter.fail("unknown argument {s}", .{arg});
    }
    if (options.prefix.len == 0) return reporter.fail("empty --prefix", .{});
    if (options.tag) |tag| {
        if (tag.len == 0) return reporter.fail("empty --tag", .{});
    }
    if (options.library_name) |name| {
        if (name.len == 0) return reporter.fail("empty --library-name", .{});
    }
    return options;
}

pub fn parse_manifest(
    reporter: Reporter,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: [:0]const u8,
) !Manifest {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Manifest, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.ParseZon => return reporter.fail(
            "build.zig.zon is invalid or declares dependencies",
            .{},
        ),
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn valid_package_path(path: []const u8) bool {
    if (path.len == 0) return false;
    if (std.fs.path.isAbsolute(path)) return false;
    if (std.mem.indexOfScalar(u8, path, '\\') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".")) return false;
        if (std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

pub fn verify_manifest(reporter: Reporter, manifest: Manifest) !void {
    if (!std.mem.eql(u8, manifest.minimum_zig_version, "0.17.1")) {
        return reporter.fail(
            "manifest minimum_zig_version is not 0.17.1: {s}",
            .{manifest.minimum_zig_version},
        );
    }
    if (manifest.paths.len == 0) {
        return reporter.fail("manifest declares no package paths", .{});
    }
    for (manifest.paths, 0..) |path, index| {
        if (!valid_package_path(path)) {
            return reporter.fail("manifest package path is invalid: {s}", .{path});
        }
        for (manifest.paths[0..index]) |prior| {
            if (std.mem.eql(u8, path, prior)) {
                return reporter.fail("manifest package path is duplicated: {s}", .{path});
            }
        }
    }
    for (required_package_paths) |required| {
        var found = false;
        for (manifest.paths) |path| {
            if (std.mem.eql(u8, path, required)) {
                found = true;
                break;
            }
        }
        if (!found) {
            return reporter.fail("manifest package paths are missing required entry: {s}", .{required});
        }
    }
}

pub fn verify_manifest_sources(reporter: Reporter, io: std.Io, paths: []const []const u8) !void {
    const dir = std.Io.Dir.cwd();
    for (paths) |path| {
        dir.access(io, path, .{}) catch |err| {
            return reporter.fail("manifest package path does not exist: {s}: {s}", .{
                path,
                @errorName(err),
            });
        };
    }
}

fn valid_identifier(identifier: []const u8, numeric_leading_zero_allowed: bool) bool {
    if (identifier.len == 0) return false;
    var all_digits = true;
    for (identifier) |byte| {
        if (std.ascii.isDigit(byte)) continue;
        all_digits = false;
        if (std.ascii.isAlphanumeric(byte)) continue;
        if (byte == '-') continue;
        return false;
    }
    if (all_digits and !numeric_leading_zero_allowed) {
        if (identifier.len > 1 and identifier[0] == '0') return false;
    }
    return true;
}

fn valid_identifiers(value: []const u8, numeric_leading_zero_allowed: bool) bool {
    if (value.len == 0) return false;
    var parts = std.mem.splitScalar(u8, value, '.');
    while (parts.next()) |part| {
        if (!valid_identifier(part, numeric_leading_zero_allowed)) return false;
    }
    return true;
}

fn valid_core_number(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value.len > 1 and value[0] == '0') return false;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    return true;
}

pub fn is_semver(version: []const u8) bool {
    if (version.len == 0) return false;
    var remaining = version;
    if (std.mem.indexOfScalar(u8, remaining, '+')) |plus| {
        if (!valid_identifiers(remaining[plus + 1 ..], true)) return false;
        remaining = remaining[0..plus];
    }
    if (std.mem.indexOfScalar(u8, remaining, '-')) |dash| {
        if (!valid_identifiers(remaining[dash + 1 ..], false)) return false;
        remaining = remaining[0..dash];
    }
    var core = std.mem.splitScalar(u8, remaining, '.');
    var components: usize = 0;
    while (core.next()) |component| {
        if (!valid_core_number(component)) return false;
        components += 1;
    }
    return components == 3;
}

fn extract_changelog_version(reporter: Reporter, changelog: []const u8) ![]const u8 {
    var lines = std.mem.splitScalar(u8, changelog, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (!std.mem.startsWith(u8, line, "## [")) continue;
        const start = "## [".len;
        const end = std.mem.indexOfScalarPos(u8, line, start, ']') orelse {
            return reporter.fail("malformed changelog heading: {s}", .{line});
        };
        const version = line[start..end];
        if (std.mem.eql(u8, version, "Unreleased")) continue;
        if (!is_semver(version)) {
            return reporter.fail("changelog heading is not semantic versioning: {s}", .{version});
        }
        return version;
    }
    return reporter.fail("CHANGELOG.md has no semantic version heading", .{});
}

fn semver_token_char(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '.' or byte == '+' or byte == '-';
}

fn version_after_boundary(text: []const u8, end: usize) bool {
    if (end >= text.len) return true;
    const byte = text[end];
    if (!semver_token_char(byte)) return true;
    if (byte != '.') return false;
    const next = end + 1;
    return next >= text.len or !semver_token_char(text[next]);
}

fn text_mentions_version(text: []const u8, version: []const u8) bool {
    if (version.len == 0) return false;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, text, start, version)) |index| {
        const before_index = if (index > 0 and text[index - 1] == 'v') index - 1 else index;
        const before_ok = before_index == 0 or !semver_token_char(text[before_index - 1]);
        if (before_ok and version_after_boundary(text, index + version.len)) return true;
        start = index + 1;
    }
    return false;
}

pub fn verify_version(
    reporter: Reporter,
    manifest_version: []const u8,
    changelog: []const u8,
    readme: []const u8,
    tag: ?[]const u8,
) !void {
    if (!is_semver(manifest_version)) {
        return reporter.fail("manifest version is not semantic versioning: {s}", .{manifest_version});
    }
    const changelog_version = try extract_changelog_version(reporter, changelog);
    if (!std.mem.eql(u8, manifest_version, changelog_version)) {
        return reporter.fail(
            "manifest version {s} does not match latest changelog version {s}",
            .{ manifest_version, changelog_version },
        );
    }
    if (!text_mentions_version(readme, manifest_version)) {
        return reporter.fail(
            "README.md does not mention manifest version {s}",
            .{manifest_version},
        );
    }
    if (tag) |actual_tag| {
        const plain_matches = std.mem.eql(u8, actual_tag, manifest_version);
        const prefixed_matches = actual_tag.len == manifest_version.len + 1 and
            actual_tag[0] == 'v' and
            std.mem.eql(u8, actual_tag[1..], manifest_version);
        if (!plain_matches and !prefixed_matches) {
            return reporter.fail(
                "release tag {s} does not match manifest version {s}",
                .{ actual_tag, manifest_version },
            );
        }
    }
}

pub fn valid_archive_prefix(prefix: []const u8, file_size: u64) bool {
    if (prefix.len < archive_prefix_len) return false;
    if (!std.mem.eql(u8, prefix[0..archive_magic.len], archive_magic)) return false;
    const header = prefix[archive_magic.len..archive_prefix_len];
    if (!std.mem.eql(u8, header[58..60], "`\n")) return false;
    const size_text = std.mem.trim(u8, header[48..58], " ");
    if (size_text.len == 0) return false;
    for (size_text) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    const member_size = std.fmt.parseInt(u64, size_text, 10) catch return false;
    if (member_size == 0) return false;
    if (file_size < archive_prefix_len) return false;
    return member_size <= file_size - archive_prefix_len;
}

pub fn verify_library(
    reporter: Reporter,
    io: std.Io,
    arena: std.mem.Allocator,
    prefix: []const u8,
    library_name_override: ?[]const u8,
) !void {
    const library_name = library_name_override orelse if (builtin.os.tag == .windows)
        "tempus.lib"
    else
        "libtempus.a";
    const library_path = try std.fs.path.join(arena, &.{ prefix, "lib", library_name });
    const stat = std.Io.Dir.cwd().statFile(io, library_path, .{}) catch |err| {
        return reporter.fail("missing static library artifact {s}: {s}", .{
            library_path,
            @errorName(err),
        });
    };
    if (stat.kind != .file) {
        return reporter.fail("static library artifact is not a file: {s}", .{library_path});
    }
    if (stat.size < archive_prefix_len) {
        return reporter.fail("static library artifact is empty or too small: {s}", .{library_path});
    }
    var file = std.Io.Dir.cwd().openFile(io, library_path, .{}) catch |err| {
        return reporter.fail("cannot open static library artifact {s}: {s}", .{
            library_path,
            @errorName(err),
        });
    };
    defer file.close(io);
    var prefix_bytes: [archive_prefix_len]u8 = undefined;
    var filled: usize = 0;
    while (filled < prefix_bytes.len) {
        var buffers = [_][]u8{prefix_bytes[filled..]};
        const count = file.readStreaming(io, buffers[0..]) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return reporter.fail("cannot read static library artifact {s}: {s}", .{
                library_path,
                @errorName(err),
            }),
        };
        if (count == 0) break;
        filled += count;
    }
    if (filled != archive_prefix_len or
        !valid_archive_prefix(prefix_bytes[0..filled], stat.size))
    {
        return reporter.fail("static library artifact has invalid or empty archive header: {s}", .{
            library_path,
        });
    }
}

pub fn verify_package_files(
    reporter: Reporter,
    io: std.Io,
    arena: std.mem.Allocator,
    prefix: []const u8,
) !void {
    for (package_files) |name| {
        const source = try read_required(reporter, io, arena, name, max_document_bytes);
        if (source.len == 0) return reporter.fail("source package file is empty: {s}", .{name});
        const installed_path = try std.fs.path.join(arena, &.{ prefix, "share", "tempus", name });
        const installed = try read_required(reporter, io, arena, installed_path, max_document_bytes);
        if (!std.mem.eql(u8, source, installed)) {
            return reporter.fail("installed package file differs from source: {s}", .{name});
        }
    }
}

pub fn main(init: std.process.Init) !u8 {
    run(init) catch |err| switch (err) {
        // Diagnostics are emitted by the reporter; returning a status avoids
        // an extra Zig error line and return trace for expected verification failures.
        error.VerifyFailed => return 1,
        else => |unexpected| return unexpected,
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    const reporter: Reporter = .{};
    const options = try parse_options(reporter, args[1..]);

    const manifest_source = try read_required(reporter, io, arena, "build.zig.zon", max_manifest_bytes);
    const manifest = try parse_manifest(reporter, gpa, arena, manifest_source);
    try verify_manifest(reporter, manifest);
    try verify_manifest_sources(reporter, io, manifest.paths);

    const changelog = try read_required(reporter, io, arena, "CHANGELOG.md", max_document_bytes);
    const readme = try read_required(reporter, io, arena, "README.md", max_document_bytes);
    try verify_version(reporter, manifest.version, changelog, readme, options.tag);
    try verify_library(reporter, io, arena, options.prefix, options.library_name);
    try verify_package_files(reporter, io, arena, options.prefix);

    const message = try arena.print(
        "verify-release: version {s} and artifacts in {s} verified\n",
        .{ manifest.version, options.prefix },
    );
    try std.Io.File.stdout().writeStreamingAll(io, message);
}
