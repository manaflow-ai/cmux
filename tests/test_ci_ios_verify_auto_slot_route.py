"""cmux-next-ios-verify-auto.yml sends the proof's test shards to warm ios-live slots (cmux#66380), says when the
runner cannot reach them, and summarizes each shard's route from the record. The record, the shards and the
cmux/ios-fast gate are unchanged: only where a test shard waits moves."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-ios-verify-auto.yml"
ROUTES = ROOT / "scripts/ci/ios_verify_routes.py"
VERIFY = next(s for s in yaml.safe_load(WORKFLOW.read_text())["jobs"]["verify-fleet"]["steps"]
              if s.get("name") == "Run cmux ios verify and post the record")


class WorkflowRoute(unittest.TestCase):
    def test_slot_route_is_on_with_a_fleet_switch(self):
        self.assertEqual(VERIFY["env"]["CMUX_IOS_VERIFY_VIA"], "${{ vars.CMUX_IOS_VERIFY_VIA || 'auto' }}")

    def test_no_reach_is_said_not_hidden(self):
        self.assertIn("command -v reach", VERIFY["run"])
        self.assertIn("::warning", VERIFY["run"])

    def test_the_same_record_and_gate(self):
        # The proof still posts the record the gate reads, from the same script, with the same park on a fleet queue.
        run = VERIFY["run"]
        self.assertIn("scripts/ci/ios_verify.py --pr", run)
        self.assertIn("--out \"$RUNNER_TEMP/ios-verify-record.json\"", run)
        self.assertIn("--queue-timeout", run)
        self.assertIn("scripts/ci/ios_verify_routes.py", run)


class Routes(unittest.TestCase):
    def run_routes(self, record: dict) -> str:
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "r.json"
            p.write_text(json.dumps(record))
            return subprocess.run([sys.executable, "-I", str(ROUTES), str(p)], capture_output=True, text=True,
                                  check=True, stdin=subprocess.DEVNULL).stdout

    def test_slot_and_fleet_shards(self):
        out = self.run_routes({"runs": [
            {"name": "ui-1", "mode": "test", "route": "ios-live slot", "slot_wait_s": "0.1", "run_s": "640",
             "result": "pass"},
            {"name": "ui-2", "mode": "test", "step": "abc123", "result": "pass"},
            {"name": "build", "mode": "build", "step": "def456", "result": "pass"},
        ]})
        self.assertIn("test shards: 1 of 2 on an ios-live slot", out)
        self.assertIn("ui-1: ios-live slot, waited 0.1 s, ran 640 s, pass", out)
        self.assertIn("ui-2: fleet simulator queue, step abc123, pass", out)
        self.assertNotIn("build", out)

    def test_no_test_shards_prints_nothing(self):
        self.assertEqual(self.run_routes({"runs": []}).strip(), "")

    def test_no_record_exits_nonzero(self):
        self.assertEqual(subprocess.run([sys.executable, "-I", str(ROUTES), "/nonexistent"],
                                        capture_output=True, stdin=subprocess.DEVNULL).returncode, 1)


if __name__ == "__main__":
    unittest.main()
