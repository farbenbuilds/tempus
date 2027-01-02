import io
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from types import SimpleNamespace

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import bench_compare
from bench_compare import charts, records, report, runner

ROOT = pathlib.Path(__file__).resolve().parents[1]
TEMPUS_SHA = "1" * 40
SVG_NS = "{http://www.w3.org/2000/svg}"
TEMPUS_IO = "tempus (io_uring)"
TEMPUS_EPOLL = "tempus (epoll)"
TIMER = "timer_churn"
VALIDATION = records.ValidationError
RUNNER_ERROR = runner.RunnerError
REPORT_ERROR = report.ReportError

def completed(stdout="", stderr="", returncode=0):
    return SimpleNamespace(returncode=returncode, stdout=stdout, stderr=stderr)

def make_trial(series=TEMPUS_IO, workload=TIMER, skipped=False, reason="", **overrides):
    entry = records.SERIES_BY_NAME[series]
    spec = dict(bench_compare.WORKLOAD_SPECS[workload])
    trial = {
        "library": entry["library"], "backend": entry["backend"],
        "workload": workload, "spec": spec, "optimize_mode": "ReleaseFast",
        "skipped": skipped, "reason": reason,
        "outcome": {"completed": 0 if skipped else spec["iterations"], "failures": 0,
                    "bytes": 0 if skipped else bench_compare.expected_bytes(workload, spec)},
        "stats": {"elapsed_ns": 0 if skipped else 1000,
                  "throughput_ops_per_sec": 0 if skipped else 1000,
                  "p50_ns": 0 if skipped else 100, "p99_ns": 0 if skipped else 200,
                  "peak_rss_bytes": 0 if skipped else 1024},
        "backend_syscalls": None if skipped else (
            10 if entry["library"] == "tempus" else None),
    }
    trial.update(overrides)
    return trial

def make_record(series=TEMPUS_IO, workload=TIMER, skipped=False, reason="", **overrides):
    entry = records.SERIES_BY_NAME[series]
    record = {
        "series": series, "library": entry["library"], "backend": entry["backend"],
        "workload": workload, "spec": dict(bench_compare.WORKLOAD_SPECS[workload]),
        "skipped": skipped, "reason": reason, "trials": 3,
        "throughput_ops_per_sec": None if skipped else 100000,
        "p50_ns": None if skipped else 1000, "p99_ns": None if skipped else 2000,
        "peak_rss_bytes": None if skipped else 3 * 1024 * 1024,
        "syscalls": None if skipped else 50,
        "syscalls_source": "skipped" if skipped else "strace_total",
        "backend_syscalls": None if skipped else (
            10 if entry["library"] == "tempus" else None),
    }
    record.update(overrides)
    return record

def make_artifact(records_list=None, host_overrides=None, **overrides):
    host = {"os": "linux", "arch": "x86_64", "kernel": "6.18.40.1-test",
            "cpu": "Test CPU", "zig_version": "0.17.1", "strace_available": True}
    if host_overrides:
        host.update(host_overrides)
    revisions = {"tempus": TEMPUS_SHA}
    for name in ("libxev", "libuv", "zio", "zix"):
        revisions[name] = bench_compare.COMPETITORS[name]["revision"]
    artifact = {"schema_version": 1, "optimize_mode": "ReleaseFast", "trials": 3,
                "seed": bench_compare.DEFAULT_SEED, "host": host,
                "revisions": revisions,
                "records": [make_record()] if records_list is None else records_list}
    artifact.update(overrides)
    return artifact

def full_artifact(strace_available=True):
    recs = []
    for workload in bench_compare.WORKLOAD_ORDER:
        for entry in records.SERIES:
            reason = bench_compare.skip_reason_for(entry["library"], workload)
            recs.append(make_record(
                entry["name"], workload, skipped=reason is not None,
                reason=reason or ""))
    artifact = make_artifact(recs, {"strace_available": strace_available})
    for index, record in enumerate(artifact["records"]):
        if not record["skipped"]:
            record["throughput_ops_per_sec"] = 1000 * (index + 1)
            record["p50_ns"], record["p99_ns"] = 100 * (index + 1), 200 * (index + 1)
            if not strace_available:
                record["syscalls"], record["syscalls_source"] = None, "unavailable"
    return artifact

def write_ascii(path, text):
    with open(path, "w", encoding="ascii", newline="\n") as handle:
        handle.write(text)

def make_cache(directory):
    bin_dir = pathlib.Path(directory) / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    for name in (runner.tempus_binary_name(), "libxev-bench", "libuv-bench",
                 "zio-bench", "zix-bench"):
        write_ascii(bin_dir / name, "")
    return pathlib.Path(directory)

class FakeBench:
    def __init__(self, skipped_io_uring=False):
        self.calls, self.counts, self.order, self.strace_calls = [], {}, [], []
        self.skipped_io_uring = skipped_io_uring
    def _series(self, binary, args):
        name = pathlib.Path(binary).name.lower()
        if name.startswith("tempus-bench"):
            backend = [a for a in args if a.startswith("--backend=")][0].split("=", 1)[1]
            return TEMPUS_IO if backend == "force_io_uring" else TEMPUS_EPOLL
        for library in ("libxev", "libuv", "zio", "zix"):
            if name.startswith(library + "-bench"):
                return library
        raise AssertionError(binary)
    def _workload(self, args):
        return [a for a in args if a.startswith("--workload=")][0].split("=", 1)[1]
    def __call__(self, command, **kwargs):
        command = list(command)
        self.calls.append(command)
        if command[0] == "strace":
            if "true" in command:
                return completed()
            index = command.index("--")
            binary, args = command[index + 1], command[index + 2:]
            self.strace_calls.append((self._series(binary, args), self._workload(args)))
            return completed(stderr="100.00 0.001 20 50 total\n")
        if command[0] == "git":
            return completed(stdout=TEMPUS_SHA + "\n")
        if command[0] == "zig":
            return completed(stdout="0.17.1\n")
        series = self._series(command[0], command[1:])
        workload = self._workload(command[1:])
        key = (series, workload)
        self.counts[key] = self.counts.get(key, 0) + 1
        self.order.append(key)
        return completed(stdout=json.dumps(
            self._payload(series, workload, self.counts[key])) + "\n")
    def _payload(self, series, workload, n):
        entry = records.SERIES_BY_NAME[series]
        spec = dict(bench_compare.WORKLOAD_SPECS[workload])
        skip_reason = bench_compare.skip_reason_for(entry["library"], workload)
        skipped = skip_reason is not None or (
            entry["name"] == TEMPUS_IO and self.skipped_io_uring)
        reason = ""
        if skipped:
            reason = skip_reason or "io_uring_unavailable"
            outcome = {"completed": 0, "bytes": 0, "failures": 0}
            stats = {"elapsed_ns": 0, "throughput_ops_per_sec": 0, "p50_ns": 0,
                     "p99_ns": 0, "peak_rss_bytes": 0}
        else:
            outcome = {"completed": spec["iterations"], "failures": 0,
                       "bytes": bench_compare.expected_bytes(workload, spec)}
            stats = {"elapsed_ns": 1000, "throughput_ops_per_sec": 1000 * n,
                     "p50_ns": 100 * n, "p99_ns": 200 * n, "peak_rss_bytes": 2097152 + n}
        if entry["library"] != "tempus":
            return {"library": entry["library"], "backend": entry["backend"],
                    "revision": bench_compare.COMPETITORS[entry["library"]]["revision"],
                    "optimize_mode": "ReleaseFast", "workload": workload, "spec": spec,
                    "outcome": outcome, "stats": stats, "skipped": skipped,
                    "reason": reason}
        backend = entry["backend"]
        if skipped:
            raw = {"workload": workload, "backend": backend, "skipped": True,
                   "reason": reason}
        else:
            raw = {"workload": workload, "backend": backend, "spec": spec,
                   "outcome": dict(outcome, backend_kind=backend),
                   "stats": dict(stats, ops=spec["iterations"], cpu_ns=10, alloc_calls=0,
                                 process_peak_rss_bytes=stats["peak_rss_bytes"],
                                 current_rss_bytes=1),
                   "alloc_calls": 0, "live_bytes_after_deinit": 0,
                   "metrics": {"syscalls": 7 * n}}
        return {"meta": {"optimize_mode": "ReleaseFast"},
                "backends": {"supported": True, "records": [raw]}}

class RecordsValidationTest(unittest.TestCase):
    def test_valid_trial_record_and_artifact(self):
        trial = make_trial()
        self.assertIs(records.validate_trial(trial, TEMPUS_IO, TIMER), trial)
        artifact = make_artifact()
        self.assertIs(records.validate_artifact(artifact), artifact)
        self.assertEqual(records.SERIES_COLORS, {
            TEMPUS_IO: "#4e79a7", TEMPUS_EPOLL: "#76b7b2", "libxev": "#f28e2b",
            "libuv": "#59a14f", "zio": "#e15759", "zix": "#b07aa1"})
    def test_trial_rejects_bad_outcome_spec_and_metrics(self):
        mutations = [
            lambda t: t["spec"].update(seed=1), lambda t: t["outcome"].update(completed=0),
            lambda t: t["outcome"].update(bytes=1), lambda t: t["outcome"].update(failures=1),
            lambda t: t.update(optimize_mode="ReleaseSafe"),
            lambda t: t["stats"].update(p50_ns=-1), lambda t: t["stats"].update(p99_ns="1"),
            lambda t: t.update(library="libuv"), lambda t: t.update(backend="epoll"),
            lambda t: t.update(workload="udp_exchange"),
            lambda t: t["stats"].update(p50_ns=300),
        ]
        for mutate in mutations:
            trial = make_trial(); mutate(trial)
            self.assertRaises(VALIDATION, records.validate_trial, trial, TEMPUS_IO, TIMER)
        bad = make_trial("libxev", TIMER, backend_syscalls=5)
        self.assertRaises(VALIDATION, records.validate_trial, bad, "libxev", TIMER)
    def test_skipped_trial_and_reason_rules(self):
        skipped = make_trial(skipped=True, reason="io_uring_unavailable")
        self.assertIs(records.validate_trial(skipped, TEMPUS_IO, TIMER), skipped)
        for trial in (make_trial(skipped=True, reason=""),
                      make_trial(skipped=True, reason="   "),
                      make_trial(skipped=False, reason="unexpected"),
                      make_trial(skipped="yes", reason="x")):
            self.assertRaises(VALIDATION, records.validate_trial, trial, TEMPUS_IO, TIMER)
    def test_record_validation_rules(self):
        records.validate_record(make_record())
        records.validate_record(
            make_record(skipped=True, reason="no_async_udp_recv_cancel_callback"))
        bad_cases = []
        bad = make_record(skipped=True, reason=""); bad_cases.append(bad)
        bad = make_record(skipped=True, reason="x"); bad["throughput_ops_per_sec"] = 1
        bad_cases.append(bad)
        bad = make_record("libxev", backend_syscalls=5); bad_cases.append(bad)
        for update in ({"syscalls": None}, {"syscalls_source": "bogus"},
                       {"p50_ns": -5}, {"p50_ns": 3000}, {"series": "unknown"}):
            bad = make_record(); bad.update(update); bad_cases.append(bad)
        for record in bad_cases:
            self.assertRaises(VALIDATION, records.validate_record, record)
    def test_artifact_validation_rules(self):
        mutations = [
            lambda a: a.update(seed=1), lambda a: a.update(trials=0),
            lambda a: a.update(schema_version=2), lambda a: a.update(optimize_mode=""),
            lambda a: a.update(schema_version=True), lambda a: a["host"].pop("cpu"),
            lambda a: a["host"].update(strace_available="yes"),
            lambda a: a["host"].update(strace_available=False),
            lambda a: a["revisions"].update(libuv="b" * 40),
            lambda a: a["revisions"].update(tempus="not-a-sha"),
            lambda a: a.update(records=[]),
            lambda a: a.update(records=[make_record(), make_record()]),
            lambda a: a["records"][0].update(trials=2),
            lambda a: a["records"][0].update(library="libxev"), lambda a: a.update(trials=2),
        ]
        for mutate in mutations:
            artifact = make_artifact(); mutate(artifact)
            self.assertRaises(VALIDATION, records.validate_artifact, artifact)
    def test_aggregate_medians_and_skipped(self):
        trials = []
        for n in (1, 2, 3):
            trial = make_trial()
            trial["stats"].update(throughput_ops_per_sec=100 * n, p50_ns=10 * n,
                                  p99_ns=20 * n, peak_rss_bytes=1000 * n)
            trial["backend_syscalls"] = n
            trials.append(trial)
        record = records.aggregate_record(TEMPUS_IO, TIMER, trials, 50, "strace_total")
        self.assertEqual(
            (record["throughput_ops_per_sec"], record["p50_ns"], record["backend_syscalls"],
             record["syscalls"], record["trials"]), (200, 20, 2, 50, 3))
        skipped = [make_trial(skipped=True, reason="io_uring_unavailable") for _ in range(3)]
        record = records.aggregate_record(TEMPUS_IO, TIMER, skipped, 50, "strace_total")
        self.assertEqual((record["skipped"], record["syscalls"], record["syscalls_source"]),
                         (True, None, "skipped"))
        self.assertRaises(VALIDATION, records.aggregate_record, TEMPUS_IO, TIMER,
                          [trials[0], skipped[0]])
    def test_host_metadata_collects_zig_version(self):
        host = records.collect_host_metadata(
            "zig", True, run=lambda *a, **k: completed(stdout="0.17.1\n"))
        self.assertEqual(host["zig_version"], "0.17.1"); self.assertTrue(host["strace_available"])
        self.assertTrue(all(host[key] for key in ("os", "arch", "kernel", "cpu")))
        host = records.collect_host_metadata(
            "zig", False, run=lambda *a, **k: completed(returncode=1))
        self.assertEqual(host["zig_version"], "unknown")
    def test_host_metadata_sanitizes_non_ascii(self):
        self.assertEqual(records.ascii_text("Ryz\u00e9n 350 \u4e2d\u6587"), "Ryzen 350")
        artifact = make_artifact()
        artifact["host"].update(cpu="Ryz\u00e9n 350 \u4e2d\u6587",
                                kernel="6.18.40.1-mi\u00e7rosoft")
        svg = charts.render_all(artifact)["throughput-chart.svg"]
        self.assertIn("Ryzen 350", svg); self.assertIn("6.18.40.1-microsoft", svg)
        records.validate_artifact(artifact)
        self.assertEqual(artifact["host"]["cpu"], "Ryzen 350")

class MedianRatioTest(unittest.TestCase):
    def test_median_and_ratio(self):
        for values, expected in (([5], 5), ([30, 10, 20], 20), ([10, 20], 15),
                                 ([10, 11], 11), ([10, 1, 5, 2], 4)):
            self.assertEqual(records.median_int(values), expected)
        for bad in ([], [1, -1], [1, 2.5], [True]):
            self.assertRaises(ValueError, records.median_int, bad)
        self.assertAlmostEqual(records.ratio(10, 4), 2.5); self.assertEqual(
            records.ratio(0, 4), 0.0)
        for numerator, denominator in ((10, 0), (0, 0), (None, 2), (2, None)):
            self.assertIsNone(records.ratio(numerator, denominator))

class StraceTest(unittest.TestCase):
    def test_parse_strace_total_formats(self):
        header = ("% time     seconds  usecs/call     calls    errors syscall\n"
                  "------ ----------- ----------- --------- --------- ----------------\n")
        with_errors = (header + " 50.00    0.000500          10         5           write\n"
                       + "------ ----------- ----------- --------- --------- ----------------\n"
                       + "100.00    0.001000          20        50         2 total\n")
        without_errors = (header + "100.00    0.001000          20        50           total\n")
        self.assertEqual(runner.parse_strace_total(with_errors), 50)
        self.assertEqual(runner.parse_strace_total(without_errors), 50)
        self.assertEqual(runner.parse_strace_total("100.00 0.001 2 12345 total\n"), 12345)
        for bad in ("", "no summary here\ntotal\n", "100.00 0.001 2 3 4 5\n"):
            self.assertIsNone(runner.parse_strace_total(bad))
    def test_strace_availability_probe(self):
        def run_ok(command, **kwargs):
            self.assertEqual(command[0], "strace")
            return completed()
        self.assertTrue(runner.strace_available("strace", run=run_ok))
        self.assertFalse(runner.strace_available(
            "strace", run=lambda c, **k: completed(returncode=1)))
        def missing(command, **kwargs):
            raise OSError("missing")
        self.assertFalse(runner.strace_available("strace", run=missing))
        def timeout(command, **kwargs):
            raise subprocess.TimeoutExpired(command, kwargs.get("timeout"))
        self.assertFalse(runner.strace_available("strace", run=timeout))

class RunnerTest(unittest.TestCase):
    def test_rotation_and_cli_parsers(self):
        series = ["a", "b", "c", "d", "e"]
        self.assertEqual(runner.rotate_series(series, 0), series)
        self.assertEqual(runner.rotate_series(series, 1), ["b", "c", "d", "e", "a"])
        self.assertEqual(runner.rotate_series(series, 2), ["c", "d", "e", "a", "b"])
        self.assertEqual(runner.rotate_series(series, 5), series)
        self.assertEqual(runner.rotate_series([], 3), [])
        self.assertEqual(runner.parse_workloads("all"), list(bench_compare.WORKLOAD_ORDER))
        self.assertEqual(runner.parse_workloads("close_drain,timer_churn"),
                         ["timer_churn", "close_drain"])
        self.assertEqual(runner.parse_libraries("tempus,libuv,libuv,zio"),
                         ["tempus", "libuv", "zio"])
        for bad in ("", "unknown", "timer_churn,nope"):
            self.assertRaises(RUNNER_ERROR, runner.parse_workloads, bad)
        for bad in ("", "unknown", "tempus,nope"):
            self.assertRaises(RUNNER_ERROR, runner.parse_libraries, bad)
    def test_mocked_comparison_rotation_medians_and_strace(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = make_cache(directory)
            fake = FakeBench()
            artifact = runner.run_comparison(
                cache_dir=cache, trials=3, timeout=5,
                workloads=["timer_churn", "cancellation"],
                libraries=["tempus", "libxev", "libuv"],
                use_strace=True, repo_root=directory, run=fake)
        self.assertEqual((artifact["trials"], len(artifact["records"])), (3, 8))
        self.assertEqual(artifact["revisions"]["tempus"], TEMPUS_SHA)
        self.assertEqual(artifact["host"]["zig_version"], "0.17.1")
        self.assertTrue(artifact["host"]["strace_available"])
        by_key = {(r["series"], r["workload"]): r for r in artifact["records"]}
        timer = by_key[(TEMPUS_IO, TIMER)]
        self.assertEqual(
            (timer["throughput_ops_per_sec"], timer["p50_ns"], timer["p99_ns"]),
            (2000, 200, 400))
        self.assertEqual(
            (timer["peak_rss_bytes"], timer["backend_syscalls"], timer["syscalls"]),
            (2097154, 14, 50))
        self.assertEqual(timer["syscalls_source"], "strace_total")
        libuv = by_key[("libuv", "cancellation")]
        self.assertTrue(libuv["skipped"])
        self.assertEqual(libuv["reason"], "no_async_udp_recv_cancel_callback")
        self.assertIsNone(libuv["syscalls"])
        self.assertEqual(libuv["syscalls_source"], "skipped")
        expected = [TEMPUS_IO, TEMPUS_EPOLL, "libxev", "libuv"]
        orders = (expected, expected[1:] + expected[:1], expected[2:] + expected[:2])
        for trial, order in enumerate(orders):
            start = trial * 4
            self.assertEqual([item[0] for item in fake.order[start:start + 4]], order)
        self.assertEqual(len(fake.strace_calls), 7)
    def test_no_strace_and_skipped_io_uring(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = make_cache(directory)
            fake = FakeBench(skipped_io_uring=True)
            artifact = runner.run_comparison(
                cache_dir=cache, trials=1, timeout=5,
                workloads=["timer_churn"], libraries=["tempus"],
                use_strace=False, repo_root=directory, run=fake)
        self.assertFalse(artifact["host"]["strace_available"])
        by_series = {r["series"]: r for r in artifact["records"]}
        self.assertTrue(by_series[TEMPUS_IO]["skipped"])
        self.assertEqual(by_series[TEMPUS_IO]["reason"], "io_uring_unavailable")
        epoll = by_series[TEMPUS_EPOLL]
        self.assertFalse(epoll["skipped"])
        self.assertIsNone(epoll["syscalls"])
        self.assertEqual(
            (epoll["syscalls_source"], epoll["backend_syscalls"]), ("unavailable", 7))
        self.assertEqual([c for c in fake.calls if c[0] == "strace"], [])
    def test_execution_timeout_and_validation_failures(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = make_cache(directory)
            def nonzero(command, **kwargs):
                return completed(returncode=2, stderr="boom")
            def timeout(command, **kwargs): raise subprocess.TimeoutExpired(
                command, kwargs.get("timeout"))
            def malformed(command, **kwargs):
                return completed(stdout="{not json")
            def invalid(command, **kwargs):
                if command[0] == "zig":
                    return completed(stdout="0.17.1\n")
                payload = {
                    "library": "libuv", "backend": "epoll",
                    "revision": bench_compare.COMPETITORS["libuv"]["revision"],
                    "optimize_mode": "ReleaseFast", "workload": TIMER,
                    "spec": dict(bench_compare.WORKLOAD_SPECS[TIMER]),
                    "outcome": {"completed": 1, "bytes": 0, "failures": 0},
                    "stats": {"elapsed_ns": 1, "throughput_ops_per_sec": 1,
                              "p50_ns": 1, "p99_ns": 1, "peak_rss_bytes": 1},
                    "skipped": False, "reason": ""}
                return completed(stdout=json.dumps(payload))
            cases = (
                (nonzero, "boom", cache),
                (timeout, "timed out", cache),
                (malformed, "malformed JSON", cache),
                (invalid, "invalid libuv/timer_churn", cache),
                (nonzero, "missing benchmark binary", pathlib.Path(directory) / "empty"),
            )
            for run, pattern, custom_cache in cases:
                with self.assertRaisesRegex(RUNNER_ERROR, pattern):
                    runner.run_comparison(
                        custom_cache, trials=1, timeout=5, workloads=["timer_churn"],
                        libraries=["libuv"], use_strace=False,
                        repo_root=directory, run=run)
    def test_runner_main_writes_artifact_and_reports_errors(self):
        with tempfile.TemporaryDirectory() as directory:
            cache = make_cache(directory)
            output = pathlib.Path(directory) / "out" / "artifact.json"
            fake = FakeBench()
            stdout, stderr = io.StringIO(), io.StringIO()
            status = runner.main(
                ["--cache-dir", str(cache), "--output", str(output), "--trials", "1",
                 "--workloads", "timer_churn", "--libraries", "libuv", "--no-strace"],
                run=fake, stdout=stdout, stderr=stderr)
            self.assertEqual(status, 0, stderr.getvalue())
            records.validate_artifact(json.loads(output.read_text(encoding="ascii")))
            self.assertIn("wrote", stdout.getvalue())
            stdout, stderr = io.StringIO(), io.StringIO()
            status = runner.main(
                ["--cache-dir", str(cache), "--output", str(output),
                 "--libraries", "bogus"], run=fake, stdout=stdout, stderr=stderr)
            self.assertEqual(status, 1)
            self.assertIn("unknown library", stderr.getvalue())

class ChartsTest(unittest.TestCase):
    def test_all_charts_parse_bounds_determinism_and_safety(self):
        artifact = full_artifact()
        first, second = charts.render_all(artifact), charts.render_all(artifact)
        self.assertEqual(set(first), set(charts.CHART_FILES))
        for name in charts.CHART_FILES:
            text = first[name]
            with self.subTest(name=name):
                self.assertEqual(text, second[name])
                text.encode("ascii")
                self.assertLessEqual(len(text.splitlines()), 600)
                for line in text.splitlines():
                    self.assertLessEqual(len(line), 120)
                root = ET.fromstring(text)
                self.assertEqual((root.tag, root.attrib.get("role")),
                                 (SVG_NS + "svg", "img"))
                self.assertTrue(root.find(SVG_NS + "title").text)
                self.assertTrue(root.find(SVG_NS + "desc").text)
                lower = text.lower()
                for marker in ("<script", "<foreignobject", "xlink:href", "@import",
                               'href="http', "url(http"):
                    self.assertNotIn(marker, lower)
                for entry in records.SERIES:
                    self.assertIn(entry["name"], text)
                for workload in bench_compare.WORKLOAD_ORDER:
                    self.assertIn(workload, text)
                for expected in ("skipped", "ReleaseFast", "0x9e3779b97f4a7c15"):
                    self.assertIn(expected, text)
        self.assertIn("strace available", first["syscalls-chart.svg"])
        throughput_svg = first["throughput-chart.svg"]
        self.assertIn("tcp_echo (16 pairs, 2000 it, 1024 B)", throughput_svg)
        self.assertIn("udp_exchange (16 pairs, 5000 it, 512 B)", throughput_svg)
    def test_escaping_and_syscalls_unavailable(self):
        artifact = full_artifact(strace_available=False)
        artifact["host"]["cpu"] = 'CPU <x> & "q" \'a\''
        artifact["host"]["kernel"] = "6.0 <test>&"
        svgs = charts.render_all(artifact)
        syscalls_svg = svgs["syscalls-chart.svg"]
        self.assertIn("strace unavailable", syscalls_svg)
        self.assertIn("n/a", syscalls_svg)
        ET.fromstring(syscalls_svg)
        throughput_svg = svgs["throughput-chart.svg"]
        for escaped in ("&lt;x&gt;", "&amp;", "&quot;q&quot;", "&apos;a&apos;"):
            self.assertIn(escaped, throughput_svg)
        ET.fromstring(throughput_svg)
        self.assertEqual(charts.xml_escape("<>&\"'"), "&lt;&gt;&amp;&quot;&apos;")
        self.assertEqual(charts.format_throughput(1_240_000), "1.24M ops/s")
        self.assertEqual(charts.format_throughput(12_345), "12.3k ops/s")
        self.assertEqual(charts.format_throughput(42), "42 ops/s")
        self.assertEqual(charts.format_throughput(None), "n/a")
        self.assertEqual(charts.format_latency_pair(12_400, 28_100), "12.4 / 28.1 us")
        self.assertEqual(charts.format_latency_pair(400, 900), "400 / 900 ns")
        self.assertEqual(charts.format_latency_pair(983, 2_800), "983 ns / 2.8 us")
        self.assertEqual(charts.format_latency_pair(999_000, 1_200_000),
                         "999.0 us / 1.20 ms")
        self.assertEqual(charts.format_latency(12_400), "12.4 us")
        self.assertEqual(charts.format_rss(4 * 1024 * 1024 + 200 * 1024), "4.20 MiB")
        self.assertEqual(charts.format_syscalls(9811), "9,811")
        self.assertEqual(charts.format_syscalls(None), "n/a")

class ReportTest(unittest.TestCase):
    def _write_readme(self, directory):
        path = pathlib.Path(directory) / "README.md"
        write_ascii(path, "Before prose.\n\n" + report.START_MARKER + "\nOld block\n"
                    + report.END_MARKER + "\nAfter prose.\n")
        return path
    def test_marker_replace_and_check_flow(self):
        artifact = full_artifact()
        with tempfile.TemporaryDirectory() as directory:
            readme = self._write_readme(directory)
            charts_dir = pathlib.Path(directory) / "charts"
            report.write_outputs(artifact, readme, charts_dir)
            text = readme.read_text(encoding="ascii")
            self.assertTrue(text.startswith("Before prose.\n\n" + report.START_MARKER))
            self.assertTrue(text.endswith(report.END_MARKER + "\nAfter prose.\n"))
            self.assertNotIn("Old block", text)
            self.assertIn("| Workload | Library | Backend | Throughput |", text)
            self.assertIn("(charts/throughput-chart.svg)", text)
            self.assertIn("0x9e3779b97f4a7c15", text)
            self.assertIn("libuv `cancellation`: no_async_udp_recv_cancel_callback", text)
            self.assertIn("zix `timer_churn`: no_timer_primitive", text)
            self.assertIn("Timing: medians of 3 fresh isolated processes", text)
            self.assertIn("backend_syscalls=10", text)
            for line in text.splitlines():
                self.assertLessEqual(len(line), 120)
            self.assertEqual(report.check_outputs(artifact, readme, charts_dir), [])
            first_readme = readme.read_bytes()
            first_svgs = {name: (charts_dir / name).read_bytes() for name in charts.CHART_FILES}
            report.write_outputs(artifact, readme, charts_dir)
            self.assertEqual(first_readme, readme.read_bytes())
            for name in charts.CHART_FILES:
                self.assertEqual(first_svgs[name], (charts_dir / name).read_bytes())
            readme2 = pathlib.Path(directory) / "README2.md"
            write_ascii(readme2, text.replace("Head-to-Head Comparison", "Stale", 1))
            mismatches = report.check_outputs(artifact, readme2, charts_dir)
            self.assertTrue(any("README2.md" in item for item in mismatches))
            write_ascii(charts_dir / "rss-chart.svg", "stale\n")
            mismatches = report.check_outputs(artifact, readme, charts_dir)
            self.assertTrue(any("rss-chart.svg" in item for item in mismatches))
    def test_missing_and_duplicate_markers(self):
        cases = (
            "no markers here",
            report.START_MARKER + report.END_MARKER + report.START_MARKER + report.END_MARKER,
            report.END_MARKER + report.START_MARKER,
        )
        for text in cases:
            self.assertRaises(REPORT_ERROR, report.replace_block, text, "body")
        self.assertRaises(REPORT_ERROR, report.render_markdown, {"schema_version": 1})
    def test_report_cli_write_and_check_exit_codes(self):
        artifact = full_artifact()
        with tempfile.TemporaryDirectory() as directory:
            base = pathlib.Path(directory)
            readme = self._write_readme(directory)
            charts_dir = base / "charts"
            input_path = base / "artifact.json"
            write_ascii(input_path, json.dumps(artifact))
            args = ["--input", str(input_path), "--readme", str(readme),
                    "--charts-dir", str(charts_dir)]
            def run_cli(*extra):
                out, err = io.StringIO(), io.StringIO()
                status = report.main(args + list(extra), stdout=out, stderr=err)
                return status, out.getvalue(), err.getvalue()
            status, out, err = run_cli()
            self.assertEqual((status, "wrote 5 file(s)" in out), (0, True))
            status, out, err = run_cli("--check")
            self.assertEqual((status, "up to date" in out), (0, True))
            write_ascii(charts_dir / "rss-chart.svg", "stale\n")
            status, out, err = run_cli("--check")
            self.assertEqual((status, "rss-chart.svg" in err), (1, True))

class BoundsAndPathsTest(unittest.TestCase):
    def test_source_and_bench_outputs_respect_limits_and_paths(self):
        sources = sorted((ROOT / "scripts" / "bench_compare").glob("*.py"))
        readme = ROOT / "bench" / "README.md"
        svgs = sorted((ROOT / "bench" / "charts").glob("*.svg"))
        self.assertEqual(len(svgs), 4)
        checked = sources + [ROOT / "scripts" / "test_bench_compare_report.py", readme] + svgs
        for path in checked:
            text = path.read_text(encoding="utf-8")
            with self.subTest(path=path.name):
                text.encode("ascii")
                if path.suffix in (".py", ".svg"):
                    self.assertLessEqual(len(text.splitlines()), 600)
                for line in text.splitlines():
                    self.assertLessEqual(len(line), 120)
        for path in sources + [readme] + svgs:
            text = path.read_text(encoding="utf-8")
            for banned in ("/home/", "C:\\Users\\", "refs/heads/", "origin/main",
                           "origin/master"):
                with self.subTest(path=path.name, banned=banned):
                    self.assertNotIn(banned, text)
        for path in svgs:
            ET.fromstring(path.read_text(encoding="ascii"))


if __name__ == "__main__":
    unittest.main()
