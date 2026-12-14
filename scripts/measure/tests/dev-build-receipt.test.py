#!/usr/bin/env python3
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "dev-build-receipt.py"


def receipt(seconds, *, harness="cmux-next-loop", schema="cmux-next.dev-build/v1", owner="Prism", ok=True):
    return {
        "edit_to_running_s": seconds,
        "edit_to_running_target_s": 300.0,
        "receipt_schema": schema,
        "harness": harness,
        "owner": owner,
        "ok": ok,
        "health": {"ok": ok},
    }


class DevBuildReceiptTests(unittest.TestCase):
    def run_receipt(self, before, after):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            before_path, after_path = root / "before.json", root / "after.json"
            before_path.write_text(json.dumps(before))
            after_path.write_text(json.dumps(after))
            return subprocess.run(
                [sys.executable, str(SCRIPT), "--before", str(before_path), "--after", str(after_path)],
                capture_output=True, text=True, check=False,
            )

    def test_valid_improvement_emits_target_receipt(self):
        result = self.run_receipt(receipt(480), receipt(42.5))
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)
        self.assertEqual(output["after_s"], 42.5)
        self.assertEqual(output["improvement_s"], 437.5)
        self.assertTrue(output["target_met"])
        self.assertEqual(output["owner"], "Prism")

    def test_over_target_or_unhealthy_after_fails(self):
        for after in (receipt(300.01), receipt(42, ok=False)):
            with self.subTest(after=after):
                result = self.run_receipt(receipt(480), after)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("dev-build-receipt:", result.stderr)

    def test_mismatched_harness_and_missing_timing_fail(self):
        result = self.run_receipt(receipt(480), receipt(42, harness="other"))
        self.assertNotEqual(result.returncode, 0)
        result = self.run_receipt(receipt(480), {**receipt(42), "edit_to_running_s": None})
        self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
