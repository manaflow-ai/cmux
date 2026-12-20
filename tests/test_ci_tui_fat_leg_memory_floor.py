#!/usr/bin/env python3
"""A shipped fat-LTO musl leg on a runner with less than 24 GiB fails in seconds, naming the runner, before the checkout.

2026-12-06, under memory.max 16 GiB on a 125 GiB owned host: x86_64 musl job 145960809986 ran 05:03-06:37Z, its acpmux
rustc OOM-killed in cargo group 1 and the group built again at CARGO_BUILD_JOBS=1 for 4136 s; aarch64 musl job
145974142354 ran 05:55-06:50Z the same way. On a 32 GiB+ runner group 1 took 422-972 s. A failed setup step is a lost
leg to scripts/ci/cmux_tui_linux_retry_plan.py, so cmux-tui-artifacts' build-linux-retry builds it again in the run.
"""
from __future__ import annotations

import os
import subprocess
import time
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"
STEP = "Check runner memory for a fat musl leg"
GIB = 2**30
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cmux_tui_linux_retry_plan as retry_plan  # noqa: E402


def build_steps() -> list[dict]:
    jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]
    return jobs["build"]["steps"]


def guard() -> dict:
    for step in build_steps():
        if step.get("name") == STEP:
            return step
    raise AssertionError(f"no '{STEP}' step in the build job of cmux-tui-build-package.yml")


def run_guard(mem_total_gib: int, chain: dict[str, str], rel: str, wait: str = "0",
              grow: tuple[str, str] | None = None) -> subprocess.CompletedProcess:
    """The step's script against a fake /proc and cgroup tree: CHAIN maps a cgroup path to its memory.max."""
    with tempfile.TemporaryDirectory() as tmp:
        proc, cg = Path(tmp, "proc"), Path(tmp, "cgroup")
        (proc / "self").mkdir(parents=True)
        (proc / "meminfo").write_text(f"MemTotal:       {mem_total_gib * 1024 * 1024} kB\nMemFree: 1 kB\n")
        (proc / "self" / "cgroup").write_text(f"0::{rel}\n")
        cg.mkdir()
        for path, value in chain.items():
            d = cg / path.strip("/") if path.strip("/") else cg
            d.mkdir(parents=True, exist_ok=True)
            (d / "memory.max").write_text(value + "\n")
        step = guard()
        env = {**os.environ, **step["env"], "PROC_ROOT": str(proc), "CGROUP_ROOT": str(cg),
               "FAT_LEG_TARGET": "x86_64-unknown-linux-musl", "RUNNER_NAME": "slot-1",
               "FAT_LEG_RESIZE_WAIT_S": wait}
        if grow is None:
            return subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True, check=False)
        # the controller resizes the unit while the check waits
        proc_ = subprocess.Popen(["bash", "-c", step["run"]], env=env, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
        time.sleep(1)
        (cg / grow[0].lstrip("/") / "memory.max").write_text(grow[1])
        out, err = proc_.communicate(timeout=60)
        return subprocess.CompletedProcess(proc_.args, proc_.returncode, out, err)


class FatLegMemoryFloor(unittest.TestCase):
    def test_the_guard_is_the_build_jobs_first_step_on_shipped_owned_musl_legs_only(self) -> None:
        steps = build_steps()
        self.assertEqual(steps[0].get("name"), STEP, "it runs before the checkout, so a small runner costs seconds")
        gate = guard()["if"]
        for part in ("inputs.lto != 'thin'", "runner.os == 'Linux'", "runner.environment != 'github-hosted'",
                     "github.repository_owner == 'manaflow-ai'", "endsWith(matrix.target, '-unknown-linux-musl')",
                     "matrix.darwin_on_linux"):
            self.assertIn(part, gate)
        self.assertGreaterEqual(int(guard()["env"]["FAT_LEG_MIN_GIB"]), 24)

    def test_a_16_gib_memory_max_fails_and_names_the_runner_and_its_memory(self) -> None:
        unit = "/system.slice/runner-7.service"
        out = run_guard(125, {"/system.slice": "max", unit: str(16 * GIB)}, unit)
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("::error title=Fat musl leg on a small runner::slot-1 gives this job 16.0 GiB", out.stdout)
        self.assertIn(f"memory.max of {unit}", out.stdout)
        self.assertIn("needs 24 GiB", out.stdout)

    def test_a_parent_cgroups_cap_counts_too(self) -> None:
        unit = "/oer.slice/job-1.service"
        out = run_guard(125, {"/oer.slice": str(12 * GIB), unit: "max"}, unit)
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertIn("12.0 GiB (memory.max of /oer.slice)", out.stdout)

    def test_a_32_gib_slot_and_an_uncapped_big_host_pass(self) -> None:
        unit = "/system.slice/runner-7.service"
        self.assertEqual(run_guard(125, {unit: str(32 * GIB)}, unit).returncode, 0)
        out = run_guard(125, {}, "/")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("125.0 GiB for this job (MemTotal)", out.stdout)

    def test_an_uncapped_small_machine_fails(self) -> None:
        self.assertEqual(run_guard(16, {"/": "max"}, "/").returncode, 1)

    def test_a_warm_elastic_unit_resized_while_the_check_waits_passes(self) -> None:
        unit = "/cmux.slice/cmux-ci.slice/cmux-el-host-el-0a1b2c3d.service"
        out = run_guard(125, {unit: str(8 * GIB)}, unit, wait="30", grow=(unit, str(56 * GIB)))
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertIn("56.0 GiB for this job", out.stdout)

    def test_a_small_cap_that_is_not_an_elastic_units_fails_without_waiting(self) -> None:
        started = time.monotonic()
        out = run_guard(125, {"/oer.slice": str(12 * GIB)}, "/oer.slice", wait="30")
        self.assertEqual(out.returncode, 1, out.stdout + out.stderr)
        self.assertLess(time.monotonic() - started, 10)

    def test_its_failure_is_a_setup_failure_the_run_retries(self) -> None:
        job = {"conclusion": "failure", "runner_name": "slot-1",
               "steps": [{"name": "Set up job", "conclusion": "success"}, {"name": STEP, "conclusion": "failure"}]}
        self.assertEqual(retry_plan.classify(job)[0], "setup")


if __name__ == "__main__":
    unittest.main()
