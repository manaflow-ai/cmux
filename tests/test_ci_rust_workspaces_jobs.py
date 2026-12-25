#!/usr/bin/env python3
"""rust-workspaces.py run caps CARGO_BUILD_JOBS by memory, so 122 test binaries linking at once with GNU ld
no longer lose `ld terminated with signal 9 [Killed]` (post-merge batch run 46181076635, 2026-11-28)."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("rust_workspaces", ROOT / ".github/scripts/rust-workspaces.py")
rw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rw)
GIB = rw.GIB
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from pr_test_lanes import Expression, truthy  # noqa: E402


class CargoJobs(unittest.TestCase):
    def test_memory_caps_cores(self) -> None:
        self.assertEqual(rw.cargo_jobs(16, 14 * GIB, 60 * GIB), 7)

    def test_mem_available_caps_when_smaller(self) -> None:
        self.assertEqual(rw.cargo_jobs(16, None, 9 * GIB), 4)

    def test_cores_cap_when_memory_is_plenty(self) -> None:
        self.assertEqual(rw.cargo_jobs(4, 64 * GIB, 64 * GIB), 4)

    def test_never_below_one(self) -> None:
        self.assertEqual(rw.cargo_jobs(8, GIB, None), 1)

    def test_no_reading_keeps_cores(self) -> None:
        self.assertEqual(rw.cargo_jobs(8, None, None), 8)


class Readers(unittest.TestCase):
    def test_cgroup_takes_smallest_limit_on_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "a" / "b").mkdir(parents=True)
            (root / "memory.max").write_text("max\n")
            (root / "a" / "memory.max").write_text(f"{20 * GIB}\n")
            (root / "a" / "b" / "memory.max").write_text(f"{14 * GIB}\n")
            cg = root / "self-cgroup"
            cg.write_text("0::/a/b\n")
            self.assertEqual(rw.cgroup_mem_bytes(cg, root), 14 * GIB)

    def test_cgroup_without_limit_is_none(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cg = root / "self-cgroup"
            cg.write_text("0::/\n")
            (root / "memory.max").write_text("max\n")
            self.assertIsNone(rw.cgroup_mem_bytes(cg, root))

    def test_mem_available(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            m = Path(tmp) / "meminfo"
            m.write_text("MemTotal:       32000000 kB\nMemAvailable:    8388608 kB\n")
            self.assertEqual(rw.mem_available_bytes(m), 8 * GIB)


class TestCommands(unittest.TestCase):
    """cargo test ran cmux-next-ios/rust's test binaries one at a time: 19.6 of its 23.9 min (cmux#54206,
    job 141235613712). With nextest they run side by side, and the doctests nextest skips still run."""

    def test_nextest_runs_the_binaries_and_cargo_test_the_doctests(self) -> None:
        cmds = rw.test_commands(["--locked"], ["--features", "x"], nextest=True, doctests=True)
        self.assertEqual(cmds, [
            ("test", ["cargo", "nextest", "run", "--locked", "--workspace", "--no-tests=pass", "--features", "x"]),
            ("doctest", ["cargo", "test", "--locked", "--workspace", "--doc", "--features", "x"]),
        ])

    def test_no_library_no_doctest_run(self) -> None:
        self.assertEqual([n for n, _ in rw.test_commands([], [], nextest=True, doctests=False)], ["test"])

    def test_without_nextest_cargo_test_as_before(self) -> None:
        self.assertEqual(rw.test_commands([], [], nextest=False, doctests=True),
                         [("test", ["cargo", "test", "--workspace"])])

    def test_the_workflow_installs_the_pinned_nextest_before_the_run(self) -> None:
        text = (ROOT / ".github/workflows/rust-workspaces.yml").read_text()
        self.assertLess(text.index("bash scripts/ci/install-nextest.sh"),
                        text.index("rust-workspaces.py run"))

    def test_post_merge_workflow_call_saves_the_cargo_cache(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/rust-workspaces.yml").read_text())
        cache = next(step for step in workflow["jobs"]["workspace"]["steps"]
                     if step.get("name") == "Cache cargo build")
        expression = str(cache["with"]["save-if"])[3:-2].strip()
        context = {
            "github.event_name": "workflow_call",
            "github.ref": "refs/heads/feat-cmux-next",
        }
        self.assertTrue(truthy(Expression(expression, context).evaluate()))

    def test_pull_request_does_not_save_the_cargo_cache(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/rust-workspaces.yml").read_text())
        cache = next(step for step in workflow["jobs"]["workspace"]["steps"]
                     if step.get("name") == "Cache cargo build")
        expression = str(cache["with"]["save-if"])[3:-2].strip()
        context = {
            "github.event_name": "pull_request",
            "github.ref": "refs/heads/feat-cmux-next",
        }
        self.assertFalse(truthy(Expression(expression, context).evaluate()))

    def test_workflow_call_on_another_ref_does_not_save_the_cargo_cache(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/rust-workspaces.yml").read_text())
        cache = next(step for step in workflow["jobs"]["workspace"]["steps"]
                     if step.get("name") == "Cache cargo build")
        expression = str(cache["with"]["save-if"])[3:-2].strip()
        context = {
            "github.event_name": "workflow_call",
            "github.ref": "refs/heads/main",
        }
        self.assertFalse(truthy(Expression(expression, context).evaluate()))


if __name__ == "__main__":
    unittest.main()
