#!/usr/bin/env python3
"""scripts/ci/overlay_imports.py refuses a laid tree whose scripts/ci modules come from two trees and miss a name
between them, and run-step.sh runs it before ci/run loads the step table.

2026-12-14: a fleet job laid ci-stable's python_tests_reading_changes.py next to the checkout's focused_tests.py
(kept because the checkout held it newer), and every feat-cmux-next pull request's "swift isolation typecheck"
crashed with "module 'focused_tests' has no attribute 'tracked_inventory'". Each case below builds such a mixed tree.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "scripts" / "ci"))
import overlay_imports  # noqa: E402

RUN_STEP = HERE / "scripts" / "ci" / "run-step.sh"
CHECKER = HERE / "scripts" / "ci" / "overlay_imports.py"

CI_RUN = """\
#!/usr/bin/env python3
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ci_steps
ci_steps.main(sys.argv[1:])
"""
# The step table loads its builders by name, as ci_steps.py's BUILT_INPUTS does.
CI_STEPS = """\
import importlib
from pathlib import Path
BUILT_INPUTS = {"ci/test-reads.txt": "python_tests_reading_changes"}
def main(argv):
    for name in BUILT_INPUTS.values():
        importlib.import_module(name).derived_inputs(Path("."))
    Path("ran").write_text(" ".join(argv))
"""
# ci-stable's copy: it calls a name only ci-stable's focused_tests.py has.
READING_CHANGES = """\
import focused_tests
def derived_inputs(root):
    return focused_tests.tracked_inventory(root)
"""
FOCUSED_STABLE = "def tracked_inventory(root):\n    return ()\ndef inventory(root):\n    return ()\n"
FOCUSED_CHECKOUT = "def inventory(root):\n    return ()\n"


class Tree:
    def __init__(self, case: unittest.TestCase, files: dict[str, str]):
        self.root = Path(tempfile.mkdtemp())
        case.addCleanup(shutil.rmtree, self.root, True)
        for rel, body in files.items():
            p = self.root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(textwrap.dedent(body))

    def check(self, *entries: str) -> list[str]:
        return overlay_imports.check(self.root, [self.root / e for e in entries])


def step_tree(case, focused: str) -> Tree:
    t = Tree(case, {"ci/run": CI_RUN, "scripts/ci/ci_steps.py": CI_STEPS,
                    "scripts/ci/python_tests_reading_changes.py": READING_CHANGES,
                    "scripts/ci/focused_tests.py": focused})
    shutil.copy(RUN_STEP, t.root / "scripts" / "ci" / "run-step.sh")
    shutil.copy(CHECKER, t.root / "scripts" / "ci" / "overlay_imports.py")
    return t


class LaidScriptKeptModule(unittest.TestCase):
    """(a): a script laid from ci-stable calls a name the module kept from the checkout lacks."""

    def test_the_missing_name_is_named_with_its_importer_and_line(self):
        found = step_tree(self, FOCUSED_CHECKOUT).check("ci/run")
        self.assertEqual(found, ["scripts/ci/python_tests_reading_changes.py:3: focused_tests.tracked_inventory: "
                                 "scripts/ci/focused_tests.py defines no tracked_inventory"])

    def test_a_tree_laid_whole_is_clean(self):
        self.assertEqual(step_tree(self, FOCUSED_STABLE).check("ci/run"), [])

    def test_the_closure_follows_a_module_loaded_by_name(self):
        t = step_tree(self, FOCUSED_CHECKOUT)
        (t.root / "scripts/ci/ci_steps.py").write_text(CI_STEPS.replace('"python_tests_reading_changes"', '"other"'))
        self.assertEqual(t.check("ci/run"), [], "a module nothing reaches is not the job's")

    def test_run_step_refuses_the_mixed_tree_before_the_step_runs(self):
        t = step_tree(self, FOCUSED_CHECKOUT)
        r = subprocess.run(["bash", str(t.root / "scripts/ci/run-step.sh"), "swift-isolation"],
                           capture_output=True, text=True, env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("focused_tests.tracked_inventory", r.stdout)
        self.assertFalse((t.root / "ran").exists(), "the step ran on a mixed tree")

    def test_run_step_runs_the_step_on_a_whole_tree(self):
        t = step_tree(self, FOCUSED_STABLE)
        r = subprocess.run(["bash", str(t.root / "scripts/ci/run-step.sh"), "swift-isolation"],
                           capture_output=True, text=True, env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((t.root / "ran").read_text(), "step swift-isolation")


class KeptScriptLaidModule(unittest.TestCase):
    """(b), the other direction: a script kept from the checkout calls a name ci-stable's copy of its import lacks
    (post_merge_batch.py and job_deadline._real)."""

    def test_a_plain_read_of_a_missing_name_is_named(self):
        t = Tree(self, {"scripts/ci/post_merge_batch.py": "import job_deadline\njob_deadline._real()\n",
                        "scripts/ci/job_deadline.py": "def remaining():\n    return 1\n"})
        self.assertEqual(t.check(), ["scripts/ci/post_merge_batch.py:2: job_deadline._real: "
                                     "scripts/ci/job_deadline.py defines no _real"])

    def test_from_import_of_a_missing_name_is_named(self):
        t = Tree(self, {"scripts/ci/post_merge_batch.py": "from job_deadline import _real\n",
                        "scripts/ci/job_deadline.py": "def remaining():\n    return 1\n"})
        self.assertEqual(t.check(), ["scripts/ci/post_merge_batch.py:1: from job_deadline import _real: "
                                     "scripts/ci/job_deadline.py defines no _real"])

    def test_an_import_error_fallback_is_not_a_mix(self):
        # post_merge_batch.py's shape: the fallback class runs only when job_deadline cannot be imported at all.
        t = Tree(self, {"scripts/ci/post_merge_batch.py": """\
            try:
                import job_deadline
            except ImportError:
                class job_deadline:
                    @staticmethod
                    def remaining():
                        return job_deadline._real()
            job_deadline.remaining()
            """, "scripts/ci/job_deadline.py": "def remaining():\n    return 1\n"})
        self.assertEqual(t.check(), [])


class NoFalseMix(unittest.TestCase):
    def test_open_modules_dunders_and_stored_names_pass(self):
        t = Tree(self, {"scripts/ci/a.py": """\
            import lazy, b
            lazy.anything
            print(b.__file__, b.__name__)
            b.seam = 1
            b.seam
            """, "scripts/ci/lazy.py": "def __getattr__(name):\n    return name\n",
                        "scripts/ci/b.py": "X = 1\n"})
        self.assertEqual(t.check(), [])

    def test_a_rebound_name_is_not_judged(self):
        t = Tree(self, {"scripts/ci/a.py": "import b\nb = object()\nb.nope\n", "scripts/ci/b.py": "X = 1\n"})
        self.assertEqual(t.check(), [])

    def test_a_tree_without_scripts_ci_fails_closed(self):
        self.assertEqual(overlay_imports.main(["check", "--root", str(Path(tempfile.mkdtemp()))]), 2)


if __name__ == "__main__":
    unittest.main()
