#!/usr/bin/env python3
"""The detector for "a PR edits a file a Python test reads, and the test does not run" (python_tests_reading_changes.py)."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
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


class BaseComparisonNarrowingTests(unittest.TestCase):
    """During new_red_only.sh's base comparison pass, only re-run tests that failed on the head (or emitted a
    structured/test-id failure line), so workflow-touching PRs do not pay for 200+ passing tests twice."""

    def setUp(self) -> None:
        import python_tests_reading_changes as step
        self.step = step
        self.selected = [
            {"path": "tests/test_ok.py", "why": "reads .github/workflows"},
            {"path": "tests/test_red_a.py", "why": "reads .github/workflows"},
            {"path": "tests/test_red_b.py", "why": "reads .github/workflows"},
        ]

    def write_head_out(self, text: str) -> Path:
        root = Path(tempfile.mkdtemp(prefix="py-reads-head-out-"))
        self.addCleanup(shutil.rmtree, root, True)
        p = root / "head.out"
        p.write_text(text, encoding="utf-8")
        return p

    def test_base_pass_narrows_to_failing_head_tests_only(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.2s\n"
            "Ran 5 tests in 1.0s\nOK\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 2.3s\n"
            "FAIL: test_one (__main__.Suite.test_one)\n"
            "==> 2 tests in 3.5s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py"])

    def test_signal_killed_negative_exit_code_is_retained(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.0s\nOK\n"
            "==> tests/test_red_a.py FAILED (exit -11) in 0.8s\n"
            "==> tests/test_red_b.py FAILED (exit 1) in 1.2s\n"
            "FAIL: test_b (__main__.Suite)\n"
            "==> 3 tests in 3.0s (jobs=8, serial=0); 2 failed\n"
            "FAILED: tests/test_red_a.py (exit -11)\n"
            "FAILED: tests/test_red_b.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py", "tests/test_red_b.py"])

    def test_passing_test_that_emits_structured_failure_line_is_kept(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.2s\n"
            "FAILED \tfoo::bar\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 2.3s\n"
            "FAIL: test_real (__main__.Suite)\n"
            "==> 2 tests in 3.5s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_ok.py", "tests/test_red_a.py"])

    def test_red_prefix_precedence_only_requires_red_emitters_and_failures(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_ok.py ok in 1.0s\n"
            "FAIL: test_fake (__main__.Fixture)\n"
            "==> tests/test_red_a.py FAILED (exit 1) in 1.0s\n"
            "red: src/a.swift: forbidden\n"
            "==> 2 tests in 2.0s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual([t["path"] for t in got], ["tests/test_red_a.py"])

    def test_brand_new_failing_head_test_returns_empty_base_list(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_brand_new.py FAILED (exit 1) in 0.4s\n"
            "FAIL: test_new (__main__.Suite)\n"
            "==> 1 tests in 0.4s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_brand_new.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual(got, [])

    def test_carriage_return_before_fail_falls_back_to_full_selection(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
            "progress...\rFAIL: test_hidden (__main__.Suite)\n"
            "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        got = self.step.narrow_base_tests(self.selected, str(head_out))
        self.assertEqual(got, self.selected)

    def test_truncated_duplicate_header_and_unattributed_lines_fail_closed(self) -> None:
        cases = {
            "missing_summary": (
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
            ),
            "duplicate_header": (
                "==> tests/test_ok.py ok in 0.2s\n"
                "==> tests/test_ok.py ok in 0.1s\n"
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
                "==> 2 tests in 0.4s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
            "unattributed_structured_line": (
                "FAIL: stray (__main__.BeforeHeaders)\n"
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "FAIL: test_one (__main__.Suite)\n"
                "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
            "unstructured_crash": (
                "==> tests/test_red_a.py FAILED (exit 1) in 0.2s\n"
                "SyntaxError: invalid syntax\n"
                "==> 1 tests in 0.2s (jobs=8, serial=0); 1 failed\n"
                "FAILED: tests/test_red_a.py (exit 1)\n"
            ),
        }
        for name, text in cases.items():
            with self.subTest(case=name):
                head_out = self.write_head_out(text)
                self.assertEqual(self.step.narrow_base_tests(self.selected, str(head_out)), self.selected)

    def test_missing_head_out_returns_full_selection(self) -> None:
        self.assertEqual(self.step.narrow_base_tests(self.selected, None), self.selected)
        self.assertEqual(self.step.narrow_base_tests(self.selected, "/nonexistent/head.out"), self.selected)

    def test_main_strips_head_out_env_from_child_runner(self) -> None:
        head_out = self.write_head_out(
            "==> tests/test_red_a.py FAILED (exit 1) in 1.0s\n"
            "FAIL: test_one (__main__.Suite)\n"
            "==> 1 tests in 1.0s (jobs=8, serial=0); 1 failed\n"
            "FAILED: tests/test_red_a.py (exit 1)\n"
        )
        seen_env: dict[str, str] = {}

        def fake_run(cmd, cwd=None, env=None):
            seen_env.update(env or {})
            return subprocess.CompletedProcess(cmd, 0)

        with mock.patch.object(self.step, "changed", return_value=[".github/workflows/ci.yml"]), \
                mock.patch.object(self.step, "select", return_value=self.selected), \
                mock.patch.dict(os.environ, {self.step.HEAD_OUT_ENV: str(head_out)}, clear=False), \
                mock.patch.object(self.step.subprocess, "run", side_effect=fake_run) as run_mock:
            rc = self.step.main([])
        self.assertEqual(rc, 0)
        self.assertIsNotNone(run_mock.call_args.kwargs.get("env"))
        self.assertNotIn(self.step.HEAD_OUT_ENV, seen_env)
        called_cmd = run_mock.call_args.args[0]
        self.assertIn("tests/test_red_a.py", called_cmd)
        self.assertNotIn("tests/test_ok.py", called_cmd)

    def test_worker_jobs_scales_up_to_sixteen_without_exceeding_cpus(self) -> None:
        self.assertEqual(self.step.worker_jobs(None), 1)
        self.assertEqual(self.step.worker_jobs(4), 4)
        self.assertEqual(self.step.worker_jobs(16), 16)
        self.assertEqual(self.step.worker_jobs(64), 16)


if __name__ == "__main__":
    unittest.main()
