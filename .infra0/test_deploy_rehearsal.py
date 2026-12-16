import json
import importlib.util
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).parent
spec = importlib.util.spec_from_file_location("deploy_rehearsal", HERE / "deploy_rehearsal.py")
rehearsal = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rehearsal)


class DeployRehearsal(unittest.TestCase):
    def test_default_cases_report_all_four_incidents(self):
        rc, report = rehearsal.run(HERE, HERE / "deploy_rehearsal_cases.json")
        self.assertEqual(rc, 0)
        self.assertEqual(report["failed"], [])
        self.assertEqual([row["id"] for row in report["cases"]], [
            "dirty-tree-refusal", "broken-cache-route", "scaler-float-none", "route-loop"
        ])
        self.assertTrue(all(row["source"] for row in report["cases"]))
        self.assertIsNotNone(report["first_failure_ms"])

    def test_unmatched_signal_fails_before_a_deploy(self):
        with tempfile.TemporaryDirectory() as d:
            manifest = Path(d) / "cases.json"
            manifest.write_text(json.dumps({"schema": 1, "cases": [{
                "id": "bad", "kind": "scaler", "state": {"scale": 1},
                "signal": "float + NoneType scaler crash"
            }]}))
            rc, report = rehearsal.run(HERE, manifest)
        self.assertEqual(rc, 1)
        self.assertEqual(report["failed"], ["bad"])


if __name__ == "__main__":
    unittest.main()
