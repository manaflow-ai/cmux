#!/usr/bin/env python3
"""Regression coverage for iOS workflow triggers and revision resolution."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOW = ROOT / ".github" / "workflows" / "test-ios.yml"


def job_block(name: str) -> str:
    text = WORKFLOW.read_text(encoding="utf-8")
    marker = f"  {name}:\n"
    found = re.search(rf"(?m)^  {re.escape(name)}:\n", text)
    if found is None:
        raise ValueError(f"no job {name!r} in {WORKFLOW}")
    start = found.start()
    match = re.search(r"(?m)^  [A-Za-z0-9_-]+:\n", text[start + len(marker) :])
    if match is None:
        return text[start:]
    return text[start : start + len(marker) + match.start()]


class IOSWorkflowDispatchRefTests(unittest.TestCase):
    def test_workflow_reports_the_ios_aggregate_for_pull_requests_and_merge_groups(self) -> None:
        workflow = _safe_load_yaml(WORKFLOW.read_text())
        triggers = workflow.get("on", workflow.get(True))

        self.assertIn("pull_request", triggers)
        self.assertNotIn("merge_group", triggers)
        self.assertIn("paths", triggers["pull_request"])

        ios_tests = workflow["jobs"]["ios-tests"]
        self.assertEqual(ios_tests["name"], "ios-tests")
        self.assertNotIn("merge_group", ios_tests.get("if", ""))

    def test_requested_family_matrix_is_selected_on_linux(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        detect = jobs["detect-ios-changes"]
        cells = workflow_jobs.runs_on_cells(detect)
        self.assertTrue(cells, "detect-ios-changes: runs-on reads a matrix value nothing resolves, or is missing")
        for runs_on in cells:
            # A Linux label by literal (#56554 dropped vars.CI_FORK_LINUX_RUNNER): the pool, or hosted for forks.
            self.assertIn("cmux-linux", runs_on)
            self.assertNotIn("macos", runs_on)
        selector = next(step for step in detect["steps"] if step.get("id") == "families")
        self.assertEqual(selector["env"]["DEVICE_FAMILY"], "${{ inputs.device_family }}")
        self.assertEqual(
            detect["outputs"]["device_families"], "${{ steps.families.outputs.json }}"
        )
        for requested, expected in (
            (None, ["iphone", "ipad"]),
            ("", ["iphone", "ipad"]),
            ("both", ["iphone", "ipad"]),
            ("iphone", ["iphone"]),
            ("ipad", ["ipad"]),
            ("invalid", None),
            ('["iphone"]', None),
        ):
            with self.subTest(requested=requested), tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / "output"
                env = {key: value for key, value in os.environ.items() if key != "DEVICE_FAMILY"}
                env["GITHUB_OUTPUT"] = str(output)
                if requested is not None:
                    env["DEVICE_FAMILY"] = requested
                result = subprocess.run(
                    ["bash", "-e", "-c", selector["run"]],
                    env=env, capture_output=True, text=True,
                )
                if expected is None:
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(output.exists())
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    key, value = output.read_text().strip().split("=", 1)
                    self.assertEqual(key, "json")
                    self.assertEqual(json.loads(value), expected)

    def test_run_name_identifies_the_requested_workload(self) -> None:
        run_name = _safe_load_yaml(WORKFLOW.read_text())["run-name"]
        for field in ("ref", "test_filter", "swift_package", "device_family", "ios_version"):
            self.assertIn(f"inputs.{field}", run_name)
        self.assertIn("github.ref_name", run_name)

    def test_manual_ref_is_resolved_once_to_a_full_commit_sha(self) -> None:
        detect = job_block("detect-ios-changes")
        workflow = WORKFLOW.read_text(encoding="utf-8")

        self.assertIn(
            "description: Branch, tag, full SHA, or short SHA to test",
            workflow,
        )
        self.assertIn("target_sha: ${{ steps.target.outputs.sha }}", detect)
        self.assertIn("ref: ${{ github.ref }}", detect)
        # A pull request checks out its merge commit and the base tip it
        # was merged onto (depth 2), not every branch's history.
        self.assertIn("fetch-depth: ${{ github.event_name == 'pull_request' && '2' || '1' }}", detect)
        self.assertIn("filter: blob:none", detect)
        # A blobless clone must never need the promisor remote mid-step:
        # rename scoring would lazily fetch blobs and exit 128 if that fails.
        self.assertIn("git diff --name-only --no-renames", detect)
        self.assertIn("id: target", detect)
        self.assertIn("GITHUB_TOKEN: ${{ github.token }}", detect)
        self.assertIn("REQUESTED_REF: ${{ inputs.ref }}", detect)
        self.assertIn("DEFAULT_SHA: ${{ github.sha }}", detect)
        self.assertIn(
            'f"https://api.github.com/repos/{repository}/commits/{encoded_ref}"',
            detect,
        )
        self.assertIn('urllib.parse.quote(requested_ref, safe="")', detect)
        self.assertIn('echo "sha=$target_sha" >> "$GITHUB_OUTPUT"', detect)
        self.assertIn(r'^[0-9a-f]{40}$', detect)

    def test_paid_and_downstream_jobs_checkout_only_the_resolved_sha(self) -> None:
        workflow = WORKFLOW.read_text(encoding="utf-8")
        resolved_sha = "${{ needs.detect-ios-changes.outputs.target_sha }}"
        resolved_ref = f"ref: {resolved_sha}"

        self.assertNotIn("ref: ${{ inputs.ref || github.ref", workflow)
        for job in ("package-conventions-lint", "mobile-core-linux", "ios-simulator-build"):
            with self.subTest(job=job):
                self.assertIn(resolved_ref, job_block(job))

        # The routing jobs check out the workflow revision itself (full-carry:
        # the base's scripts/ci, for head_tier.py); every other checkout,
        # including the retry after a failed seeded checkout, is pinned to the
        # one resolved commit SHA.
        routing = {"runner", "detect-ios-changes", "full-carry"}
        jobs = _safe_load_yaml(workflow)["jobs"]
        pinned = 0
        for name, job in jobs.items():
            for index, step in enumerate(job.get("steps", [])):
                if not str(step.get("uses", "")).startswith("actions/checkout@"):
                    continue
                ref = (step.get("with") or {}).get("ref")
                with self.subTest(job=name, step=index):
                    if name in routing:
                        self.assertNotEqual(ref, resolved_sha)
                    else:
                        self.assertEqual(ref, resolved_sha)
                        pinned += 1
        self.assertGreaterEqual(pinned, 4)


def job_admitted(jobs, name, results, outputs, inputs, *, cancelled=False):
    """Execute the boolean job gates, including needs and implicit success().

    This intentionally supports only the boolean/context subset used by this
    workflow. Unknown syntax raises instead of silently approving a job.
    """
    def dependencies(job):
        needs = jobs[job].get("needs", [])
        return [needs] if isinstance(needs, str) else needs

    def ancestors(job):
        found = set(dependencies(job))
        for dependency in dependencies(job):
            found.update(ancestors(dependency))
        return found

    direct = dependencies(name)
    terminal = {"success", "failure", "cancelled", "skipped"}
    if any(results.get(dependency) not in terminal for dependency in direct):
        return False
    success = all(results.get(ancestor) == "success" for ancestor in ancestors(name))
    expression = jobs[name].get("if", "${{ success() }}").strip()
    expression = expression.removeprefix("${{").removesuffix("}}").strip()
    # The draft-tier term (scripts/ci/head_tier.py) is true off pull_request events.
    # So is the land-tier term (draft or ready-to-land) that wraps it on newer heads.
    expression = re.sub(r"\(github\.event_name != 'pull_request' \|\| .*?CI_LAND_TIER \|\| '1'\) == '0'\)\)\)", "True", expression, flags=re.S)
    expression = re.sub(r"\(github\.event_name != 'pull_request' \|\| .*?CI_DRAFT_CHEAP_TIER \|\| '1'\) == '0'\)", "True", expression)
    # The label-churn skip (scripts/ci/label_churn_gate.py style) is false off pull_request events, so its negation holds.
    expression = re.sub(r"\s*&&\s*!\(github\.event_name == 'pull_request' && github\.event\.pull_request\.base\.ref == .*?github\.event\.label\.name\)\)\s*$", "", expression, flags=re.S)
    has_status_function = re.search(r"\b(?:success|failure|cancelled|always)\s*\(", expression)
    if not has_status_function and (cancelled or not success):
        return False

    def context(match):
        path = match.group(0)
        if path.startswith("needs."):
            _, dependency, *field = path.split(".")
            if dependency not in direct:
                return repr("")
            if field == ["result"]:
                return repr(results.get(dependency, ""))
            return repr(outputs.get(dependency, {}).get(field[1], ""))
        if path.startswith("inputs."):
            return repr(inputs.get(path.removeprefix("inputs."), ""))
        if path == "github.event_name":
            return repr(inputs.get("event_name", "workflow_dispatch"))
        raise AssertionError(f"Unmodeled context: {path}")

    expression = re.sub(
        r"needs\.[\w-]+\.(?:result|outputs\.[\w-]+)|inputs\.[\w-]+|github\.event_name",
        context, expression,
    )
    expression = expression.replace("success()", repr(success))
    expression = expression.replace("cancelled()", repr(cancelled))
    expression = expression.replace("always()", "True")
    expression = expression.replace("failure()", repr(any(
        results.get(ancestor) == "failure" for ancestor in ancestors(name))))
    expression = re.sub(r"!(?!=)", " not ", expression)
    return bool(eval("(" + expression.replace("&&", " and ").replace("||", " or ") + ")",
                     {"__builtins__": {}}))


class IOSNativeLintAdmissionTests(unittest.TestCase):
    def setUp(self):
        self.jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]

    def admitted(self, job, *, lint="success", should_lint="true", should_run="true",
                 should_build="true", detect="success", producer="success", package="", test_filter="",
                 cancelled=False, event_name="workflow_dispatch", runner="success"):
        return job_admitted(
            self.jobs, job,
            {"runner": runner, "detect-ios-changes": detect, "package-conventions-lint": lint,
             "ios-simulator-build": producer},
            {"detect-ios-changes": {"should_lint": should_lint, "should_run": should_run,
                                    "should_build": should_build}},
            {"swift_package": package, "test_filter": test_filter, "event_name": event_name},
            cancelled=cancelled,
        )

    def test_a_pull_request_does_not_build_even_with_full_ci(self):
        self.assertFalse(self.admitted("ios-simulator-build", event_name="pull_request"))

    def test_native_work_waits_for_lint_and_rejects_unsuccessful_lint(self):
        # The Linux package job holds no Mac, so it does not wait on lint; ios-tests gates on both.
        for job in ("ios-simulator-build",):
            for lint in ("pending", "in_progress", "failure", "cancelled", "skipped"):
                with self.subTest(job=job, lint=lint):
                    self.assertFalse(self.admitted(job, lint=lint))

    def test_success_and_legitimately_unselected_lint_admit_native_work(self):
        for job in ("mobile-core-linux", "ios-simulator-build"):
            with self.subTest(job=job):
                self.assertTrue(self.admitted(job))
                self.assertTrue(self.admitted(job, lint="skipped", should_lint="false"))

    def test_no_native_work_for_unselected_failed_or_cancelled_detection(self):
        for job in ("mobile-core-linux", "ios-simulator-build"):
            with self.subTest(job=job):
                self.assertFalse(self.admitted(job, should_run="false"))
                self.assertFalse(self.admitted(job, cancelled=True))
                for detect in ("failure", "cancelled", "skipped"):
                    self.assertFalse(self.admitted(job, detect=detect))

    def test_focused_package_and_simulator_routing_is_preserved(self):
        for lint, should_lint in (("success", "true"), ("skipped", "false")):
            for package, test_filter, expected in (
                ("", "", (True, True)),
                ("", "cmuxFeatureTests", (False, True)),
                ("", "cmuxUITests/Focused", (False, True)),
                ("CmuxMobileShell", "Focused", (True, False)),
                ("CmuxMobileShell", "", (True, False)),
            ):
                with self.subTest(lint=lint, package=package, test_filter=test_filter):
                    actual = tuple(self.admitted(job, lint=lint, should_lint=should_lint,
                                                 package=package, test_filter=test_filter)
                                   for job in ("mobile-core-linux", "ios-simulator-build"))
                    self.assertEqual(actual, expected)

    def test_a_package_change_outside_the_app_skips_only_the_simulator_build(self):
        # scripts/ci/ios_simulator_inputs.py: should_build=false omits the Xcode
        # app build; the package lane still runs.
        self.assertTrue(self.admitted("mobile-core-linux", should_build="false"))
        self.assertFalse(self.admitted("ios-simulator-build", should_build="false"))

    def test_no_native_work_without_a_picked_pool(self):
        # runs-on reads the runner job's JSON; without it there is no pool.
        for job in ("ios-simulator-build",):
            for runner in ("pending", "failure", "cancelled", "skipped"):
                with self.subTest(job=job, runner=runner):
                    self.assertFalse(self.admitted(job, runner=runner))


def git(cwd: Path, *args: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True, env=env).stdout.strip()


class IOSChangeDetectionTests(unittest.TestCase):
    """Runs the detect step's script in a depth-2 clone of a pull request's
    merge commit, the way actions/checkout leaves it."""

    def detect(self, pr_files: dict[str, str], base_files: dict[str, str] | None = None,
               head_sha: str | None = None, full_ci: bool = False) -> dict[str, str]:
        temp = Path(tempfile.mkdtemp(prefix="ios-detect."))
        self.addCleanup(subprocess.run, ["rm", "-rf", str(temp)])
        origin = temp / "origin"
        origin.mkdir()
        git(origin, "init", "-q", "-b", "main")
        (origin / "README").write_text("root\n")
        # Keep a small classic Xcode graph in the fixture. The detector must
        # discover the linked macOS package from XCLocalSwiftPackageReference,
        # while an unrelated package remains outside the app closure.
        project = origin / "ios/cmux-ios.xcodeproj/project.pbxproj"
        project.parent.mkdir(parents=True)
        project.write_text("A = { isa = XCLocalSwiftPackageReference; "
                           "relativePath = ../Packages/macOS/CmuxPhonePush; };\n")
        manifest = origin / "Packages/macOS/CmuxPhonePush/Package.swift"
        manifest.parent.mkdir(parents=True)
        manifest.write_text('let package = Package(name: "CmuxPhonePush")\n')
        git(origin, "add", "-A")
        git(origin, "commit", "-q", "-m", "root")
        for number in range(3):  # history the shallow clone must not need
            (origin / f"old{number}.txt").write_text("old\n")
            git(origin, "add", "-A")
            git(origin, "commit", "-q", "-m", f"old {number}")
        git(origin, "checkout", "-q", "-b", "pr")
        for path, text in pr_files.items():
            (origin / path).parent.mkdir(parents=True, exist_ok=True)
            (origin / path).write_text(text)
        git(origin, "add", "-A")
        git(origin, "commit", "-q", "-m", "pr")
        head = git(origin, "rev-parse", "HEAD")
        git(origin, "checkout", "-q", "main")
        for path, text in (base_files or {"base-moved.txt": "x\n"}).items():
            (origin / path).parent.mkdir(parents=True, exist_ok=True)
            (origin / path).write_text(text)
        git(origin, "add", "-A")
        git(origin, "commit", "-q", "-m", "base moves on")
        base = git(origin, "rev-parse", "HEAD")
        git(origin, "merge", "-q", "--no-ff", "-m", "merge", head)
        merge = git(origin, "rev-parse", "HEAD")

        work = temp / "work"
        work.mkdir()
        git(work, "init", "-q")
        git(work, "remote", "add", "origin", origin.as_uri())
        git(work, "fetch", "-q", "--no-tags", "--depth=2", "--filter=blob:none", "origin", merge)
        git(work, "checkout", "-q", "--detach", "FETCH_HEAD")
        self.assertEqual(git(work, "rev-parse", "--is-shallow-repository"), "true")

        step = next(step for step in _safe_load_yaml(WORKFLOW.read_text())["jobs"]["detect-ios-changes"]["steps"]
                    if step.get("id") == "detect")
        script = (step["run"].replace("${{ github.event_name }}", "pull_request")
                  .replace("${{ (contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0')) }}", str(full_ci).lower())
                  .replace("python3 scripts/ci/ios_simulator_inputs.py",
                           f"python3 {ROOT / 'scripts/ci/ios_simulator_inputs.py'}"))
        self.assertNotIn("${{", script)
        output = temp / "out"
        output.write_text("")
        done = subprocess.run(["bash", "-c", script], cwd=work, capture_output=True, text=True,
                              env={**os.environ, "BASE_SHA": base, "HEAD_SHA": head_sha or head, "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": str(temp),
                                   "EVENT_NAME": "pull_request", "GIT_CONFIG_GLOBAL": os.devnull})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_an_ios_change_runs_tests_and_lint(self) -> None:
        self.assertEqual(self.detect({"ios/App.swift": "x\n"}),
                         {"should_run": "true", "should_build": "true", "should_lint": "true"})

    def test_a_package_change_runs_only_the_lint(self) -> None:
        self.assertEqual(self.detect({"Packages/macOS/Foo.swift": "x\n"}),
                         {"should_run": "false", "should_build": "false", "should_lint": "true"})

    def test_unlinked_shared_package_in_mixed_diff_keeps_only_linux_coverage(self) -> None:
        self.assertEqual(
            self.detect({
                "Packages/Shared/CmuxAgentBrands/Sources/Brands.swift": "x\n",
                "docs/ios-ci.md": "x\n",
                "README.md": "x\n",
                "web/app.ts": "x\n",
            }),
            {"should_run": "true", "should_build": "false", "should_lint": "true"},
        )

    def test_full_ci_preserves_package_scope(self) -> None:
        self.assertEqual(self.detect({"Packages/Shared/Unlinked/X.swift": "x"}, full_ci=True),
                         {"should_run": "true", "should_build": "true", "should_lint": "true"})
        self.assertEqual(self.detect({"Packages/macOS/Unlinked/X.swift": "x"}, full_ci=True),
                         {"should_run": "false", "should_build": "false", "should_lint": "true"})

    def test_a_classic_xcode_linked_macos_package_runs_the_simulator_build(self) -> None:
        self.assertEqual(
            self.detect({"Packages/macOS/CmuxPhonePush/Sources/Push.swift": "x\n"}),
            {"should_run": "true", "should_build": "true", "should_lint": "true"},
        )

    def test_a_package_resource_change_runs_neither_lint_nor_tests(self) -> None:
        # The conventions lint scans only .swift files.
        self.assertEqual(self.detect({"Packages/macOS/Foo/Resources/a.json": "x\n"}),
                         {"should_run": "false", "should_build": "false", "should_lint": "false"})

    def test_the_pool_pick_waits_for_routing_and_skips_without_ios_files(self) -> None:
        runner = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["runner"]
        self.assertEqual(runner["needs"], "detect-ios-changes")
        self.assertIn("needs.detect-ios-changes.outputs.should_run == 'true'", runner["if"])

    def test_a_base_only_ios_change_is_not_the_pull_requests(self) -> None:
        self.assertEqual(self.detect({"docs/note.md": "x\n"}, base_files={"ios/Base.swift": "x\n"}),
                         {"should_run": "false", "should_build": "false", "should_lint": "false"})

    def test_a_checkout_that_is_not_the_pull_requests_merge_runs_everything(self) -> None:
        self.assertEqual(self.detect({"docs/note.md": "x\n"}, head_sha="0" * 40),
                         {"should_run": "true", "should_build": "true", "should_lint": "true"})



class IOSPushDetectionTests(unittest.TestCase):
    """A push to feat-cmux-next builds the retired classic app on a Mac only when its tree differs, in an app
    input, from the tree of the branch's last successful push run (scripts/ci/ios_simulator_inputs.py last-green).
    The step runs in a depth-1 blobless clone of the pushed head, as actions/checkout leaves it."""

    def detect(self, since_green: dict[str, str], last_green: str | None = "green") -> dict[str, str]:
        temp = Path(tempfile.mkdtemp(prefix="ios-push-detect."))
        self.addCleanup(subprocess.run, ["rm", "-rf", str(temp)])
        origin = temp / "origin"
        origin.mkdir()
        git(origin, "init", "-q", "-b", "feat-cmux-next")
        project = origin / "ios/cmux-ios.xcodeproj/project.pbxproj"
        project.parent.mkdir(parents=True)
        project.write_text("A = { isa = XCLocalSwiftPackageReference; "
                           "relativePath = ../Packages/macOS/CmuxPhonePush; };\n")
        manifest = origin / "Packages/macOS/CmuxPhonePush/Package.swift"
        manifest.parent.mkdir(parents=True)
        manifest.write_text('let package = Package(name: "CmuxPhonePush")\n')
        git(origin, "add", "-A")
        git(origin, "commit", "-q", "-m", "green")
        green = git(origin, "rev-parse", "HEAD")
        # Several pushes since the green run, as when the push group cancelled the pending ones between.
        for number, (path, text) in enumerate({**since_green, "docs/later.md": "x\n"}.items()):
            (origin / path).parent.mkdir(parents=True, exist_ok=True)
            (origin / path).write_text(text)
            git(origin, "add", "-A")
            git(origin, "commit", "-q", "-m", f"push {number}")
        head = git(origin, "rev-parse", "HEAD")

        work = temp / "work"
        work.mkdir()
        git(work, "init", "-q")
        git(work, "remote", "add", "origin", origin.as_uri())
        git(work, "fetch", "-q", "--no-tags", "--depth=1", "--filter=blob:none", "origin", head)
        git(work, "checkout", "-q", "--detach", "FETCH_HEAD")

        step = next(step for step in _safe_load_yaml(WORKFLOW.read_text())["jobs"]["detect-ios-changes"]["steps"]
                    if step.get("id") == "detect")
        lookup = "timeout 60 python3 scripts/ci/ios_simulator_inputs.py last-green"
        self.assertIn(lookup, step["run"])
        answer = {"green": green, None: ""}.get(last_green, last_green)
        script = (step["run"].replace(lookup, f"printf '%s\\n' '{answer}'; [ -n '{answer}' ] || false; :")
                  .replace("${{ (contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0')) }}", "false")
                  .replace("python3 scripts/ci/ios_simulator_inputs.py",
                           f"python3 {ROOT / 'scripts/ci/ios_simulator_inputs.py'}"))
        self.assertNotIn("${{", script)
        output = temp / "out"
        output.write_text("")
        done = subprocess.run(["bash", "-c", script], cwd=work, capture_output=True, text=True,
                              env={**os.environ, "EVENT_NAME": "push", "GITHUB_OUTPUT": str(output),
                                   "RUNNER_TEMP": str(temp), "WORKFLOW_REF": "o/r/.github/workflows/test-ios.yml@refs/heads/x",
                                   "BRANCH": "feat-cmux-next", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "1",
                                   "GIT_CONFIG_GLOBAL": os.devnull})
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def test_a_push_without_app_inputs_skips_only_the_mac_build(self) -> None:
        self.assertEqual(self.detect({"web/app.ts": "x\n", "Packages/macOS/Unlinked/X.swift": "x\n"}),
                         {"should_run": "true", "should_build": "false", "should_lint": "true"})

    def test_an_app_input_anywhere_since_the_green_run_builds(self) -> None:
        # The ios/ change is in an earlier push than the head's own commit (docs/later.md).
        self.assertEqual(self.detect({"ios/App.swift": "x\n"}),
                         {"should_run": "true", "should_build": "true", "should_lint": "true"})
        self.assertEqual(self.detect({"Packages/macOS/CmuxPhonePush/Sources/Push.swift": "x\n"}),
                         {"should_run": "true", "should_build": "true", "should_lint": "true"})

    def test_no_green_run_or_an_unfetchable_one_runs_everything(self) -> None:
        everything = {"should_run": "true", "should_build": "true", "should_lint": "true"}
        self.assertEqual(self.detect({"web/app.ts": "x\n"}, last_green=None), everything)
        self.assertEqual(self.detect({"web/app.ts": "x\n"}, last_green="f" * 40), everything)

    def test_last_green_skips_cancelled_red_pull_request_and_own_runs(self) -> None:
        spec = _git_fixture_importlib.spec_from_file_location("ios_simulator_inputs", ROOT / "scripts/ci/ios_simulator_inputs.py")
        module = _git_fixture_importlib.module_from_spec(spec)
        spec.loader.exec_module(module)
        runs = [
            {"id": 9, "run_number": 9, "event": "push", "conclusion": None, "head_sha": "9" * 40},
            {"id": 8, "run_number": 8, "event": "push", "conclusion": "cancelled", "head_sha": "8" * 40},
            {"id": 7, "run_number": 7, "event": "push", "conclusion": "failure", "head_sha": "7" * 40},
            {"id": 6, "run_number": 6, "event": "pull_request", "conclusion": "success", "head_sha": "6" * 40},
            {"id": 5, "run_number": 5, "event": "push", "conclusion": "success", "head_sha": "5" * 40},
            {"id": 4, "run_number": 4, "event": "push", "conclusion": "success", "head_sha": "4" * 40},
        ]
        self.assertEqual(module.last_green_sha(runs, before_run=9), "5" * 40)
        self.assertEqual(module.last_green_sha(runs, before_run=5), "4" * 40)
        self.assertEqual(module.last_green_sha(runs[:4], before_run=0), "")
        self.assertEqual(module.last_green_sha([{"id": 1, "event": "push", "conclusion": "success", "head_sha": "zz"}], 0), "")

    def test_the_detect_job_may_read_runs(self) -> None:
        job = _safe_load_yaml(WORKFLOW.read_text())["jobs"]["detect-ios-changes"]
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "read"})


if __name__ == "__main__":
    unittest.main()
