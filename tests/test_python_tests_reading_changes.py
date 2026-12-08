#!/usr/bin/env python3
"""The detector for "a PR edits a file a Python test reads, and the test does not run" (python_tests_reading_changes.py)."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import focused_tests  # noqa: E402

STEP_INPUTS = "ci/test-reads.txt"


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
    def test_a_sparse_checkout_derives_the_same_folders(self) -> None:
        """A folder a test enumerates is `dir/**` by git's listing, not the disk: a route job's sparse checkout lacks
        the folder on disk and must build the same list (ci_steps.BUILT_INPUTS_SPARSE)."""
        import python_tests_reading_changes as step
        root = tree({"docs/a/x.md": "x",
                     "tests/test-execution.d/a.toml": '[[test]]\npath = "tests/test_g.py"\nlane = "linux-guard"\n',
                     "tests/test_g.py": 'D = sorted((ROOT / "docs" / "a").glob("*"))\n'})
        full = step.derived_inputs(root)
        self.assertEqual(full, ["docs/a/**"])
        (root / "docs/a/x.md").unlink()
        (root / "docs/a").rmdir()
        self.assertEqual(step.derived_inputs(root), full)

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

    def test_a_folder_named_only_in_an_assertion_is_expected_output_not_a_read(self) -> None:
        """The pre-push gate test asserts its refusal names "plans/cmux-next/sidebar-owner/" and lists an unrelated
        folder elsewhere; that selected its 193 git fixture cases for every sidebar look entry, past the step's 900 s
        (#74905, #76285). A folder it lists, or a file it names in an assertion, still selects it."""
        root = tree({"plans/owner/2026-entry.md": "x", "docs/listed/a.md": "x", "docs/named.md": "x",
                     "tests/test_gate.py": 'TOOLS = sorted(Path("tools").iterdir())\n'
                     'def test(self):\n    self.assertIn("plans/owner/", out)\n'
                     '    self.assertIn("docs/named.md", out)\n'
                     'LISTED = sorted((ROOT / "docs" / "listed").glob("*.md"))\n'})
        self.assertNotIn("tests/test_gate.py", selected(root, "plans/owner/2026-entry.md"))
        self.assertIn("tests/test_gate.py", selected(root, "docs/listed/a.md"))
        self.assertIn("tests/test_gate.py", selected(root, "docs/named.md"))
        self.assertNotIn("tests/test_cmux_next_prepush_gate.py",
                         selected(ROOT, "plans/cmux-next/sidebar-owner/2026-12-04-selection-clear-of-covers.md"))

    def test_the_two_base_reds(self) -> None:
        got = selected(ROOT, ".github/workflows/ci-web.yml", "docs/privacy.md")
        self.assertIn("tests/test_ci_step_table.py", got)
        self.assertIn("tests/test_egress_gate.py", got)

    def test_the_step_inputs_are_exactly_the_derived_reads(self) -> None:
        """The table builds the step's `inputs_from` from the tree as it loads (ci_steps.BUILT_INPUTS): its inputs
        are its own plus exactly what the tests read, with no committed copy to drift."""
        import ci_steps
        import python_tests_reading_changes as step
        table_step = ci_steps.load().steps["python-tests-reading-changes"]
        self.assertEqual(table_step.inputs_from, step.INPUTS)
        own = tuple(ci_steps.own_inputs("python-tests-reading-changes"))
        self.assertEqual(table_step.inputs, own + tuple(step.derived_inputs()))
        self.assertIn("docs/privacy.md", table_step.inputs)
        self.assertIn(".github/workflows/ci-web.yml", table_step.inputs)

    def test_the_map_is_built_where_it_is_used_never_committed(self) -> None:
        """Leo, 2026-10-21: "don't commit generatable files". The committed copy drifted on every base merge and
        refused the pull request until someone ran --write by hand (cmux#75659 three times in six hours)."""
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", STEP_INPUTS],
                                 capture_output=True, text=True, check=True).stdout
        self.assertEqual(tracked, "", f"{STEP_INPUTS} is built by ci_steps.load; take it out of git")
        ignored = subprocess.run(["git", "-C", str(ROOT), "check-ignore", "-q", "--no-index", STEP_INPUTS])
        self.assertEqual(ignored.returncode, 0, f"{STEP_INPUTS} (--write's output) belongs in .gitignore")

    def test_a_step_with_no_inputs_of_its_own_still_routes_by_the_file(self) -> None:
        import ci_steps
        table = ci_steps.load()
        got = ci_steps.route(table, ["docs/privacy.md", ".github/workflows/ci-web.yml"], pr_scope=True)
        self.assertIn("python-tests-reading-changes", got["linux"])


class BasePushSelectionTests(unittest.TestCase):
    """A base push whose since-green paths select more tests than fit the step runs its own merge's readers, so the
    base has a verdict on them (run 47606704451 selected about 800, ran past 900 s and reported 4)."""

    def setUp(self) -> None:
        import python_tests_reading_changes as step
        self.step = step
        self.many = [{"path": f"tests/test_{i}.py"} for i in range(step.CAP + 1)]

    def test_a_push_past_the_cap_takes_its_own_merge(self) -> None:
        own = [".github/workflows/ci.yml"]
        self.assertEqual(self.step.base_push_files("push", ["a"] * 900, self.many, own), own)

    def test_a_pull_request_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("pull_request", ["a"], self.many, ["b"]))

    def test_a_push_within_the_cap_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("push", ["a"], self.many[:self.step.CAP], ["b"]))

    def test_a_push_with_no_merge_diff_keeps_its_paths(self) -> None:
        self.assertIsNone(self.step.base_push_files("push", ["a"], self.many, []))

    def test_a_workflow_merge_selects_the_workflow_readers_within_the_cap(self) -> None:
        # The merge that touches one workflow runs its readers on the base, and they fit the step.
        got = selected(ROOT, ".github/workflows/cloud-selftest.yml")
        self.assertIn("tests/test_ci_api_call_log_bootstrap.py", got)
        lane = {t["path"] for t in self.step.select([".github/workflows/cloud-selftest.yml"])}
        self.assertLessEqual(len(lane), self.step.CAP)


if __name__ == "__main__":
    unittest.main()
