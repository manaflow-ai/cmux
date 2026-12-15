import unittest
from pathlib import Path

import yaml

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


class ReportUsesAppToken(unittest.TestCase):
    def test_report_nightly_failure_reads_and_writes_with_the_app_token(self):
        job = yaml.safe_load(WF.read_text())["jobs"]["report-nightly-failure"]
        steps = job["steps"]
        mint = next(s for s in steps if isinstance(s, dict) and s.get("id") == "report-token")
        self.assertTrue(mint["continue-on-error"])
        self.assertEqual(mint["with"]["client-id"], "${{ vars.CMUX_BOT_CLIENT_ID }}")
        self.assertEqual(mint["with"]["permission-issues"], "write")
        report = next(s for s in steps if isinstance(s, dict) and s.get("name") == "Open or update the nightly failure issue")
        self.assertEqual(report["with"]["github-token"], "${{ steps.report-token.outputs.token || github.token }}")
        self.assertLess(steps.index(mint), steps.index(report))


if __name__ == "__main__":
    unittest.main()
