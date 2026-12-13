#!/usr/bin/env python3
"""A changed test of an overlaid script runs at the same ci-infra/stable commit as that script (RFD 0284 Pass B step 1).

Why: every job that runs tests lays cmux-infra's scripts/ci at ci-stable over its checkout, but on a pull request the
copied tests were not laid with them, so the "Changed test files" job ran cmux's older copy of a test against the newer
script. cmux#79738 edited tests/test_base_red_excuse.py and failed two cases that only the newer base_red_excuse.py
(BASE_WINDOW_ROUTE, a branch-tip compare read) breaks; base never runs that job for that file, so the red was never
excused, and the PR reverted its edit to get past it. Handbook: cmuxterm-hq
docs/handbook/overlaid-script-test-version-skew.md. Its twin for cmux-owned tests that read an overlaid script is
cmux-infra cmux/tests/test_script_readers_are_guards.py (each such test is a ci-stable guard, or on its shrink-only list).

A pull request that legitimately edits a guarded test runs its own version once cmux-infra staged those exact bytes
(cmux-infra cmux/staged, published as ci-infra/stable's staged/; scripts/ci/staged_tests.py): the overlay job leaves
that copy out of the tests artifact. 2026-12-10: cmux#79289's own test edits ran the old copies until cmux-infra#4979
merged them by hand and ci-stable advanced. And `gh run rerun --failed` reused attempt 1's artifacts, so a rerun after
that advance still laid the old copies: each attempt resolves ci-infra/stable in the job.

This guard refuses:
- a ci-infra-overlay.yml fetch job that uploads scripts/ci with no ci-infra-tests-run upload of the same tree's tests;
- a fetch job whose tests upload has no staged_tests.py keep step before it, run from the fetched tree (never the
  workspace: a pull request's own scripts/ci or staged/ must not decide), or whose sparse checkout leaves staged/ out;
- a job that runs changed tests (changed_test_files.py --run) with no "Lay ci-stable copied tests" step after its last
  checkout and its last scripts/ci lay;
- such an artifact-backed job with no step after that lay that fetches ci-infra/stable with staged/, runs the fetched
  staged_tests.py keep against the checkout's own commit, and restores tests/ before it lays, on every attempt: a lay
  gated on github.run_attempt tests cmux's in-tree copies on attempt 1 and ci-stable's on a rerun, so a test of a
  script cmux-infra owns flips between attempts (2026-12-13, cmux#82209: red on attempt 1, green on the rerun).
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
RERUN = "Lay ci-infra/stable on every attempt (RFD 0284)"
# This job uses the same script overlay for routing and execution and runs the PR's tests.
DIRECT_SCRIPTS_WORKFLOW = "changed-tests.yml"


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
        tests = [u for u in ups if u[0] == "ci-infra-tests-run"]
        if scripts and not tests:
            out.append(f"{name}: uploads {scripts[0][0]} with no ci-infra-tests-run upload")
        for (_, spath) in scripts:
            root = spath.rsplit("/scripts/ci", 1)[0]
            if tests and not any(t[1] in (f"{root}/tests", f"{root}/cmux/tests") or t[1] == spath.replace("scripts/ci", "tests") for t in tests):
                out.append(f"{name}: its tests upload is not the tree of {spath}")
    return out


def keep_misses(doc: dict) -> list[str]:
    """Fetch jobs whose tests upload no staged_tests.py keep step precedes, run from the fetched ci-infra tree."""
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        ups = [i for i, s in enumerate(steps) if (uploads(s) or ("", ""))[0].startswith("ci-infra-tests-")]
        if not ups:
            continue
        keeps = [i for i, s in enumerate(steps[:ups[0]]) if "staged_tests.py keep" in str(s.get("run", ""))]
        if not keeps:
            out.append(f"{name}: uploads the copied tests with no staged_tests.py keep step before it")
            continue
        text = str(steps[keeps[-1]].get("run", ""))
        if "$RUNNER_TEMP/ci-infra" not in text or "GITHUB_WORKSPACE" in text:
            out.append(f"{name}: its staged_tests.py keep step runs outside the fetched ci-infra tree")
        fetch = " ".join(str(s.get("run", "")) for s in steps if s.get("id") == "fetch")
        if "staged/" not in fetch:
            out.append(f"{name}: its sparse checkout leaves staged/ out")
    return out


def rerun_misses(doc: dict, wf: str) -> list[str]:
    """Jobs that run changed tests with no every-attempt ci-stable lay between the last copied-tests lay and the run."""
    if wf == DIRECT_SCRIPTS_WORKFLOW:
        return []
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        runs = [i for i, s in enumerate(steps) if "changed_test_files.py" in str(s.get("run", "")) and "--run" in str(s.get("run", ""))]
        if not runs:
            continue
        lays = [i for i, s in enumerate(steps[:runs[0]]) if s.get("name") == LAY_TESTS]
        after = steps[(lays[-1] + 1 if lays else 0):runs[0]]
        ok = False
        for s in after:
            text = str(s.get("run", ""))
            if ("run_attempt" not in str(s.get("if", "")) and "ci-infra/stable" in text and "/staged/" in text
                    and '"$d/scripts/ci/staged_tests.py" keep' in text and '--git-dir "$GITHUB_WORKSPACE"' in text
                    and "git checkout -q HEAD -- tests" in text and 'd="$RUNNER_TEMP/' in text):
                ok = True
        if not ok:
            out.append(f"{wf} {name}: an attempt runs changed tests without laying ci-infra/stable: no ungated '{RERUN}' step")
    return out


def run_misses(doc: dict, wf: str) -> list[str]:
    """Jobs that run changed tests with no copied-tests lay after the last checkout and scripts/ci lay."""
    if wf == DIRECT_SCRIPTS_WORKFLOW:
        return []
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

    def test_the_overlay_keeps_a_commit_test_cmux_infra_staged(self) -> None:
        self.assertEqual(keep_misses(load(WORKFLOWS / "ci-infra-overlay.yml")), [])

    def test_every_attempt_lays_ci_stable(self) -> None:
        misses = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            misses += rerun_misses(load(wf), wf.name)
        self.assertEqual(misses, [])

    def test_every_changed_tests_run_lays_the_copied_tests_last(self) -> None:
        misses = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            misses += run_misses(load(wf), wf.name)
        self.assertEqual(misses, [])

    def test_changed_tests_uses_the_overlay_for_scripts_and_keeps_its_tests(self) -> None:
        text = (WORKFLOWS / "changed-tests.yml").read_text(encoding="utf-8")
        doc = load(WORKFLOWS / "changed-tests.yml")
        job = doc["jobs"]["changed-tests"]
        routing, full_tree = [s for s in job["steps"] if s.get("name") == LAY_SCRIPTS]
        for step in (routing, full_tree):
            self.assertIn("/.github/actions/ci-infra-lay@", step["uses"])
            self.assertEqual(step["with"]["path"], "scripts/ci")
        self.assertNotIn("run_attempt", str(routing.get("if", "")))
        self.assertNotIn("run_attempt", str(full_tree.get("if", "")))
        self.assertEqual(full_tree["with"]["pin"], "${{ steps.routing-overlay.outputs.ref }}")
        verify = next(s for s in job["steps"] if s.get("name") == "Verify the full checkout for changed tests")
        self.assertEqual(verify["env"]["FULL_OVERLAY_REF"], "${{ steps.full-overlay.outputs.ref }}")
        self.assertIn('"$FULL_OVERLAY_REF" != "$ROUTING_OVERLAY_REF"', verify["run"])
        self.assertNotIn(LAY_TESTS, text)
        self.assertNotIn(RERUN, text)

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
        up_s = {"uses": "actions/upload-artifact@y", "with": {"name": "ci-infra-overlay-run", "path": "${{ runner.temp }}/ci-infra/scripts/ci"}}
        up_t = {"uses": "actions/upload-artifact@y", "with": {"name": "ci-infra-tests-run", "path": "${{ runner.temp }}/ci-infra/tests"}}
        self.assertEqual(overlay_misses({"jobs": {"f": {"steps": [up_s, up_t]}}}), [])
        self.assertEqual(len(overlay_misses({"jobs": {"f": {"steps": [up_s]}}})), 1)
        other = dict(up_t, **{"with": {"name": "ci-infra-tests-run", "path": "/elsewhere/tests"}})
        self.assertEqual(len(overlay_misses({"jobs": {"f": {"steps": [up_s, other]}}})), 1)
        fetch = {"id": "fetch", "run": "git sparse-checkout set --no-cone /scripts/ci/ /tests/ /staged/"}
        keep = {"run": 'cd "$RUNNER_TEMP/ci-infra"\npython3 -I scripts/ci/staged_tests.py keep --root . --git-sha "$GITHUB_SHA"'}
        self.assertEqual(keep_misses({"jobs": {"f": {"steps": [fetch, keep, up_s, up_t]}}}), [])
        self.assertEqual(len(keep_misses({"jobs": {"f": {"steps": [fetch, up_s, up_t]}}})), 1)
        self.assertEqual(len(keep_misses({"jobs": {"f": {"steps": [fetch, up_s, up_t, keep]}}})), 1)
        own = {"run": 'python3 scripts/ci/staged_tests.py keep --root "$GITHUB_WORKSPACE" --git-sha HEAD'}
        self.assertEqual(len(keep_misses({"jobs": {"f": {"steps": [fetch, own, up_s, up_t]}}})), 1)
        no_staged = {"id": "fetch", "run": "git sparse-checkout set --no-cone /scripts/ci/ /tests/"}
        self.assertEqual(len(keep_misses({"jobs": {"f": {"steps": [no_staged, keep, up_s, up_t]}}})), 1)
        rerun = {"name": RERUN, "run": (
            'd="$RUNNER_TEMP/ci-infra-stable"\ngit -C "$d" sparse-checkout set --no-cone /scripts/ci/ /tests/ /staged/\n'
            'git -C "$d" fetch origin ci-infra/stable\npython3 -I "$d/scripts/ci/staged_tests.py" keep --root "$d" '
            '--git-sha HEAD --git-dir "$GITHUB_WORKSPACE"\ngit checkout -q HEAD -- tests\ncp -a "$d/tests/." tests/')}
        self.assertEqual(rerun_misses({"jobs": {"j": {"steps": [checkout, lay_s, lay_t, rerun, run]}}}, "w"), [])
        for bad in ([checkout, lay_s, lay_t, run], [checkout, lay_s, rerun, lay_t, run],
                    [checkout, lay_s, lay_t, dict(rerun, **{"if": "${{ github.run_attempt != '1' }}"}), run],
                    [checkout, lay_s, lay_t, dict(rerun, run=rerun["run"].replace("git checkout -q HEAD -- tests", "")), run]):
            self.assertEqual(len(rerun_misses({"jobs": {"j": {"steps": bad}}}, "w")), 1, bad)


if __name__ == "__main__":
    unittest.main()
