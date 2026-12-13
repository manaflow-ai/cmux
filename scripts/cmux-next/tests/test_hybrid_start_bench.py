#!/usr/bin/env python3
"""hybrid-start-bench.py: the journey row parser and the summary, on recorded shapes (no network)."""
from __future__ import annotations

import importlib.util
import os
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("hsb", os.path.join(HERE, "..", "hybrid-start-bench.py"))
hsb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hsb)

MARKS = {"create": 0, "created": 1267, "running": 187190, "login": 187192, "login_ready": 187193,
         "session_start": 192473, "session_ready": 200782, "send": 200782, "sent": 200782, "first_text": 225386}


def steps(first_status="pass"):
    return [
        {"step": "create machine", "status": "pass", "ms": 1267, "detail": "vm_0e03a961d8861fbc8d72 status provisioning"},
        {"step": "running (status)", "status": "pass", "ms": 185921},
        {"step": "first text", "status": first_status, "ms": 0,
         "fields": {"create_marks_ms": MARKS, "create_to_first_text_ms": 225386, "model_ms": 23384}},
    ]


class JourneyRow(unittest.TestCase):
    def test_takes_out_the_stub_setup(self):
        row = hsb.journey_row(steps())
        self.assertTrue(row["ok"])
        self.assertEqual(row["stub_setup_ms"], 192473 - 187193)
        self.assertEqual(row["perceived_ms"], 225386 - 5280)
        self.assertEqual(row["ready_ms"], 200782 - 5280)
        self.assertEqual(row["machine"], "vm_0e03a961d8861fbc8d72")

    def test_failed_first_text_is_a_failure_with_the_failing_steps(self):
        s = steps("fail")
        s.append({"step": "start agent (claude)", "status": "fail", "detail": "harness.unavailable"})
        row = hsb.journey_row(s)
        self.assertFalse(row["ok"])
        self.assertIn("harness.unavailable", row["error"])

    def test_no_first_text_step(self):
        self.assertFalse(hsb.journey_row(steps()[:2])["ok"])


class Summary(unittest.TestCase):
    def test_percentiles_and_failure_share(self):
        rows = [{"arm": "local", "ok": True, "perceived_ms": v} for v in range(1, 20)]
        rows.append({"arm": "local", "ok": False, "error": "x"})
        rows += [{"arm": "cloud", "ok": True, "perceived_ms": 100, "ready_ms": 80}]
        s = {r["arm"]: r for r in hsb.summarize(rows)}
        self.assertEqual(s["local"]["n"], 20)
        self.assertEqual(s["local"]["fail_share"], 0.05)
        self.assertEqual(s["local"]["p50_ms"], 10)
        self.assertEqual(s["local"]["p95_ms"], 19)
        self.assertEqual(s["cloud"]["ready_p50_ms"], 80)
        self.assertIn("| local | 20 | 19 | 5% |", hsb.table(hsb.summarize(rows)))


if __name__ == "__main__":
    unittest.main()
