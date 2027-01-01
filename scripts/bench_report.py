"""Validate benchmark request metadata and post the result link comment."""

from collections.abc import Callable, Mapping
import os
import re
import subprocess
import sys
import tempfile

PR_PATTERN = re.compile(r"^[0-9]+$")
SHA_PATTERN = re.compile(r"^[0-9a-f]{40}$")
ARTIFACT_ID_PATTERN = re.compile(r"^[0-9]+$")
GH_TIMEOUT_SECONDS = 30


class ReportError(RuntimeError):
    pass


def build_comment(pr: str, revision: str, run_url: str, artifact_url: str) -> str:
    if PR_PATTERN.fullmatch(pr) is None:
        raise ValueError(f"Invalid pull request number: {pr}")
    if SHA_PATTERN.fullmatch(revision) is None:
        raise ValueError(f"Invalid revision: {revision}")
    prefix = f"{run_url}/artifacts/"
    if not artifact_url.startswith(prefix):
        raise ValueError(f"Invalid artifact URL: {artifact_url}")
    artifact_id = artifact_url[len(prefix):]
    if ARTIFACT_ID_PATTERN.fullmatch(artifact_id) is None:
        raise ValueError(f"Invalid artifact URL: {artifact_url}")
    return (
        f"## Benchmark results for PR #{pr}\n\n"
        f"Revision: {revision}\n\n"
        f"Run: {run_url}\n\n"
        f"Artifact: [bench-results-{pr}-{revision}]({artifact_url})\n"
    )


def post_comment(
    pr: str,
    body: str,
    run: Callable[..., subprocess.CompletedProcess] = subprocess.run,
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        path = os.path.join(directory, "benchmark-comment.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(body)
        command = ["gh", "pr", "comment", pr, "--body-file", path]
        try:
            result = run(
                command, capture_output=True, text=True, check=False, timeout=GH_TIMEOUT_SECONDS
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise ReportError(str(exc)) from exc
        if result.returncode != 0:
            detail = result.stderr.strip() or "gh pr comment failed"
            raise ReportError(detail)


def main(
    environ: Mapping[str, str] | None = None,
    post: Callable[[str, str], None] | None = None,
    stdout=None,
    stderr=None,
) -> int:
    environ = os.environ if environ is None else environ
    post = post_comment if post is None else post
    stdout = sys.stdout if stdout is None else stdout
    stderr = sys.stderr if stderr is None else stderr
    pr = environ.get("PR_NUMBER", "")
    revision = environ.get("REVISION", "")
    run_url = environ.get("RUN_URL", "")
    artifact_url = environ.get("ARTIFACT_URL", "")
    try:
        body = build_comment(pr, revision, run_url, artifact_url)
    except ValueError as exc:
        print(str(exc), file=stderr)
        return 1
    try:
        post(pr, body)
    except ReportError as exc:
        print(str(exc), file=stderr)
        return 1
    print(f"Posted benchmark link for PR #{pr}.", file=stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
