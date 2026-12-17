"""Nightly's network overlay uses public reads without a job token."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WF = ROOT / ".github/workflows/nightly.yml"
HELPER = ROOT / ".github/scripts/nightly/ci-infra-overlay.sh"


class NightlyScripts(unittest.TestCase):
    def test_network_reads_disable_curl_config_and_clear_git_headers(self) -> None:
        helper = HELPER.read_text(encoding="utf-8")
        for line in helper.splitlines():
            if "curl " in line:
                self.assertIn("curl -q ", line)
            if " ls-remote " in line or " fetch " in line:
                self.assertIn("-c http.extraheader=", line)
        self.assertNotRegex(helper, r"\b(?:GH_TOKEN|GITHUB_TOKEN|CI_POOL_GH_TOKEN)\b")
        source = WF.read_text(encoding="utf-8").split("run: &ci-infra-scripts-run |", 1)[1]
        bootstrap = source.split("\n      - ", 1)[0]
        self.assertIn("GIT_CONFIG_COUNT=0", bootstrap)
        self.assertIn("curl -q -fsS --max-time 15", bootstrap)
        self.assertNotIn("github.token", bootstrap)


if __name__ == "__main__":
    unittest.main()
