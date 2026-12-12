#!/usr/bin/env python3
"""python3 -m unittest discover -s tests -p test_fast_gates_queued_max.py

The fast gates read the controller verdict before compiling on Actions. A check the fleet never started held the
compile for --queued-max before it compiled on Actions anyway; the results service holds a queued read HOLD_MAX s, so
the bound is one hold.
"""
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "scripts/ci/tests"))
import fleet_compile_result as f  # noqa: E402
from test_fleet_compile_result import rec, run  # noqa: E402


class FastGatesQueuedMax(unittest.TestCase):
    def test_static_checks_fall_back_on_first_missing_controller_record(self):
        wf = (ROOT / ".github/workflows/cmux-next-fast-gates.yml").read_text()
        line = next(x for x in wf.splitlines() if "--phase fast-static-checks " in x)
        no_record = int(re.search(r"--no-record (\d+)", line).group(1))
        phase = "fast-static-checks"
        word, why, urls, t = run([(404, None)], wait=360, no_record=no_record, per_read=1, phase=phase)
        self.assertEqual(word, "none", why)
        self.assertIn("no record", why)
        self.assertEqual(len(urls), 1)
        self.assertEqual(t, 1)
        # Existing results remain authoritative, and a running record still gets the normal wait.
        def result(state):
            return (200, rec(state, configuration=f.PHASES[phase]))
        for state in ("pass", "fail"):
            word, why, urls, _ = run([result(state)], wait=360, no_record=no_record, phase=phase)
            self.assertEqual(word, state, why)
            self.assertEqual(len(urls), 1)
        word, why, urls, _ = run([result("running"), result("pass")], wait=360, no_record=no_record, phase=phase)
        self.assertEqual(word, "pass", why)
        self.assertEqual(len(urls), 2)

    def test_fast_gates_hand_a_never_started_check_back_after_one_hold(self):
        wf = (ROOT / ".github/workflows/cmux-next-fast-gates.yml").read_text()
        for phase in ("fast-compile-rust", "fast-static-checks"):
            line = next(x for x in wf.splitlines() if f"--phase {phase} " in x)
            qmax = int(re.search(r"--queued-max (\d+)", line).group(1))
            queued = rec("queued", configuration=f.PHASES[phase])
            word, why, _, t = run([(200, queued, None, f.HOLD_MAX)], wait=1200, no_record=60, queued_max=qmax, phase=phase)
            self.assertEqual(word, "none", (phase, why))
            self.assertIn("stayed queued", why)
            self.assertLessEqual(t, f.HOLD_MAX + 5, (phase, qmax, t))


if __name__ == "__main__":
    unittest.main()
