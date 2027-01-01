import io
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import bench_authorize


SHA = "a" * 40
REPO = "owner/repo"
PERMISSION_KEY = (f"repos/{REPO}/collaborators/alice/permission", ".permission")
PULL_KEY = (f"repos/{REPO}/pulls/42", '.state + " " + .head.sha')


def make_api(responses):
    calls = []

    def api(endpoint, jq):
        calls.append((endpoint, jq))
        value = responses[(endpoint, jq)]
        if isinstance(value, Exception):
            raise value
        return value

    return api, calls


def api_for(permission="write", pull=f"open {SHA}", pr="42"):
    pull_key = (f"repos/{REPO}/pulls/{pr}", '.state + " " + .head.sha')
    return make_api({PERMISSION_KEY: permission, pull_key: pull})


def env_for(event_name, **values):
    base = {
        "GITHUB_EVENT_NAME": event_name,
        "GITHUB_REPOSITORY": REPO,
        "GITHUB_ACTOR": "alice",
        "GITHUB_REF": "refs/heads/main",
    }
    base.update(values)
    return base


def comment_event(body="/bench", number=42):
    return {"comment": {"body": body}, "issue": {"number": number, "pull_request": {}}}


def dispatch_event(pr):
    return {"inputs": {"pr": pr}}


def write_event(directory, event):
    path = pathlib.Path(directory) / "event.json"
    path.write_text(json.dumps(event), encoding="utf-8")
    return str(path)


class AuthorizeTest(unittest.TestCase):
    def test_issue_comment_exact_bench_allows_open_pull_request(self):
        api, calls = api_for()

        result = bench_authorize.authorize(env_for("issue_comment"), api, comment_event())

        self.assertTrue(result.allowed)
        self.assertEqual(result.pr, "42")
        self.assertEqual(result.sha, SHA)
        self.assertEqual(result.message, "")
        self.assertEqual(calls, [PERMISSION_KEY, PULL_KEY])

    def test_comment_must_be_exact_bench(self):
        for body in ("", "/bench ", "/bench\n", "please /bench", "/BENCH"):
            with self.subTest(body=body):
                api, calls = api_for()

                result = bench_authorize.authorize(
                    env_for("issue_comment"), api, comment_event(body)
                )

                self.assertFalse(result.allowed)
                self.assertEqual(result.pr, "")
                self.assertEqual(result.sha, "")
                self.assertIn("/bench", result.message)
                self.assertEqual(calls, [])

    def test_admin_and_write_permissions_are_allowed(self):
        for permission in ("admin", "write"):
            with self.subTest(permission=permission):
                api, _ = api_for(permission)

                result = bench_authorize.authorize(env_for("issue_comment"), api, comment_event())

                self.assertTrue(result.allowed)
                self.assertEqual(result.sha, SHA)

    def test_other_permission_and_lookup_failure_are_ignored(self):
        for response in ("read", "none", "", bench_authorize.GhError("api failed")):
            with self.subTest(response=response):
                api, calls = api_for(response)

                result = bench_authorize.authorize(env_for("issue_comment"), api, comment_event())

                self.assertFalse(result.allowed)
                self.assertEqual(result.pr, "42")
                self.assertEqual(result.sha, "")
                self.assertEqual(len(calls), 1)

    def test_closed_pull_request_is_ignored(self):
        api, _ = api_for(pull=f"closed {SHA}")

        result = bench_authorize.authorize(env_for("issue_comment"), api, comment_event())

        self.assertFalse(result.allowed)
        self.assertEqual(result.pr, "42")
        self.assertEqual(result.sha, "")
        self.assertIn("closed", result.message)

    def test_invalid_revision_fails(self):
        for revision in ("abc", "A" * 40, "a" * 39, "g" * 40):
            with self.subTest(revision=revision):
                api, _ = api_for(pull=f"open {revision}")

                with self.assertRaisesRegex(ValueError, "full commit SHA"):
                    bench_authorize.authorize(env_for("issue_comment"), api, comment_event())

    def test_invalid_pr_number_fails_before_api_call(self):
        for pr in ("", "abc", "12a", "１２", "1/2"):
            with self.subTest(pr=pr):
                api, calls = make_api({})

                with self.assertRaisesRegex(ValueError, "Invalid pull request"):
                    bench_authorize.authorize(
                        env_for("workflow_dispatch"), api, dispatch_event(pr)
                    )

                self.assertEqual(calls, [])

    def test_manual_dispatch_allows_main_only(self):
        api, _ = api_for(permission="admin", pull=f"open {SHA}", pr="7")

        result = bench_authorize.authorize(
            env_for("workflow_dispatch"), api, dispatch_event("7")
        )

        self.assertTrue(result.allowed)
        self.assertEqual(result.pr, "7")
        self.assertEqual(result.sha, SHA)

        api, calls = make_api({})
        env = env_for("workflow_dispatch", GITHUB_REF="refs/heads/feature")
        result = bench_authorize.authorize(env, api, dispatch_event("7"))

        self.assertFalse(result.allowed)
        self.assertEqual(result.pr, "")
        self.assertEqual(result.sha, "")
        self.assertIn("main", result.message)
        self.assertEqual(calls, [])

    def test_format_outputs(self):
        result = bench_authorize.Authorization(True, "42", SHA)
        self.assertEqual(
            bench_authorize.format_outputs(result),
            f"allowed=true\npr=42\nsha={SHA}\n",
        )
        denied = bench_authorize.Authorization(False, "42", "")
        self.assertEqual(
            bench_authorize.format_outputs(denied),
            "allowed=false\npr=42\nsha=\n",
        )

    def test_main_appends_outputs_and_reports_denial(self):
        api, _ = api_for(permission="read")
        with tempfile.TemporaryDirectory() as directory:
            output = pathlib.Path(directory) / "github_output"
            output.write_text("existing=1\n", encoding="utf-8")
            env = env_for(
                "issue_comment",
                GITHUB_EVENT_PATH=write_event(directory, comment_event()),
                GITHUB_OUTPUT=str(output),
            )
            stdout = io.StringIO()

            status = bench_authorize.main(
                environ=env, api=api, stdout=stdout, stderr=io.StringIO()
            )

            self.assertEqual(status, 0)
            self.assertEqual(
                output.read_text(encoding="utf-8"),
                "existing=1\nallowed=false\npr=42\nsha=\n",
            )
            self.assertIn("write permission", stdout.getvalue())

    def test_main_invalid_request_returns_one_without_outputs(self):
        api, calls = make_api({})
        with tempfile.TemporaryDirectory() as directory:
            output = pathlib.Path(directory) / "github_output"
            env = env_for(
                "workflow_dispatch",
                GITHUB_EVENT_PATH=write_event(directory, dispatch_event("not-a-number")),
                GITHUB_OUTPUT=str(output),
            )
            stderr = io.StringIO()

            status = bench_authorize.main(
                environ=env, api=api, stdout=io.StringIO(), stderr=stderr
            )

            self.assertEqual(status, 1)
            self.assertFalse(output.exists())
            self.assertIn("Invalid pull request", stderr.getvalue())
            self.assertEqual(calls, [])

    def test_gh_api_bounds_timeout(self):
        timeout = subprocess.TimeoutExpired(["gh"], bench_authorize.GH_TIMEOUT_SECONDS)
        with mock.patch.object(
            bench_authorize.subprocess, "run", side_effect=timeout
        ) as run:
            with self.assertRaises(bench_authorize.GhError):
                bench_authorize.gh_api("repos/x", ".x")
        self.assertEqual(run.call_args.kwargs["timeout"], bench_authorize.GH_TIMEOUT_SECONDS)


if __name__ == "__main__":
    unittest.main()
