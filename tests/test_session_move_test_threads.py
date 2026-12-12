#!/usr/bin/env python3
"""session-move-tests caps libtest's threads before running transfer_cli.

libtest runs one test per visible thread. On a runner that sees far more threads than its CPU quota, all 63
transfer_cli tests and their daemons ran at once and answered past the 20 s/30 s deadlines (runs 48138557357,
48250166128, 48284870698). The step must set RUST_TEST_THREADS from scripts/ci/cargo-mem-jobs.sh --cpu-quota
before cargo test, and the script must cap to the quota.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/session-move-tests.yml"
SCRIPT = ROOT / "scripts/ci/cargo-mem-jobs.sh"


def transfer_cli_step() -> str:
    text = WORKFLOW.read_text()
    steps = text.split("- name:")
    runs = [s for s in steps if "--test transfer_cli" in s and "--no-run" not in s]
    assert len(runs) == 1, f"expected one transfer_cli test step, found {len(runs)}"
    return runs[0]


class SessionMoveTestThreads(unittest.TestCase):
    def test_threads_set_before_cargo_test(self) -> None:
        step = transfer_cli_step()
        self.assertIn("export RUST_TEST_THREADS=", step)
        self.assertIn("cargo-mem-jobs.sh", step)
        self.assertIn("--cpu-quota", step)
        self.assertIn("env -u CARGO_BUILD_JOBS", step)
        run = step[step.index("run:"):]
        self.assertLess(run.index("export RUST_TEST_THREADS="), run.index("cargo test --locked"))

    def run_script(self, cpu_max: str | None) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cg = root / "cg"
            cg.mkdir()
            if cpu_max is not None:
                (cg / "cpu.max").write_text(cpu_max + "\n")
            (cg / "memory.max").write_text("max\n")
            proc_cgroup = root / "proc_cgroup"
            proc_cgroup.write_text("0::/\n")
            meminfo = root / "meminfo"
            meminfo.write_text("MemTotal: 67108864 kB\nMemAvailable: 67108864 kB\n")
            env = {k: v for k, v in os.environ.items() if k != "CARGO_BUILD_JOBS"}
            env.update(CARGO_GROUPS_CGROUP_ROOT=str(cg), CARGO_GROUPS_PROC_CGROUP=str(proc_cgroup),
                       CARGO_GROUPS_MEMINFO=str(meminfo))
            out = subprocess.run(["bash", str(SCRIPT), "--mib-per-job", "512", "--max", "8", "--cpu-quota",
                                  "--quota-floor", "2"], capture_output=True, text=True, env=env, check=True)
            return out.stdout.strip()

    def test_script_caps_to_quota(self) -> None:
        self.assertEqual(self.run_script("400000 100000"), "4")
        self.assertEqual(self.run_script("100000 100000"), "2")
        self.assertLessEqual(int(self.run_script(None)), 8)


if __name__ == "__main__":
    unittest.main()
