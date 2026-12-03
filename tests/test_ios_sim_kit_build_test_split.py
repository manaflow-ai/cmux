#!/usr/bin/env python3
"""The dev loop and the kit benches build once (build-for-testing) and run test-without-building.

Leo, 2026-11-29 (ask-8897af0345): "the xcode build to test test without building whatever".
scripts/ci/cmux-next-ios-sim.sh `test` ran one `xcodebuild test` of CmuxMobileKit and chief-live-perf ran three, each
re-planning the package build; the reliability matrix's tick step read another DerivedData than the cells step that
built it. Each now builds once and tests on those products (the kit CI job's split is
tests/test_ios_kit_sim_test_without_building.py).

  python3 tests/test_ios_sim_kit_build_test_split.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SIM = (ROOT / "scripts/ci/cmux-next-ios-sim.sh").read_text(encoding="utf-8")
MATRIX = ROOT / ".github/workflows/ios-reliability-matrix.yml"


def section(start: str, end: str) -> str:
    i = SIM.index(start)
    return SIM[i:SIM.index(end, i)]


class SimScriptTest(unittest.TestCase):
    def test_kit_tests_build_then_test_without_building(self):
        body = section("# --- Tests ---", "# --- UI test profile")
        self.assertNotRegex(body, r"xcodebuild test\b(?!-)")
        build = body.index('xcodebuild build-for-testing "${kit_xcb[@]}"')
        test = body.index('xcodebuild test-without-building "${kit_xcb[@]}"')
        self.assertLess(build, test)
        self.assertIn("test-without-building ${kit_test_s} s", body)

    def test_chief_perf_builds_once_for_three_runs(self):
        body = section("# --- Chief layout benchmark", "\nfi\n")
        self.assertEqual(len(re.findall(r"xcodebuild build-for-testing", body)), 1)
        self.assertNotRegex(body, r"xcodebuild test\b(?!-)")
        loop = body.index("for run in 1 2 3")
        self.assertLess(body.index("xcodebuild build-for-testing"), loop)
        self.assertGreater(body.index("xcodebuild test-without-building"), loop)


class MatrixTest(unittest.TestCase):
    def test_tick_cells_reuse_the_cells_build(self):
        steps = {s.get("name"): s for s in yaml.safe_load(MATRIX.read_text(encoding="utf-8"))["jobs"]["ios"]["steps"]}
        cells = steps["xcodebuild test (matrix cells)"]["run"]
        tick = steps["xcodebuild test (TickHarness cells, nightly and dispatch)"]["run"]
        self.assertIn('${CMUX_DERIVED_DATA_SLOT:-$RUNNER_TEMP/dd-ios-sim}', cells)
        self.assertIn('derived="${CMUX_DERIVED_DATA_SLOT:-$RUNNER_TEMP/dd-ios-sim}"', tick)
        self.assertIn("action=test-without-building", tick)
        self.assertIn('-derivedDataPath "$derived"', tick)


if __name__ == "__main__":
    unittest.main()
