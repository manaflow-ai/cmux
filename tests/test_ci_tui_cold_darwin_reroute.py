#!/usr/bin/env python3
"""COLD_DARWIN_REROUTE (RFD 0021, Option 4: a NEXT nightly falls back on a tree miss instead of waiting out a cold build).

The aarch64 macOS-on-Linux leg of cmux-tui-artifacts run 48157395094 ran on an owned build runner with no kept warm tree
and no R2 cargo entry: its build step ran 57.4 min, against about 7 min on the warm route (Blacksmith's sticky disk). The
nightly waits on that tree. Now such a leg stops before its build ("Hand a cold owned macOS leg to the warm route"),
darwin-fallback-plan reads that step's name and says cold=true, and build-darwin-fallback rebuilds the target on
vars.CMUX_TUI_FAT_RUNNER (the warm route) instead of the owned label, where it would build cold again.
"""
from __future__ import annotations

import os
import subprocess
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from test_ci_tui_routes_avoid_nightly_label import route  # noqa: E402

BUILD = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"
ARTIFACTS = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
STEP = "Hand a cold owned macOS leg to the warm route"
EARLY = "Hand a crowded owned macOS leg to the warm route"
WARM = "blacksmith-32vcpu-ubuntu-2404"


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))


def build_steps() -> list[dict]:
    return load(BUILD)["jobs"]["build"]["steps"]


class ColdDarwinReroute(unittest.TestCase):
    def test_the_stop_comes_before_the_build_and_only_on_a_cold_owned_first_attempt(self) -> None:
        names = [step.get("name", "") for step in build_steps()]
        self.assertIn(STEP, names)
        self.assertLess(names.index(STEP), names.index("Build the macOS binaries on Linux (no Apple SDK)"))
        step = build_steps()[names.index(STEP)]
        condition = step["if"]
        for part in ("inputs.cold_darwin_reroute", "matrix.darwin_on_linux", "!startsWith(runner.name, 'blacksmith')",
                     "matrix.target == 'aarch64-apple-darwin'", "github.run_attempt == 1"):
            self.assertIn(part, condition)
        for part in ("steps.pool-warm-darwin.outputs.hit != 'true'",
                     "steps.r2-cargo-target.outputs.cache-matched-key == ''"):
            self.assertIn(part, step["env"]["COLD"])

    def test_a_crowded_owned_host_hands_off_too(self) -> None:
        names = [step.get("name", "") for step in build_steps()]
        step = build_steps()[names.index(STEP)]
        self.assertIn("vars.CMUX_TUI_DARWIN_CROWDED_LOAD", step["env"]["CROWDED_LOAD"])
        # 2026-12-09: an owned host with every one of its 96 cores busy took 49-54 min; a warm-route runner sits near 0.
        for busy, threshold, stops in (("100.0", "0.5", True), ("62.5", "0.5", True), ("10.0", "0.5", False),
                                       ("100.0", "0", False)):
            env = {**os.environ, "COLD": "false", "CROWDED_LOAD": threshold, "CPU_BUSY": busy, "CORES": "96"}
            done = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode != 0, stops, (busy, threshold, done.stdout))
            self.assertIn("crowded: " if stops else "room: ", done.stdout)
            self.assertIn(f"CPU {100 - float(busy):.0f}% idle on 96 cores", done.stdout)

    def test_a_crowded_host_hands_off_before_the_restores(self) -> None:
        # Run 49073368658 (2026-12-13): 17 min of restores on an oversubscribed host, then the late check spilled.
        steps = build_steps()
        names = [step.get("name", "") for step in steps]
        early = names.index(EARLY)
        self.assertLess(early, names.index("Install Linux build dependencies"))
        self.assertLess(early, names.index(STEP))
        self.assertGreater(early, names.index("Check the stored build result"))
        step = steps[early]
        self.assertEqual(step["if"], steps[names.index(STEP)]["if"])
        self.assertNotIn("COLD", step["env"])
        for busy, threshold, stops in (("99.0", "0.5", True), ("10.0", "0.5", False), ("100.0", "0", False)):
            env = {**os.environ, "CROWDED_LOAD": threshold, "CPU_BUSY": busy, "CORES": "128"}
            done = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode != 0, stops, (busy, threshold, done.stdout))
            self.assertIn("crowded: " if stops else "room: ", done.stdout)
            self.assertNotIn("load", done.stdout)

    def test_the_plan_reads_the_early_stop_too(self) -> None:
        plan = load(ARTIFACTS)["jobs"]["darwin-fallback-plan"]
        script = next(step["run"] for step in plan["steps"] if step.get("id") == "plan")
        self.assertIn(f'"{EARLY}"', script)

    def test_a_pinned_unit_states_the_host_cores(self) -> None:
        # Run 49017385773 (2026-12-12): a unit pinned to 6 of 128 CPUs read 6 cores and spilled; the CPU read is the
        # host's (/proc/stat's first line), so its cores are the host's (nproc --all), whatever this process's affinity.
        if not hasattr(os, "sched_setaffinity"):
            self.skipTest("needs Linux affinity")
        cores = int(subprocess.run(["nproc", "--all"], capture_output=True, text=True, check=True).stdout)
        if cores < 4:
            self.skipTest("needs Linux affinity and at least 4 CPUs")
        names = [step.get("name", "") for step in build_steps()]
        step = build_steps()[names.index(STEP)]
        one = min(os.sched_getaffinity(0))  # a CPU this runner may use: a pinned runner may not have CPU 0
        env = {k: v for k, v in os.environ.items() if k not in ("CORES", "CPU_BUSY")}
        env.update({"COLD": "false", "CROWDED_LOAD": "1.01"})  # never crowded: the real read, stated
        done = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True,
                              preexec_fn=lambda: os.sched_setaffinity(0, {one}))
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn(f"on {cores} cores", done.stdout)
        self.assertRegex(done.stdout, r"CPU \d+% idle .* RAM [\d.]+ GB unused, swap [\d.?]+ GB used, disk \d+ GB free")

    def test_only_the_main_build_asks_for_it_and_the_fallback_never_does(self) -> None:
        jobs = load(ARTIFACTS)["jobs"]
        self.assertIn("cold_darwin_reroute", jobs["build"]["with"])
        self.assertNotIn("cold_darwin_reroute", jobs["build-darwin-fallback"]["with"])

    def test_the_plan_reads_the_stop_by_its_step_name(self) -> None:
        plan = load(ARTIFACTS)["jobs"]["darwin-fallback-plan"]
        script = next(step["run"] for step in plan["steps"] if step.get("id") == "plan")
        self.assertIn(f'"{STEP}"', script)
        self.assertIn('"cold=', script)
        self.assertEqual(plan["outputs"]["cold"], "${{ steps.plan.outputs.cold }}")

    def test_a_cold_fallback_takes_the_warm_route_and_any_other_keeps_the_owned_order(self) -> None:
        given = load(ARTIFACTS)["jobs"]["build-darwin-fallback"]["with"]["linux_fat_runner"]
        context = {"vars.CMUX_TUI_FAT_RUNNER": WARM, "vars.RUNNER_POOLS.linux_32": "cmux-fleet-linux-x64"}
        self.assertEqual(route(given, {**context, "needs.darwin-fallback-plan.outputs.cold": "true"}), WARM)
        self.assertEqual(route(given, {**context, "needs.darwin-fallback-plan.outputs.cold": "false"}),
                         "cmux-owned-build-x64")
        self.assertEqual(route(given, {**context, "vars.RUNNER_POOLS.linux_32": WARM}), "")


if __name__ == "__main__":
    unittest.main()
