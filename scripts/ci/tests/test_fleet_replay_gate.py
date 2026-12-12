import json
import subprocess
import sys
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / "cmux/scripts/ci/fleet_replay_gate.py"


class FleetReplayGateTests(unittest.TestCase):
    def test_workflow_has_non_empty_runner_fallback(self):
        workflow = (ROOT / ".github/workflows/fleet-replay-gate.yml").read_text(encoding="utf-8")
        self.assertIn("runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", workflow)

    def test_fixture_records_queue_and_label_starvation(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "side", "--tree", str(ROOT)],
            check=True,
            capture_output=True,
            text=True,
        )
        metrics = json.loads(result.stdout)
        self.assertEqual(metrics["queue_depth"], 2_988)
        self.assertEqual(metrics["old_replay_queue_depth"], 2_980)
        self.assertEqual(metrics["oldest_label_starvation_s"], 7_200)

    def test_compare_prints_cmux_ci_bounds(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "compare", "--base", "HEAD", "--head", "HEAD"],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertIn("wait p95 <= base*1.10+60s", result.stdout)
        self.assertIn("PASS: no regression past the fleet-replay bounds", result.stdout)


if __name__ == "__main__":
    unittest.main()
