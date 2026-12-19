"""Fix-forward merging requires actual builds and same-base test evidence."""
import contextlib
import copy
import io
from datetime import datetime, timedelta, timezone
import json
import re
import importlib.util
from pathlib import Path
import unittest
from unittest import mock
import shutil
import signal
import subprocess
import tempfile
import time
import os
import shlex
import sys
import textwrap

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("merge_green", ROOT / "scripts/ci/main_fix_evidence.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
# No helper run reaches the real repository: merged-head checks use a fixture clone.
os.environ["GH_MERGE_GREEN_REPO_DIR"] = os.path.join(tempfile.gettempdir(), "gh-merge-green-no-repo")
# Nor does the no-API read (merge_check_paths.py public-read): the fixtures' workflows and check paths answer.
os.environ["GH_MERGE_GREEN_PUBLIC_READ"] = "0"
# Under GH_MERGE_GREEN_TEST the freeze check reads GH_MERGE_GREEN_FREEZE_ISSUES and
# GH_MERGE_GREEN_FREEZE_EVENTS, never the repository's issues. Every run gets empty
# fixtures (no freezes); a test run without them refuses.
_NO_FREEZES = tempfile.NamedTemporaryFile("w", suffix="-freezes.json", delete=False)
_NO_FREEZES.write("[]")
_NO_FREEZES.close()
os.environ["GH_MERGE_GREEN_FREEZE_ISSUES"] = _NO_FREEZES.name
os.environ["GH_MERGE_GREEN_FREEZE_EVENTS"] = _NO_FREEZES.name
os.environ["GH_MERGE_GREEN_TEST"] = "1"
# gh-merge-green merges only through `cmux-gh land OWNER/REPO#N --sha HEAD` (GH_MERGE_GREEN_LANDER; on a host, the
# cmux-gh on PATH). No helper run reaches the real land: this stand-in makes the land's merge as each fixture's fake gh
# answers it, marked GH_MERGE_VIA_LAND=1 so a fixture can tell it from a direct `gh pr merge`.
_LANDER_DIR = tempfile.mkdtemp(prefix="gh-merge-green-lander-")
_LANDER = os.path.join(_LANDER_DIR, "cmux-gh-land")
with open(_LANDER, "w", encoding="utf-8") as _handle:
    _handle.write("#!/bin/sh\n"
                  "[ \"$1\" = land ] || exit 1\n"
                  "ref=$2; [ \"$3\" = --sha ] || exit 2\n"
                  "GH_MERGE_VIA_LAND=1 exec gh pr merge \"${ref##*#}\" --repo \"${ref%#*}\" --match-head-commit \"$4\" --squash\n")
os.chmod(_LANDER, 0o755)
os.environ["GH_MERGE_GREEN_LANDER"] = _LANDER
HEAD = "a" * 40
# Under GH_MERGE_GREEN_TEST the review receipt check reads GH_MERGE_GREEN_REVIEWS, never the
# pull request. Every run gets an independent review's SHIP receipt on HEAD unless a test
# passes its own; a test run without the fixture refuses.


def reviews_fixture(*comments, head=HEAD):
    """A pull request read for scripts/ci/review_receipt.py: comments are (body, createdAt)."""
    handle = tempfile.NamedTemporaryFile("w", suffix="-reviews.json", delete=False)
    json.dump({"headRefOid": head, "reviews": {"nodes": []}, "comments": {"nodes": [
        {"createdAt": at, "body": body, "authorAssociation": "MEMBER", "author": {"__typename": "User", "login": "teamleaderleo"}}
        for body, at in comments]}}, handle)
    handle.close()
    return handle.name


SHIP_RECEIPT = f"Review (subagent, correctness first): SHIP at {HEAD}"
os.environ["GH_MERGE_GREEN_REVIEWS"] = reviews_fixture((SHIP_RECEIPT, "2026-10-21T05:00:00Z"))
MERGED_SHA = "d" * 40
BASE = "b" * 40
ANCESTOR = "c" * 40
NAMES = ("cmux-next Release compile (Xcode 26)", "cmux app scheme compile (Debug)", "cmux-next swift test")
BUILD_STEPS = ("Release compile", "Compile the cmux scheme", "Build package and tests")
TEST_STEP = "Run WebKit driver package tests"
ISSUE = "✘ Test fragmentNavigation() recorded an issue at NavigationEdgeTests.swift:18:6: Caught error: Timeout waiting for load"
SUMMARY = "✘ Test run with 15 tests in 2 suites failed after 5.731 seconds with 1 issue."


# A base copy of scripts/ci/merge-fast-gate-protected-paths.txt: gh-merge-green must not read it.
PROTECTED_PATHS = "# comment\n.github/workflows/\nscripts/ci/\nscripts/gh-merge-green\n"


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
jobs:
  path_route:
    name: cmux-next path routing
  checks:
    name: cmux-next checks (god files, concurrency, crash safety, l10n)
  swift-canary:
    name: cmux-next Swift canary
  fast-tier:
    name: cmux-next fast tier
  swift-test:
    name: cmux-next swift test
  release-compile:
    name: cmux-next Release compile (Xcode 26)
  cmux-scheme-compile:
    name: ${{ inputs.dev_daily == true && 'cmux NEXT DEV Release compile' || 'cmux app scheme compile (Debug)' }}
"""
RATE_LIMITED = "<rate limited>"
CI_WORKFLOW = """name: CI
jobs:
  changes:
    runs-on: ubuntu-latest
  web:
    uses: ./.github/workflows/ci-web.yml
"""
CI_WEB_WORKFLOW = """name: Web
jobs:
  react-apps-check:
    runs-on: ubuntu-latest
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


class ScriptSyntaxRegression(unittest.TestCase):
    def test_gh_merge_green_parses(self):
        # 2026-12-13: three merges died on "syntax error near unexpected token `('" from an edited gh-merge-green;
        # no test parsed the script, so a broken copy could ship. bash -n reads it without running it.
        result = subprocess.run(["bash", "-n", str(ROOT / "scripts/gh-merge-green")], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)


class MainFixEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.gh = FakeGitHub()

    def validate(self):
        return module.validate("manaflow-ai/cmux", 42, self.gh)

    def test_a_rate_limited_main_fix_exits_3(self):
        class Limited:
            def json(self, route, *, paginate=False):
                raise module.RateLimited("GitHub rate-limited `gh api`; core 0 of 5000 left")
        original = module.GitHub
        module.GitHub = Limited
        try:
            with contextlib.redirect_stderr(io.StringIO()) as err:
                status = module.main(["manaflow-ai/cmux#42", "--check-only"])
        finally:
            module.GitHub = original
        self.assertEqual(status, 3)
        self.assertIn("rate-limited:", err.getvalue())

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
                result = subprocess.run(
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
            result = subprocess.run(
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

    def run_helper(self, directory, marker, *, check_name="ci-status", check_conclusion="success", extra_checks=(), extra_args=(), event_log=None, labels=(), cmux_next_runs=(("completed", "success", 1),), changed_files=("docs/README.md",), cmux_next_workflow=None, is_cross_repository=False, pr_fields=None, base="feat-cmux-next", full=True, rollup=(), rollup_head=HEAD, excuse=None, files_rest_fails=False, rollup_base=None, base_after=None, base_workflow=None, protected_paths=PROTECTED_PATHS, rollup_files_limit=None, terminate_after=None, terminate_when_gate_waits=False, rate_limit=None, check_paths=None, fast_gates_base=None, fast_gates_after=None, tip_sha=None, compare=None, reviews=None, reviews_final=None, fast_gates_runs=None, tip_shas=None, tip_reads=None, dispatch_run_ids=True, status_reads=None, mergeable_reads=None, helper_script=None, checks_after=None, ref_args=("manaflow-ai/cmux#42",), waiter_exit=0, check_paths_exit=None):
        """full=True keeps a feat-cmux-next merge on the full gate (--full) these
        tests were written for; full=False runs the default fast gate, whose
        `gh pr view --json statusCheckRollup` read returns rollup. excuse=(status, output)
        stands in for scripts/ci/base_red_excuse.py through a python3 on PATH."""
        gh = Path(directory) / "gh"
        # check_paths_exit=(status, stderr) stands in for scripts/ci/merge_check_paths.py the same way.
        if excuse is not None or check_paths_exit is not None:
            python = Path(directory) / "python3"
            cases = ""
            if excuse is not None:
                cases += "*/base_red_excuse.py) printf '%s\\n' " + shlex.quote(excuse[1]) + "; exit " + str(int(excuse[0])) + ";; "
            if check_paths_exit is not None:
                cases += ("*/merge_check_paths.py) printf '%s\\n' " + shlex.quote(check_paths_exit[1]) + " >&2; exit "
                          + str(int(check_paths_exit[0])) + ";; ")
            python.write_text(
                "#!/bin/sh\n"
                "case \"$1\" in " + cases + "esac\n"
                "exec " + shlex.quote(sys.executable) + " \"$@\"\n")
            python.chmod(0o755)
        if full:
            extra_args = ("--full", *extra_args)
        # A rollup entry is (name, status, conclusion[, startedAt[, workflowName]]).
        rollup_payload = shlex.quote(json.dumps({"headRefOid": rollup_head, "baseRefName": rollup_base or base, "files": [{"path": f} for f in changed_files[:rollup_files_limit]], "statusCheckRollup": [
            {"__typename": "CheckRun", "name": entry[0], "status": entry[1].upper(), "conclusion": entry[2].upper(),
             **({"startedAt": entry[3]} if len(entry) > 3 else {}), **({"workflowName": entry[4]} if len(entry) > 4 else {})}
            for entry in rollup]}))
        checks = [{"id": 1, "name": check_name, "status": "completed", "conclusion": check_conclusion}]
        checks.extend(
            {"id": index + 2, "name": name, "status": status, "conclusion": conclusion}
            for index, (name, status, conclusion) in enumerate(extra_checks)
        )
        check_payload = shlex.quote(json.dumps([{"check_runs": checks}]))
        # checks_after: the extra checks every check-runs read returns once the full gate's waiter ran.
        later = [checks[0]] + [{"id": index + 2, "name": name, "status": status, "conclusion": conclusion}
                               for index, (name, status, conclusion) in enumerate(checks_after or ())]
        later_payload = shlex.quote(json.dumps([{"check_runs": later}]))
        runs_payload = shlex.quote(json.dumps({"total_count": len(cmux_next_runs), "workflow_runs": [
            {"id": 900 + index, "status": status, "conclusion": conclusion, "run_attempt": attempt, "head_sha": HEAD, "event": "pull_request"}
            for index, (status, conclusion, attempt) in enumerate(cmux_next_runs)]}))
        if cmux_next_workflow is None:
            cmux_next_workflow = CMUX_NEXT_WORKFLOW
        workflow_route = (
            "printf '%s' " + shlex.quote(cmux_next_workflow) + "; exit 0"
            if cmux_next_workflow else "exit 1"
        )
        # The fast gate reads the paths filter and the protected paths from the base.
        if base_workflow is None:
            base_workflow = cmux_next_workflow
        base_workflow_route = "printf '%s' " + shlex.quote(base_workflow) + "; exit 0" if base_workflow else "exit 1"
        if base_workflow == RATE_LIMITED:
            base_workflow_route = "echo 'gh: API rate limit exceeded for user ID 1. (HTTP 403)' >&2; exit 1"
        protected_route = "printf '%s' " + shlex.quote(protected_paths) + "; exit 0" if protected_paths is not None else "exit 1"
        check_paths_route = ("printf '%s' " + shlex.quote(check_paths) + "; exit 0" if check_paths is not None
                             else "echo 'gh: Not Found (HTTP 404)' >&2; exit 1")

        def fast_status(base_sha, state="success", at="2026-10-21T13:00:00Z", description=None):
            return json.dumps({"statuses": [{"context": "cmux-next/fast-gates", "state": state, "updated_at": at,
                                             "description": description or f"base {base_sha}",
                                             "target_url": "https://example.test/runs/7"}] if base_sha else []})
        # The head's cmux-next/fast-gates status: fast_gates_base before a dispatch, then fast_gates_after
        # (base, state) once the check-path gate dispatched the workflow.
        after = fast_status(*fast_gates_after, at="2026-10-21T14:12:00Z") if fast_gates_after else fast_status(fast_gates_base)
        # fast_gates_runs: the (base, state) each dispatched run posts, in order; tip_shas: the tip after 0, 1, 2...
        # dispatches (the last ones repeat), so a test can move the tip while a run runs.
        runs_case = "".join(f"{index + 1}) printf '%s\\n' " + shlex.quote(fast_status(*run, at=f"2026-10-21T14:{index + 10}:00Z")) + ";; "
                            for index, run in enumerate(fast_gates_runs or ()))
        tips_case = "".join(f"{index}) printf '%s\\n' {tip};; " for index, tip in enumerate(tip_shas or ()))
        dispatches = "n=$(grep -c '^dispatch$' \"$EVENT_LOG\" 2>/dev/null); n=${n:-0}; "
        # status_reads: the status at the 1st, 2nd... read before any dispatch, as (base, state, description or
        # None); the last one repeats. A test can then turn the status red after the check-path gate passed.
        undispatched = "printf '%s\\n' " + shlex.quote(fast_status(fast_gates_base))
        if status_reads:
            undispatched = (
                "printf '%s\\n' read >> \"$MERGE_MARKER.statusreads\"; "
                "r=$(grep -c '^read$' \"$MERGE_MARKER.statusreads\"); case \"$r\" in "
                + "".join(f"{index + 1}) printf '%s\\n' " + shlex.quote(fast_status(base_sha, state, f"2026-10-21T13:0{index}:00Z", description)) + ";; "
                          for index, (base_sha, state, description) in enumerate(status_reads))
                + "*) printf '%s\\n' " + shlex.quote(fast_status(status_reads[-1][0], status_reads[-1][1], f"2026-10-21T13:0{len(status_reads) - 1}:00Z", status_reads[-1][2])) + ";; esac")
        status_route = (
            dispatches + "case \"$n\" in 0) " + undispatched + ";; "
            + runs_case + "*) printf '%s\\n' " + shlex.quote(fast_status(*fast_gates_runs[-1], at=f"2026-10-21T14:{len(fast_gates_runs) + 9}:00Z")) + ";; esac"
            if fast_gates_runs else
            "if [ -e \"$MERGE_MARKER.dispatched\" ]; then printf '%s\\n' " + shlex.quote(after) + "; "
            "else " + undispatched + "; fi")
        tip_route = (dispatches + "case \"$n\" in " + tips_case + "*) printf '%s\\n' " + tip_shas[-1] + ";; esac"
                     if tip_shas else "printf '%s\\n' " + shlex.quote(tip_sha or BASE))
        # tip_reads: the tip at the 1st, 2nd, 3rd... read of it (the last one repeats), so a test can move the tip
        # after the check-path gate passed with no dispatch in between.
        if tip_reads:
            reads_case = "".join(f"{index + 1}) printf '%s\\n' {tip};; " for index, tip in enumerate(tip_reads))
            tip_route = ("printf '%s\\n' read >> \"$MERGE_MARKER.tipreads\"; "
                         "r=$(grep -c '^read$' \"$MERGE_MARKER.tipreads\"); "
                         "case \"$r\" in " + reads_case + "*) printf '%s\\n' " + tip_reads[-1] + ";; esac")
        check_paths_reads = (
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'commits/" + HEAD + "/status'; then "
            + status_route + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'branches/feat-cmux-next'; then "
            + tip_route + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q '/compare/'; then printf '%s\\n' "
            + shlex.quote(json.dumps(compare or {"status": "diverged", "ahead_by": 0, "files": []})) + "; exit 0; fi\n"
            # As GitHub (API 2022-11-28): the dispatch answers 200 with the run's id only when it sends
            # return_run_details=true, else 204 with no body (dispatch_run_ids=False: no id even then). The run
            # reads in progress, so only its status decides.
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'cmux-next-fast-gates.yml/dispatches'; then "
            "printf '%s\\n' dispatch >> \"$EVENT_LOG\"; touch \"$MERGE_MARKER.dispatched\"; "
            "printf '%s' \"$*\" | grep -q 'return_run_details=true' || exit 0; "
            # GH_DISPATCH_HOOK: a test's command that lands on the base while the run runs.
            "[ -z \"${GH_DISPATCH_HOOK:-}\" ] || sh -c \"$GH_DISPATCH_HOOK\" >/dev/null 2>&1; "
            + ("n=$(grep -c '^dispatch$' \"$EVENT_LOG\"); printf '{\"workflow_run_id\": %s, \"run_url\": \"https://api.github.com/repos/manaflow-ai/cmux/actions/runs/%s\", \"html_url\": \"https://github.com/manaflow-ai/cmux/actions/runs/%s\"}\\n' \"$n\" \"$n\" \"$n\"; "
               if dispatch_run_ids else "") + "exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -qE 'actions/runs/[0-9]+( |$)'; then "
            "printf '%s\\n' '{\"status\": \"in_progress\", \"conclusion\": null}'; exit 0; fi\n"
        ) if check_paths is not None else ""
        # mergeable_reads: the REST pull request's (mergeable, mergeable_state) at the 1st, 2nd... read of it (the
        # last one repeats); by default it can merge.
        mergeable_answers = [{"mergeable": m, "mergeable_state": state} for m, state in (mergeable_reads or [(True, "clean")])]
        mergeable_route = (
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'pulls/42 .*mergeable'; then "
            "printf '%s\\n' read >> \"$MERGE_MARKER.mergeablereads\"; r=$(grep -c '^read$' \"$MERGE_MARKER.mergeablereads\"); "
            "case \"$r\" in "
            + "".join(f"{index + 1}) printf '%s\\n' " + shlex.quote(json.dumps(answer)) + ";; " for index, answer in enumerate(mergeable_answers))
            + "*) printf '%s\\n' " + shlex.quote(json.dumps(mergeable_answers[-1])) + ";; esac; exit 0; fi\n")
        rate_limit_route = ("if [ \"$1 $2\" = 'api rate_limit' ]; then printf '%s\\n' "
                            + shlex.quote(json.dumps({"resources": rate_limit})) + "; exit 0; fi\n") if rate_limit else ""
        gh.write_text(
            "#!/bin/sh\n"
            # SOURCE_GUARD=1: the gh-quota wrapper (cmux-gh) on a host holding a cmux checkout, which refuses a
            # contents-API read of its source (exit 2) unless GLAEDA_GH_ALLOW_API_SOURCE=1 passes it.
            # SOURCE_GUARD=strict refuses even with that pass: only local git can answer.
            "if [ -n \"${SOURCE_GUARD:-}\" ] && { [ \"$SOURCE_GUARD\" = strict ] || [ -z \"${GLAEDA_GH_ALLOW_API_SOURCE:-}\" ]; } && [ \"$1\" = api ] && "
            "printf '%s' \"$*\" | grep -q '/contents/'; then echo 'cmux-gh: reading manaflow-ai/cmux source through the GitHub API "
            "spends the quota every agent on this account shares' >&2; exit 2; fi\n"
            + rate_limit_route + mergeable_route +
            "if [ \"$1 $2\" = 'pr view' ] && printf '%s' \"$*\" | grep -q statusCheckRollup; then "
            "printf '%s\\n' " + rollup_payload + "; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr view' ] && [ -e \"$MERGE_MARKER\" ]; then "
            "printf '%s\\n' '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"" + base + "\",\"state\":\"MERGED\",\"mergeCommit\":{\"oid\":\"" + MERGED_SHA + "\"},\"labels\":[]}'; exit 0; fi\n"
            + ("if [ \"$1 $2\" = 'pr view' ] && [ -e \"$MERGE_MARKER.viewed\" ]; then "
               "printf '%s\\n' '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"" + base_after + "\",\"state\":\"OPEN\",\"labels\":[]}'; exit 0; fi\n"
               if base_after else "") +
            "if [ \"$1 $2\" = 'pr view' ]; then touch \"$MERGE_MARKER.viewed\"; "
            "printf '%s\\n' '{\"headRefOid\":\"" + HEAD + "\",\"baseRefName\":\"" + base + "\",\"state\":\"OPEN\",\"isCrossRepository\":" + json.dumps(is_cross_repository) + ",\"labels\":" + json.dumps([{"name": label} for label in labels]) + "".join("," + json.dumps(k) + ":" + json.dumps(v) for k, v in (pr_fields or {}).items()).replace("'", "'\\''") + "}'; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr comment' ]; then printf '%s\\n' comment >> \"$EVENT_LOG\"; exit 0; fi\n"
            "if [ \"$1 $2\" = 'pr merge' ]; then printf '%s via=%s\\n' \"$*\" \"${GH_MERGE_VIA_LAND:+land}\" >> \"$MERGE_ARGS_LOG\"; printf '%s\\n' merge >> \"$EVENT_LOG\"; touch \"$MERGE_MARKER\"; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q '/check-runs'; then "
            + ("if [ -e \"$MERGE_MARKER.waited\" ]; then "
               "printf '%s\\n' " + later_payload + "; exit 0; fi; " if checks_after is not None else "")
            + "printf '%s\\n' " + check_payload + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'workflows/cmux-next.yml/runs'; then "
            "printf '%s\\n' " + runs_payload + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/cmux-next.yml?ref=" + HEAD + "'; then "
            + workflow_route + "; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/cmux-next.yml?ref=" + base + "'; then "
            + base_workflow_route + "; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/scripts/ci/merge-fast-gate-protected-paths.txt?ref=" + base + "'; then "
            + protected_route + "; fi\n"
            # The check-path gate's list: not on the base (a 404) unless a test gives one.
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/scripts/ci/check-paths.txt'; then "
            + check_paths_route + "; fi\n"
            + check_paths_reads +
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/ci.yml?ref=" + HEAD + "'; then "
            "printf '%s' " + shlex.quote(CI_WORKFLOW) + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'contents/.github/workflows/ci-web.yml?ref=" + HEAD + "'; then "
            "printf '%s' " + shlex.quote(CI_WEB_WORKFLOW) + "; exit 0; fi\n"
            + ("if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'pulls/42/files.*filename'; then "
               + ("echo 'gh: API rate limit exceeded for user ID 1. (HTTP 403)' >&2; " if files_rest_fails == "quota" else "")
               + "exit 1; fi\n"
               "if [ \"$1 $2\" = 'api graphql' ] && printf '%s' \"$*\" | grep -q 'files(first'; then printf '%s\\n' "
               + shlex.quote(json.dumps({"data": {"repository": {"pullRequest": {"files": {"nodes": [{"path": f} for f in changed_files], "pageInfo": {"hasNextPage": False}}}}}}))
               + "; exit 0; fi\n" if files_rest_fails else "") +
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'pulls/42/files'; then "
            "[ -z \"${FILES_READS:-}\" ] || printf '%s\\n' \"$*\" >>\"$FILES_READS\"; "
            "printf '%s\\n' " + " ".join(shlex.quote(f) for f in changed_files) + "; exit 0; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q 'cmux-next.yml?ref='; then touch \"$GATE_READY\"; fi\n"
            "if [ \"$1\" = api ] && printf '%s' \"$*\" | grep -q '/contents/'; then printf '%s\\n' 'HTTP/2.0 200'; exit 0; fi\n"
            "if [ \"$1\" = api ]; then printf '%s\\n' '[]'; exit 0; fi\n"
            "exit 2\n"
        )
        gh.chmod(0o755)
        # The full gate's one event-driven wait (cmux-gh wait pr ... --until landable --sha): logged, and the
        # check-runs reads after it return checks_after.
        waiter = Path(directory) / "waiter"
        waiter.write_text("#!/bin/sh\nprintf 'waiter %s\\n' \"$*\" >> \"$EVENT_LOG\"\ntouch \"$MERGE_MARKER.waited\"\n"
                          f"exit {waiter_exit}\n")
        waiter.chmod(0o755)
        argv = [str(helper_script or ROOT / "scripts/gh-merge-green"), *ref_args, *extra_args, "--squash"]
        env = {**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "GATE_READY": str(Path(directory) / "gate-ready"), "EVENT_LOG": str(event_log or Path(directory) / "events"), "MERGE_ARGS_LOG": str(Path(directory) / "merge-args"), "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1", "GH_MERGE_GREEN_CHECK_PATHS_INTERVAL": "0",
               "GH_MERGE_GREEN_WAITER": str(waiter)}
        if reviews is not None:
            env["GH_MERGE_GREEN_REVIEWS"] = reviews
        if reviews_final is not None:
            env["GH_MERGE_GREEN_REVIEWS_FINAL"] = reviews_final
        if terminate_after is None:
            return subprocess.run(argv, env=env, capture_output=True, text=True)
        # A caller's timeout: SIGTERM to the whole group while the gate still waits.
        process = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True)
        if terminate_when_gate_waits:
            # The base's workflow read is the helper's last read before the gate starts waiting.
            # A fixed sleep raced a loaded runner that had not got that far (2026-11-28).
            deadline = time.monotonic() + 60
            while not Path(env["GATE_READY"]).exists() and process.poll() is None and time.monotonic() < deadline:
                time.sleep(0.05)
        time.sleep(terminate_after)
        os.killpg(process.pid, signal.SIGTERM)
        stdout, stderr = process.communicate(timeout=60)
        return subprocess.CompletedProcess(argv, process.returncode, stdout, stderr)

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

    def test_an_early_refusal_prints_exactly_one_summary_line(self):
        """The exploration label refuses before the base decides the gate; the run still says so once."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, labels=("exploration",))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("refused", summary[0])
            self.assertNotIn("merged", summary[0])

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
            result = subprocess.run(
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

    def test_the_pull_request_may_follow_the_repo_as_its_own_argument(self):
        """`gh-merge-green O/R N` is the same merge as `O/R#N` (gh's own `-R O/R N` habit).

        cmux#81676 and cmux-ci#1524 (2026-12-13): `gh-merge-green manaflow-ai/cmux 81676 --sha ...` read the repo as
        "manaflow-ai/cmux" and the number as "manaflow-ai/cmux", and refused with nothing checked.
        """
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, ref_args=("manaflow-ai/cmux", "42"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            merge_args = (Path(directory) / "merge-args").read_text()
            self.assertIn("pr merge 42 ", merge_args + " ")
            self.assertIn("manaflow-ai/cmux", merge_args)

    def test_the_merge_goes_only_through_cmux_gh_land_pinned(self):
        """Every merge goes through `cmux-gh land OWNER/REPO#N --sha HEAD` (land_judge plus the controller row check),
        never GitHub's merge itself: no `gh pr merge` of its own, no REST merge PUT."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            merges = (Path(directory) / "merge-args").read_text().splitlines()
            self.assertEqual(len(merges), 1, merges)
            self.assertTrue(merges[0].endswith(" via=land"), f"gh-merge-green merged directly, not through cmux-gh land: {merges[0]}")
            self.assertIn(f"--match-head-commit {HEAD}", merges[0])

    def test_a_repo_alone_still_refuses_without_merging(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, ref_args=("manaflow-ai/cmux",))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())

    def test_an_older_cancelled_cmux_next_run_behind_a_success_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "cancelled", 1), ("completed", "success", 1)])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_a_newer_skipped_cmux_next_run_does_not_hide_a_run_that_ran(self):
        """cmux-bot labelling #83927 made pull_request run 49449336597, every job
        skipped, after success 49435894127 on the same head; the gate read only the
        newest and refused. A skipped run judges no code: the run that ran decides,
        a failure still refuses, and only skipped runs still refuse."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "success", 1), ("completed", "skipped", 1)])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
        cases = {
            "failure then skipped": [("completed", "failure", 1), ("completed", "skipped", 1)],
            "only skipped runs": [("completed", "skipped", 1), ("completed", "skipped", 1)],
            "a newer failure after a skipped run": [("completed", "success", 1), ("completed", "skipped", 1), ("completed", "failure", 1)],
        }
        for label, runs in cases.items():
            with self.subTest(label), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, cmux_next_runs=runs)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("cmux-next run", result.stderr)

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

    def test_a_finished_cmux_next_run_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, cmux_next_runs=[("completed", "success", 1)])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    FAST_GREEN = (
        ("cmux-next path routing", "completed", "success"),
        ("cmux-next fast tier", "completed", "success"),
        ("cmux-next Swift canary", "completed", "success"),
        ("cmux-next swift test", "in_progress", ""),
        ("cmux-next daemon tests", "queued", ""),
    )
    SWIFT = ("Packages/macOS/CmuxNext/Sources/CmuxNextApp/A.swift",)

    def test_feat_next_merges_on_the_fast_gate_without_waiting_for_the_full_suites(self):
        """Lawrence 2026-10-14: waiting for every check slowed iteration. A feat-cmux-next
        merge needs only the fast tier and the touched compiles on the exact head; the
        swift test, daemon tests and the rest of the cmux-next run land after it."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     cmux_next_runs=[("in_progress", None, 1)],
                                     extra_checks=[("cmux-next swift test", "in_progress", "")])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("fast gate", summary[0])
            self.assertIn("cmux-next fast tier", summary[0])
            self.assertIn("waited", summary[0])

    def test_the_fast_gate_reads_its_workflows_where_the_wrapper_refuses_api_source_reads(self):
        """2026-12-14: on a no-local-git host whose cmux checkout makes cmux-gh refuse contents-API
        reads of cmux source, every fast gate refused "cannot read .github/workflows/cmux-next.yml" (cmux#80968,
        cmux#83927). Where git cannot answer, the read carries the wrapper's GLAEDA_GH_ALLOW_API_SOURCE pass."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            with mock.patch.dict(os.environ, {"SOURCE_GUARD": "1"}):
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         cmux_next_runs=[("in_progress", None, 1)],
                                         extra_checks=[("cmux-next swift test", "in_progress", "")])
            self.assertNotIn("cannot read .github/workflows", result.stderr)
            self.assertNotIn("cannot read the feat-cmux-next paths filter", result.stderr)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_one_run_reads_the_changed_file_list_once(self):
        """2026-12-12: one fast-gate merge read the same pulls/N/files list several times, each
        call a wait on the gh hub that could outlast a 60 s caller (cmux#81684)."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            reads_log = Path(directory) / "files-reads"
            with mock.patch.dict(os.environ, {"FILES_READS": str(reads_log)}):
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         cmux_next_runs=[("in_progress", None, 1)],
                                         extra_checks=[("cmux-next swift test", "in_progress", "")])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            reads = reads_log.read_text().splitlines() if reads_log.exists() else []
            self.assertEqual(len([r for r in reads if "filename" in r]), 1, reads)

    def test_a_merge_stopped_while_the_gate_waits_says_so(self):
        """2026-10-20: a caller's timeout stopped gh-merge-green while the fast tier was still
        queued, and its summary read "refused ... (fast gate: nothing reported; waited 0m00s)"."""
        queued = tuple(("cmux-next fast tier", "queued", "") if name == "cmux-next fast tier" else (name, status, c)
                       for name, status, c in self.FAST_GREEN)
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=queued,
                                     cmux_next_runs=[("in_progress", None, 1)], extra_args=("--wait", "600"),
                                     terminate_after=1, terminate_when_gate_waits=True)
            self.assertNotEqual(result.returncode, 0, result.stderr)
            self.assertFalse(marker.exists())
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("stopped by SIGTERM (check the PR)", summary[0])
            self.assertIn("still waiting for the gate's lanes when stopped", summary[0])
            self.assertNotIn("nothing reported", summary[0])

    def test_a_wait_that_runs_out_names_the_queued_lane_in_the_summary(self):
        """2026-10-20: #22200's --wait ran out with the fast tier still QUEUED, and the summary
        read `fast gate: nothing reported; waited 0m00s, 898s in all`."""
        queued = tuple(("cmux-next fast tier", "queued", "") if name == "cmux-next fast tier" else (name, status, c)
                       for name, status, c in self.FAST_GREEN)
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=queued,
                                     extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stderr)
            self.assertFalse(marker.exists())
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("--wait ran out with cmux-next fast tier (queued) not done", summary[0])
            self.assertNotIn("nothing reported", summary[0])

    RATE_SPENT = {"core": {"limit": 5000, "remaining": 0, "reset": 4102444800},
                  "graphql": {"limit": 5000, "remaining": 4800, "reset": 4102444800}}

    def test_a_spent_rest_quota_refuses_at_once_with_the_reset_time(self):
        """2026-10-20: GraphQL was rate-limited, the REST fallback was too, and gh-merge-green
        refused only about 30 minutes later, with no reset time."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     rate_limit=self.RATE_SPENT)
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("rate-limited:", result.stderr)
            self.assertIn("core 0 of 5000 left, resets 00:00:00Z", result.stderr)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("refused (GitHub rate limit)", summary[0])

    def test_a_rate_limited_paths_filter_read_refuses_before_the_wait(self):
        """Review on #22443: a rate-limited read of the base's paths filter counted as covered,
        and the fast gate then waited out --wait for routing that never came."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=("docs/README.md",), rollup=(),
                                     base_workflow=RATE_LIMITED, extra_args=("--wait", "600"))
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("rate-limited: GitHub rate-limited gh api", result.stderr)

    def test_a_red_after_a_recovered_rate_limited_read_is_still_a_red(self):
        """Review on #22443: the REST file list was rate-limited and its GraphQL fallback answered;
        a genuine red after it is an ordinary refusal (exit 1), not a rate limit."""
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     files_rest_fails="quota", excuse=(1, "not excused: the head's own red"))
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("used GraphQL fallback", result.stderr)
            self.assertNotIn("rate-limited:", result.stderr)

    def test_a_rate_limited_base_comparison_refuses_as_rate_limited(self):
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     excuse=(3, "rate-limited: core 0 of 5000 left"))
            self.assertEqual(result.returncode, 75, result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("rate-limited:", result.stderr)

    def test_the_fast_gate_refuses_a_red_fast_lane_or_a_red_gating_check(self):
        for red in (("cmux-next fast tier", "completed", "failure"),
                    ("cmux-next Swift canary", "completed", "failure"),
                    ("web / react-apps-check", "completed", "failure"),
                    ("app-size", "completed", "failure")):
            rollup = [c for c in self.FAST_GREEN if c[0] != red[0]] + [red]
            with self.subTest(red=red[0]), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn(red[0], result.stderr)

    def test_the_fast_gate_waits_for_a_fast_lane_and_gives_up_at_its_timeout(self):
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "in_progress", "")]
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("still waiting on cmux-next fast tier", result.stderr)

    def test_the_fast_gate_waits_for_routing_before_the_run_exists(self):
        """Right after a push nothing has reported; a covered change waits for routing."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=(),
                                     cmux_next_runs=[], extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("cmux-next path routing", result.stderr)

    OVERRIDE = "the fast tier is red on the feat-cmux-next base for the same test"
    LINT = "cmux-next checks (god files, concurrency, crash safety, l10n)"

    def test_override_waives_a_red_fast_lane_on_the_fast_gate(self):
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     extra_args=("--override", self.OVERRIDE), event_log=events,
                                     excuse=(1, "the base is green"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["comment", "merge"])
            self.assertIn("--override waives cmux-next fast tier", result.stderr)

    def test_override_waives_a_red_lint_check_on_the_fast_gate(self):
        """--override is the human escape hatch for a red lint check too: its reason is
        posted on the PR before the merge, so every waiver is on the record."""
        rollup = list(self.FAST_GREEN) + [(self.LINT, "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     extra_args=("--override", self.OVERRIDE), event_log=events,
                                     excuse=(1, "the base is green"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["comment", "merge"])
            self.assertIn(f"--override waives {self.LINT}", result.stderr)

    # The check-path gate (scripts/ci/merge_check_paths.py, tests/test_merge_check_paths.py): 2026-10-21, #22975
    # merged after #23365 landed check:fixed-waits on the base and never ran it.
    CHECK_PATHS = "webviews/scripts/check-*\n.github/workflows/ci-web.yml\n"
    LANDED = {"status": "ahead", "ahead_by": 1, "files": [".github/workflows/ci-web.yml", "webviews/scripts/check-fixed-waits.ts"]}

    def test_the_check_path_gate_passes_a_fresh_fast_gates_result(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     tip_sha=ANCESTOR)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["merge"])
            self.assertIn("check paths fresh", result.stdout + result.stderr)

    def test_replay_of_22975_the_check_path_gate_reruns_the_fast_gates_and_refuses_their_red(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_after=(MERGED_SHA, "failure"), tip_sha=MERGED_SHA,
                                     compare=self.LANDED)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("has changed the check path .github/workflows/ci-web.yml since", result.stderr)
            self.assertIn("check-path gate", result.stderr)

    def test_the_check_path_gate_merges_on_the_reruns_fresh_success(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_after=(MERGED_SHA, "success"), tip_sha=MERGED_SHA,
                                     compare=self.LANDED)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch", "merge"])

    # 2026-11-09: feat-cmux-next changed a check path during the dispatched run, and the gate refused with "retry"
    # (#39632, #39631 twice, #39705). It now dispatches again on the new tip, inside what --wait left.
    def test_the_check_path_gate_dispatches_again_when_the_tip_changed_a_check_path_during_the_run(self):
        newer = "e" * 40
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_runs=[(MERGED_SHA, "success"), (newer, "success")],
                                     tip_shas=[MERGED_SHA, newer], compare=self.LANDED)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch", "dispatch", "merge"])
            self.assertIn(f"again against the new tip {newer[:12]}", result.stderr)

    def test_the_check_path_gate_reruns_only_inside_what_wait_left(self):
        # --wait 0 leaves no budget: the first run still reports (its own timeout), and no rerun follows.
        newer = "e" * 40
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     event_log=events, fast_gates_runs=[(MERGED_SHA, "success"), (newer, "success")],
                                     tip_shas=[MERGED_SHA, newer], compare=self.LANDED, extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("wait budget of 0s", result.stderr)
            self.assertIn("check-path gate", result.stderr)

    # The final race (#39725): --match-head-commit pins the head, not the base, and feat-cmux-next can change a
    # check path between the check-path gate's pass and gh pr merge. Right before the merge the gate checks again.
    def test_a_check_path_that_changed_after_the_gate_passed_reruns_the_fast_gates_before_the_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_runs=[(MERGED_SHA, "success")],
                                     tip_reads=[ANCESTOR, MERGED_SHA], compare=self.LANDED)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch", "merge"])
            self.assertIn("has changed the check path .github/workflows/ci-web.yml since", result.stderr)

    def test_a_red_rerun_after_the_gate_passed_refuses_the_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_runs=[(MERGED_SHA, "failure")],
                                     tip_reads=[ANCESTOR, MERGED_SHA], compare=self.LANDED)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("cmux-next/fast-gates is failure", result.stderr)
            self.assertIn("check-path gate", result.stderr)

    def test_a_check_path_that_changed_after_the_gate_passed_reruns_only_inside_what_wait_left(self):
        # The gate's own run already had its full timeout; with --wait 0 nothing is left for the final check.
        newer = "e" * 40
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     event_log=events, fast_gates_runs=[(MERGED_SHA, "success"), (newer, "success")],
                                     tip_reads=[MERGED_SHA, MERGED_SHA, newer], compare=self.LANDED,
                                     extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("wait budget of 0s", result.stderr)

    def test_a_dispatch_that_answers_no_run_id_refuses(self):
        # Without the run's id the gate cannot tell its run's stop or cancel from another run's: it fails closed.
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_after=(MERGED_SHA, "success"), tip_sha=MERGED_SHA,
                                     compare=self.LANDED, dispatch_run_ids=False)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("workflow_run_id", result.stderr)
            self.assertIn("check-path gate", result.stderr)

    # Review of #39764 (basecur-1): the freshness check read only the status's base, never its state, so a red
    # or "no verdict" fast-gates status at a fresh base passed as "check paths fresh", with no run dispatched.
    def test_a_red_or_stopped_status_at_a_fresh_base_reruns_the_fast_gates(self):
        stopped = f"base {MERGED_SHA}; stopped (gates cancelled, ratchet skipped), no verdict"
        for state, description in (("failure", None), ("error", None), ("pending", stopped)):
            with self.subTest(state), tempfile.TemporaryDirectory() as directory:
                marker, events = Path(directory) / "merged", Path(directory) / "events"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         event_log=events, check_paths=self.CHECK_PATHS,
                                         status_reads=[(MERGED_SHA, state, description)],
                                         fast_gates_runs=[(MERGED_SHA, "success")], tip_sha=MERGED_SHA)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(events.read_text().splitlines(), ["dispatch", "merge"])
                self.assertIn(f"cmux-next/fast-gates is {state}", result.stderr)

    def test_a_red_status_at_a_fresh_base_refuses_when_the_rerun_is_red_too(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS,
                                     status_reads=[(MERGED_SHA, "failure", None)],
                                     fast_gates_runs=[(MERGED_SHA, "failure")], tip_sha=MERGED_SHA)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])

    def test_a_status_that_turned_red_or_stopped_after_the_gate_reruns_before_the_merge(self):
        # Another merger's run on the same tip posts a red (or a stopped run's "no verdict") after our gate passed:
        # the final check must not read that as fresh.
        stopped = f"base {MERGED_SHA}; stopped (gates cancelled, ratchet skipped), no verdict"
        for state, description in (("failure", None), ("pending", stopped)):
            with self.subTest(state), tempfile.TemporaryDirectory() as directory:
                marker, events = Path(directory) / "merged", Path(directory) / "events"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         event_log=events, check_paths=self.CHECK_PATHS,
                                         status_reads=[(MERGED_SHA, "success", None), (MERGED_SHA, state, description)],
                                         fast_gates_runs=[(MERGED_SHA, "success")], tip_sha=MERGED_SHA)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(events.read_text().splitlines(), ["dispatch", "merge"])
                self.assertIn("check paths fresh", result.stderr)
                self.assertIn(f"cmux-next/fast-gates is {state}", result.stderr)

    def test_a_status_that_turned_red_after_the_gate_refuses_when_the_rerun_is_red(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS,
                                     status_reads=[(MERGED_SHA, "success", None), (MERGED_SHA, "failure", None)],
                                     fast_gates_runs=[(MERGED_SHA, "failure")], tip_sha=MERGED_SHA)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("final check-path gate", result.stderr)

    # 2026-11-09: the #39027 try spent 4m39s and dispatched the fast gates, then gh pr merge refused with "the
    # merge commit cannot be cleanly created". A pull request GitHub reports as conflicting refuses first.
    def test_a_conflicting_pr_refuses_at_once_with_no_dispatch(self):
        for fields in ({"mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"}, {"mergeable": "MERGEABLE", "mergeStateStatus": "DIRTY"}):
            with self.subTest(fields), tempfile.TemporaryDirectory() as directory:
                marker, events = Path(directory) / "merged", Path(directory) / "events"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                         fast_gates_after=(MERGED_SHA, "success"), tip_sha=MERGED_SHA,
                                         compare=self.LANDED, pr_fields=fields)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertFalse(events.exists() and events.read_text().strip(), events.exists() and events.read_text())
                self.assertIn("conflicting: rebase", result.stderr)

    def test_a_pr_that_turns_conflicting_before_a_rerun_refuses_with_no_rerun(self):
        newer = "e" * 40
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_runs=[(MERGED_SHA, "success"), (newer, "success")],
                                     tip_shas=[MERGED_SHA, newer], compare=self.LANDED,
                                     pr_fields={"mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN"},
                                     mergeable_reads=[(True, "clean"), (False, "dirty")])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("conflicting: rebase", result.stderr)

    def test_an_unknown_state_that_turns_conflicting_refuses_before_the_rerun(self):
        # UNKNOWN goes on at once; the read before the next dispatch sees the conflict and refuses with no rerun.
        newer = "e" * 40
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_runs=[(MERGED_SHA, "success"), (newer, "success")],
                                     tip_shas=[MERGED_SHA, newer], compare=self.LANDED,
                                     pr_fields={"mergeable": "UNKNOWN", "mergeStateStatus": "UNKNOWN"},
                                     mergeable_reads=[(None, "unknown"), (False, "dirty")])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["dispatch"])
            self.assertIn("conflicting: rebase", result.stderr)

    def test_an_unknown_mergeable_state_goes_on_at_once_with_no_re_read(self):
        # UNKNOWN is no evidence of a conflict, and gh-merge-green never polls for it: the gates go on at once, the
        # check-path gate reads it once per dispatch, and gh pr merge still refuses a real conflict.
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_after=(MERGED_SHA, "success"), tip_sha=MERGED_SHA,
                                     compare=self.LANDED,
                                     pr_fields={"mergeable": "UNKNOWN", "mergeStateStatus": "UNKNOWN"},
                                     mergeable_reads=[(None, "unknown")])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            dispatched = events.read_text().splitlines()
            self.assertEqual(dispatched, ["dispatch", "merge"])
            self.assertIn("still computing", result.stderr)
            reads = (Path(directory) / "merged.mergeablereads").read_text().count("read")
            self.assertEqual(reads, dispatched.count("dispatch"))

    def test_override_waives_the_check_path_gates_red(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     fast_gates_after=(MERGED_SHA, "failure"), tip_sha=MERGED_SHA,
                                     compare=self.LANDED, extra_args=("--override", self.OVERRIDE))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("merge", events.read_text().splitlines())
            self.assertIn("--override waives the check-path gate", result.stderr)

    def test_an_unreadable_check_path_list_says_couldnt_read_and_override_does_not_waive_it(self):
        # Review follow-up F1 on #82293: merge_check_paths.py exits 4 when it could not read the list; the real
        # gh-merge-green says "couldn't read", not "not green", and --override waives nothing it never judged.
        for extra_args in ((), ("--override", self.OVERRIDE)):
            with self.subTest(extra_args=extra_args), tempfile.TemporaryDirectory() as directory:
                marker, events = Path(directory) / "merged", Path(directory) / "events"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                         fast_gates_after=(MERGED_SHA, "success"), tip_sha=MERGED_SHA,
                                         compare=self.LANDED, extra_args=extra_args,
                                         check_paths_exit=(4, "couldn't read scripts/ci/check-paths.txt on feat-cmux-next: "
                                                              "local git: git fetch failed; the contents API: gh-quota"))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("couldn't read the check paths", result.stderr)
                self.assertNotIn("not green: check-path gate", result.stderr)
                self.assertNotIn("--override waives the check-path gate", result.stderr)

    def test_a_dry_run_dispatches_nothing_for_a_stale_check_path(self):
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     event_log=events, check_paths=self.CHECK_PATHS, fast_gates_base=ANCESTOR,
                                     tip_sha=MERGED_SHA, compare=self.LANDED, extra_args=("--dry-run",))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertFalse(events.exists() and "dispatch" in events.read_text())
            self.assertIn("a merge would dispatch", result.stderr)

    def test_a_red_fast_lane_the_base_shares_merges_on_the_fast_gate(self):
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     event_log=events, excuse=(0, "cmux-next fast tier: red on the base too"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(events.read_text().splitlines(), ["merge"])
            self.assertIn("note: cmux-next fast tier: red on the base too", result.stderr)

    def test_a_red_lint_check_the_base_prints_too_merges_on_the_fast_gate(self):
        """Like the full gate (#22128): the base comparison excuses a lint red only when the
        base prints every finding."""
        rollup = list(self.FAST_GREEN) + [(self.LINT, "completed", "failure")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     event_log=events, excuse=(0, f"{self.LINT}: red on the base too"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("red on the base too", result.stderr)

    # #39027 at 267a1d69 (2026-11-09): cmux_next_tree_notify.py dispatched cmux-next.yml in same-tree mode on the
    # pull request's branch (run 42694652960); its skipped jobs posted newer check runs of the same names on the head,
    # and the newer skipped "cmux-next checks" hid the older red the base excuses: "skipped ... no verdict".
    def test_a_newer_skipped_run_does_not_hide_an_older_red_the_base_excuses(self):
        rollup = list(self.FAST_GREEN) + [(self.LINT, "completed", "failure", "2026-11-09T20:10:00Z"),
                                          (self.LINT, "completed", "skipped", "2026-11-09T20:37:10Z")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     event_log=events, excuse=(0, f"{self.LINT}: red on the base too"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("red on the base too", result.stderr)

    def test_a_newer_skipped_run_does_not_hide_an_older_real_red(self):
        rollup = list(self.FAST_GREEN) + [(self.LINT, "completed", "failure", "2026-11-09T20:10:00Z"),
                                          (self.LINT, "completed", "skipped", "2026-11-09T20:37:10Z")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     event_log=events, excuse=(1, f"not excused: {self.LINT} is green on the base"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(f"{self.LINT} red on", result.stderr)
            self.assertNotIn("no verdict", result.stderr)

    def test_the_full_gate_does_not_let_a_newer_skipped_run_hide_an_older_red(self):
        # The full gate takes the newest check run of each name by id: a newer skipped one read as a pass, so an
        # older lint red merged with no base comparison. Now the older red goes to the base comparison.
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, event_log=events,
                                     extra_checks=((self.LINT, "completed", "failure"), (self.LINT, "completed", "skipped")),
                                     excuse=(1, f"not excused: {self.LINT} is green on the base"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(self.LINT, result.stderr)

    # #39706 at a251910a (2026-11-09): path routing sent the Mac fast tier no Swift work (fast_tier=false), so
    # cmux-next.yml skipped it by design while its cargo half ran. A cancelled check of another workflow ("publish to
    # R2" in cmux-tui artifacts) made the gate read the skip as a cancelled cmux-next run: "skipped ... rerun it".
    def test_a_routed_fast_tier_skip_passes_beside_another_workflows_cancelled_check(self):
        rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [
            ("cmux-next fast tier", "completed", "skipped", "2026-11-09T16:05:13Z", "cmux-next"),
            ("cmux-next fast tier (cargo)", "completed", "success", "2026-11-09T16:00:11Z", "cmux-next"),
            ("publish to R2", "completed", "cancelled", "2026-11-09T16:20:16Z", "cmux-tui artifacts")]
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            # A file inside this fixture's cmux-next paths, so the gate judges the fast tier.
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT,
                                     rollup=rollup, event_log=events)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_the_fast_gate_waits_for_a_pending_lint_check(self):
        """main's full gate never lets a pending god-file, l10n or concurrency check
        through (#21692); the fast gate waits for it instead of merging past it."""
        rollup = list(self.FAST_GREEN) + [(self.LINT, "in_progress", "")]
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                     extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(f"still waiting on {self.LINT}", result.stderr)

    def test_the_fast_gate_refuses_a_completed_red_in_a_full_gate_lane(self):
        """It does not wait for ci-status, the swift test or the Release compile, but one that
        already finished red is judged as the full gate judges it: refused unless the base has it."""
        for red in ("ci-status", "cmux-next swift test", "cmux-next Release compile (Xcode 26)"):
            rollup = [c for c in self.FAST_GREEN if c[0] != red] + [(red, "completed", "failure")]
            with self.subTest(red=red), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                         excuse=(1, "the base is green"))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn(f"{red} red on {HEAD}, not excused", result.stderr)

    def test_the_fast_gate_keeps_the_graphql_fallback_for_changed_files(self):
        """#21529: a REST file listing that fails falls back to GraphQL on the fast gate too
        (its own routing read and the freeze check), rather than refusing."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     files_rest_fails=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("used GraphQL fallback to inspect changed files", result.stderr)

    def test_a_base_retargeted_during_the_fast_wait_refuses(self):
        """--match-head-commit pins the head, not the base: a PR moved from feat-cmux-next
        to main while the fast gate waits must not merge into main on it."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     rollup_base="main")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("base changed to main", result.stderr)

    def test_a_base_retargeted_before_the_merge_refuses_on_both_gates(self):
        for full in (False, True):
            with self.subTest(full=full), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, full=full, changed_files=self.SWIFT if not full else ("docs/README.md",),
                                         rollup=self.FAST_GREEN, base_after="main")
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("base moved from feat-cmux-next to main", result.stderr)

    def test_override_does_not_waive_a_cancelled_fast_lane(self):
        """Like the full gate's cmux-next run: a cancelled or timed-out lane has no verdict to waive."""
        for conclusion in ("cancelled", "timed_out"):
            rollup = [c for c in self.FAST_GREEN if c[0] != "cmux-next fast tier"] + [("cmux-next fast tier", "completed", conclusion)]
            with self.subTest(conclusion=conclusion), tempfile.TemporaryDirectory() as directory:
                marker, events = Path(directory) / "merged", Path(directory) / "events"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=rollup,
                                         extra_args=("--override", self.OVERRIDE), event_log=events)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertFalse(events.exists())
                self.assertIn("no verdict", result.stderr)

    def test_the_fast_gate_refuses_when_a_lane_it_keys_on_is_renamed(self):
        """A renamed job would otherwise drop out of the gate silently."""
        renamed = CMUX_NEXT_WORKFLOW.replace("cmux-next checks (god files, concurrency, crash safety, l10n)", "cmux-next checks")
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     cmux_next_workflow=renamed)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god-file, l10n or concurrency lint job", result.stderr)

    def test_the_fast_gate_refuses_an_untrusted_fork(self):
        """The full gate refuses an untrusted fork in merged_head_checks (#21587); the fast
        gate skips those checks, so it must refuse the fork itself, before the wait."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     is_cross_repository=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("untrusted fork", result.stderr)
            self.assertIn("--trust-fork-head", result.stderr)

    def test_the_fast_gate_merges_a_fork_head_trusted_by_sha(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     is_cross_repository=True, extra_args=("--trust-fork-head", HEAD))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

    def test_the_fast_gate_reads_the_paths_filter_from_the_base(self):
        """A PR that drops its own files from cmux-next.yml's paths filter must not skip
        the routing wait: the filter that decides is the base's."""
        head_workflow = CMUX_NEXT_WORKFLOW.replace("      - Packages/macOS/CmuxNext/**\n", "")
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=(),
                                     cmux_next_workflow=head_workflow, base_workflow=CMUX_NEXT_WORKFLOW,
                                     extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("cmux-next path routing", result.stderr)

    def test_an_untrusted_fork_refuses_before_the_fast_wait(self):
        """The fork refusal comes before the fast gate decides anything: with fast lanes
        still pending and --override, the refusal names the fork, not the wait."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=(),
                                     is_cross_repository=True,
                                     extra_args=("--wait", "0", "--override", "the red check is a known base failure on this exact head"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("untrusted fork", result.stderr)
            self.assertNotIn("still waiting", result.stderr)

    def test_a_web_file_past_the_first_100_still_waits_for_react_apps_check(self):
        """gh pr view --json files stops at 100 files; the helper's paginated REST list
        decides web routing, so a webviews file at position 101 still waits."""
        files = tuple(f"docs/{i}.md" for i in range(100)) + ("webviews/src/a.ts",)
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=files, rollup=(),
                                     rollup_files_limit=100, extra_args=("--wait", "0"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("react-apps-check", result.stderr)

    def test_a_head_with_no_review_receipt_merges_with_a_note(self):
        """Leo, 2026-12-13: "stop ... needing reviews".
        A CLEAN pull request was refused for a review read. Only a review that says wait refuses;
        no receipt (none, or one for an older head) is a note, and GitHub's branch protection is the gate."""
        old = reviews_fixture((f"Review (subagent, correctness first): SHIP at {'b' * 40}", "2026-10-21T05:00:00Z"))
        for name, reviews in (("none", reviews_fixture()), ("an older head", old)):
            # The fast gate: FAST_GREEN is every check it reads (--full also waits on checks this fixture never ran).
            with self.subTest(receipt=name), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                         reviews=reviews)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertIn("no review receipt needed", result.stderr)

    def test_override_cannot_waive_a_review_that_says_wait(self):
        block = reviews_fixture((f"Independent review (codex): BLOCK at {HEAD[:12]}: drops a lock", "2026-10-21T06:00:00Z"))
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     extra_args=("--override", self.OVERRIDE), event_log=events, reviews=block)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("no SHIP review receipt", result.stderr)
            self.assertIn("--override cannot waive", result.stderr)
            self.assertFalse(events.exists() and "comment" in events.read_text(), "posted an override for a refused merge")

    def test_a_newer_block_on_the_head_beats_its_ship(self):
        reviews = reviews_fixture((SHIP_RECEIPT, "2026-10-21T05:00:00Z"),
                                  (f"Independent review (codex): BLOCK at {HEAD[:12]}: drops a lock", "2026-10-21T06:00:00Z"))
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     reviews=reviews)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("no SHIP review receipt", result.stderr)

    def test_a_block_posted_during_the_wait_refuses_before_the_override_comment(self):
        """The receipt is read again right before the merge, ahead of the merge-override and
        merge-source-trust comments: a BLOCK posted while the gate waited stops the merge and
        leaves no override on the record for a merge that never happened."""
        during = reviews_fixture((SHIP_RECEIPT, "2026-10-21T05:00:00Z"),
                                 (f"Independent review (codex): BLOCK at {HEAD[:12]}: drops a lock", "2026-10-21T06:00:00Z"))
        with tempfile.TemporaryDirectory() as directory:
            marker, events = Path(directory) / "merged", Path(directory) / "events"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     extra_args=("--override", self.OVERRIDE), event_log=events, reviews_final=during)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("no SHIP review receipt", result.stderr)
            self.assertFalse(events.exists() and "comment" in events.read_text(), "posted an override for a refused merge")

    def test_the_receipt_is_named_when_the_head_merges(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("review receipt", result.stderr)

    def test_no_base_needs_a_review_receipt(self):
        """2026-12-12: cmux-infra#6626 merged into main at 73a12743 with no review verdict at all: its
        router-review got no reviewer slot, the chain went on, and the receipt gate ran only into
        feat-cmux-next. A head merges into any base only with an independent SHIP for that exact head."""
        old = reviews_fixture((f"Review (subagent, correctness first): SHIP at {'b' * 40}", "2026-10-21T05:00:00Z"))
        for base in ("main", "release/next", "feat-cmux-next"):
            for name, reviews in (("none", reviews_fixture()), ("an older head", old)):
                with self.subTest(base=base, receipt=name), tempfile.TemporaryDirectory() as directory:
                    marker = Path(directory) / "merged"
                    result = self.run_helper(directory, marker, full=False, base=base, reviews=reviews)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertTrue(marker.exists())
                    self.assertIn("no review receipt needed", result.stderr)

    def test_main_merges_on_a_receipt_for_the_head(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, base="main")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("review receipt", result.stderr)

    def test_a_test_run_without_the_reviews_fixture_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     reviews="")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("GH_MERGE_GREEN_REVIEWS", result.stderr)

    def test_main_keeps_the_full_wait_without_full(self):
        """Only feat-cmux-next gets the fast gate: a main PR with green fast lanes and a
        pending ci-status still waits on everything, without --full."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=False, base="main", rollup=self.FAST_GREEN,
                                     check_name="ci-status", extra_checks=[], check_conclusion="")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("full gate", summary[0])

    def test_full_keeps_the_wait_for_every_check(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=True, changed_files=self.SWIFT, rollup=self.FAST_GREEN,
                                     cmux_next_runs=[("in_progress", None, 1)])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("cmux-next run", result.stderr)

    def test_the_full_gate_waits_within_wait_for_a_check_still_in_progress(self):
        """2026-12-12: `gh-merge-green --wait 1800` refused at once on an in-progress check, "waited
        0m00s" (cmux-ci#1473, cmux#81718, cmux-infra#6662). It waits for the verdict, up to --wait."""
        name = "cmux-next swift test"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[(name, "in_progress", "")],
                                     checks_after=[(name, "completed", "success")], event_log=Path(directory) / "events",
                                     extra_args=("--wait", "600"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn(f"note: waiting (up to 600s in all) for '{name}' is in_progress/", result.stderr)
            waits = [line for line in (Path(directory) / "events").read_text().splitlines() if line.startswith("waiter ")]
            self.assertEqual(len(waits), 1, waits)
            self.assertTrue(waits[0].startswith(f"waiter wait pr manaflow-ai/cmux#42 --until landable --sha {HEAD} --timeout "), waits)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("gh-merge-green: merged", summary[0])

    def test_the_full_gate_refuses_a_check_still_in_progress_once_wait_runs_out(self):
        name = "cmux-next swift test"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[(name, "in_progress", "")],
                                     extra_args=("--wait", "1"))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(f"not green: '{name}' is in_progress/ on {HEAD} (after waiting 1s, --wait)", result.stderr)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("--wait 1s ran out with", summary[0])

    def test_a_wait_the_waiter_ends_early_says_how_long_it_waited_not_the_whole_wait(self):
        """2026-12-13: cmuxterm-hq#56754 under --wait 2400 refused after 37 s, saying "(after waiting
        2400s, --wait)": `cmux-gh wait --until landable` had ended on a failed check (a sibling job, since
        rerun), and the final pass named the check still in progress as if the whole wait had run out."""
        name = "cmux-next swift test"  # hq#56754 named "Tooling tests"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[(name, "in_progress", "")],
                                     checks_after=[(name, "in_progress", "")],
                                     extra_args=("--wait", "2400"), waiter_exit=1)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertNotIn("after waiting 2400s", result.stderr)
            self.assertRegex(result.stderr, rf"not green: '{name}' is in_progress/ on {HEAD} "
                                            r"\(the wait ended after \d+s of --wait 2400s: the waiter exited 1\)")
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertNotIn("--wait 2400s ran out", summary[0])
            self.assertRegex(summary[0], r"the wait ended after \d+s of --wait 2400s with ")

    def test_a_pr_already_merged_at_the_pinned_head_ends_merged_before_any_gate(self):
        """2026-12-13: cmuxterm-hq#55887 merged at 00:15:36Z; gh-merge-green then ran the full gate on
        it and ended "refused" on a check still in progress (cmux-infra#6644, cmux#81865 the same)."""
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            events = Path(directory) / "events"
            result = self.run_helper(directory, marker, pr_fields={"state": "MERGED"}, event_log=events,
                                     extra_checks=[("cmux-next swift test", "in_progress", "")],
                                     extra_args=("--sha", HEAD, "--wait", "600"))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists(), "an already merged PR is not merged again")
            self.assertIn(f"is already merged at {HEAD} (before any gate)", result.stderr)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertTrue(summary[0].startswith("gh-merge-green: merged manaflow-ai/cmux#42"), summary[0])
            self.assertNotIn("refused", result.stderr)

    def test_the_full_gate_also_prints_one_summary_line(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, full=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            summary = [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]
            self.assertEqual(len(summary), 1, result.stderr)
            self.assertIn("full gate", summary[0])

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

    def test_override_waives_a_red_god_file_l10n_or_concurrency_lint(self):
        reason = "the lint red is a known base failure unrelated to this change"
        for name in (
            "cmux-next checks (god files, concurrency, crash safety, l10n)",
            "cmux-next god files",
            "cmux-next l10n",
            "concurrency lint",
        ):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as directory:
                marker = Path(directory) / "merged"
                events = Path(directory) / "events"
                result = self.run_helper(
                    directory,
                    marker,
                    extra_checks=[(name, "completed", "failure")],
                    extra_args=("--override", reason),
                    event_log=events,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())
                self.assertEqual(events.read_text().splitlines(), ["comment", "merge"])

    def test_override_cannot_bypass_risk_evidence_or_a_pending_lint_check(self):
        reason = "the swift test lane is a known base failure unrelated to this change"
        cases = [("risk evidence", "completed", "failure"), ("risk evidence", "in_progress", "")]
        cases += [(name, "in_progress", "") for name in (
            "cmux-next checks (god files, concurrency, crash safety, l10n)",
            "cmux-next god files",
            "cmux-next l10n",
            "concurrency lint",
        )]
        for name, status, conclusion in cases:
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

    def test_red_lint_check_refuses_without_override(self):
        name = "cmux-next checks (god files, concurrency, crash safety, l10n)"
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "merged"
            result = self.run_helper(directory, marker, extra_checks=[(name, "completed", "failure")])
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn(name, result.stderr)
            # The base is asked whether it fails the same way before refusing.
            self.assertIn(f"'{name}' on {HEAD}, not excused by feat-cmux-next", result.stderr)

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
            result = self.run_helper(directory, marker, check_name="other-check")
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
            result = subprocess.run([str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--main-fix", "--squash"], env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"}, capture_output=True, text=True)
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
                if [ "$1" = api ] && printf '%s' "$*" | grep -q 'contents/scripts/ci/check-paths.txt'; then
                  echo 'gh: Not Found (HTTP 404)' >&2; exit 1
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/contents/'; then
                  printf '%s\\n' 'HTTP/2.0 200'; exit 0
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/pulls/42/files'; then
                  case "$*" in
                    *'.[].filename'*) i=0; while [ "$i" -lt 100000 ]; do printf '%s\\n' 'Sources/Large.swift'; i=$((i + 1)); done ;;
                    *'.[].patch'*)
                      if [ "$INCLUDE_CONFLICT" = 1 ]; then printf '%s\\n' '+<<<<<<< HEAD'; fi
                      i=0; while [ "$i" -lt 100000 ]; do printf '%s\\n' '+ordinary line'; i=$((i + 1)); done ;;
                  esac
                  exit 0
                fi
                if [ "$1" = api ] && printf '%s' "$*" | grep -q '/check-runs'; then
                  printf '%s\\n' '[{{"check_runs":[{{"id":1,"name":"ci-status","status":"completed","conclusion":"success"}},{{"id":2,"name":"macos / macOS compile admission","status":"completed","conclusion":"success"}}]}}]'
                  exit 0
                fi
                exit 2
            """))
            gh.chmod(0o755)
            result = subprocess.run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", "--squash"],
                env={**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"], "MERGE_MARKER": str(marker), "INCLUDE_CONFLICT": "0", "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1"},
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())

            marker.unlink()
            result = subprocess.run(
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
                 raw_content=None, app_workflow_body=None, graphql_workflows=None, extra_args=(), labels=(),
                 statuses_after_label=None):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            marker = directory / "merged"
            queries = directory / "queries"
            payload = {"head": HEAD, "workflow": workflow, "probe_status": probe_status,
                       "checks": checks if checks is not None else [{"id": 1, "name": "tests", "status": "completed", "conclusion": "success"}],
                       "statuses": statuses or [], "app_workflow": app_workflow, "files": files or [],
                       "workflow_body": workflow_body, "raw_content": raw_content, "app_workflow_body": app_workflow_body,
                       "graphql_workflows": graphql_workflows or {}, "labels": list(labels),
                       "statuses_after_label": statuses_after_label}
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
                    print(json.dumps({'headRefOid': x['head'], 'baseRefName': 'main', 'state': 'OPEN',
                                      'labels': [{'name': n} for n in x['labels']]}))
                elif a[:2] == ['pr', 'comment']:
                    pass
                elif a[:2] == ['pr', 'merge']:
                    Path(os.environ['MERGE_MARKER']).touch()
                elif a[:2] == ['api', 'graphql']:
                    expr = next((arg.removeprefix('expr=') for arg in a if arg.startswith('expr=')), '')
                    if expr not in x['graphql_workflows']: sys.exit(2)
                    body = x['graphql_workflows'][expr]
                    print(json.dumps({'data': {'repository': {'object': {'text': body} if body is not None else None}}}))
                elif a[0] == 'api' and any('contents/scripts/ci/check-paths.txt' in arg for arg in a):
                    print('gh: Not Found (HTTP 404)', file=sys.stderr)
                    sys.exit(1)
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
                elif a[0] == 'api' and any('/check-runs' in arg for arg in a):
                    print(json.dumps([{'check_runs': x['checks']}]))
                elif a[0] == 'api' and any('/statuses' in arg for arg in a):
                    labeled = Path(os.environ['MERGE_MARKER'] + '.labeled').exists()
                    after = x['statuses_after_label']
                    print(json.dumps([after if labeled and after is not None else x['statuses']]))
                elif a[0] == 'api' and any('/issues/' in arg and '/labels' in arg for arg in a):
                    if 'POST' in a: Path(os.environ['MERGE_MARKER'] + '.labeled').touch()
                elif a[0] == 'api' and any('/files' in arg for arg in a):
                    if '.[].filename' in a: print('\n'.join(x['files']))
                else:
                    sys.exit(2)
                """))
            gh.chmod(0o755)
            # The full gate's one event-driven wait: logged, never the host's real cmux-gh.
            waiter = directory / "waiter"
            waiter.write_text("#!/bin/sh\nprintf 'waiter %s\\n' \"$*\" >> \"$QUERIES\"\n")
            waiter.chmod(0o755)
            result = subprocess.run([str(ROOT / 'scripts/gh-merge-green'), 'manaflow-ai/cmuxterm-hq#1254', *extra_args, '--squash'],
                env={**os.environ, 'PATH': str(directory) + os.pathsep + os.environ['PATH'], 'FIXTURE': str(fixture), 'MERGE_MARKER': str(marker), 'QUERIES': str(queries), 'GH_MERGE_GREEN_NO_AUTO_UPDATE': '1',
                     'GH_MERGE_GREEN_WAITER': str(waiter)}, capture_output=True, text=True)
            return result, marker.exists(), queries.read_text()

    LAND_TIER_SAID = "Cheap tier: the full tier runs when ready-to-land (land asks), land-ci or full-ci is added"

    def test_a_label_gated_land_tier_is_started_by_the_merge_ask_and_then_merges(self):
        """LandTierOnAskRegression. cmuxterm-hq#56016 (2026-12-13): SHIP receipt, every check green, hq/land-tier
        pending from 01:59Z with "Cheap tier: ... runs when ready-to-land (land asks), land-ci or full-ci is added".
        With the land queue retired (Leo, 2026-12-11: "do not ever queue."), nothing added the label, so the merge
        waited on a status no wait could end. The merge is the ask: it adds land-ci (hq's tier label), waits, merges."""
        pending = [{"id": 1, "context": "hq/land-tier", "state": "pending", "description": self.LAND_TIER_SAID}]
        green = [{"id": 2, "context": "hq/land-tier", "state": "success", "description": "The full tier runs on this head"}]
        result, merged, queries = self.run_case(statuses=pending, statuses_after_label=green)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged, result.stderr)
        self.assertIn("repos/manaflow-ai/cmuxterm-hq/issues/1254/labels", queries)
        self.assertIn("labels[]=land-ci", queries)
        self.assertIn("started the land tier: added land-ci", result.stderr)
        self.assertIn("waiter wait pr manaflow-ai/cmuxterm-hq#1254 --until landable --sha " + HEAD, queries)

    def test_a_land_tier_label_already_on_is_pulsed_for_a_fresh_labeled_event(self):
        pending = [{"id": 1, "context": "hq/land-tier", "state": "pending", "description": self.LAND_TIER_SAID}]
        result, merged, queries = self.run_case(statuses=pending, labels=("land-ci",), extra_args=("--wait", "1"))
        self.assertFalse(merged)
        delete = queries.index("-X DELETE repos/manaflow-ai/cmuxterm-hq/issues/1254/labels/land-ci")
        self.assertLess(delete, queries.index("-X POST repos/manaflow-ai/cmuxterm-hq/issues/1254/labels"))

    def test_an_ordinary_pending_status_adds_no_label(self):
        pending = [{"id": 1, "context": "hq/fleet-verdict", "state": "pending", "description": "judging fleet-reconcilers-tests on the fleet"}]
        result, merged, queries = self.run_case(statuses=pending)
        self.assertFalse(merged)
        self.assertNotIn("/labels", queries)
        self.assertNotIn("started the land tier", result.stderr)

    def test_dry_run_names_the_label_and_adds_none(self):
        pending = [{"id": 1, "context": "hq/land-tier", "state": "pending", "description": self.LAND_TIER_SAID}]
        result, merged, queries = self.run_case(statuses=pending, extra_args=("--dry-run",))
        self.assertFalse(merged)
        self.assertNotIn("/labels", queries)
        self.assertIn("'hq/land-tier' waits for land-ci", result.stderr)

    def test_no_ci_workflow_merges_all_green_checks(self):
        result, merged, queries = self.run_case()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        self.assertIn('ref=main', queries)
        self.assertIn('/commits/' + HEAD + '/check-runs', queries)

    def test_no_ci_workflow_a_newer_skipped_run_passes_an_older_cancelled_one(self):
        """cmuxterm-hq#56878, #56882, #56940 (2026-12-13): a PR's body edit, label and ready event each started the
        same workflow at the head. Its concurrency group cancelled the middle run, and the newest run concluded
        success with 'Agent guard tests' skipped. The skip ranked under the older cancelled run of that name, so the
        gate refused a head whose newest run of every workflow had passed. Neither a cancel nor a skip is a verdict:
        the newer of the two stands, and a completed success or failure of the name still outranks both."""
        def run(i, conclusion):
            return {"id": i, "name": "Agent guard tests", "status": "completed", "conclusion": conclusion}
        for checks, merges in (([run(1, "cancelled"), run(2, "skipped")], True),
                               ([run(1, "skipped"), run(2, "cancelled")], False),
                               ([run(1, "cancelled")], False),
                               ([run(1, "failure"), run(2, "cancelled"), run(3, "skipped")], False),
                               ([run(1, "success"), run(2, "cancelled"), run(3, "skipped")], True)):
            with self.subTest(checks=[c["conclusion"] for c in checks]):
                result, merged, _ = self.run_case(checks=checks)
                self.assertEqual(merged, merges, result.stderr)
                self.assertEqual(result.returncode == 0, merges, result.stderr)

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

    def test_no_ci_workflow_refusal_names_the_failed_check_before_a_pending_one(self):
        """cmuxterm-hq#56795 (2026-12-13): 'Unbounded calls' failed and the waiter ended on it ("1 check(s) failed"),
        but the refusal named the still-running 'Skill test scope', listed first, so the red read as a wait that
        gave up early. A completed red is the verdict: it is named whatever order the checks come in."""
        pending = {"id": 1, "name": "Skill test scope", "status": "in_progress"}
        red = {"id": 2, "name": "Unbounded calls", "status": "completed", "conclusion": "failure"}
        for checks in ([pending, red], [red, pending]):
            with self.subTest(first=checks[0]["name"]):
                result, merged, _ = self.run_case(checks=checks)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(merged)
                self.assertIn("not green: 'Unbounded calls' is completed/failure", result.stderr)
                self.assertNotIn("'Skill test scope' is in_progress", result.stderr)

    def test_no_ci_workflow_with_only_a_pending_check_still_names_it(self):
        result, merged, _ = self.run_case(checks=[{"id": 1, "name": "Skill test scope", "status": "in_progress"}])
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(merged)
        self.assertIn("not green: 'Skill test scope' is in_progress", result.stderr)

    def test_no_ci_workflow_with_an_advisory_red_vercel_check_merges(self):
        # bash 3.2 (macOS /bin/bash) treats an empty array as unset under set -u: the
        # "other failing checks" note died on ${must[*]} with no refusal reason.
        result, merged, _ = self.run_case(checks=[
            {"id": 1, "name": "tests", "status": "completed", "conclusion": "success"},
            {"id": 2, "name": "Vercel", "status": "completed", "conclusion": "failure"}],
            files=["docs/README.md"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        self.assertNotIn("unbound variable", result.stderr)

    def test_no_ci_workflow_override_waives_only_a_red_lint_check(self):
        """--full --override waives a red lint check without the aggregate workflow too;
        risk evidence and any other red still refuse."""
        reason = "the lint red is a known base failure unrelated to this change"
        lint = {'id': 2, 'name': 'cmux-next checks (god files, concurrency, crash safety, l10n)', 'status': 'completed', 'conclusion': 'failure'}
        green = {'id': 1, 'name': 'tests', 'status': 'completed', 'conclusion': 'success'}
        result, merged, _ = self.run_case(checks=[green, lint], extra_args=("--override", reason))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(merged)
        self.assertIn("--override waives " + lint['name'], result.stderr)
        result, merged, _ = self.run_case(checks=[green, lint])
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(merged)
        for other in ({'id': 3, 'name': 'tests', 'status': 'completed', 'conclusion': 'failure'},
                      {'id': 3, 'name': 'risk evidence', 'status': 'completed', 'conclusion': 'failure'}):
            with self.subTest(other=other['name']):
                result, merged, _ = self.run_case(checks=[lint, other], extra_args=("--override", reason))
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(merged)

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

    def test_large_graphql_workflow_preserves_aggregate_gate(self):
        # Linux limits each argv element to 128 KiB, even when ARG_MAX is larger.
        # Keep the aggregate at the end so truncated content cannot silently merge.
        large_workflow = "name: app\n" + ("# " + "x" * 126 + "\n") * 2048 + "jobs:\n  ci-status:\n    needs: [tests]\n"
        for name, conclusion, should_merge in (("ci-status", "success", True),
                                                ("tests", "success", False),
                                                ("ci-status", "failure", False)):
            with self.subTest(name=name, conclusion=conclusion):
                result, merged, queries = self.run_case(
                    probe_status=500,
                    graphql_workflows={
                        "main:.github/workflows/ci.yml": None,
                        "main:.github/workflows/ci-macos.yml": large_workflow,
                    },
                    checks=[{'id': 1, 'name': name, 'status': 'completed', 'conclusion': conclusion}],
                )
                self.assertEqual(merged, should_merge, result.stdout + result.stderr)
                self.assertEqual(result.returncode == 0, should_merge, result.stderr)
                self.assertIn('expr=main:.github/workflows/ci-macos.yml', queries)
                self.assertIn('used GraphQL fallback to inspect main:.github/workflows/ci-macos.yml', result.stderr)
                self.assertNotIn('Argument list too long', result.stderr)
                if not should_merge:
                    self.assertIn('ci-status', result.stderr)

    def test_workflow_probe_failure_is_not_absence(self):
        for code in (403, 500):
            result, merged, _ = self.run_case(probe_status=code)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(merged)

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

    # The caller's settings that change what the helper does before it reads a PR: the installer's
    # GH_MERGE_GREEN_NO_AUTO_UPDATE=1 skips this very update, and GH_REPO/GH_HOST point gh elsewhere.
    CALLER = ("GH_MERGE_GREEN_NO_AUTO_UPDATE", "GH_MERGE_GREEN_HOME", "GH_REPO", "GH_HOST")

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
                elif 'status' in a and '--porcelain' in a:
                    if os.environ['MODE'] == 'dirty':
                        print(' M scripts/gh-merge-green')
                    elif os.environ['MODE'] == 'untracked' and '--untracked-files=no' not in a:
                        print('?? .metadata_never_index')
                elif a[-2:] == ['branch', '--show-current']:
                    print('main')
                elif a[-2:] == ['rev-parse', 'refs/remotes/origin/main']:
                    print('b' * 40)
                elif a[-2:] == ['rev-parse', 'HEAD']:
                    print('a' * 40)
                elif 'merge-base' in a and '--is-ancestor' in a:
                    if os.environ['MODE'] in ('behind', 'untracked') and a[-2:] == ['a' * 40, 'b' * 40]:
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
            result = subprocess.run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42"],
                env={**{k: v for k, v in os.environ.items() if k not in self.CALLER},
                     "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                     "CHECKOUT": str(checkout), "GIT_LOG": str(log), "MODE": mode,
                     "UPDATE_MARKER": str(directory / "updated")},
                capture_output=True, text=True,
            )
            marker = directory / "updated"
            diagnostics = (result, marker.exists(), marker.read_text() if marker.exists() else "", log.read_text() if log.exists() else "", result.stderr)
            return diagnostics

    def test_the_installers_environment_does_not_skip_the_update(self):
        """install-gh-merge-green.sh runs these tests with GH_MERGE_GREEN_NO_AUTO_UPDATE=1 (its pinned snapshot must
        not move), and a session may export GH_REPO or GH_HOST. Inheriting them skipped the update under test, so
        the helper went on to read the PR: cosmic-gray's installer refused every main from 538ade5724 (2026-10-21)
        with "not green: cannot read manaflow-ai/cmux#42" while a bare run passed."""
        caller = {"GH_MERGE_GREEN_NO_AUTO_UPDATE": "1", "GH_MERGE_GREEN_HOME": "/nonexistent",
                  "GH_REPO": "someone/else", "GH_HOST": "github.example.com"}
        with mock.patch.dict(os.environ, caller):
            result, marker_exists, marker_content, log, stderr = self.invoke("behind")
            self.assertEqual(result.returncode, 0, stderr + "\n" + log)
            self.assertTrue(marker_exists, stderr + "\n" + log)
            result, marker_exists, marker_content, log, stderr = self.invoke("dirty")
            self.assertIn("dirty", stderr)  # the update ran and refused; the PR read after it is the fake gh's

    def test_clean_main_checkout_fast_forwards_and_reexecutes(self):
        result, marker_exists, marker_content, log, stderr = self.invoke("behind")
        self.assertEqual(result.returncode, 0, stderr + "\n" + log)
        self.assertTrue(marker_exists, stderr + "\n" + log)
        self.assertEqual(marker_content, "updated")
        self.assertIn("fetch --quiet origin main", log)
        self.assertIn("merge --ff-only", log)

    def test_dirty_checkout_warns_and_does_not_update(self):
        result, marker_exists, marker_content, log, stderr = self.invoke("dirty")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(marker_exists)
        self.assertIn("checkout", stderr)
        self.assertIn("dirty", stderr)
        self.assertIn("REPAIR.md#merging", stderr)

    def test_an_untracked_file_alone_does_not_stop_the_update(self):
        """cosmic-gray's helper checkout sat 14 h behind main (2026-10-21): its only change was
        Spotlight's untracked .metadata_never_index. An untracked file can't be lost by a
        fast-forward (git refuses one that would overwrite it), so only tracked edits block."""
        result, marker_exists, marker_content, log, stderr = self.invoke("untracked")
        self.assertEqual(result.returncode, 0, stderr + "\n" + log)
        self.assertTrue(marker_exists, stderr + "\n" + log)
        self.assertEqual(marker_content, "updated")
        self.assertNotIn("dirty", stderr)
        self.assertIn("merge --ff-only", log)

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

    def run_with(self, directory, issues, changed_files, *, events=(), extra_args=(), issues_text=None, base="feat-cmux-next", full=True, rollup=(), fork=False):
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
                self, str(directory), marker, changed_files=changed_files, extra_args=extra_args, base=base,
                full=full, rollup=rollup, is_cross_repository=fork)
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

    def test_the_fast_gate_still_refuses_a_frozen_path(self):
        """The fast gate shortens the wait for checks, never the freeze check (#21957):
        a feat-cmux-next PR with green fast lanes touching a frozen path refuses,
        with or without --override."""
        fast_green = InstalledHelperRegression.FAST_GREEN
        for extra_args in ((), ("--override", "the red check is a known base failure on this exact head")):
            with self.subTest(override=bool(extra_args)), tempfile.TemporaryDirectory() as directory:
                result, marker = self.run_with(
                    directory, [self.freeze(17, "docs/frozen/")], ("docs/frozen/a.md",),
                    full=False, rollup=fast_green, extra_args=extra_args)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("#17", result.stderr)
                self.assertIn("fast gate", result.stderr)

    def test_the_fast_gate_merges_an_unfrozen_path_and_the_owners_freeze_ok(self):
        fast_green = InstalledHelperRegression.FAST_GREEN
        cases = (([self.freeze(18, "docs/frozen/")], ("docs/README.md",), ()),
                 ([self.freeze(19, "docs/frozen/", owner="freezer")], ("docs/frozen/a.md",), self.ok_by("freezer")))
        for issues, files, events in cases:
            with self.subTest(files=files), tempfile.TemporaryDirectory() as directory:
                result, marker = self.run_with(directory, issues, files, events=events, full=False, rollup=fast_green)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(marker.exists())

    def test_a_reviewed_fork_on_the_fast_gate_still_stops_at_a_freeze(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(21, "docs/frozen/")], ("docs/frozen/a.md",),
                full=False, rollup=InstalledHelperRegression.FAST_GREEN, fork=True,
                extra_args=("--trust-fork-head", HEAD))
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("#21", result.stderr)

    def test_a_main_merge_without_full_checks_freezes_on_the_full_gate(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker = self.run_with(
                directory, [self.freeze(20, "docs/frozen/", branch="main")], ("docs/frozen/a.md",),
                base="main", full=False, rollup=InstalledHelperRegression.FAST_GREEN)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("#20", result.stderr)
            self.assertIn("full gate", result.stderr)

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
            result = subprocess.run(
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
        return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()

    def fixture(self, directory, pr_files, *, pr_script=None, base_files=None, base_script=None):
        directory = Path(directory)
        origin = directory / "origin.git"
        work = directory / "work"
        self.git("init", "-q", "--bare", str(origin), cwd=directory)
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
            "if [ \"$1\" = install ] && [ -f INSTALL_NOTE ]; then echo \"Resolved, downloaded and extracted [2] from $PWD/package.json\"; fi\n"
            "if [ \"$1 $2 $3\" = 'x vp check' ] && ls BAD*.tsx >/dev/null 2>&1; then echo 'error: Formatting issues found'; for f in BAD*.tsx; do echo \"$PWD/$f\"; done; exit 1; fi\n"
        )
        bun.chmod(0o755)
        return work, head, directory / "bin"

    def run_merge(self, directory, pr_files, *, fork=False, trust_head=False, extra_args=(), changed_files=None, full=True, helper_kwargs=None,
                  partial=False, no_local_git=False, broken_origin=False, **kwargs):
        global HEAD
        check_list = (helper_kwargs or {}).get("check_paths")
        if check_list is not None:
            # The check-path gate reads the list from local git first: the fixture base carries the one the fake
            # API answers, as feat-cmux-next carries scripts/ci/check-paths.txt.
            kwargs["base_files"] = {**(kwargs.get("base_files") or {}), "scripts/ci/check-paths.txt": check_list}
        work, head, bin_dir = self.fixture(directory, pr_files, **kwargs)
        lazy = os.environ.get("GIT_NO_LAZY_FETCH")
        xdg = os.environ.get("XDG_CONFIG_HOME")
        if no_local_git:
            # A host marked as one whose disk and CPU are not for git work (Leo's own Mac): 2026-12-13, a merged-tree
            # fetch there ran at 91% CPU on a saturated machine.
            config = Path(directory) / "config"
            (config / "gh-merge-green").mkdir(parents=True)
            (config / "gh-merge-green/no-local-git").write_text("the owner's own machine\n")
            os.environ["XDG_CONFIG_HOME"] = str(config)
        if partial:
            # A blob:none clone, as the helper checkouts are, whose lazy fetch never answers: GIT_NO_LAZY_FETCH
            # makes each one-blob-at-a-time fetch fail at once instead of stalling the way it did on a Mac.
            origin = Path(directory) / "origin.git"
            for key in ("uploadpack.allowfilter", "uploadpack.allowanysha1inwant"):
                self.git("config", key, "true", cwd=origin)
            work = Path(directory) / "partial"
            self.git("clone", "-q", "--no-checkout", "--filter=blob:none", origin.as_uri(), str(work), cwd=directory)
            os.environ["GIT_NO_LAZY_FETCH"] = "1"
        if broken_origin:
            # 2026-12-13: #81602 and #81495 read "cannot fetch feat-cmux-next ..." with git's own reason dropped.
            self.git("remote", "set-url", "origin", str(Path(directory) / "no-such-origin.git"), cwd=work)
        Path(directory, "pr-head").write_text(head)
        log = Path(directory) / "checks.log"
        log.touch()
        saved = HEAD, os.environ.get("GH_MERGE_GREEN_REPO_DIR"), os.environ["PATH"], os.environ.get("CHECK_LOG")
        HEAD = head
        os.environ.update(
            GH_MERGE_GREEN_REPO_DIR=str(work),
            CHECK_LOG=str(log),
            PATH=f"{directory}{os.pathsep}{bin_dir}{os.pathsep}{os.environ['PATH']}",
        )
        try:
            marker = Path(directory) / "merged"
            result = InstalledHelperRegression.run_helper(
                self, directory, marker, changed_files=tuple(changed_files or pr_files), is_cross_repository=fork,
                extra_args=((*extra_args, "--trust-fork-head", head) if trust_head else extra_args),
                full=full, rollup=() if full else InstalledHelperRegression.FAST_GREEN, rollup_head=head,
                reviews=reviews_fixture((f"Review (subagent, correctness first): SHIP at {head}", "2026-10-21T05:00:00Z"), head=head),
                **(helper_kwargs or {}))
        finally:
            HEAD = saved[0]
            os.environ["PATH"] = saved[2]
            for name, value in (("GH_MERGE_GREEN_REPO_DIR", saved[1]), ("CHECK_LOG", saved[3]), ("GIT_NO_LAZY_FETCH", lazy), ("XDG_CONFIG_HOME", xdg)):
                if value is None:
                    os.environ.pop(name, None)
                else:
                    os.environ[name] = value
        return result, marker, log.read_text()

    def test_the_fast_gate_skips_the_merged_tree_checks_for_an_ordinary_cmux_next_pr(self):
        """leoli-f6 2026-10-19: the fast gate leaves the merged-tree checks to the
        post-merge suites, so a god type in an ordinary cmux-next PR merges."""
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"}, full=False)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(log, "")

    def test_the_fast_gate_reads_its_workflows_from_local_git_first(self):
        """2026-12-14: cmux-gh refuses a contents-API read of source a checkout here holds, and git has the same
        bytes for nothing. With a cmux clone named, the fast gate reads the head's and the base's workflows from it."""
        workflows = {".github/workflows/cmux-next.yml": CMUX_NEXT_WORKFLOW, ".github/workflows/ci.yml": CI_WORKFLOW,
                     ".github/workflows/ci-web.yml": CI_WEB_WORKFLOW}
        with tempfile.TemporaryDirectory() as directory, mock.patch.dict(os.environ, {"SOURCE_GUARD": "strict"}):
            result, marker, _ = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"},
                                               full=False, base_files=workflows)
            self.assertNotIn("cannot read .github/workflows", result.stderr)
            self.assertNotIn("cannot read the feat-cmux-next paths filter", result.stderr)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            refs = subprocess.run(["git", "for-each-ref", "refs/gh-merge-green"], cwd=Path(directory) / "work",
                                  capture_output=True, text=True, check=True).stdout
            self.assertEqual(refs, "", "the workflow read left a ref behind")

    def test_the_fast_gate_runs_the_merged_tree_checks_for_a_pr_touching_gate_paths(self):
        """leoli-f6 2026-10-19: a PR touching workflows, shared CI scripts, gh-merge-green
        or gate config gets the merged-tree checks back on the fast gate."""
        for protected in (".github/workflows/cmux-next.yml", "scripts/ci/merge_freeze.py", "scripts/gh-merge-green"):
            with self.subTest(protected=protected), tempfile.TemporaryDirectory() as directory:
                result, marker, log = self.run_merge(
                    # The head's workflow is read from the fixture clone's git: a changed one still names the lanes.
                    directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n",
                                protected: (CMUX_NEXT_WORKFLOW if protected.endswith(".yml") else "") + "# changed\n"},
                    full=False)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("--only swift --base", log)
                self.assertIn("god-file", result.stderr)

    @staticmethod
    def helper_copy(directory, protected_list):
        """A helper checkout whose scripts/ci has `protected_list` (None: no list file) as its
        protected gate paths; every other file links to this checkout's."""
        scripts = Path(directory) / "helper/scripts"
        (scripts / "ci").mkdir(parents=True)
        for entry in (ROOT / "scripts").iterdir():
            if entry.name not in ("ci", "gh-merge-green"):
                (scripts / entry.name).symlink_to(entry)
        for entry in (ROOT / "scripts/ci").iterdir():
            if entry.name != "merge-fast-gate-protected-paths.txt":
                (scripts / "ci" / entry.name).symlink_to(entry)
        if protected_list is not None:
            (scripts / "ci/merge-fast-gate-protected-paths.txt").write_text(protected_list)
        shutil.copy2(ROOT / "scripts/gh-merge-green", scripts / "gh-merge-green")
        return scripts / "gh-merge-green"

    def test_the_protected_paths_list_is_the_helper_s_own_copy_not_the_base_s(self):
        """#39634 (2026-11-09): feat-cmux-next never carried the list (#20566 landed on main after
        the fork), so every fast-gate merge read the helper's copy anyway. The helper's copy is the
        one source: a base copy that leaves out scripts/ci/ does not unprotect it."""
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n", "scripts/ci/merge_freeze.py": "# changed\n"},
                full=False, helper_kwargs={"protected_paths": "docs/\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god-file", result.stderr)
            self.assertNotIn("has no readable", result.stderr)

    def test_a_missing_or_empty_protected_paths_list_refuses_the_fast_gate(self):
        """With no list there is no way to know which change needs the merged-tree checks: refuse,
        never fall back to another copy or guess."""
        for name, protected_list in (("missing", None), ("only comments", "# no entries\n\n")):
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                helper = self.helper_copy(directory, protected_list)
                result, marker, log = self.run_merge(
                    directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, full=False,
                    helper_kwargs={"helper_script": helper})
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists())
                self.assertIn("protected gate paths", result.stderr)
                self.assertIn("merge-fast-gate-protected-paths.txt", result.stderr)

    def test_the_helper_s_own_list_still_lets_an_ordinary_change_merge(self):
        with tempfile.TemporaryDirectory() as directory:
            helper = self.helper_copy(directory, PROTECTED_PATHS)
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"}, full=False,
                helper_kwargs={"helper_script": helper, "protected_paths": None})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertEqual(log, "")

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

    def test_a_partial_clone_fetches_the_checked_blobs_in_one_batch_and_merges(self):
        # 2026-12-13, cmux#81583: from a blob:none clone, git archive of the merged tree fetched its blobs one by
        # one, ran into the alarm, and the merge ended "cannot materialize the checked merged tree".
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, partial=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertNotIn("cannot materialize", result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--only swift --base", log)

    def test_a_partial_clone_still_refuses_a_merged_god_type(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"}, partial=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god", result.stderr)
            self.assertNotIn("cannot materialize", result.stderr)

    def test_a_no_local_git_host_refuses_the_merged_tree_checks_without_fetching(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, no_local_git=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual(log, "")
            self.assertIn("fleet", result.stderr)
            self.assertIn("the owner's own machine", result.stderr)
            refs = subprocess.run(["git", "for-each-ref", "refs/gh-merge-green"], cwd=Path(directory) / "work",
                                  capture_output=True, text=True).stdout
            self.assertEqual(refs, "", "fetched on a no-local-git host")

    def test_a_failed_merged_head_fetch_shows_gits_own_error(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"},
                                                 broken_origin=True)
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            # The check-path gate reads its list from the same broken origin first and refuses there; its
            # "couldn't read" line carries git's own error, origin path included.
            refusal = next((line for line in result.stderr.splitlines() if "couldn't read the check paths" in line), "")
            self.assertIn("git fetch of feat-cmux-next failed", refusal, result.stderr)
            self.assertIn("no-such-origin.git", refusal, result.stderr)
            self.assertIn("does not appear to be a git repository", refusal, result.stderr)

    def test_the_merged_head_refs_are_keyed_by_pull_request(self):
        # Parallel runs in one checkout (three merges at once, 2026-12-13) each wrote refs/gh-merge-green/head.
        # Another run's refs (the old unkeyed name, and PR 7's) stand in the checkout: this run neither moves nor
        # deletes them (an unkeyed fetch would move refs/gh-merge-green/head to the PR head).
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory) / "work"
            saved_fixture = self.fixture

            def fixture_with_other_runs_refs(*args, **kwargs):
                out = saved_fixture(*args, **kwargs)
                base = subprocess.run(["git", "rev-parse", "HEAD"], cwd=out[0], capture_output=True, text=True, check=True).stdout.strip()
                for name in ("refs/gh-merge-green/head", "refs/gh-merge-green/7/head"):
                    subprocess.run(["git", "update-ref", name, base], cwd=out[0], check=True)
                return out

            self.fixture = fixture_with_other_runs_refs
            try:
                result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
            finally:
                self.fixture = saved_fixture
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            base = subprocess.run(["git", "rev-parse", "HEAD"], cwd=work, capture_output=True, text=True, check=True).stdout.strip()
            refs = dict(line.split() for line in subprocess.run(["git", "for-each-ref", "--format=%(refname) %(objectname)", "refs/gh-merge-green"],
                                                                 cwd=work, capture_output=True, text=True).stdout.splitlines())
            self.assertNotEqual(base, Path(directory, "pr-head").read_text().strip())
            self.assertEqual(refs, {"refs/gh-merge-green/head": base, "refs/gh-merge-green/7/head": base})

    def test_the_merged_head_refs_are_pruned_after_the_run(self):
        # router-review F3 (#82237): every PR checked left two refs in the shared checkout for good.
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            refs = subprocess.run(["git", "for-each-ref", "refs/gh-merge-green"], cwd=Path(directory) / "work",
                                  capture_output=True, text=True).stdout
            self.assertEqual(refs, "")

    def test_a_fetch_that_fails_with_no_stderr_still_refuses_with_the_reason(self):
        # router-review F1 (#82237): an empty stderr made the grep pipeline fail, and set -e ended the run
        # with the generic "unexpected command failed" instead of the cannot-fetch refusal.
        with tempfile.TemporaryDirectory() as directory:
            real_git = shutil.which("git")
            shim = Path(directory) / "git"
            shim.write_text(f'#!/bin/sh\nfor arg; do [ "$arg" = fetch ] && exit 1; done\nexec {real_git} "$@"\n')
            shim.chmod(0o755)
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            # The check-path gate's read of the base is the first fetch, and refuses with the reason: git's exit.
            refusal = next((line for line in result.stderr.splitlines() if "couldn't read the check paths" in line), "")
            self.assertIn("git fetch of feat-cmux-next failed (exit 1): no output", refusal, result.stderr)
            self.assertNotIn("unexpected command failed", result.stderr)

    def test_a_refused_fetch_leaves_no_temp_file(self):
        # router-review F2 (#82237): the stderr file is in tmp_files, which the EXIT trap removes on every path.
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory) / "tmp"
            tmp.mkdir()
            saved = os.environ.get("TMPDIR")
            os.environ["TMPDIR"] = str(tmp)
            try:
                result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"},
                                                     broken_origin=True)
            finally:
                if saved is None:
                    os.environ.pop("TMPDIR", None)
                else:
                    os.environ["TMPDIR"] = saved
            # The check-path gate's read of the base refuses first, with git's own error, and its stderr file goes too.
            refusal = next((line for line in result.stderr.splitlines() if "couldn't read the check paths" in line), "")
            self.assertIn("no-such-origin.git", refusal, result.stderr)
            self.assertEqual(sorted(p.name for p in tmp.iterdir()), [])

    def test_a_merged_head_that_grows_a_god_type_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/GOD.swift": "x\n"})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertIn("god", result.stderr)
            self.assertIn("--only swift --base", log)

    def test_a_check_path_change_after_the_gate_runs_the_merged_tree_checks_again_before_the_merge(self):
        # The final race (#39725): the merged-tree checks ran on the old tip too, so after the final check-path
        # rerun they run again on the new one before gh pr merge.
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory) / "work"
            os.environ["GH_DISPATCH_HOOK"] = (f"git -C {shlex.quote(str(work))} commit -q --allow-empty -m moved && "
                                              f"git -C {shlex.quote(str(work))} push -q origin feat-cmux-next")
            try:
                result, marker, log = self.run_merge(
                    directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"},
                    helper_kwargs={"check_paths": InstalledHelperRegression.CHECK_PATHS, "fast_gates_base": ANCESTOR,
                                   "fast_gates_runs": [(MERGED_SHA, "success")], "tip_reads": [ANCESTOR, MERGED_SHA],
                                   "compare": InstalledHelperRegression.LANDED})
            finally:
                os.environ.pop("GH_DISPATCH_HOOK", None)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            events = (Path(directory) / "events").read_text().splitlines()
            self.assertEqual(events, ["dispatch", "merge"])
            # The dispatch hook landed a commit on the base: the second merged-tree check ran on it.
            bases = re.findall(r"--only swift --base ([0-9a-f]{40})", log)
            moved = self.git("rev-parse", "feat-cmux-next", cwd=Path(directory) / "work")
            self.assertEqual(len(bases), 2, log)
            self.assertNotEqual(bases[0], bases[1])
            self.assertEqual(bases[1], moved)

    def test_the_merged_tree_checks_time_counts_against_wait(self):
        # The gate's run 1 dispatches and passes; the merged-tree checks then take 8s; the base changes a check
        # path. --wait 375 left at least 370s (one run) only if those 8s are not counted: they are, so no rerun.
        slow = self.GODFILES.replace("#!/usr/bin/env bash\n", "#!/usr/bin/env bash\nsleep 8\n", 1)
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"}, base_script=slow,
                extra_args=("--wait", "375"),
                helper_kwargs={"check_paths": InstalledHelperRegression.CHECK_PATHS, "fast_gates_base": ANCESTOR,
                               "fast_gates_runs": [(MERGED_SHA, "success"), ("e" * 40, "success")],
                               "tip_reads": [MERGED_SHA, MERGED_SHA, "e" * 40],
                               "compare": InstalledHelperRegression.LANDED})
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertEqual((Path(directory) / "events").read_text().splitlines(), ["dispatch"])
            self.assertIn("less than one run", result.stderr)

    def test_a_clean_swift_change_merges_after_the_god_file_check(self):
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertIn("--only swift --base", log)
            self.assertIn("--file Packages/macOS/CmuxNext/Sources/A.swift", log)
            self.assertNotIn("bun", log)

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

    def run_merge_recording_tmp(self, directory, fail_if):
        """run_merge with a git shim that exits 42 when `fail_if` (Python over `args`) holds and a mktemp
        shim that logs each `mktemp -d` directory, one per line; returns the result and the logged paths."""
        real_git, real_mktemp = shutil.which("git"), shutil.which("mktemp")
        made = Path(directory, "made-tmp")
        Path(directory, "git").write_text(
            "#!/usr/bin/env python3\n"
            "import os, sys\n"
            "args = sys.argv[1:]\n"
            f"if {fail_if}:\n"
            "    sys.exit(42)\n"
            f"os.execv({real_git!r}, [{real_git!r}, *args])\n")
        Path(directory, "git").chmod(0o755)
        Path(directory, "mktemp").write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = -d ] && [ \"$#\" -eq 1 ]; then\n"
            f"  d=$({real_mktemp!r} -d); printf '%s\\n' \"$d\" >> {str(made)!r}; printf '%s\\n' \"$d\"\n"
            "else\n"
            f"  exec {real_mktemp!r} \"$@\"\n"
            "fi\n")
        Path(directory, "mktemp").chmod(0o755)
        result, _, _ = self.run_merge(directory, {"Packages/macOS/CmuxNext/Sources/A.swift": "struct A {}\n"})
        recorded = made.read_text().splitlines() if made.exists() else []
        self.assertTrue(recorded, "the mktemp shim recorded no directory")
        return result, recorded

    def test_a_merge_tree_failure_removes_the_merged_tree_temp_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            result, recorded = self.run_merge_recording_tmp(directory, "'merge-tree' in args")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("does not merge cleanly", result.stderr)
            self.assertEqual([p for p in recorded if Path(p).exists()], [], "merged-tree temp directory was left behind")

    def test_an_unexpected_failure_after_the_merge_removes_the_merged_tree_temp_directory(self):
        # Not only the refusals: the EXIT trap's tmp_files cleanup covers every exit, Ctrl-C and SIGTERM too (#50167).
        with tempfile.TemporaryDirectory() as directory:
            result, recorded = self.run_merge_recording_tmp(
                directory, "'show' in args and args[-1].endswith(':scripts/cmux-next/check-no-godfiles.sh')")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("an unexpected command failed", result.stderr)
            self.assertEqual([p for p in recorded if Path(p).exists()], [], "merged-tree temp directory was left behind")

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

    def test_bun_install_output_is_not_blamed_on_the_pr_on_a_red_base(self):
        # cmux#79487 (2026-12-10): the merged tree's output held bun install's lines as well as vp check's, the
        # base's held only vp check's, so a "package.json" bun install printed counted as a new vp red.
        with tempfile.TemporaryDirectory() as directory:
            result, marker, log = self.run_merge(
                directory, {"webviews/Good.tsx": "x\n"},
                base_files={"webviews/BAD.tsx": "x\n", "webviews/INSTALL_NOTE": "x\n"})
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(marker.exists())
            self.assertNotIn("not on the base", result.stderr)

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


FIXTURE_GH = "#!/usr/bin/env python3\n" + textwrap.dedent(r"""
    # A recorded GitHub: routes are (substring of the joined arguments, stdout) in order.
    import json, os, re, sys
    from pathlib import Path
    x = json.loads(Path(os.environ['FIXTURE']).read_text())
    a = sys.argv[1:]
    joined = ' '.join(a)
    with open(os.environ['QUERIES'], 'a') as f: f.write(joined + '\n')
    VALUE = {'--match-head-commit', '--subject', '-t', '--body', '-b', '--body-file', '-F', '--author-email', '-A'}
    FLAGS = {'--squash', '-s', '--merge', '-m', '--rebase', '-r', '--delete-branch', '-d', '--auto', '--admin', '--disable-auto'}
    if a[:2] == ['pr', 'view']:
        merged_now = x.get('merge_lands') and Path(os.environ['MERGE_MARKER']).exists()
        if merged_now and x.get('merged_late'):
            # GitHub reports the merge only on a later read: the first read after the merge is still OPEN.
            seen = Path(os.environ['MERGE_MARKER'] + '.reads')
            merged_now = seen.exists()
            seen.touch()
        print(json.dumps({'headRefOid': x['head'], 'baseRefName': x['base'], 'state': 'MERGED' if merged_now else 'OPEN', 'labels': [],
                          'isCrossRepository': False, 'title': 'fix', 'body': ''}))
    elif a[:2] == ['pr', 'comment']:
        Path(os.environ['MERGE_MARKER'] + '.comment').touch()
    elif a[:2] == ['pr', 'merge']:
        i = 2
        while i < len(a):
            arg = a[i].split('=', 1)[0]
            if arg in VALUE:
                i += 1 if '=' in a[i] else 2
                continue
            if arg in FLAGS or not arg.startswith('-') or arg == '--repo':
                i += 2 if arg == '--repo' else 1
                continue
            # gh's own refusal: one line, then its whole usage text.
            print('unknown flag: ' + a[i], file=sys.stderr)
            for n in range(38):
                print('  usage line %d' % n, file=sys.stderr)
            sys.exit(1)
        if x.get('merge_lands'):
            # The merge goes through, but its answer is lost: the shim handed it to the land executor.
            Path(os.environ['MERGE_MARKER']).write_text(joined)
        if x.get('merge_error'):
            # merge_error_times: only the first N merges refuse (a lint that ends meanwhile); unset, every one does.
            tries = Path(os.environ['MERGE_MARKER'] + '.tries')
            n = int(tries.read_text()) + 1 if tries.exists() else 1
            tries.write_text(str(n))
            if x.get('merge_error_times') is None or n <= x['merge_error_times']:
                print(x['merge_error'], file=sys.stderr)
                sys.exit(1)
        Path(os.environ['MERGE_MARKER']).write_text(joined)
    elif a[:2] == ['run', 'view']:
        print(x['logs'][a[a.index('--job') + 1]])
    elif a[0] == 'api' and any('contents/scripts/ci/check-paths.txt' in arg for arg in a):
        print('gh: Not Found (HTTP 404)', file=sys.stderr)
        sys.exit(1)
    elif a[0] == 'api' and any('/contents/' in arg for arg in a):
        print('HTTP/2.0 200')
    else:
        for needle, out in x['routes']:
            if needle in joined:
                paged = re.search(r'[?&]page=(\d+)', joined)
                pages = isinstance(out, list) and bool(out) and all(isinstance(p, dict) for p in out)
                if '--paginate' in a and '--slurp' not in a and pages:
                    # Real gh without --slurp prints each recorded page object back to back.
                    print(''.join(json.dumps(page) for page in out))
                elif paged and pages and 'per_page=' in joined:
                    # Explicit ?page=N (main_fix_evidence pages itself since #30219): the Nth recorded page,
                    # then the same object with its lists empty, as GitHub answers past the last page.
                    n = int(paged.group(1))
                    print(json.dumps(out[n - 1] if n <= len(out) else
                                     {k: ([] if isinstance(v, list) else v) for k, v in out[0].items()}))
                else:
                    print(out if isinstance(out, str) else json.dumps(out))
                sys.exit(0)
        if a[0] == 'api' and '/files' in joined:
            print('docs/README.md')
            sys.exit(0)
        if a[0] == 'api':
            print('[]')
            sys.exit(0)
        sys.exit(2)
    """)

LINT = "cmux-next checks (god files, concurrency, crash safety, l10n)"
TIP = "1" * 40


def lint_job(job_id, run_id, sha, conclusion="failure"):
    steps = [{"name": "Set up runner", "status": "completed", "conclusion": "success"},
             {"name": "Main-thread concurrency", "status": "completed", "conclusion": "success"},
             {"name": "Type scale", "status": "completed", "conclusion": "success"},
             {"name": "God files and types (Swift)", "status": "completed", "conclusion": "success"},
             {"name": "Fail on any red check", "status": "completed", "conclusion": conclusion}]
    return {"id": job_id, "run_id": run_id, "head_sha": sha, "name": LINT, "status": "completed",
            "conclusion": conclusion, "steps": steps}


def lint_log(*red):
    lines = []
    for step in red:
        lines.append(f"{LINT}\t{step}\t2026-10-19T19:31:23.4759936Z Sources/Next/View.swift:41: {step} finding")
        lines.append(f"{LINT}\t{step}\t2026-10-19T19:31:23.4759936Z ##[error]Process completed with exit code 1.")
    lines.append(f"{LINT}\tFail on any red check\t2026-10-19T19:35:08.4268790Z ##[error]Process completed with exit code 1.")
    return "\n".join(lines)


class BaseRedAndReasonRegression(unittest.TestCase):
    """2026-10-19: three good merges were refused, and agents fell back to bare gh pr merge.

    #21807: its cmux-next checks (lint) job was red, and red on feat-cmux-next too, but lint
    never reached the base comparison. #21729: "no base verdict" with nothing about what was
    missing. cmuxterm-hq#2554: `--sha` went through to gh pr merge, whose usage text buried
    the reason under `| tail -5`."""

    def run_case(self, *, base_lint="failure", base_red=("Main-thread concurrency", "Type scale"),
                 head_red=("Main-thread concurrency",), args=("--full", "--squash"), merge_error=None, ci_status="success",
                 lint_conclusion="failure", merge_lands=False, merged_late=False, land_status=None, merge_error_times=None,
                 extra_env=None):
        with tempfile.TemporaryDirectory() as directory:
            directory = Path(directory)
            # The land status a handoff reads (LAND_ROW_WHY): this fixture's, never the host's real cmux-gh.
            reader = directory / "land-reader"
            (directory / "land-status.json").write_text(json.dumps(land_status) if land_status is not None else "")
            reader.write_text("#!/bin/sh\n[ -s \"$(dirname \"$0\")/land-status.json\" ] || exit 1\n"
                              "cat \"$(dirname \"$0\")/land-status.json\"\n")
            reader.chmod(0o755)
            marker = directory / "merged"
            queries = directory / "queries"
            head_lint = lint_job(7, 900, HEAD, lint_conclusion)
            base_job = lint_job(8, 41, TIP, base_lint)
            check = lambda job, sha: {"id": job["id"], "name": LINT, "status": "completed", "conclusion": job["conclusion"],
                                      "head_sha": sha, "app": {"slug": "github-actions"},
                                      "details_url": f"https://github.com/manaflow-ai/cmux/actions/runs/{job['run_id']}/job/{job['id']}"}
            head_checks = [{"id": 1, "name": "ci-status", "status": "completed", "conclusion": ci_status,
                            "app": {"slug": "github-actions"}}, check(head_lint, HEAD)]
            routes = [
                [f"commits/{HEAD}/check-runs", [{"check_runs": head_checks}]],
                [f"commits/{TIP}/check-runs", [{"check_runs": [check(base_job, TIP)] if base_lint else []}]],
                ["workflows/cmux-next.yml/runs", {"workflow_runs": [
                    {"id": 900, "status": "completed", "conclusion": lint_conclusion, "run_attempt": 1,
                     "head_sha": HEAD, "event": "pull_request"}]}],
                ["actions/runs/900/jobs", [{"jobs": [head_lint]}]],
                ["actions/runs/900", {"id": 900, "workflow_id": 7}],
                ["actions/runs/41", {"id": 41, "workflow_id": 7}],
                ["actions/jobs/7", head_lint],
                ["actions/jobs/8", base_job],
                ["commits?sha=feat-cmux-next", [{"sha": TIP}]],
                ["/compare/", {"merge_base_commit": {"sha": TIP}}],
                ["actions/workflows/7/runs", {"workflow_runs": []}],
            ]
            fixture = directory / "fixture.json"
            fixture.write_text(json.dumps({"head": HEAD, "base": "feat-cmux-next", "routes": routes,
                                           "logs": {"7": lint_log(*head_red), "8": lint_log(*base_red)},
                                           "merge_error": merge_error, "merge_lands": merge_lands,
                                           "merged_late": merged_late, "merge_error_times": merge_error_times}))
            gh = directory / "gh"
            gh.write_text(FIXTURE_GH)
            gh.chmod(0o755)
            result = subprocess.run(
                [str(ROOT / "scripts/gh-merge-green"), "manaflow-ai/cmux#42", *args],
                env={**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"], "FIXTURE": str(fixture),
                     "MERGE_MARKER": str(marker), "QUERIES": str(queries), "GH_MERGE_GREEN_NO_AUTO_UPDATE": "1",
                     "GH_MERGE_GREEN_LAND_READER": str(reader), "GH_MERGE_GREEN_MERGED_REREAD_S": "0",
                     "GH_MERGE_GREEN_LINT_NAP_S": "0", **(extra_env or {})},
                capture_output=True, text=True)
            merged = marker.read_text() if marker.exists() else None
            return result, merged, queries.read_text() if queries.exists() else ""

    def tail(self, result, lines=5):
        return "\n".join(result.stderr.strip().splitlines()[-lines:])

    def test_a_lint_red_the_base_tip_has_too_merges(self):
        # #21807 at fba65e653cc: the same lint steps were red on feat-cmux-next.
        result, merged, _ = self.run_case()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertIn(f"excused '{LINT}'", result.stderr)
        self.assertIn(TIP[:10], result.stderr)

    def test_a_lint_red_the_base_does_not_have_names_check_sha_and_base(self):
        result, merged, _ = self.run_case(head_red=("Main-thread concurrency", "God files and types (Swift)"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        tail = self.tail(result)
        self.assertIn(LINT, tail)
        self.assertIn(HEAD[:10], tail)
        self.assertIn("God files and types (Swift)", result.stderr)
        self.assertIn(f"base tip {TIP[:10]}", result.stderr)

    def test_override_waives_a_lint_red_the_base_does_not_have(self):
        # #22203 (2026-10-20) made a red lint check waivable by --override; risk evidence stays unwaivable.
        reason = "the lint lane is a known base failure unrelated to this change"
        result, merged, _ = self.run_case(head_red=("God files and types (Swift)",),
                                          args=("--full", "--override", reason, "--squash"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertIn("--override waives", result.stderr)

    def test_no_base_verdict_says_what_was_missing(self):
        # #21729: the checks job never runs on feat-cmux-next pushes.
        result, merged, _ = self.run_case(base_lint=None)
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertIn(f"no feat-cmux-next verdict", result.stderr)
        self.assertIn(f"base tip ({TIP[:10]}", result.stderr)
        self.assertIn(HEAD[:10], self.tail(result))

    def test_sha_flag_pins_the_head_instead_of_reaching_gh(self):
        # cmuxterm-hq#2554: `--sha <head>` reached gh pr merge, which printed its usage and refused.
        result, merged, _ = self.run_case(ci_status="success", lint_conclusion="success", base_lint=None,
                                          head_red=(), args=("--full", "--sha", HEAD, "--squash"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertNotIn("--sha", merged)

    def test_a_pinned_head_that_moved_refuses_before_any_check(self):
        result, merged, queries = self.run_case(lint_conclusion="success", args=("--full", "--sha", "b" * 40, "--squash"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertIn("b" * 10, self.tail(result))
        self.assertIn(HEAD[:10], self.tail(result))
        self.assertNotIn("check-runs", queries)

    def test_an_unknown_option_refuses_before_querying_github(self):
        result, merged, queries = self.run_case(lint_conclusion="success", args=("--full", "--bogus", "--squash"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertIn("--bogus", self.tail(result))
        self.assertEqual(queries, "")

    def test_a_github_merge_refusal_keeps_its_reason_in_the_last_lines(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error="X Pull request manaflow-ai/cmux#42 is not mergeable: the merge commit cannot be cleanly created.\nhint one\nhint two\nhint three\nhint four")
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertIn("is not mergeable", self.tail(result))
        self.assertIn(HEAD[:10], self.tail(result))

    LAND_HANDOFF = ("gh-quota: cosmic-gray is chat-only (leo-mac): this merge is judged and merged on the land executor, not here\n"
                    "gh-quota: cmux-gh land gave no answer in 140s; manaflow-ai/cmux#42 may be on the land queue: do not re-run "
                    "(read it: cmux-gh land status manaflow-ai/cmux#42)")

    def summary(self, result):
        return [line for line in result.stderr.splitlines() if line.startswith("gh-merge-green:")]

    def test_a_merge_whose_answer_was_lost_reports_merged(self):
        # 2026-12-12, cmux-infra#6606: the land executor merged it at 22:12:35Z, and gh-merge-green, whose
        # merge call stopped listening after 140 s, printed "not merged ... refused".
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.LAND_HANDOFF, merge_lands=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("gh-merge-green: merged", self.summary(result)[0])

    def test_a_merge_handed_to_the_land_executor_ends_on_the_handoff_not_refused(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.LAND_HANDOFF)
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("handed off to the land executor", self.summary(result)[0])
        self.assertIn("cmux-gh land status manaflow-ai/cmux#42", result.stderr)

    # 2026-12-13, cmux-infra#6788: merged at 06:25Z (d7fd3351), and gh-merge-green printed "refused ...: no error
    # text": the shim's stderr held only its own progress lines, and GitHub said OPEN on the one read after the merge.
    def test_a_merge_with_no_error_text_that_github_reports_merged_late_reports_merged(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_WAIT + self.SHIM_CHAT, merge_lands=True, merged_late=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("gh-merge-green: merged", self.summary(result)[0])

    def test_a_merge_with_no_error_text_ends_unknown_not_refused(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_WAIT + self.SHIM_CHAT)
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("handed to the land executor; outcome pending", self.summary(result)[0])
        self.assertIn("cmux-gh land status manaflow-ai/cmux#42", self.summary(result)[0])

    # 2026-12-13, cmux#82037 and cmuxterm-hq#56198 (merged 07:10:03Z after "refused ... reach: land-local -> HOST"):
    # the only text was reach's banner "reach: land-local -> land-executor", read as the reason.
    def test_a_bare_reach_banner_is_no_reason_and_ends_unknown_not_refused(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_CHAT + "reach: land-local -> land-executor\n")
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("handed to the land executor; outcome pending", self.summary(result)[0])

    def test_a_land_executor_that_answered_with_a_refusal_still_refuses(self):
        # Only the shim's "no answer ... may be on the land queue" is a handoff (review of #81865, F1).
        result, merged, _ = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error="gh-quota: cosmic-gray is chat-only (leo-mac): this merge is judged and merged on the land executor, not here\n"
                        "cmux-gh land: refused manaflow-ai/cmux#42: required check lint failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotEqual(result.returncode, 75)
        self.assertIn("refused", result.stderr)

    # 2026-12-13, cmux#81583 and cmux#81602: the land's stderr held its timing lines before and after its verdict, and
    # gh-merge-green printed "refused ...: land-judge (step):     _controller_fetch 1.2 s (at 1.4 s)" as the reason.
    LAND_TIMING = ("  land-judge (step):     _controller_fetch 1.2 s (at 1.4 s)\n"
                   "  land-judge (progress): 361 s into this merge check; now in its own rules (no child process)\n"
                   "  land-judge (note): run 1 / 'lint': the classifier names no failing test for it\n")

    def refusal_line(self, result):
        lines = [line for line in result.stderr.splitlines() if line.startswith("not merged: cmux-gh land refused")]
        self.assertTrue(lines, result.stderr)
        return lines[-1]

    def test_the_land_judges_verdict_is_the_reason_not_its_timing_lines(self):
        result, merged, _ = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error=self.LAND_TIMING
            + "  land-judge: refused [red_not_excused]: [base-red-not-yours] 'lint'; next: cmux-gh wait run manaflow-ai/cmux/1\n"
            + "  land-judge (step): classifier_refusal 245.5 s (at 410.1 s)\n"
            + "  land_judge: CI reads from the controller's rollup: 6; GitHub fallbacks: 28\n")
        self.assertNotEqual(result.returncode, 0)
        line = self.refusal_line(result)
        self.assertIn("land-judge: refused [red_not_excused]", line)
        self.assertNotIn("_controller_fetch", line)

    def test_githubs_own_refusal_after_a_land_judge_pass_is_the_reason(self):
        result, merged, _ = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error=self.LAND_TIMING
            + "  land-judge (pass): ok: manaflow-ai/cmux#42 may merge at abc\n"
            + "  GitHub refused manaflow-ai/cmux#42 for its base-branch policy (not land-judge): see the PR's merge box\n")
        self.assertNotEqual(result.returncode, 0)
        line = self.refusal_line(result)
        self.assertIn("GitHub refused manaflow-ai/cmux#42 for its base-branch policy", line)
        self.assertNotIn("land-judge (step)", line)

    # The shim's stderr as cmux#81744 and cmux#81676 printed it (2026-12-12): its hub-wait progress, its chat-only
    # handoff, then the land's state line. gh-merge-green read the first of these as gh's refusal reason.
    SHIM_WAIT = "gh-quota: waiting up to 80s for the gh hub (pid 78144) to judge this call; the judgment runs there, not here\n"
    SHIM_CHAT = ("gh-quota: cosmic-gray is chat-only (leo-mac): this merge is judged and merged on the land executor, not here: "
                 "cmux-gh land manaflow-ai/cmux#42 --wait 140 --max 140\n")

    def shim_state(self, state):
        return (f"gh-quota: manaflow-ai/cmux#42: {state}; do not re-run here (read it: cmux-gh land status manaflow-ai/cmux#42; "
                "wait: cmux-gh wait pr manaflow-ai/cmux#42 --until merged)")

    def test_a_merge_still_going_on_the_executor_ends_handed_off_not_refused(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_WAIT + self.SHIM_CHAT + self.shim_state("still going on the executor"))
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("handed off to the land executor", self.summary(result)[0])
        self.assertIn("cmux-gh land status manaflow-ai/cmux#42", self.summary(result)[0])

    def test_a_handoff_names_the_land_rows_newest_refusal(self):
        # cmuxterm-hq#56154, 2026-12-13 05:10-05:35Z: handed off, then parked 25 min with only "read it: cmux-gh land
        # status" on screen; the row's why (checks_running: merge lints running detached) was in land status alone.
        why = ("gh-quota: waiting up to 80s for the gh hub (pid 1733472) to judge this call; the judgment runs there, not here "
               "land-judge (step): _controller_fetch 1.1 s (at 1.5 s) checks still running: merge lints running detached "
               "on HOST for 3 s under its own bound")
        status = {"entries": [{"key": "a", "state": "merged", "refused": {"code": "old", "why": "an older row"}},
                              {"key": "b", "state": "waiting", "refused": {"code": "checks_running", "why": why}}]}
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_WAIT + self.SHIM_CHAT + self.shim_state("still going on the executor"),
                                          land_status=status)
        self.assertEqual(result.returncode, 75, result.stderr)
        line = self.summary(result)[0]
        self.assertIn("handed off to the land executor", line)
        self.assertIn("the land row's newest refusal: waiting: checks_running: checks still running: merge lints running "
                      "detached on HOST", line)
        self.assertNotIn("gh hub", line)
        self.assertNotIn("_controller_fetch", line)

    def test_a_handoff_with_no_readable_land_status_says_only_the_handoff(self):
        result, merged, _ = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                          merge_error=self.SHIM_WAIT + self.SHIM_CHAT + self.shim_state("still going on the executor"))
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("newest refusal", self.summary(result)[0])

    # cmux-infra#6960 at f050c502 (2026-12-13 11:48Z): the land refused only because its merge lints were still running
    # detached (about 25 s, verdict due in 888 s), and gh-merge-green refused at once. The same head merged 2 min later.
    LINT_RUNNING = ("land executor: manaflow-ai/cmux#42 not merged: (ceiling, row waiting) land-judge: refused: checks still "
                    "running at f050c50207af4d4c443d48d1408b900e501a2dac: merge lints (repo-wide lints on the merge) on the merge "
                    "with base 6f07120aae72: running detached on datapacket-1 for 12 s under its own bound (pid 2845149); such "
                    "runs here take about 25 s; its verdict is kept by (head, base), and the judgment after it ends reads it: "
                    "verdict by 12:01:54Z at the latest (888 s)\n")

    def merge_calls(self, queries):
        return sum(1 for line in queries.splitlines() if line.startswith("pr merge"))

    def test_a_refusal_for_merge_lints_still_running_waits_them_out_and_merges(self):
        result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                merge_error=self.LINT_RUNNING, merge_error_times=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertEqual(self.merge_calls(queries), 2, queries)
        self.assertIn("merge lints are still running", result.stderr)

    def test_merge_lints_that_never_finish_refuse_after_a_bounded_retry(self):
        result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                merge_error=self.LINT_RUNNING)
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertEqual(self.merge_calls(queries), 8, queries)  # lint_tries_max
        self.assertIn("checks still running", self.refusal_line(result))

    # cmuxterm-hq#56454 at 853a6e92 (2026-12-13 13:24Z, 13:36Z, 13:46Z): `cmux-gh wait --until landable` passed, then the
    # judge refused on its own detached lint run in other words (a note line, an elided sha, `verdict by HH:MM:SSZ`), so
    # the merge stopped at once each time; the verdict came back clean 72 s later. Same wait, other wording.
    JUDGE_LINT_RUN = ("  land-judge (note): waiting on merge lints (Go compile on the merge, Skills: signal-by-name and fleet rules, "
                      "Skills: subprocess with no timeout): the judge's own detached lint run on datapacket-1, not a GitHub check "
                      "(pid 21865, 0 s old, verdict by 13:27:57Z at the latest; such runs here take about 196 s)\n"
                      "  land-judge: refused [checks_running]: [never-without-ci] checks still running at 853a6e\u2026; next: "
                      "cmux-gh wait file ~/.cache/land-judge/doc-lints/verdict-by-merge/532fa188135eca35b3944a7dbf6c95a9\u2026 "
                      "(why: guard-why)\n")

    def test_the_judges_own_detached_lint_run_is_waited_out_and_merges(self):
        result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                merge_error=self.JUDGE_LINT_RUN, merge_error_times=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertEqual(self.merge_calls(queries), 2, queries)
        self.assertIn("merge lints are still running", result.stderr)

    def test_a_judge_lint_run_that_never_finishes_refuses_after_a_bounded_retry(self):
        result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                merge_error=self.JUDGE_LINT_RUN)
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)
        self.assertEqual(self.merge_calls(queries), 8, queries)  # lint_tries_max

    # cmuxterm-hq#56610 at da8fd214 (2026-12-13 16:57-17:32Z): every try was refused on the judge's own detached lint
    # run, because the verdict is kept by (head, base) and main moved between tries, so each try started a new run
    # (verdict-by-merge/35f1fef1...json came back clean at 17:20Z; that run started at 17:17Z). gh-merge-green
    # stopped after its third try, 1241 s in; the same head merged on the next run's second try. A running judge lint
    # is waited out on every try within --wait, not only on the first two.
    def test_a_judge_lint_run_refused_on_three_tries_as_the_base_moves_still_merges(self):
        result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                merge_error=self.JUDGE_LINT_RUN, merge_error_times=3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertEqual(self.merge_calls(queries), 4, queries)

    def test_a_kept_verdict_file_ends_the_lint_nap_at_once(self):
        # The refusal names its verdict file (elided); once the judge keeps it on this host, the retry need not sleep
        # out the whole nap (here 120 s).
        import time
        with tempfile.TemporaryDirectory() as kept:
            refusal = self.JUDGE_LINT_RUN.replace("~/.cache/land-judge/doc-lints/verdict-by-merge", kept)
            verdict = Path(kept) / "532fa188135eca35b3944a7dbf6c95a9ffff.json"
            # The judge keeps the verdict after it refused: a background writer keeps it again each second (review F1 on
            # cmux#82475: one write at a fixed 4 s raced the first refusal, which only a verdict newer than it ends).
            writer = subprocess.Popen(["sh", "-c", f"while :; do echo '{{\"refusal\": null}}' > '{verdict}'; sleep 1; done"])
            try:
                started = time.monotonic()
                result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                        merge_error=refusal, merge_error_times=1,
                                                        extra_env={"GH_MERGE_GREEN_LINT_NAP_S": "120"})
                took = time.monotonic() - started
            finally:
                writer.kill()
                writer.wait()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertEqual(self.merge_calls(queries), 2, queries)
        self.assertIn("kept its lint verdict", result.stderr)
        self.assertLess(took, 60, result.stderr)

    def test_a_verdict_kept_before_the_refusal_does_not_end_the_nap(self):
        # review F1 on cmux#82475: a verdict file the judge already had when it refused is not a new verdict, so the
        # retry still waits its nap instead of running back to back.
        import time
        with tempfile.TemporaryDirectory() as kept:
            verdict = Path(kept) / "532fa188135eca35b3944a7dbf6c95a9ffff.json"
            verdict.write_text('{"refusal": null}')
            os.utime(verdict, (time.time() - 600, time.time() - 600))
            refusal = self.JUDGE_LINT_RUN.replace("~/.cache/land-judge/doc-lints/verdict-by-merge", kept)
            started = time.monotonic()
            result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                    merge_error=refusal, merge_error_times=1,
                                                    extra_env={"GH_MERGE_GREEN_LINT_NAP_S": "6"})
            took = time.monotonic() - started
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("kept its lint verdict", result.stderr)
        self.assertGreaterEqual(took, 5, result.stderr)

    def test_an_unusable_verdict_prefix_falls_back_to_the_plain_nap(self):
        # review F3 on cmux#82475: a refusal whose verdict file is in no directory on this host waits its plain nap,
        # then retries; it neither fails nor retries at once.
        import time
        with tempfile.TemporaryDirectory() as gone:
            refusal = self.JUDGE_LINT_RUN.replace("~/.cache/land-judge/doc-lints/verdict-by-merge",
                                                  str(Path(gone) / "no-such-dir"))
            started = time.monotonic()
            result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                    merge_error=refusal, merge_error_times=1,
                                                    extra_env={"GH_MERGE_GREEN_LINT_NAP_S": "6"})
            took = time.monotonic() - started
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNotNone(merged)
        self.assertEqual(self.merge_calls(queries), 2, queries)
        self.assertNotIn("kept its lint verdict", result.stderr)
        self.assertGreaterEqual(took, 5, result.stderr)

    def test_a_short_lint_nap_is_not_rounded_up_to_the_poll_step(self):
        # review F2 on cmux#82475: the nap polled in 5 s sleeps, so a 1 s nap slept 5 s on each try.
        import time
        with tempfile.TemporaryDirectory() as kept:
            refusal = self.JUDGE_LINT_RUN.replace("~/.cache/land-judge/doc-lints/verdict-by-merge", kept)
            started = time.monotonic()
            result, merged, queries = self.run_case(lint_conclusion="success", base_lint=None, head_red=(),
                                                    merge_error=refusal, merge_error_times=3,
                                                    extra_env={"GH_MERGE_GREEN_LINT_NAP_S": "1"})
            took = time.monotonic() - started
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.merge_calls(queries), 4, queries)
        # three 1 s naps: about 3 s of sleep, never three 5 s steps (15 s)
        self.assertLess(took, 12, result.stderr)

    def test_checks_running_for_a_github_check_tries_the_merge_once(self):
        result, merged, queries = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error="  land-judge: refused [checks_running]: [never-without-ci] checks still running at 853a6e\u2026: "
                        "Tooling tests; next: cmux-gh wait pr manaflow-ai/cmux#42 --until landable\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.merge_calls(queries), 1, queries)

    def test_any_other_refusal_tries_the_merge_once(self):
        result, merged, queries = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error="  land-judge: refused [red_not_excused]: [base-red-not-yours] 'lint'; next: cmux-gh wait run manaflow-ai/cmux/1\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.merge_calls(queries), 1, queries)

    def test_a_merge_kept_for_the_daemon_ends_queued_not_refused(self):
        result, merged, _ = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error=self.SHIM_CHAT + self.shim_state("kept in this host's land requests; the daemon forwards it"))
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertNotIn("refused", result.stderr)
        self.assertIn("queued in this host's land requests", self.summary(result)[0])

    def test_a_land_stop_refuses_with_its_own_reason_not_the_shims_progress(self):
        result, merged, _ = self.run_case(
            lint_conclusion="success", base_lint=None, head_red=(),
            merge_error=self.SHIM_WAIT + self.SHIM_CHAT + "cmux-gh land: refused manaflow-ai/cmux#42: required check lint failed\n"
                        + self.shim_state("stopped (its reason is above)"))
        self.assertNotEqual(result.returncode, 0)
        self.assertNotEqual(result.returncode, 75)
        self.assertIn(f"refused manaflow-ai/cmux#42 at {HEAD}: cmux-gh land: refused manaflow-ai/cmux#42: required check lint failed",
                      result.stderr)
        self.assertNotIn(f"at {HEAD}: gh-quota:", result.stderr)

    def test_a_refusal_prints_no_generic_trap_line(self):
        # bash 3.2 runs the ERR trap inside $(...) even under `if !`, so a failed base
        # comparison printed the generic "inspect the failed GitHub query" line first.
        result, _, _ = self.run_case(ci_status="failure", lint_conclusion="success", base_lint=None, head_red=())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("'ci-status'", self.tail(result))
        self.assertNotIn("inspect the failed GitHub query", result.stderr)

    def test_dry_run_runs_every_gate_and_merges_nothing(self):
        result, merged, queries = self.run_case(args=("--full", "--dry-run", "--squash"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIsNone(merged)
        self.assertIn("dry-run", result.stdout + result.stderr)
        self.assertIn(f"excused '{LINT}'", result.stderr)
        self.assertNotIn("pr merge", queries)

    def test_dry_run_still_refuses_red(self):
        result, merged, _ = self.run_case(args=("--full", "--dry-run"), head_red=("God files and types (Swift)",))
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(merged)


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
        rest_quota=False,
        busy_once=False,
        statuses_rest_error=False,
        hub_slow_merge_once=False,
        merge_refusal="",
        checks_rest_forbidden=False,
        checks_graphql="",
    ):
        # checks_graphql: "" (no check-suite answer), "pages" (two pages of suites, ci-status green on the
        # second), "pages-red" (the same, ci-status red on the second), or "errors" (a GraphQL error).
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
                    if [ "{int(busy_once)}" = 1 ] && [ ! -e "$GH_FAKE_LOG.busy" ]; then
                      : > "$GH_FAKE_LOG.busy"
                      echo "gh-quota: refused: all 2 of this host's login request slots (login_concurrency, machines/gh-quota.json) stayed busy for 10 s; next: retry in a few seconds" >&2
                      exit 1
                    fi
                    if [ "$1" = pr ] && [ "$2" = view ]; then
                      if [ "{int(metadata_quota)}" = 1 ]; then
                        echo "GraphQL: {metadata_error}" >&2
                        exit 1
                      fi
                      printf '{{"headRefOid":"{HEAD}","baseRefName":"main","labels":[],"isCrossRepository":{str(fork).lower()}}}\\n'
                      exit 0
                    fi
                    if [ "$1" = pr ] && [ "$2" = merge ]; then
                      if [ "{int(hub_slow_merge_once)}" = 1 ] && [ ! -e "$GH_FAKE_LOG.hub" ]; then
                        : > "$GH_FAKE_LOG.hub"
                        echo "gh-quota: waiting up to 80s for the gh hub (pid 1) to judge this call; the judgment runs there, not here" >&2
                        echo "gh-quota: still waiting on the gh hub (pid 1) after 30s of 80s" >&2
                        echo "gh-quota: the gh hub (pid 1) is still running this call after 90s; not judged again here (a second judgment doubles the wait). Its fork finishes on its own and records its answer: run the call again, or follow it with: ps -p 1" >&2
                        exit 75
                      fi
                      if [ -n "{merge_refusal}" ]; then
                        echo "gh-quota: waiting up to 80s for the gh hub (pid 1) to judge this call; the judgment runs there, not here" >&2
                        echo "{merge_refusal}" >&2
                        exit 1
                      fi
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
                    if [ "$1" = auth ] && [ "$2" = status ]; then
                      # An App installation token: gh names the account, then exits 1 on the scopes it cannot read.
                      echo "  - Logged in to github.com account cmux-agents-lanes[bot] (GH_TOKEN)" >&2
                      echo "  X Failed to read token scopes" >&2
                      exit 1
                    fi
                    if [ "$1" = api ] && [ "$2" = graphql ] && printf '%s' "$*" | grep -q checkSuites \\
                       && [ -n "{checks_graphql}" ]; then
                      if [ "{checks_graphql}" = errors ]; then
                        printf '%s\\n' '{{"errors":[{{"message":"suites unavailable"}}]}}'
                        exit 0
                      fi
                      if ! printf '%s' "$*" | grep -q 'after=C1'; then
                        printf '%s\\n' '{{"data":{{"repository":{{"object":{{"checkSuites":{{"nodes":[{{"id":"S1","app":{{"slug":"vercel"}},"checkRuns":{{"nodes":[],"pageInfo":{{"hasNextPage":false}}}}}}],"pageInfo":{{"hasNextPage":true,"endCursor":"C1"}}}}}}}}}}}}'
                        exit 0
                      fi
                      conclusion=SUCCESS
                      [ "{checks_graphql}" = pages-red ] && conclusion=FAILURE
                      printf '{{"data":{{"repository":{{"object":{{"checkSuites":{{"nodes":[{{"id":"S2","app":{{"slug":"github-actions"}},"checkRuns":{{"nodes":[{{"databaseId":7,"name":"ci-status","status":"COMPLETED","conclusion":"%s"}}],"pageInfo":{{"hasNextPage":false}}}}}}],"pageInfo":{{"hasNextPage":false,"endCursor":"C2"}}}}}}}}}}}}\\n' "$conclusion"
                      exit 0
                    fi
                    if [ "$1" = api ] && [ "$2" = graphql ]; then
                      # A commit with no legacy status contexts: GitHub answers status: null.
                      jqexpr=""
                      prev=""
                      for arg in "$@"; do
                        [ "$prev" = --jq ] && jqexpr="$arg"
                        prev="$arg"
                      done
                      printf '%s' '{{"data":{{"repository":{{"object":{{"status":null}}}}}}}}' | jq -c "$jqexpr"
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
                          if [ "{int(rest_quota)}" = 1 ]; then
                            echo "gh: API rate limit exceeded for user ID 1. (HTTP 403)" >&2
                            exit 1
                          fi
                          cat <<'JSON'
                    {{"number":123,"state":"open","head":{{"sha":"{HEAD}","repo":{{"full_name":"{head_repo}"}}}},"base":{{"ref":"main","repo":{{"full_name":"example/repo"}}}},"labels":[]}}
                    JSON
                          ;;
                        repos/example/repo/contents/*)
                          printf 'HTTP/1.1 404 Not Found\\n'
                          exit 1
                          ;;
                        repos/example/repo/commits/*/check-runs*)
                          if [ "{int(checks_rest_forbidden)}" = 1 ]; then
                            echo 'gh: Resource not accessible by integration (HTTP 403)' >&2
                            exit 1
                          fi
                          printf '[{{"check_runs":[{{"id":1,"name":"ci-status","status":"completed","conclusion":"success","app":{{"slug":"github-actions"}}}}]}}]\\n'
                          ;;
                        repos/example/repo/commits/*/statuses*)
                          if [ "{int(statuses_rest_error)}" = 1 ]; then
                            echo 'gh: HTTP 502' >&2
                            exit 1
                          fi
                          printf '[]\\n'
                          ;;
                        repos/example/repo/pulls/123/files*)
                          printf ''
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
                "GH_MERGE_GREEN_BUSY_PAUSE": "0",
            })
            result = subprocess.run(
                [str(helper), "example/repo#123", *merge_args],
                cwd=ROOT,
                env=env,
                text=True,
                capture_output=True,
            )
            calls = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
            return result, calls

    def test_quota_error_uses_rest_for_metadata_and_merges_only_through_the_land(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",), merge_quota=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any("repos/example/repo/pulls/123" in call for call in calls))
        self.assertFalse(any("pulls/123/merge" in call for call in calls), calls)
        self.assertTrue(any(call.startswith("pr merge 123 ") and f"--match-head-commit {HEAD}" in call for call in calls))

    def test_a_busy_gh_quota_slot_is_waited_out_not_refused(self):
        # gh-quota refuses a read when both of the host's login slots stay busy for 10 s. That is a wait, not an
        # unreadable pull request: cmux#79487's merge refused "not green: cannot read" on it (2026-12-10).
        result, calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                              busy_once=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("cannot read", result.stderr)
        self.assertTrue(calls[0].startswith("pr view"))
        self.assertEqual(calls[0], calls[1])  # the refused read, then the same read again
        self.assertTrue(any(call.startswith("pr merge") for call in calls))

    def test_a_merge_the_gh_hub_never_judged_in_time_is_asked_again(self):
        # cmux#81680 (2026-12-12 ~20:46Z): the shim's hub wait expired on the final gh pr merge (exit 75: gh never
        # ran), and gh-merge-green refused the merge. The merge is pinned to the head, so asking again is safe.
        result, calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                              hub_slow_merge_once=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sum(call.startswith("pr merge") for call in calls), 2, calls)

    def test_a_refused_merge_names_ghs_reason_not_the_shims_wait_note(self):
        # cmux#81680: the only reason shown was "gh-quota: waiting up to 80s for the gh hub ...", the shim's note.
        result, _calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                               merge_refusal="Pull request is not mergeable: base branch policy")
        self.assertNotEqual(result.returncode, 0)
        refusal = next(line for line in result.stderr.splitlines() if line.startswith("not merged:"))
        self.assertIn("Pull request is not mergeable", refusal)
        self.assertNotIn("gh-quota:", refusal)

    def test_a_commit_with_no_status_contexts_reads_as_zero_through_the_graphql_fallback(self):
        # GitHub answers status: null for a commit that has check runs but no
        # legacy status contexts. That is zero contexts, not an unreadable head.
        result, calls = self.run_rest_fixture(merge_args=("--squash",), statuses_rest_error=True, merge_quota=False)
        self.assertNotIn("cannot read status contexts", result.stderr)
        self.assertTrue(any(call.startswith("api graphql") for call in calls))
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_check_runs_the_token_cannot_read_over_rest_are_read_from_every_graphql_page(self):
        # cmuxterm-hq#56517 at 9ed8693e (2026-12-13): the lanes App has no checks:read there (REST 403), and the
        # head carried 124 check suites, so the one-page GraphQL fallback refused "cannot read checks" twice.
        result, calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                              checks_rest_forbidden=True, checks_graphql="pages")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("cannot read checks", result.stderr)
        suite_reads = [call for call in calls if call.startswith("api graphql") and "checkSuites" in call]
        self.assertEqual(len(suite_reads), 2, suite_reads)
        self.assertIn("after=C1", suite_reads[1])
        self.assertTrue(all("expr=" + HEAD in call for call in suite_reads))

    def test_a_red_check_on_a_later_graphql_page_still_refuses(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                              checks_rest_forbidden=True, checks_graphql="pages-red")
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(call.startswith("pr merge") or "pulls/123/merge" in call for call in calls))

    def test_an_unreadable_check_list_names_the_403_the_app_and_the_permission(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",), metadata_quota=False, merge_quota=False,
                                              checks_rest_forbidden=True, checks_graphql="errors")
        self.assertNotEqual(result.returncode, 0)
        refusal = next(line for line in result.stderr.splitlines() if line.startswith("not green: cannot read checks"))
        self.assertIn("HTTP 403", refusal)
        self.assertIn("cmux-agents-lanes[bot]", refusal)
        self.assertIn("checks:read", refusal)
        self.assertIn("suites unavailable", refusal)
        self.assertNotIn("restore GitHub API access", result.stderr)
        self.assertFalse(any(call.startswith("pr merge") for call in calls))

    def test_a_rate_limited_land_never_falls_back_to_a_rest_merge(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash", "--delete-branch"))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse([line for line in result.stderr.splitlines() if line.startswith("gh-merge-green: merged")])
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_quota_error_with_wrong_explicit_head_fails_closed(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--squash", "--match-head-commit", "b" * 40)
        )
        self.assertNotEqual(result.returncode, 0)
        # The pinned head is checked against the PR's before any gate or merge.
        self.assertIn("not the expected " + "b" * 40, result.stderr)
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_quota_error_on_graphql_and_rest_refuses_as_rate_limited(self):
        result, calls = self.run_rest_fixture(merge_args=("--squash",), rest_quota=True)
        self.assertEqual(result.returncode, 75, result.stderr)
        self.assertIn("rate-limited:", result.stderr)
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_rest_fork_metadata_accepts_explicit_exact_head_trust(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--trust-fork-head", HEAD, "--squash"), fork=True, merge_quota=False
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(any("pulls/123" in call for call in calls))
        self.assertTrue(any("pr comment" in call for call in calls))

    def test_merge_flags_are_named_and_not_passed_to_the_land(self):
        result, calls = self.run_rest_fixture(
            merge_args=("--merge",), metadata_quota=False, merge_quota=False
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("merge flags (--merge) are not passed on", result.stderr)
        self.assertFalse(any(call.startswith("pr merge") and "--merge" in call.split() for call in calls))
        self.assertFalse(any("pulls/123/merge" in call for call in calls))

    def test_non_quota_graphql_error_does_not_fallback_to_rest(self):
        result, calls = self.run_rest_fixture(metadata_error="transport unavailable")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("pulls/123" in call for call in calls if call.startswith("api ")))

    def test_remaining_zero_text_alone_does_not_trigger_rest_fallback(self):
        result, calls = self.run_rest_fixture(metadata_error="query failed with remaining=0")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("pulls/123" in call for call in calls if call.startswith("api ")))


# CI fast guards runs this file as three parallel steps (ci-guards.yml): alone it is the longest
# guard (about 100 s; 200-330 s under the job's other workers on a shared pool VM), so it set the
# job's wall time. GH_MERGE_GREEN_SHARD names one shard; "rest" is every class the other two do
# not name, so a new class always runs. Unset, every test runs.
SHARDS = {"installed-helper": ("InstalledHelperRegression",), "merged-head": ("MergedHeadChecksRegression",)}


def load_tests(loader, tests, pattern):
    shard = os.environ.get("GH_MERGE_GREEN_SHARD", "")
    if not shard:
        return tests
    named = {name for names in SHARDS.values() for name in names}
    if shard == "rest":
        keep = lambda name: name not in named
    elif shard in SHARDS:
        keep = lambda name: name in SHARDS[shard]
    else:
        raise SystemExit(f"GH_MERGE_GREEN_SHARD={shard!r}: expected one of {sorted(SHARDS)} or 'rest'")
    suite = unittest.TestSuite()
    for case in globals().values():
        if isinstance(case, type) and issubclass(case, unittest.TestCase) and case.__module__ == __name__ and keep(case.__name__):
            suite.addTests(loader.loadTestsFromTestCase(case))
    return suite


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "tests"))
    import parallel_unittest

    sys.exit(parallel_unittest.main())
