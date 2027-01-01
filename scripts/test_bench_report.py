import io
import pathlib
import subprocess
import sys
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import bench_report


SHA = "b" * 40
RUN_URL = "https://github.com/owner/repo/actions/runs/99"
ARTIFACT_URL = f"{RUN_URL}/artifacts/12345"
BODY = (
    "## Benchmark results for PR #42\n\n"
    f"Revision: {SHA}\n\n"
    f"Run: {RUN_URL}\n\n"
    f"Artifact: [bench-results-42-{SHA}]({ARTIFACT_URL})\n"
)


def env_for(**values):
    base = {
        "PR_NUMBER": "42",
        "REVISION": SHA,
        "RUN_URL": RUN_URL,
        "ARTIFACT_URL": ARTIFACT_URL,
    }
    base.update(values)
    return base


def run_main(environ, post):
    stdout = io.StringIO()
    stderr = io.StringIO()
    status = bench_report.main(environ=environ, post=post, stdout=stdout, stderr=stderr)
    return status, stdout.getvalue(), stderr.getvalue()


class ReportTest(unittest.TestCase):
    def test_build_comment_renders_validated_link(self):
        self.assertEqual(
            bench_report.build_comment("42", SHA, RUN_URL, ARTIFACT_URL),
            BODY,
        )

    def test_invalid_pr_number(self):
        for pr in ("", "abc", "1a", "１２", "1/2"):
            with self.subTest(pr=pr):
                with self.assertRaisesRegex(ValueError, "Invalid pull request"):
                    bench_report.build_comment(pr, SHA, RUN_URL, ARTIFACT_URL)

    def test_invalid_revision(self):
        for revision in ("", "abc", "B" * 40, "b" * 39, "b" * 41, "g" * 40):
            with self.subTest(revision=revision):
                with self.assertRaisesRegex(ValueError, "Invalid revision"):
                    bench_report.build_comment("42", revision, RUN_URL, ARTIFACT_URL)

    def test_invalid_artifact_url(self):
        invalid = (
            "https://github.com/owner/repo/actions/runs/1/artifacts/2",
            f"{RUN_URL}/artifacts/",
            f"{RUN_URL}/artifacts/abc",
            f"{RUN_URL}/artifacts/12/34",
            f"{RUN_URL}/artifacts/12?x=1",
            f"{RUN_URL}/artifact/123",
        )
        for artifact_url in invalid:
            with self.subTest(artifact_url=artifact_url):
                with self.assertRaisesRegex(ValueError, "Invalid artifact URL"):
                    bench_report.build_comment("42", SHA, RUN_URL, artifact_url)

    def test_post_comment_passes_body_file_to_gh_and_cleans_up(self):
        captured = {}

        def fake_run(command, **kwargs):
            path = command[command.index("--body-file") + 1]
            with open(path, encoding="utf-8") as handle:
                captured["body"] = handle.read()
            captured["command"] = command
            captured["path"] = path
            captured["kwargs"] = kwargs
            return subprocess.CompletedProcess(command, 0, "", "")

        bench_report.post_comment("42", "comment body", run=fake_run)

        self.assertEqual(
            captured["command"][:5], ["gh", "pr", "comment", "42", "--body-file"]
        )
        self.assertEqual(captured["body"], "comment body")
        self.assertFalse(pathlib.Path(captured["path"]).exists())
        self.assertEqual(captured["kwargs"].get("capture_output"), True)
        self.assertEqual(captured["kwargs"].get("text"), True)
        self.assertEqual(
            captured["kwargs"].get("timeout"), bench_report.GH_TIMEOUT_SECONDS
        )

    def test_post_comment_failure_raises_report_error(self):
        def failing_run(command, **kwargs):
            return subprocess.CompletedProcess(command, 1, "", "denied")

        with self.assertRaisesRegex(bench_report.ReportError, "denied"):
            bench_report.post_comment("42", "comment body", run=failing_run)

    def test_post_comment_timeout_raises_report_error(self):
        def timeout_run(command, **kwargs):
            raise subprocess.TimeoutExpired(command, kwargs["timeout"])

        with self.assertRaisesRegex(bench_report.ReportError, "timed out"):
            bench_report.post_comment("42", "comment body", run=timeout_run)

    def test_main_posts_validated_comment(self):
        calls = []

        status, _, _ = run_main(env_for(), lambda pr, body: calls.append((pr, body)))

        self.assertEqual(status, 0)
        self.assertEqual(calls, [("42", BODY)])

    def test_main_rejects_invalid_artifact_without_posting(self):
        calls = []

        status, _, stderr = run_main(
            env_for(ARTIFACT_URL=f"{RUN_URL}/artifacts/bad"),
            lambda pr, body: calls.append((pr, body)),
        )

        self.assertEqual(status, 1)
        self.assertEqual(calls, [])
        self.assertIn("Invalid artifact URL", stderr)

    def test_main_post_failure_returns_one(self):
        def failing_post(pr, body):
            raise bench_report.ReportError("post failed")

        status, _, stderr = run_main(env_for(), failing_post)

        self.assertEqual(status, 1)
        self.assertIn("post failed", stderr)


if __name__ == "__main__":
    unittest.main()
