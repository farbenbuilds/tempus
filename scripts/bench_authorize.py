"""Authorize /bench requests and resolve immutable pull request revisions."""

from collections.abc import Callable, Mapping
from dataclasses import dataclass
import json
import os
import re
import subprocess
import sys

PR_PATTERN = re.compile(r"^[0-9]+$")
SHA_PATTERN = re.compile(r"^[0-9a-f]{40}$")
ALLOWED_PERMISSIONS = frozenset(("admin", "write"))
GH_TIMEOUT_SECONDS = 30


class GhError(RuntimeError):
    pass


@dataclass(frozen=True)
class Authorization:
    allowed: bool
    pr: str = ""
    sha: str = ""
    message: str = ""


def load_event(environ: Mapping[str, str]) -> Mapping:
    path = environ.get("GITHUB_EVENT_PATH", "")
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as exc:
        raise ValueError(f"Could not read GitHub event JSON: {exc}") from exc


def gh_api(endpoint: str, jq: str) -> str:
    command = ["gh", "api", endpoint, "--jq", jq]
    try:
        result = subprocess.run(
            command, capture_output=True, text=True, check=False, timeout=GH_TIMEOUT_SECONDS
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise GhError(str(exc)) from exc
    if result.returncode != 0:
        detail = result.stderr.strip() or f"gh api failed: {endpoint}"
        raise GhError(detail)
    return result.stdout.strip()


def authorize(
    environ: Mapping[str, str],
    api: Callable[[str, str], str] = gh_api,
    event: Mapping | None = None,
) -> Authorization:
    event = load_event(environ) if event is None else event
    name = environ.get("GITHUB_EVENT_NAME", "")
    if name == "issue_comment":
        comment = event.get("comment") or {}
        if comment.get("body", "") != "/bench":
            message = "Ignoring comment that is not an exact /bench command."
            return Authorization(False, message=message)
        issue = event.get("issue") or {}
        pr = str(issue.get("number") or "")
    elif name == "workflow_dispatch":
        if environ.get("GITHUB_REF", "") != "refs/heads/main":
            return Authorization(False, message="Ignoring manual dispatch outside main.")
        inputs = event.get("inputs") or {}
        pr = str(inputs.get("pr") or "")
    else:
        return Authorization(False, message=f"Ignoring unsupported event {name}.")

    if PR_PATTERN.fullmatch(pr) is None:
        raise ValueError(f"Invalid pull request number: {pr}")

    repository = environ.get("GITHUB_REPOSITORY", "")
    actor = environ.get("GITHUB_ACTOR", "")
    permission_endpoint = f"repos/{repository}/collaborators/{actor}/permission"
    try:
        permission = api(permission_endpoint, ".permission").strip()
    except GhError:
        permission = "none"
    if permission not in ALLOWED_PERMISSIONS:
        message = (
            f"Ignoring request from {actor} without current write permission "
            f"({permission or 'none'})."
        )
        return Authorization(False, pr, "", message)

    pull_endpoint = f"repos/{repository}/pulls/{pr}"
    try:
        response = api(pull_endpoint, '.state + " " + .head.sha').split()
    except GhError as exc:
        raise ValueError(f"Could not resolve pull request {pr}: {exc}") from exc
    if len(response) != 2:
        raise ValueError(f"Could not resolve pull request {pr}: {response!r}")
    state, sha = response
    if state != "open":
        return Authorization(False, pr, "", f"Ignoring pull request {pr} with state {state}.")
    if SHA_PATTERN.fullmatch(sha) is None:
        raise ValueError(f"Resolved revision is not a full commit SHA: {sha}")
    return Authorization(True, pr, sha, "")


def format_outputs(result: Authorization) -> str:
    allowed = "true" if result.allowed else "false"
    return f"allowed={allowed}\npr={result.pr}\nsha={result.sha}\n"


def main(
    environ: Mapping[str, str] | None = None,
    api: Callable[[str, str], str] | None = None,
    stdout=None,
    stderr=None,
) -> int:
    environ = os.environ if environ is None else environ
    api = gh_api if api is None else api
    stdout = sys.stdout if stdout is None else stdout
    stderr = sys.stderr if stderr is None else stderr
    try:
        result = authorize(environ, api)
    except ValueError as exc:
        print(str(exc), file=stderr)
        return 1
    if result.message:
        print(result.message, file=stdout)
    output = format_outputs(result)
    path = environ.get("GITHUB_OUTPUT", "")
    if not path:
        stdout.write(output)
        return 0
    try:
        with open(path, "a", encoding="utf-8") as handle:
            handle.write(output)
    except OSError as exc:
        print(str(exc), file=stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
