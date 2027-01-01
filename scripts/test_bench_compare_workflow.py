"""Stdlib-only tests for the bench-compare GitHub Actions workflow."""

import os
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW_PATH = ROOT / ".github" / "workflows" / "bench-compare.yml"
BENCH_WORKFLOW_PATH = ROOT / ".github" / "workflows" / "bench.yml"
ALLOWLIST = (
    "bench/README.md",
    "bench/charts/throughput-chart.svg",
    "bench/charts/latency-chart.svg",
    "bench/charts/rss-chart.svg",
    "bench/charts/syscalls-chart.svg",
)
EXPECTED_ACTIONS = {
    "actions/checkout": "3d3c42e5aac5ba805825da76410c181273ba90b1",
    "mlugg/setup-zig": "d1434d08867e3ee9daa34448df10607b98908d29",
    "actions/upload-artifact": "b7c566a772e6b6bfb58ed0dc250532a479d7789f",
    "actions/download-artifact": "018cc2cf5baa6db3ef3c5f8a56943fffe632ef53",
}

def _strip_comment(text):
    quote = None
    index = 0
    while index < len(text):
        char = text[index]
        if quote:
            if quote == "'" and char == "'":
                if index + 1 < len(text) and text[index + 1] == "'":
                    index += 2
                    continue
                quote = None
            elif quote == '"' and char == "\\":
                index += 2
                continue
            elif quote == '"' and char == '"':
                quote = None
        elif char in ("'", '"'):
            quote = char
        elif char == "#" and (index == 0 or text[index - 1].isspace()):
            return text[:index].rstrip()
        index += 1
    return text

def _split_flow_items(body):
    items = []
    depth = 0
    quote = None
    start = 0
    index = 0
    while index < len(body):
        char = body[index]
        if quote:
            if quote == "'" and char == "'":
                if index + 1 < len(body) and body[index + 1] == "'":
                    index += 2
                    continue
                quote = None
            elif quote == '"' and char == "\\":
                index += 2
                continue
            elif quote == '"' and char == '"':
                quote = None
        elif char in ("'", '"'):
            quote = char
        elif char in ("{", "["):
            depth += 1
        elif char in ("}", "]"):
            depth -= 1
        elif char == "," and depth == 0:
            items.append(body[start:index].strip())
            start = index + 1
        index += 1
    tail = body[start:].strip()
    if tail:
        items.append(tail)
    return items

def _parse_scalar(text):
    text = _strip_comment(text).strip()
    if len(text) >= 2 and text[0] == "'" and text[-1] == "'":
        return text[1:-1].replace("''", "'")
    if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
        return text[1:-1].replace('\\"', '"').replace("\\\\", "\\")
    if text in ("true", "True"):
        return True
    if text in ("false", "False"):
        return False
    if text == "{}":
        return {}
    if text.startswith("{") and text.endswith("}"):
        result = {}
        inner = text[1:-1].strip()
        if inner:
            for item in _split_flow_items(inner):
                key, value = item.split(":", 1)
                result[key.strip()] = _parse_scalar(value.strip())
        return result
    if text.startswith("[") and text.endswith("]"):
        inner = text[1:-1].strip()
        if not inner:
            return []
        return [_parse_scalar(item) for item in _split_flow_items(inner)]
    if re.fullmatch(r"-?\d+", text):
        return int(text)
    return text

def _tokenize(text):
    tokens = []
    for raw in text.splitlines():
        if not raw.strip():
            continue
        stripped = raw.lstrip(" ")
        if stripped.startswith("#"):
            continue
        tokens.append((len(raw) - len(stripped), stripped.rstrip()))
    return tokens

def _parse_block(tokens, index, indent):
    if index >= len(tokens):
        return {}, index
    if tokens[index][1].startswith("- "):
        items = []
        while (
            index < len(tokens)
            and tokens[index][0] == indent
            and tokens[index][1].startswith("- ")
        ):
            content = tokens[index][1][2:].lstrip()
            if re.match(r"^[A-Za-z_][A-Za-z0-9_.-]*:(\s|$)", content):
                item_tokens = [(indent + 2, content)]
                index += 1
                while index < len(tokens) and tokens[index][0] > indent:
                    item_tokens.append(tokens[index])
                    index += 1
                value, _ = _parse_block(item_tokens, 0, indent + 2)
                items.append(value)
            else:
                items.append(_parse_scalar(content))
                index += 1
        return items, index
    mapping = {}
    while index < len(tokens) and tokens[index][0] == indent:
        content = tokens[index][1]
        if content.startswith("- "):
            break
        key, rest = content.split(":", 1)
        key = key.strip()
        rest = _strip_comment(rest).strip()
        if rest == "":
            index += 1
            if index < len(tokens) and tokens[index][0] > indent:
                value, index = _parse_block(tokens, index, tokens[index][0])
            else:
                value = None
            mapping[key] = value
        elif rest in ("|", "|-", "|+", ">", ">-", ">+"):
            indicator = rest
            index += 1
            lines = []
            while index < len(tokens) and tokens[index][0] > indent:
                lines.append(tokens[index])
                index += 1
            if not lines:
                value = ""
            elif indicator.startswith(">"):
                value = " ".join(item[1] for item in lines)
            else:
                base = min(item[0] for item in lines)
                value = "\n".join(" " * (item[0] - base) + item[1] for item in lines)
            mapping[key] = value
        else:
            mapping[key] = _parse_scalar(rest)
            index += 1
    return mapping, index

def load_workflow():
    raw = WORKFLOW_PATH.read_bytes()
    text = raw.decode("ascii")
    tokens = _tokenize(text)
    data, index = _parse_block(tokens, 0, 0)
    if index != len(tokens):
        raise AssertionError(f"unparsed workflow tokens at index {index}")
    return text, data

def _walk_uses(node):
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "uses":
                yield value
            yield from _walk_uses(value)
    elif isinstance(node, list):
        for item in node:
            yield from _walk_uses(item)

def _squash(text):
    return re.sub(r"\s+", " ", re.sub(r"\\\s*\n", " ", text)).strip()

def _find_step(steps, predicate, label):
    matches = [step for step in steps if predicate(step)]
    if len(matches) != 1:
        raise AssertionError(f"expected one {label} step, found {len(matches)}")
    return matches[0]


class WorkflowFileTest(unittest.TestCase):
    def test_workflow_file_exists_and_is_ascii_lf_within_limits(self):
        self.assertTrue(WORKFLOW_PATH.is_file(), f"missing {WORKFLOW_PATH}")
        raw = WORKFLOW_PATH.read_bytes()
        # git core.autocrlf=true may check out CRLF on Windows; bare CR is never allowed.
        body = raw.replace(b"\r\n", b"") if os.name == "nt" else raw
        self.assertNotIn(b"\r", body, "workflow has invalid line endings")
        self.assertTrue(all(byte < 128 for byte in raw), "workflow must be ASCII")
        text = raw.decode("ascii")
        self.assertTrue(text.endswith("\n"), "workflow must end with a newline")
        lines = text.splitlines()
        self.assertLessEqual(len(lines), 600, "workflow exceeds 600 lines")
        for number, line in enumerate(lines, 1):
            self.assertNotIn("\t", line, f"tab on workflow line {number}")
            self.assertLessEqual(len(line), 120, f"line {number} has {len(line)} cols")
    def test_top_level_name_permissions_and_concurrency(self):
        _, data = load_workflow()
        self.assertEqual(data.get("name"), "bench-compare")
        self.assertEqual(data.get("permissions"), {})
        concurrency = data.get("concurrency")
        self.assertIsInstance(concurrency, dict)
        self.assertEqual(concurrency.get("group"), "bench-compare-${{ github.ref }}")
        self.assertIs(concurrency.get("cancel-in-progress"), False)
    def test_triggers_are_dynamic_and_include_schedule_and_paths(self):
        _, data = load_workflow()
        triggers = data.get("on")
        self.assertIsInstance(triggers, dict)
        self.assertEqual(set(triggers), {"workflow_dispatch", "schedule", "push"})
        self.assertNotIn("pull_request", triggers)
        inputs = triggers["workflow_dispatch"]["inputs"]
        self.assertEqual(set(inputs), {"trials", "commit_refresh"})
        trials = inputs["trials"]
        self.assertEqual(trials["type"], "string")
        self.assertEqual(str(trials["default"]), "3")
        self.assertIs(trials["required"], False)
        self.assertIn("description", trials)
        refresh = inputs["commit_refresh"]
        self.assertEqual(refresh["type"], "boolean")
        self.assertIs(refresh["default"], True)
        self.assertIs(refresh["required"], False)
        self.assertIn("description", refresh)
        schedule = triggers["schedule"]
        self.assertIsInstance(schedule, list)
        self.assertIn({"cron": "0 6 * * 1"}, schedule)
        push = triggers["push"]
        self.assertEqual(set(push), {"paths"})
        self.assertEqual(
            set(push["paths"]),
            {
                "src/**",
                "bench/**",
                "build.zig",
                "scripts/bench_compare/**",
                ".github/workflows/bench-compare.yml",
            },
        )
    def test_every_action_is_pinned_to_exact_commit_sha(self):
        _, data = load_workflow()
        uses = list(_walk_uses(data))
        self.assertTrue(uses)
        found = {}
        for reference in uses:
            match = re.fullmatch(r"([^@\s]+)@([0-9a-f]{40})", reference)
            self.assertIsNotNone(match, f"unpinned action reference: {reference}")
            action, sha = match.groups()
            found.setdefault(action, set()).add(sha)
        for action, expected in EXPECTED_ACTIONS.items():
            self.assertEqual(found.get(action), {expected}, action)
        self.assertEqual(set(found), set(EXPECTED_ACTIONS))
    def test_compare_and_refresh_job_permissions_are_split(self):
        _, data = load_workflow()
        jobs = data["jobs"]
        self.assertEqual(set(jobs), {"compare", "refresh"})
        compare = jobs["compare"]
        refresh = jobs["refresh"]
        self.assertEqual(compare["runs-on"], "ubuntu-24.04")
        self.assertEqual(compare["timeout-minutes"], 30)
        self.assertEqual(compare["permissions"], {"contents": "read"})
        for level in compare["permissions"].values():
            self.assertNotIn("write", str(level).lower())
        self.assertEqual(refresh["needs"], "compare")
        self.assertEqual(refresh["runs-on"], "ubuntu-24.04")
        self.assertEqual(refresh["timeout-minutes"], 15)
        self.assertEqual(refresh["permissions"], {"contents": "write", "pull-requests": "write"})
        self.assertEqual(
            _squash(compare["if"]),
            "github.event_name == 'workflow_dispatch' || github.event_name == 'schedule' || "
            "(github.event_name == 'push' && github.ref_type == 'branch' && "
            "github.ref_name == github.event.repository.default_branch)",
        )
        self.assertEqual(
            _squash(refresh["if"]),
            "github.ref_type == 'branch' && "
            "github.ref_name == github.event.repository.default_branch && "
            "(github.event_name == 'schedule' || github.event_name == 'push' || "
            "(github.event_name == 'workflow_dispatch' && inputs.commit_refresh != false))",
        )
    def test_compare_setup_zig_checkout_and_strace(self):
        _, data = load_workflow()
        steps = data["jobs"]["compare"]["steps"]
        self.assertIsInstance(steps, list)
        checkout = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith("actions/checkout@"),
            "checkout",
        )
        self.assertIs(checkout["with"]["persist-credentials"], False)
        self.assertEqual(checkout["with"]["fetch-depth"], 1)
        zig_step = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith("mlugg/setup-zig@"),
            "setup zig",
        )
        self.assertEqual(zig_step["with"]["version"], "0.17.1")
        self.assertIs(zig_step["with"]["use-cache"], False)
        self.assertIs(zig_step["with"]["use-tool-cache"], False)
        strace_step = _find_step(
            steps,
            lambda step: "strace -f -qq -c -- true" in str(step.get("run", "")),
            "strace probe",
        )
        run = strace_step["run"]
        self.assertIn("command -v strace", run)
        self.assertIn("apt-get update", run)
        self.assertIn("apt-get install -y strace", run)
        self.assertIn("strace -V", run)
        self.assertIn("if strace -f -qq -c -- true; then", run)
        self.assertIn("strace ptrace probe: available", run)
        self.assertIn("strace ptrace probe: restricted", run)
    def test_compare_validates_trials_via_env_and_uses_external_cache(self):
        _, data = load_workflow()
        steps = data["jobs"]["compare"]["steps"]
        trials_step = _find_step(
            steps,
            lambda step: "TRIALS_INPUT" in (step.get("env") or {}),
            "trials validation",
        )
        self.assertEqual(trials_step["env"]["TRIALS_INPUT"], "${{ inputs.trials || '3' }}")
        run = trials_step["run"]
        self.assertIn("1..15", run)
        self.assertIn('[[ "$TRIALS_INPUT" =~ ^([1-9]|1[0-5])$ ]]', run)
        self.assertIn('echo "TRIALS=${TRIALS_INPUT}" >> "$GITHUB_ENV"', run)
        setup_step = _find_step(
            steps,
            lambda step: "setup_competitors.py" in str(step.get("run", "")),
            "setup competitors",
        )
        self.assertEqual(
            setup_step["env"]["BENCH_CACHE_DIR"],
            "${{ runner.temp }}/tempus-bench-cache",
        )
        self.assertIn(
            'python3 scripts/bench_compare/setup_competitors.py --cache-dir "$BENCH_CACHE_DIR"',
            _squash(setup_step["run"]),
        )
        runner_step = _find_step(
            steps,
            lambda step: "scripts/bench_compare/runner.py" in str(step.get("run", "")),
            "comparison runner",
        )
        self.assertEqual(runner_step["env"]["BENCH_CACHE_DIR"], "${{ runner.temp }}/tempus-bench-cache")
        self.assertEqual(runner_step["env"]["BENCH_OUTPUT"], "${{ runner.temp }}/bench-compare.json")
        self.assertIn(
            'python3 scripts/bench_compare/runner.py --cache-dir "$BENCH_CACHE_DIR" '
            '--output "$BENCH_OUTPUT" --trials "$TRIALS"',
            _squash(runner_step["run"]),
        )
    def test_compare_previews_report_and_uploads_artifact(self):
        _, data = load_workflow()
        steps = data["jobs"]["compare"]["steps"]
        preview = _find_step(
            steps,
            lambda step: "report.py" in str(step.get("run", ""))
            and "--check" in str(step.get("run", "")),
            "report preview",
        )
        self.assertEqual(preview["env"]["BENCH_OUTPUT"], "${{ runner.temp }}/bench-compare.json")
        self.assertEqual(preview["env"]["PREVIEW_DIR"], "${{ runner.temp }}/preview")
        squashed = _squash(preview["run"])
        self.assertIn('cp bench/README.md "$PREVIEW_DIR/README.md"', squashed)
        self.assertEqual(squashed.count("scripts/bench_compare/report.py"), 2)
        self.assertEqual(squashed.count('--input "$BENCH_OUTPUT"'), 2)
        self.assertEqual(squashed.count('--readme "$PREVIEW_DIR/README.md"'), 2)
        self.assertEqual(squashed.count('--charts-dir "$PREVIEW_DIR/charts"'), 2)
        self.assertIn("--check", squashed)
        self.assertIn('"$GITHUB_STEP_SUMMARY"', preview["run"])
        upload = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith(
                "actions/upload-artifact@"
            ),
            "compare artifact upload",
        )
        with_values = upload["with"]
        self.assertEqual(with_values["name"], "bench-compare-${{ github.sha }}")
        self.assertEqual(with_values["path"], "${{ runner.temp }}/bench-compare.json")
        self.assertEqual(with_values["if-no-files-found"], "error")
        self.assertEqual(with_values["retention-days"], 14)
    def test_refresh_checks_out_exact_commit_and_downloads_artifact(self):
        _, data = load_workflow()
        steps = data["jobs"]["refresh"]["steps"]
        checkout = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith("actions/checkout@"),
            "refresh checkout",
        )
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")
        self.assertEqual(checkout["with"]["fetch-depth"], 1)
        self.assertIs(checkout["with"]["persist-credentials"], True)
        download = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith(
                "actions/download-artifact@"
            ),
            "refresh artifact download",
        )
        self.assertEqual(download["with"]["name"], "bench-compare-${{ github.sha }}")
        self.assertEqual(download["with"]["path"], "${{ runner.temp }}/bench-compare")
    def test_refresh_renders_and_uploads_refreshed_files(self):
        _, data = load_workflow()
        steps = data["jobs"]["refresh"]["steps"]
        render = _find_step(
            steps,
            lambda step: "report.py" in str(step.get("run", "")),
            "refresh render",
        )
        self.assertEqual(render["env"]["ARTIFACT_DIR"], "${{ runner.temp }}/bench-compare")
        squashed = _squash(render["run"])
        self.assertEqual(squashed.count("scripts/bench_compare/report.py"), 2)
        self.assertEqual(squashed.count('--input "$ARTIFACT_DIR/bench-compare.json"'), 2)
        self.assertEqual(squashed.count("--readme bench/README.md"), 2)
        self.assertEqual(squashed.count("--charts-dir bench/charts"), 2)
        self.assertIn("--check", squashed)
        upload = _find_step(
            steps,
            lambda step: str(step.get("uses", "")).startswith(
                "actions/upload-artifact@"
            ),
            "refresh artifact upload",
        )
        with_values = upload["with"]
        self.assertEqual(with_values["name"], "bench-refresh-${{ github.sha }}")
        self.assertEqual(with_values["retention-days"], 14)
        self.assertEqual(with_values["if-no-files-found"], "error")
        self.assertEqual(with_values["path"].strip(), "bench/README.md\nbench/charts/*.svg")
    def test_refresh_stages_only_allowlist_and_commits_skip_ci(self):
        _, data = load_workflow()
        steps = data["jobs"]["refresh"]["steps"]
        publish = _find_step(
            steps,
            lambda step: "DEFAULT_BRANCH" in (step.get("env") or {}),
            "refresh publish",
        )
        env = publish["env"]
        self.assertEqual(env["DEFAULT_BRANCH"], "${{ github.event.repository.default_branch }}")
        self.assertEqual(env["REFRESH_BRANCH"], "bench/refresh-charts")
        self.assertEqual(env["GH_TOKEN"], "${{ github.token }}")
        run = publish["run"]
        squashed = _squash(run)
        self.assertIn("git status --porcelain -- bench/README.md bench/charts/", squashed)
        self.assertIn("No benchmark report changes to commit.", run)
        self.assertIn("git add -- " + " ".join(ALLOWLIST), squashed)
        self.assertEqual(
            set(re.findall(r"bench/(?:README\.md|charts/[\w.-]+\.svg)", run)),
            set(ALLOWLIST),
        )
        self.assertIn("git diff --cached --name-only", run)
        self.assertIn('case "$path" in', run)
        self.assertIn("Refusing to commit unexpected staged path", run)
        self.assertIn("git diff --cached --check", run)
        self.assertIn('if [ "$lines" -gt 600 ]; then', run)
        self.assertIn('git config user.name "github-actions[bot]"', run)
        self.assertIn('git config user.email "41898282+github-actions[bot]@users.noreply.github.com"', run)
        self.assertIn('git commit -m "chore(bench): refresh ReleaseFast comparison charts [skip ci]"', run)
        self.assertIn("exit 0", run)
    def test_refresh_publish_strategy_handles_protected_branch(self):
        _, data = load_workflow()
        steps = data["jobs"]["refresh"]["steps"]
        publish = _find_step(
            steps,
            lambda step: "DEFAULT_BRANCH" in (step.get("env") or {}),
            "refresh publish",
        )
        run = publish["run"]
        squashed = _squash(run)
        self.assertIn('if git push origin "HEAD:refs/heads/${DEFAULT_BRANCH}"; then', run)
        self.assertIn('git push --force origin "HEAD:refs/heads/${REFRESH_BRANCH}"', squashed)
        self.assertIn("gh pr list", squashed)
        self.assertIn("2>/dev/null || true)", squashed)
        self.assertIn('--head "${REFRESH_BRANCH}"', squashed)
        self.assertIn('--base "${DEFAULT_BRANCH}"', squashed)
        self.assertIn("--state open", squashed)
        self.assertIn("if gh pr create", squashed)
        self.assertIn(
            "${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/compare/"
            "${DEFAULT_BRANCH}...${REFRESH_BRANCH}",
            run,
        )
        self.assertIn("Branch: ${REFRESH_BRANCH}", run)
        self.assertIn('"$GITHUB_STEP_SUMMARY"', run)
        direct = run.index('git push origin "HEAD:refs/heads/${DEFAULT_BRANCH}"')
        force = run.index(
            'git push --force origin "HEAD:refs/heads/${REFRESH_BRANCH}"'
        )
        create = run.index("gh pr create")
        self.assertLess(direct, force)
        self.assertLess(force, create)
    def test_all_run_blocks_start_with_strict_shell_mode(self):
        _, data = load_workflow()
        runs = [
            step["run"]
            for job in data["jobs"].values()
            for step in job["steps"]
            if "run" in step
        ]
        self.assertEqual(len(runs), 7)
        for index, run in enumerate(runs):
            self.assertEqual(run.splitlines()[0], "set -euo pipefail", f"run {index}")
    def test_no_hardcoded_branch_names_or_absolute_home_paths(self):
        text, _ = load_workflow()
        lower = text.lower()
        self.assertNotIn("main", lower)
        self.assertNotIn("master", lower)
        for forbidden in ("/home/", "/users/", "c:\\"):
            self.assertNotIn(forbidden, lower)
    def test_no_shell_expression_injection_in_run_blocks(self):
        _, data = load_workflow()
        run_count = 0
        for job_name, job in data["jobs"].items():
            for index, step in enumerate(job["steps"]):
                if "run" not in step:
                    continue
                run_count += 1
                run = step["run"]
                label = f"{job_name} step {index}"
                self.assertNotIn("${{", run, f"expression interpolation in {label}")
                self.assertNotIn("${{ inputs.", run, f"inputs interpolation in {label}")
                self.assertNotIn(
                    "${{ github.event.", run, f"event interpolation in {label}"
                )
        self.assertGreaterEqual(run_count, 7)
    def test_bench_workflow_remains_separate_and_intact(self):
        self.assertTrue(BENCH_WORKFLOW_PATH.is_file())
        self.assertNotEqual(WORKFLOW_PATH.resolve(), BENCH_WORKFLOW_PATH.resolve())
        bench_text = BENCH_WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertIn("name: bench\n", bench_text)
        self.assertIn("permissions: {}", bench_text)
        self.assertIn("issue_comment:", bench_text)
        self.assertIn("scripts/bench_authorize.py", bench_text)
        self.assertIn("scripts/bench_report.py", bench_text)
        self.assertNotIn("bench-compare", bench_text)


if __name__ == "__main__":
    unittest.main()
