"""Fix-forward merging requires actual builds and same-base test evidence."""
import atexit
import contextlib
import copy
import io
import multiprocessing
import sys
import threading
import time
from datetime import datetime, timedelta, timezone
import base64
import json
import importlib.util
from pathlib import Path
import unittest
import subprocess
import tempfile
import os
import shlex
import shutil
import signal
import textwrap
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("merge_green", ROOT / "scripts/ci/main_fix_evidence.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
# No helper run reaches the real repository: merged-head checks use a fixture clone.
# A missing folder inside a private one: a fixed name in the shared temp folder could be planted with a repo.
_OWNER_PID = os.getpid()
_NO_REPO_PARENT = tempfile.mkdtemp(prefix="gh-merge-green-")
atexit.register(lambda p=_NO_REPO_PARENT, pid=_OWNER_PID: shutil.rmtree(p, True) if os.getpid() == pid else None)
os.environ["GH_MERGE_GREEN_REPO_DIR"] = os.path.join(_NO_REPO_PARENT, "no-repo")
# Under GH_MERGE_GREEN_TEST the freeze check reads GH_MERGE_GREEN_FREEZE_ISSUES and
# GH_MERGE_GREEN_FREEZE_EVENTS, never the repository's issues. Every run gets empty
# fixtures (no freezes); a test run without them refuses.
_NO_FREEZES = tempfile.NamedTemporaryFile("w", suffix="-freezes.json", delete=False)
_NO_FREEZES.write("[]")
_NO_FREEZES.close()
atexit.register(lambda p=_NO_FREEZES.name, pid=_OWNER_PID: os.unlink(p) if os.getpid() == pid and os.path.exists(p) else None)
os.environ["GH_MERGE_GREEN_FREEZE_ISSUES"] = _NO_FREEZES.name
os.environ["GH_MERGE_GREEN_FREEZE_EVENTS"] = _NO_FREEZES.name
os.environ["GH_MERGE_GREEN_TEST"] = "1"
os.environ["BASE_RED_EXCUSE_FIXTURE_SHA"] = "1"  # the fake gh answers for HEAD, a placeholder sha


# Every gh-merge-green run is bounded: one that never ends (a fake gh whose list never ends, a check
# that waits forever) fails its test instead of running on after the test process is gone. A run
# leads its own process group, so the timeout ends gh-merge-green and everything it started, not only
# the first process: a base_red_excuse.py it started ran on for a day at 9.4 GB once its test had died
# (2026-11-03).
RUN_TIMEOUT = 300


def run(args, *, capture_output=False, text=False, env=None, cwd=None, check=False, timeout=RUN_TIMEOUT):
    pipe = subprocess.PIPE if capture_output else None
    with subprocess.Popen(args, stdout=pipe, stderr=pipe, text=text, env=env, cwd=cwd,
                          start_new_session=True) as process:
        try:
            stdout, stderr = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            raise AssertionError(f"{args[0]} did not end within {timeout} s") from None
        except BaseException:
            os.killpg(process.pid, signal.SIGKILL)
            raise
    if check and process.returncode:
        raise subprocess.CalledProcessError(process.returncode, args, stdout, stderr)
    return subprocess.CompletedProcess(args, process.returncode, stdout, stderr)
HEAD = "a" * 40
MERGED_SHA = "d" * 40
BASE = "b" * 40
ANCESTOR = "c" * 40
NAMES = ("cmux-next Release compile (Xcode 26)", "cmux app scheme compile (Debug)", "cmux-next swift test")
BUILD_STEPS = ("Release compile", "Compile the cmux scheme", "Build package and tests")
TEST_STEP = "Run WebKit driver package tests"
ISSUE = "✘ Test fragmentNavigation() recorded an issue at NavigationEdgeTests.swift:18:6: Caught error: Timeout waiting for load"
SUMMARY = "✘ Test run with 15 tests in 2 suites failed after 5.731 seconds with 1 issue."


CMUX_NEXT_WORKFLOW = """name: cmux-next
on:
  pull_request:
    branches: [feat-cmux-next]
    paths:
      - Packages/macOS/CmuxNext/**
      - 'scripts/cmux-next/bundle-*.sh'
      - docs/mdm/**
      - "!docs/mdm/*.md"
  push:
    branches: [feat-cmux-next]
    paths:
      - docs/**
jobs: {}
"""


def test_log(issue=ISSUE):
    return "\n".join(f"cmux-next swift test\t{TEST_STEP}\t2026-10-02T19:10:10Z {line}" for line in (issue, SUMMARY))


class FakeGitHub:
    def __init__(self):
        self.pr = {"state": "open", "head": {"sha": HEAD}, "base": {"sha": BASE, "ref": "feat-cmux-next"}, "mergeable": True}
        self.head_checks = []
        self.base_checks = []
        self.ancestor_checks = []
        self.parents = {BASE: []}
        self.compare_files = []
        self.compare_entries = None
        self.jobs = {}
        self.logs = {}
        for i, (name, step) in enumerate(zip(NAMES, BUILD_STEPS), 1):
            check = {"id": i, "name": name, "status": "completed", "conclusion": "success", "app": {"slug": "github-actions"}, "details_url": f"https://github.com/manaflow-ai/cmux/actions/runs/10/job/{i}"}
            self.head_checks.append(check)
            self.jobs[i] = {"id": i, "head_sha": HEAD, "run_id": 10, "status": "completed", "conclusion": "success", "name": name, "steps": [{"name": step, "status": "completed", "conclusion": "success"}]}
        self.head_checks.append({"id": 4, "name": "ci-status", "status": "completed", "conclusion": "success", "app": {"slug": "github-actions"}})
        self.head_checks.append({"id": 5, "name": "web-validation", "status": "completed", "conclusion": "success", "app": {"slug": "github-actions"}})
        self.files = []

    def json(self, route, *, paginate=False):
        if route.endswith("pulls/42"):
            return copy.deepcopy(self.pr)
        if "/compare/" in route:
            return {"files": self.compare_entries if self.compare_entries is not None else [{"filename": path} for path in self.compare_files]}
        if "/commits/" in route:
            sha = route.split("/commits/", 1)[1].split("/", 1)[0]
            if "/check-runs" not in route:
                return {"sha": sha, "parents": [{"sha": parent} for parent in self.parents.get(sha, [])]}
            if sha == ANCESTOR:
                checks = self.ancestor_checks
            else:
                checks = self.head_checks if HEAD in route else self.base_checks
            return [{"check_runs": copy.deepcopy(checks)}]
        if "/actions/jobs/" in route:
            return copy.deepcopy(self.jobs[int(route.rsplit("/", 1)[1])])
        if "/files" in route:
            return [copy.deepcopy(self.files)]
        raise AssertionError(route)

    def log(self, repo, job):
        return self.logs[job["id"]]

    def fail_test(self, *, same_base=True):
        self.head_checks[2]["conclusion"] = "failure"
        job = self.jobs[3]
        job["conclusion"] = "failure"
        job["steps"].append({"name": TEST_STEP, "status": "completed", "conclusion": "failure"})
        self.logs[3] = test_log()
        base = copy.deepcopy(job)
        base.update(id=30, head_sha=BASE, run_id=20)
        self.jobs[30] = base
        check = copy.deepcopy(self.head_checks[2])
        check.update(id=30, details_url="https://github.com/manaflow-ai/cmux/actions/runs/20/job/30")
        self.base_checks = [check]
        self.logs[30] = test_log() if same_base else test_log(ISSUE.replace("Timeout waiting for load", "Unexpected result"))


class MainFixEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.gh = FakeGitHub()

    def validate(self):
        return module.validate("manaflow-ai/cmux", 42, self.gh)

    def test_green_requires_three_actual_builds(self):
        evidence = self.validate()
        self.assertIn(HEAD, evidence)
        self.assertIn("Release compile", evidence)
        self.assertIn("Build package and tests", evidence)

    def test_missing_debug_compile_is_not_green(self):
        self.gh.head_checks.pop(1)
        with self.assertRaisesRegex(module.Refused, "Debug"):
            self.validate()

    def test_missing_or_pending_web_validation_is_not_green(self):
        self.gh.head_checks.pop()
        with self.assertRaisesRegex(module.Refused, "web-validation"):
            self.validate()
        self.gh = FakeGitHub()
        self.gh.head_checks[-1]["status"] = "in_progress"
        self.gh.head_checks[-1]["conclusion"] = None
        with self.assertRaisesRegex(module.Refused, "web-validation"):
            self.validate()

    def test_skipped_or_queued_compile_cannot_be_waived(self):
        for state in ("skipped", "failure", "cancelled", None):
            with self.subTest(state=state):
                self.gh = FakeGitHub()
                self.gh.jobs[1]["steps"][0]["conclusion"] = state
                with self.assertRaisesRegex(module.Refused, "Release compile"):
                    self.validate()

    def test_swift_build_failure_cannot_be_waived_by_base(self):
        self.gh.fail_test()
        self.gh.jobs[3]["steps"][0]["conclusion"] = "failure"
        with self.assertRaisesRegex(module.Refused, "Build package and tests"):
            self.validate()

    def test_a_red_check_hidden_behind_a_newer_green_sibling_of_its_name_still_refuses(self):
        """hq#17005's class in the reader that grants the exception. GitHub names a check run by its job name, so two
        workflows each with a job of one name are two check runs of that name at one head. While this sweep read only
        the newest of each name, a red whose same-named sibling in another workflow finished later and green was
        invisible to it -- and this sweep exists so that no failed check goes unexplained."""
        for conclusion in ("failure", "timed_out"):  # spelled out, not read from the module: a test that imports the
            # set it checks would follow a wrong edit to that set instead of catching it
            with self.subTest(conclusion=conclusion):
                self.gh = FakeGitHub()
                self.sibling_pair(conclusion)
                with self.assertRaisesRegex(module.Refused,
                                            "lane tests: failed check has no same-base test match") as caught:
                    self.validate()
                # Naming the sibling, not only the name: the newest check run of that name is green, so a reader
                # given the name alone would go looking at a green check and find nothing to fix.
                self.assertIn("check run 90", str(caught.exception))
                self.assertIn("sibling of the newest 91", str(caught.exception))

    def test_a_superseded_siblings_cancel_is_not_a_red_anyone_must_explain(self):
        """What the refusal above must not swallow. Concurrency cancels the earlier runs of a workflow at a head, and
        every one of their check runs is a candidate of its name, so holding a sibling to the newest's standard
        refuses ordinary heads: 8375182a4233 carried three runs of each workflow and three names whose newest was
        green over a `cancelled` sibling (`language-boundaries` 136911939180 over 136911786510, `pr-capture-check,
        design spec, perf section, cloud backend` 136911938901 over 136911787830, and `risk evidence`). A sibling
        refuses only on a verdict a job reached; `startup_failure` is here too because such an attempt ran no job at
        all, which is check_runs_at's own reading of it."""
        for conclusion in ("cancelled", "stale", "startup_failure", "action_required"):
            with self.subTest(conclusion=conclusion):
                self.gh = FakeGitHub()
                self.sibling_pair(conclusion)
                self.assertIn(HEAD, self.validate())

    def test_the_newest_of_a_name_still_refuses_on_every_red_including_a_cancel(self):
        """The sibling carve-out is about siblings only: for the newest check run of a name nothing else speaks for
        the name, so a cancel there is still unexplained and still refuses."""
        for conclusion in ("failure", "timed_out", "cancelled", "stale", "startup_failure", "action_required"):
            with self.subTest(conclusion=conclusion):
                self.gh = FakeGitHub()
                self.sibling_pair("success", newest=conclusion)
                with self.assertRaises(module.Refused) as caught:
                    self.validate()
                self.assertIn("lane tests: failed check has no same-base test match", str(caught.exception))
                # The newest check run's refusal says the name and stops. An implementation that always appended the
                # sibling clause would satisfy the message above, and would then name a sibling of a check that has
                # none.
                self.assertNotIn("sibling of the newest", str(caught.exception))

    def test_the_base_match_waiver_does_not_reach_a_sibling_it_never_examined(self):
        """The waiver `cmux-next swift test` earns by failing the same way on the base was read from one check run,
        the newest of that name; a sibling of it is another workflow's job, whose own failure nobody compared with
        anything. Letting the waiver cover the name rather than the check run would excuse exactly the red this sweep
        is for. The same holds for `ci-status`, below."""
        for name in (module.SWIFT, "ci-status"):
            with self.subTest(name=name):
                self.gh = FakeGitHub()
                self.gh.fail_test()
                # Older than the matched check run (ids 3 and 4), so the matched one stays the name's newest. The id
                # repeats one the fake already uses for another name, which nothing here reads: this check run is
                # never fetched as a job, only swept.
                self.gh.head_checks.append({"id": 2 if name == module.SWIFT else 3, "name": name,
                                            "status": "completed", "conclusion": "failure",
                                            "app": {"slug": "github-actions"}, "check_suite": {"id": 9100},
                                            "details_url": "https://github.com/manaflow-ai/cmux/actions/runs/91/job/91"})
                with self.assertRaises(module.Refused) as caught:
                    self.validate()
                self.assertIn(f"{name}: failed check has no same-base", str(caught.exception))

    def sibling_pair(self, older, newest="success"):
        """One job name in two workflows: two check runs of 'lane tests' at the head, the older one with conclusion
        OLDER and the newer with NEWEST."""
        for ident, suite, conclusion in ((90, 9000, older), (91, 9001, newest)):
            self.gh.head_checks.append({"id": ident, "name": "lane tests", "status": "completed",
                                        "app": {"slug": "github-actions"}, "check_suite": {"id": suite},
                                        "conclusion": conclusion,
                                        "details_url": f"https://github.com/manaflow-ai/cmux/actions/runs/{ident}/job/{ident}"})

    def test_two_check_runs_of_one_name_that_are_both_green_still_pass(self):
        """The other half: keeping every candidate must not invent a refusal where nothing is red."""
        for suite, ident in ((9000, 90), (9001, 91)):
            self.gh.head_checks.append({"id": ident, "name": "lane tests", "status": "completed", "conclusion": "success",
                                        "app": {"slug": "github-actions"}, "check_suite": {"id": suite},
                                        "details_url": f"https://github.com/manaflow-ai/cmux/actions/runs/{ident}/job/{ident}"})
        self.assertIn(HEAD, self.validate())

    def test_same_base_failure_is_named_in_audit(self):
        self.gh.fail_test()
        evidence = self.validate()
        self.assertIn(BASE, evidence)
        self.assertIn("fragmentNavigation()", evidence)
        self.assertIn("Timeout waiting for load", evidence)
        self.assertIn("/job/30", evidence)

    def test_same_test_with_a_different_error_is_not_a_match(self):
        self.gh.fail_test(same_base=False)
        with self.assertRaisesRegex(module.Refused, "not reproduced"):
            self.validate()

    def test_other_base_sha_is_rejected(self):
        self.gh.fail_test()
        self.gh.jobs[30]["head_sha"] = "c" * 40
        with self.assertRaisesRegex(module.Refused, "exact"):
            self.validate()

    def test_missing_base_run_is_rejected(self):
        self.gh.fail_test()
        self.gh.base_checks = []
        with self.assertRaisesRegex(module.Refused, "base"):
            self.validate()

    def test_missing_base_run_uses_nearest_ancestor_and_audits_why(self):
        """Path-filtered base changes use and audit the nearest ancestor run."""
        self.gh.fail_test()
        self.gh.base_checks = []
        self.gh.parents[BASE] = [ANCESTOR]
        ancestor = copy.deepcopy(self.gh.head_checks[2])
        ancestor.update(id=31, head_sha=ANCESTOR, details_url="https://github.com/manaflow-ai/cmux/actions/runs/21/job/31")
        self.gh.ancestor_checks = [ancestor]
        self.gh.compare_files = ["plans/cmux-next/path-filtered.md"]
        ancestor_job = copy.deepcopy(self.gh.jobs[3])
        ancestor_job.update(id=31, head_sha=ANCESTOR, run_id=21)
        self.gh.jobs[31] = ancestor_job
        self.gh.logs[31] = test_log()
        evidence = self.validate()
        self.assertIn(f"nearest ancestor `{ANCESTOR}`", evidence)
        self.assertIn("intervening changes are path-filtered", evidence)
        self.assertIn("/job/31", evidence)

    def test_ancestor_fallback_rejects_intervening_source_changes(self):
        """Source changes between the ancestor and base refuse the fallback."""
        self.gh.fail_test()
        self.gh.base_checks = []
        self.gh.parents[BASE] = [ANCESTOR]
        ancestor = copy.deepcopy(self.gh.head_checks[2])
        ancestor.update(id=31, head_sha=ANCESTOR, details_url="https://github.com/manaflow-ai/cmux/actions/runs/21/job/31")
        self.gh.ancestor_checks = [ancestor]
        self.gh.compare_files = ["Packages/macOS/CmuxNext/Sources/Changed.swift"]
        with self.assertRaisesRegex(module.Refused, "intervening changes may affect the test"):
            self.validate()

    def test_ancestor_fallback_rejects_renamed_source_file(self):
        """Renames out of source paths cannot masquerade as docs-only changes."""
        self.gh.fail_test()
        self.gh.base_checks = []
        self.gh.parents[BASE] = [ANCESTOR]
        ancestor = copy.deepcopy(self.gh.head_checks[2])
        ancestor.update(id=31, head_sha=ANCESTOR, details_url="https://github.com/manaflow-ai/cmux/actions/runs/21/job/31")
        self.gh.ancestor_checks = [ancestor]
        self.gh.compare_entries = [{"filename": "docs/cmux-next/renamed.md", "previous_filename": "Packages/macOS/CmuxNext/Sources/Changed.swift"}]
        with self.assertRaisesRegex(module.Refused, "intervening changes may affect the test"):
            self.validate()

    def test_ancestor_fallback_rejects_compare_file_cap(self):
        """A capped compare response cannot prove all intervening paths are safe."""
        self.gh.fail_test()
        self.gh.base_checks = []
        self.gh.parents[BASE] = [ANCESTOR]
        ancestor = copy.deepcopy(self.gh.head_checks[2])
        ancestor.update(id=31, head_sha=ANCESTOR, details_url="https://github.com/manaflow-ai/cmux/actions/runs/21/job/31")
        self.gh.ancestor_checks = [ancestor]
        self.gh.compare_entries = [{"filename": "plans/path-filtered.md"}] * 300
        with self.assertRaisesRegex(module.Refused, "300-file limit"):
            self.validate()

    def test_timeout_or_setup_failure_is_not_a_test_failure(self):
        self.gh.fail_test()
        self.gh.jobs[3]["steps"][-1]["name"] = "Fetch dependencies"
        with self.assertRaisesRegex(module.Refused, "non-test"):
            self.validate()

    def test_fatal_crash_without_assertions_cannot_match(self):
        self.gh.fail_test()
        self.gh.logs[3] = test_log("Fatal error: unused runner")
        with self.assertRaisesRegex(module.Refused, "parse"):
            self.validate()

    def test_unparsed_issue_cannot_be_hidden_beside_a_known_failure(self):
        self.gh.fail_test()
        self.gh.logs[3] += "\ncmux-next swift test\t" + TEST_STEP + "\t✘ Test another() recorded an issue: unknown format"
        with self.assertRaisesRegex(module.Refused, "parse"):
            self.validate()

    def test_newest_attempt_wins_over_old_green(self):
        old = copy.deepcopy(self.gh.head_checks[0])
        self.gh.head_checks[0].update(id=10, status="in_progress", conclusion=None)
        self.gh.head_checks.append(old)
        with self.assertRaises(module.Refused):
            self.validate()

    def test_other_failing_checks_are_not_bypassed(self):
        self.gh.head_checks.append({"id": 8, "name": "workflow-guard-tests", "status": "completed", "conclusion": "failure", "app": {"slug": "github-actions"}})
        with self.assertRaisesRegex(module.Refused, "workflow-guard-tests"):
            self.validate()

    def test_conflict_markers_are_rejected(self):
        self.gh.files = [{"filename": "test.swift", "patch": "@@ -1 +1 @@\n+<<<<<<< HEAD"}]
        with self.assertRaisesRegex(module.Refused, "conflict"):
            self.validate()

    def test_closed_pr_is_rejected(self):
        self.gh.pr["state"] = "closed"
        with self.assertRaisesRegex(module.Refused, "open"):
            self.validate()

class InstalledHelperRegression(unittest.TestCase):
    def test_help_prints_usage_without_querying_github(self):
        with tempfile.TemporaryDirectory() as directory:
            gh = Path(directory) / "gh"
            gh.write_text("#!/bin/sh\necho gh-called >&2\nexit 2\n")
            gh.chmod(0o755)
            for flag in ("--help", "-h"):
                result = run(
                    [str(ROOT / "scripts/gh-merge-green"), flag],
                    env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"},
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("gh-merge-green OWNER/REPO#PR", result.stdout)
                self.assertNotIn("gh-called", result.stderr)

    def test_main_fix_from_symlink_resolves_checked_in_validator(self):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            symlink = directory / "gh-merge-green"
            symlink.symlink_to(ROOT / "scripts/gh-merge-green")
            python = directory / "python3"
            marker = directory / "validator-called"
            python.write_text(
                "#!/bin/sh\n"
                "printf '%s\\n' \"$@\" > \"$VALIDATOR_MARKER\"\n"
            )
            python.chmod(0o755)
            gh = directory / "gh"
            gh.write_text(
                "#!/bin/sh\n"
                "if [ \"$1 $2\" = 'pr view' ]; then printf '%s\\n' '{\"headRefOid\":\""
                + HEAD
                + "\",\"baseRefName\":\"main\",\"labels\":[]}'; exit 0; fi\n"
                "exit 2\n"
            )
            gh.chmod(0o755)
            result = run(
                [str(symlink), "manaflow-ai/cmux#42", "--main-fix", "--squash"],
                cwd=directory,
                env={
                    **os.environ,
                    "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                    "VALIDATOR_MARKER": str(marker),
                    "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1",
                },
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists(), result.stderr)

    def run_helper(self, directory, marker, *, check_name="ci-status", check_conclusion="success", extra_checks=(), extra_args=(), event_log=None, labels=(), cmux_next_runs=(("completed", "success", 1),), changed_files=("docs/README.md",), cmux_next_workflow=None, is_cross_repository=False, pr_fields=None, base="feat-cmux-next", risk_tier_workflow=None, now=None, api_routes=()):
        gh = Path(directory) / "gh"
        checks = [{"id": 1, "name": check_name, "status": "completed", "conclusion": check_conclusion}]
        checks.extend(
            {"id": index + 2, "name": check[0], "status": check[1], "conclusion": check[2],
             **({"started_at": check[3], "completed_at": check[4] if len(check) > 4 else check[3]} if len(check) > 3 else {})}
            for index, check in enumerate(extra_checks)
        )
        risk_route = ""
        if risk_tier_workflow is not None:
            contents = json.dumps({"encoding": "base64", "content": base64.b64encode(risk_tier_workflow.encode()).decode()})
            risk_route = (
                "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/risk-tier.yml'; then "
                "printf 'HTTP/2.0 200\\r\\n\\r\\n%s\\n' " + shlex.quote(contents) + "; exit 0; fi\n"
            )
        # One page of each list (scripts/ci/gh_pages.py reads it as `per_page=100&page=1`, and a short
        # page ends the list).
        check_payload = shlex.quote(json.dumps({"total_count": len(checks), "check_runs": checks}))
        files_payload = shlex.quote(json.dumps([{"filename": f} for f in changed_files]))
        runs_payload = shlex.quote(json.dumps({"total_count": len(cmux_next_runs), "workflow_runs": [
            {"id": 900 + index, "status": status, "conclusion": conclusion, "run_attempt": attempt, "head_sha": HEAD, "event": "pull_request"}
            for index, (status, conclusion, attempt) in enumerate(cmux_next_runs)]}))
        if cmux_next_workflow is None:
            cmux_next_workflow = CMUX_NEXT_WORKFLOW
        workflow_route = (
            "printf '%s' " + shlex.quote(cmux_next_workflow) + "; exit 0"
            if cmux_next_workflow else "exit 1"
        )
        # API routes a test adds, matched before the generic ones: (extended regex on the arguments, JSON payload).
        extra_routes = "".join(
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -Eq " + shlex.quote(pattern) + "; then "
            "printf '%s\\n' " + shlex.quote(json.dumps(payload)) + "; exit 0; fi\n"
            for pattern, payload in api_routes)
        gh.write_text(
            "#!/bin/sh\n"
            + extra_routes +
            "if [ \"$1 $2\" = 'pr view' ] && [ -e \"$MERGE_MARKER\" ]; then "
            "printf '%s\\n' '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"" + base + "\",\"state\":\"MERGED\",\"mergeCommit\":{\"oid\":\"" + MERGED_SHA + "\"},\"labels\":[]}'; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr view' ]; then "
            "printf '%s\\n' '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"" + base + "\",\"state\":\"OPEN\",\"isCrossRepository\":" + json.dumps(is_cross_repository) + ",\"labels\":" + json.dumps([{"name": label} for label in labels]) + "".join("," + json.dumps(k) + ":" + json.dumps(v) for k, v in (pr_fields or {}).items()).replace("'", "'\\''") + "}'; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr comment' ]; then printf '%s\\n' comment >> \"$EVENT_LOG\"; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr merge' ]; then printf '%s\\n' \"$*\" >> \"$MERGE_ARGS_LOG\"; printf '%s\\n' merge >> \"$EVENT_LOG\"; touch \"$MERGE_MARKER\"; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q '/check-runs'; then "
            "printf '%s\\n' " + check_payload + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'workflows/cmux-next.yml/runs'; then "
            "printf '%s\\n' " + runs_payload + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/cmux-next.yml?ref=" + HEAD + "'; then "
            + workflow_route + "; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'pulls/42/files'; then "
            "printf '%s\\n' " + files_payload + "; exit 0; fi\n"
            + risk_route +
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q '/contents/'; then printf '%s\\n' 'HTTP/2.0 200'; exit 0; fi\n"
            "if [ \"$1\" = api ]; then printf '%s\\n' '[]'; exit 0; fi\n"
            "exit 2\n"
        )
        gh.chmod(0o755)
        return run(
            [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", *extra_args, "--squash"],
            env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "EVENT_LOG": str(event_log or Path(directory) / "events"), "MERGE_ARGS_LOG": str(Path(directory) / "merge-args"), "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1", **({"GH_MERGE_GREEN_NOW": now} if now else {})},
            capture_output=True,
            text=True,
        )

    def test_fork_trust_rejects_non_full_sha_values(self):
        for value in ("main", "a" * 39, "A" * 40):
            with self.subTest(value=value), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, extra_args=("--trust-fork-head", value))
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(marker.exists())
                self.assertIn("full lowercase 40-character SHA", result.stderr)

    def test_bug_fix_without_observed_section_warns_and_still_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, pr_fields={"title": "fix(sidebar): keep the group open", "body": "## Summary\nIt's fixed.\n<!-- Observed -->"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn('no "Observed / Not run" section', result.stderr)

    def test_bug_fix_with_observed_section_does_not_warn(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, pr_fields={"title": "Fix the sidebar group", "body": "## Observed / Not run\n- base red, head green"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertNotIn("Observed / Not run", result.stderr)

    def test_exploration_label_refuses_before_merging(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, labels=("exploration",))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("exploration PR, needs a decision from Leo or the team before merging.", result.stderr)

    def test_exploration_label_refuses_main_fix_before_validator(self):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            symlink = directory / "gh-merge-green"
            symlink.symlink_to(ROOT / "scripts/gh-merge-green")
            validator_marker = directory / "validator-called"
            python = directory / "python3"
            python.write_text("#!/bin/sh\ntouch \"$VALIDATOR_MARKER\"\n")
            python.chmod(0o755)
            gh = directory / "gh"
            gh.write_text(
                "#!/bin/sh\n"
                "if [ \"$1 $2\" = 'pr view' ]; then printf '%s\\n' '{\"headRefOid\":\""
                + HEAD
                + "\",\"baseRefName\":\"main\",\"labels\":[{\"name\":\"exploration\"}]}'; exit 0; fi\n"
                "exit 2\n"
            )
            gh.chmod(0o755)
            result = run(
                [str(symlink), "manaflow-ai/cmux#42", "--main-fix", "--squash"],
                cwd=directory,
                env={
                    **os.environ,
                    "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                    "VALIDATOR_MARKER": str(validator_marker),
                    "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1",
                },
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(validator_marker.exists())
            self.assertIn("exploration PR, needs a decision from Leo or the team before merging.", result.stderr)

    def test_a_cmux_next_run_still_running_refuses_even_with_override(self):
        """ci-status and the reported checks were green while the cmux-next run's
        native jobs were still queued (#17602) or rerunning after a runner loss
        (#17625): those heads merged with Mac tests that never ran."""
        cases = {
            "native jobs not created yet": [("in_progress", None, 1)],
            "rerun queued after a runner loss": [("completed", "cancelled", 1), ("queued", None, 2)],
            "rerun waiting": [("waiting", None, 2)],
        }
        for label, runs in cases.items():
            for extra_args in ((), ("--override", "the cmux-next swift test is red on the feat-cmux-next base for the same test")):
                with self.subTest(label=label, override=bool(extra_args)), tempfile.TemporaryDirectory() as directory:
                    marker = Path(directory) / "merged"
                    result = self.run_helper(directory, marker, cmux_next_runs=runs, extra_args=extra_args)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse(marker.exists())
                    self.assertIn("cmux-next run", result.stderr)
                    self.assertIn("still", result.stderr)

    def test_a_cmux_next_run_that_did_not_succeed_refuses_even_with_override(self):
        """A cancelled cmux-next run is completed, so the pending-run guard let
        #17653, #18079, #18080 and #18083 merge in the seconds between cancelling
        stale queued runs and rerunning them: swift test, generated files and
        Release compile never ran. Routing skips happen inside a successful run,
        so only a run that concluded success shows the native lanes ran or were
        not needed."""
        cases = {
            "cancelled before the rerun started": [("completed", "cancelled", 1)],
            "skipped run": [("completed", "skipped", 1)],
            "timed out": [("completed", "timed_out", 1)],
            "startup failure": [("completed", "startup_failure", 1)],
            "newest run cancelled after an older success": [("completed", "success", 1), ("completed", "cancelled", 1)],
        }
        for label, runs in cases.items():
            for extra_args in ((), ("--override", "the cmux-next swift test is red on the feat-cmux-next base for the same test")):
                with self.subTest(label=label, override=bool(extra_args)), tempfile.TemporaryDirectory() as directory:
                    marker = Path(directory) / "merged"
                    result = self.run_helper(directory, marker, cmux_next_runs=runs, extra_args=extra_args)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse(marker.exists())
                    self.assertIn("cmux-next run", result.stderr)

    def test_a_pull_request_outside_the_cmux_next_paths_filter_merges(self):
        """cmux-next.yml filters pull_request by paths, so a docs or CI change has
        no cmux-next run; ci-status on the exact head still gates it."""
        for files in (["docs/README.md"], ["scripts/cmux-next/sub/bundle-x.sh", "README.md"], ["docs/mdm/README.md", "docs/mdm/keep.md"]):
            with self.subTest(files=files), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, cmux_next_runs=[], changed_files=files)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())

    def test_no_cmux_next_run_for_a_covered_change_refuses_even_with_override(self):
        """#18100 merged seconds after a push, before GitHub had created the
        cmux-next run for its head: no run and a green ci-status passed. A change
        the workflow's paths filter covers gets a run, so its absence means the
        run does not exist yet."""
        for files in (["Packages/macOS/CmuxNext/Sources/CmuxNextApp/A.swift"], ["docs/README.md", "scripts/cmux-next/bundle-acpmux.sh"]):
            for extra_args in ((), ("--override", "the cmux-next swift test is red on the feat-cmux-next base for the same test")):
                with self.subTest(files=files, override=bool(extra_args)), tempfile.TemporaryDirectory() as directory:
                    marker = Path(directory) / "merged"
                    result = self.run_helper(directory, marker, cmux_next_runs=[], changed_files=files, extra_args=extra_args)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse(marker.exists())
                    self.assertIn("cmux-next run", result.stderr)

    def test_no_cmux_next_run_with_an_unreadable_workflow_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[], cmux_next_workflow="")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())

    def test_an_older_cancelled_cmux_next_run_behind_a_success_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "cancelled", 1), ("completed", "success", 1)])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_a_failed_cmux_next_run_needs_an_override(self):
        """A red native lane on the base stays waivable, as its check run is."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "failure", 1)])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("cmux-next run", result.stderr)
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "failure", 1)],
                                     extra_args=("--override", "the cmux-next swift test is red on the feat-cmux-next base for the same test"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_a_startup_failure_cmux_next_run_is_no_result(self):
        """A cmux-next run whose newest attempt ended in startup_failure ran nothing: no verdict, never green."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "startup_failure", 3)])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("startup_failure", result.stderr)

    def test_a_finished_cmux_next_run_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "success", 1)])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_ci_status_is_required_on_the_exact_head(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_ci_status_remains_required_after_gate_removal(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_feat_next_native_and_release_checks_are_required_when_reported(self):
        names = (
            "cmux-next Release compile (Xcode 26)",
            "cmux app scheme compile (Debug)",
            "cmux-next swift test",
        )
        for name, status, conclusion in (
            (names[0], "in_progress", ""),
            (names[1], "completed", "failure"),
        ):
            with self.subTest(name=name, status=status, conclusion=conclusion), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, extra_checks=[(name, status, conclusion)])
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn(name, result.stderr)
                self.assertIn("REPAIR.md#merging", result.stderr)

        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(
                directory,
                marker,
                extra_checks=[(name, "completed", "success") for name in names],
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_override_posts_reason_before_merging_a_completed_red_check(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            events = Path(directory) / "events"
            reason = "ci-status is a known main failure and this exact fix repairs the failing path"
            result = self.run_helper(
                directory,
                marker,
                check_conclusion="failure",
                extra_args=("--override", reason),
                event_log=events,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["comment", "merge"])

    def test_override_cannot_bypass_god_file_l10n_or_concurrency_lint(self):
        reason = "the swift test lane is a known base failure unrelated to this change"
        for name in (
            "cmux-next checks (god files, concurrency, crash safety, l10n)",
            "cmux-next god files",
            "cmux-next l10n",
            "concurrency lint",
            "risk evidence",
        ):
            for status, conclusion in (("completed", "failure"), ("in_progress", "")):
                if name == "risk evidence" and status != "completed":
                    continue  # never waited for: test_risk_evidence_unfinished_or_missing_does_not_hold_the_merge
                with self.subTest(name=name, status=status), tempfile.TemporaryDirectory() as directory:
                    marker = Path(directory) / "merged"
                    events = Path(directory) / "events"
                    result = self.run_helper(
                        directory,
                        marker,
                        check_conclusion="failure",
                        extra_checks=[(name, status, conclusion)],
                        extra_args=("--override", reason),
                        event_log=events,
                    )
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertFalse(marker.exists())
                    self.assertFalse(events.exists(), "the override reason was posted before refusing")
                    self.assertIn(name, result.stderr)
                    self.assertIn("--override cannot bypass", result.stderr)

    def test_risk_evidence_unfinished_or_missing_does_not_hold_the_merge(self):
        """risk evidence only warns since cmux#69412, so a queued, running or absent one is no verdict to wait for."""
        for extra in ([("risk evidence", "queued", "")], [("risk evidence", "in_progress", "")], []):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, extra_checks=extra)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())

    def test_a_finished_red_risk_evidence_still_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[("risk evidence", "completed", "failure")])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("risk evidence", result.stderr)

    def test_red_lint_check_refuses_without_override(self):
        name = "cmux-next checks (god files, concurrency, crash safety, l10n)"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[(name, "completed", "failure")])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(name, result.stderr)

    def test_override_still_merges_when_lint_checks_are_green(self):
        name = "cmux-next checks (god files, concurrency, crash safety, l10n)"
        reason = "the swift test lane is a known base failure unrelated to this change"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(
                directory,
                marker,
                check_conclusion="failure",
                extra_checks=[(name, "completed", "success")],
                extra_args=("--override", reason),
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_override_requires_eight_words(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(
                directory,
                marker,
                check_conclusion="failure",
                extra_args=("--override", "too short"),
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("8 words", result.stderr)

    def test_refusal_prints_repair_guidance(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            # Into feat-cmux-next ci-status is not required (ci.yml skips it there); a red cmux-next run refuses.
            result = self.run_helper(directory, marker, check_name="other-check",
                                     cmux_next_runs=(("completed", "failure", 1),))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("fix:", result.stderr)
            self.assertIn("see cmuxterm-hq REPAIR.md#merging", result.stderr)

    def test_main_fix_without_any_compile_evidence_refuses_to_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            gh = Path(directory) / "gh"
            marker = Path(directory) / "merged"
            gh.write_text("#!/bin/sh\ncase \"$*\" in\n*'pr view'*) echo '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"feat-cmux-next\",\"labels\":[]}';;\n*'pulls/42') echo '{\"state\":\"open\",\"head\":{\"sha\":\"" + HEAD + "\"},\"base\":{\"sha\":\"" + BASE + "\",\"ref\":\"feat-cmux-next\"}}';;\n*'pr merge'*) touch \"$MERGE_MARKER\";;\n*) echo '[]';;\nesac\n")
            gh.chmod(0o755)
            result = run([str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--main-fix", "--squash"], env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"}, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists(), "the helper merged without any compile evidence")

    def test_large_file_and_patch_lists_do_not_trip_pipefail(self):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            marker = directory / "merged"
            gh = directory / "gh"
            gh.write_text(textwrap.dedent(f"""\
                #!/bin/sh
                if [ "$1 $2" = 'pr view' ]; then
                  printf '%s\\n' '{{"headRefOid":"{HEAD}","baseRefName":"main"}}'
                  exit 0
                fi
                if [ "$1 $2" = 'pr merge' ]; then
                  touch "$MERGE_MARKER"
                  exit 0
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/contents/'; then
                  printf '%s\\n' 'HTTP/2.0 200'; exit 0
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/pulls/42/files'; then
                  # 2950 files over 30 pages of 100 (the last one short), each with a
                  # 40-line patch: about 118000 patch lines.
                  exec python3 -c '
                import json, os, sys
                page = int(sys.argv[1].rsplit("page=", 1)[1])
                count = 100 if page < 30 else 50
                patch = "\\n".join(["+ordinary line"] * 40)
                if os.environ["INCLUDE_CONFLICT"] == "1" and page == 30:
                    patch = "+<<<<<<< HEAD\\n" + patch
                print(json.dumps([{{"filename": "Sources/Large.swift", "patch": patch}}] * count))
                ' "$2"
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/check-runs'; then
                  printf '%s\\n' '{{"check_runs":[{{"id":1,"name":"ci-status","status":"completed","conclusion":"success"}},{{"id":2,"name":"macos / macOS compile admission","status":"completed","conclusion":"success"}}]}}'
                  exit 0
                fi
                exit 2
            """))
            gh.chmod(0o755)
            result = run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--squash"],
                env={**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "INCLUDE_CONFLICT": "0", "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

            marker.unlink()
            result = run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--squash"],
                env={**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "INCLUDE_CONFLICT": "1", "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("conflict", result.stderr)


class WorkflowPresenceRegression(unittest.TestCase):
    """Repositories without the aggregate workflow use all exact-head verdicts."""

    def run_case(self, *, workflow=False, probe_status=404, checks=None, statuses=None, app_workflow=False, files=None, workflow_body=None,
                 raw_content=None, app_workflow_body=None, extra_args=(), rest_checks_fail=False):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            marker = directory / "merged"
            queries = directory / "queries"
            payload = {"head": HEAD, "workflow": workflow, "probe_status": probe_status,
                       "checks": checks if checks is not None else [{"id": 1, "name": "tests", "status": "completed", "conclusion": "success"}],
                       "statuses": statuses or [], "app_workflow": app_workflow, "files": files or [],
                       "workflow_body": workflow_body, "raw_content": raw_content, "app_workflow_body": app_workflow_body,
                       "rest_checks_fail": rest_checks_fail}
            fixture = directory / "fixture.json"
            fixture.write_text(__import__("json").dumps(payload))
            gh = directory / "gh"
            gh.write_text("#!/usr/bin/env python3\n" + textwrap.dedent(r"""
                import json, os, sys
                from pathlib import Path
                x = json.loads(Path(os.environ['FIXTURE']).read_text())
                a = sys.argv[1:]
                with open(os.environ['QUERIES'], 'a') as f: f.write(' '.join(a) + '\n')
                if a[:2] == ['pr', 'view']:
                    print(json.dumps({'headRefOid': x['head'], 'baseRefName': 'main', 'state': 'OPEN'}))
                elif a[:2] == ['pr', 'comment']:
                    pass
                elif a[:2] == ['pr', 'merge']:
                    Path(os.environ['MERGE_MARKER']).touch()
                elif a[0] == 'api' and any('/contents/' in arg for arg in a):
                    present = x['app_workflow'] if any('ci-macos.yml' in arg for arg in a) else x['workflow']
                    code = 200 if present else x['probe_status']
                    print('HTTP/2.0 ' + str(code))
                    print()
                    body = x['app_workflow_body'] if any('ci-macos.yml' in arg for arg in a) else x['workflow_body']
                    if x['raw_content'] is not None and not any('ci-macos.yml' in arg for arg in a):
                        print(json.dumps(x['raw_content']))
                    elif body is not None:
                        print(json.dumps({'encoding': 'base64', 'content': __import__('base64').b64encode(body.encode()).decode()}))
                    else:
                        print('{}')
                    sys.exit(0 if code == 200 else 1)
                # Lists answer one page (`per_page=100&page=1`); the paginate flag is refused.
                elif a[0] == 'api' and '--paginate' in a:
                    sys.exit(3)
                elif a[0] == 'api' and any('/check-runs' in arg for arg in a):
                    if x.get('rest_checks_fail'):
                        sys.exit(1)
                    every = any('filter=all' in arg for arg in a)
                    shown = [{k: v for k, v in c.items() if k != 'hidden_by_latest'} for c in x['checks']
                             if every or not c.get('hidden_by_latest')]
                    print(json.dumps({'total_count': len(shown), 'check_runs': shown}))
                elif a[:2] == ['api', 'graphql'] and x.get('rest_checks_fail'):
                    query = next(arg for arg in a if arg.startswith('query='))
                    every = 'checkType:ALL' in query.replace(' ', '')
                    runs = [{'databaseId': c['id'], 'name': c['name'], 'status': c['status'].upper(),
                             'conclusion': (c.get('conclusion') or '').upper() or None}
                            for c in x['checks'] if every or not c.get('hidden_by_latest')]
                    print(json.dumps({'data': {'repository': {'object': {'checkSuites': {
                        'pageInfo': {'hasNextPage': False},
                        'nodes': [{'id': 'S1', 'app': {'slug': 'github-actions'},
                                   'checkRuns': {'nodes': runs, 'pageInfo': {'hasNextPage': False}}}]}}}}}))
                elif a[0] == 'api' and any('/statuses' in arg for arg in a):
                    print(json.dumps(x['statuses']))
                elif a[0] == 'api' and any('/files' in arg for arg in a):
                    print(json.dumps([{'filename': f} for f in x['files']]))
                else:
                    sys.exit(2)
                """))
            gh.chmod(0o755)
            result = run([str(ROOT / 'scripts/gh-merge-green'), 'manaflow-ai/cmuxterm-hq#1254', *extra_args, '--squash'],
                env={**os.environ, 'PATH': str(directory) + os.pathsep + os.environ['PATH'], 'FIXTURE': str(fixture), 'MERGE_MARKER': str(marker), 'QUERIES': str(queries), 'GH_MERGE_GREEN_NO_AUTO_UPDATE': '1'}, capture_output=True, text=True)
            return result, marker.exists(), queries.read_text()

    def test_no_ci_workflow_merges_all_green_checks(self):
        result, merged, queries = self.run_case()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        self.assertIn('ref=main', queries)
        self.assertIn('/commits/' + HEAD + '/check-runs', queries)

    def test_no_ci_workflow_accepts_neutral_and_skipped_checks(self):
        for conclusion in ("neutral", "skipped"):
            with self.subTest(conclusion=conclusion):
                result, merged, _ = self.run_case(checks=[{"id": 1, "name": "Vercel Agent Review", "status": "completed", "conclusion": conclusion}])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(merged)

    def test_no_ci_workflow_refuses_pending_failed_and_empty_checks(self):
        for checks in ([], [{'id': 1, 'name': 'tests', 'status': 'in_progress'}],
                       [{'id': 1, 'name': 'tests', 'status': 'completed', 'conclusion': 'failure'}]):
            with self.subTest(checks=checks):
                result, merged, _ = self.run_case(checks=checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
                self.assertIn('REPAIR.md#merging', result.stderr)

    def test_no_ci_workflow_refuses_pending_status_context(self):
        result, merged, _ = self.run_case(statuses=[{'id': 2, 'context': 'review', 'state': 'pending'}])
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)

    def test_vercel_override_waives_only_the_named_external_status(self):
        result, merged, _ = self.run_case(
            statuses=[{'id': 2, 'context': 'Vercel', 'state': 'pending'}],
            extra_args=("--override", "Vercel preview is unrelated to this CLI change"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        result, merged, _ = self.run_case(
            statuses=[{'id': 2, 'context': 'review', 'state': 'pending'}],
            extra_args=("--override", "Vercel preview is unrelated to this CLI change"))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)

    def test_workflow_probe_failure_is_not_absence(self):
        for code in (403, 500):
            result, merged, _ = self.run_case(probe_status=code)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(merged)

    # cmux#35906 merged as 633d5e38 pinned at e1d1894a with its 'publish tree-addressed cmux-tui' red in run
    # 41931705470 unexcused: two reruns ended in startup_failure with no jobs, and GitHub's default check-runs list
    # (each suite's newest attempt only) dropped the red. An attempt that ran nothing is no result: a check reads as
    # its last real attempt left it, over REST (filter=all) and over the GraphQL fallback (checkType:ALL) alike.
    PUBLISH = "publish tree-addressed cmux-tui"

    def test_a_red_under_startup_failure_reruns_still_refuses(self):
        checks = [{"id": 1, "name": "tests", "status": "completed", "conclusion": "success"},
                  {"id": 2, "name": self.PUBLISH, "status": "completed", "conclusion": "failure", "hidden_by_latest": True}]
        for rest_checks_fail in (False, True):
            with self.subTest(graphql=rest_checks_fail):
                result, merged, _ = self.run_case(checks=checks, rest_checks_fail=rest_checks_fail)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(merged)
                self.assertIn(self.PUBLISH, result.stderr)

    def test_a_red_then_a_real_green_rerun_merges(self):
        checks = [{"id": 1, "name": "tests", "status": "completed", "conclusion": "success"},
                  {"id": 2, "name": self.PUBLISH, "status": "completed", "conclusion": "failure", "hidden_by_latest": True},
                  {"id": 3, "name": self.PUBLISH, "status": "completed", "conclusion": "success"}]
        for rest_checks_fail in (False, True):
            with self.subTest(graphql=rest_checks_fail):
                result, merged, _ = self.run_case(checks=checks, rest_checks_fail=rest_checks_fail)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue(merged)

    def test_a_startup_failure_alone_is_no_result_not_green(self):
        # Its only attempt ran no jobs, so it created no check run: nothing reported, never a green.
        result, merged, _ = self.run_case(checks=[])
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(merged)
        self.assertIn("no checks have reported", result.stderr)

    def test_present_ci_workflow_still_requires_ci_status(self):
        result, merged, _ = self.run_case(workflow=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)
        self.assertIn('ci-status', result.stderr)

    def test_ci_workflow_without_a_ci_status_job_merges_all_green_checks(self):
        tests_only = "name: CI\non: pull_request\njobs:\n  tests:\n    runs-on: macos-15\n    steps:\n      - run: swift test\n"
        result, merged, _ = self.run_case(workflow=True, workflow_body=tests_only)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        result, merged, _ = self.run_case(workflow=True, workflow_body=tests_only,
                                          checks=[{'id': 1, 'name': 'tests', 'status': 'completed', 'conclusion': 'failure'}])
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)

    def test_ci_workflow_with_a_ci_status_job_requires_it(self):
        aggregate = "jobs:\n  tests:\n    runs-on: x\n  # ci-status: in a comment does not count\n  ci-status:\n    needs: [tests]\n"
        result, merged, _ = self.run_case(workflow=True, workflow_body=aggregate)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)
        self.assertIn('ci-status', result.stderr)

    def test_unreadable_workflow_body_still_requires_ci_status(self):
        # The contents API returns empty content with encoding "none" for files over 1 MB.
        for raw in ({'encoding': 'none', 'content': ''}, {'content': None}, {'encoding': 'base64', 'content': ''}):
            with self.subTest(raw=raw):
                result, merged, _ = self.run_case(workflow=True, raw_content=raw)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
                self.assertIn('ci-status', result.stderr)

    def test_ci_status_job_in_the_app_workflow_requires_it(self):
        tests_only = "jobs:\n  tests:\n    runs-on: x\n"
        result, merged, _ = self.run_case(workflow=True, workflow_body=tests_only, app_workflow=True,
                                          app_workflow_body="jobs:\n    'ci-status': # aggregate\n      needs: [tests]\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)
        self.assertIn('ci-status', result.stderr)

    def test_absent_app_workflow_does_not_require_compile(self):
        result, merged, _ = self.run_case(workflow=True, files=['Sources/App.swift'], checks=[{'id': 1, 'name': 'ci-status', 'status': 'completed', 'conclusion': 'success'}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)

    def macos_routing_checks(self):
        return [
            {'id': 1, 'name': 'ci-status', 'status': 'completed', 'conclusion': 'success',
             'app': {'slug': 'github-actions'}, 'check_suite': {'id': 100}},
            {'id': 2, 'name': 'macos', 'status': 'completed', 'conclusion': 'skipped',
             'app': {'slug': 'github-actions'}, 'check_suite': {'id': 100}},
        ]

    def run_ios_routing_case(self, checks):
        return self.run_case(workflow=True, app_workflow=True,
                             files=['Packages/iOS/CmuxMobileShellUI/Sources/MobileDisplaySettings.swift'],
                             checks=checks)

    def test_ios_only_diff_accepts_explicit_macos_skip_from_successful_ci_suite(self):
        result, merged, _ = self.run_ios_routing_case(self.macos_routing_checks())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)

    def test_macos_skip_requires_current_successful_github_actions_suite(self):
        invalid_skips = [
            {'status': 'in_progress', 'conclusion': None},
            {'conclusion': 'failure'},
            {'conclusion': 'success'},
            {'conclusion': 'neutral'},
            {'check_suite': {'id': 99}},
            {'check_suite': {}},
            {'app': {'slug': 'other-app'}},
        ]
        for invalid_skip in invalid_skips:
            with self.subTest(invalid_skip=invalid_skip):
                checks = self.macos_routing_checks()
                checks[-1].update(invalid_skip)
                result, merged, _ = self.run_ios_routing_case(checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
                self.assertIn('macOS compile admission', result.stderr)
        for replacement in ({'name': 'unrelated'}, {'conclusion': 'skipped'},
                            {'app': {'slug': 'other-app'}}, {'check_suite': {}}):
            with self.subTest(ci_status=replacement):
                checks = self.macos_routing_checks()
                checks[0].update(replacement)
                result, merged, _ = self.run_ios_routing_case(checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)

    def test_macos_skip_does_not_hide_newer_route_or_scheduled_compile(self):
        for conclusion in ('failure', 'success'):
            with self.subTest(newer_route=conclusion):
                checks = self.macos_routing_checks()
                checks.append({**checks[-1], 'id': 3, 'conclusion': conclusion})
                result, merged, _ = self.run_ios_routing_case(checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
        for status, conclusion in (('in_progress', None), ('completed', 'failure')):
            with self.subTest(compile=(status, conclusion)):
                checks = self.macos_routing_checks()
                checks.append({'id': 3, 'name': 'macos / macOS compile admission',
                               'status': status, 'conclusion': conclusion})
                result, merged, _ = self.run_ios_routing_case(checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
                self.assertIn('macOS compile admission', result.stderr)


class HelperCheckoutUpdateRegression(unittest.TestCase):
    """The symlinked helper refreshes only a clean main checkout."""

    def invoke(self, mode):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            checkout = directory / "checkout"
            updated = checkout / "scripts" / "gh-merge-green"
            updated.parent.mkdir(parents=True)
            updated.write_text(f"#!/bin/sh\nprintf updated > {directory / 'updated'}\n")
            updated.chmod(0o755)
            log = directory / "git.log"
            fake_git = directory / "git"
            fake_git.write_text(textwrap.dedent(f"""\
                #!/usr/bin/env python3
                import os, sys
                from pathlib import Path
                a = sys.argv[1:]
                log = Path(os.environ['GIT_LOG'])
                with log.open('a') as stream:
                    stream.write(' '.join(a) + '\\n')
                if a[-2:] == ['rev-parse', '--show-toplevel']:
                    print(os.environ['CHECKOUT'])
                elif a[-2:] == ['status', '--porcelain'] or a[-3:] == ['status', '--porcelain', '--untracked-files=all']:
                    if os.environ['MODE'] == 'dirty':
                        print(' M scripts/gh-merge-green')
                elif a[-2:] == ['branch', '--show-current']:
                    print('main')
                elif a[-2:] == ['rev-parse', 'refs/remotes/origin/main']:
                    print('b' * 40)
                elif a[-2:] == ['rev-parse', 'HEAD']:
                    print('a' * 40)
                elif 'merge-base' in a and '--is-ancestor' in a:
                    if os.environ['MODE'] == 'behind' and a[-2:] == ['a' * 40, 'b' * 40]:
                        sys.exit(0)
                    sys.exit(1)
                elif 'merge' in a and '--ff-only' in a:
                    print('fast-forward')
                elif 'fetch' in a:
                    pass
                else:
                    sys.exit(2)
            """))
            fake_git.chmod(0o755)
            fake_gh = directory / "gh"
            fake_gh.write_text("#!/bin/sh\nexit 2\n")
            fake_gh.chmod(0o755)
            result = run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42"],
                env={**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                     "CHECKOUT": str(checkout), "GIT_LOG": str(log), "MODE": mode,
                     "UPDATE_MARKER": str(directory / "updated")},
                capture_output=True, text=True,
            )
            marker = directory / "updated"
            diagnostics = (result, marker.exists(), marker.read_text() if marker.exists() else "", log.read_text() if log.exists() else "", result.stderr)
            return diagnostics

    def test_clean_main_checkout_fast_forwards_and_reexecutes(self):
        result, marker_exists, marker_content, log, stderr = self.invoke("behind")
        self.assertEqual(result.returncode, 0, stderr + "\n" + log)
        self.assertTrue(marker_exists, stderr + "\n" + log)
        self.assertEqual(marker_content, "updated")
        self.assertIn("fetch --no-recurse-submodules --quiet origin main", log)  # #62625: fetches skip submodule pins
        self.assertIn("merge --ff-only", log)

    def test_dirty_checkout_warns_and_does_not_update(self):
        result, marker_exists, marker_content, log, stderr = self.invoke("dirty")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(marker_exists)
        self.assertIn("checkout", stderr)
        self.assertIn("dirty", stderr)
        self.assertIn("REPAIR.md#merging", stderr)

    def test_diverged_checkout_warns_and_does_not_update(self):
        result, marker_exists, marker_content, log, stderr = self.invoke("diverged")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(marker_exists)
        self.assertIn("diverged", stderr)
        self.assertIn("REPAIR.md#merging", stderr)


class FreezeRegression(unittest.TestCase):
    """A merge refuses a PR touching a path an open merge-freeze issue freezes
    (scripts/ci/merge_freeze.py), on every base, from any host."""

    def freeze(self, number, paths, *, owner="freezer", branch=None, created_hours_ago=1, expires_in_hours=2):
        now = datetime.now(timezone.utc)
        stamp = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
        created = now - timedelta(hours=created_hours_ago)
        body = f"paths: {paths}\nexpires: {stamp(now + timedelta(hours=expires_in_hours))}\n"
        if branch:
            body += f"branch: {branch}\n"
        return {
            "number": number, "title": f"freeze {number}", "state": "open", "body": body,
            "user": {"login": owner}, "created_at": stamp(created), "labels": [{"name": "merge-freeze"}],
            "labeled_by": "maintainer", "labeler_role": "maintain", "labeled_at": stamp(created),
            "last_edited_at": None,
        }

    def ok_by(self, login):
        return [{"event": "labeled", "label": {"name": "freeze-ok"}, "actor": {"login": login}}]

    def run_with(self, directory, issues, changed_files, *, events=(), extra_args=(), issues_text=None, base="feat-cmux-next"):
        directory = Path(directory)
        issues_path = directory / "freeze-issues.json"
        issues_path.write_text(issues_text if issues_text is not None else json.dumps(issues))
        events_path = directory / "freeze-events.json"
        events_path.write_text(json.dumps(list(events)))
        ssh_log = directory / "ssh-calls"
        (directory / "ssh").write_text(f"#!/bin/sh\necho \"$*\" >> {ssh_log}\nexit 1\n")
        (directory / "ssh").chmod(0o755)
        saved = {name: os.environ.get(name) for name in ("GH_MERGE_GREEN_FREEZE_ISSUES", "GH_MERGE_GREEN_FREEZE_EVENTS")}
        os.environ.update(GH_MERGE_GREEN_FREEZE_ISSUES=str(issues_path), GH_MERGE_GREEN_FREEZE_EVENTS=str(events_path))
        try:
            marker = directory / "merged"
            result = InstalledHelperRegression.run_helper(
                self, str(directory), marker, changed_files=changed_files, extra_args=extra_args, base=base)
        finally:
            for name, value in saved.items():
                if value is None:
                    os.environ.pop(name, None)
                else:
                    os.environ[name] = value
        self.assertFalse(ssh_log.exists(), ssh_log.read_text() if ssh_log.exists() else "")
        return result, marker

    def test_a_frozen_file_refuses_the_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(7, "Packages/macOS/CmuxNext/Package.swift")],
                ("docs/README.md", "Packages/macOS/CmuxNext/Package.swift"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("frozen", result.stderr)
            self.assertIn("#7", result.stderr)
            self.assertIn("Packages/macOS/CmuxNext/Package.swift", result.stderr)

    def test_a_file_under_a_frozen_directory_refuses_the_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(8, "webviews/src/agent-session/")],
                ("webviews/src/agent-session/acpmux/ModelPicker.tsx",))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("webviews/src/agent-session/", result.stderr)

    def test_a_sibling_of_a_frozen_prefix_still_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(9, "docs/frozen/ docs/app.md")],
                ("docs/frozen-notes/a.md", "docs/app.md.orig"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_the_owners_freeze_ok_label_lets_the_merge_through(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(10, "docs/frozen/", owner="freezer")],
                ("docs/frozen/a.md",), events=self.ok_by("freezer"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_freeze_ok_from_someone_else_still_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(11, "docs/frozen/", owner="freezer")],
                ("docs/frozen/a.md",), events=self.ok_by("someone-else"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("#11", result.stderr)

    def test_a_lapsed_freeze_blocks_nothing(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(12, "docs/frozen/", created_hours_ago=80, expires_in_hours=-1)],
                ("docs/frozen/a.md",))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_a_freeze_on_another_branch_does_not_block(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(13, "docs/frozen/", branch="main")], ("docs/frozen/a.md",))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_a_main_merge_checks_freezes_too(self):
        # The WINDOW check ran only for feat-cmux-next; a freeze issue covers every base.
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(16, "docs/frozen/", branch="main")], ("docs/frozen/a.md",), base="main")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("#16", result.stderr)

    def test_test_mode_without_freeze_fixtures_refuses(self):
        # GH_MERGE_GREEN_TEST left set in a real shell must not read as "no freezes".
        for name in ("GH_MERGE_GREEN_FREEZE_ISSUES", "GH_MERGE_GREEN_FREEZE_EVENTS"):
            with self.subTest(unset=name), tempfile.TemporaryDirectory() as directory:
                saved = os.environ.pop(name)
                try:
                    marker = Path(directory) / "merged"
                    result = InstalledHelperRegression.run_helper(self, directory, marker)
                finally:
                    os.environ[name] = saved
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("freeze state unknown", result.stderr)

    def test_override_does_not_lift_a_freeze(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(14, "Packages/macOS/CmuxNext/Package.swift")],
                ("Packages/macOS/CmuxNext/Package.swift",),
                extra_args=("--override", "the red check is a known base failure on this exact head"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())

    def test_an_unreadable_freeze_state_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(directory, None, ("docs/README.md",), issues_text="{not json")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("freeze state unknown", result.stderr)


class RetiredTokenRegression(unittest.TestCase):
    """--freeze-token and --window-token belonged to the WINDOW file on
    cmux-lawrence. They warn and are ignored, so old callers keep working, and
    no merge reaches cmux-lawrence over ssh or mails a RELEASE."""

    def test_retired_tokens_warn_and_merge_without_ssh(self):
        for flag in ("--freeze-token", "--window-token"):
            with self.subTest(flag=flag), tempfile.TemporaryDirectory() as directory:
                result, marker = FreezeRegression.run_with(
                    self, directory, [], ("docs/README.md",), extra_args=(flag, "c0dec0de1234"))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertIn(f"{flag} is retired", result.stderr)
                self.assertNotIn("RELEASE", result.stderr)

    def test_a_retired_token_does_not_lift_a_freeze(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = FreezeRegression.run_with(
                self, directory, [FreezeRegression.freeze(self, 15, "docs/frozen/")], ("docs/frozen/a.md",),
                extra_args=("--freeze-token", "d0c5d0c5"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("#15", result.stderr)

    def test_a_token_flag_without_a_value_still_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            gh = Path(directory) / "gh"
            gh.write_text("#!/bin/sh\nexit 2\n")
            gh.chmod(0o755)
            result = run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--window-token"],
                env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"},
                capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())


class MergedHeadChecksRegression(unittest.TestCase):
    """Before a feat-cmux-next merge, the merged head passes the Swift god-file
    check (CmuxNext changes) and vp check (webviews changes), run with the base
    branch's copy of the god-file script and baseline."""

    GODFILES = (
        "#!/usr/bin/env bash\n"
        "# fixture: fails on a GOD marker in the merged package; logs its arguments\n"
        "printf '%s\\n' \"$*\" >> \"$CHECK_LOG\"\n"
        "dir=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n"
        "grep -q base-baseline \"$dir/godfile-baseline.tsv\" || { echo 'not the base baseline'; exit 3; }\n"
        "pkg=\"${@: -1}\"\n"
        "if [ -e \"$pkg/Sources/GOD.swift\" ]; then echo 'god type: Example spans 1013 lines'; exit 1; fi\n"
    )
    SCOPED_GODFILES = (
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        "printf '%s\\n' \"$*\" >> \"$CHECK_LOG\"\n"
        "dir=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n"
        "grep -q base-baseline \"$dir/godfile-baseline.tsv\"\n"
        "pkg=\"${@: -1}\"\n"
        "files=()\n"
        "while (($#)); do\n"
        "  if [[ $1 == --file ]]; then files+=(\"$2\"); shift 2; else shift; fi\n"
        "done\n"
        "[[ ${#files[@]} -gt 0 ]] || { echo 'unscoped scan'; exit 1; }\n"
        "for file in \"${files[@]}\"; do\n"
        "  [[ -f \"$pkg/${file#Packages/macOS/CmuxNext/}\" ]] || { echo \"missing $file\"; exit 1; }\n"
        "done\n"
        "module=\"${files[0]#Packages/macOS/CmuxNext/Sources/}\"\n"
        "module=\"${module%%/*}\"\n"
        "if [[ -e \"$pkg/Sources/$module/Feature.swift\" && -e \"$pkg/Sources/$module/Feature+Extra.swift\" ]]; then\n"
        "  echo 'god type: Feature spans 1013 lines'; exit 1\n"
        "fi\n"
    )

    def git(self, *args, cwd):
        return run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()

    def fixture(self, directory, pr_files, *, pr_script=None, base_files=None, base_script=None):
        directory = Path(directory)
        origin = directory / "origin.git"
        work = directory / "work"
        git_fixture_env.init_repo(origin, "--bare", cwd=directory)
        self.git("init", "-q", "-b", "feat-cmux-next", str(work), cwd=directory)
        for args in (("config", "user.email", "t@example.invalid"), ("config", "user.name", "t")):
            self.git(*args, cwd=work)
        scripts = work / "scripts/cmux-next"
        scripts.mkdir(parents=True)
        (scripts / "check-no-godfiles.sh").write_text(base_script or self.GODFILES)
        (scripts / "check-no-godfiles.sh").chmod(0o755)
        (scripts / "godfile-baseline.tsv").write_text("base-baseline\n")
        (work / "Packages/macOS/CmuxNext").mkdir(parents=True)
        (work / "Packages/macOS/CmuxNext/Package.swift").write_text("// package\n")
        (work / "webviews").mkdir()
        (work / "webviews/package.json").write_text("{}\n")
        for path, text in (base_files or {}).items():
            (work / path).parent.mkdir(parents=True, exist_ok=True)
            (work / path).write_text(text)
        self.git("add", "-A", cwd=work)
        self.git("commit", "-qm", "base", cwd=work)
        self.git("remote", "add", "origin", str(origin), cwd=work)
        self.git("push", "-q", "origin", "feat-cmux-next", cwd=work)
        self.git("checkout", "-qb", "pr", cwd=work)
        for path, text in pr_files.items():
            (work / path).parent.mkdir(parents=True, exist_ok=True)
            (work / path).write_text(text)
        if pr_script is not None:
            (scripts / "check-no-godfiles.sh").write_text(pr_script)
            (scripts / "godfile-baseline.tsv").write_text("pr-raised-baseline\n")
        self.git("add", "-A", cwd=work)
        self.git("commit", "-qm", "pr", cwd=work)
        head = self.git("rev-parse", "HEAD", cwd=work)
        self.git("push", "-q", "origin", f"{head}:refs/pull/42/head", cwd=work)
        self.git("checkout", "-q", "feat-cmux-next", cwd=work)
        bun = directory / "bin/bun"
        bun.parent.mkdir()
        bun.write_text(
            "#!/bin/sh\n"
            "printf 'bun %s\\n' \"$*\" >> \"$CHECK_LOG\"\n"
            "if [ \"$1 $2 $3\" = 'x vp check' ] && [ -f vite.config.ts ] && [ ! -f ../config/vite-plus/check.ts ]; then\n"
            "  echo \"[UNRESOLVED_IMPORT] Could not resolve '../config/vite-plus/check' in $PWD/vite.config.ts\"; exit 1\n"
            "fi\n"
            "if [ \"$1 $2 $3\" = 'x vp check' ] && ls BAD*.tsx >/dev/null 2>&1; then echo 'error: Formatting issues found'; for f in BAD*.tsx; do echo \"$PWD/$f\"; done; exit 1; fi\n"
        )
        bun.chmod(0o755)
        return work, head, directory / "bin"

    def run_merge(self, directory, pr_files, *, fork=False, trust_head=False, extra_args=(), changed_files=None,
                  policy_status=0, policy_payload=None, check_conclusion="success",
                  cmux_next_runs=(("completed", "success", 1),), api_routes=(), **kwargs):
        global HEAD
        work, head, bin_dir = self.fixture(directory, pr_files, **kwargs)
        Path(directory, "pr-head").write_text(head)
        log = Path(directory) / "checks.log"
        log.touch()
        workspace = Path(directory) / "workspace"
        policy = workspace / "tools/host_policy.py"
        policy.parent.mkdir(parents=True)
        if policy_status is not None:
            if policy_payload is None:
                policy_payload = json.dumps({
                    "host": "fixture",
                    "policy": {0: "heavy-ok", 3: "no-build", 4: "unknown"}.get(policy_status, "error"),
                    "reason": f"fixture host policy status {policy_status}",
                })
            policy.write_text(
                "import sys\n"
                "assert sys.argv[1:] == ['heavy-local-ok', '--json']\n"
                f"print({policy_payload!r})\n"
                + ("import os, signal; os.kill(os.getpid(), signal.SIGTERM)\n" if policy_status == -15
                   else f"sys.exit({policy_status})\n")
            )
        saved = HEAD, os.environ.get("GH_MERGE_GREEN_REPO_DIR"), os.environ["PATH"], os.environ.get("CHECK_LOG"), os.environ.get("LEO_WORKSPACE"), os.environ.get("GH_MERGE_GREEN_CMUX_CI"), os.environ.get("GH_MERGE_GREEN_MERGED_COMPILE")
        HEAD = head
        os.environ.update(
            # No fleet client unless the test gives one (run_with_fleet): the PATH below keeps the host's, and on a
            # machine with cmux-ci installed the gate compiled against this fixture's GitHub and refused as stale.
            GH_MERGE_GREEN_CMUX_CI=saved[5] or str(Path(directory) / "no-cmux-ci"),
            # With no client the merged compile gate has no verdict, which is no merge (cmux#76836): a test of the
            # other checks turns the gate off unless it names a client or sets the switch itself.
            GH_MERGE_GREEN_MERGED_COMPILE=saved[6] or ("1" if saved[5] else "0"),
            GH_MERGE_GREEN_REPO_DIR=str(work),
            CHECK_LOG=str(log),
            LEO_WORKSPACE=str(workspace),
            PATH=f"{directory}{os.pathsep}{bin_dir}{os.pathsep}{os.environ['PATH']}",
        )
        try:
            marker = Path(directory) / "merged"
            result = InstalledHelperRegression.run_helper(
                self, directory, marker, changed_files=tuple(changed_files or pr_files), is_cross_repository=fork,
                check_conclusion=check_conclusion, cmux_next_runs=cmux_next_runs,
                api_routes=api_routes(head) if callable(api_routes) else api_routes,
                extra_args=((*extra_args, "--trust-fork-head", head) if trust_head else extra_args))
        finally:
            HEAD = saved[0]
            os.environ["PATH"] = saved[2]
            for name, value in (("GH_MERGE_GREEN_REPO_DIR", saved[1]), ("CHECK_LOG", saved[3]), ("LEO_WORKSPACE", saved[4]),
                                ("GH_MERGE_GREEN_CMUX_CI", saved[5]), ("GH_MERGE_GREEN_MERGED_COMPILE", saved[6])):
                if value is None:
                    os.environ.pop(name, None)
                else:
                    os.environ[name] = value
        return result, marker, log.read_text()

    def test_fork_without_head_trust_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, fork=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertEqual(log, "")
            self.assertIn("--trust-fork-head", result.stderr)

    def test_reviewed_fork_runs_merged_checks_and_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, fork=True, trust_head=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--only swift --base", log)
            events = (Path(directory) / "events").read_text().splitlines()
            self.assertLess(events.index("comment"), events.index("merge"))
            merge_args = (Path(directory) / "merge-args").read_text()
            expected_head = (Path(directory) / "pr-head").read_text()
            self.assertIn(f"--match-head-commit {expected_head}", merge_args)

    def test_reviewed_fork_cannot_replace_base_guard(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"}, fork=True, trust_head=True,
                pr_script="#!/usr/bin/env bash\nexit 0\n")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertIn("--only swift --base", log)

    def test_stale_fork_trust_refuses_before_executing_checks(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, fork=True,
                extra_args=("--trust-fork-head", "f" * 40))
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(marker.exists())
            self.assertEqual(log, "")
            self.assertIn("reviewed fork head", result.stderr)

    def test_a_merged_head_that_grows_a_god_type_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god", result.stderr)
            self.assertIn("--only swift --base", log)

    def test_a_clean_swift_change_merges_after_the_god_file_check(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--only swift --base", log)
            self.assertIn("--file Packages/macOS/CmuxNext/Sources/A.swift", log)
            self.assertNotIn("bun", log)

    # cmux#73303 (2026-12-03): its head compiled on its own base and its checks were green, but GitHub's merge commit
    # with the tip (#73209 had just merged) did not compile: two `pick` parameters in CloudMoveCore. The fleet's
    # `cmux-ci compile-check --ref 5777c33f --app --release` (job 58a54568b2688d1d36de24ef) printed FLEET_73303.
    MERGE_73303 = "5777c33fef968beb96a600b754bdc869508e6a8f"
    TIP_73303 = "f920bcf9fa4df3d5d1306f6811ba27a9a751549b"
    CLOUD_MOVE_CORE = "Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift"
    FLEET_73303 = (
        "compile check app: failed (91 s)\n"
        "compile check cmux-tui: passed (282 s)\n"
        "compile check errors (3):\n"
        "  [app] error: emit-module command failed with exit code 1 (use -v to see invocation)\n"
        "  [app] Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift:141:50: error: invalid redeclaration of 'pick'\n"
        "  [app] Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift:149:18: error: cannot assign value of type 'CloudWorkPick?' to type 'CloudChatSize?'\n")

    def merge_commit_routes(self, head):
        return (
            ("pulls/42( |$)", {"number": 42, "head": {"sha": head}, "merge_commit_sha": self.MERGE_73303, "mergeable": True}),
            ("branches/feat-cmux-next( |$)", {"commit": {"sha": self.TIP_73303}}),
            (f"commits/{self.MERGE_73303}( |$)", {"parents": [{"sha": self.TIP_73303}, {"sha": head}]}),
        )

    def run_with_fleet(self, directory, script):
        fleet = Path(directory) / "fake-cmux-ci"
        fleet.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FLEET_LOG\"\n" + script)
        fleet.chmod(0o755)
        saved = {k: os.environ.get(k) for k in ("GH_MERGE_GREEN_CMUX_CI", "FLEET_LOG")}
        os.environ.update(GH_MERGE_GREEN_CMUX_CI=str(fleet), FLEET_LOG=str(Path(directory) / "fleet.log"))
        Path(directory, "fleet.log").touch()
        try:
            result, marker, _ = self.run_merge(directory, {self.CLOUD_MOVE_CORE: "struct CloudMoveCore {}\n"},
                                               api_routes=self.merge_commit_routes)
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        return result, marker, Path(directory, "fleet.log").read_text()

    def test_cmux_73303_a_merge_commit_that_does_not_compile_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, fleet = self.run_with_fleet(
                directory, "case \"$*\" in *--app*) printf '%s' " + shlex.quote(self.FLEET_73303) + "; exit 1;; esac\n")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("invalid redeclaration of 'pick'", result.stderr)
            self.assertIn(f"merge commit {self.MERGE_73303[:12]}", result.stderr)
            self.assertIn(f"--ref {self.MERGE_73303}", fleet)

    def test_a_merge_commit_that_compiles_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, fleet = self.run_with_fleet(directory, "printf 'compile check app: passed (80 s)\\n'\n")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn(f"--ref {self.MERGE_73303} --app", fleet)
            self.assertIn("--recipe-version 2", fleet)
            # the Debug and the Release app, side by side
            self.assertIn(f"--ref {self.MERGE_73303} --app --package CmuxNext", fleet)
            self.assertIn(f"--ref {self.MERGE_73303} --app --release --recipe-version 2", fleet)

    def test_a_fleet_with_no_verdict_after_the_retries_does_not_merge(self):
        # cmux#76452, #76597, #76603 (2026-12-07): the gate gave no verdict (exit 75), the lander warned and merged,
        # and each agent added an override. The gate retries itself now; no verdict after that is no merge.
        with tempfile.TemporaryDirectory() as directory:
            saved = os.environ.get("MERGED_COMPILE_NO_VERDICT_BACKOFF_S")
            os.environ["MERGED_COMPILE_NO_VERDICT_BACKOFF_S"] = "0"
            try:
                result, marker, fleet = self.run_with_fleet(directory, "echo 'controller unreachable'; exit 2\n")
            finally:
                if saved is None:
                    os.environ.pop("MERGED_COMPILE_NO_VERDICT_BACKOFF_S", None)
                else:
                    os.environ["MERGED_COMPILE_NO_VERDICT_BACKOFF_S"] = saved
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("merge commit of", result.stderr)
            self.assertIn("was not compiled", result.stderr)
            # both legs ran (the gate's own retries, manaflow-ai/cmux-infra, run them again before the 75)
            self.assertGreaterEqual(len(fleet.strip().splitlines()), 2, fleet)

    def test_a_lander_with_no_fleet_client_does_not_merge_a_compile_change(self):
        with tempfile.TemporaryDirectory() as directory:
            os.environ["GH_MERGE_GREEN_MERGED_COMPILE"] = "1"
            try:
                result, marker, _ = self.run_merge(directory, {self.CLOUD_MOVE_CORE: "struct CloudMoveCore {}\n"},
                                                   api_routes=self.merge_commit_routes)
            finally:
                os.environ.pop("GH_MERGE_GREEN_MERGED_COMPILE", None)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("this lander has no cmux-ci client", result.stderr)
            self.assertIn("GH_MERGE_GREEN_CMUX_CI", result.stderr)

    def test_a_test_only_swift_change_uses_a_scoped_file(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory,
                {"Packages/macOS/CmuxNext/Tests/Only.swift": "struct Only {}\n"},
                base_script=self.SCOPED_GODFILES,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--file Packages/macOS/CmuxNext/Tests/Only.swift", log)

    def test_changed_source_and_same_module_extension_are_checked_together(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory,
                {
                    "Packages/macOS/CmuxNext/Sources/Feature/Feature.swift": "struct Feature {}\n",
                    "Packages/macOS/CmuxNext/Sources/Feature/Feature+Extra.swift": "extension Feature {}\n",
                },
                base_script=self.SCOPED_GODFILES,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god type", result.stderr)
            self.assertIn("--file Packages/macOS/CmuxNext/Sources/Feature/Feature.swift", log)

    def test_unrelated_modules_are_not_scanned(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory,
                {"Packages/macOS/CmuxNext/Sources/Feature/Feature.swift": "struct Feature {}\n"},
                base_files={"Packages/macOS/CmuxNext/Sources/Other/GOD": "x\n"},
                base_script=self.SCOPED_GODFILES,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--file Packages/macOS/CmuxNext/Sources/Feature/Feature.swift", log)

    def test_missing_or_renamed_swift_path_refuses_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory,
                {"Packages/macOS/CmuxNext/Sources/Feature/Renamed.swift": "struct Renamed {}\n"},
                changed_files=("Packages/macOS/CmuxNext/Sources/Feature/Original.swift",),
                base_script=self.SCOPED_GODFILES,
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("missing from the merged head", result.stderr)
            self.assertEqual(log, "")

    def test_the_base_copy_of_the_god_file_script_runs(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"}, pr_script="#!/usr/bin/env bash\nexit 0\n")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())

    def test_a_webviews_change_that_fails_vp_check_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"webviews/BAD.tsx": "x\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("vp check", result.stderr)
            self.assertIn("bun install --frozen-lockfile --ignore-scripts", log)

    def test_a_vp_check_red_already_on_the_base_does_not_block(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"webviews/Good.tsx": "x\n"}, base_files={"webviews/BAD.tsx": "x\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("base", result.stderr)

    def test_a_new_vp_check_failure_on_a_red_base_still_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"webviews/BAD2.tsx": "x\n"}, base_files={"webviews/BAD.tsx": "x\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("BAD2.tsx", result.stderr)

    def test_vp_check_sees_the_shared_config_outside_webviews(self):
        # webviews/vite.config.ts imports ../config/vite-plus/check; without it
        # in the materialized tree vp check fails for every webviews PR.
        shared = {
            "webviews/vite.config.ts": "import { cmuxCheckConfig } from '../config/vite-plus/check';\n",
            "config/vite-plus/check.ts": "export const cmuxCheckConfig = {};\n",
        }
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"webviews/Good.tsx": "x\n"}, base_files=shared)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("bun x vp check", log)

    def test_a_clean_webviews_change_merges_after_vp_check(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"webviews/Good.tsx": "x\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("bun x vp check", log)
            self.assertNotIn("--only swift", log)

    def test_host_policy_skip_never_starts_bun_and_records_exact_tree(self):
        for policy_status in (3, 4, None):
            with self.subTest(policy_status=policy_status), tempfile.TemporaryDirectory() as directory:
                result, marker, log = self.run_merge(
                    directory, {"webviews/BAD.tsx": "x\n"}, policy_status=policy_status)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertNotIn("bun", log)
                self.assertIn("skipped merged-head web check", result.stderr)
                work = Path(directory) / "work"
                tree = self.git("rev-parse", "refs/gh-merge-green/head^{tree}", cwd=work)
                self.assertIn(tree, result.stderr)
                self.assertIn("not checked", result.stderr)
                if policy_status is not None:
                    self.assertIn(f"fixture host policy status {policy_status}", result.stderr)
                else:
                    self.assertIn("missing", result.stderr)

    def test_host_policy_error_or_crash_skips_without_starting_bun(self):
        for policy_status in (1, 2, 77, -15):
            with self.subTest(policy_status=policy_status), tempfile.TemporaryDirectory() as directory:
                result, marker, log = self.run_merge(
                    directory, {"webviews/BAD.tsx": "x\n"}, policy_status=policy_status)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertNotIn("bun", log)
                self.assertIn("skipped merged-head web check", result.stderr)
                self.assertIn("not checked", result.stderr)

    def test_malformed_host_policy_skips_without_starting_bun(self):
        for policy_status, payload in ((0, "not json"), (3, "not json"),
                                       (0, '{"host":"fixture","policy":"no-build","reason":"denied"}'),
                                       (0, '{} {"host":"fixture","policy":"heavy-ok","reason":"allowed"}')):
            with self.subTest(status=policy_status, payload=payload), tempfile.TemporaryDirectory() as directory:
                result, marker, log = self.run_merge(
                    directory, {"webviews/BAD.tsx": "x\n"},
                    policy_status=policy_status, policy_payload=payload)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertNotIn("bun", log)
                self.assertIn("skipped merged-head web check", result.stderr)
                self.assertIn("not checked", result.stderr)

    def test_host_policy_skip_preserves_swift_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"webviews/Good.tsx": "x\n", "Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"},
                policy_status=3)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("--only swift --base", log)
            self.assertNotIn("bun", log)

    def test_host_policy_skip_preserves_github_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"webviews/Good.tsx": "x\n"}, policy_status=3,
                cmux_next_runs=(("completed", "failure", 1),))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertNotIn("bun", log)


class GhMergeGreenRestFallbackTests(unittest.TestCase):
    """Exercise only the quota-triggered REST escape hatch."""

    def run_rest_fixture(
        self,
        *,
        merge_args=(),
        metadata_error="API rate limit already exceeded",
        merge_error="API rate limit already exceeded",
        metadata_quota=True,
        merge_quota=True,
        fork=False,
        rest_merge_error=False,
    ):
        helper = ROOT / "scripts" / "gh-merge-green"
        head_repo = "fork/repo" if fork else "example/repo"
        with tempfile.TemporaryDirectory(prefix="gh-merge-green-rest-") as directory:
            root = Path(directory)
            log = root / "gh.log"
            fake_gh = root / "gh"
            fake_gh.write_text(
                textwrap.dedent(
                    f"""\
                    #!/bin/sh
                    set -eu
                    printf '%s\\n' "$*" >> "$GH_FAKE_LOG"
                    if [ "$1" = pr ] && [ "$2" = view ]; then
                      if [ "{int(metadata_quota)}" = 1 ]; then
                        echo "GraphQL: {metadata_error}" >&2
                        exit 1
                      fi
                      printf '{{"headRefOid":"{HEAD}","baseRefName":"main","labels":[],"isCrossRepository":{str(fork).lower()}}}\\n'
                      exit 0
                    fi
                    if [ "$1" = pr ] && [ "$2" = merge ]; then
                      if [ "{int(merge_quota)}" = 1 ]; then
                        echo "GraphQL: {merge_error}" >&2
                        exit 1
                      fi
                      printf 'merged via graphql\\n'
                      exit 0
                    fi
                    if [ "$1" = pr ] && [ "$2" = comment ]; then
                      exit 0
                    fi
                    if [ "$1" = api ]; then
                      path=""
                      for arg in "$@"; do
                        case "$arg" in
                          repos/*) path="$arg"; break ;;
                        esac
                      done
                      case "$path" in
                        repos/example/repo/pulls/123)
                          cat <<'JSON'
                    {{"number":123,"state":"open","head":{{"sha":"{HEAD}","repo":{{"full_name":"{head_repo}"}}}},"base":{{"ref":"main","repo":{{"full_name":"example/repo"}}}},"labels":[]}}
                    JSON
                          ;;
                        repos/example/repo/contents/*)
                          printf 'HTTP/1.1 404 Not Found\\n'
                          exit 1
                          ;;
                        repos/example/repo/commits/*/check-runs*)
                          printf '{{"check_runs":[{{"id":1,"name":"ci-status","status":"completed","conclusion":"success","app":{{"slug":"github-actions"}}}}]}}\\n'
                          ;;
                        repos/example/repo/commits/*/statuses*)
                          printf '[]\\n'
                          ;;
                        repos/example/repo/pulls/123/files*)
                          printf '[]\\n'
                          ;;
                        repos/example/repo/pulls/123/merge)
                          if [ "{int(rest_merge_error)}" = 1 ]; then
                            echo 'REST merge unavailable' >&2
                            exit 1
                          fi
                          printf '{{"sha":"merge-commit","merged":true,"message":"Pull Request successfully merged"}}\\n'
                          ;;
                        *)
                          echo "unexpected REST path: $path" >&2
                          exit 2
                          ;;
                      esac
                      exit 0
                    fi
                    echo "unexpected gh invocation: $*" >&2
                    exit 2
                    """
                ),
                encoding="utf-8",
            )
            fake_gh.chmod(0o755)
            env = os.environ.copy()
            env.update({
                "PATH": f"{root}:{env['PATH']}",
                "GH_FAKE_LOG": str(log),
                "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1",
                "GH_MERGE_GREEN_TEST": "1",
            })
            result = run(
                [str(helper), "example/repo#123", *merge_args],
                cwd=ROOT,
                env=env,
                text=True,
                capture_output=True,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result, calls

    def test_quota_error_uses_rest_for_metadata_and_merge_at_exact_head(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any("repos/example/repo/pulls/123" in call for call in calls))
        self.assertTrue(any("repos/example/repo/pulls/123/merge" in call for call in calls))
        self.assertTrue(any("sha=" + HEAD in call for call in calls))
        self.assertTrue(any("merge_method=squash" in call for call in calls))

    def test_quota_error_with_unsupported_merge_flag_fails_closed(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash", "--delete-branch"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unsupported", result.stderr.lower())
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_quota_error_with_wrong_explicit_head_fails_closed(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--squash", "--match-head-commit", "b" * 40)
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unsupported", result.stderr.lower())
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_quota_error_with_rest_failure_refuses_without_claiming_merge(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",), rest_merge_error=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rest merge failed", result.stderr.lower())
        self.assertTrue(any("pulls/123/merge" in call for call in calls))

    def test_rest_fork_metadata_accepts_explicit_exact_head_trust(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--trust-fork-head", HEAD, "--squash"), fork=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any("pulls/123" in call for call in calls))
        self.assertTrue(any("pr comment" in call for call in calls))

    def test_successful_graphql_merge_keeps_standard_merge_flags(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--merge",), metadata_quota=False, merge_quota=False
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any(call.startswith("pr merge") and "--merge" in call for call in calls))
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_non_quota_graphql_error_does_not_fallback_to_rest(self):
        result, calls = self.run_rest_fixture(metadata_error="transport unavailable")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("pulls/123" in call for call in calls if call.startswith("api ")))

    def test_remaining_zero_text_alone_does_not_trigger_rest_fallback(self):
        result, calls = self.run_rest_fixture(metadata_error="query failed with remaining=0")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("pulls/123" in call for call in calls if call.startswith("api ")))



def _available_cpus_gh_merge_green():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool_gh_merge_green(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all tests finished


def _run_one_gh_merge_green_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_gh_merge_green():
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    if not work:
        return 0

    workers = min(len(work), min(_available_cpus_gh_merge_green(), 8))
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    with _managed_fork_pool_gh_merge_green(workers) as pool:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_gh_merge_green_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

    elapsed = time.perf_counter() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        len(sys.argv) == 1
        and os.environ.get("TEST_GH_MERGE_GREEN_SERIAL") != "1"
        and _available_cpus_gh_merge_green() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_gh_merge_green())
    unittest.main()
