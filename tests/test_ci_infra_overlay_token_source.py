"""The nightly cmux-infra overlay is local and carries no job credentials."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"


def overlay_step() -> str:
    text = WF.read_text(encoding="utf-8")
    m = re.search(r"^      - &ci-infra-scripts\n(.*?)(?=^      - )", text, re.S | re.M)
    assert m, "the &ci-infra-scripts step is gone"
    return m.group(1)


class OverlayTokenSource(unittest.TestCase):
    def test_overlay_step_has_no_secret_or_network_source(self) -> None:
        step = overlay_step()
        self.assertNotIn("CI_INFRA_READ_TOKEN", step)
        self.assertNotIn("secrets.", step)
        self.assertIn("$GITHUB_WORKSPACE/scripts/ci", step)
        self.assertIn("$GITHUB_WORKSPACE/.github/ci-infra.pin", step)

    def test_overlay_step_has_no_network_commands_that_can_inherit_headers(self) -> None:
        step = overlay_step()
        for forbidden in ("git ", "curl", "GIT_CONFIG_", "GIT_TERMINAL_PROMPT", "http.extraheader"):
            self.assertNotIn(forbidden, step)


if __name__ == "__main__":
    unittest.main()
