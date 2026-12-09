#!/usr/bin/env python3
"""scripts/ci/sim_proc_bound.py: a CI step's simulator past its process bound is found (and only the step's own),
and cmux-next-ios-sim.sh starts the watch, follows every device it makes and reports a trip.

2026-12-01: one UI-test simulator on a fleet Mac held about 6,600 WebContent processes and used up its macOS user's
process limit, so every other job of that user failed to fork.
"""
from __future__ import annotations

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sim_proc_bound", ROOT / "scripts" / "ci" / "sim_proc_bound.py")
B = importlib.util.module_from_spec(spec)
spec.loader.exec_module(B)

MINE = "D78170E9-A685-49F2-BA1E-650FDC95BF8C"
OTHER = "11111111-2222-3333-4444-555555555555"
SET = "/work/.build/ios-sim/sims"
WC = ("/Library/Developer/CoreSimulator/Volumes/iOS_23F77/.../WebContentExtension.appex/"
      "com.apple.WebKit.WebContent")


def ps(children_mine: int, children_other: int, mine_in_set: bool = False) -> str:
    mine_dir = f"{SET}/{MINE}" if mine_in_set else f"/Users/u/Library/Developer/CoreSimulator/Devices/{MINE}"
    lines = [f"100 1 launchd_sim {mine_dir}/data/var/run/launchd_bootstrap.plist",
             f"200 1 launchd_sim /Users/u/Library/Developer/CoreSimulator/Devices/{OTHER}/data/var/run/launchd_bootstrap.plist",
             "300 1 /usr/bin/xcodebuild test-without-building"]
    pid = 1000
    for parent, n in ((100, children_mine), (200, children_other)):
        for _ in range(n):
            lines.append(f"{pid} {parent} {WC}")
            pid += 1
    lines.append(f"{pid} 100 /Users/u/.../CmuxMobileApp.app/CmuxMobileApp -cmux-mobile-tab feed")
    return "\n".join(lines) + "\n"


class Bound(unittest.TestCase):
    def test_the_steps_device_over_the_cap_is_found_with_its_top_processes(self):
        rows = B.parse_ps(ps(450, 0))
        sims = B.step_sims(rows, "", {MINE})
        self.assertEqual(sims, {100: MINE})
        found = B.over(rows, sims, 400)
        self.assertEqual([(f["udid"], f["children"]) for f in found], [(MINE, 451)])
        self.assertEqual(found[0]["top"][0], {"name": "com.apple.WebKit.WebContent", "count": 450})

    def test_under_the_cap_and_another_steps_device_are_left_alone(self):
        rows = B.parse_ps(ps(30, 5000))
        self.assertEqual(B.over(rows, B.step_sims(rows, "", {MINE}), 400), [])

    def test_a_device_in_the_steps_own_set_is_followed_without_a_udid_line(self):
        rows = B.parse_ps(ps(450, 0, mine_in_set=True))
        self.assertEqual(B.step_sims(rows, SET, set()), {100: MINE})

    def test_summary_names_the_device_count_and_top_family(self):
        with tempfile.TemporaryDirectory() as d:
            report = Path(d) / "r.json"
            rows = B.parse_ps(ps(450, 0))
            report.write_text(json.dumps({"cap": 400, "over": B.over(rows, B.step_sims(rows, "", {MINE}), 400)}))
            line = B.summary(str(report))
        self.assertIn("simulator process bound: FAIL", line)
        self.assertIn(f"{MINE}: 451 processes (com.apple.WebKit.WebContent 450", line)


class Wiring(unittest.TestCase):
    def test_the_sim_step_starts_the_watch_records_devices_and_reports_a_trip(self):
        text = (ROOT / "scripts" / "ci" / "cmux-next-ios-sim.sh").read_text()
        self.assertIn('scripts/ci/sim_proc_bound.py watch --set-dir "$sims" --udids "$work/sim-proc-udids"', text)
        self.assertIn('"${CMUX_SIM_PROC_CAP:-400}"', text)
        self.assertIn('printf \'%s\\n\' "$udid" >>"$work/sim-proc-udids"', text)
        self.assertIn('scripts/ci/sim_proc_bound.py summary "$work/sim-proc-bound.json"', text)


if __name__ == "__main__":
    unittest.main()
