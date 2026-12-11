#!/usr/bin/env python3
"""A changed test of an overlaid script runs at the same ci-infra/stable commit as that script (RFD 0284 Pass B step 1).

Why: every job that runs tests lays cmux-infra's scripts/ci at ci-stable over its checkout, but on a pull request the
copied tests were not laid with them, so the "Changed test files" job ran cmux's older copy of a test against the newer
script. cmux#79738 edited tests/test_base_red_excuse.py and failed two cases that only the newer base_red_excuse.py
(BASE_WINDOW_ROUTE, a branch-tip compare read) breaks; base never runs that job for that file, so the red was never
excused, and the PR reverted its edit to get past it. Handbook: cmuxterm-hq
docs/handbook/overlaid-script-test-version-skew.md. Its twin for cmux-owned tests that read an overlaid script is
cmux-infra cmux/tests/test_script_readers_are_guards.py (each such test is a ci-stable guard, or on its shrink-only list).

This guard refuses:
- a ci-infra-overlay.yml fetch job that uploads scripts/ci with no ci-infra-tests-NAME upload of the same tree's tests;
- a job that runs changed tests (changed_test_files.py --run) with no "Lay ci-stable copied tests" step after its last
  checkout and its last scripts/ci lay.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
LAY_SCRIPTS = "Lay ci-stable scripts/ci (RFD 0284)"
LAY_TESTS = "Lay ci-stable copied tests (RFD 0284)"


def load(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8")) or {}


def uploads(step: dict) -> tuple[str, str] | None:
    if "actions/upload-artifact@" not in str(step.get("uses", "")):
        return None
    w = step.get("with") or {}
    return str(w.get("name", "")), str(w.get("path", ""))


def overlay_misses(doc: dict) -> list[str]:
    """Fetch jobs of ci-infra-overlay.yml that upload scripts/ci but not the copied tests beside it."""
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        ups = [u for u in (uploads(s) for s in job.get("steps") or []) if u]
        scripts = [u for u in ups if u[0].startswith("ci-infra-overlay-")]
        tests = [u for u in ups if u[0].startswith("ci-infra-tests-") and u[0].endswith("${{ inputs.name }}")]
        if scripts and not tests:
            out.append(f"{name}: uploads {scripts[0][0]} with no ci-infra-tests-${{{{ inputs.name }}}} upload")
        for (_, spath) in scripts:
            root = spath.rsplit("/scripts/ci", 1)[0]
            if tests and not any(t[1] in (f"{root}/tests", f"{root}/cmux/tests") or t[1] == spath.replace("scripts/ci", "tests") for t in tests):
                out.append(f"{name}: its tests upload is not the tree of {spath}")
    return out


def run_misses(doc: dict, wf: str) -> list[str]:
    """Jobs that run changed tests with no copied-tests lay after the last checkout and scripts/ci lay."""
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        runs = [i for i, s in enumerate(steps) if "changed_test_files.py" in str(s.get("run", "")) and "--run" in str(s.get("run", ""))]
        if not runs:
            continue
        first_run = runs[0]
        last_tree = max([i for i, s in enumerate(steps[:first_run])
                         if "actions/checkout@" in str(s.get("uses", "")) or s.get("name") == LAY_SCRIPTS] or [-1])
        lays = [i for i, s in enumerate(steps[:first_run]) if s.get("name") == LAY_TESTS
                and "actions/download-artifact@" in str(s.get("uses", ""))
                and (s.get("with") or {}).get("pattern") == "ci-infra-tests-*"
                and (s.get("with") or {}).get("path") == "tests"]
        if not any(i > last_tree for i in lays):
            out.append(f"{wf} {name}: runs changed tests with no '{LAY_TESTS}' step after its last checkout or scripts/ci lay")
    return out


class ChangedTestsLayCopiedTests(unittest.TestCase):
    def test_the_overlay_uploads_the_copied_tests_with_the_scripts(self) -> None:
        doc = load(WORKFLOWS / "ci-infra-overlay.yml")
        self.assertEqual(overlay_misses(doc), [])
        public = doc["jobs"]["fetch-public"]
        fetch = next(s for s in public["steps"] if s.get("id") == "fetch")
        self.assertIn(" /tests/ ", fetch["run"], "fetch-public's sparse checkout leaves out ci-infra/stable's tests/")

    def test_every_changed_tests_run_lays_the_copied_tests_last(self) -> None:
        misses = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            misses += run_misses(load(wf), wf.name)
        self.assertEqual(misses, [])

    def test_changed_tests_restore_pr_files_after_the_overlay(self) -> None:
        doc = load(WORKFLOWS / "changed-tests.yml")
        steps = doc["jobs"]["changed-tests"]["steps"]
        lay = next(i for i, step in enumerate(steps) if step.get("name") == LAY_TESTS)
        restore = next((step for step in steps[lay + 1:]
                        if step.get("name") == "Restore PR test files after ci-stable overlay"), None)
        self.assertIsNotNone(restore)
        run = str((restore or {}).get("run", ""))
        self.assertIn('"$RUNNER_TEMP/changed-tests-paths"', run)
        self.assertIn("tests/test_ci_owned_mac_jobs_no_sudo.py", run)
        self.assertNotIn("tests/*)", run)
        self.assertIn('git checkout -- "$path"', run)

    def test_the_guard_sees_each_miss(self) -> None:
        checkout = {"uses": "actions/checkout@abc"}
        lay_s = {"name": LAY_SCRIPTS, "uses": "actions/download-artifact@x", "with": {"pattern": "ci-infra-overlay-*", "path": "scripts/ci"}}
        lay_t = {"name": LAY_TESTS, "uses": "actions/download-artifact@x", "with": {"pattern": "ci-infra-tests-*", "merge-multiple": True, "path": "tests"}}
        run = {"run": "python3 scripts/ci/changed_test_files.py --run a"}
        good = {"jobs": {"j": {"steps": [checkout, lay_s, lay_t, run]}}}
        self.assertEqual(run_misses(good, "w"), [])
        for bad in ([checkout, lay_s, run], [checkout, lay_t, lay_s, run], [lay_t, checkout, lay_s, run],
                    [checkout, lay_s, dict(lay_t, **{"with": {"pattern": "ci-infra-overlay-*", "path": "tests"}}), run]):
            self.assertEqual(len(run_misses({"jobs": {"j": {"steps": bad}}}, "w")), 1, bad)
        up_s = {"uses": "actions/upload-artifact@y", "with": {"name": "ci-infra-overlay-${{ inputs.name }}", "path": "${{ runner.temp }}/ci-infra/scripts/ci"}}
        up_t = {"uses": "actions/upload-artifact@y", "with": {"name": "ci-infra-tests-${{ inputs.name }}", "path": "${{ runner.temp }}/ci-infra/tests"}}
        self.assertEqual(overlay_misses({"jobs": {"f": {"steps": [up_s, up_t]}}}), [])
        self.assertEqual(len(overlay_misses({"jobs": {"f": {"steps": [up_s]}}})), 1)
        other = dict(up_t, **{"with": {"name": "ci-infra-tests-${{ inputs.name }}", "path": "/elsewhere/tests"}})
        self.assertEqual(len(overlay_misses({"jobs": {"f": {"steps": [up_s, other]}}})), 1)


if __name__ == "__main__":
    unittest.main()
