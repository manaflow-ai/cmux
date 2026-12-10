#!/usr/bin/env python3
"""COLD_DARWIN_REROUTE (RFD 0021, Option 4: a NEXT nightly falls back on a tree miss instead of waiting out a cold build).

The aarch64 macOS-on-Linux leg of cmux-tui-artifacts run 48157395094 ran on an owned build runner with no kept warm tree
and no R2 cargo entry: its build step ran 57.4 min, against about 7 min on the warm route (Blacksmith's sticky disk). The
nightly waits on that tree. Now such a leg stops before its build ("Hand a cold owned macOS leg to the warm route"),
darwin-fallback-plan reads that step's name and says cold=true, and build-darwin-fallback rebuilds the target on
vars.CMUX_TUI_FAT_RUNNER (the warm route) instead of the owned label, where it would build cold again.
"""
from __future__ import annotations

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
WARM = "blacksmith-32vcpu-ubuntu-2404"


def load(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)


def build_steps() -> list[dict]:
    return load(BUILD)["jobs"]["build"]["steps"]


class ColdDarwinReroute(unittest.TestCase):
    def test_the_stop_comes_before_the_build_and_only_on_a_cold_owned_first_attempt(self) -> None:
        names = [step.get("name", "") for step in build_steps()]
        self.assertIn(STEP, names)
        self.assertLess(names.index(STEP), names.index("Build the macOS binaries on Linux (no Apple SDK)"))
        condition = build_steps()[names.index(STEP)]["if"]
        for part in ("inputs.cold_darwin_reroute", "matrix.darwin_on_linux", "!startsWith(runner.name, 'blacksmith')",
                     "matrix.target == 'aarch64-apple-darwin'", "github.run_attempt == 1",
                     "steps.pool-warm-darwin.outputs.hit != 'true'",
                     "steps.r2-cargo-target.outputs.cache-matched-key == ''"):
            self.assertIn(part, condition)
        self.assertEqual(load(BUILD)["on"]["workflow_call"]["inputs"]["cold_darwin_reroute"]["default"], "false")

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
