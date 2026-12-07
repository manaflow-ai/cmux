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
        self.assertIn("python-tests-reading-changes-1", got["linux"])


class ShardTests(unittest.TestCase):
    """cmux#75058 (2026-12-06): a pull request that edited .github/workflows/pr-checks.yml selected 296 tests, about
    4800 s of test time, and the one step ran past its 900 s. The selection now runs as SHARDS balanced steps."""

    def setUp(self) -> None:
        import ci_steps
        import python_tests_reading_changes as step
        self.step = step
        self.table = ci_steps.load()

    def steps(self) -> dict:
        return {name: s for name, s in self.table.steps.items() if str(name).startswith("python-tests-reading-changes")}

    def test_the_step_table_runs_each_part_once(self) -> None:
        got = self.steps()
        want = {f"python-tests-reading-changes-{k}" for k in range(1, self.step.SHARDS + 1)}
        self.assertEqual(set(got), want, "ci/steps.toml must run python-tests-reading-changes-1..SHARDS, nothing else")
        for k in range(1, self.step.SHARDS + 1):
            s = got[f"python-tests-reading-changes-{k}"]
            run = s.run
            self.assertIn(f"--shard {k}/{self.step.SHARDS}", run)
            self.assertIn(f"new_red_only.sh python-tests-reading-changes-{k} ", run)

    def test_a_whole_workflows_selection_fits_each_shard_inside_its_time(self) -> None:
        """The detector: each part of a pr-checks.yml selection, at measured seconds over the step's 8 parallel
        tests (an unmeasured test counts run_python_test_lane.UNKNOWN_SECONDS), finishes in three quarters of its timeout (contended-run seconds)."""
        import run_python_test_lane as lane
        paths = [t["path"] for t in self.step.select([".github/workflows/pr-checks.yml"])]
        self.assertGreater(len(paths), 100)
        seconds = lane.recorded_seconds()
        parts = self.step.shard_seconds(paths, seconds=seconds)
        longest = max(seconds.get(p, lane.UNKNOWN_SECONDS) for p in paths)
        for k, total in enumerate(parts, 1):
            wall = max(total / 8, longest)
            self.assertLess(wall, 900 * 3 / 4, f"part {k} predicts {wall:.0f} s of {total:.0f} s test time: raise SHARDS")

    def test_every_part_together_is_the_whole_selection(self) -> None:
        import run_python_test_lane as lane
        paths = [f"tests/test_{i}.py" for i in range(30)]
        parts = [lane.shard(paths, {"tests/test_0.py": 100.0}, k, self.step.SHARDS) for k in range(1, self.step.SHARDS + 1)]
        self.assertEqual(sorted(sum(parts, [])), sorted(paths))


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
