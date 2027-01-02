import pathlib
import re
import sys
import tempfile
import unittest
from types import SimpleNamespace

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import bench_compare
from bench_compare import setup_competitors

ROOT = pathlib.Path(__file__).resolve().parents[1]
PIN_NAMES = ("libuv", "libxev", "zio", "zix")
SHA = "a" * 40


def _completed(stdout="", stderr="", returncode=0):
    return SimpleNamespace(returncode=returncode, stdout=stdout, stderr=stderr)


def _parse_zig_bench_specs():
    workloads = (ROOT / "tests" / "perf-test" / "workloads.zig").read_text(encoding="utf-8")
    helpers = (ROOT / "tests" / "perf-test" / "workload_helpers.zig").read_text(
        encoding="utf-8"
    )
    seed_match = re.search(
        r"pub const default_seed: u64 = 0x([0-9a-fA-F_]+);", helpers
    )
    if seed_match is None:
        raise AssertionError("default_seed not found in workload_helpers.zig")
    seed = int(seed_match.group(1).replace("_", ""), 16)
    start = workloads.index("pub fn bench_spec")
    end = workloads.index("pub fn run", start)
    segment = workloads[start:end]
    pattern = re.compile(
        r"\.(\w+)\s*=>\s*\.\{[^}]*?\.handles\s*=\s*([0-9_]+)[^}]*?"
        r"\.iterations\s*=\s*([0-9_]+)[^}]*?\.payload_len\s*=\s*([0-9_]+)[^}]*?"
        r"\.seed\s*=\s*default_seed",
        re.S,
    )
    specs = {}
    for name, handles, iterations, payload_len in pattern.findall(segment):
        specs[name] = {
            "handles": int(handles.replace("_", "")),
            "iterations": int(iterations.replace("_", "")),
            "payload_len": int(payload_len.replace("_", "")),
            "seed": seed,
        }
    return seed, specs


class PinnedMetadataTest(unittest.TestCase):
    def test_pinned_revisions_match_counterparts(self):
        expected = {
            "libuv": (
                "https://github.com/libuv/libuv",
                "3d2c5a560f3a20c56a88efdcac93be21fe740596",
                "epoll",
            ),
            "libxev": (
                "https://github.com/mitchellh/libxev",
                "a8090ddf385af40c05c1d24c202646eaeed23ec8",
                "io_uring",
            ),
            "zio": (
                "https://github.com/lalinsky/zio",
                "732606d7bba70570f9482ea481b1d83f569937aa",
                "io_uring",
            ),
            "zix": (
                "https://github.com/prothegee/zix",
                "22b9d1c8e16e8ca0364bb8b860f6f20ebeb1a3ed",
                "io_uring",
            ),
        }
        for name, (repo, revision, backend) in expected.items():
            with self.subTest(name=name):
                info = bench_compare.COMPETITORS[name]
                self.assertEqual(info["repo"], repo)
                self.assertEqual(info["revision"], revision)
                self.assertEqual(info["backend"], backend)
                self.assertEqual(info["source_env"], f"BENCH_{name.upper()}_DIR")

    def test_default_library_order_and_seed(self):
        self.assertEqual(
            bench_compare.DEFAULT_LIBRARIES,
            ("tempus", "libxev", "libuv", "zio", "zix"),
        )
        self.assertEqual(bench_compare.DEFAULT_SEED, 11400714819323198485)
        self.assertEqual(
            bench_compare.WORKLOAD_ORDER,
            (
                "timer_churn",
                "async_wake",
                "tcp_echo",
                "udp_exchange",
                "cancellation",
                "close_drain",
            ),
        )


class WorkloadParityTest(unittest.TestCase):
    def test_workload_specs_match_zig_bench_spec(self):
        seed, zig_specs = _parse_zig_bench_specs()
        self.assertEqual(seed, bench_compare.DEFAULT_SEED)
        self.assertEqual(set(zig_specs), set(bench_compare.WORKLOAD_SPECS))
        self.assertEqual(zig_specs, bench_compare.WORKLOAD_SPECS)

    def test_expected_bytes_matches_zig_rule(self):
        for workload in bench_compare.WORKLOAD_ORDER:
            spec = bench_compare.WORKLOAD_SPECS[workload]
            with self.subTest(workload=workload):
                if workload in ("tcp_echo", "udp_exchange"):
                    expected = 2 * spec["iterations"] * spec["payload_len"]
                else:
                    expected = 0
                self.assertEqual(bench_compare.expected_bytes(workload), expected)
        self.assertEqual(bench_compare.expected_bytes("tcp_echo"), 4096000)
        self.assertEqual(bench_compare.expected_bytes("udp_exchange"), 5120000)
        custom = {"handles": 2, "iterations": 7, "payload_len": 11, "seed": 1}
        self.assertEqual(bench_compare.expected_bytes("tcp_echo", custom), 154)
        self.assertEqual(bench_compare.expected_bytes("timer_churn", custom), 0)

    def test_unknown_workload_is_rejected(self):
        with self.assertRaises(ValueError):
            bench_compare.expected_bytes("unknown")
        with self.assertRaises(ValueError):
            bench_compare.competitor_cli_args("unknown")
        with self.assertRaises(ValueError):
            bench_compare.tempus_cli_args("unknown")


class CachePathTest(unittest.TestCase):
    def test_cli_cache_dir_wins_over_environment(self):
        resolved = bench_compare.resolve_cache_dir(
            "/custom/cache", {"BENCH_CACHE_DIR": "/env/cache"}
        )
        self.assertEqual(resolved, pathlib.Path("/custom/cache"))

    def test_environment_cache_dir_wins_over_default(self):
        resolved = bench_compare.resolve_cache_dir(
            None, {"BENCH_CACHE_DIR": "/env/cache"}
        )
        self.assertEqual(resolved, pathlib.Path("/env/cache"))

    def test_default_cache_is_under_tempdir(self):
        expected = pathlib.Path(tempfile.gettempdir()) / "tempus-bench-cache"
        self.assertEqual(bench_compare.resolve_cache_dir(None, {}), expected)
        self.assertEqual(
            bench_compare.resolve_cache_dir(None, {"BENCH_CACHE_DIR": ""}), expected
        )

    def test_empty_cli_cache_dir_is_rejected(self):
        with self.assertRaises(ValueError):
            bench_compare.resolve_cache_dir("", {})

    def test_package_sources_have_no_hardcoded_home_or_branch_paths(self):
        package_dir = ROOT / "scripts" / "bench_compare"
        for path in package_dir.rglob("*"):
            if not path.is_file() or path.suffix not in (".py", ".zig", ".c", ".h"):
                continue
            text = path.read_text(encoding="utf-8")
            with self.subTest(path=path.name):
                self.assertNotIn("/home/", text)
                self.assertNotIn("C:\\Users\\", text)
                self.assertNotIn("refs/heads/", text)
                self.assertNotIn("origin/main", text)
                self.assertNotIn("origin/master", text)


class PinVerificationTest(unittest.TestCase):
    def test_verify_checkout_pin_accepts_matching_revision(self):
        calls = []
        revision = bench_compare.COMPETITORS["libuv"]["revision"]

        def fake_run(command, **kwargs):
            calls.append((command, kwargs))
            return _completed(stdout=revision + "\n")

        with tempfile.TemporaryDirectory() as directory:
            head = setup_competitors.verify_checkout_pin(directory, revision, run=fake_run)
            self.assertEqual(head, revision)
            self.assertEqual(calls[0][0], ["git", "rev-parse", "HEAD"])
            self.assertEqual(calls[0][1]["cwd"], directory)

    def test_verify_checkout_pin_rejects_mismatch(self):
        def fake_run(command, **kwargs):
            return _completed(stdout="b" * 40 + "\n")

        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(setup_competitors.PinMismatchError) as caught:
                setup_competitors.verify_checkout_pin(directory, SHA, run=fake_run)
        self.assertEqual(caught.exception.reason, "revision_mismatch")
        self.assertIn(SHA, caught.exception.detail)
        self.assertIn("b" * 40, caught.exception.detail)

    def test_verify_checkout_pin_rejects_git_failure(self):
        def fake_run(command, **kwargs):
            return _completed(stderr="fatal: not a git repository", returncode=128)

        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(setup_competitors.SetupError) as caught:
                setup_competitors.verify_checkout_pin(directory, SHA, run=fake_run)
        self.assertEqual(caught.exception.reason, "git_rev_parse_failed")
        self.assertIn("not a git repository", caught.exception.detail)

    def test_existing_matching_checkout_skips_fetch(self):
        calls = []

        def fake_run(command, **kwargs):
            calls.append(list(command))
            return _completed(stdout=bench_compare.COMPETITORS["libxev"]["revision"] + "\n")

        with tempfile.TemporaryDirectory() as directory:
            checkout = pathlib.Path(directory) / "sources" / "libxev"
            (checkout / ".git").mkdir(parents=True)
            resolved = setup_competitors.materialize_checkout(
                "libxev", directory, skip_fetch=True, environ={}, run=fake_run
            )
            self.assertEqual(resolved, checkout)
            self.assertEqual(calls, [["git", "rev-parse", "HEAD"]])

    def test_skip_fetch_rejects_missing_and_mismatched_checkout(self):
        with tempfile.TemporaryDirectory() as directory:
            with self.assertRaises(setup_competitors.SetupError) as missing:
                setup_competitors.materialize_checkout(
                    "zio", directory, skip_fetch=True, environ={}, run=lambda *a, **k: None
                )
            self.assertEqual(missing.exception.reason, "checkout_missing")

        def mismatch(command, **kwargs):
            return _completed(stdout="c" * 40 + "\n")

        with tempfile.TemporaryDirectory() as directory:
            checkout = pathlib.Path(directory) / "sources" / "libxev"
            (checkout / ".git").mkdir(parents=True)
            with self.assertRaises(setup_competitors.PinMismatchError):
                setup_competitors.materialize_checkout(
                    "libxev", directory, skip_fetch=True, environ={}, run=mismatch
                )

    def test_source_override_verifies_pinned_revision(self):
        calls = []

        def fake_run(command, **kwargs):
            calls.append(list(command))
            return _completed(stdout=bench_compare.COMPETITORS["zio"]["revision"] + "\n")

        with tempfile.TemporaryDirectory() as directory:
            env = {"BENCH_ZIO_DIR": directory}
            resolved = setup_competitors.materialize_checkout(
                "zio", "/unused", skip_fetch=True, environ=env, run=fake_run
            )
            self.assertEqual(resolved, pathlib.Path(directory))
            self.assertEqual(calls, [["git", "rev-parse", "HEAD"]])

    def test_missing_source_override_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            missing = str(pathlib.Path(directory) / "missing")
            with self.assertRaises(setup_competitors.SetupError) as caught:
                setup_competitors.materialize_checkout(
                    "libuv",
                    directory,
                    environ={"BENCH_LIBUV_DIR": missing},
                    run=lambda *a, **k: None,
                )
            self.assertEqual(caught.exception.reason, "source_dir_missing")

    def test_fetch_uses_pinned_revision_not_branch(self):
        calls = []
        revision = bench_compare.COMPETITORS["libuv"]["revision"]

        def fake_run(command, **kwargs):
            calls.append(list(command))
            if command[:2] == ["git", "rev-parse"]:
                return _completed(stdout=revision + "\n")
            return _completed()

        with tempfile.TemporaryDirectory() as directory:
            resolved = setup_competitors.materialize_checkout(
                "libuv", directory, environ={}, run=fake_run
            )
            self.assertEqual(resolved, pathlib.Path(directory) / "sources" / "libuv")
        self.assertEqual(calls[0], ["git", "init"])
        self.assertEqual(
            calls[1],
            [
                "git",
                "fetch",
                "--depth",
                "1",
                bench_compare.COMPETITORS["libuv"]["repo"],
                revision,
            ],
        )
        self.assertEqual(calls[2], ["git", "checkout", "--detach", "FETCH_HEAD"])
        self.assertEqual(calls[3], ["git", "rev-parse", "HEAD"])


class BuildCommandTest(unittest.TestCase):
    def test_tempus_bench_install_command(self):
        with tempfile.TemporaryDirectory() as cache:
            command = setup_competitors.tempus_build_command("zig17", cache)
        self.assertEqual(command[:4], ["zig17", "build", "bench-install", "-Dbench-optimize=fast"])
        self.assertIn("--prefix", command)
        self.assertEqual(command[command.index("--prefix") + 1], str(pathlib.Path(cache) / "tempus-prefix"))
        self.assertEqual(
            command[command.index("--cache-dir") + 1], str(pathlib.Path(cache) / "zig-cache")
        )

    def test_libuv_build_command_uses_zig_cc_and_linux_sources(self):
        with tempfile.TemporaryDirectory() as directory:
            temp = pathlib.Path(directory)
            output = temp / "bin" / "libuv-bench"
            command = setup_competitors.libuv_build_command(
                "zig17", temp / "libuv", temp / "harness", output, temp / "cache"
            )
        self.assertEqual(command[:4], ["zig17", "cc", "-O3", "-DNDEBUG"])
        self.assertIn("-D_GNU_SOURCE", command)
        joined = " ".join(str(item).replace("\\", "/") for item in command)
        for source in (
            "libuv_bench.c",
            "libuv_core.c",
            "libuv_tcp.c",
            "libuv_udp.c",
            "src/unix/linux.c",
            "src/uv-common.c",
        ):
            self.assertIn(source, joined)
        self.assertEqual(command[command.index("-o") + 1], str(output))
        self.assertEqual(command[-3:], ["-lpthread", "-ldl", "-lrt"])

    def test_libxev_build_command_uses_release_fast_module(self):
        command = setup_competitors.libxev_build_command(
            "zig17", "/src/libxev", "/harness", "/out/libxev-bench", "/cache"
        )
        root = pathlib.Path("/harness/libxev_bench.zig").as_posix()
        xev = pathlib.Path("/src/libxev/src/main.zig").as_posix()
        binary = pathlib.Path("/out/libxev-bench").as_posix()
        self.assertIn("build-exe", command)
        self.assertIn("-O", command)
        self.assertEqual(command[command.index("-O") + 1], "ReleaseFast")
        self.assertIn("--dep", command)
        self.assertIn("xev", command)
        self.assertIn(f"-Mroot={root}", command)
        self.assertIn(f"-Mxev={xev}", command)
        self.assertIn("--cache-dir", command)
        self.assertIn(f"-femit-bin={binary}", command)

    def test_zio_build_command_and_options_module(self):
        with tempfile.TemporaryDirectory() as cache:
            options = setup_competitors.write_zio_options(cache)
            self.assertEqual(options, pathlib.Path(cache) / "build" / "zio_build_options.zig")
            text = options.read_text(encoding="ascii")
            self.assertIn('pub const backend: ?[]const u8 = "io_uring";', text)
            command = setup_competitors.zio_build_command(
                "zig17", "/src/zio", "/harness", "/out/zio-bench", cache
            )
            options_arg = f"-Mzio_build_options={options.as_posix()}"
        root = pathlib.Path("/harness/zio_bench.zig").as_posix()
        zio = pathlib.Path("/src/zio/src/zio.zig").as_posix()
        binary = pathlib.Path("/out/zio-bench").as_posix()
        self.assertIn("-lc", command)
        self.assertIn("-O", command)
        self.assertEqual(command[command.index("-O") + 1], "ReleaseFast")
        self.assertIn(f"-Mroot={root}", command)
        self.assertIn(f"-Mzio={zio}", command)
        self.assertIn("zio_build_options", command)
        self.assertTrue(
            any(str(item).endswith("zio_build_options.zig") for item in command)
        )
        self.assertIn(options_arg, command)
        self.assertIn(f"-femit-bin={binary}", command)

    def test_zix_build_command_uses_release_fast_module(self):
        command = setup_competitors.zix_build_command(
            "zig17", "/src/zix", "/harness", "/out/zix-bench", "/cache"
        )
        root = pathlib.Path("/harness/zix_bench.zig").as_posix()
        zix = pathlib.Path("/src/zix/src/lib.zig").as_posix()
        binary = pathlib.Path("/out/zix-bench").as_posix()
        self.assertIn("build-exe", command)
        self.assertIn("-O", command)
        self.assertEqual(command[command.index("-O") + 1], "ReleaseFast")
        self.assertIn("--dep", command)
        self.assertIn("zix", command)
        self.assertIn(f"-Mroot={root}", command)
        self.assertIn(f"-Mzix={zix}", command)
        self.assertIn("zon_options", command)
        self.assertIn("brotli_dictionary.bin", command)
        self.assertIn("--cache-dir", command)
        self.assertIn(f"-femit-bin={binary}", command)

    def test_zix_harness_sources_use_pinned_revision_and_native_apis(self):
        harness_dir = setup_competitors.HARNESS_DIR
        bench = (harness_dir / "zix_bench.zig").read_text(encoding="ascii")
        revision = bench_compare.COMPETITORS["zix"]["revision"]
        self.assertIn(f'revision = "{revision}";', bench)
        tcp = (harness_dir / "zix_tcp.zig").read_text(encoding="ascii")
        self.assertIn("zix.Tcp.Server.initFramed", tcp)
        self.assertIn("zix.Tcp.frameRespond", tcp)
        self.assertIn("socket_impl.send", tcp)
        self.assertIn("socket_impl.recv", tcp)
        common = (harness_dir / "zix_common.zig").read_text(encoding="ascii")
        self.assertIn("pub fn io_uring_available", common)
        self.assertIn("log_capture", common)
        self.assertIn("error.ZixIoUringFallback", tcp)
        udp = (harness_dir / "zix_udp.zig").read_text(encoding="ascii")
        self.assertIn("error.ZixIoUringFallback", udp)
        self.assertIn("zix.Udp.Raw", udp)
        self.assertIn("sink.reply", udp)
        self.assertIn('"io_uring_unavailable"', bench)
        self.assertIn('"io_uring_fallback_detected"', bench)

    def test_build_failure_reports_exact_diagnostics(self):
        def failing_run(command, **kwargs):
            return _completed(stderr="error: undefined symbol", returncode=1)

        with tempfile.TemporaryDirectory() as cache:
            with self.assertRaises(setup_competitors.SetupError) as caught:
                setup_competitors.build_competitor(
                    "libxev", "zig17", "/src/libxev", cache, run=failing_run
                )
        self.assertEqual(caught.exception.reason, "build_failed")
        self.assertIn("undefined symbol", caught.exception.detail)

    def test_parse_libraries_deduplicates_and_rejects_unknown(self):
        self.assertEqual(
            setup_competitors.parse_libraries("tempus,libuv,libuv,zio"),
            ["tempus", "libuv", "zio"],
        )
        with self.assertRaises(setup_competitors.SetupError):
            setup_competitors.parse_libraries("tempus,unknown")
        with self.assertRaises(setup_competitors.SetupError):
            setup_competitors.parse_libraries(",,")


class SkipAndCliArgsTest(unittest.TestCase):
    def test_skip_reason_matrix(self):
        expected = {
            ("libuv", "cancellation"): "no_async_udp_recv_cancel_callback",
            ("zix", "timer_churn"): "no_timer_primitive",
            ("zix", "async_wake"): "no_async_wake_primitive",
            ("zix", "cancellation"): "no_request_cancellation_primitive",
            ("zix", "close_drain"): "no_close_drain_primitive",
        }
        for library in PIN_NAMES:
            for workload in bench_compare.WORKLOAD_ORDER:
                with self.subTest(library=library, workload=workload):
                    self.assertEqual(
                        bench_compare.skip_reason_for(library, workload),
                        expected.get((library, workload)),
                    )

    def test_skipped_record_shape_and_copy_isolation(self):
        revision = bench_compare.COMPETITORS["libuv"]["revision"]
        record = bench_compare.skipped_record("libuv", "cancellation", revision)
        self.assertEqual(record["library"], "libuv")
        self.assertEqual(record["backend"], "epoll")
        self.assertEqual(record["revision"], revision)
        self.assertEqual(record["optimize_mode"], "ReleaseFast")
        self.assertEqual(record["workload"], "cancellation")
        self.assertEqual(record["spec"], bench_compare.WORKLOAD_SPECS["cancellation"])
        self.assertEqual(
            record["outcome"], {"completed": 0, "bytes": 0, "failures": 0}
        )
        self.assertEqual(
            record["stats"],
            {
                "elapsed_ns": 0,
                "throughput_ops_per_sec": 0,
                "p50_ns": 0,
                "p99_ns": 0,
                "peak_rss_bytes": 0,
            },
        )
        self.assertIs(record["skipped"], True)
        self.assertEqual(record["reason"], "no_async_udp_recv_cancel_callback")
        record["spec"]["handles"] = 1
        self.assertEqual(bench_compare.WORKLOAD_SPECS["cancellation"]["handles"], 64)
        self.assertIsNone(bench_compare.skipped_record("zio", "cancellation", revision))
        self.assertIsNone(bench_compare.skipped_record("libuv", "timer_churn", revision))
        zix_revision = bench_compare.COMPETITORS["zix"]["revision"]
        zix_record = bench_compare.skipped_record("zix", "timer_churn", zix_revision)
        self.assertEqual(zix_record["library"], "zix")
        self.assertEqual(zix_record["backend"], "io_uring")
        self.assertEqual(zix_record["reason"], "no_timer_primitive")
        self.assertIsNone(bench_compare.skipped_record("zix", "tcp_echo", zix_revision))
        self.assertIsNone(bench_compare.skipped_record("zix", "udp_exchange", zix_revision))

    def test_tempus_cli_args_for_all_workloads_and_backends(self):
        for workload in bench_compare.WORKLOAD_ORDER:
            for backend in bench_compare.TEMPUS_BACKENDS:
                with self.subTest(workload=workload, backend=backend):
                    self.assertEqual(
                        bench_compare.tempus_cli_args(workload, backend),
                        [
                            "--section=backends",
                            f"--workload={workload}",
                            f"--backend={backend}",
                        ],
                    )
        self.assertEqual(
            bench_compare.tempus_cli_args("timer_churn"),
            ["--section=backends", "--workload=timer_churn", "--backend=auto"],
        )
        with self.assertRaises(ValueError):
            bench_compare.tempus_cli_args("timer_churn", "kqueue")

    def test_competitor_cli_args_for_all_default_specs(self):
        for workload in bench_compare.WORKLOAD_ORDER:
            spec = bench_compare.WORKLOAD_SPECS[workload]
            args = bench_compare.competitor_cli_args(workload)
            with self.subTest(workload=workload):
                self.assertEqual(
                    args,
                    [
                        f"--workload={workload}",
                        f"--handles={spec['handles']}",
                        f"--iterations={spec['iterations']}",
                        f"--payload-len={spec['payload_len']}",
                        "--seed=11400714819323198485",
                    ],
                )

    def test_competitor_cli_args_supports_overrides(self):
        spec = {"handles": 2, "iterations": 7, "payload_len": 64, "seed": 99}
        args = bench_compare.competitor_cli_args("tcp_echo", spec)
        self.assertEqual(
            args,
            [
                "--workload=tcp_echo",
                "--handles=2",
                "--iterations=7",
                "--payload-len=64",
                "--seed=99",
            ],
        )
        with self.assertRaises(ValueError):
            bench_compare.competitor_cli_args("tcp_echo", {"handles": 1})


class SourceConstraintTest(unittest.TestCase):
    def test_bench_compare_files_stay_within_limits_and_ascii(self):
        package_dir = ROOT / "scripts" / "bench_compare"
        checked = 0
        for path in package_dir.rglob("*"):
            if not path.is_file() or path.suffix not in (".py", ".zig", ".c", ".h"):
                continue
            text = path.read_text(encoding="utf-8")
            checked += 1
            with self.subTest(path=path.name):
                text.encode("ascii")
                lines = text.splitlines()
                self.assertLessEqual(len(lines), 600)
                for number, line in enumerate(lines, 1):
                    self.assertLessEqual(len(line), 120, f"{path.name}:{number}")
        self.assertGreater(checked, 0)

    def test_harness_templates_only_contain_repo_sources(self):
        harness_dir = setup_competitors.HARNESS_DIR
        names = {path.name for path in harness_dir.iterdir() if path.is_file()}
        expected = {
            "common.zig",
            "libuv_bench.c",
            "libuv_common.h",
            "libuv_core.c",
            "libuv_tcp.c",
            "libuv_udp.c",
            "libxev_bench.zig",
            "libxev_core.zig",
            "libxev_tcp.zig",
            "libxev_udp.zig",
            "zio_bench.zig",
            "zio_core.zig",
            "zio_tcp.zig",
            "zio_udp.zig",
            "zix_bench.zig",
            "zix_common.zig",
            "zix_tcp.zig",
            "zix_udp.zig",
        }
        self.assertEqual(names, expected)
        self.assertTrue((ROOT / "build.zig.zon").is_file())


if __name__ == "__main__":
    unittest.main()
