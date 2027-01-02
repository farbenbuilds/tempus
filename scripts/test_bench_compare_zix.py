"""Zix comparison coverage: fallback skip records and pinned harness surface."""

import json
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import bench_compare
from bench_compare import runner, setup_competitors

ROOT = pathlib.Path(__file__).resolve().parents[1]
TEMPUS_SHA = "1" * 40


def _completed(stdout="", stderr="", returncode=0):
    return SimpleNamespace(returncode=returncode, stdout=stdout, stderr=stderr)


def _zix_fallback_payload(workload, reason="io_uring_unavailable"):
    return json.dumps({
        "library": "zix",
        "backend": "io_uring",
        "revision": bench_compare.COMPETITORS["zix"]["revision"],
        "optimize_mode": "ReleaseFast",
        "workload": workload,
        "spec": dict(bench_compare.WORKLOAD_SPECS[workload]),
        "outcome": {"completed": 0, "bytes": 0, "failures": 0},
        "stats": {
            "elapsed_ns": 0,
            "throughput_ops_per_sec": 0,
            "p50_ns": 0,
            "p99_ns": 0,
            "peak_rss_bytes": 0,
        },
        "skipped": True,
        "reason": reason,
    })


class ZixFallbackTest(unittest.TestCase):
    def test_io_uring_fallback_records_are_skipped_under_io_uring_label(self):
        def fake_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            workload = [a for a in command if a.startswith("--workload=")][0]
            workload = workload.split("=", 1)[1]
            return _completed(stdout=_zix_fallback_payload(workload) + "\n")

        with tempfile.TemporaryDirectory() as directory:
            bin_dir = pathlib.Path(directory) / "bin"
            bin_dir.mkdir()
            (bin_dir / "zix-bench").write_text("")
            artifact = runner.run_comparison(
                cache_dir=directory,
                trials=1,
                timeout=5,
                workloads=["tcp_echo", "udp_exchange"],
                libraries=["zix"],
                use_strace=False,
                repo_root=directory,
                run=fake_run,
            )
        self.assertEqual(artifact["revisions"]["zix"], bench_compare.COMPETITORS["zix"]["revision"])
        self.assertEqual(len(artifact["records"]), 2)
        for record in artifact["records"]:
            with self.subTest(workload=record["workload"]):
                self.assertTrue(record["skipped"])
                self.assertEqual(record["backend"], "io_uring")
                self.assertEqual(record["reason"], "io_uring_unavailable")
                self.assertEqual(record["syscalls_source"], "skipped")

    def test_zix_harness_probes_real_backend_and_uses_native_servers(self):
        harness_dir = setup_competitors.HARNESS_DIR
        common = (harness_dir / "zix_common.zig").read_text(encoding="ascii")
        tcp = (harness_dir / "zix_tcp.zig").read_text(encoding="ascii")
        udp = (harness_dir / "zix_udp.zig").read_text(encoding="ascii")
        bench = (harness_dir / "zix_bench.zig").read_text(encoding="ascii")
        self.assertIn("IoUring.init(4096, 0)", common)
        self.assertIn("IoUring.init(256, 0)", common)
        self.assertIn("error.ZixIoUringUnavailable", tcp)
        self.assertIn("error.ZixIoUringUnavailable", udp)
        self.assertIn('"io_uring_unavailable"', bench)
        self.assertIn('.workers = 1', tcp)
        self.assertIn('.workers = 1', udp)
        self.assertIn('.dispatch_model = .URING', tcp)
        self.assertIn('.dispatch_model = .URING', udp)
        self.assertNotIn("std.process.spawn", tcp)
        self.assertNotIn("std.process.spawn", udp)
        self.assertNotIn("std.process.spawn", bench)
        self.assertIn("log_capture", common)
        self.assertIn("Falling back to EPOLL", common)
        self.assertIn("falls back to epoll", common)
        self.assertIn("std_options", bench)
        self.assertIn('"io_uring_fallback_detected"', bench)
        self.assertIn("setup_ns", bench)
        self.assertIn("probe_ns", bench)
        self.assertIn("std.Thread.spawn", tcp)
        self.assertIn("std.Thread.spawn", udp)
        self.assertNotIn("client: zix.Tcp.Client", tcp)
        self.assertIn("ZixFrameHandlerFailed", tcp)
        self.assertIn("handler_failed", tcp)
        self.assertIn("max_bind_attempts", tcp)
        self.assertIn("max_bind_attempts", udp)


def _zix_measured_payload(workload, setup_ns=None, probe_ns=None):
    spec = bench_compare.WORKLOAD_SPECS[workload]
    stats = {
        "elapsed_ns": 1000,
        "throughput_ops_per_sec": 2000,
        "p50_ns": 100,
        "p99_ns": 200,
        "peak_rss_bytes": 4096,
    }
    if setup_ns is not None:
        stats["setup_ns"] = setup_ns
    if probe_ns is not None:
        stats["probe_ns"] = probe_ns
    return json.dumps({
        "library": "zix",
        "backend": "io_uring",
        "revision": bench_compare.COMPETITORS["zix"]["revision"],
        "optimize_mode": "ReleaseFast",
        "workload": workload,
        "spec": dict(spec),
        "outcome": {
            "completed": spec["iterations"],
            "bytes": bench_compare.expected_bytes(workload, spec),
            "failures": 0,
        },
        "stats": stats,
        "skipped": False,
        "reason": "",
    })


def _make_zix_cache(directory):
    bin_dir = pathlib.Path(directory) / "bin"
    bin_dir.mkdir()
    (bin_dir / "zix-bench").write_text("")
    return pathlib.Path(directory)


class ZixPostProbeFallbackTest(unittest.TestCase):
    def test_post_probe_fallback_stderr_marks_trial_skipped(self):
        def fake_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            workload = [a for a in command if a.startswith("--workload=")][0]
            workload = workload.split("=", 1)[1]
            return _completed(
                stdout=_zix_measured_payload(workload) + "\n",
                stderr=(
                    "warning(zix_tcp): io_uring unavailable (EINVAL): "
                    "Falling back to EPOLL (framed adapter).\n"
                ),
            )

        with tempfile.TemporaryDirectory() as directory:
            cache = _make_zix_cache(directory)
            artifact = runner.run_comparison(
                cache_dir=cache,
                trials=1,
                timeout=5,
                workloads=["tcp_echo"],
                libraries=["zix"],
                use_strace=False,
                repo_root=directory,
                run=fake_run,
            )
        record = artifact["records"][0]
        self.assertTrue(record["skipped"])
        self.assertEqual(record["reason"], "io_uring_fallback_detected")
        self.assertEqual(record["syscalls_source"], "skipped")

    def test_traced_trial_fallback_is_rejected(self):
        def fake_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            if command[0] == "strace":
                if "true" in command:
                    return _completed()
                self.assertEqual(
                    (kwargs.get("env") or {}).get("BENCH_ZIX_SKIP_PROBE"), "1"
                )
                return _completed(
                    stdout=_zix_measured_payload("tcp_echo") + "\n",
                    stderr=(
                        "100.00 0.001 20 50 total\n"
                        "warning(zix_tcp): io_uring unavailable (EINVAL): "
                        "Falling back to EPOLL (framed adapter).\n"
                    ),
                )
            return _completed(
                stdout=_zix_measured_payload("tcp_echo") + "\n",
                stderr="",
            )

        with tempfile.TemporaryDirectory() as directory:
            cache = _make_zix_cache(directory)
            with self.assertRaisesRegex(runner.RunnerError, "fallback"):
                runner.run_comparison(
                    cache_dir=cache,
                    trials=1,
                    timeout=5,
                    workloads=["tcp_echo"],
                    libraries=["zix"],
                    use_strace=True,
                    strace="strace",
                    repo_root=directory,
                    run=fake_run,
                )

    def test_traced_trial_skipped_payload_is_rejected(self):
        def fake_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            if command[0] == "strace":
                if "true" in command:
                    return _completed()
                return _completed(
                    stdout=_zix_fallback_payload(
                        "tcp_echo", "io_uring_unavailable"
                    ) + "\n",
                    stderr="100.00 0.001 20 50 total\n",
                )
            return _completed(stdout=_zix_measured_payload("tcp_echo") + "\n")

        with tempfile.TemporaryDirectory() as directory:
            cache = _make_zix_cache(directory)
            with self.assertRaisesRegex(runner.RunnerError, "skipped during strace"):
                runner.run_comparison(
                    cache_dir=cache,
                    trials=1,
                    timeout=5,
                    workloads=["tcp_echo"],
                    libraries=["zix"],
                    use_strace=True,
                    strace="strace",
                    repo_root=directory,
                    run=fake_run,
                )

    def test_zix_startup_failure_and_timeout_surface_runner_errors(self):
        def failing_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            return _completed(
                stderr="error: zix tcp_echo failed: ZixServerFailed\n",
                returncode=1,
            )

        def timing_out(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            raise subprocess.TimeoutExpired(command, kwargs.get("timeout"))

        with tempfile.TemporaryDirectory() as directory:
            cache = _make_zix_cache(directory)
            with self.assertRaisesRegex(
                runner.RunnerError, "ZixServerFailed"
            ):
                runner.run_comparison(
                    cache_dir=cache,
                    trials=1,
                    timeout=5,
                    workloads=["tcp_echo"],
                    libraries=["zix"],
                    use_strace=False,
                    repo_root=directory,
                    run=failing_run,
                )
            with self.assertRaisesRegex(runner.RunnerError, "timed out"):
                runner.run_comparison(
                    cache_dir=cache,
                    trials=1,
                    timeout=5,
                    workloads=["tcp_echo"],
                    libraries=["zix"],
                    use_strace=False,
                    repo_root=directory,
                    run=timing_out,
                )

    def test_setup_and_probe_timing_flow_into_artifact(self):
        def fake_run(command, **kwargs):
            command = list(command)
            if command[0] == "git":
                return _completed(stdout=TEMPUS_SHA + "\n")
            if command[0] == "zig":
                return _completed(stdout="0.17.1\n")
            workload = [a for a in command if a.startswith("--workload=")][0]
            workload = workload.split("=", 1)[1]
            return _completed(
                stdout=_zix_measured_payload(
                    workload, setup_ns=2500000, probe_ns=125000
                ) + "\n"
            )

        with tempfile.TemporaryDirectory() as directory:
            cache = _make_zix_cache(directory)
            artifact = runner.run_comparison(
                cache_dir=cache,
                trials=2,
                timeout=5,
                workloads=["udp_exchange"],
                libraries=["zix"],
                use_strace=False,
                repo_root=directory,
                run=fake_run,
            )
        record = artifact["records"][0]
        self.assertEqual(record["setup_ns"], 2500000)
        self.assertEqual(record["probe_ns"], 125000)

class ZixReportTest(unittest.TestCase):
    def _full_artifact(self):
        from bench_compare import records as records_mod
        tempus_sha = "1" * 40
        host = {
            "os": "linux",
            "arch": "x86_64",
            "kernel": "6.18.40.1-test",
            "cpu": "Test CPU",
            "zig_version": "0.17.1",
            "strace_available": True,
        }
        revisions = {"tempus": tempus_sha}
        for name in ("libxev", "libuv", "zio", "zix"):
            revisions[name] = bench_compare.COMPETITORS[name]["revision"]
        recs = []
        for index, workload in enumerate(bench_compare.WORKLOAD_ORDER):
            for entry in records_mod.SERIES:
                reason = bench_compare.skip_reason_for(entry["library"], workload)
                skipped = reason is not None
                rec = {
                    "series": entry["name"],
                    "library": entry["library"],
                    "backend": entry["backend"],
                    "workload": workload,
                    "spec": dict(bench_compare.WORKLOAD_SPECS[workload]),
                    "skipped": skipped,
                    "reason": reason or "",
                    "trials": 3,
                    "throughput_ops_per_sec": None if skipped else 1000 * (index + 1),
                    "p50_ns": None if skipped else 100 * (index + 1),
                    "p99_ns": None if skipped else 200 * (index + 1),
                    "peak_rss_bytes": None if skipped else 3 * 1024 * 1024,
                    "syscalls": None if skipped else 50,
                    "syscalls_source": "skipped" if skipped else "strace_total",
                    "backend_syscalls": None if skipped else (
                        10 if entry["library"] == "tempus" else None),
                }
                recs.append(rec)
        return {
            "schema_version": 1,
            "optimize_mode": "ReleaseFast",
            "trials": 3,
            "seed": bench_compare.DEFAULT_SEED,
            "host": host,
            "revisions": revisions,
            "records": recs,
        }

    def test_zix_topology_caveat_setup_timing_and_chart_label(self):
        from bench_compare import charts, records as records_mod, report
        artifact = self._full_artifact()
        for record in artifact["records"]:
            if record["series"] == "zix" and record["workload"] == "tcp_echo":
                record["setup_ns"] = 2_500_000
                record["probe_ns"] = 125_000
        body = report.render_markdown(artifact)
        self.assertIn("topology", body.lower())
        self.assertIn("not directly rank-comparable", body)
        self.assertIn("Setup timing", body)
        self.assertIn("setup=2.50 ms", body)
        self.assertIn("probe=125.0 us", body)
        svg = charts.render_all(artifact)["throughput-chart.svg"]
        self.assertIn("topology", svg.lower())
        self.assertIn("rank-comparable", svg)
        record = artifact["records"][0]
        record.pop("setup_ns", None)
        record.pop("probe_ns", None)
        record["setup_ns"] = 1000
        record["probe_ns"] = 20
        records_mod.validate_record(record)
        for key in ("setup_ns", "probe_ns"):
            bad = dict(record)
            bad[key] = -1
            with self.assertRaises(records_mod.ValidationError):
                records_mod.validate_record(bad)

class ZixBuildSupportTest(unittest.TestCase):
    def test_prepare_and_build_command_supply_upstream_modules_and_embed(self):
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory)
            source = base / "zix"
            (source / "src").mkdir(parents=True)
            (source / "build.zig.zon").write_text(
                '.{ .name = .zix, .version = "9.9.9", '
                '.user_agent = "zix/9.9.9" }\n',
                encoding="ascii",
            )
            cache = base / "cache"
            options = setup_competitors.write_zix_options(source, cache)
            self.assertEqual(options, setup_competitors.zix_options_path(cache))
            text = options.read_text(encoding="ascii")
            self.assertIn('pub const version = "9.9.9";', text)
            self.assertIn('pub const user_agent = "zix/9.9.9";', text)
            command = setup_competitors.zix_build_command(
                "zig17", source, base / "harness", base / "out", cache
            )
            self.assertIn("zon_options", command)
            self.assertIn("--dep", command)
            self.assertTrue(
                any(str(item).startswith("-Mzon_options=") for item in command)
            )
            self.assertIn("brotli_dictionary.bin", command)
            dictionary = setup_competitors.zix_dictionary_path(cache).as_posix()
            self.assertIn(f"-Mbrotli_dictionary.bin={dictionary}", command)

    def test_zix_build_compiles_version_and_dictionary_references(self):
        zig = shutil.which("zig")
        if zig is None:
            self.skipTest("zig is unavailable")
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory)
            source = base / "zix"
            (source / "src" / "utils" / "compression").mkdir(parents=True)
            (source / "build.zig.zon").write_text(
                '.{ .name = .zix, .version = "9.9.9", '
                '.user_agent = "zix/9.9.9" }\n',
                encoding="ascii",
            )
            (source / "src" / "lib.zig").write_text(
                'const std = @import("std");\n'
                'const opts = @import("zon_options");\n'
                'const dict = @embedFile("brotli_dictionary.bin");\n'
                'pub const VERSION = opts.version;\n'
                'pub const USER_AGENT = opts.user_agent;\n'
                'pub fn dictLen() usize { return dict.len; }\n',
                encoding="ascii",
            )
            (source / "src" / "utils" / "compression"
             / "brotli_dictionary.gen.zig").write_text(
                'const std = @import("std");\n'
                'pub fn main(process: std.process.Init) !void {\n'
                '    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);\n'
                '    defer arena.deinit();\n'
                '    const allocator = arena.allocator();\n'
                '    var args = try std.process.Args.Iterator.initAllocator(\n'
                '        process.minimal.args, allocator);\n'
                '    defer args.deinit();\n'
                '    _ = args.skip();\n'
                '    const out_path = args.next() orelse return error.MissingPath;\n'
                '    const io = process.io;\n'
                '    const file = try std.Io.Dir.cwd().createFile(io, out_path, .{});\n'
                '    defer file.close(io);\n'
                '    var buf: [16]u8 = undefined;\n'
                '    var writer = file.writer(io, &buf);\n'
                '    try writer.interface.writeAll("dict");\n'
                '    try writer.interface.flush();\n'
                '}\n',
                encoding="ascii",
            )
            harness = base / "harness"
            harness.mkdir()
            (harness / "zix_bench.zig").write_text(
                'const std = @import("std");\n'
                'const zix = @import("zix");\n'
                'pub fn main(init: std.process.Init) !void {\n'
                '    _ = init;\n'
                '    std.debug.print("{s} {s} {d}\\n", .{\n'
                '        zix.VERSION, zix.USER_AGENT, zix.dictLen() });\n'
                '}\n',
                encoding="ascii",
            )
            cache = base / "cache"
            output = base / "zix-bench"
            setup_competitors.prepare_zix_build(source, cache, zig)
            self.assertTrue(setup_competitors.zix_dictionary_path(cache).is_file())
            command = setup_competitors.zix_build_command(
                zig, source, harness, output, cache
            )
            result = subprocess.run(
                command, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(output.is_file())
            run = subprocess.run(
                [str(output)], capture_output=True, text=True, check=False
            )
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertIn("9.9.9 zix/9.9.9 4", run.stderr + run.stdout)


if __name__ == "__main__":
    unittest.main()
