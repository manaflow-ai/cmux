#!/usr/bin/env python3
"""The detector for "a PR edits a file a Python test reads, and the test does not run" (python_tests_reading_changes.py)."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import focused_tests  # noqa: E402


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


def selected(root: Path, *changed: str) -> dict[str, str]:
    return {t["path"]: t["why"] for t in focused_tests.plan(root, list(changed))["python"]}


class ReadsSelectTests(unittest.TestCase):
    def test_only_tracked_paths_count_so_the_derived_list_is_the_same_on_every_machine(self) -> None:
        """A `.build/` folder or `.git/HEAD` (a CI checkout's `.git` is a folder, a worktree's a file) is on one
        machine's disk only; counting it made ci/test-reads.txt drift between CI and a lane (2026-12-01)."""
        root = tree({"docs/privacy.md": "x", "tests/test_gate.py":
                     'DOC = ROOT / "docs" / "privacy.md"\nHEAD = ROOT / ".git" / "HEAD"\n'
                     'OUT = sorted((ROOT / "Pkg" / ".build").glob("*"))\n'})
        (root / "Pkg" / ".build").mkdir(parents=True)
        (root / "Pkg" / ".build" / "x.o").write_text("x")
        corpus = {"tests/test_gate.py": (root / "tests/test_gate.py").read_text()}
        reads = focused_tests.test_reads(root, corpus, {})["tests/test_gate.py"]
        self.assertEqual(reads, {"docs/privacy.md"})

    def test_a_path_chain_and_a_markdown_file_select_the_reader(self) -> None:
        root = tree({"docs/privacy.md": "x", "tests/test_gate.py": 'DOC = ROOT / "docs" / "privacy.md"\n'})
        self.assertIn("tests/test_gate.py", selected(root, "docs/privacy.md"))

    def test_an_enumerated_folder_through_a_helper_selects_the_importer(self) -> None:
        root = tree({
            ".github/workflows/ci-web.yml": "x",
            "tests/helper.py": 'def load(root):\n    return sorted((root / ".github" / "workflows").glob("*.yml"))\n',
            "tests/test_table.py": "from helper import load\n",
        })
        self.assertIn("tests/test_table.py", selected(root, ".github/workflows/ci-web.yml"))

    def test_a_folder_only_named_selects_nothing_for_its_other_files(self) -> None:
        root = tree({".github/workflows/a.yml": "x", ".github/workflows/b.yml": "x",
                     "tests/test_one.py": 'P = ROOT / ".github" / "workflows" / "a.yml"\n'})
        self.assertNotIn("tests/test_one.py", selected(root, ".github/workflows/b.yml"))

    def test_the_two_base_reds(self) -> None:
        got = selected(ROOT, ".github/workflows/ci-web.yml", "docs/privacy.md")
        self.assertIn("tests/test_ci_step_table.py", got)
        self.assertIn("tests/test_egress_gate.py", got)

    def test_the_step_inputs_are_exactly_the_derived_reads(self) -> None:
        import python_tests_reading_changes as step
        self.assertEqual((ROOT / step.INPUTS).read_text(), step.render(),
                         "ci/test-reads.txt drifted from what the tests read: python3 scripts/ci/python_tests_reading_changes.py --write")

    def test_a_step_with_no_inputs_of_its_own_still_routes_by_the_file(self) -> None:
        import ci_steps
        table = ci_steps.load()
        got = ci_steps.route(table, ["docs/privacy.md", ".github/workflows/ci-web.yml"], pr_scope=True)
        self.assertIn("python-tests-reading-changes", got["linux"])


    def test_the_base_run_selects_what_the_head_run_selected(self) -> None:
        """new_red_only.sh reruns the step in the base's own tree with CMUX_GUARDS_HEAD_SHA: the paths are the base's
        diff to that head, not the base's own last commit (which selected none, so the base passed and each red it
        already had read as the change's own)."""
        import os
        from unittest import mock
        import python_tests_reading_changes as step
        root = tree({"a.txt": "a\n"})
        git = lambda *args: subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                                           check=True, capture_output=True, text=True).stdout.strip()
        git("commit", "-qm", "one")
        (root / "base.txt").write_text("b\n"); git("add", "-A"); git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        (root / "head.txt").write_text("h\n"); git("add", "-A"); git("commit", "-qm", "head")
        head = git("rev-parse", "HEAD")
        git("checkout", "-q", "--detach", base)
        with mock.patch.object(step, "ROOT", root), mock.patch.dict(os.environ, {"CMUX_GUARDS_HEAD_SHA": head}):
            self.assertEqual(step.changed(None), ["head.txt"])
        with mock.patch.object(step, "ROOT", root), mock.patch.dict(os.environ, {"CMUX_GUARDS_HEAD_SHA": ""}):
            self.assertEqual(step.changed(None), ["base.txt"])

    def test_the_budget_is_cut_to_what_the_step_has_left(self) -> None:
        """new_red_only.sh exports when the head run started; the base run's budget is what the step's 900 s has left
        (less the reserve), so a slow selection under load no longer runs the step past its timeout with no verdict."""
        import os
        from unittest import mock
        import python_tests_reading_changes as step
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("NEW_RED_ONLY_STARTED", None)
            os.environ.pop("PYTHON_TESTS_READING_CHANGES_BUDGET", None)
            self.assertEqual(step.budget(now=0), step.BUDGET_SECONDS)
            os.environ["NEW_RED_ONLY_STARTED"] = "1000"
            self.assertEqual(step.budget(now=1010), step.BUDGET_SECONDS)
            left = 1000 + step.STEP_SECONDS - step.STEP_RESERVE_SECONDS - 1600
            self.assertEqual(step.budget(now=1600), left)
            self.assertEqual(step.budget(now=1000 + step.STEP_SECONDS), 1.0)
            os.environ["NEW_RED_ONLY_STARTED"] = "soon"
            self.assertEqual(step.budget(now=0), step.BUDGET_SECONDS)


if __name__ == "__main__":
    unittest.main()
