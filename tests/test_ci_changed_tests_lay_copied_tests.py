#!/usr/bin/env python3
"""Changed tests must use the copied tests after the last checkout and scripts lay.

For artifact callers, verify the producer keeps staged edits, uploads both trees,
and reruns resolve stable again. The inline action resolves stable on every run.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
try:
    import yaml  # noqa: E402
except ImportError:
    sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
    import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
LAY_SCRIPTS = "Lay ci-stable scripts/ci (RFD 0284)"
LAY_TESTS = "Lay ci-stable copied tests (RFD 0284)"
RERUN = "A rerun lays ci-infra/stable as it is now (RFD 0284)"
EXEMPT_WORKFLOWS = {"changed-tests.yml"}


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=_YAML_LOADER) or {}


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


ACTION = "./.github/actions/ci-infra-lay"
PRODUCER = WORKFLOWS / "ci-infra-overlay.yml"


def is_tests_lay(step: dict) -> bool:
    args = step.get("with") or {}
    if args.get("path") != "tests":
        return False
    uses = str(step.get("uses", ""))
    if uses == ACTION:
        return args.get("what") == "tests"
    return (uses.startswith("actions/download-artifact@") and
            (args.get("pattern") == "ci-infra-tests-*" or args.get("name") == "ci-infra-tests-run"))


def rerun_misses(doc: dict, wf: str) -> list[str]:
    """Jobs that run changed tests with no rerun re-resolve between the last copied-tests lay and the run."""
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        runs = [i for i, s in enumerate(steps) if "changed_test_files.py" in str(s.get("run", "")) and "--run" in str(s.get("run", ""))]
        if not runs:
            continue
        lays = [i for i, s in enumerate(steps[:runs[0]]) if is_tests_lay(s)]
        if lays and steps[lays[-1]].get("uses") == ACTION:
            continue  # The action resolves stable inside every attempt.
        after = steps[(lays[-1] + 1 if lays else 0):runs[0]]
        ok = False
        for s in after:
            text = str(s.get("run", ""))
            if ("run_attempt" in str(s.get("if", "")) and "ci-infra/stable" in text and "/staged/" in text
                    and '"$d/scripts/ci/staged_tests.py" keep' in text and '--git-dir "$GITHUB_WORKSPACE"' in text
                    and "git checkout -q HEAD -- tests" in text and 'd="$RUNNER_TEMP/' in text):
                ok = True
        if not ok:
            out.append(f"{wf} {name}: a rerun (gh run rerun --failed) lays attempt 1's overlay: no '{RERUN}' step")
    return out


def run_misses(doc: dict, wf: str) -> list[str]:
    """Jobs that run changed tests with no copied-tests lay after the last checkout and scripts/ci lay."""
    if wf in EXEMPT_WORKFLOWS:
        return []
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        runs = [i for i, s in enumerate(steps) if "changed_test_files.py" in str(s.get("run", "")) and "--run" in str(s.get("run", ""))]
        if not runs:
            continue
        first_run = runs[0]
        last_tree = max([i for i, s in enumerate(steps[:first_run])
                         if "actions/checkout@" in str(s.get("uses", "")) or s.get("name") == LAY_SCRIPTS
                         or (s.get("uses") == ACTION and (s.get("with") or {}).get("what", "scripts") == "scripts")] or [-1])
        lays = [i for i, s in enumerate(steps[:first_run]) if is_tests_lay(s)]
        if not any(i > last_tree for i in lays):
            out.append(f"{wf} {name}: runs changed tests with no '{LAY_TESTS}' step after its last checkout or scripts/ci lay")
    return out


class ChangedTestsLayCopiedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.changed_test_workflows: list[tuple[str, dict]] = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if "changed_test_files.py" not in text and "\\" not in text:
                continue
            cls.changed_test_workflows.append((wf.name, yaml.load(text, Loader=_YAML_LOADER) or {}))

    @unittest.skipUnless(PRODUCER.is_file(), "artifact producer retired")
    def test_the_overlay_uploads_the_copied_tests_with_the_scripts(self) -> None:
        doc = load(PRODUCER)
        self.assertEqual(overlay_misses(doc), [])
        public = doc["jobs"]["fetch-public"]
        fetch = next(s for s in public["steps"] if s.get("id") == "fetch")
        self.assertIn(" /tests/ ", fetch["run"], "fetch-public's sparse checkout leaves out ci-infra/stable's tests/")

    @unittest.skipUnless(PRODUCER.is_file(), "artifact producer retired")
    def test_the_overlay_keeps_a_commit_test_cmux_infra_staged(self) -> None:
        self.assertEqual(keep_misses(load(PRODUCER)), [])

    def test_a_rerun_re_resolves_the_overlay(self) -> None:
        misses = []
        for name, doc in self.changed_test_workflows:
            misses += rerun_misses(doc, name)
        self.assertEqual(misses, [])

    def test_every_changed_tests_run_lays_the_copied_tests_last(self) -> None:
        misses = []
        for name, doc in self.changed_test_workflows:
            misses += run_misses(doc, name)
        self.assertEqual(misses, [])

    def test_changed_tests_runs_the_pr_checkout_without_an_overlay(self) -> None:
        text = (WORKFLOWS / "changed-tests.yml").read_text(encoding="utf-8")
        doc = load(WORKFLOWS / "changed-tests.yml")
        job = doc["jobs"]["changed-tests"]
        self.assertNotIn("ci-infra-overlay", text)
        self.assertNotIn("actions/download-artifact", text)
        self.assertNotIn("needs", job)

    def test_inline_lay_resolves_each_attempt_and_must_target_tests(self) -> None:
        scripts = {"uses": ACTION, "with": {"path": "scripts/ci"}}
        tests = {"uses": ACTION, "with": {"path": "tests", "what": "tests"}}
        run = {"run": "python3 scripts/ci/changed_test_files.py --run a"}
        doc = {"jobs": {"j": {"steps": [scripts, tests, run]}}}
        self.assertEqual(run_misses(doc, "w"), [])
        self.assertEqual(rerun_misses(doc, "w"), [])
        for args in ({"path": "tests"}, {"path": "scripts/ci", "what": "tests"}):
            tests["with"] = args
            self.assertTrue(run_misses(doc, "w"))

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
        rerun = {"name": RERUN, "if": "${{ github.run_attempt != '1' }}", "run": (
            'd="$RUNNER_TEMP/ci-infra-rerun"\ngit -C "$d" sparse-checkout set --no-cone /scripts/ci/ /tests/ /staged/\n'
            'git -C "$d" fetch origin ci-infra/stable\npython3 -I "$d/scripts/ci/staged_tests.py" keep --root "$d" '
            '--git-sha HEAD --git-dir "$GITHUB_WORKSPACE"\ngit checkout -q HEAD -- tests\ncp -a "$d/tests/." tests/')}
        self.assertEqual(rerun_misses({"jobs": {"j": {"steps": [checkout, lay_s, lay_t, rerun, run]}}}, "w"), [])
        for bad in ([checkout, lay_s, lay_t, run], [checkout, lay_s, rerun, lay_t, run],
                    [checkout, lay_s, lay_t, dict(rerun, **{"if": "always()"}), run],
                    [checkout, lay_s, lay_t, dict(rerun, run=rerun["run"].replace("git checkout -q HEAD -- tests", "")), run]):
            self.assertEqual(len(rerun_misses({"jobs": {"j": {"steps": bad}}}, "w")), 1, bad)


if __name__ == "__main__":
    unittest.main()
