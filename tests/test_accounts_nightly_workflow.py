#!/usr/bin/env python3
"""Keep the Accounts NIGHTLY probe on the secrets configured for its environment."""
from __future__ import annotations

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/accounts-nightly-probe.yml"


class AccountsNightlyWorkflowTests(unittest.TestCase):
    def test_probe_maps_runtime_variables_to_configured_environment_secrets(self):
        workflow = WORKFLOW.read_text()
        expected = {
            # The accounts-probe provision target's pair first, the configured staging pair until it is sealed.
            "CMUX_UITEST_STACK_EMAIL": "CMUX_ACCOUNTS_PROBE_STACK_EMAIL || secrets.CMUX_STAGING_STACK_EMAIL",
            "CMUX_UITEST_STACK_PASSWORD": "CMUX_ACCOUNTS_PROBE_STACK_PASSWORD || secrets.CMUX_STAGING_STACK_PASSWORD",
            "CMUX_GITHUB_TEST_LOGIN": "CMUX_GITHUB_TEST_LOGIN",
            "CMUX_GITHUB_TEST_PASSWORD": "CMUX_GITHUB_TEST_PASSWORD",
            "CMUX_GITHUB_TEST_TOTP_SEED": "CMUX_GITHUB_TEST_TOTP_SEED",
        }
        for variable, secret in expected.items():
            with self.subTest(variable=variable):
                self.assertIn(
                    f"{variable}: ${{{{ secrets.{secret} }}}}",
                    workflow,
                )
        # No provisioner makes a CMUX_ACCOUNTS_PROBE_GITHUB_* identity, so the probe never reads one.
        self.assertNotIn("secrets.CMUX_ACCOUNTS_PROBE_GITHUB_", workflow)


if __name__ == "__main__":
    unittest.main()
