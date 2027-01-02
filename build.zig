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

fn parse_bench_optimize(value: []const u8) std.lang.Optimize {
    return if (std.mem.eql(u8, value, "safe"))
        .safe
    else if (std.mem.eql(u8, value, "fast"))
        .fast
    else
        @panic("invalid -Dbench-optimize: expected safe or fast");
}

fn parse_diagnostics_optimize(value: []const u8) std.lang.Optimize {
    return if (std.mem.eql(u8, value, "safe"))
        .safe
    else if (std.mem.eql(u8, value, "fast"))
        .fast
    else
        @panic("invalid -Ddiagnostics-optimize: expected safe or fast");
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

    const perf_workloads = b.createModule(.{
        .root_source_file = b.path("tests/perf-test/workloads.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tempus", .module = tempus },
        },
    });

    const memory_profile = b.createModule(.{
        .root_source_file = b.path("bench/memory_profile.zig"),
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
            .{ .name = "perf_workloads", .module = perf_workloads },
            .{ .name = "memory_profile", .module = memory_profile },
        },
    });
    const tempus_import = root.import_table.get("tempus") orelse @panic("missing tempus import");
    std.debug.assert(tempus_import.optimize == root.optimize);
    const support_import = root.import_table.get("support") orelse @panic("missing support import");
    std.debug.assert(support_import.optimize == root.optimize);
    const workloads_import = root.import_table.get("perf_workloads") orelse @panic("missing perf_workloads import");
    std.debug.assert(workloads_import.optimize == root.optimize);
    const profile_import = root.import_table.get("memory_profile") orelse @panic("missing memory_profile import");
    std.debug.assert(profile_import.optimize == root.optimize);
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
    b.installFile("build.zig.zon", "share/tempus/build.zig.zon");
    b.installFile("CHANGELOG.md", "share/tempus/CHANGELOG.md");
    b.installFile("LICENSE", "share/tempus/LICENSE");
    b.installFile("README.md", "share/tempus/README.md");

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

    const bench_optimize_opt = b.option(
        []const u8,
        "bench-optimize",
        "Benchmark optimize mode: safe (default) or fast",
    ) orelse "safe";
    const bench_optimize = parse_bench_optimize(bench_optimize_opt);

    const bench_tempus = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = bench_optimize,
    });
    link_platform(bench_tempus, target);
    const bench_counting = b.createModule(.{
        .root_source_file = b.path("tests/support/counting_allocator.zig"),
        .target = target,
        .optimize = bench_optimize,
    });
    const bench_workloads = b.createModule(.{
        .root_source_file = b.path("tests/perf-test/workloads.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "tempus", .module = bench_tempus },
        },
    });
    const bench_root = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "tempus", .module = bench_tempus },
            .{ .name = "perf_workloads", .module = bench_workloads },
            .{ .name = "counting_allocator", .module = bench_counting },
        },
    });
    link_platform(bench_root, target);
    const bench_exe = b.addExecutable(.{
        .name = "tempus-bench",
        .root_module = bench_root,
    });

    const bench_section = b.option([]const u8, "bench-section", "Benchmark section: all, simd, backends, parity");
    const bench_workload = b.option([]const u8, "bench-workload", "Benchmark workload filter");
    const bench_backend = b.option([]const u8, "bench-backend", "Benchmark Linux backend choice");

    const bench_run = b.addRunArtifact(bench_exe);
    if (bench_section) |value| bench_run.addArg(b.fmt("--section={s}", .{value}));
    if (bench_workload) |value| bench_run.addArg(b.fmt("--workload={s}", .{value}));
    if (bench_backend) |value| bench_run.addArg(b.fmt("--backend={s}", .{value}));

    const bench_step = b.step(
        "bench",
        "Run SIMD and backend benchmarks (ReleaseSafe by default; -Dbench-optimize=fast selects ReleaseFast)",
    );
    bench_step.dependOn(&bench_run.step);

    const bench_install_artifact = b.addInstallArtifact(bench_exe, .{});
    const bench_install_step = b.step(
        "bench-install",
        "Build and install the tempus-bench executable without altering package metadata",
    );
    bench_install_step.dependOn(&bench_install_artifact.step);

    const optional_bench_root = b.createModule(.{
        .root_source_file = b.path("bench/io_uring_optional_bench.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "tempus", .module = bench_tempus },
        },
    });
    link_platform(optional_bench_root, target);
    const optional_bench_exe = b.addExecutable(.{
        .name = "tempus-io-uring-optional-bench",
        .root_module = optional_bench_root,
    });
    const optional_bench_step = b.step(
        "bench-optional",
        "Run the Linux io_uring optional-feature benchmark (ReleaseSafe by default)",
    );
    const optional_bench_run = b.addRunArtifact(optional_bench_exe);
    optional_bench_step.dependOn(&optional_bench_run.step);
    const optional_bench_install_artifact = b.addInstallArtifact(optional_bench_exe, .{});
    const optional_bench_install_step = b.step(
        "bench-optional-install",
        "Install the io_uring optional benchmark executable without altering package metadata",
    );
    optional_bench_install_step.dependOn(&optional_bench_install_artifact.step);

    const profile_root = b.createModule(.{
        .root_source_file = b.path("bench/io_uring_profile.zig"),
        .target = target,
        .optimize = bench_optimize,
        .imports = &.{
            .{ .name = "tempus", .module = bench_tempus },
            .{ .name = "perf_workloads", .module = bench_workloads },
        },
    });
    link_platform(profile_root, target);
    const profile_exe = b.addExecutable(.{
        .name = "tempus-io-uring-profile",
        .root_module = profile_root,
    });
    const profile_install_artifact = b.addInstallArtifact(profile_exe, .{});
    const profile_install_step = b.step(
        "profile-install",
        "Install the io_uring perf_event profile executable without altering package metadata",
    );
    profile_install_step.dependOn(&profile_install_artifact.step);

    const check_step = b.step(
        "check",
        "Type-check the library, tests, bench, and Linux diagnostic drivers",
    );
    check_step.dependOn(&lib.step);
    check_step.dependOn(&test_debug.step);
    check_step.dependOn(&test_safe.step);
    check_step.dependOn(&bench_exe.step);
    check_step.dependOn(&optional_bench_exe.step);
    check_step.dependOn(&profile_exe.step);

    const diagnostics_optimize_opt = b.option(
        []const u8,
        "diagnostics-optimize",
        "Diagnostic driver optimize mode: safe or fast (default fast)",
    ) orelse "fast";
    const diagnostics_optimize = parse_diagnostics_optimize(diagnostics_optimize_opt);
    const diagnostics_step = b.step(
        "diagnostics",
        "Build the profiling and controlled-variant diagnostic drivers",
    );
    const diagnostic_drivers = [_]struct {
        name: []const u8,
        root: []const u8,
    }{
        .{ .name = "tempus-diagnostic-phase", .root = "bench/diagnostics/phase.zig" },
        .{ .name = "tempus-diagnostic-producer", .root = "bench/diagnostics/producer.zig" },
        .{ .name = "tempus-diagnostic-gate", .root = "bench/diagnostics/gate.zig" },
        .{ .name = "tempus-diagnostic-variants", .root = "bench/diagnostics/variants.zig" },
    };
    for (diagnostic_drivers) |driver| {
        const diagnostic_tempus = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = diagnostics_optimize,
        });
        link_platform(diagnostic_tempus, target);
        const diagnostic_workloads = b.createModule(.{
            .root_source_file = b.path("tests/perf-test/workloads.zig"),
            .target = target,
            .optimize = diagnostics_optimize,
            .imports = &.{
                .{ .name = "tempus", .module = diagnostic_tempus },
            },
        });
        const diagnostic_root = b.createModule(.{
            .root_source_file = b.path(driver.root),
            .target = target,
            .optimize = diagnostics_optimize,
            .imports = &.{
                .{ .name = "tempus", .module = diagnostic_tempus },
                .{ .name = "perf_workloads", .module = diagnostic_workloads },
            },
        });
        link_platform(diagnostic_root, target);
        const diagnostic_exe = b.addExecutable(.{
            .name = driver.name,
            .root_module = diagnostic_root,
        });
        const diagnostic_install = b.addInstallArtifact(diagnostic_exe, .{});
        diagnostics_step.dependOn(&diagnostic_install.step);
        if (target.result.os.tag == .linux) check_step.dependOn(&diagnostic_exe.step);
    }

    const package_step = b.step("package", "Build the library and install package metadata");
    package_step.dependOn(b.getInstallStep());

    const verify_python = if (b.graph.host.result.os.tag == .windows) "python" else "python3";
    const verify_run = b.addSystemCommand(&.{ verify_python, "scripts/verify_release.py" });
    verify_run.setCwd(b.path("."));
    const install_prefix: std.Build.LazyPath = .{
        .relative = .{ .base = .install_prefix },
    };
    verify_run.addDirectoryArg2(install_prefix, .{ .prefix = "--prefix=" });
    const library_name = if (target.result.os.tag == .windows) "tempus.lib" else "libtempus.a";
    verify_run.addArg(b.fmt("--library-name={s}", .{library_name}));
    verify_run.step.dependOn(package_step);
    const verify_step = b.step(
        "verify-release",
        "Verify semantic version consistency and installed release artifacts (development only)",
    );
    verify_step.dependOn(&verify_run.step);
}
