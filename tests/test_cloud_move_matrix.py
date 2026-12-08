#!/usr/bin/env python3
"""Move acceptance must distinguish useful replies from timed failures; no app or model."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/measure/cloud-move-matrix.py"
SPEC = importlib.util.spec_from_file_location("cloud_move_matrix", SCRIPT)
matrix = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(matrix)


class ReplyAcceptance(unittest.TestCase):
    def send(self, code, answer, prompt=matrix.PROMPT):
        def cli(words, timeout, tag):
            self.assertIn("--wait", words)
            return code, answer, json.dumps(answer)

        scenario = matrix.Scenario(cli, "codex", "clean", Path("unused"), Path("unused"), "test-vm")
        scenario.session = "disposable-test-chat"
        with contextlib.redirect_stdout(io.StringIO()):
            result = scenario.send("vm:test-vm", prompt)
        return result, scenario.row

    def test_timed_failed_turn_never_counts_as_a_reply(self):
        answer = {"error": {"code": "chat.turn_failed", "message": "model route unavailable",
                            "details": {"reply": "Not signed in", "turn_ms": {"first_output": 17}}}}
        result, row = self.send(1, answer)
        self.assertFalse(result["ok"])
        self.assertEqual(row["fail_step"], "first reply on cloud")
        self.assertIn("model route unavailable", row["why"])
        self.assertEqual(row["steps"][0]["first_output_ms"], 17)
        self.assertEqual(result["reply"], "Not signed in")

    def test_timed_empty_reply_fails(self):
        for reply in ("", " \n", None):
            with self.subTest(reply=reply):
                result, _ = self.send(0, {"reply": reply, "turn_ms": {"first_output": 17}})
                self.assertFalse(result["ok"])

    def test_default_prompt_requires_its_requested_reply(self):
        result, row = self.send(0, {"reply": "authentication required", "turn_ms": {"first_output": 17}})
        self.assertFalse(result["ok"])
        self.assertIn("expected reply", row["why"])

    def test_success_keeps_reply_and_timing(self):
        result, row = self.send(0, {"reply": "ok\n", "turn_ms": {"first_output": 0}})
        self.assertTrue(result["ok"])
        self.assertNotIn("fail_step", row)
        self.assertEqual(row["steps"][0]["first_output_ms"], 0)

    def test_custom_prompt_keeps_its_own_reply_contract(self):
        result, _ = self.send(0, {"reply": "slept", "turn_ms": {"first_output": 17}}, matrix.LONG_PROMPT)
        self.assertTrue(result["ok"])

    def test_missing_timing_still_fails(self):
        result, _ = self.send(0, {"reply": "ok"})
        self.assertFalse(result["ok"])

    def test_other_cli_failure_still_fails(self):
        result, _ = self.send(1, {"error": {"message": "destination unreachable"}})
        self.assertFalse(result["ok"])


if __name__ == "__main__":
    unittest.main()
