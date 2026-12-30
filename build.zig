const std = @import("std");

fn link_platform(module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    switch (target.result.os.tag) {
        .windows => {
            module.linkSystemLibrary("ws2_32", .{ .use_pkg_config = .no });
            module.linkSystemLibrary("bcrypt", .{ .use_pkg_config = .no });
        },
        .linux,
        .macos,
        .freebsd,
        .netbsd,
        .openbsd,
        .dragonfly,
        .illumos,
        .haiku,
        => module.link_libc = true,
        else => {},
    }
}

fn test_root_module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const tempus = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    link_platform(tempus, target);

    const support = b.createModule(.{
        .root_source_file = b.path("tests/support.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tempus", .module = tempus },
        },
    });

    const root = b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tempus", .module = tempus },
            .{ .name = "support", .module = support },
        },
    });
    const tempus_import = root.import_table.get("tempus") orelse @panic("missing tempus import");
    std.debug.assert(tempus_import.optimize == root.optimize);
    const support_import = root.import_table.get("support") orelse @panic("missing support import");
    std.debug.assert(support_import.optimize == root.optimize);
    return root;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("tempus", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    link_platform(mod, target);

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "tempus",
        .root_module = mod,
    });
    b.installArtifact(lib);

    const test_debug = b.addTest(.{
        .name = "tempus-test-debug",
        .root_module = test_root_module(b, target, .debug),
    });
    const test_safe = b.addTest(.{
        .name = "tempus-test-safe",
        .root_module = test_root_module(b, target, .safe),
    });

    const run_test_debug = b.addRunArtifact(test_debug);
    const run_test_safe = b.addRunArtifact(test_safe);
    run_test_debug.setCwd(b.path("."));
    run_test_safe.setCwd(b.path("."));

    const test_step = b.step("test", "Run the Debug and ReleaseSafe test suites");
    test_step.dependOn(&run_test_debug.step);
    test_step.dependOn(&run_test_safe.step);

    const test_debug_step = b.step("test-debug", "Run only the Debug test suite");
    test_debug_step.dependOn(&run_test_debug.step);

    const check_step = b.step("check", "Type-check the library and tests");
    check_step.dependOn(&lib.step);
    check_step.dependOn(&test_debug.step);
    check_step.dependOn(&test_safe.step);
}
