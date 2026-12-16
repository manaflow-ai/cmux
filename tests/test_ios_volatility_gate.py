#!/usr/bin/env python3
"""cmux-next-ios/verify/volatility/gate.py: red on any missed target, a missing case or an error;
green when every measured target passes (report-only rows never fail)."""
from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "cmux-next-ios" / "verify" / "volatility"))

import gate  # noqa: E402


def result(**over):
    base = {
        "case": "burst-545",
        "targets": [
            {"metric": "stale frames", "target": "0", "value": 0, "pass": True},
            {"metric": "rows snapped on screen (moved with no animation)", "target": "0", "value": 0, "pass": True},
            {"metric": "memory footprint max MB", "target": "report", "value": 91.2, "pass": None},
        ],
        "total": {"motion": {"examples": []}},
    }
    base.update(over)
    return base


class VolatilityGateTests(unittest.TestCase):
    def run_gate(self, lines: list[str], *args: str) -> tuple[int, str]:
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "ui-test.log").write_text("\n".join(lines) + "\n")
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                code = gate.main([tmp, *args])
            return code, out.getvalue()

    def test_every_target_met_passes(self):
        code, out = self.run_gate([f"VOLATILITY burst-545 {json.dumps(result())}"], "--expect", "burst-545")
        self.assertEqual(code, 0, out)
        self.assertIn("| burst-545 | pass |", out)

    def test_a_missed_target_fails_and_names_it(self):
        bad = result(targets=[{"metric": "rows snapped on screen (moved with no animation)", "target": "0", "value": 3,
                               "pass": False}], total={"motion": {"examples": ["fold snap ws.7 61.3pt"]}})
        code, out = self.run_gate([f"VOLATILITY burst-545 {json.dumps(bad)}"])
        self.assertEqual(code, 1)
        self.assertIn("rows snapped on screen", out)
        self.assertIn("fold snap ws.7", out)

    def test_an_expected_case_with_no_result_fails(self):
        code, out = self.run_gate([f"VOLATILITY burst-545 {json.dumps(result())}"], "--expect", "burst-545", "heavy-5000")
        self.assertEqual(code, 1)
        self.assertIn("heavy-5000 | no result", out)

    def test_an_error_fails(self):
        code, _ = self.run_gate([f"VOLATILITY burst-545 {json.dumps(result(error='no Workspaces list on screen'))}"])
        self.assertEqual(code, 1)

    def test_no_result_at_all_is_exit_2(self):
        code, _ = self.run_gate(["nothing here"])
        self.assertEqual(code, 2)

    def test_the_last_result_of_a_case_wins(self):
        bad = result(targets=[{"metric": "stale frames", "target": "0", "value": 1, "pass": False}])
        code, _ = self.run_gate([f"VOLATILITY burst-545 {json.dumps(bad)}", f"VOLATILITY burst-545 {json.dumps(result())}"])
        self.assertEqual(code, 0)


if __name__ == "__main__":
    unittest.main()
