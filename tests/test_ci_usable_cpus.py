#!/usr/bin/env python3
"""CI worker pools size by the slot's CPUs (ci_process_tree.usable_cpus), not the host's thread count.

A two-slot 8-vCPU pool VM reports 8 CPUs to each slot, and steps that each took os.cpu_count() workers ran 32+ test
processes at once in one linux job: 61 test files hit their budget with exit 124 (cmux#81673 job 150752143446).
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CI = ROOT / "scripts" / "ci"
sys.path.insert(0, str(CI))
import ci_process_tree  # noqa: E402

# The pools that took os.cpu_count() (or getconf's count) and now take usable_cpus().
SIZED_BY_SLOT = (
    "ci_steps.py", "car_guards.py", "nightly_next_train_drive.py", "nightly_guard_steps.py", "guard_step_inputs.py",
    "detect_ci_change_areas.py", "warm-verdict-worker.py", "spec_checks.py", "tooling_steps.py",
)
SHELL_SIZED_BY_SLOT = ("guards_reached.sh", "run-checks-concurrently.sh", "run-webviews-tests.sh")


class UsableCpusTests(unittest.TestCase):
    def tree(self, directory: str, quotas: dict[str, str], member: str) -> tuple[Path, Path]:
        root = Path(directory) / "cg"
        for rel, value in quotas.items():
            (root / rel).mkdir(parents=True, exist_ok=True)
            (root / rel / "cpu.max").write_text(value + "\n")
        proc = Path(directory) / "cgroup"
        proc.write_text(f"0::/{member}\n")
        return proc, root

    def test_the_tightest_quota_on_the_path_wins_over_affinity(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            proc, root = self.tree(directory, {
                ".": "max 100000", "cmux-ci.slice": "600000 100000", "cmux-ci.slice/run.scope": "max 100000",
            }, "cmux-ci.slice/run.scope")
            with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": ""}):
                with mock.patch.object(ci_process_tree.os, "sched_getaffinity", create=True, return_value=set(range(8))):
                    self.assertEqual(ci_process_tree.usable_cpus(proc, root), 6)
                with mock.patch.object(ci_process_tree.os, "sched_getaffinity", create=True, return_value={0, 1}):
                    self.assertEqual(ci_process_tree.usable_cpus(proc, root), 2)

    def test_no_quota_or_no_cgroup_keeps_affinity_and_never_returns_zero(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            proc, root = self.tree(directory, {".": "max 100000", "a": "50000 100000"}, "a")
            with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": ""}):
                with mock.patch.object(ci_process_tree.os, "sched_getaffinity", create=True, return_value=set(range(8))):
                    self.assertEqual(ci_process_tree.usable_cpus(proc, root), 1)
                    self.assertEqual(ci_process_tree.usable_cpus(Path(directory) / "missing", root), 8)

    def test_cpu_budget_caps_host_threads_without_exceeding_affinity_or_cgroup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            proc, root = self.tree(directory, {
                ".": "max 100000", "cmux-ci.slice": "600000 100000",
            }, "cmux-ci.slice")
            missing = Path(directory) / "missing"
            with mock.patch.object(ci_process_tree.os, "sched_getaffinity", create=True, return_value=set(range(32))):
                with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": "8"}):
                    self.assertEqual(ci_process_tree.usable_cpus(missing, root), 8)
                    self.assertEqual(ci_process_tree.usable_cpus(proc, root), 6)
                with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": "4"}):
                    self.assertEqual(ci_process_tree.usable_cpus(missing, root), 4)
                    self.assertEqual(ci_process_tree.usable_cpus(proc, root), 4)
                for bad in ("", "0", "-2", "abc"):
                    with mock.patch.dict(os.environ, {"CMUX_CI_CPU_BUDGET": bad}):
                        self.assertEqual(ci_process_tree.usable_cpus(missing, root), 32)

    def test_the_cli_prints_the_count_for_shell_scripts(self) -> None:
        out = subprocess.run([sys.executable, "-I", str(CI / "ci_process_tree.py")], capture_output=True, text=True,
                             check=True, timeout=60).stdout
        self.assertEqual(int(out), ci_process_tree.usable_cpus())

    def test_worker_pools_size_by_the_slot_not_the_host(self) -> None:
        for name in SIZED_BY_SLOT:
            with self.subTest(name=name):
                text = (CI / name).read_text(encoding="utf-8")
                self.assertNotIn("os.cpu_count()", text)
                self.assertIn("usable_cpus", text)
        for name in SHELL_SIZED_BY_SLOT:
            with self.subTest(name=name):
                self.assertIn("ci_process_tree.py\" 2>/dev/null || getconf _NPROCESSORS_ONLN",
                              (CI / name).read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()

